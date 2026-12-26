use super::*;

fn index(rows: &[(&str, Kind)]) -> Result<Index> {
    let mut index = Index::default();
    for &(name, kind) in rows {
        index.append(name, kind)?;
    }
    index.finish(false)?;
    Ok(index)
}

#[test]
fn partial_search_and_confirmed_results_are_distinct() -> Result<()> {
    let mut stream = Index::default();
    stream.append("Users", Kind::Pending)?;
    assert_eq!(stream.page("north", [0; 3], 50, "", "")[2]["total"], 0);
    stream.append("Users_NORTH", Kind::Pending)?;
    assert_eq!(
        stream.page("north", [0; 3], 50, "", "")[2]["names"],
        json!(["Users_NORTH"])
    );
    let mut ready = stream.snapshot();
    ready.finish(false)?;
    let typed = index(&[("Users_NORTH", Kind::View), ("Users", Kind::Table)])?;
    assert!(ready.matches(&typed));
    assert!(!ready.typed() && typed.typed());
    assert_eq!(
        typed.page("NORTH", [0; 3], 50, "", "")[1]["names"],
        json!(["Users_NORTH"])
    );
    assert!(!typed.matches(&index(&[
        ("Users", Kind::Table),
        ("users_north", Kind::View)
    ])?));
    assert!(!NAMES.contains("TABLE_TYPE") && !NAMES.contains("LIMIT") && !NAMES.contains("OFFSET"));
    assert!(EXACT.ends_with("TABLE_NAME = ?"));
    assert_eq!(Kind::from_server("SYSTEM VIEW"), Kind::View);
    Ok(())
}

#[test]
fn unicode_binary_identity_and_malformed_cache() -> Result<()> {
    let names = ["e\u{301}", "é", "É", "销售_台北", "测试", "a\x60'\\_%;?"];
    let original = index(&names.map(|n| (n, Kind::Table)))?;
    let decoded = Index::decode(&original.encode(), names.len())?;
    assert!(original.matches(&decoded));
    assert_eq!(decoded.prefix("é"), json!(["É", "é"]));
    assert_eq!(
        decoded.page("台北", [0; 3], 1, "", "")[0]["names"],
        json!(["销售_台北"])
    );
    assert_eq!(decoded.page("_%", [0; 3], 2, "", "")[0]["total"], 1);
    for blob in [
        &b"t"[..],
        b"invalid\0",
        b"t\xff\0",
        b"t\0",
        b"tx\0tx\0",
        b"tz\0ta\0",
    ] {
        assert!(Index::decode(blob, blob.iter().filter(|&&c| c == 0).count()).is_err());
    }
    assert!(Index::decode(b"tok\0", 2).is_err());
    assert!(index(&[(&"a".repeat(65), Kind::Pending)]).is_err());
    Ok(())
}

#[test]
fn cache_isolation_expiry_and_rollback() -> Result<()> {
    let dir = tempfile::tempdir()?;
    let p = Profile {
        id: "one".into(),
        database: "Sales".into(),
        ..Profile::default()
    };
    let data = index(&[("A", Kind::Table), ("B", Kind::View)])?;
    assert!(!cache::has_candidate(dir.path(), &p, "server-v1")?);
    cache::write(dir.path(), &p, "server-v1", &data, || true)?;
    assert!(cache::has_candidate(dir.path(), &p, "server-v1")?);
    assert!(!cache::has_candidate(dir.path(), &p, "other-user")?);
    cache::write(dir.path(), &p, "cancelled", &data, || false)?;
    let read = |p: &Profile, key: &str| cache::read(dir.path(), p, key);
    assert!(read(&p, "server-v1")?.unwrap().0.matches(&data));
    assert!(read(&p, "other-user")?.is_none());
    assert!(
        read(
            &Profile {
                database: "sales".into(),
                ..p.clone()
            },
            "server-v1"
        )?
        .is_none()
    );
    assert!(
        read(
            &Profile {
                id: "two".into(),
                ..p.clone()
            },
            "server-v1"
        )?
        .is_none()
    );
    let c = rusqlite::Connection::open(dir.path().join("catalog-v1.sqlite3"))?;
    c.execute_batch(
        "CREATE TRIGGER fail BEFORE INSERT ON snapshots BEGIN SELECT RAISE(ABORT,'stop'); END;",
    )?;
    assert!(cache::write(dir.path(), &p, "server-v2", &Index::default(), || true).is_err());
    assert!(read(&p, "server-v1")?.unwrap().0.matches(&data));
    c.execute("UPDATE snapshots SET saved=unixepoch()-86402", [])?;
    assert!(!read(&p, "server-v1")?.unwrap().1);
    c.execute("UPDATE snapshots SET saved=0", [])?;
    assert!(!cache::has_candidate(dir.path(), &p, "server-v1")?);
    assert!(read(&p, "server-v1")?.is_none());
    cache::forget(dir.path(), &p.id)?;
    assert_eq!(
        c.query_row("SELECT COUNT(*) FROM snapshots", [], |r| r.get::<_, i32>(0))?,
        0
    );
    Ok(())
}

