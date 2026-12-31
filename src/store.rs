mod cache;
pub(crate) mod logical;
pub(crate) mod projection;

use anyhow::{Context, Result, ensure};
use serde_json::{Value, json};
use std::{borrow::Cow, collections::HashMap, time::Instant};
pub type Row = Vec<Option<String>>;
/// Block-local row, column and whether the stored value still needs encoding.
pub type BinaryMark = (usize, usize, bool);

#[derive(Clone, Copy, serde::Deserialize)]
pub(crate) struct CellRequest {
    set: usize,
    page: usize,
    row: usize,
    column: usize,
    offset: usize,
    length: usize,
}

#[derive(Clone, Copy, serde::Serialize)]
#[serde(rename_all = "camelCase")]
pub(crate) enum CellFormat {
    Text,
    EncodedText,
    Binary,
}

#[derive(serde::Serialize)]
struct DeferredCell {
    row: usize,
    column: usize,
    kind: CellFormat,
    bytes: usize,
    #[serde(skip_serializing_if = "Option::is_none")]
    preview: Option<String>,
    #[serde(skip)]
    position: u64,
}

struct Chunk {
    position: u64,
    len: usize,
    first: usize,
}

struct Set {
    deferred: HashMap<usize, Vec<DeferredCell>>,
    names: Vec<String>,
    chunks: Vec<Chunk>,
    // 查询没有影响行数；写入即使返回结果集也可能明确影响零行。
    affected: Option<u64>,
    count: usize,
    widest: usize,
    non_finite: bool,
}
/// 只发布完整数据块。普通结果按每块首行定位，不建立逐行索引。
pub struct Store {
    /// 仅在单条 USE 成功并回读实际目标后，随桌面终态返回。
    pub(crate) database: Option<String>,
    cache: cache::Cache,
    mcp_pages: bool,
    typed_pages: bool,
    defer_cells: bool,
    table_cells: bool,
    pub(crate) single_field: bool,
    loaded_fields: HashMap<(usize, usize, usize), DeferredCell>,
    pending_cells: Vec<DeferredCell>,
    sets: Vec<Set>,
    projection: Option<projection::Index>,
    bytes: u64,
    pub started: Instant,
    pub touched: Instant,
    pub finished: bool,
    /// Sampled on this job's connection after the last result, before profiling.
    pub(crate) transaction_active: Option<bool>,
    /// Only the terminal refreshes this state on the original link after an error.
    pub(crate) transaction_rechecked: bool,
    /// MySQL's post-execution mode. Independent of transaction_active.
    pub(crate) auto_commit: Option<bool>,
    /// Legacy hint for writable MySQL commands, sampled before dispatch.
    pub(crate) manual_commit: bool,
    /// Bound to this job and exposed only by an explicit, successful typed read.
    pub(crate) analysis: Option<crate::profiler::Report>,
    pub(crate) session_lost: bool,
    /// 发送已开始但没有收到完整的数据库回执，不能推断语句未执行。
    pub(crate) outcome_unknown: bool,
    pub error: Option<String>,
    pub elapsed: u128,
    pub clipped: bool,
    pub limit: usize,
    pub total: usize,
}
impl Store {
    pub fn new(limit: usize) -> Result<Self> {
        Ok(Self {
            cache: cache::Cache::default(),
            mcp_pages: false,
            typed_pages: true,
            defer_cells: false,
            table_cells: false,
            single_field: false,
            loaded_fields: HashMap::new(),
            pending_cells: Vec::new(),
            sets: vec![],
            projection: None,
            bytes: 0,
            started: Instant::now(),
            touched: Instant::now(),
            finished: false,
            transaction_active: None,
            transaction_rechecked: false,
            auto_commit: None,
            manual_commit: false,
            database: None,
            analysis: None,
            session_lost: false,
            outcome_unknown: false,
            error: None,
            elapsed: 0,
            clipped: false,
            limit,
            total: 0,
        })
    }
    pub(crate) fn set_mysql_status(&mut self, flags: mysql::consts::StatusFlags) -> bool {
        use mysql::consts::StatusFlags;
        let active = flags.intersects(
            StatusFlags::SERVER_STATUS_IN_TRANS | StatusFlags::SERVER_STATUS_IN_TRANS_READONLY,
        );
        self.transaction_active = Some(active);
        self.auto_commit = Some(flags.contains(StatusFlags::SERVER_STATUS_AUTOCOMMIT));
        active
    }

