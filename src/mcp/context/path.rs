//! One opt-in metadata read, independent of path length. Traverse only declared
//! constraints in the selected database. No sampled values or guessed joins.
use super::Problem;
use serde::Deserialize;
use serde_json::{Value, json};
use std::collections::{HashMap, VecDeque, hash_map::Entry};

pub(super) fn query(lite: bool) -> &'static str {
    if lite {
        // SQLite accepts a different spelling of the parent name and implicit
        // references to its primary key. Resolve both in declaration order.
        "SELECT s.name,f.id,f.seq+1,f.`from`,p.name,c.name, \
         (SELECT MAX(pk) FROM pragma_table_xinfo(f.`table`) WHERE f.`to` IS NULL) \
         FROM sqlite_schema AS s JOIN pragma_foreign_key_list(s.name) AS f \
         LEFT JOIN sqlite_schema AS p ON p.type='table' AND p.name=f.`table` COLLATE NOCASE \
         LEFT JOIN pragma_table_xinfo(f.`table`) AS c ON (f.`to` IS NULL AND c.pk=f.seq+1) \
             OR c.name=f.`to` COLLATE NOCASE \
         WHERE s.type='table' ORDER BY s.name,f.id,f.seq"
    } else {
        "SELECT k.TABLE_NAME,k.CONSTRAINT_NAME,k.ORDINAL_POSITION,k.COLUMN_NAME,k.REFERENCED_TABLE_NAME,k.REFERENCED_COLUMN_NAME \
         FROM information_schema.KEY_COLUMN_USAGE AS k \
         WHERE k.TABLE_SCHEMA=DATABASE() AND k.REFERENCED_TABLE_SCHEMA=DATABASE() \
         AND CAST(k.TABLE_SCHEMA AS BINARY)=CAST(k.REFERENCED_TABLE_SCHEMA AS BINARY) \
         ORDER BY CAST(k.TABLE_NAME AS BINARY),CAST(k.CONSTRAINT_NAME AS BINARY),k.ORDINAL_POSITION"
    }
}

#[derive(Deserialize)]
struct Column<'a> {
    source: &'a str,
    constraint: &'a str,
    position: &'a str,
    source_column: &'a str,
    target: &'a str,
    target_column: &'a str,
    #[serde(default)]
    implicit_key_size: Option<&'a str>,
}

/// Each ordered key is one edge, including composite keys. BFS visits each
/// table once. SQL ordering breaks ties without enumerating every possible path.
pub(super) fn shortest(rows: &Value, from: &str, to: &str, lite: bool) -> Result<Value, Problem> {
    let columns: Vec<Column<'_>> =
        Deserialize::deserialize(rows).map_err(|_| Problem::IncompleteKeys)?;
    let mut graph = HashMap::<_, Vec<_>>::new();
    for key in columns.chunk_by(|a, b| a.source == b.source && a.constraint == b.constraint) {
        let first = &key[0];
        if first
            .implicit_key_size
            .is_some_and(|n| n.parse::<usize>() != Ok(key.len()))
            || key
                .iter()
                .enumerate()
                .any(|(i, c)| c.position.parse::<usize>() != Ok(i + 1) || c.target != first.target)
        {
            return Err(Problem::IncompleteKeys);
        }
        graph
            .entry(first.source)
            .or_default()
            .push((first.target, key, false));
        graph
            .entry(first.target)
            .or_default()
            .push((first.source, key, true));
    }
    let canonical = |name: &str| {
        graph.keys().copied().find(|table| {
            if lite {
                table.eq_ignore_ascii_case(name)
            } else {
                *table == name
            }
        })
    };
    let (Some(start), Some(end)) = (canonical(from), canonical(to)) else {
        return Ok(json!([]));
    };
    let mut queue = VecDeque::from([start]);
    let mut previous = HashMap::new();
    while let Some(table) = queue.pop_front() {
        if table == end {
            break;
        }
        for &(next, key, reverse) in &graph[table] {
            if next != start
                && let Entry::Vacant(slot) = previous.entry(next)
            {
                slot.insert((table, key, reverse));
                queue.push_back(next);
            }
        }
    }
    let mut steps = Vec::new();
    let mut cursor = end;
    while let Some(&(source, key, reverse)) = previous.get(cursor) {
        let pairs: Vec<_> = key
            .iter()
            .map(|c| {
                if reverse {
                    [c.target_column, c.source_column]
                } else {
                    [c.source_column, c.target_column]
                }
            })
            .collect();
        steps.push(json!({
            "from":source, "to":cursor, "constraint":key[0].constraint,
            "direction":if reverse {"incoming"} else {"outgoing"}, "columns":pairs
        }));
        cursor = source;
    }
    steps.reverse();
    Ok(Value::Array(steps))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn directed_columns_cycles_and_incomplete_metadata() {
        crate::policy::read(query(false)).unwrap();
        crate::policy::sqlite_read(query(true), true).unwrap();
        let keys = json!([
            ["A", "parent", "1", "owner", "A", "id"],
            ["B", "fk", "1", "x", "A", "id"],
            ["B", "fk", "2", "y", "A", "tenant"],
            ["C", "fk", "1", "z", "B", "id"],
            ["D", "fk", "1", "q", "C", "id"],
            ["D", "other", "1", "r", "A", "id"],
            ["E", "fk", "1", "u", "F", "id"]
        ]);
        let steps = shortest(&keys, "a", "C", true).unwrap();
        assert_eq!(steps.as_array().unwrap().len(), 2);
        assert_eq!(steps[0]["to"], "B");
        assert_eq!(steps[0]["columns"], json!([["id", "x"], ["tenant", "y"]]));
        assert_eq!(
            shortest(&keys, "C", "A", false).unwrap()[1]["direction"],
            "outgoing"
        );
        assert_eq!(
            shortest(&keys, "D", "A", false)
                .unwrap()
                .as_array()
                .unwrap()
                .len(),
            1
        );
        assert_eq!(shortest(&keys, "A", "F", false).unwrap(), json!([]));
        assert_eq!(shortest(&keys, "a", "C", false).unwrap(), json!([]));
        for broken in [
            json!([["B", "fk", "2", "y", "A", "tenant"]]),
            json!([["B", "fk", "1", "y", "A", null]]),
            json!([
                ["B", "fk", "1", "x", "A", "id"],
                ["B", "fk", "2", "y", "C", "id"]
            ]),
        ] {
            assert_eq!(
                shortest(&broken, "A", "B", false),
                Err(Problem::IncompleteKeys)
            );
        }
    }
}
