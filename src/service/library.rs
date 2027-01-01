//! Connection library. The only public file is an editable directory of endpoints.
//! The local service owns identity, leases, credential bindings and MCP access.
use super::*;
use document::{Contents, Layout, MAX_BYTES, encode};
use serde::{Deserialize, Serialize};
use std::os::unix::fs::OpenOptionsExt;
use tempfile::NamedTempFile;

mod document;
mod transfer;
mod watch;
pub(super) use document::valid_id as valid_saved_id;
pub(super) use transfer::cli;
pub(super) use watch::Watcher;
const FILE: &str = "connections.json";
const STATE: &str = "connection-state.json";
const SIGNAL: &str = "connection-events";
const CONFLICT: &str = "Connection file changed. Reload before saving.";

#[derive(Serialize, Deserialize)]
struct Snapshot {
    items: Vec<Profile>,
    layout: Layout,
}

#[derive(Default)]
pub(super) struct Storage {
    layout: Layout,
    accepted: Option<Vec<u8>>,
    generation: String,
    issue: Option<String>,
    cleanup_required: bool,
}

pub(super) fn canonical_sqlite(p: &mut Profile) -> Result<fs::Metadata> {
    let path = fs::canonicalize(&p.sqlite).context("Choose an existing SQLite file")?;
    let meta = fs::symlink_metadata(&path)?;
    ensure!(meta.is_file(), "Choose an existing SQLite file");
    p.sqlite = path
        .into_os_string()
        .into_string()
        .map_err(|_| anyhow::anyhow!("Invalid SQLite path"))?;
    Ok(meta)
}

fn read_local(path: &Path, limit: usize) -> Result<Option<Vec<u8>>> {
    let file = match fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(path)
    {
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(None),
        other => other.context("Cannot open the connection file")?,
    };
    let meta = file.metadata()?;
    ensure!(
        meta.is_file() && meta.nlink() == 1 && meta.uid() == unsafe { libc::geteuid() },
        "Expected a local regular file owned by the current user"
    );
    let mut data = Vec::new();
    file.take((limit + 1) as u64).read_to_end(&mut data)?;
    ensure!(data.len() <= limit, "Connection file too large");
    Ok(Some(data))
}
fn stage(root: &Path, bytes: &[u8]) -> Result<NamedTempFile> {
    let mut file = NamedTempFile::new_in(root)?;
    file.write_all(bytes)?;
    file.as_file().sync_all()?;
    Ok(file)
}

// APFS can exchange two files without an interval in which the destination is absent.
// Verify the displaced bytes as well as the preflight. An intervening editor save wins.
fn exchange(from: &Path, to: &Path) -> Result<()> {
    use std::{ffi::CString, os::unix::ffi::OsStrExt};
    let a = CString::new(from.as_os_str().as_bytes())?;
    let b = CString::new(to.as_os_str().as_bytes())?;
    if unsafe { libc::renamex_np(a.as_ptr(), b.as_ptr(), libc::RENAME_SWAP) } != 0 {
        return Err(io::Error::last_os_error().into());
    }
    Ok(())
}

fn publish(root: &Path, expected: Option<&[u8]>, new: &[u8], state: NamedTempFile) -> Result<()> {
    let path = root.join(FILE);
    let state_path = root.join(STATE);
    let config = if expected != Some(new) {
        Some(stage(root, new)?)
    } else {
        None
    };
    ensure!(
        read_local(&path, MAX_BYTES)?.as_deref() == expected,
        "{CONFLICT}"
    );
    if let Some(config) = config {
        if expected.is_some() {
            exchange(config.path(), &path)?;
            let displaced = read_local(config.path(), MAX_BYTES);
            let unchanged = displaced.as_ref().is_ok_and(|v| v.as_deref() == expected);
            let result = if unchanged {
                state
                    .persist(state_path)
                    .map(|_| ())
                    .map_err(anyhow::Error::from)
            } else {
                Err(anyhow::anyhow!(CONFLICT))
            };
            if let Err(error) = result {
                // Never delete an unrecognised displaced version on a second concurrent save.
                if !matches!(read_local(&path,MAX_BYTES),Ok(Some(ref bytes)) if bytes==new)
                    || exchange(config.path(), &path).is_err()
                    || !matches!(read_local(config.path(),MAX_BYTES),Ok(Some(ref bytes)) if bytes==new)
                {
                    let (_, saved) = config.keep()?;
                    bail!(
                        "Connection file conflict. Displaced file retained at {}",
                        saved.display()
                    );
                }
                return Err(error);
            }
        } else {
            config.persist_noclobber(&path)?;
            // A crash here leaves an untrusted, credential-free document. Startup validates it.
            state.persist(state_path)?;
        }
    } else {
        state.persist(state_path)?;
    }
    Ok(())
}

