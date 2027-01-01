//! A dedicated socket owns an immutable desktop binding, including its original
//! credential. EOF releases it even if the open reply was lost or the app crashed.
use super::*;
use crate::catalog::CatalogSource;

pub(super) struct Entry {
    profile: Profile,
    password: String,
    pub(super) source: Option<Arc<CatalogSource>>,
    // Never derive the visible audit identifier from a workspace handle or lease.
    pub(super) terminal: Option<(Caller, UnixStream)>,
}

impl Profiles {
    pub(super) fn desktop(&self, id: &str) -> Option<&Profile> {
        if id.contains(':') {
            return self.live.get(id).map(|entry| &entry.profile);
        }
        self.items.iter().find(|p| p.id == id)
    }

    pub(super) fn live_password(&self, id: &str) -> Result<String> {
        self.live
            .get(id)
            .map(|entry| entry.password.clone())
            .context("Workspace expired")
    }

    pub(super) fn bound_to(&self, id: &str) -> bool {
        self.live
            .values()
            .any(|e| e.source.as_ref().is_some_and(|s| s.id == id))
    }

    /// Existing subscribers keep their in-memory directory, not permission to
    /// read or repopulate the saved profile's on-disk cache after an edit.
    pub(super) fn invalidate_catalog(&self, state: &State, id: &str) {
        for source in self
            .live
            .values()
            .filter_map(|e| e.source.as_ref())
            .filter(|s| s.id == id)
        {
            source.current.store(false, Ordering::Release);
        }
        state.catalogs.forget(&state.root, id);
    }
}

pub(super) struct Owner {
    state: Arc<State>,
    id: String,
}

impl State {
    /// Bind the current saved revision without accepting client-supplied parameters
    /// or making a second database connection. A stale ID cannot acquire a binding.
    pub(super) fn open_workspace(
        self: &Arc<Self>,
        r: &Value,
        peer: &UnixStream,
    ) -> Result<(Owner, Value)> {
        let _request = self.requests.read().unwrap();
        ensure!(!self.quit.load(Ordering::Acquire), "服务正在关闭");
        let mut store = self.profiles.lock().unwrap();
        let saved = field(r, "id")?;
        let terminal = r["op"] == "cli.2.open";
        let mut profile = store
            .items
            .iter()
            .find(|p| p.id == saved && (terminal || saved != "demo"))
            .context("连接不存在")?
            .clone();
        ensure!(
            r["revision"].as_u64() == Some(profile.revision)
                && r["viewRevision"].as_u64() == Some(profile.view_revision),
            "配置已更新，请重新打开连接管理"
        );
        ensure!(
            store.live.values().filter(|e| e.source.is_some()).count() < 64,
            "Too many open workspaces"
        );
        let password = keypass(&profile, &store)?;
        // The demo has no file path. Keep its identity while giving it the
        // same EOF cleanup as a saved connection, even if the first reply is lost.
        let prefix = if saved == "demo" {
            Profile::DEMO_WORKSPACE
        } else {
            "workspace:"
        };
        let id = format!("{prefix}{}", Uuid::new_v4());
        let data = if terminal {
            json!({"workspace":id,"id":saved,"revision":profile.revision,
                "viewRevision":profile.view_revision,"copyProtocol":1})
        } else {
            json!({"workspace":id,"profile":profile,"schemaRead":1,"tableFields":1})
        };
        let source = Arc::new(CatalogSource {
            id: profile.id.clone(),
            current: AtomicBool::new(true),
        });
        profile.id.clone_from(&id);
        profile.mcp = Default::default();
        profile.remember = false;
        store.live.insert(
            id.clone(),
            Entry {
                profile,
                password,
                source: Some(source),
                terminal: if terminal {
                    Some((Caller::Cli(Uuid::new_v4()), peer.try_clone()?))
                } else {
                    None
                },
            },
        );
        Ok((
            Owner {
                state: self.clone(),
                id,
            },
            data,
        ))
    }

    /// A read-only final check, not a batch disconnect. Only the selected tabs
    /// are reviewed; sibling workspaces may share the same binding after detach.
    pub(super) fn check_reconnect(&self, r: &Value) -> Result<Value> {
        let store = self.profiles.lock().unwrap();
        let id = field(r, "id")?;
        let entry = store.live.get(id).context("Workspace expired")?;
        let target = store
            .live
            .get(field(r, "target")?)
            .context("Workspace expired")?;
        let source = entry.source.as_ref().context("Workspace expired")?;
        let next = target.source.as_ref().context("Workspace expired")?;
        ensure!(
            source.id == next.id
                && next.current.load(Ordering::Acquire)
                && store.items.iter().any(|p| p.id == next.id
                    && p.revision == target.profile.revision
                    && p.view_revision == target.profile.view_revision),
            "配置已更新，请重新打开连接管理"
        );
        // Only the selected tabs move. Other tabs may still be using the original binding.
        let tabs = r["tabs"].as_array().context("Invalid desktop sessions")?;
        ensure!(tabs.len() <= 64, "Invalid desktop sessions");
        let mut approved = HashMap::with_capacity(tabs.len());
        for tab in tabs {
            ensure!(
                field(tab, "id")? == id
                    && approved
                        .insert(field(tab, "session")?, field(tab, "lease")?)
                        .is_none(),
                "Invalid desktop sessions"
            );
        }
        let jobs = self.jobs.lock().unwrap();
        ensure!(
            !jobs.values().any(|j| j.profile == id
                && approved.contains_key(j.session.as_str())
                && !j.store.lock().unwrap().finished),
            "请先停止当前查询"
        );
        let sessions = self.sessions.lock().unwrap();
        for (session, lease) in approved {
            let tab = sessions
                .get(&(id.to_owned(), session.to_owned()))
                .filter(|tab| tab.binding.id == id && tab.lease == lease)
                .context("Connection sessions changed")?;
            tab.check_reconnect()?;
        }
        Ok(json!(true))
    }

