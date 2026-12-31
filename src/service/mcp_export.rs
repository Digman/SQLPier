//! 只导出完整结果，MCP 另按列名遮盖。目录固定在当前服务的私有数据目录下。
use super::mcp_operations::Target;
use super::*;
use mcp::Problem;
use std::{
    ffi::{CStr, CString},
    os::{
        fd::{AsRawFd, FromRawFd},
        unix::fs::{DirBuilderExt, OpenOptionsExt},
    },
};

fn private_directory(meta: &fs::Metadata) -> bool {
    meta.is_dir() && meta.uid() == unsafe { libc::geteuid() } && meta.mode() & 0o077 == 0
}

// 查询和编码都可能耗时。路径仍须指向最初打开的私有目录，否则不能发布或报告该路径。
fn same_directory(path: &Path, opened: &fs::Metadata) -> bool {
    fs::symlink_metadata(path).is_ok_and(|now| {
        private_directory(&now) && now.dev() == opened.dev() && now.ino() == opened.ino()
    })
}

// 固定目录句柄后，只以单个文件名操作。即使目录被替换为符号链接，也不跟随它。
struct Staged<'a> {
    dir: &'a fs::File,
    name: CString,
    file: fs::File,
}

impl<'a> Staged<'a> {
    fn new(dir: &'a fs::File) -> io::Result<Self> {
        let name = CString::new(format!(".{}.part", Uuid::new_v4())).unwrap();
        // SAFETY: 名称以 NUL 结尾；只接管本次成功独占创建的描述符。
        let fd = unsafe {
            libc::openat(
                dir.as_raw_fd(),
                name.as_ptr(),
                libc::O_WRONLY | libc::O_CREAT | libc::O_EXCL | libc::O_NOFOLLOW | libc::O_CLOEXEC,
                0o600 as libc::c_int,
            )
        };
        if fd < 0 {
            return Err(io::Error::last_os_error());
        }
        Ok(Self {
            dir,
            name,
            file: unsafe { fs::File::from_raw_fd(fd) },
        })
    }

    fn publish(&self, name: &CStr) -> Result<(), Problem> {
        let dir = self.dir.as_raw_fd();
        // SAFETY: 两个名称均为单一分量。linkat 原子创建目标，已存在时绝不覆盖。
        if unsafe { libc::linkat(dir, self.name.as_ptr(), dir, name.as_ptr(), 0) } != 0 {
            return Err(Problem::OperationFailed);
        }
        Ok(())
    }
}
impl Drop for Staged<'_> {
    fn drop(&mut self) {
        // SAFETY: 只回收当前导出在该目录下独占创建的暂存文件。
        if unsafe { libc::unlinkat(self.dir.as_raw_fd(), self.name.as_ptr(), 0) } != 0 {
            diagnostic(c"mcp.export: staging cleanup failed");
        }
    }
}

fn csv_line(out: &mut impl Write, fields: &[Value]) -> Result<()> {
    for (index, v) in fields.iter().enumerate() {
        if index != 0 {
            out.write_all(b",")?;
        }
        if v.is_null() {
            continue;
        }
        let text = v.as_str().context("Invalid CSV cell")?;
        out.write_all(b"\"")?;
        let significant = text.trim_start_matches(|c: char| c.is_whitespace() || c == '\u{feff}');
        if text.starts_with(['\t', '\r', '\n'])
            || (significant.starts_with(['=', '+', '-', '@', '＝', '＋', '－', '＠'])
                && !text.parse::<f64>().is_ok_and(f64::is_finite))
        {
            out.write_all(b"'")?;
        }
        for (i, part) in text.split('"').enumerate() {
            if i != 0 {
                out.write_all(b"\"\"")?;
            }
            out.write_all(part.as_bytes())?;
        }
        out.write_all(b"\"")?;
    }
    out.write_all(b"\r\n")?;
    Ok(())
}

#[test]
fn csv_protects_formula_prefixes_but_keeps_finite_numbers() -> Result<()> {
    let mut out = Vec::new();
    let row = json!([
        "\u{feff} ＝1",
        "＠SUM(A1)",
        "＋1",
        "－1",
        "\t=5",
        "+1+2",
        "-41.2",
        "+42"
    ]);
    csv_line(&mut out, row.as_array().unwrap())?;
    assert_eq!(
        String::from_utf8(out)?,
        "\"'\u{feff} ＝1\",\"'＠SUM(A1)\",\"'＋1\",\"'－1\",\"'\t=5\",\"'+1+2\",\"-41.2\",\"+42\"\r\n"
    );
    Ok(())
}