impl Storage {
    fn notify(&self, root: &Path) {
        // A stable inode gives every open macOS window one cheap, content-free signal.
        let path = root.join(SIGNAL);
        if let Ok(mut f) = fs::OpenOptions::new()
            .write(true)
            .create(true)
            .truncate(false)
            .mode(0o600)
            .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
            .open(path)
            && f.metadata().is_ok_and(|m| {
                m.is_file() && m.nlink() == 1 && m.uid() == unsafe { libc::geteuid() }
            })
        {
            let _ = f.write_all(self.generation.as_bytes());
        }
    }

    pub(super) fn changed(&mut self, root: &Path) {
        self.generation = Uuid::new_v4().to_string();
        self.notify(root);
    }
    pub(super) fn save(
        &mut self,
        root: &Path,
        items: &[Profile],
        layout: Option<Layout>,
    ) -> Result<()> {
        ensure!(
            self.issue.is_none(),
            "Correct the connection file before saving."
        );
        let layout = layout.unwrap_or_else(|| self.layout.clone());
        let bytes = encode(items, &layout)?;
        self.commit(
            root,
            items,
            layout,
            self.accepted.as_deref().map(<[u8]>::to_vec),
            bytes,
        )
    }
    fn commit(
        &mut self,
        root: &Path,
        items: &[Profile],
        layout: Layout,
        expected: Option<Vec<u8>>,
        bytes: Vec<u8>,
    ) -> Result<()> {
        let state = Snapshot {
            items: items.to_vec(),
            layout: layout.clone(),
        };
        let private = serde_json::to_vec(&state)?;
        ensure!(private.len() <= MAX_BYTES * 2, "Connection state too large");
        publish(root, expected.as_deref(), &bytes, stage(root, &private)?)?;
        self.accepted = Some(bytes);
        self.layout = layout;
        self.issue = None;
        self.changed(root);
        Ok(())
    }
    // An external syntax error must never prevent revoking an existing grant.
    pub(super) fn save_access(
        &mut self,
        root: &Path,
        items: &[Profile],
        grant: bool,
    ) -> Result<()> {
        if grant {
            ensure!(
                self.issue.is_none() && read_local(&root.join(FILE), MAX_BYTES)? == self.accepted,
                "{CONFLICT}"
            );
        }
        let data = serde_json::to_vec(&Snapshot {
            items: items.to_owned(),
            layout: self.layout.clone(),
        })?;
        ensure!(data.len() <= MAX_BYTES * 2, "Connection state too large");
        stage(root, &data)?.persist(root.join(STATE))?;
        self.changed(root);
        Ok(())
    }
    pub(super) fn save_profile(
        &mut self,
        root: &Path,
        items: &[Profile],
        id: &str,
        folder: Option<&Value>,
        create: bool,
    ) -> Result<()> {
        let mut layout = self.layout.clone();
        if create && let Some(v) = folder {
            let parent = v.as_str().context("Invalid folder")?;
            if !parent.is_empty() {
                layout.parents.insert(id.to_owned(), parent.to_owned());
            }
        }
        self.save(root, items, Some(layout))
    }
    pub(super) fn save_without(&mut self, root: &Path, items: &[Profile], id: &str) -> Result<()> {
        let mut layout = self.layout.clone();
        layout.parents.remove(id);
        self.save(root, items, Some(layout))
    }
}