    /// Synchronous CLI/MCP reads never serve typed pages. Keep their original
    /// encoded representation so type metadata does not consume the 4 MiB quota.
    pub fn rows_only(&mut self) -> Result<()> {
        ensure!(
            self.sets.is_empty() && !self.defer_cells,
            "Cannot change a published result format"
        );
        self.typed_pages = false;
        Ok(())
    }

    /// 仅已授权的 MCP 自定义查询使用分页缓存。桌面任务和同步元数据沿用自己的预算。
    pub(crate) fn enable_mcp_pages(&mut self) -> Result<()> {
        self.rows_only()?;
        self.mcp_pages = true;
        Ok(())
    }

    pub(crate) fn full_mcp_page_cache(&self) -> bool {
        self.mcp_pages && self.clipped
    }

    /// 恰好填满时当前集合仍完整，但没有空间再发起下一条批量查询。
    pub(crate) fn mcp_budget_exhausted(&self) -> bool {
        self.clipped || self.total == self.limit || self.bytes == self.byte_limit()
    }

    fn byte_limit(&self) -> u64 {
        if self.mcp_pages {
            64 << 20
        } else if self.limit <= 50_000 && !self.single_field {
            4 << 20
        } else {
            512 << 20
        }
    }
    /// Only regular desktop jobs can opt into deferred cells before execution.
    pub(crate) fn enable_deferred(&mut self) -> Result<()> {
        ensure!(
            self.typed_pages && self.sets.is_empty() && self.limit > 50_000,
            "Invalid deferred result"
        );
        self.defer_cells = true;
        Ok(())
    }

    pub(crate) fn enable_table_cells(&mut self) -> Result<()> {
        self.enable_deferred()?;
        self.table_cells = true;
        Ok(())
    }

    pub(crate) fn enable_field_read(&mut self) -> Result<()> {
        self.enable_deferred()?;
        self.single_field = true;
        self.limit = 2;
        Ok(())
    }

    /// Leave room in the 4 MiB inline row for Base64, fixed-width scalars and prefixes.
    pub(crate) fn inline_limit(&self, width: usize) -> usize {
        if self.single_field {
            return 1;
        }
        if !self.defer_cells {
            return usize::MAX;
        }
        ((2 << 20) / width.max(1)).clamp(1, 128 << 10)
    }

    fn append(&mut self, data: Cow<'_, [u8]>) -> Result<u64> {
        let budget = self.byte_limit();
        let position = self.bytes;
        ensure!(
            data.len() as u64 <= budget - position,
            "结果超出缓存上限，请缩小查询范围"
        );
        let len = data.len();
        self.cache.append(position, data)?;
        self.bytes += len as u64;
        Ok(position)
    }

    /// The single writer stages bytes before completing its row. No reader
    /// can resolve a coordinate until push_marked publishes the whole batch.
    pub(crate) fn stage_cell(
        &mut self,
        row: usize,
        column: usize,
        data: &[u8],
        kind: CellFormat,
    ) -> Result<()> {
        ensure!(
            self.defer_cells && !data.is_empty() && !self.sets.is_empty(),
            "Invalid deferred cell"
        );
        if row >= self.limit.saturating_sub(self.total) {
            return Ok(());
        }
        let position = self.append(Cow::Borrowed(data))?;
        // 表格随标记带回短预览，避免悬停或滚动逐格读取。只截取完整 UTF-8 字符。
        let preview = if self.table_cells && matches!(kind, CellFormat::Text) {
            let prefix = &data[..data.len().min(128)];
            let end = std::str::from_utf8(prefix).map_or_else(|e| e.valid_up_to(), str::len);
            Some(std::str::from_utf8(&prefix[..end])?.to_owned())
        } else {
            None
        };
        self.pending_cells.push(DeferredCell {
            row,
            column,
            kind,
            preview,
            bytes: data.len(),
            position,
        });
        Ok(())
    }

