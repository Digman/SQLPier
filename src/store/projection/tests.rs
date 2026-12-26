use super::*;
use crate::store::CellFormat;
use std::cell::Cell as Counter;

fn fixture() -> Result<Mutex<Store>> {
    let mut store = Store::new(2_000_000)?;
    store.enable_deferred()?;
    store.begin(vec!["id".into(), "note".into()], 0)?;
    store.push_marked(
        vec![
            vec![Some("9007199254740993".into()), Some("Hi".into())],
            vec![Some("9007199254740992".into()), None],
            vec![Some("7".into()), Some("base64:AP8=".into())],
        ],
        vec![(2, 1, false)],
        vec!["it".into(), "in".into(), "ib".into()],
    )?;
    store.stage_cell(1, 1, b"hidden", CellFormat::Text)?;
    store.push_marked(
        vec![
            vec![Some("7".into()), Some("base64:AP8=".into())],
            vec![Some("-1".into()), Some(String::new())],
            vec![Some("9".into()), Some("中文 hi".into())],
        ],
        vec![],
        vec!["it".into(), "it".into(), "it".into()],
    )?;
    store.finished = true;
    Ok(Mutex::new(store))
}

fn query() -> Result<Query> {
    Ok(serde_json::from_value(json!({
        "set":0, "columns":["id","note"], "pages":2, "count":6, "lite":true,
        "truncated":false, "search":"", "order":{"column":0,"ascending":true}
    }))?)
}

#[test]
fn search_matches_the_desktop_real_and_unicode_display() -> Result<()> {
    let mut store = Store::new(2_000_000)?;
    store.begin(vec!["id".into(), "note".into()], 0)?;
    let rows = vec![
        vec![Some(1e20_f64.to_string()), Some("Straße".into())],
        vec![Some(1e-7_f64.to_string()), Some("κόσμος".into())],
        vec![Some((-0.0_f64).to_string()), Some("中文 Жук".into())],
    ];
    store.push_marked(rows.clone(), vec![], vec!["rt".into(); 3])?;
    store.finished = true;
    let store = Mutex::new(store);
    for (needle, row) in [
        ("1e+20", 0),
        ("1E-07", 1),
        ("-0.0", 2),
        ("strasse", 0),
        ("ΚΌΣΜΟΣ", 1),
        ("中文 ЖУК", 2),
    ] {
        let mut q = query()?;
        q.search = needle.into();
        q.count = rows.len();
        q.pages = 1;
        q.order = None;
        let hit = project(&store, q, None, &|| false)?;
        assert_eq!(hit["rows"], json!([rows[row]]), "{needle}");
    }
    assert_eq!(display_real(1.0), "1.0");
    assert_eq!(display_real(1e-4), "0.0001");
    assert_eq!(display_real(-2.5e-105), "-2.5e-105");
    Ok(())
}

#[test]
fn sorted_origins_restore_typed_cells_and_never_overwrite_the_source() -> Result<()> {
    let store = fixture()?;
    let original = store.lock().unwrap().read_page(0, 0, true)?;
    let first = project(&store, query()?, None, &|| false)?;
    assert_eq!(first["matches"], 6);
    assert_eq!(
        first["origins"],
        json!([[1, 1], [0, 2], [1, 0], [1, 2], [0, 1], [0, 0]])
    );
    assert_eq!(first["binaryCells"], json!([[1, 1]]));
    assert_eq!(
        first["sqliteTypes"],
        json!(["it", "ib", "it", "it", "in", "it"])
    );
    assert_eq!(first["deferredCells"][0]["row"], 0);
    let cell = serde_json::from_value(json!({
        "set":0,"page":first["origins"][0][0],"row":first["origins"][0][1],
        "column":1,"offset":0,"length":6
    }))?;
    assert_eq!(
        store.lock().unwrap().cell(cell)?["data"],
        STANDARD.encode(b"hidden")
    );
    assert_eq!(store.lock().unwrap().read_page(0, 0, true)?, original);
    let mut desc = query()?;
    desc.order.as_mut().unwrap().ascending = false;
    let reversed = project(&store, desc, None, &|| false)?;
    assert_eq!(
        reversed["origins"],
        json!([[0, 0], [0, 1], [1, 2], [0, 2], [1, 0], [1, 1]])
    );
    let previous = Uuid::parse_str(first["view"].as_str().unwrap())?;
    let current = Uuid::parse_str(reversed["view"].as_str().unwrap())?;
    store.lock().unwrap().release_projection(Some(previous));
    assert!(page(&store, previous, 0, 0, None, &|| false).is_err());
    assert!(page(&store, current, 1, 0, None, &|| false).is_err());
    assert!(page(&store, current, 0, 1, None, &|| false).is_err());
    assert_eq!(page(&store, current, 0, 0, None, &|| false)?, reversed);
    store.lock().unwrap().release_projection(Some(current));
    assert!(page(&store, current, 0, 0, None, &|| false).is_err());
    Ok(())
}

