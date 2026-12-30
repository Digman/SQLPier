import Foundation

extension SQLSnippet {
  enum Group: String, CaseIterable {
    case mine, query, join, write, aggregate, date, text, condition, advanced, schema, inspect, transaction, json
    var key: String { "snippet.group." + rawValue }
    var title: String { L(key) }
  }
  enum Feature { case cte, recursiveCTE, window, json, pretty, upsert }

  func supports(_ words: SQLVocabulary) -> Bool {
    guard engine.includes(words.dialect) else { return false }
    switch requires {
    case .cte: return words.keywords.contains("WITH")
    case .recursiveCTE: return words.keywords.contains("RECURSIVE")
    case .window: return words.functions["ROW_NUMBER"] != nil
    case .json: return words.functions["JSON_EXTRACT"] != nil
    case .pretty: return words.functions["JSON_PRETTY"] != nil
    case .upsert: return words.dialect.supports(sqlite: 32400)
    case nil: return true
    }
  }

  private static func template(
    _ group: Group, _ trigger: String, _ sql: String, scope: Scope? = nil, requires: Feature? = nil
  ) -> SQLSnippet {
    let titleKey = "snippet.title." + trigger
    return SQLSnippet(trigger: trigger, body: sql, name: L(titleKey),
      scope: scope, group: group, requires: requires)
  }

