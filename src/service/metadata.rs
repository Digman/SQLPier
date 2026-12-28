//! 只供桌面运行连接使用。只接受对象坐标和固定分区，不接收 SQL，也不借用标签事务。
use super::*;
use serde::Deserialize;

const IDLE: Duration = Duration::from_secs(60);
const LIMIT: usize = 2;

struct Idle {
    id: String,
    seen: Instant,
    link: Link,
}

#[derive(Default)]
pub(super) struct Pool {
    idle: VecDeque<Idle>,
    busy: HashSet<String>,
    generation: u64,
}

// 借出期间不持有注册表锁。即使驱动报错或 panic，后续请求也不会一直处于忙状态。
struct Borrowed<'a> {
    pool: &'a Mutex<Pool>,
    id: &'a str,
    generation: u64,
}

impl Drop for Borrowed<'_> {
    fn drop(&mut self) {
        self.pool.lock().unwrap().busy.remove(self.id);
    }
}

impl Pool {
    fn take(&mut self, id: &str) -> Option<Idle> {
        let position = self.idle.iter().position(|slot| slot.id == id)?;
        self.idle.remove(position)
    }

    pub(super) fn remaining(&self) -> Option<Duration> {
        self.idle
            .front()
            .map(|s| IDLE.saturating_sub(s.seen.elapsed()))
    }
}

#[derive(serde::Deserialize)]
#[serde(deny_unknown_fields)]
struct Read<'a> {
    op: &'a str,
    id: &'a str,
    revision: u64,
    database: &'a str,
    table: &'a str,
    view: bool,
    kind: &'a str,
}

impl Read<'_> {
    fn sql(&self, profile: &Profile) -> Result<String> {
        ensure!(
            operation(self.op) == "schemaRead"
                && self.id == profile.id
                && profile.is_live()
                && self.revision == profile.revision
                && profile.sqlite.is_empty()
                && (profile.database.is_empty()
                    || self.database == profile.database
                    || profile.databases.iter().any(|d| d == self.database)),
            "Invalid schema target"
        );
        for name in [self.database, self.table] {
            ensure!(
                (1..=64).contains(&name.chars().count()) && !name.contains(['\0', '\\']),
                "Invalid schema name"
            );
        }
        let target = format!(
            "`{}`.`{}`",
            self.database.replace('`', "``"),
            self.table.replace('`', "``")
        );
        let db = self.database.replace('\'', "''");
        let table = self.table.replace('\'', "''");
        Ok(match self.kind {
            "fields" => format!("SHOW FULL COLUMNS FROM {target}"),
            "columns" => format!("SHOW COLUMNS FROM {target}"),
            "indexes" => format!("SHOW INDEX FROM {target}"),
            "ddl" if self.view => format!("SHOW CREATE VIEW {target}"),
            "ddl" => format!("SHOW CREATE TABLE {target}"),
            "comment" => format!(
                "SELECT TABLE_COMMENT FROM information_schema.TABLES WHERE TABLE_SCHEMA='{db}' AND TABLE_NAME='{table}' AND TABLE_TYPE='BASE TABLE'"
            ),
            "keys" => format!(
                "SELECT CONSTRAINT_NAME,COLUMN_NAME,REFERENCED_TABLE_NAME,REFERENCED_COLUMN_NAME FROM information_schema.KEY_COLUMN_USAGE WHERE TABLE_SCHEMA='{db}' AND TABLE_NAME='{table}' AND REFERENCED_TABLE_NAME IS NOT NULL"
            ),
            "references" => format!(
                "SELECT k.CONSTRAINT_NAME,k.COLUMN_NAME,k.REFERENCED_TABLE_NAME,k.REFERENCED_COLUMN_NAME,
                 k.ORDINAL_POSITION,k.REFERENCED_TABLE_SCHEMA,r.UPDATE_RULE,r.DELETE_RULE
                 FROM information_schema.KEY_COLUMN_USAGE k LEFT JOIN information_schema.REFERENTIAL_CONSTRAINTS r
                 ON r.CONSTRAINT_SCHEMA=k.CONSTRAINT_SCHEMA AND r.CONSTRAINT_NAME=k.CONSTRAINT_NAME AND r.TABLE_NAME=k.TABLE_NAME
                 WHERE k.TABLE_SCHEMA='{db}' AND k.TABLE_NAME='{table}' AND k.REFERENCED_TABLE_NAME IS NOT NULL
                 ORDER BY k.CONSTRAINT_NAME,k.ORDINAL_POSITION"
            ),
            "triggers" => format!(
                "SELECT TRIGGER_NAME,ACTION_TIMING,EVENT_MANIPULATION,ACTION_STATEMENT FROM information_schema.TRIGGERS WHERE EVENT_OBJECT_SCHEMA='{db}' AND EVENT_OBJECT_TABLE='{table}'"
            ),
            "options" => format!(
                "SELECT t.ENGINE,c.CHARACTER_SET_NAME,t.TABLE_COLLATION,t.ROW_FORMAT,t.AUTO_INCREMENT,t.TABLE_COMMENT,t.CREATE_OPTIONS
                 FROM information_schema.TABLES t LEFT JOIN information_schema.COLLATIONS c ON c.COLLATION_NAME=t.TABLE_COLLATION
                 WHERE t.TABLE_SCHEMA='{db}' AND t.TABLE_NAME='{table}' AND t.TABLE_TYPE='BASE TABLE'"
            ),
            "encodings" => format!(
                "SELECT 'encoding',CHARACTER_SET_NAME,COLLATION_NAME,IS_DEFAULT FROM information_schema.COLLATIONS WHERE CHARACTER_SET_NAME IS NOT NULL
                 UNION ALL SELECT 'engine',ENGINE,SUPPORT,NULL FROM information_schema.ENGINES WHERE SUPPORT IN ('DEFAULT','YES')
                 UNION ALL SELECT 'database',DEFAULT_CHARACTER_SET_NAME,DEFAULT_COLLATION_NAME,NULL FROM information_schema.SCHEMATA WHERE SCHEMA_NAME='{db}'"
            ),
            _ => bail!("Invalid schema section"),
        })
    }
}