#[test]
fn search_combines_column_predicates_skips_lazy_values_and_rejects_bad_snapshots() -> Result<()> {
    let store = fixture()?;
    let mut q = query()?;
    q.search = "HI".into();
    q.condition = Some(serde_json::from_value(json!({
        "column":0, "kind":"number", "op":"lt", "value":"9007199254740993"
    }))?);
    let hit = project(&store, q, None, &|| false)?;
    assert_eq!(hit["rows"], json!([["9", "中文 hi"]]));
    assert_eq!(hit["deferred"], true);
    let mut q = query()?;
    q.order = None;
    q.search = "hidden".into();
    let absent = project(&store, q, None, &|| false)?;
    assert_eq!(absent["displayPages"], 0);
    assert_eq!(absent["rows"], json!([]));
    let mut q = query()?;
    q.order.as_mut().unwrap().column = 1;
    assert!(project(&store, q, None, &|| false).is_err());
    assert!(store.lock().unwrap().projection.is_none());
    let mut q = query()?;
    q.count = 7;
    assert!(project(&store, q, None, &|| false).is_err());
    let mut q = query()?;
    q.truncated = true;
    assert!(project(&store, q, None, &|| false).is_err());
    let mut q = query()?;
    q.columns.swap(0, 1);
    assert!(project(&store, q, None, &|| false).is_err());
    let visited = Counter::new(0);
    assert!(
        project(&store, query()?, None, &|| {
            visited.set(visited.get() + 1);
            visited.get() >= 3
        })
        .is_err()
    );
    assert!(store.lock().unwrap().projection.is_none());
    store.lock().unwrap().finished = false;
    assert!(project(&store, query()?, None, &|| false).is_err());
    Ok(())
}

#[test]
fn external_merge_orders_equal_rows_stably_and_checks_for_cancellation() -> Result<()> {
    let mut sorter = Sorter::default();
    for n in 0..65_540_u32 {
        sorter.add(Key::new(3, (n % 2).to_string().into_bytes())?, n, 8, true)?;
    }
    let mut index = Index::new(Uuid::new_v4(), 0);
    let ticks = Counter::new(0);
    sorter.finish(&mut index, true, &|| {
        ticks.set(ticks.get() + 1);
        Ok(())
    })?;
    index.finish();
    assert!(ticks.get() > 60);
    assert_eq!(index.positions.len(), 65_540);
    assert_eq!(index.ends[0], 250);
    assert_eq!(index.ends.last(), Some(&65_540));
    assert_eq!(&index.positions[..3], &[1, 3, 5]);
    assert_eq!(index.positions[32_769], 65_539);
    assert_eq!(index.positions[32_770], 0);
    Ok(())
}

#[test]
fn column_comparisons_distinguish_numbers_text_blobs_and_empty_values() -> Result<()> {
    let text = |value: &str| Key::new(3, value.as_bytes().to_vec()).unwrap();
    assert!(text("item2").compare(&text("item10")).is_lt());
    assert!(text("ä").compare(&text("z")).is_gt());
    assert!(text("item02").compare(&text("item2")).is_lt());
    let zero = Key::new(1, b"0".to_vec())?;
    assert!(Key::new(1, b"-inf".to_vec())?.compare(&zero).is_lt());
    assert!(Key::new(1, b"inf".to_vec())?.compare(&zero).is_gt());
    assert!(Key::new(1, b"NaN".to_vec()).is_err());
    assert!(Key::new(1, b"1e999".to_vec()).is_err());
    assert!(text("Жук2").compare(&text("ЖУК10")).is_lt());
    assert!(text("straße2").compare(&text("STRASSE10")).is_lt());
    assert!(!text("é").compare(&text("e\u{301}")).is_eq());
    assert!(text("-1.000000000000000001").compare(&text("-1")).is_lt());
    let tiny = format!("-1.{}1", "0".repeat(43));
    assert!(text(&tiny).compare(&text("-1")).is_lt());
    assert!(text("-2e-400").compare(&text("-1e-400")).is_lt());
    assert!(text("1e-400").compare(&text("0")).is_gt());
    assert!(
        text("18446744073709551614")
            .compare(&text("18446744073709551615"))
            .is_lt()
    );
    let reference = Key::new(1, b"2.000".to_vec())?;
    assert!(reference.compare(&Key::new(1, b"2e0".to_vec())?).is_eq());
    assert!(reference.compare(&text("2.000")).is_lt());
    let condition = Condition {
        column: 0,
        op: Op::Eq,
        kind: "binary".into(),
        value: "AP8=".into(),
    };
    let reference = condition.operand()?;
    for (binary, flag, pass) in [
        (true, b'b', true),
        (true, b't', false),
        (false, b't', false),
    ] {
        let value = Cell {
            binary,
            flag,
            raw: Some("base64:AP8="),
        };
        assert_eq!(condition.matches(value, &reference)?, pass);
    }
    let empty = Condition {
        column: 0,
        op: Op::Empty,
        kind: "null".into(),
        value: String::new(),
    };
    let reference = empty.operand()?;
    for (raw, binary, pass) in [
        (None, false, false),
        (Some(""), false, true),
        (Some("base64:"), true, true),
    ] {
        assert_eq!(
            empty.matches(
                Cell {
                    raw,
                    binary,
                    flag: b't'
                },
                &reference
            )?,
            pass
        );
    }
    Ok(())
}