impl Profiles {
    pub(super) fn load(root: &Path) -> Result<Self> {
        let snapshot = read_local(&root.join(STATE), MAX_BYTES * 2)?;
        let fresh = snapshot.is_none();
        let snapshot = match snapshot {
            Some(data) => serde_json::from_slice::<Snapshot>(&data)
                .context("Invalid private connection state")?,
            None => Snapshot {
                items: vec![Profile::demo()],
                layout: Layout::default(),
            },
        };
        snapshot.layout.check(&snapshot.items)?;
        ensure!(
            snapshot.items.first().is_some_and(|p| p.id == "demo"),
            "Invalid private connection state"
        );
        let mut store = Self {
            file: Storage {
                layout: snapshot.layout,
                generation: Uuid::new_v4().to_string(),
                ..Default::default()
            },
            items: snapshot.items,
            ..Self::default()
        };
        if fresh && !root.join(FILE).try_exists()? {
            store.file.save(root, &store.items, None)?;
        } else {
            store.reload(root, None);
        }
        store.file.notify(root);
        Ok(store)
    }

    fn reload(&mut self, root: &Path, active: Option<(&State, &mut Vec<Link>)>) {
        if let Err(error) = self.reconcile(root, active) {
            let reason = format!("{error:#}");
            if self.file.issue.as_deref() != Some(&reason) {
                self.file.issue = Some(reason);
                self.file.changed(root);
            }
        }
    }

    fn reconcile(
        &mut self,
        root: &Path,
        mut active: Option<(&State, &mut Vec<Link>)>,
    ) -> Result<()> {
        let raw =
            read_local(&root.join(FILE), MAX_BYTES)?.context("connections.json is missing")?;
        if self.file.accepted.as_ref() == Some(&raw) {
            if self.file.issue.take().is_some() {
                self.file.changed(root);
            }
            return Ok(());
        }
        let Contents {
            items: incoming,
            mut layout,
        } = Contents::parse(&raw)?;
        let mut items = vec![self.items[0].clone()];
        let mut old: HashMap<_, _> = self
            .items
            .iter()
            .skip(1)
            .map(|p| (p.id.as_str(), p))
            .collect();
        let mut retired = vec![];
        let mut assigned = false;
        for mut p in incoming {
            if let Some(previous) = old.remove(p.id.as_str()) {
                ensure!(
                    p.sqlite.is_empty() == previous.sqlite.is_empty(),
                    "Cannot change the database engine"
                );
                let mut shown = previous.clone();
                shown.name.clone_from(&p.name);
                shown.mode.clone_from(&p.mode);
                shown.environment.clone_from(&p.environment);
                let visible_changed = shown != *previous;
                p.revision = previous.revision;
                p.remember = previous.remember;
                p.mcp.clone_from(&previous.mcp);
                p.access_revision = previous.access_revision;
                p.view_revision = previous.view_revision;
                if p != shown {
                    // External files can never redirect an old password or grant.
                    if !p.sqlite.is_empty() && p.sqlite != previous.sqlite {
                        canonical_sqlite(&mut p)?;
                        assigned = true;
                    }
                    p.remember = false;
                    p.revision = p.revision.checked_add(1).context("Revision overflow")?;
                    set_access(&mut p, McpScope::Off)?;
                    retired.push(previous.clone());
                }
                if visible_changed {
                    p.view_revision = p
                        .view_revision
                        .checked_add(1)
                        .context("Revision overflow")?;
                }
            } else {
                p.check()?;
                if !p.sqlite.is_empty() {
                    canonical_sqlite(&mut p)?;
                }
                let id = Uuid::new_v4().to_string();
                if let Some(parent) = layout.parents.remove(&p.id) {
                    layout.parents.insert(id.clone(), parent);
                }
                p.id = id;
                assigned = true;
            }
            items.push(p);
        }
        retired.extend(old.into_values().cloned());
        let bytes = if assigned {
            encode(&items, &layout)?
        } else {
            raw.clone()
        };
        if self.items != items || self.file.layout != layout || !root.join(STATE).try_exists()? {
            self.file.commit(root, &items, layout, Some(raw), bytes)?;
            self.items = items;
        } else {
            self.file.accepted = Some(bytes);
            if self.file.issue.take().is_some() {
                self.file.changed(root);
            }
        }
        for p in retired {
            self.volatile.remove(&p.id);
            if let Some((state, closing)) = &mut active {
                state.forget_profile(&p.id, closing);
                state.activity.revoke(&p.id);
                self.invalidate_catalog(state, &p.id);
            }
            if p.remember && delete_generic_password(SERVICE, &key(&p)).is_err() {
                self.file.cleanup_required = true;
            }
        }
        Ok(())
    }
    fn library(&self, root: &Path) -> Value {
        let profiles: Vec<_> = self.items.iter().map(|p| self.describe(p)).collect();
        json!({"profiles":profiles,"layout":self.file.layout,"generation":self.file.generation,
            "path":root.join(FILE),"signal":root.join(SIGNAL),"issue":self.file.issue,
            "credentialCleanupRequired":self.file.cleanup_required})
    }
}