#[test]
fn shared_subscribers_cancel_and_expire_independently() -> Result<()> {
    let load = Arc::new(Load {
        source: None,
        id: "a".into(),
        revision: 1,
        database: "db".into(),
        job: Job::new("a".into(), String::new(), 0)?,
        state: Mutex::default(),
        changed: Condvar::new(),
    });
    let catalogs = Catalogs::default();
    let a = json!({"catalog":"first"});
    let b = json!({"catalog":"second"});
    for r in [&a, &b] {
        catalogs.0.lock().unwrap().tickets.insert(
            field(r, "catalog")?.to_owned(),
            Ticket {
                load: load.clone(),
                touched: Instant::now(),
                cancelled: false,
            },
        );
    }
    catalogs.0.lock().unwrap().waiters = 8;
    assert_eq!(catalogs.wait(&load, &json!({"version":0}))?["retry"], true);
    catalogs.0.lock().unwrap().waiters = 0;
    assert!(load.join(true));
    assert!(load.state.lock().unwrap().force);
    load.update(|s| s.skipping_types = true);
    assert!(!load.join(true));
    assert!(load.join(false));
    let typed = Arc::new(index(&[("orders", Kind::Table)])?);
    load.update(|s| {
        s.index = typed;
        s.names_ready = true;
        s.verified = true;
    });
    let exact = json!({"catalog":"first","name":"orders"});
    assert_eq!(
        catalogs.exact(&load, &exact, || panic!("no credential lookup"))?["kind"],
        "table"
    );
    catalogs.close(&a, false)?;
    assert!(!load.cancelled());
    catalogs.close(&a, true)?;
    assert!(catalogs.get("first").is_err());
    assert!(!load.cancelled());
    assert!(load.page(json!({"limit":501})).is_err());
    assert!(load.page(json!({"limit":1,"starts":[0,-1,0]})).is_err());
    catalogs.close(&b, false)?;
    assert!(load.cancelled());
    load.update(|s| s.finished = true);
    catalogs.reap(Instant::now() + IDLE);
    assert!(catalogs.get("second").is_err());
    Ok(())
}

#[test]
#[ignore = "Release performance fixture, run explicitly with --ignored --nocapture"]
fn large_directory() -> Result<()> {
    const N: usize = 382635;
    let dir = tempfile::tempdir()?;
    let p = Profile {
        id: "benchmark".into(),
        database: "example".into(),
        ..Profile::default()
    };
    let start = Instant::now();
    let mut data = Index::default();
    for i in 0..N {
        let n = i * 103 % N;
        data.append(
            &format!("orders_shard_{n:06}"),
            if n.is_multiple_of(1000) {
                Kind::View
            } else {
                Kind::Table
            },
        )?;
    }
    let built = start.elapsed();
    data.finish(false)?;
    let sorted = start.elapsed();
    cache::write(dir.path(), &p, "benchmark", &data, || true)?;
    println!(
        "objects={N} build={built:?} sort={:?} persist={:?}",
        sorted - built,
        start.elapsed() - sorted
    );
    drop(data);
    let mut times = Vec::new();
    for _ in 0..5 {
        let start = Instant::now();
        let d = cache::read(dir.path(), &p, "benchmark")?.unwrap().0;
        assert_eq!(d.len(), N);
        let page = d.page("", [0; 3], 250, "", "");
        assert_eq!(page[0]["names"].as_array().unwrap().len(), 250);
        let read = start.elapsed();
        let hits = d.page("_382634", [0; 3], 250, "", "");
        assert_eq!(hits[0]["names"], json!(["orders_shard_382634"]));
        let searched = start.elapsed();
        assert_eq!(d.prefix("orders_shard_38263").as_array().unwrap().len(), 5);
        let completed = start.elapsed();
        assert_eq!(
            d.page("orDeRs", [0; 3], 250, "orders_shard_382634", "")[0]["names"][249],
            "orders_shard_382634"
        );
        times.push((
            read,
            searched - read,
            completed - searched,
            start.elapsed() - completed,
        ));
    }
    println!("hot-cache/rare-search/prefix/broad-search={times:?}");
    Ok(())
}

#[test]
fn replacing_profile_cancels_only_its_catalog_and_probes() -> Result<()> {
    let load = Arc::new(Load {
        source: None,
        id: "a".into(),
        revision: 1,
        database: "db".into(),
        job: Job::new("a".into(), String::new(), 0)?,
        state: Mutex::default(),
        changed: Condvar::new(),
    });
    let catalogs = Catalogs::default();
    let probe = Job::new("a".into(), String::new(), 0)?;
    let other = Job::new("b".into(), String::new(), 0)?;
    {
        let mut registry = catalogs.0.lock().unwrap();
        registry.running.push(Arc::downgrade(&load));
        registry.probes.insert("target".into(), probe.clone());
        registry.probes.insert("other".into(), other.clone());
        registry.tickets.insert(
            "target".into(),
            Ticket {
                load: load.clone(),
                touched: Instant::now(),
                cancelled: false,
            },
        );
    }
    let dir = tempfile::tempdir()?;
    catalogs.forget(dir.path(), "a");
    assert!(load.cancelled() && probe.cancel.load(Ordering::Acquire));
    assert!(!other.cancel.load(Ordering::Acquire));
    assert!(catalogs.get("target").is_err());
    Ok(())
}