    /// A partial write can extend the file even when append() returns an error.
    /// Only the last published page end is a safe rollback boundary.
    pub(crate) fn discard_unpublished(&mut self) -> Result<()> {
        self.pending_cells.clear();
        let end = self
            .sets
            .iter()
            .rev()
            .find_map(|set| set.chunks.last())
            .map_or(0, |chunk| chunk.position + chunk.len as u64);
        self.cache.truncate(end)?;
        self.bytes = end;
        Ok(())
    }

    fn find_cell(&self, request: CellRequest) -> Option<&DeferredCell> {
        if request.set == 0
            && let Some(cell) = self
                .loaded_fields
                .get(&(request.page, request.row, request.column))
        {
            return Some(cell);
        }
        self.sets
            .get(request.set)?
            .deferred
            .get(&request.page)?
            .iter()
            .find(|item| item.row == request.row && item.column == request.column)
    }

    /// 只对已发布的空占位补读，普通 SQL 结果不能因此触发数据库访问。
    pub(crate) fn needs_field(&mut self, request: CellRequest, bytes: usize) -> Result<bool> {
        ensure!(
            self.table_cells
                && self.finished
                && self.error.is_none()
                && !self.clipped
                && self.sets.len() == 1
                && request.set == 0
                && (1..=262144).contains(&request.length)
                && request.offset < bytes,
            "Invalid table field"
        );
        if let Some(cell) = self.find_cell(request) {
            ensure!(bytes == cell.bytes, "Invalid table field");
            return Ok(false);
        }
        let page = self.read_page(0, request.page, true)?;
        ensure!(
            page["rows"]
                .get(request.row)
                .and_then(|r| r.get(request.column))
                == Some(&Value::Null),
            "Invalid table field"
        );
        ensure!(
            bytes as u64 <= self.byte_limit() - self.bytes,
            "结果超出缓存上限，请缩小查询范围"
        );
        Ok(true)
    }

    pub(crate) fn cache_field(
        &mut self,
        request: CellRequest,
        source: &Self,
        bytes: usize,
        binary: bool,
        prefix: &[u8],
    ) -> Result<()> {
        const CHANGED: &str = "Table field changed";
        ensure!(
            source.total == 1 && source.sets.len() == 1 && source.sets[0].names.len() == 1,
            CHANGED
        );
        let value = source.sets[0]
            .deferred
            .get(&0)
            .and_then(|cells| cells.first())
            .context(CHANGED)?;
        ensure!(
            value.bytes == bytes && matches!(value.kind, CellFormat::Binary) == binary,
            CHANGED
        );
        ensure!(
            prefix.len() == bytes.min(128)
                && source.cache.read(value.position, prefix.len())?.as_ref() == prefix,
            CHANGED
        );
        let position = self.bytes;
        // 大字段分块转入原表缓存，避免从匿名文件再次整格分配。失败只回收本次尾部。
        ensure!(
            bytes as u64 <= self.byte_limit() - position,
            "结果超出缓存上限，请缩小查询范围"
        );
        if let Err(error) = self
            .cache
            .copy_value(position, &source.cache, value.position, bytes)
        {
            self.cache.truncate(position)?;
            return Err(error);
        }
        self.bytes += bytes as u64;
        self.loaded_fields.insert(
            (request.page, request.row, request.column),
            DeferredCell {
                row: request.row,
                column: request.column,
                kind: value.kind,
                bytes,
                position,
                preview: None,
            },
        );
        Ok(())
    }

    /// A request names a cell, never a file position. Even the last chunk
    /// is bounded to the original value and cannot include an adjacent cell.
    pub(crate) fn cell(&mut self, request: CellRequest) -> Result<Value> {
        use base64::Engine;
        ensure!(
            (1..=262_144).contains(&request.length),
            "Invalid cell length"
        );
        let cell = self.find_cell(request).context("Cell unavailable")?;
        ensure!(request.offset < cell.bytes, "Invalid cell offset");
        let chunk = self.cache.read(
            cell.position + request.offset as u64,
            request.length.min(cell.bytes - request.offset),
        )?;
        let bytes = cell.bytes;
        self.touched = Instant::now();
        Ok(json!({"offset":request.offset,"bytes":bytes,
            "data":base64::engine::general_purpose::STANDARD.encode(chunk)}))
    }

    pub(crate) fn has_results(&self) -> bool {
        !self.sets.is_empty()
    }