/// JSON 保留列序、重名列和 NULL；CSV 以 CRLF 分行并保护表头和数据中的公式。
fn encode(job: &Job, out: &fs::File, csv: bool, mask: bool) -> Result<usize> {
    let mut out = io::BufWriter::new(out);
    let mut offset = 0;
    loop {
        ensure!(!job.cancel.load(Ordering::Acquire), "Revoked");
        let mut page = job.store.lock().unwrap().mcp_page(offset, 1000)?;
        ensure!(
            page["sets"] == 1 && page["truncated"] == false && page["error"].is_null(),
            "Incomplete result"
        );
        if mask {
            mcp::mask(&mut page);
        }
        if offset == 0 {
            if csv {
                csv_line(&mut out, page["columns"].as_array().context("No columns")?)?;
            } else {
                out.write_all(b"{\"columns\":")?;
                serde_json::to_writer(&mut out, &page["columns"])?;
                out.write_all(b",\"rows\":[")?;
            }
        }
        let rows = page["rows"].as_array().context("No rows")?;
        for row in rows {
            if csv {
                csv_line(&mut out, row.as_array().context("Invalid row")?)?;
            } else {
                if offset != 0 {
                    out.write_all(b",")?;
                }
                serde_json::to_writer(&mut out, row)?;
            }
            offset += 1;
        }
        if page["total"] == offset {
            break;
        }
        ensure!(!rows.is_empty(), "Missing export rows");
    }
    if !csv {
        out.write_all(b"]}\n")?;
    }
    out.flush()?;
    out.get_ref().sync_all()?;
    Ok(offset)
}

impl State {
    /// 预览不执行 SQL、不创建目录。确认后才查询一次，持有授权锁时只发布已写完的文件。
    pub(crate) fn export_results(
        &self,
        client: Caller,
        p: &Profile,
        args: &Value,
        sql: &ReadSql<'_>,
        params: &[Value],
    ) -> Result<Value, Problem> {
        let format = args["format"].as_str().unwrap_or("json");
        if args.get("confirmation").is_none() {
            let name = args["path"]
                .as_str()
                .map(str::to_owned)
                .unwrap_or_else(|| format!("{}.{}", Uuid::new_v4(), format));
            let mut result =
                json!({"format":format,"path":format!("Exports/{name}"),"database":p.database});
            self.preview(client, p, args, Target::Export(name), &mut result, None)?;
            return Ok(result);
        }
        let ticket = self.admit(client, p, "export_results")?;
        let result = run_background(|| Ok(self.run_export(client, p, args, sql, params, &ticket)))
            .unwrap_or(Err(Problem::OperationUnknown));
        ticket.finish_operation(&result, "Export failed");
        result
    }

    fn run_export(
        &self,
        client: Caller,
        p: &Profile,
        args: &Value,
        sql: &ReadSql<'_>,
        params: &[Value],
        ticket: &mcp::Ticket,
    ) -> Result<Value, Problem> {
        let (Target::Export(name), _) = self.consume(client, p, args, ticket)? else {
            return Err(Problem::Confirmation);
        };
        let filename = CString::new(name.as_str()).map_err(|_| Problem::Arguments)?;
        let dir = self.root.join("Exports");
        if let Err(e) = fs::DirBuilder::new().mode(0o700).create(&dir)
            && e.kind() != io::ErrorKind::AlreadyExists
        {
            return Err(Problem::OperationFailed);
        }
        let folder = fs::OpenOptions::new()
            .read(true)
            .custom_flags(libc::O_DIRECTORY | libc::O_NOFOLLOW)
            .open(&dir)
            .map_err(|_| Problem::OperationFailed)?;
        let opened = folder.metadata().map_err(|_| Problem::OperationFailed)?;
        if !private_directory(&opened)
            || !matches!(fs::symlink_metadata(dir.join(&name)), Err(e) if e.kind() == io::ErrorKind::NotFound)
        {
            return Err(Problem::OperationFailed);
        }

        let read = self.read_mcp(ticket, p, sql, params);
        ticket.check_read()?;
        read.map_err(|e| mcp::read_problem(&e))?;
        if ticket.job.store.lock().unwrap().clipped {
            return Err(Problem::TooLarge);
        }
        if !same_directory(&dir, &opened) {
            return Err(Problem::OperationFailed);
        }
        let format = args["format"].as_str().unwrap_or("json");
        let staged = Staged::new(&folder).map_err(|_| Problem::OperationFailed)?;
        let encoded = encode(&ticket.job, &staged.file, format == "csv", !client.local());
        let store = self.profiles.lock().unwrap();
        ticket.check_read()?;
        if !self.operation_current(client, &store, p) {
            return Err(Problem::NotShared);
        }
        let count = encoded.map_err(|_| Problem::OperationFailed)?;
        if !same_directory(&dir, &opened) {
            return Err(Problem::OperationFailed);
        }
        staged.publish(&filename)?;
        drop(store);
        Ok(
            json!({"preview":false,"format":format,"path":format!("Exports/{name}"),"rowsExported":count}),
        )
    }
}
