//! 表页第一次访问长字段时按原工作区、原服务身份只读一次。等待数据库时不持有结果锁。
use super::*;
use crate::{
    db::{FieldUpload, TableOrigin},
    store::CellRequest,
};
use base64::Engine;

impl State {
    /// 上传仅附着在最后一次已完成的同租约预检上。写入受理时移交所有权，不能重复提交。
    pub(super) fn upload_field(&self, r: &Value) -> Result<Value> {
        let token = field(r, "job")?;
        let id = field(r, "id")?;
        let session = field(r, "session")?;
        let job = self
            .jobs
            .lock()
            .unwrap()
            .get(token)
            .cloned()
            .context("Table field changed")?;
        ensure!(
            job.profile == id && job.session == session,
            "Table field changed"
        );
        {
            let sessions = self.sessions.lock().unwrap();
            let tab = sessions
                .get(&(id.to_owned(), session.to_owned()))
                .context("Table field changed")?;
            ensure!(
                tab.lease == field(r, "lease")?
                    && !tab.binding.readonly
                    && tab.binding.is_live()
                    && tab.latest.as_ref().is_some_and(|v| v.job == token),
                "Table field changed"
            );
        }
        {
            let mut store = job.store.lock().unwrap();
            ensure!(
                store.finished && !store.clipped && !store.session_lost && store.error.is_none(),
                "Table field changed"
            );
            store.touched = Instant::now();
        }
        let ticket = request_id(r)?;
        let offset = r["offset"].as_u64().context("Invalid upload offset")?;
        let data = field(r, "data")?;
        ensure!(data.len() <= 349_528, "Invalid upload block");
        let bytes = base64::engine::general_purpose::STANDARD.decode(data)?;
        ensure!(
            !bytes.is_empty() && bytes.len() <= 262_144,
            "Invalid upload block"
        );
        let mut slot = job.upload.lock().unwrap();
        if offset == 0 {
            ensure!(slot.is_none(), "Invalid upload offset");
            let sizes: Vec<usize> = serde_json::from_value(r["sizes"].clone())?;
            let text = r
                .get("textParameters")
                .map(|v| serde_json::from_value(v.clone()))
                .transpose()?;
            *slot = Some(FieldUpload::new(ticket, sizes, text)?);
        }
        let staged = slot.as_mut().context("Invalid upload offset")?;
        Ok(json!({"next":staged.append(ticket,offset,&bytes)?}))
    }

    pub(super) fn table_field(&self, r: &Value, peer: &UnixStream) -> Result<Value> {
        let token = field(r, "job")?;
        let page = self
            .jobs
            .lock()
            .unwrap()
            .get(token)
            .cloned()
            .context("Table field changed")?;
        let origin = page.table_origin.get().context("Table field changed")?;
        let request: CellRequest =
            serde_json::from_value(r.clone()).context("Invalid field request")?;
        let bytes = r["bytes"].as_u64().context("Invalid table field")? as usize;
        let binary = r["binary"].as_bool().context("Invalid table field")?;
        let prefix = field(r, "prefix")?;
        ensure!(prefix.len() <= 172, "Invalid table field");
        let prefix = base64::engine::general_purpose::STANDARD.decode(prefix)?;
        let _load = page.field_read.lock().unwrap();
        {
            let mut store = page.store.lock().unwrap();
            if !store.needs_field(request, bytes)? {
                return store.cell(request);
            }
        }
        let (mut p, password, audit) = {
            let profiles = self.profiles.lock().unwrap();
            let live = profiles
                .live
                .get(&page.profile)
                .context("Workspace expired")?;
            ensure!(
                live.source
                    .as_ref()
                    .is_none_or(|s| s.current.load(Ordering::Acquire)),
                "Table field changed"
            );
            let (p, password) = Self::resolve(&profiles, &page.profile, false)?;
            let audit = live
                .source
                .as_ref()
                .map_or(&page.profile, |s| &s.id)
                .clone();
            (p, password, audit)
        };
        if let TableOrigin::MySql(_, db) = origin {
            p.database.clone_from(db);
            p.databases.clear();
        }
        p.readonly = true;
        let sql = crate::policy::desktop_read(field(r, "sql")?, p.is_sqlite())?;
        let job = Job::new(page.profile.clone(), String::new(), 2_000_000)?;
        {
            let mut reads = self.reads.lock().unwrap();
            reads.retain(|read| read.strong_count() > 0);
            reads.push(Arc::downgrade(&job));
        }
        job.store.lock().unwrap().enable_field_read()?;
        let current = || {
            ensure!(
                self.profiles
                    .lock()
                    .unwrap()
                    .live
                    .get(&page.profile)
                    .is_some_and(|e| e
                        .source
                        .as_ref()
                        .is_none_or(|s| s.current.load(Ordering::Acquire))),
                "Table field changed"
            );
            ensure!(
                !job.cancel.load(Ordering::Acquire)
                    && !transport::disconnected(peer)
                    && self
                        .jobs
                        .lock()
                        .unwrap()
                        .get(token)
                        .is_some_and(|j| Arc::ptr_eq(j, &page)),
                "Table field changed"
            );
            Ok::<_, anyhow::Error>(())
        };
        current()?;
        let result = (|| {
            let mut link = Link::open(&p, password, LinkUse::Session)?;
            ensure!(
                link.table_origin(&p).as_ref() == Some(origin),
                "Table field changed"
            );
            link.check_database(&p.database)?;
            current()?;
            link.read_table_field(&sql, &job)?;
            current()?;
            page.store.lock().unwrap().cache_field(
                request,
                &job.store.lock().unwrap(),
                bytes,
                binary,
                &prefix,
            )
        })();
        self.log(AuditEvent::local(&audit, "query", result.is_ok()));
        result?;
        page.store.lock().unwrap().cell(request)
    }
}