    /// 多语句结果可能含已回滚的写入，不能相加；SELECT 返回的行数也不是影响行数。
    pub(crate) fn audit_affected(&self) -> Option<u64> {
        let [set] = self.sets.as_slice() else {
            return None;
        };
        if self.outcome_unknown || self.transaction_active == Some(true) || self.manual_commit {
            return None;
        }
        set.affected
    }

    pub fn begin(&mut self, names: Vec<String>, affected: u64) -> Result<()> {
        ensure!(self.pending_cells.is_empty(), "Incomplete result batch");
        ensure!(self.sets.len() < 128, "结果集超过 128 个");
        self.sets.push(Set {
            affected: (names.is_empty() || affected > 0).then_some(affected),
            names,
            chunks: vec![],
            deferred: HashMap::new(),
            count: 0,
            widest: 0,
            non_finite: false,
        });
        Ok(())
    }
    /// SQLite 无穷值可以查看，但不能作为普通数值拼接 SQL 或用作编辑键。
    pub(crate) fn mark_non_finite(&mut self) -> Result<()> {
        self.sets
            .last_mut()
            .context("Missing result set")?
            .non_finite = true;
        Ok(())
    }

    /// SQLite 的 RETURNING 只有在结果读完后才有最终影响行数。
    pub(crate) fn finish_returning(&mut self, affected: u64) -> Result<()> {
        self.sets.last_mut().context("Missing result set")?.affected = Some(affected);
        Ok(())
    }

    #[cfg(test)]
    fn push(&mut self, rows: Vec<Row>) -> Result<()> {
        self.push_marked(rows, Vec::new(), Vec::new())
    }
    /// Coordinates are local to this published block, including for mixed
    /// SQLite columns. Do not infer a BLOB from a user-supplied text prefix.
    pub fn push_marked(
        &mut self,
        mut rows: Vec<Row>,
        mut binary: Vec<BinaryMark>,
        mut sqlite_types: Vec<String>,
    ) -> Result<()> {
        let mut pending = std::mem::take(&mut self.pending_cells);
        if rows.is_empty() || self.full_mcp_page_cache() {
            return Ok(());
        }
        if self.total + rows.len() > self.limit {
            rows.truncate(self.limit - self.total);
            self.clipped = true;
        }
        if rows.is_empty() {
            return Ok(());
        }
        let mut block = if self.typed_pages {
            binary.retain(|(row, _, _)| *row < rows.len());
            sqlite_types.truncate(rows.len());
            serde_json::to_vec(&(&rows, binary, sqlite_types))?
        } else {
            serde_json::to_vec(&rows)?
        };
        if self.mcp_pages && block.len() as u64 > self.byte_limit() - self.bytes {
            // 仅最后一个块需要计算精确的 JSON 行边界。截断后不再追加后面更小的行。
            self.clipped = true;
            let available = self.byte_limit() - self.bytes;
            let mut used = 2;
            let mut keep = 0;
            for row in &rows {
                used += serde_json::to_vec(row)?.len() as u64 + u64::from(keep > 0);
                if used > available {
                    break;
                }
                keep += 1;
            }
            if keep == 0 {
                return Ok(());
            }
            rows.truncate(keep);
            block = serde_json::to_vec(&rows)?;
        }
        let len = block.len();
        let position = self.append(Cow::Owned(block))?;
        let s = self.sets.last_mut().context("Missing result set")?;
        pending.retain(|cell| cell.row < rows.len());
        if !pending.is_empty() {
            s.deferred.insert(s.chunks.len(), pending);
        }
        // 小块即使只含一行也不会触及宽页保护，避免窄表重复遍历所有字段。
        if len > 4096 && len > s.widest {
            for row in &rows {
                s.widest = s.widest.max(row.iter().flatten().map(String::len).sum());
            }
        }
        s.chunks.push(Chunk {
            position,
            len,
            first: s.count,
        });
        s.count += rows.len();
        self.total += rows.len();
        Ok(())
    }
    pub fn page(&mut self, idx: usize, p: usize) -> Result<Value> {
        self.read_page(idx, p, false)
    }

    pub fn desktop_page(
        &mut self,
        idx: usize,
        p: usize,
        typed: bool,
        include_analysis: bool,
    ) -> Result<Value> {
        let mut result = self.read_page(idx, p, typed)?;
        self.desktop_status(
            &mut result,
            typed,
            include_analysis
                && idx == 0
                && self.sets.first().is_some_and(|s| p < s.chunks.len().max(1)),
        )?;
        Ok(result)
    }