impl State {
    pub(super) fn reload_connections(&self) {
        let mut closing = Vec::new();
        self.profiles
            .lock()
            .unwrap()
            .reload(&self.root, Some((self, &mut closing)));
    }
    pub(super) fn library_request(&self, op: &str, r: &Value) -> Result<Value> {
        let mut closing = Vec::new();
        let mut store = self.profiles.lock().unwrap();
        if op == "reloadConnections" {
            store.reload(&self.root, Some((self, &mut closing)));
        }
        match op {
            "connectionLibrary" | "reloadConnections" => Ok(store.library(&self.root)),
            "setFolders" => {
                let before: Layout =
                    serde_json::from_value(r["before"].clone()).context("Invalid folder layout")?;
                ensure!(
                    before == store.file.layout,
                    "Folder layout changed. Reload before saving."
                );
                let next: Layout =
                    serde_json::from_value(r["layout"].clone()).context("Invalid folder layout")?;
                let s = &mut *store;
                s.file.save(&self.root, &s.items, Some(next))?;
                Ok(json!(true))
            }
            "exportConnections" => store.export_connections(r),
            "previewConnections" | "importConnections" => {
                store.transfer(self, r, op == "importConnections")
            }
            _ => bail!("Unknown library operation"),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn publish_preserves_concurrent_edit_and_rolls_back_failed_private_save() -> Result<()> {
        let temp = tempfile::tempdir()?;
        let root = temp.path();
        let file = root.join(FILE);
        fs::write(&file, b"external")?;
        let err =
            publish(root, Some(b"original"), b"proposed", stage(root, b"state")?).unwrap_err();
        assert_eq!(err.to_string(), CONFLICT);
        assert_eq!(fs::read(&file)?, b"external");
        assert!(!root.join(STATE).exists());

        // A directory cannot be atomically replaced by our private state file.
        fs::create_dir(root.join(STATE))?;
        assert!(publish(root, Some(b"external"), b"proposed", stage(root, b"state")?).is_err());
        assert_eq!(fs::read(&file)?, b"external");
        assert_eq!(fs::read_dir(root)?.count(), 2);
        Ok(())
    }

    #[test]
    fn invalid_first_document_can_be_corrected_without_overwriting_it() -> Result<()> {
        let temp = tempfile::tempdir()?;
        let root = temp.path();
        fs::write(root.join(FILE), b"{")?;
        let mut profiles = Profiles::load(root)?;
        assert!(profiles.file.issue.is_some());
        assert_eq!(fs::read(root.join(FILE))?, b"{");
        assert!(!root.join(STATE).exists());
        fs::write(root.join(FILE),br#"{"format":"sqlpier.connections/1","connections":[{"name":"Local","user":"reader"}]}"#)?;
        profiles.reload(root, None);
        assert!(profiles.file.issue.is_none());
        assert!(profiles.locked(&profiles.items[1]));
        assert!(Profiles::load(root)?.items == profiles.items);
        Ok(())
    }

    #[test]
    fn preview_shares_group_paths_at_the_entry_and_depth_limits() -> Result<()> {
        let temp = tempfile::tempdir()?;
        let state = State::new(temp.path().to_owned())?;
        let groups:Vec<_>=(0..32).map(|i|json!({"name":"x".repeat(512),"id":i.to_string(),"parent":if i==0 {String::new()}else{(i-1).to_string()}})).collect();
        let rows: Vec<_> = (0..4968)
            .map(|i| json!({"name":format!("s{i}"),"user":"reader","folder":"31"}))
            .collect();
        let raw =
            json!({"format":document::FORMAT,"folders":groups,"connections":rows}).to_string();
        let preview = state.library_request("previewConnections", &json!({"document":raw}))?;
        assert_eq!(preview["folderCount"], 32);
        assert!(preview.to_string().len() < 4 << 20);
        assert_eq!(preview["rows"].as_array().unwrap().len(), 4968);
        assert_eq!(state.profiles.lock().unwrap().items.len(), 1);
        Ok(())
    }
}