  static let builtIn: [SQLSnippet] = [
    template(.query, "selall", "SELECT *\nFROM ${selection}${cursor}\nLIMIT 100;"),
    template(.query, "selwhere", "SELECT *\nFROM ${selection}\nWHERE ${cursor}\nLIMIT 100;"),
    template(.query, "selcount", "SELECT COUNT(*)\nFROM ${selection}${cursor};"),
    template(.query, "seldistinct", "SELECT DISTINCT ${selection}\nFROM ${cursor}\nLIMIT 100;"),
    template(.query, "selorder",
      "SELECT *\nFROM ${selection}${cursor}\nORDER BY created_at DESC, id DESC\nLIMIT 100;"),
    template(.query, "selpage", "SELECT *\nFROM ${selection}${cursor}\nORDER BY id\nLIMIT 50 OFFSET 0;"),
    template(.query, "selafter", "SELECT *\nFROM ${selection}\nWHERE id > ${cursor}\nORDER BY id\nLIMIT 50;"),
    template(.query, "selin", "SELECT *\nFROM ${selection}\nWHERE id IN (${cursor})\nLIMIT 100;"),
    template(.query, "selbetween",
      "SELECT *\nFROM ${selection}${cursor}\nWHERE amount BETWEEN 10 AND 100\nLIMIT 100;"),
    template(.query, "sellike", "SELECT *\nFROM ${selection}\nWHERE name LIKE '${cursor}%'\nLIMIT 100;"),

    template(.join, "joinleft", "LEFT JOIN ${selection}\n  ON ${cursor}"),
    template(.join, "joininner", "INNER JOIN ${selection}\n  ON ${cursor}"),
    template(.join, "joinexists",
      "WHERE EXISTS (\n  SELECT 1 FROM ${selection} AS child\n  WHERE child.parent_id = ${cursor}\n)"),
    template(.join, "joinmissing",
      "WHERE NOT EXISTS (\n  SELECT 1 FROM ${selection} AS child\n  WHERE child.parent_id = ${cursor}\n)"),
    template(.join, "unionall", "SELECT id, name FROM ${selection}\nUNION ALL\nSELECT id, name FROM ${cursor};"),

    template(.write, "insrow", "INSERT INTO ${selection} (id, name)\nVALUES (?, ${cursor}?);"),
    template(.write, "insmany", "INSERT INTO ${selection} (id, name)\nVALUES\n  (?, ${cursor}?),\n  (?, ?);"),
    template(.write, "insselect",
      "INSERT INTO ${selection} (id, name)\nSELECT id, name FROM ${cursor}\nWHERE id = ?;"),
    template(.write, "updbyid", "UPDATE ${selection}\nSET name = ?\nWHERE id = ${cursor}?;"),
    template(.write, "delbyid", "DELETE FROM ${selection}\nWHERE id = ${cursor}?;"),
    template(.write, "insdup",
      "INSERT INTO ${selection} (id, name)\nVALUES (?, ?)\nON DUPLICATE KEY UPDATE name = ${cursor}?;", scope: .server),
    template(.write, "insconflict",
      "INSERT INTO ${selection} (id, name)\nVALUES (?, ?)\nON CONFLICT(id) DO UPDATE SET name = excluded.${cursor}name;", scope: .sqlite, requires: .upsert),

    template(.aggregate, "groupcount", "SELECT ${selection}, COUNT(*)\nFROM ${cursor}\nGROUP BY ${selection};"),
    template(.aggregate, "grouphaving",
      "SELECT ${selection}, COUNT(*) AS occurrences\nFROM ${cursor}\nGROUP BY ${selection}\nHAVING COUNT(*) > 1;"),
    template(.aggregate, "groupsum",
      "SELECT status, SUM(amount) AS total, AVG(amount) AS average_amount\nFROM ${selection}${cursor}\nGROUP BY status;"),
    template(.aggregate, "countif", "SUM(CASE WHEN ${selection}${cursor} THEN 1 ELSE 0 END)"),
    template(.aggregate, "countunique", "COUNT(DISTINCT ${selection}${cursor})"),
    template(.aggregate, "pctshare",
      "ROUND(100.0 * SUM(CASE WHEN ${selection}${cursor} THEN 1 ELSE 0 END) / NULLIF(COUNT(*), 0), 2)"),

    template(.date, "dtday",
      "WHERE ${selection} >= CURRENT_DATE\n  AND ${selection} < CURRENT_DATE + INTERVAL 1 DAY${cursor}", scope: .server),
    template(.date, "dtprev",
      "WHERE ${selection} >= CURRENT_DATE - INTERVAL 1 DAY\n  AND ${selection} < CURRENT_DATE${cursor}", scope: .server),
    template(.date, "dtweek",
      "WHERE ${selection} >= CURRENT_DATE - INTERVAL WEEKDAY(CURRENT_DATE) DAY\n  AND ${selection} < CURRENT_DATE + INTERVAL 1 DAY${cursor}", scope: .server),
    template(.date, "dtmonth",
      "WHERE ${selection} >= DATE_FORMAT(CURRENT_DATE, '%Y-%m-01')\n  AND ${selection} < CURRENT_DATE + INTERVAL 1 DAY${cursor}", scope: .server),
    template(.date, "dtseven",
      "WHERE ${selection} >= CURRENT_DATE - INTERVAL 6 DAY\n  AND ${selection} < CURRENT_DATE + INTERVAL 1 DAY${cursor}", scope: .server),
    template(.date, "dtepoch", "FROM_UNIXTIME(${selection}${cursor})", scope: .server),
    template(.date, "dtunix", "UNIX_TIMESTAMP(${selection}${cursor})", scope: .server),
    template(.date, "liteday",
      "WHERE ${selection} >= date('now')\n  AND ${selection} < date('now', '+1 day')${cursor}", scope: .sqlite),
    template(.date, "liteprev",
      "WHERE ${selection} >= date('now', '-1 day')\n  AND ${selection} < date('now')${cursor}", scope: .sqlite),
    template(.date, "liteweek",
      "WHERE ${selection} >= date('now', '-6 days', 'weekday 1')\n  AND ${selection} < date('now', '+1 day')${cursor}", scope: .sqlite),
    template(.date, "litemonth",
      "WHERE ${selection} >= date('now', 'start of month')\n  AND ${selection} < date('now', '+1 day')${cursor}", scope: .sqlite),
    template(.date, "liteseven",
      "WHERE ${selection} >= date('now', '-6 days')\n  AND ${selection} < date('now', '+1 day')${cursor}", scope: .sqlite),
    template(.date, "liteepoch", "datetime(${selection}${cursor}, 'unixepoch')", scope: .sqlite),
    template(.date, "liteunix", "CAST(strftime('%s', ${selection}${cursor}) AS INTEGER)", scope: .sqlite),

    template(.text, "strconcat", "CONCAT(${selection}, ${cursor}'')", scope: .server),
    template(.text, "litestitch", "${selection} || ${cursor}''", scope: .sqlite),
    template(.text, "strreplace", "REPLACE(${selection}, '${cursor}old', 'new')"),
    template(.text, "strsub", "SUBSTR(${selection}, 1, ${cursor}10)"),
    template(.text, "strtrim", "TRIM(${selection}${cursor})"),
    template(.text, "strsplit", "SUBSTRING_INDEX(${selection}, '${cursor},', 1)", scope: .server),
    template(.text, "litesplit",
      "SUBSTR(${selection}${cursor}, 1, INSTR(${selection} || ',', ',') - 1)", scope: .sqlite),

    template(.condition, "casewhen", "CASE WHEN ${selection}${cursor} THEN 1 ELSE 0 END"),
    template(.condition, "nullfirst", "COALESCE(${selection}, ${cursor}0)"),
    template(.condition, "nullfallback", "IFNULL(${selection}, ${cursor}'')"),
    template(.condition, "nullblank", "NULLIF(TRIM(${selection}${cursor}), '')"),

    template(.advanced, "withcte",
      "WITH filtered AS (\n  SELECT * FROM ${selection}\n  WHERE ${cursor}\n)\nSELECT * FROM filtered\nLIMIT 100;", requires: .cte),
    template(.advanced, "withrecursive",
      "WITH RECURSIVE seq(n) AS (\n  SELECT 1\n  UNION ALL\n  SELECT n + 1 FROM seq WHERE n < ${cursor}10\n)\nSELECT n FROM seq;", requires: .recursiveCTE),
    template(.advanced, "winrow",
      "ROW_NUMBER() OVER (PARTITION BY ${selection} ORDER BY ${cursor}id)", requires: .window),
    template(.advanced, "winrank",
      "RANK() OVER (PARTITION BY ${selection} ORDER BY ${cursor}amount DESC)", requires: .window),
    template(.advanced, "windense",
      "DENSE_RANK() OVER (PARTITION BY ${selection} ORDER BY ${cursor}amount DESC)", requires: .window),
    template(.advanced, "winlag", "LAG(${selection}, 1) OVER (ORDER BY ${cursor}id)", requires: .window),
    template(.advanced, "winlead", "LEAD(${selection}, 1) OVER (ORDER BY ${cursor}id)", requires: .window),
    template(.advanced, "winsum",
      "SUM(${selection}) OVER (ORDER BY ${cursor}id ROWS BETWEEN UNBOUNDED PRECEDING AND CURRENT ROW)", requires: .window),

    template(.schema, "tblcreate",
      "CREATE TABLE ${selection}${cursor} (\n  id INTEGER PRIMARY KEY,\n  name VARCHAR(100) NOT NULL\n);"),
    template(.schema, "tbladd", "ALTER TABLE ${selection}\nADD COLUMN ${cursor}description VARCHAR(255);"),
    template(.schema, "tblmodify",
      "ALTER TABLE ${selection}\nMODIFY COLUMN ${cursor}name VARCHAR(200) NOT NULL;", scope: .server),
    template(.schema, "idxcreate", "CREATE INDEX ${cursor}idx_status_created\nON ${selection} (status, created_at);"),

    template(.inspect, "showddl", "SHOW CREATE TABLE ${selection}${cursor};", scope: .server),
    template(.inspect, "showidx", "SHOW INDEX FROM ${selection}${cursor};", scope: .server),
    template(.inspect, "showbusy", "SHOW FULL PROCESSLIST;${cursor}", scope: .server),
    template(.inspect, "showsizes",
      "SELECT table_name, ROUND((data_length + index_length) / 1048576, 2) AS size_mib\nFROM information_schema.tables\nWHERE table_schema = DATABASE()\nORDER BY size_mib DESC\nLIMIT ${cursor}50;", scope: .server),
    template(.inspect, "liteidx", "PRAGMA index_list(${selection}${cursor});", scope: .sqlite),
    template(.inspect, "litecols", "PRAGMA table_info(${selection}${cursor});", scope: .sqlite),
    template(.inspect, "explainq", "EXPLAIN ${selection}${cursor}", scope: .server),
    template(.inspect, "liteplan", "EXPLAIN QUERY PLAN ${selection}${cursor}", scope: .sqlite),

    template(.transaction, "txblock", "BEGIN;\n${selection}${cursor}\nCOMMIT;"),
    template(.transaction, "txundo", "BEGIN;\n${selection}${cursor}\nROLLBACK;"),
    template(.transaction, "txsave",
      "SAVEPOINT before_change;\n${selection}${cursor}\nROLLBACK TO SAVEPOINT before_change;\nRELEASE SAVEPOINT before_change;"),

    template(.json, "jsonget", "JSON_EXTRACT(${selection}, '$.${cursor}name')", requires: .json),
    template(.json, "jsonput", "JSON_SET(${selection}, '$.${cursor}name', 'value')", requires: .json),
    template(.json, "jsonarray", "JSON_ARRAY(${selection}${cursor})", requires: .json),
    template(.json, "jsonpretty", "JSON_PRETTY(${selection}${cursor})", requires: .pretty),
  ]
}