    fn desktop_status(
        &self,
        result: &mut Value,
        typed: bool,
        include_analysis: bool,
    ) -> Result<()> {
        if typed && self.finished && self.session_lost {
            result["sessionLost"] = json!(true);
            if self.outcome_unknown {
                result["outcomeUnknown"] = json!(true);
            }
        }
        if include_analysis
            && typed
            && self.finished
            && self.error.is_none()
            && self.sets.len() == 1
            && let Some(analysis) = &self.analysis
        {
            result["analysis"] = serde_json::to_value(analysis)?;
        }
        Ok(())
    }

    fn header(&mut self, idx: usize, p: usize, typed: bool) -> Result<Value> {
        ensure!(!typed || self.typed_pages, "No cell types for this result");
        self.touched = Instant::now();
        let mut result = json!({"done":self.finished,"error":self.error,"sets":self.sets.len(),"total":self.total,"truncated":self.clipped,"ms":if self.finished{self.elapsed}else{self.started.elapsed().as_millis()}});
        if typed
            && self.finished
            && self.error.is_none()
            && !self.session_lost
            && let Some(database) = &self.database
        {
            result["sessionDatabase"] = json!(database);
        }
        if typed && self.finished && self.manual_commit {
            result["manualCommit"] = json!(true);
        }
        if typed
            && self.finished
            && (self.error.is_none() || self.transaction_rechecked)
            && !self.session_lost
            && let Some(active) = self.transaction_active
        {
            result["transactionActive"] = json!(active);
            if let Some(autocommit) = self.auto_commit {
                result["autoCommit"] = json!(autocommit);
            }
        }
        if let Some(s) = self.sets.get(idx) {
            result["columns"] = json!(s.names);
            result["affected"] = json!(s.affected.unwrap_or(0));
            result["count"] = json!(s.count);
            result["pages"] = json!(s.chunks.len());
            result["page"] = json!(p);
            result["rows"] = json!([]);
            if typed {
                if s.non_finite {
                    result["nonFinite"] = json!(true);
                }
                result["binaryCells"] = json!([]);
                if self.defer_cells {
                    result["inlineLimit"] = json!(self.inline_limit(s.names.len()));
                }
            }
        }
        Ok(result)
    }

    pub fn read_page(&mut self, idx: usize, p: usize, typed: bool) -> Result<Value> {
        let mut result = self.header(idx, p, typed)?;
        if let Some(s) = self.sets.get(idx) {
            if let Some(cells) = s.deferred.get(&p) {
                ensure!(typed, "Use a typed page to read deferred cells");
                result["deferredCells"] = json!(cells);
            }
            if let Some(chunk) = s.chunks.get(p) {
                let data = self.cache.read(chunk.position, chunk.len)?;
                if !self.typed_pages {
                    result["rows"] = serde_json::from_slice(&data)?;
                    return Ok(result);
                }
                let (mut rows, marks, types): (Value, Vec<BinaryMark>, Vec<String>) =
                    serde_json::from_slice(&data)?;
                if typed {
                    use base64::Engine;
                    let mut positions = Vec::with_capacity(marks.len());
                    for (row, col, encode) in marks {
                        if encode {
                            let raw = rows[row][col].as_str().context("Invalid binary cell")?;
                            let value = base64::engine::general_purpose::STANDARD.encode(raw);
                            rows[row][col] = Value::String(format!("base64:{value}"));
                        }
                        positions.push((row, col));
                    }
                    result["binaryCells"] = json!(positions);
                    if !types.is_empty() {
                        result["sqliteTypes"] = json!(types);
                    }
                }
                result["rows"] = rows;
            }
        }
        Ok(result)
    }
    /// Read consecutive published chunks from one result. A large individual
    /// chunk is returned alone. nextPage never skips an unpublished chunk.
    pub fn window(&mut self, set: usize, start: usize, take: usize) -> Result<Value> {
        ensure!((1..=16).contains(&take), "Invalid page count");
        let mut result = self.page(set, start)?;
        let mut cursor = start;
        let mut bytes = 0;
        for _ in 0..take {
            let Some(&Chunk { len, .. }) = self.sets.get(set).and_then(|s| s.chunks.get(cursor))
            else {
                break;
            };
            if cursor != start {
                if bytes + len > 1 << 20 {
                    break;
                }
                let mut next = self.page(set, cursor)?;
                if let (Some(rows), Some(more)) =
                    (result["rows"].as_array_mut(), next["rows"].as_array_mut())
                {
                    rows.append(more);
                }
            }
            bytes += len;
            cursor += 1;
        }
        result["nextPage"] = json!(cursor);
        Ok(result)
    }
    pub fn all(&mut self) -> Result<Value> {
        let mut r = self.page(0, 0)?;
        for p in 1..self.sets.first().map_or(0, |s| s.chunks.len()) {
            if let Some(rows) = self.page(0, p)?["rows"].as_array_mut() {
                r["rows"].as_array_mut().unwrap().append(rows)
            }
        }
        Ok(r)
    }

