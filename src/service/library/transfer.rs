use super::*;
use security_framework::item::{ItemClass, ItemSearchOptions};
use security_framework::os::macos::keychain::SecKeychain;
use sha2::{Digest, Sha256};

fn endpoint(p: &Profile) -> String {
    if !p.sqlite.is_empty() {
        return json!(["sqlite", p.sqlite]).to_string();
    }
    json!([
        p.host.to_ascii_lowercase(),
        p.port,
        p.user,
        p.database,
        p.databases,
        p.tls,
        p.ca,
        p.ssh
    ])
    .to_string()
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Credential {
    index: usize,
    password: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct SyncTarget {
    index: usize,
    id: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct UpdateTarget {
    index: usize,
    id: String,
    view_revision: u64,
}

const UPDATE_CHANGED: &str = "Connection update target changed. Preview again.";
const SYNC_CHANGED: &str = "Password target changed. Preview again.";
const KEYCHAIN_FAILED: &str = "Keychain save failed";

trait ImportPasswords {
    fn create(&mut self, account: &str, password: &str) -> Result<()>;
    fn remove(&mut self, account: &str) -> bool;
}

#[derive(Default)]
struct Keychain(Option<SecKeychain>);

impl ImportPasswords for Keychain {
    fn create(&mut self, account: &str, password: &str) -> Result<()> {
        // Use insert-only semantics. A leftover item after an interrupted save
        // must never be overwritten or removed by this transaction's rollback.
        // Resolve the destination once, and only when a password is actually
        // being saved. Rollback must use this same keychain even if the default changes.
        let chain = match &self.0 {
            Some(chain) => chain,
            None => self.0.insert(SecKeychain::default()?),
        };
        chain.add_generic_password(SERVICE, account, password.as_bytes())?;
        Ok(())
    }
    fn remove(&mut self, account: &str) -> bool {
        self.0.as_ref().is_some_and(|chain| {
            ItemSearchOptions::new()
                .keychains(std::slice::from_ref(chain))
                .class(ItemClass::generic_password())
                .service(SERVICE)
                .account(account)
                .delete()
                .is_ok()
        })
    }
}

impl Profiles {
    pub(super) fn export_connections(&self, r: &Value) -> Result<Value> {
        if let Some(generation) = r.get("generation") {
            ensure!(
                generation == &self.file.generation,
                "Preview expired. Preview again before exporting."
            );
        }
        let mut layout = self.file.layout.clone();
        let selected = if let Some(ids) = r.get("ids") {
            let ids: HashSet<String> =
                serde_json::from_value(ids.clone()).context("Invalid selection")?;
            ensure!(
                !ids.is_empty() && !ids.contains("demo"),
                "Select saved connections"
            );
            let selected: Vec<_> = self
                .items
                .iter()
                .filter(|p| ids.contains(&p.id))
                .cloned()
                .collect();
            ensure!(selected.len() == ids.len(), "Selection changed");
            let mut kept = ids;
            for p in &selected {
                let mut folder = layout.parent(&p.id);
                while !folder.is_empty() && kept.insert(folder.to_owned()) {
                    folder = layout.parent(folder);
                }
            }
            layout.folders.retain(|g| kept.contains(&g.id));
            layout.parents.retain(|k, _| kept.contains(k));
            selected
        } else {
            self.items
                .iter()
                .filter(|p| p.id != "demo")
                .cloned()
                .collect()
        };
        Ok(
            json!({"document":String::from_utf8(encode(&selected,&layout)?)?,"count":selected.len()}),
        )
    }

    /// Use the same name-based folder mapping as publication. A source ID
    /// never identifies a destination folder or a saved connection.
    fn preview_updates(
        &self,
        source: &Contents,
        rows: &mut [Value],
        candidates: &mut HashMap<usize, usize>,
    ) {
        if candidates.is_empty() {
            return;
        }
        let selected: Vec<_> = candidates
            .keys()
            .map(|&i| source.layout.parent(&source.items[i].id))
            .collect();
        let mapped = self
            .file
            .layout
            .clone()
            .merge_folders(&source.layout, &selected);
        candidates.retain(|&i, position| {
            let saved = &self.items[*position];
            let incoming = &source.items[i];
            let mut fields = Vec::new();
            if incoming.name != saved.name {
                fields.push("name");
            }
            if incoming.mode != saved.mode {
                fields.push("mode");
            }
            if mapped[source.layout.parent(&incoming.id)] != self.file.layout.parent(&saved.id) {
                fields.push("folder");
            }
            if fields.is_empty() {
                return false;
            }
            rows[i]["updateID"] = json!(saved.id);
            rows[i]["updateName"] = json!(saved.name);
            rows[i]["updateViewRevision"] = json!(saved.view_revision);
            rows[i]["updateRevision"] = json!(saved.revision);
            rows[i]["updateAccessRevision"] = json!(saved.access_revision);
            rows[i]["updateMCP"] = json!(saved.mcp.enabled());
            rows[i]["updateRemember"] = json!(saved.remember);
            rows[i]["updateReadonly"] = json!(saved.readonly);
            rows[i]["updateFields"] = json!(fields);
            true
        });
    }

    /// Insertions, password sync and presentation updates share one preview
    /// and are disjoint. Hold the profile lock through checks and publication.
    /// Only password sync requires an idle, unshared, locked target. A display
    /// update cannot change a live binding, grant, credential or endpoint.
    pub(super) fn transfer(&mut self, state: &State, r: &Value, commit: bool) -> Result<Value> {
        let bound: HashSet<_> = self
            .live
            .values()
            .filter_map(|e| e.source.as_ref().map(|s| s.id.clone()))
            .collect();
        self.transfer_with(
            &state.root,
            r,
            commit,
            |id| {
                ensure!(!bound.contains(id), "请先关闭此连接的所有标签页");
                state.require_idle(id)
            },
            &mut Keychain::default(),
        )
    }

    fn transfer_with(
        &mut self,
        root: &Path,
        r: &Value,
        commit: bool,
        check_idle: impl Fn(&str) -> Result<()>,
        passwords: &mut impl ImportPasswords,
    ) -> Result<Value> {
        let text = field(r, "document")?;
        let mut source = Contents::parse(text.as_bytes())?;
        let exporting = !commit && r["exporting"] == true;
        if exporting {
            ensure!(
                encode(&self.items, &self.file.layout)? == text.as_bytes(),
                "Preview expired. Preview again before exporting."
            );
        }
        // Match server endpoints, never the display name, imported ID, or row
        // order. None marks an endpoint with more than one possible target.
        let mut existing = HashMap::new();
        for (position, p) in self
            .items
            .iter()
            .enumerate()
            .filter(|(_, p)| p.id != "demo")
        {
            existing
                .entry(endpoint(p))
                .and_modify(|v| *v = None)
                .or_insert(Some(position));
        }
        let mut eligible = HashMap::new();
        let mut updatable = HashMap::new();
        let mut fingerprint = Sha256::new()
            .chain_update(&self.file.generation)
            .chain_update(text);
        let mut rows = Vec::new();
        for (i, p) in source.items.iter_mut().enumerate() {
            if !exporting && !p.sqlite.is_empty() {
                let meta = canonical_sqlite(p).with_context(|| format!("connections[{i}]"))?;
                fingerprint.update(meta.dev().to_be_bytes());
                fingerprint.update(meta.ino().to_be_bytes());
                fingerprint.update((p.sqlite.len() as u64).to_be_bytes());
                fingerprint.update(p.sqlite.as_bytes());
            }
        }
        // Resolve SQLite aliases before checking for repeated source rows.
        let addresses: Vec<_> = source.items.iter().map(endpoint).collect();
        let mut seen = HashSet::new();
        let mut repeated = HashSet::new();
        for address in &addresses {
            if !seen.insert(address) {
                repeated.insert(address);
            }
        }
        seen.clear();
        for (i, p) in source.items.iter().enumerate() {
            let address = &addresses[i];
            let target = existing.get(address);
            let duplicate = target.is_some() || !seen.insert(address);
            let mut row = json!({"index":i,"id":p.id,"name":p.name,"host":p.host,"port":p.port,"user":p.user,
                "database":p.database,"sqlite":p.sqlite,"tls":p.tls,"ca":p.ca,"ssh":p.ssh,"mode":p.mode,
                "readonly":p.readonly,"environment":p.environment,"databases":p.databases,
                "duplicate":duplicate});
            let ambiguous = repeated.contains(address) || target == Some(&None);
            if !exporting
                && !ambiguous
                && let Some(&Some(position)) = target
            {
                updatable.insert(i, position);
            }
            if !exporting && p.sqlite.is_empty() {
                if ambiguous {
                    row["passwordState"] = json!("ambiguous");
                } else if let Some(&Some(position)) = target {
                    let saved = &self.items[position];
                    row["passwordState"] = json!(if saved.remember {
                        "saved"
                    } else if saved.mcp.enabled() {
                        "shared"
                    } else if !self.locked(saved) {
                        "temporary"
                    } else {
                        eligible.insert(i, position);
                        row["targetID"] = json!(saved.id);
                        row["targetRevision"] = json!(saved.revision);
                        "missing"
                    });
                }
            }
            rows.push(row);
        }
        self.preview_updates(&source, &mut rows, &mut updatable);
        let token = format!("{:x}", fingerprint.finalize());
        if !commit {
            return Ok(
                json!({"token":token,"generation":self.file.generation,"rows":rows,"layout":source.layout,
                    "folderCount":source.layout.folders.len(),"passwordSync":true,"profileUpdates":true}),
            );
        }
        ensure!(
            field(r, "token")? == token,
            "Preview expired. Preview again before importing."
        );
        let indices: Vec<usize> =
            serde_json::from_value(r["indices"].clone()).context("Invalid selection")?;
        let mut chosen = HashSet::new();
        for &i in &indices {
            ensure!(i < rows.len() && chosen.insert(i), "Invalid selection");
            ensure!(
                r["allowDuplicates"] == true || rows[i]["duplicate"] == false,
                "Duplicate requires explicit selection"
            );
        }
        let sync = r
            .get("sync")
            .map(|v| serde_json::from_value::<Vec<SyncTarget>>(v.clone()))
            .transpose()
            .map_err(|_| anyhow::anyhow!(SYNC_CHANGED))?
            .unwrap_or_default();
        let mut targets = Vec::with_capacity(sync.len());
        for target in sync {
            let &position = eligible.get(&target.index).context(SYNC_CHANGED)?;
            let saved = &self.items[position];
            ensure!(
                chosen.insert(target.index) && target.id == saved.id,
                SYNC_CHANGED
            );
            check_idle(&saved.id)?;
            targets.push((target.index, position));
        }
        let mut credentials = HashMap::new();
        if let Some(value) = r.get("credentials") {
            for c in serde_json::from_value::<Vec<Credential>>(value.clone())
                .map_err(|_| anyhow::anyhow!("Invalid credentials"))?
            {
                ensure!(
                    chosen.contains(&c.index)
                        && source.items[c.index].sqlite.is_empty()
                        && credentials.insert(c.index, c.password).is_none(),
                    "Invalid credential selection"
                );
            }
        }
        // Check credentials before admitting display updates. No password
        // may be read or stored on behalf of an update-only row.
        let requested = r
            .get("updates")
            .map(|v| serde_json::from_value::<Vec<UpdateTarget>>(v.clone()))
            .transpose()
            .map_err(|_| anyhow::anyhow!(UPDATE_CHANGED))?
            .unwrap_or_default();
        let mut updates = Vec::with_capacity(requested.len());
        for target in requested {
            let &position = updatable.get(&target.index).context(UPDATE_CHANGED)?;
            let saved = &self.items[position];
            ensure!(
                chosen.insert(target.index)
                    && target.id == saved.id
                    && target.view_revision == saved.view_revision,
                UPDATE_CHANGED
            );
            updates.push((target.index, position));
        }
        let mut layout = self.file.layout.clone();
        let selected: Vec<_> =
            if r["allFolders"] == true && targets.is_empty() && updates.is_empty() {
                source
                    .layout
                    .folders
                    .iter()
                    .map(|f| f.id.as_str())
                    .collect()
            } else {
                indices
                    .iter()
                    .chain(updates.iter().map(|(i, _)| i))
                    .map(|&i| source.layout.parent(&source.items[i].id))
                    .collect()
            };
        let mapped = layout.merge_folders(&source.layout, &selected);
        let mut items = self.items.clone();
        let mut ids = vec![];
        let mut staged = vec![];
        let mut synced = vec![];
        let mut updated = Vec::with_capacity(updates.len());
        for (index, position) in updates {
            let saved = &mut items[position];
            let incoming = &source.items[index];
            saved.name.clone_from(&incoming.name);
            saved.mode.clone_from(&incoming.mode);
            saved.view_revision = saved.view_revision.checked_add(1).context(UPDATE_CHANGED)?;
            let parent = &mapped[source.layout.parent(&incoming.id)];
            if parent.is_empty() {
                layout.parents.remove(&saved.id);
            } else {
                layout.parents.insert(saved.id.clone(), parent.clone());
            }
            updated.push(saved.id.clone());
        }
        for (index, position) in targets {
            let pass = credentials
                .remove(&index)
                .filter(|v| !v.is_empty())
                .context(SYNC_CHANGED)?;
            let saved = &mut items[position];
            saved.revision = saved.revision.checked_add(1).context(SYNC_CHANGED)?;
            saved.remember = true;
            staged.push((key(saved), pass));
            synced.push(saved.id.clone());
        }
        for i in indices {
            let mut p = source.items[i].clone();
            let parent = mapped[source.layout.parent(&p.id)].clone();
            p.id = Uuid::new_v4().to_string();
            if !parent.is_empty() {
                layout.parents.insert(p.id.clone(), parent);
            }
            if let Some(pass) = credentials.remove(&i) {
                p.remember = true;
                staged.push((key(&p), pass));
            }
            ids.push(p.id.clone());
            items.push(p);
        }
        let new_folders = layout.folders.len() - self.file.layout.folders.len();
        if !chosen.is_empty() || new_folders > 0 {
            // Validate the complete destination before touching any Keychain item.
            encode(&items, &layout)?;
            ensure!(
                self.file.issue.is_none()
                    && read_local(&root.join(FILE), MAX_BYTES)? == self.file.accepted,
                "{CONFLICT}"
            );
            let mut written = 0;
            let saved = (|| -> Result<()> {
                for (account, password) in &staged {
                    passwords
                        .create(account, password)
                        .map_err(|_| anyhow::anyhow!(KEYCHAIN_FAILED))?;
                    written += 1;
                }
                if !synced.is_empty() && ids.is_empty() && updated.is_empty() {
                    // A password-only operation never rewrites the user's JSON.
                    self.file.save_access(root, &items, true)
                } else {
                    self.file.save(root, &items, Some(layout))
                }
            })();
            if let Err(e) = saved {
                let mut failed = false;
                for (account, _) in &staged[..written] {
                    failed |= !passwords.remove(account);
                }
                if failed {
                    self.file.cleanup_required = true;
                    self.file.changed(root);
                    bail!("Import stopped. Check Keychain cleanup.");
                }
                return Err(e);
            }
            self.items = items;
        }
        Ok(
            json!({"imported":ids.len(),"skipped":rows.len()-chosen.len(),"ids":ids,
                "updated":updated.len(),"updatedIDs":updated,
                "folders":new_folders,"remembered":staged.len(),"synced":synced.len(),"syncedIDs":synced}),
        )
    }
}

fn rpc(body: Value) -> Result<Value> {
    let mut reply = request(body)?;
    ensure!(
        reply["ok"] == true,
        "{}",
        reply["error"].as_str().unwrap_or("Request failed")
    );
    Ok(reply["data"].take())
}

pub(in crate::service) fn cli(args: &[String]) -> Result<()> {
    let usage = "connections validate FILE | preview FILE | import FILE [--allow-duplicates] | export FILE [ID ...] | reload | status";
    let command = args.first().map(String::as_str).unwrap_or("help");
    let result = match command {
        "help" | "--help" => {
            println!("{usage}");
            return Ok(());
        }
        "validate" | "preview" | "import" => {
            let duplicates =
                command == "import" && args.get(2).is_some_and(|x| x == "--allow-duplicates");
            ensure!(args.len() == if duplicates { 3 } else { 2 }, "{usage}");
            let path = Path::new(&args[1]);
            let bytes = read_local(path, MAX_BYTES)?.context("Connection file missing")?;
            let contents = Contents::parse(&bytes)?;
            if command == "validate" {
                for (i, p) in contents.items.iter().enumerate() {
                    p.check().with_context(|| format!("connections[{i}]"))?;
                }
                json!({"valid":true,"connections":contents.items.len(),"folders":contents.layout.folders.len()})
            } else {
                let text = String::from_utf8(bytes)?;
                let preview = rpc(json!({"op":"previewConnections","document":text}))?;
                if command == "preview" {
                    preview
                } else {
                    let indices: Vec<_> = preview["rows"]
                        .as_array()
                        .context("Invalid preview")?
                        .iter()
                        .filter(|row| duplicates || row["duplicate"] == false)
                        .map(|row| row["index"].clone())
                        .collect();
                    rpc(
                        json!({"op":"importConnections","token":preview["token"],"indices":indices,
                        "document":text,"allFolders":true,"allowDuplicates":duplicates}),
                    )?
                }
            }
        }
        "export" => {
            ensure!(args.len() >= 2, "{usage}");
            let file = Path::new(&args[1]);
            let mut body = json!({"op":"exportConnections"});
            if args.len() > 2 {
                body["ids"] = json!(&args[2..]);
            }
            let reply = rpc(body)?;
            let temp = stage(
                file.parent()
                    .filter(|p| !p.as_os_str().is_empty())
                    .unwrap_or(Path::new(".")),
                field(&reply, "document")?.as_bytes(),
            )?;
            temp.persist_noclobber(file)
                .context("Choose a new file for export")?;
            json!({"exported":reply["count"]})
        }
        "status" | "reload" => {
            ensure!(args.len() == 1, "{usage}");
            let state = rpc(
                json!({"op":if command=="reload" {"reloadConnections"} else {"connectionLibrary"}}),
            )?;
            json!({"file":state["path"],"issue":state["issue"],"generation":state["generation"],
                "connections":state["profiles"].as_array().context("Invalid response")?.len().saturating_sub(1),
                "folders":state["layout"]["folders"].as_array().map(Vec::len),
                "credentialCleanupRequired":state["credentialCleanupRequired"]})
        }
        _ => bail!("{usage}"),
    };
    println!("{}", serde_json::to_string_pretty(&result)?);
    ensure!(result["issue"].is_null(), "Connection file needs attention");
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    // Test the same transaction and storage code as the desktop service.
    // No test can read, create, or delete a real Keychain item.
    #[derive(Default)]
    struct FakePasswords {
        accounts: HashSet<String>,
        fail_after: Option<usize>,
        cleanup_fails: bool,
    }
    impl ImportPasswords for FakePasswords {
        fn create(&mut self, account: &str, password: &str) -> Result<()> {
            ensure!(self.fail_after != Some(self.accounts.len()), "denied");
            ensure!(
                !password.is_empty() && self.accounts.insert(account.to_owned()),
                "collision"
            );
            Ok(())
        }
        fn remove(&mut self, account: &str) -> bool {
            !self.cleanup_fails && self.accounts.remove(account)
        }
    }

    fn document(n: usize, folder: &str) -> String {
        let entries: Vec<_> = (0..n)
            .map(|i| {
                json!({
                    "name":format!("{folder}-{i}"), "user":"fixture", "host":"db.example.invalid",
                    "database":format!("db{i}"), "folder":"group", "readonly":folder == "Local",
                })
            })
            .collect();
        json!({"format":"sqlpier.connections/1","folders":[{"id":"group","name":folder}],
            "connections":entries})
        .to_string()
    }

    fn saved(root: &Path, n: usize) -> Result<Profiles> {
        fs::write(root.join(FILE), document(n, "Local"))?;
        let store = Profiles::load(root)?;
        assert_eq!(store.items.len(), n + 1);
        Ok(store)
    }

    fn batch(store: &mut Profiles, root: &Path, n: usize) -> Result<(Value, Value)> {
        let doc = document(n, "Imported");
        let preview = store.transfer_with(
            root,
            &json!({"document":doc}),
            false,
            |_| Ok(()),
            &mut FakePasswords::default(),
        )?;
        let mut request = json!({"token":preview["token"], "document":doc, "indices":[], "sync":[], "credentials":[]});
        for row in preview["rows"].as_array().unwrap() {
            let index = &row["index"];
            if row["passwordState"] == "missing" {
                request["sync"]
                    .as_array_mut()
                    .unwrap()
                    .push(json!({"index":index,"id":row["targetID"]}));
            } else if row["duplicate"] == false {
                request["indices"]
                    .as_array_mut()
                    .unwrap()
                    .push(index.clone());
            } else {
                continue;
            }
            request["credentials"]
                .as_array_mut()
                .unwrap()
                .push(json!({"index":index,"password":"fixture-only"}));
        }
        Ok((preview, request))
    }

    #[test]
    fn sync_only_preserves_ids_groups_grants_and_directory_bytes() -> Result<()> {
        let temp = tempfile::tempdir()?;
        let root = temp.path();
        let mut store = saved(root, 92)?;
        let original = fs::read(root.join(FILE))?;
        store.items[1].remember = true;
        let mut expected = store.items.clone();
        let (preview, request) = batch(&mut store, root, 92)?;
        assert_eq!(preview["passwordSync"], true);
        assert_eq!(preview["rows"][0]["passwordState"], "saved");
        assert!(request["indices"].as_array().unwrap().is_empty());
        let mut vault = FakePasswords::default();
        let result = store.transfer_with(root, &request, true, |_| Ok(()), &mut vault)?;
        assert_eq!(result["imported"], 0);
        assert_eq!(result["folders"], 0);
        assert_eq!(result["synced"], 91);
        assert_eq!(result["skipped"], 1);
        assert_eq!(vault.accounts.len(), 91);
        for (i, p) in expected.iter_mut().skip(2).enumerate() {
            assert_eq!(result["syncedIDs"][i], p.id);
            p.revision += 1;
            p.remember = true;
            assert!(vault.accounts.contains(&key(p)));
        }
        assert_eq!(fs::read(root.join(FILE))?, original);
        assert!(!String::from_utf8(fs::read(root.join(STATE))?)?.contains("fixture-only"));
        assert!(store.items == expected);
        assert!(Profiles::load(root)?.items == expected);
        assert!(
            store
                .transfer_with(root, &request, true, |_| Ok(()), &mut vault)
                .is_err()
        );
        assert_eq!(batch(&mut store, root, 92)?.1["sync"], json!([]));
        Ok(())
    }

    #[test]
    fn display_updates_keep_grants_credentials_and_unselected_profiles() -> Result<()> {
        let temp = tempfile::tempdir()?;
        let root = temp.path();
        let mut store = saved(root, 3)?;
        store.items[1].mcp = McpScope::Read.into();
        store.items[1].access_revision = 7;
        store.items[1].revision = 4;
        store.items[1].remember = true;
        store.items[1].view_revision = 9;
        store.items[1].name = "Custom name".into();
        store.items[1].environment = "Production".into();
        store
            .volatile
            .insert(store.items[2].id.clone(), "only-in-memory".into());
        let volatile = store.volatile.clone();
        let mut expected = store.items.clone();
        let mut doc: Value = serde_json::from_str(&document(3, "Imported"))?;
        doc["connections"][0]["mode"] = json!("Manual");
        doc["connections"][0]["host"] = json!("DB.EXAMPLE.INVALID");
        doc["connections"][1]["folder"] = json!("");
        let doc = doc.to_string();
        let mut vault = FakePasswords {
            fail_after: Some(0),
            ..Default::default()
        };
        let active = |_: &str| -> Result<()> { bail!("active session") };
        let preview =
            store.transfer_with(root, &json!({"document":doc}), false, active, &mut vault)?;
        assert_eq!(preview["profileUpdates"], true);
        let row = &preview["rows"][0];
        assert_eq!(row["updateID"], expected[1].id);
        assert_eq!(row["updateName"], "Custom name");
        assert_eq!(row["updateViewRevision"], 9);
        assert_eq!(row["updateRevision"], 4);
        assert_eq!(row["updateAccessRevision"], 7);
        assert_eq!(row["updateMCP"], true);
        assert_eq!(row["updateRemember"], true);
        assert_eq!(row["updateReadonly"], true);
        assert_eq!(row["updateFields"], json!(["name", "mode", "folder"]));
        let updates = json!([
            {"index":1,"id":expected[2].id,"viewRevision":0},
            {"index":0,"id":expected[1].id,"viewRevision":9},
        ]);
        let req = json!({"document":doc,"indices":[],"token":preview["token"],"updates":updates});
        let result = store.transfer_with(root, &req, true, active, &mut vault)?;
        assert_eq!(
            result["updatedIDs"],
            json!([expected[2].id, expected[1].id])
        );
        assert_eq!(result["updated"], 2);
        assert_eq!(result["skipped"], 1);
        assert_eq!(result["remembered"], 0);
        assert_eq!(result["folders"], 1);
        expected[1].name = "Imported-0".into();
        expected[1].mode = "Manual".into();
        expected[1].view_revision += 1;
        expected[2].name = "Imported-1".into();
        expected[2].view_revision += 1;
        assert!(store.items == expected);
        assert_eq!(store.volatile, volatile);
        assert!(vault.accounts.is_empty());
        assert!(store.file.layout.parent(&expected[2].id).is_empty());
        assert_ne!(
            store.file.layout.parent(&expected[1].id),
            store.file.layout.parent(&expected[3].id)
        );
        let snapshot = fs::read_to_string(root.join(STATE))?;
        assert!(!snapshot.contains("only-in-memory"));
        assert!(serde_json::from_str::<Snapshot>(&snapshot)?.items == expected);
        assert!(
            store
                .transfer_with(root, &req, true, active, &mut vault)
                .is_err()
        );
        let next = store.transfer_with(root, &req, false, active, &mut vault)?;
        assert!(next["rows"][0].get("updateID").is_none());
        assert!(next["rows"][1].get("updateID").is_none());
        assert_eq!(next["rows"][2]["updateFields"], json!(["name", "folder"]));
        Ok(())
    }

    #[test]
    fn update_selection_is_disjoint_and_bound_to_its_preview() -> Result<()> {
        let temp = tempfile::tempdir()?;
        let root = temp.path();
        let mut store = saved(root, 2)?;
        let before = store.items.clone();
        let (preview, batch) = batch(&mut store, root, 3)?;
        let update = json!({"index":0,"id":before[1].id,"viewRevision":0});
        let mut req = json!({"document":batch["document"],"token":preview["token"],"indices":[],"updates":[update]});
        let mut vault = FakePasswords::default();
        for invalid in [
            json!({"updates":[update,update]}),
            json!({"updates":[{"index":0,"id":before[2].id,"viewRevision":0}]}),
            json!({"updates":[{"index":0,"id":before[1].id,"viewRevision":1}]}),
            json!({"updates":[{"index":2,"id":before[1].id,"viewRevision":0}]}),
            json!({"indices":[0],"allowDuplicates":true}),
            json!({"sync":batch["sync"],"credentials":[batch["credentials"][0],batch["credentials"][1]]}),
            json!({"credentials":[batch["credentials"][0]]}),
        ] {
            let mut bad = req.clone();
            bad.as_object_mut()
                .unwrap()
                .extend(invalid.as_object().unwrap().clone());
            assert!(
                store
                    .transfer_with(root, &bad, true, |_| Ok(()), &mut vault)
                    .is_err()
            );
            assert!(vault.accounts.is_empty());
            assert!(store.items == before);
        }
        let mut repeated: Value = serde_json::from_str(batch["document"].as_str().unwrap())?;
        repeated["connections"][1]["database"] = json!("db0");
        let repeated = json!({"document":repeated.to_string()});
        let rows = store.transfer_with(root, &repeated, false, |_| Ok(()), &mut vault)?;
        for i in 0..2 {
            assert!(rows["rows"][i].get("updateID").is_none());
        }
        // Mixing operations on separate rows still publishes a single snapshot.
        req["sync"] = json!([batch["sync"][1]]);
        req["credentials"] = json!([batch["credentials"][1], batch["credentials"][2]]);
        req["indices"] = json!([2]);
        vault.fail_after = Some(1);
        assert!(
            store
                .transfer_with(root, &req, true, |_| Ok(()), &mut vault)
                .is_err()
        );
        assert!(store.items == before);
        assert!(vault.accounts.is_empty());
        vault.fail_after = None;
        let result = store.transfer_with(root, &req, true, |_| Ok(()), &mut vault)?;
        assert_eq!(result["updatedIDs"], json!([before[1].id]));
        assert_eq!(result["syncedIDs"], json!([before[2].id]));
        assert_eq!(result["imported"], 1);
        assert_eq!(result["skipped"], 0);
        assert_eq!(store.items[1].revision, 0);
        assert_eq!(store.items[1].view_revision, 1);
        assert_eq!(store.items[2].revision, 1);
        assert_eq!(store.items[2].view_revision, 0);
        Ok(())
    }

    #[test]
    fn no_sync_for_ambiguous_shared_or_temporary_targets() -> Result<()> {
        let temp = tempfile::tempdir()?;
        let root = temp.path();
        let mut store = saved(root, 4)?;
        store.items[1].mcp = McpScope::Read.into();
        store
            .volatile
            .insert(store.items[2].id.clone(), String::new());
        let mut duplicate = store.items[3].clone();
        duplicate.id = Uuid::new_v4().to_string();
        store.items.push(duplicate);
        let (preview, mut request) = batch(&mut store, root, 4)?;
        assert!(preview["rows"][2].get("updateID").is_none());
        for (i, state) in ["shared", "temporary", "ambiguous", "missing"]
            .iter()
            .enumerate()
        {
            assert_eq!(preview["rows"][i]["passwordState"], *state);
            assert_eq!(preview["rows"][i].get("targetID").is_some(), i == 3);
        }
        let mut vault = FakePasswords::default();
        for i in 0..3 {
            request["sync"] = json!([{"index":i,"id":store.items[i+1].id}]);
            request["credentials"] = json!([{"index":i,"password":"fixture-only"}]);
            assert!(
                store
                    .transfer_with(root, &request, true, |_| Ok(()), &mut vault)
                    .is_err()
            );
        }
        assert!(vault.accounts.is_empty());
        Ok(())
    }

    #[test]
    fn stale_or_incomplete_updates_fail_before_writing() -> Result<()> {
        let temp = tempfile::tempdir()?;
        let root = temp.path();
        let mut store = saved(root, 1)?;
        let (_, request) = batch(&mut store, root, 1)?;
        let mut vault = FakePasswords::default();
        for patch in [
            json!({"sync":[{"index":0,"id":"different"}]}),
            json!({"sync":[request["sync"][0],request["sync"][0]]}),
            json!({"indices":[0],"allowDuplicates":true}),
            json!({"credentials":[]}),
            json!({"credentials":[{"index":0,"password":""}]}),
            json!({"credentials":[request["credentials"][0],request["credentials"][0]]}),
        ] {
            let mut invalid = request.clone();
            invalid
                .as_object_mut()
                .unwrap()
                .extend(patch.as_object().unwrap().clone());
            assert!(
                store
                    .transfer_with(root, &invalid, true, |_| Ok(()), &mut vault)
                    .is_err()
            );
        }
        assert!(
            store
                .transfer_with(root, &request, true, |_| bail!("busy"), &mut vault)
                .is_err()
        );
        store
            .volatile
            .insert(store.items[1].id.clone(), "temporary".into());
        assert!(
            store
                .transfer_with(root, &request, true, |_| Ok(()), &mut vault)
                .is_err()
        );
        store.volatile.clear();
        fs::write(root.join(FILE), document(1, "Concurrent"))?;
        assert!(
            store
                .transfer_with(root, &request, true, |_| Ok(()), &mut vault)
                .is_err()
        );
        assert!(vault.accounts.is_empty());
        assert!(!store.items[1].remember);
        Ok(())
    }

    #[test]
    fn partial_failure_rolls_back_only_its_own_items_then_mixed_import_succeeds() -> Result<()> {
        let temp = tempfile::tempdir()?;
        let root = temp.path();
        let mut store = saved(root, 2)?;
        let original = store.items.clone();
        let before = fs::read(root.join(FILE))?;
        let (_, request) = batch(&mut store, root, 3)?;
        let mut prior = store.items[2].clone();
        prior.revision += 1;
        let mut vault = FakePasswords::default();
        vault.accounts.insert(key(&prior));
        let error = store
            .transfer_with(root, &request, true, |_| Ok(()), &mut vault)
            .unwrap_err();
        assert_eq!(error.to_string(), KEYCHAIN_FAILED);
        assert_eq!(vault.accounts, HashSet::from([key(&prior)]));
        assert!(store.items == original);
        assert_eq!(fs::read(root.join(FILE))?, before);
        let mut vault = FakePasswords::default();
        let result = store.transfer_with(root, &request, true, |_| Ok(()), &mut vault)?;
        assert_eq!(result["imported"], 1);
        assert_eq!(result["synced"], 2);
        assert_eq!(result["remembered"], 3);
        assert_eq!(result["folders"], 1);
        assert!(
            store.items[1..]
                .iter()
                .all(|p| p.remember && !p.mcp.enabled())
        );
        assert!(store.items[1].readonly && !store.items[3].readonly);
        assert!(Profiles::load(root)?.items == store.items);
        Ok(())
    }

    #[test]
    fn private_save_and_cleanup_failures_do_not_publish() -> Result<()> {
        let temp = tempfile::tempdir()?;
        let root = temp.path();
        let mut store = saved(root, 2)?;
        let (_, request) = batch(&mut store, root, 2)?;
        let before = fs::read(root.join(FILE))?;
        fs::rename(root.join(STATE), root.join("fixture-state"))?;
        fs::create_dir(root.join(STATE))?;
        let mut vault = FakePasswords::default();
        assert!(
            store
                .transfer_with(root, &request, true, |_| Ok(()), &mut vault)
                .is_err()
        );
        assert!(vault.accounts.is_empty());
        vault.fail_after = Some(1);
        vault.cleanup_fails = true;
        let error = store
            .transfer_with(root, &request, true, |_| Ok(()), &mut vault)
            .unwrap_err();
        assert_eq!(error.to_string(), "Import stopped. Check Keychain cleanup.");
        assert_eq!(store.library(root)["credentialCleanupRequired"], true);
        assert!(store.items[1..].iter().all(|p| !p.remember));
        assert_eq!(fs::read(root.join(FILE))?, before);
        Ok(())
    }
}
