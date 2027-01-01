//! The editable/portable format has no field for a password, Keychain reference or MCP grant.
use super::*;
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;

pub(super) const FORMAT: &str = "sqlpier.connections/1";
pub(super) const MAX_BYTES: usize = 4 << 20;
const MAX_ITEMS: usize = 5000;
const MAX_DEPTH: usize = 32;

#[derive(Clone, Serialize, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub(super) struct Group {
    pub id: String,
    pub name: String,
}

#[derive(Default, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(in crate::service) struct Layout {
    pub(super) folders: Vec<Group>,
    pub(super) parents: BTreeMap<String, String>,
}

impl Layout {
    pub(super) fn parent(&self, id: &str) -> &str {
        self.parents.get(id).map(String::as_str).unwrap_or("")
    }
    pub(super) fn check(&self, profiles: &[Profile]) -> Result<()> {
        ensure!(
            self.folders.len() + profiles.len() <= MAX_ITEMS + 1,
            "Too many entries (maximum 5000)"
        );
        let folders: HashSet<_> = self.folders.iter().map(|f| f.id.as_str()).collect();
        let ids: HashSet<_> = profiles.iter().map(|p| p.id.as_str()).collect();
        ensure!(ids.len() == profiles.len(), "Duplicate connection ID");
        ensure!(folders.len() == self.folders.len(), "Duplicate folder ID");
        let mut names = HashSet::new();
        for (i, f) in self.folders.iter().enumerate() {
            ensure!(
                valid_id(&f.id)
                    && !ids.contains(f.id.as_str())
                    && !f.name.trim().is_empty()
                    && f.name.len() <= 512
                    && !f.name.chars().any(char::is_control),
                "folders[{}]: invalid ID or name",
                i
            );
            ensure!(
                names.insert((self.parent(&f.id), f.name.trim().to_lowercase())),
                "folders[{}]: duplicate sibling name",
                i
            );
            let mut cur = f.id.as_str();
            for _ in 0..MAX_DEPTH {
                cur = self.parent(cur);
                if cur.is_empty() {
                    break;
                }
            }
            ensure!(cur.is_empty(), "folders[{}]: cycle or depth exceeds 32", i);
        }
        for (id, parent) in &self.parents {
            ensure!(
                id != "demo"
                    && (ids.contains(id.as_str()) || folders.contains(id.as_str()))
                    && folders.contains(parent.as_str()),
                "Unknown folder or connection in layout"
            );
        }
        Ok(())
    }
    /// Both layouts have already been validated. Resolve each imported group
    /// once, sharing existing siblings by trimmed, case-insensitive name.
    pub(super) fn merge_folders(
        &mut self,
        source: &Self,
        selected: &[&str],
    ) -> HashMap<String, String> {
        let names: HashMap<_, _> = source
            .folders
            .iter()
            .map(|f| (f.id.as_str(), f.name.as_str()))
            .collect();
        let mut siblings: HashMap<_, _> = self
            .folders
            .iter()
            .map(|f| {
                (
                    (self.parent(&f.id).to_owned(), f.name.trim().to_lowercase()),
                    f.id.clone(),
                )
            })
            .collect();
        let mut mapped = HashMap::from([(String::new(), String::new())]);
        for &group in selected {
            let mut cur = group;
            let mut pending = Vec::new();
            while !mapped.contains_key(cur) {
                pending.push(cur);
                cur = source.parent(cur);
            }
            for id in pending.into_iter().rev() {
                let parent = &mapped[source.parent(id)];
                let name = names[id].trim();
                let target = siblings
                    .entry((parent.clone(), name.to_lowercase()))
                    .or_insert_with(|| {
                        let uid = format!("folder-{}", Uuid::new_v4());
                        if !parent.is_empty() {
                            self.parents.insert(uid.clone(), parent.clone());
                        }
                        self.folders.push(Group {
                            id: uid.clone(),
                            name: name.into(),
                        });
                        uid
                    });
                mapped.insert(id.to_string(), target.clone());
            }
        }
        mapped
    }
}