    /// MCP 分页复用已完成的结果。只解码和请求范围相交的数据块，不重新执行 SQL。
    pub(crate) fn mcp_page(&mut self, offset: usize, take: usize) -> Result<Value> {
        self.mcp_set_page(0, offset, take, 4 << 20)
    }

    /// 批量任务共享行数与缓存字节上限，分页坐标仅在选中的结果集内有效。
    pub(crate) fn mcp_set_page(
        &mut self,
        idx: usize,
        offset: usize,
        take: usize,
        budget: usize,
    ) -> Result<Value> {
        let mut result = self.header(idx, 0, false)?;
        let set = self.sets.get(idx).context("Missing query result")?;
        let mut index = set
            .chunks
            .partition_point(|c| c.first <= offset)
            .saturating_sub(1);
        let end = offset.saturating_add(take).min(set.count);
        let mut row = offset;
        let mut bytes = 0;
        while row < end {
            let Chunk { first, len, .. } = self.sets[idx].chunks[index];
            // 单个宽块独立交付。其余页以编码字节和行数中先到者为准。
            if bytes != 0 && bytes + len > budget {
                break;
            }
            bytes += len;
            let mut block = self.page(idx, index)?;
            let rows = block["rows"].as_array_mut().context("Invalid row data")?;
            let size = (end - row).min(rows.len() - (row - first));
            ensure!(size > 0, "Invalid row count");
            result["rows"]
                .as_array_mut()
                .unwrap()
                .extend(rows.drain(row - first..row - first + size));
            row += size;
            index += 1;
        }
        Ok(result)
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn audit_reports_only_known_single_statement_counts() -> Result<()> {
        let mut query = Store::new(1)?;
        query.begin(vec!["n".into()], 0)?;
        assert_eq!(query.audit_affected(), None);
        query.finish_returning(3)?;
        assert_eq!(query.audit_affected(), Some(3));
        let mut write = Store::new(1)?;
        write.begin(vec![], 0)?;
        assert_eq!(write.audit_affected(), Some(0));
        write.transaction_active = Some(true);
        assert_eq!(write.audit_affected(), None);
        write.transaction_active = Some(false);
        write.outcome_unknown = true;
        assert_eq!(write.audit_affected(), None);
        Ok(())
    }

    #[test]
    fn unknown_outcome_requires_lost_typed_desktop_completion() -> Result<()> {
        let mut s = Store::new(1)?;
        s.session_lost = true;
        s.outcome_unknown = true;
        let pending = s.desktop_page(0, 0, true, false)?;
        assert!(pending.get("sessionLost").is_none() && pending.get("outcomeUnknown").is_none());
        s.finished = true;
        s.error = Some("offline".into());
        let lost = s.desktop_page(0, 0, true, false)?;
        assert_eq!(lost["sessionLost"], true);
        assert_eq!(lost["outcomeUnknown"], true);
        let plain = s.desktop_page(0, 0, false, false)?;
        assert!(plain.get("outcomeUnknown").is_none());
        assert!(s.page(0, 0)?.get("outcomeUnknown").is_none());
        s.session_lost = false;
        let connected = s.desktop_page(0, 0, true, false)?;
        assert!(connected.get("outcomeUnknown").is_none());
        Ok(())
    }

    #[test]
    fn transaction_state_requires_successful_typed_completion() -> Result<()> {
        let mut s = Store::new(1)?;
        s.transaction_active = Some(true);
        s.auto_commit = Some(false);
        assert!(s.read_page(0, 0, true)?.get("autoCommit").is_none());
        assert!(s.read_page(0, 0, true)?.get("transactionActive").is_none());
        s.finished = true;
        s.error = Some("stopped".into());
        assert!(s.read_page(0, 0, true)?.get("transactionActive").is_none());
        s.error = None;
        s.session_lost = true;
        let lost = s.desktop_page(0, 0, true, false)?;
        assert!(lost.get("transactionActive").is_none() && lost.get("autoCommit").is_none());
        s.session_lost = false;
        assert!(s.page(0, 0)?.get("autoCommit").is_none());
        assert_eq!(s.read_page(0, 0, true)?["autoCommit"], false);
        assert!(s.page(0, 0)?.get("transactionActive").is_none());
        assert_eq!(s.read_page(0, 0, true)?["transactionActive"], true);
        Ok(())
    }

    #[test]
    fn synchronous_reads_preserve_legacy_capacity() -> Result<()> {
        let mut s = Store::new(50_000)?;
        s.rows_only()?;
        s.begin(vec!["name".into(); 8], 0)?;
        for _ in 0..200 {
            s.push_marked(
                vec![vec![Some("1234567".to_owned()); 8]; 250],
                vec![],
                vec!["tttttttt".into(); 250],
            )?;
        }
        assert_eq!(s.total, 50_000);
        assert_eq!(s.bytes, 4_100_200);
        assert_eq!(s.page(0, 199)?["rows"][249][7], "1234567");
        assert!(s.read_page(0, 0, true).is_err());
        assert!(s.rows_only().is_err());
        Ok(())
    }
    #[test]
    fn exact_mcp_budget_stops_next_set_without_clipping_this_one() -> Result<()> {
        let mut s = Store::new(50_000)?;
        s.enable_mcp_pages()?;
        s.begin(vec!["n".into()], 0)?;
        let rows = vec![vec![Some("42".into())]];
        s.bytes = s.byte_limit() - serde_json::to_vec(&rows)?.len() as u64;
        assert!(!s.mcp_budget_exhausted());
        s.push(rows)?;
        assert!(s.mcp_budget_exhausted());
        assert!(!s.clipped);
        assert_eq!(s.total, 1);
        Ok(())
    }

    #[test]
    fn independent_result_sets_share_a_row_limit() -> Result<()> {
        let mut s = Store::new(3)?;
        s.begin(vec!["a".into()], 0)?;
        s.push(vec![vec![None], vec![Some(String::new())]])?;
        s.begin(vec!["b".into()], 2)?;
        s.push(vec![
            vec![Some("base64:AA==".into())],
            vec![Some("ignored".into())],
        ])?;
        s.push(vec![vec![None]])?;
        assert_eq!(s.page(0, 0)?["rows"], json!([[null], [""]]));
        let second = s.page(1, 0)?;
        assert_eq!(second["rows"], json!([["base64:AA=="]]));
        assert_eq!(second["affected"], 2);
        assert_eq!(second["truncated"], true);
        assert_eq!(second["total"], 3);
        assert_eq!(s.page(1, 1)?["rows"], json!([]));
        assert_eq!(s.page(0, 0)?["rows"], json!([[null], [""]]));
        Ok(())
    }
    #[test]
    fn cache_rejects_oversize_before_appending() -> Result<()> {
        let mut s = Store::new(100)?;
        s.begin(vec![], 0)?;
        s.push(vec![vec![None]])?;
        assert!(s.push(vec![vec![Some("x".repeat(4 << 20))]]).is_err());
        assert_eq!(s.total, 1);
        assert_eq!(s.page(0, 0)?["rows"], json!([[null]]));
        for _ in 1..128 {
            s.begin(vec![], 0)?;
        }
        assert!(s.begin(vec![], 0).is_err());
        assert_eq!(s.page(0, 0)?["sets"], 128);
        Ok(())
    }
    #[test]
    fn windows_do_not_skip_unpublished_or_large_chunks() -> Result<()> {
        let mut s = Store::new(100)?;
        assert_eq!(s.window(0, 0, 4)?["nextPage"], 0);
        s.begin(vec!["n".into()], 0)?;
        for n in 1..=4 {
            s.push(vec![vec![Some(n.to_string())]])?;
        }
        let first = s.window(0, 0, 2)?;
        assert_eq!(first["rows"], json!([["1"], ["2"]]));
        assert_eq!(first["nextPage"], 2);
        assert_eq!(s.window(0, 2, 16)?["nextPage"], 4);
        assert_eq!(s.window(0, 4, 8)?["nextPage"], 4);
        s.push(vec![vec![Some("x".repeat(1 << 20))]])?;
        s.push(vec![vec![Some("tail".into())]])?;
        assert_eq!(s.window(0, 2, 16)?["nextPage"], 4);
        assert_eq!(s.window(0, 4, 16)?["nextPage"], 5);
        assert_eq!(s.window(0, 5, 16)?["rows"], json!([["tail"]]));
        assert!(s.window(0, 0, 17).is_err());
        assert!(s.window(0, 0, 0).is_err());
        Ok(())
    }
    #[test]
    fn staged_values_are_scoped_to_published_rows() -> Result<()> {
        let mut s = Store::new(50_000)?;
        assert!(s.enable_deferred().is_err());
        let mut s = Store::new(50_001)?;
        s.enable_deferred()?;
        assert!(s.rows_only().is_err());
        s.begin(vec!["n".into()], 0)?;
        s.total = s.limit - 1;
        let request = |row, offset| CellRequest {
            set: 0,
            page: 0,
            row,
            column: 0,
            offset,
            length: 262_144,
        };
        s.stage_cell(0, 0, b"first", CellFormat::Text)?;
        s.stage_cell(1, 0, b"skipped", CellFormat::Text)?;
        assert_eq!(s.bytes, 5);
        assert!(s.cell(request(0, 0)).is_err());
        assert!(s.begin(vec![], 0).is_err());
        s.push(vec![vec![Some("".into())]; 2])?;
        let page = s.read_page(0, 0, true)?;
        assert_eq!(
            page["deferredCells"],
            json!([{"row":0,"column":0,"bytes":5,"kind":"text"}])
        );
        assert!(s.clipped);
        assert!(s.page(0, 0).is_err());
        assert!(s.window(0, 0, 1).is_err());
        assert!(s.cell(request(1, 0)).is_err());
        assert!(s.cell(request(0, usize::MAX)).is_err());
        assert_eq!(s.cell(request(0, 4))?["data"], "dA==");
        Ok(())
    }
    #[test]
    fn deferred_and_inline_bytes_share_the_store_budget() -> Result<()> {
        let mut s = Store::new(100_000)?;
        s.enable_deferred()?;
        s.begin(vec!["payload".into()], 0)?;
        s.push(vec![vec![Some("ok".into())]])?;
        let end = s.bytes;
        s.bytes = (512 << 20) - 2;
        assert!(s.stage_cell(0, 0, b"bad", CellFormat::Binary).is_err());
        assert!(s.pending_cells.is_empty());
        s.stage_cell(0, 0, b"ok", CellFormat::Binary)?;
        assert!(s.push(vec![vec![Some("".into())]]).is_err());
        assert!(s.read_page(0, 1, true)?.get("deferredCells").is_none());
        s.discard_unpublished()?;
        assert_eq!(s.bytes, end);
        assert_eq!(s.cache.len()?, end);
        s.begin(vec!["another".into()], 0)?;
        s.stage_cell(0, 0, b"unpublished", CellFormat::Text)?;
        s.discard_unpublished()?;
        assert!(s.pending_cells.is_empty());
        assert_eq!(s.cache.len()?, end);
        assert_eq!(s.page(0, 0)?["rows"], json!([["ok"]]));
        Ok(())
    }
    #[test]
    fn concurrent_paging() -> Result<()> {
        let mut s = Store::new(3)?;
        s.begin(vec!["n".into()], 0)?;
        s.push(vec![vec![None]])?;
        assert!(s.page(0, 0)?["rows"][0][0].is_null());
        s.push(vec![vec![Some("甲".into())]; 3])?;
        assert_eq!(s.page(0, 1)?["rows"][0][0], "甲");
        assert_eq!(s.total, 3);
        assert!(s.clipped);
        Ok(())
    }
}