    /// Only the first frame of a dedicated socket can register an owner. Use
    /// the same transport validation as Test, but never mutate the library.
    pub(super) fn open_quick(self: &Arc<Self>, r: &Value) -> Result<(Owner, Value)> {
        let _request = self.requests.read().unwrap();
        ensure!(!self.quit.load(Ordering::Acquire), "服务正在关闭");
        let (mut profile, pass) = {
            let store = self.profiles.lock().unwrap();
            let mut p = if r.get("id").is_some() {
                let id = field(r, "id")?;
                let old = store
                    .items
                    .iter()
                    .find(|p| p.id == id && id != "demo")
                    .context("连接不存在")?;
                let p = edited_profile(old, r)?;
                ensure!(
                    r["reuse"] != true || !old.readonly || p.readonly,
                    "Enter password to change read-only access"
                );
                p
            } else {
                ensure!(r["reuse"] != true, "复制连接不能复用密码");
                let p = new_profile(&r["profile"])?;
                p.check()?;
                p
            };
            p.remember = false;
            p.mcp = Default::default();
            let pass = if p.sqlite.is_empty() {
                ensure!(r["reuse"] == true || r["password"].is_string(), "缺少密码");
                Self::edit_password(&store, r, &p)?
            } else {
                ensure!(r["reuse"] != true, "Invalid profile");
                String::new()
            };
            (p, pass)
        };
        if !profile.sqlite.is_empty() {
            library::canonical_sqlite(&mut profile)?;
            profile.database = "main".into();
            profile.host = "SQLite".into();
            profile.port = 0;
            profile.user.clear();
            profile.ssh.clear();
            profile.ca.clear();
            profile.tls = false;
        }
        let id = format!("quick:{}", Uuid::new_v4());
        profile.id.clone_from(&id);
        profile.revision = 0;
        profile.access_revision = 0;
        profile.view_revision = 0;
        let prepare = r["prepareCatalog"] == true
            && profile.mode == "Auto"
            && !profile.database.is_empty()
            && profile.sqlite.is_empty()
            && profile.ssh.is_empty();
        let mut probe = profile.clone();
        probe.readonly |= prepare;
        let link = Link::open(&probe, pass.clone(), LinkUse::OneShot)?;
        let version = link.editor_version();
        let mut store = self.profiles.lock().unwrap();
        ensure!(
            store.live.values().filter(|e| e.source.is_none()).count() < 32,
            "Too many quick connections"
        );
        if let Some(source) = r["id"].as_str() {
            let old = store
                .items
                .iter()
                .find(|p| p.id == source)
                .context("连接不存在")?;
            ensure!(
                r["revision"].as_u64() == Some(old.revision),
                "配置已更新，请重新打开连接管理"
            );
            check_view_revision(old, r)?;
            if r["reuse"] == true {
                ensure!(
                    keypass(old, &store)? == pass,
                    "配置已更新，请重新打开连接管理"
                );
            }
        }
        let mut result =
            json!({"profile": profile, "serverVersion":version,"schemaRead":1,"tableFields":1});
        if prepare && let Some(ticket) = self.catalogs.prepare(probe, link) {
            result["catalogTicket"] = json!(ticket);
        }
        store.live.insert(
            id.clone(),
            Entry {
                profile,
                password: pass,
                source: None,
                terminal: None,
            },
        );
        Ok((
            Owner {
                state: self.clone(),
                id,
            },
            result,
        ))
    }
}

impl Drop for Owner {
    fn drop(&mut self) {
        let state = &self.state;
        // Serialize with admission. A late worker still owns its link until it
        // finishes, but neither a stale lease nor a new tab may reconnect it.
        let mut profiles = state.profiles.lock().unwrap();
        profiles.live.remove(&self.id);
        state.lifecycle.touch();
        state.copies.detach(&self.id);
        state.catalogs.forget(&state.root, &self.id);
        let mut pending: Vec<_> = state
            .reads
            .lock()
            .unwrap()
            .iter()
            .filter_map(Weak::upgrade)
            .filter(|job| job.profile == self.id)
            .collect();
        let mut jobs = state.jobs.lock().unwrap();
        let mut sessions = state.sessions.lock().unwrap();
        let retired: Vec<_> = sessions.extract_if(|(id, _), _| id == &self.id).collect();
        jobs.retain(|_, job| {
            if job.profile != self.id {
                return true;
            }
            if job.store.lock().unwrap().finished {
                return false;
            }
            pending.push(job.clone());
            true
        });
        for job in &pending {
            job.cancel.store(true, Ordering::Release);
        }
        drop(sessions);
        drop(jobs);
        drop(profiles);
        state.forget_metadata(&self.id);
        // Never hold a registry lock while contacting the server. A stop is
        // best-effort, not evidence of rollback or a reason to retry a write.
        for job in pending {
            let _ = job.stop_desktop();
        }
        drop(retired);
    }
}