pub(in crate::service) fn valid_id(id: &str) -> bool {
    !id.is_empty()
        && id != "demo"
        && id.len() <= 96
        && id
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"_-.".contains(&b))
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Folder {
    id: String,
    name: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    parent: String,
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Entry {
    #[serde(default)]
    id: String,
    name: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    folder: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    sqlite: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    host: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    port: Option<u16>,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    user: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    database: String,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    databases: Vec<String>,
    #[serde(default)]
    tls: bool,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    ca: String,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    ssh: String,
    #[serde(default)]
    mode: Option<String>,
    #[serde(default)]
    environment: Option<String>,
    #[serde(default)]
    readonly: Option<bool>,
}

impl Entry {
    fn from_profile(p: &Profile, layout: &Layout) -> Self {
        let network = p.sqlite.is_empty();
        Self {
            id: p.id.clone(),
            name: p.name.clone(),
            folder: layout.parent(&p.id).to_owned(),
            sqlite: p.sqlite.clone(),
            host: network.then(|| p.host.clone()),
            port: network.then_some(p.port),
            user: if network {
                p.user.clone()
            } else {
                String::new()
            },
            database: if network {
                p.database.clone()
            } else {
                String::new()
            },
            databases: p.databases.clone(),
            tls: p.tls,
            ca: p.ca.clone(),
            ssh: p.ssh.clone(),
            mode: Some(p.mode.clone()),
            environment: Some(p.environment.clone()),
            readonly: Some(p.readonly),
        }
    }
    fn into_profile(self, layout: &mut Layout) -> Result<Profile> {
        let local = !self.sqlite.is_empty();
        let environment = self
            .environment
            .unwrap_or_else(|| if local { "Local" } else { "Development" }.to_owned());
        let mode = self.mode.unwrap_or_else(|| "Auto".to_owned());
        ensure!(self.id.is_empty() || valid_id(&self.id), "invalid ID");
        ensure!(
            matches!(
                environment.as_str(),
                "Local" | "Development" | "Testing" | "Staging" | "Production"
            ),
            "invalid environment"
        );
        ensure!(matches!(mode.as_str(), "Auto" | "Manual"), "invalid mode");
        ensure!(
            !self.name.chars().any(char::is_control)
                && !self.user.contains('\0')
                && !self.database.contains('\0')
                && !self.ca.contains('\0'),
            "invalid character"
        );
        if local {
            ensure!(
                self.host.is_none()
                    && self.port.is_none()
                    && self.user.is_empty()
                    && self.database.is_empty()
                    && self.databases.is_empty()
                    && !self.tls
                    && self.ssh.is_empty()
                    && self.ca.is_empty(),
                "SQLite cannot use server settings"
            );
        }
        let id = if self.id.is_empty() {
            Uuid::new_v4().to_string()
        } else {
            self.id
        };
        let mut p = Profile {
            id,
            name: self.name,
            host: self.host.unwrap_or_else(|| "127.0.0.1".into()),
            port: self.port.unwrap_or(3306),
            user: self.user,
            database: self.database,
            databases: self.databases,
            tls: self.tls,
            ssh: self.ssh,
            ca: self.ca,
            mode,
            readonly: self.readonly.unwrap_or(environment == "Production"),
            environment,
            ..Profile::default()
        };
        if local {
            let path = Path::new(&self.sqlite);
            ensure!(
                path.is_absolute() && !self.sqlite.contains('\0'),
                "SQLite requires an absolute path"
            );
            p.sqlite = self.sqlite;
            p.host = "SQLite".into();
            p.database = "main".into();
            p.port = 0;
        }
        p.check_settings()?;
        if !self.folder.is_empty() {
            layout.parents.insert(p.id.clone(), self.folder);
        }
        Ok(p)
    }
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Document {
    format: String,
    #[serde(default)]
    folders: Vec<Folder>,
    connections: Vec<Entry>,
}

pub(super) struct Contents {
    pub items: Vec<Profile>,
    pub layout: Layout,
}

impl Contents {
    pub fn parse(raw: &[u8]) -> Result<Self> {
        ensure!(raw.len() <= MAX_BYTES, "Connection file exceeds 4 MiB");
        // Do not echo untrusted strings or a pasted password in diagnostics.
        let doc: Document = serde_json::from_slice(raw).map_err(|e| {
            anyhow::anyhow!(
                "Invalid JSON or field at line {}, column {}",
                e.line(),
                e.column()
            )
        })?;
        ensure!(doc.format == FORMAT, "Expected sqlpier.connections/1");
        ensure!(
            doc.connections.len() + doc.folders.len() <= MAX_ITEMS,
            "Too many entries (maximum 5000)"
        );
        let mut layout = Layout::default();
        for f in doc.folders {
            if !f.parent.is_empty() {
                layout.parents.insert(f.id.clone(), f.parent);
            }
            layout.folders.push(Group {
                id: f.id,
                name: f.name,
            });
        }
        let mut items = Vec::with_capacity(doc.connections.len());
        for (i, e) in doc.connections.into_iter().enumerate() {
            let p = e
                .into_profile(&mut layout)
                .with_context(|| format!("connections[{i}]"))?;
            items.push(p);
        }
        layout.check(&items)?;
        Ok(Self { items, layout })
    }
}

pub(super) fn encode(items: &[Profile], layout: &Layout) -> Result<Vec<u8>> {
    layout.check(items)?;
    let doc = Document {
        format: FORMAT.into(),
        folders: layout
            .folders
            .iter()
            .map(|f| Folder {
                id: f.id.clone(),
                name: f.name.clone(),
                parent: layout.parent(&f.id).to_owned(),
            })
            .collect(),
        connections: items
            .iter()
            .filter(|p| p.id != "demo")
            .map(|p| Entry::from_profile(p, layout))
            .collect(),
    };
    let mut bytes = serde_json::to_vec_pretty(&doc)?;
    bytes.push(b'\n');
    ensure!(bytes.len() <= MAX_BYTES, "Connection file exceeds 4 MiB");
    Ok(bytes)
}