impl State {
    pub(super) fn read_metadata(&self, job: Arc<Job>, r: &Value) -> Result<Value> {
        let request = Read::deserialize(r)?;
        let id = &job.profile;
        let (mut profile, password, sql, idle, loan) = {
            let profiles = self.profiles.lock().unwrap();
            let p = profiles.desktop(id).context("Workspace expired")?;
            let sql = request.sql(p)?;
            let password = profiles.live_password(id)?;
            let mut pool = self.metadata.lock().unwrap();
            ensure!(pool.busy.insert(id.clone()), "Schema reader busy");
            let loan = Borrowed {
                pool: &self.metadata,
                id,
                generation: pool.generation,
            };
            (p.clone(), password, sql, pool.take(id), loan)
        };
        ensure!(!job.cancel.load(Ordering::Acquire), "已停止");
        profile.readonly = true;
        let mut link = match idle.filter(|slot| slot.seen.elapsed() < IDLE) {
            Some(slot) => slot.link,
            None => Link::open(&profile, password, LinkUse::Metadata)?,
        };
        // 与 query 一样限制行数、列数和结果大小。失败、取消及非自动提交连接不归还。
        let read = crate::policy::desktop_read(&sql, false)?;
        let value = Self::read_rows(&mut link, &job, &read, false, &[])?;
        let reusable = {
            let s = job.store.lock().unwrap();
            s.auto_commit == Some(true) && s.transaction_active == Some(false)
        };
        let profiles = self.profiles.lock().unwrap();
        ensure!(
            profiles.live.contains_key(id) && !job.cancel.load(Ordering::Acquire),
            "Workspace expired"
        );
        let mut pool = self.metadata.lock().unwrap();
        let mut retired = None;
        if reusable && !self.quit.load(Ordering::Acquire) && pool.generation == loan.generation {
            if pool.idle.len() == LIMIT {
                retired = pool.idle.pop_front();
            }
            pool.idle.push_back(Idle {
                id: id.clone(),
                seen: Instant::now(),
                link,
            });
        }
        drop(pool);
        drop(profiles);
        drop(loan);
        drop(retired);
        Ok(value)
    }

    pub(super) fn forget_metadata(&self, id: &str) {
        let retired = self.metadata.lock().unwrap().take(id);
        drop(retired);
    }

    pub(super) fn trim_metadata(&self, all: bool) {
        let mut pool = self.metadata.lock().unwrap();
        if all {
            pool.generation = pool.generation.wrapping_add(1);
        }
        let mut retired = Vec::new();
        while pool
            .idle
            .front()
            .is_some_and(|s| all || s.seen.elapsed() >= IDLE)
        {
            retired.push(pool.idle.pop_front().unwrap());
        }
        drop(pool);
        drop(retired);
    }
}
