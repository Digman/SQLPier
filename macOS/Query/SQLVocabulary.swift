import Foundation

struct SQLDialect: Equatable {
  enum Engine: String { case mysql, maria, sqlite }
  let engine: Engine
  let version: Int?
  var lite: Bool { engine == .sqlite }
  // MySQL 5.7.3 起默认包含扩展信息，8.0 移除了 EXTENDED；未知版本用普通 EXPLAIN。
  var explainCommand: String {
    switch engine {
    case .sqlite: return "EXPLAIN QUERY PLAN"
    case .maria: return "EXPLAIN EXTENDED"
    case .mysql: return version.map { $0 < 50703 } == true ? "EXPLAIN EXTENDED" : "EXPLAIN"
    }
  }

  init(lite: Bool, serverVersion: String = "") {
    let raw = serverVersion.lowercased()
    engine = lite ? .sqlite : (raw.contains("mariadb") ? .maria : .mysql)
    // MariaDB can prefix its actual version with a compatibility number.
    let text = engine == .maria && raw.hasPrefix("5.5.5-") ? String(raw.dropFirst(6)) : raw
    let parts = text.drop(while: { !$0.isNumber }).prefix { $0.isNumber || $0 == "." }
      .split(separator: ".").prefix(3).compactMap { Int($0) }
    if parts.count >= 2 && parts.allSatisfy({ (0...999).contains($0) }) {
      version = parts[0] * 10000 + parts[1] * 100 + (parts.count == 3 ? parts[2] : 0)
    } else {
      version = nil
    }
  }

  func supports(mysql: Int? = nil, maria: Int? = nil, sqlite: Int? = nil) -> Bool {
    let first: Int?
    switch engine {
    case .mysql: first = mysql
    case .maria: first = maria
    case .sqlite: first = sqlite
    }
    guard let first else { return false }
    return version.map { $0 >= first } ?? true
  }
}

struct SQLCandidate: Equatable {
  enum Kind: String {
    case keyword, type, function, database, table, view, column, key, alias, snippet, condition
  }
  let name: String
  let kind: Kind
  let detail: String
  let expansion: String?
  let lookup: String
  // 保留原始字段名用于前缀匹配，显示和插入时才分别处理限定名。
  var qualifier: String?
  var sourceTable: String?
  var displayName: String { qualifier.map { $0 + "." + name } ?? name }

  init(_ name: String, _ kind: Kind, detail: String = "", expansion: String? = nil) {
    self.name = name
    self.kind = kind
    self.detail = detail
    self.expansion = expansion
    lookup = name.uppercased()
  }
}

/// Language metadata is local and shared across tabs. Never cache connection or
/// object names here. The server remains authoritative for installed extensions.
final class SQLVocabulary {
  private static let cache: NSCache<NSString, SQLVocabulary> = {
    let store = NSCache<NSString, SQLVocabulary>()
    store.countLimit = 8
    return store
  }()
  static func shared(_ dialect: SQLDialect) -> SQLVocabulary {
    let key = "\(dialect.engine.rawValue):\(dialect.version ?? 0)" as NSString
    if let found = cache.object(forKey: key) { return found }
    let words = SQLVocabulary(dialect)
    cache.setObject(words, forKey: key)
    return words
  }

  let dialect: SQLDialect
  let candidates: [SQLCandidate]
  let keywords: Set<String>
  let functions: [String: [String]]
  let types: Set<String>
  let highlighted: Set<String>
  let continuations: [String: [String]]

  private init(_ db: SQLDialect) {
    dialect = db
    var keywords = Set<String>()
    var types = Set<String>()
    var functions = [String: [String]]()
    var phrases = [String]()
    func words(_ names: String) {
      keywords.formUnion(names.split(whereSeparator: \.isWhitespace).map(String.init))
    }
    func typesFor(_ names: String) {
      types.formUnion(names.split(whereSeparator: \.isWhitespace).map(String.init))
    }
    func fn(_ names: String, _ options: String...) {
      for name in names.split(whereSeparator: \.isWhitespace) {
        functions[String(name)] = options.isEmpty ? [""] : options
      }
    }

    words("""
      ACTION ADD ALL ALTER ANALYZE AND AS ASC AT BEFORE BEGIN BETWEEN BY CASCADE CASE CAST CHECK
      COLLATE COLUMN COMMIT CONSTRAINT CREATE CROSS CURRENT CURRENT_DATE CURRENT_TIME CURRENT_TIMESTAMP
      DATABASE DEFAULT DELETE DESC DISTINCT DROP EACH ELSE END ESCAPE EXISTS EXPLAIN FALSE FOR
      FOREIGN FROM GENERATED GROUP HAVING IF IGNORE IN INDEX INNER INSERT INSTEAD INTO IS JOIN KEY
      LEFT LIKE LIMIT MATCH NATURAL NO NOT NULL OF OFFSET ON OR ORDER OUTER PRIMARY QUERY
      REFERENCES REGEXP RELEASE RENAME REPLACE RESTRICT RIGHT ROLLBACK ROW SAVEPOINT SELECT SET
      STORED TABLE TEMP TEMPORARY THEN TO TRANSACTION TRIGGER TRUE UNION UNIQUE UPDATE USING VALUE
      VALUES VIEW VIRTUAL WHEN WHERE
      """)
    typesFor("INT INTEGER SMALLINT BIGINT REAL FLOAT DOUBLE DECIMAL NUMERIC CHAR VARCHAR TEXT BLOB DATE DATETIME BOOLEAN")
    phrases += [
      "SELECT DISTINCT", "INSERT INTO", "DELETE FROM", "CREATE TABLE", "CREATE INDEX",
      "CREATE UNIQUE INDEX", "CREATE VIEW", "CREATE TRIGGER", "ALTER TABLE", "DROP TABLE",
      "DROP VIEW", "DROP INDEX", "IF EXISTS", "IF NOT EXISTS", "GROUP BY", "ORDER BY",
      "LEFT JOIN", "INNER JOIN", "CROSS JOIN", "UNION ALL", "PRIMARY KEY", "FOREIGN KEY",
      "NOT NULL", "IS NULL", "IS NOT NULL", "NOT IN", "NOT EXISTS", "ON DELETE CASCADE",
      "ON UPDATE CASCADE", "SET NULL", "ROLLBACK TO", "RELEASE SAVEPOINT",
      "LEFT OUTER JOIN", "CREATE TABLE IF NOT EXISTS", "DROP TABLE IF EXISTS", "ADD COLUMN",
      "UNION ALL SELECT", "UNION SELECT", "CASE WHEN", "NOT LIKE", "NOT BETWEEN",
    ]
    fn("ABS LOWER UPPER LENGTH HEX TRIM LTRIM RTRIM ROUND", "value")
    fn("AVG SUM MIN MAX", "expr", "DISTINCT expr")
    fn("COUNT", "expr", "*", "DISTINCT expr")
    fn("GROUP_CONCAT", "expr", "expr, separator")
    fn("ROUND", "number", "number, digits")
    fn("COALESCE", "value, …")
    fn("IFNULL NULLIF", "value, alternative")
    fn("REPLACE", "text, search, replacement")
    fn("SUBSTR", "text, start", "text, start, length")
    if db.supports(mysql: 0, maria: 0, sqlite: 33400) {
      fn("SUBSTRING", "text, start", "text, start, length")
    }
    fn("MOD POW POWER ATAN2", "x, y")
    fn("LOG", "number", "base, number")
    fn("CEIL CEILING FLOOR LN LOG10 LOG2 EXP SQRT DEGREES RADIANS ACOS ASIN ATAN COS SIN TAN SIGN", "number")
    fn("PI")
    fn("CAST", "expr AS type")
    if db.supports(mysql: 80001, maria: 100202, sqlite: 30803) {
      words("WITH RECURSIVE")
      phrases.append("WITH RECURSIVE")
    } else if db.supports(maria: 100201) {
      words("WITH")
    }
    if db.supports(mysql: 80002, maria: 100200, sqlite: 32500) {
      words("OVER PARTITION ROWS PRECEDING FOLLOWING UNBOUNDED RANGE WINDOW")
      phrases += ["PARTITION BY", "CURRENT ROW", "UNBOUNDED PRECEDING", "UNBOUNDED FOLLOWING"]
      fn("RANK DENSE_RANK CUME_DIST PERCENT_RANK ROW_NUMBER")
      fn("LAG LEAD", "expr", "expr, offset", "expr, offset, default")
      fn("FIRST_VALUE LAST_VALUE", "expr")
      fn("NTH_VALUE", "expr, position")
      fn("NTILE", "groups")
    }
    if db.supports(mysql: 50708, maria: 100203, sqlite: 30900) {
      fn("JSON_EXTRACT", "document, path, …")
      fn("JSON_TYPE JSON_VALID", "document")
      fn("JSON_ARRAY", "value, …")
      fn("JSON_OBJECT", "key, value, …")
      fn("JSON_INSERT JSON_REPLACE JSON_SET", "document, path, value, …")
      fn("JSON_REMOVE", "document, path, …")
      fn("JSON_QUOTE", "value")
    }
    if db.supports(mysql: 80031, maria: 100300, sqlite: 0) { words("EXCEPT INTERSECT") }
    if db.supports(mysql: 0, maria: 0, sqlite: 34400) {
      fn("CONCAT", "text, …")
      fn("CONCAT_WS", "separator, text, …")
    }
    if db.lite {
      words("""
        ABORT AFTER ALWAYS ATTACH AUTOINCREMENT COMMIT CONFLICT DATABASE DEFERRED
        DEFERRABLE DETACH DO EXCLUDE EXCLUSIVE FAIL FILTER FIRST FULL GLOB GROUPS IMMEDIATE
        INDEXED INITIALLY ISNULL LAST MATERIALIZED NOTHING NOTNULL NULLS OTHERS PLAN PRAGMA RAISE
        REINDEX ROWID STRICT TIES UNBOUNDED VACUUM WITHOUT
        """)
      phrases += [
        "EXPLAIN QUERY PLAN", "BEGIN TRANSACTION", "BEGIN IMMEDIATE", "ON CONFLICT",
        "DO NOTHING", "DO UPDATE SET", "INSERT OR IGNORE INTO", "INSERT OR REPLACE INTO",
        "WITHOUT ROWID", "PRAGMA table_info", "PRAGMA foreign_keys",
      ]
      if db.supports(sqlite: 33500) { words("RETURNING") }
      fn("CHANGES LAST_INSERT_ROWID RANDOM SQLITE_SOURCE_ID SQLITE_VERSION TOTAL_CHANGES")
      fn("CHAR", "codepoint, …")
      fn("DATE TIME DATETIME JULIANDAY", "time, modifiers…")
      fn("STRFTIME", "format, time, modifiers…")
      fn("TYPEOF QUOTE UNICODE LIKELY UNLIKELY SOUNDEX", "value")
      fn("MIN MAX", "expr", "value, value, …")
      fn("GLOB", "pattern, text")
      fn("INSTR", "text, search")
      fn("LIKE", "pattern, text", "pattern, text, escape")
      fn("LIKELIHOOD", "expr, likelihood")
      fn("LTRIM RTRIM TRIM", "text", "text, characters")
      fn("PRINTF", "format, …")
      fn("RANDOMBLOB ZEROBLOB", "length")
      fn("SQLITE_COMPILEOPTION_GET", "index")
      fn("SQLITE_COMPILEOPTION_USED", "option")
      fn("ACOSH ASINH ATANH COSH SINH TANH TRUNC", "number")
      fn("PRAGMA_TABLE_INFO PRAGMA_TABLE_XINFO PRAGMA_INDEX_LIST PRAGMA_FOREIGN_KEY_LIST", "table")
      fn("PRAGMA_INDEX_INFO PRAGMA_INDEX_XINFO", "index")
      if db.supports(sqlite: 30900) {
        fn("JSON JSON_GROUP_ARRAY", "value")
        fn("JSON_ARRAY_LENGTH JSON_EACH JSON_TREE JSON_TYPE", "document", "document, path")
        fn("JSON_PATCH", "document, patch")
        fn("JSON_GROUP_OBJECT", "name, value")
      }
      if db.supports(sqlite: 33200) { fn("IIF", "condition, yes, no") }
      if db.supports(sqlite: 33800) {
        fn("UNIXEPOCH", "time, modifiers…")
        fn("FORMAT", "format, …")
      }
      if db.supports(sqlite: 34200) {
        fn("UNHEX", "text", "text, ignore")
        fn("JSON_ERROR_POSITION", "document")
      }
      if db.supports(sqlite: 34300) {
        fn("TIMEDIFF", "time1, time2")
        fn("OCTET_LENGTH", "value")
      }
      if db.supports(sqlite: 34400) { fn("STRING_AGG", "expr, separator") }
      if db.supports(sqlite: 34500) {
        fn("JSONB JSONB_GROUP_ARRAY", "value")
        fn("JSONB_ARRAY", "value, …")
        fn("JSONB_OBJECT JSONB_GROUP_OBJECT", "name, value, …")
        fn("JSONB_INSERT JSONB_REPLACE JSONB_SET", "document, path, value, …")
        fn("JSONB_REMOVE JSONB_EXTRACT", "document, path, …")
        fn("JSONB_PATCH", "document, patch")
      }
      if db.supports(sqlite: 34600) { fn("JSON_PRETTY", "document", "document, indent") }
      if db.supports(sqlite: 33900) {
        phrases += ["RIGHT JOIN", "RIGHT OUTER JOIN", "FULL JOIN", "FULL OUTER JOIN",
          "IS DISTINCT FROM", "IS NOT DISTINCT FROM"]
      }
      if db.supports(sqlite: 34900) {
        fn("IIF IF", "condition, yes", "condition, yes, no", "condition, yes, condition, value, …")
      } else if db.supports(sqlite: 34800) {
        fn("IIF IF", "condition, yes", "condition, yes, no")
      }
      if db.supports(sqlite: 35000) { fn("UNISTR UNISTR_QUOTE", "text") }
    } else {
      words("""
        ACCESSIBLE ACCOUNT ACTIVE AFTER AGAINST ALGORITHM ALWAYS ANY ASCII ASENSITIVE AUTO_INCREMENT
        AUTOEXTEND_SIZE AVG_ROW_LENGTH BACKUP BASIC BEFORE BINLOG BIT BLOCK BOOL BOTH BTREE BUCKETS
        BYTE CACHE CALL CASCADED CHAIN CHANGE CHANNEL CHARACTER CHARSET CHECKSUM CIPHER CLASS_ORIGIN
        CLIENT CLOSE COALESCE CODE COLLATION COLUMNS COLUMN_FORMAT COMMENT COMMITTED COMPACT
        COMPLETION COMPRESSED COMPRESSION CONCURRENT CONDITION CONNECTION CONSISTENT CONSTRAINT_CATALOG
        CONSTRAINT_NAME CONSTRAINT_SCHEMA CONTAINS CONTEXT CONTINUE CONVERT CPU CUBE CURRENT_USER
        CURSOR CURSOR_NAME DATA DATABASES DATAFILE DAY DAY_HOUR DAY_MICROSECOND DAY_MINUTE DAY_SECOND
        DEALLOCATE DEC DECLARE DEFAULT_AUTH DEFINER DELAYED DELAY_KEY_WRITE DELIMITER DESC DESCRIBE
        DETERMINISTIC DIAGNOSTICS DIRECTORY DISABLE DISCARD DISK DISTINCTROW DIV DO DUAL DUMPFILE
        DUPLICATE DYNAMIC ELSEIF EMPTY ENABLE ENCLOSED ENCRYPTION ENDS ENFORCED ENGINE ENGINES ERROR
        ERRORS ESCAPED EVENT EVENTS EVERY EXCHANGE EXECUTE EXIT EXPANSION EXPIRE EXPORT EXTENDED
        EXTENT_SIZE FACTOR FAST FAULTS FETCH FILE FILE_BLOCK_SIZE FIRST FIXED FLUSH FOLLOWS FORCE
        FORMAT FOUND FULL FULLTEXT FUNCTION GENERAL GEOMETRY GLOBAL GRANT GRANTS
        GROUP_REPLICATION GTIDS HANDLER HASH HELP HIGH_PRIORITY HISTOGRAM HISTORY HOST HOSTS HOUR
        HOUR_MICROSECOND HOUR_MINUTE HOUR_SECOND IDENTIFIED IGNORE_SERVER_IDS IMPORT INACTIVE
        INDEXES INFILE INITIAL_SIZE INOUT INSENSITIVE INSERT_METHOD INSTALL INSTANCE INT1 INT2 INT3
        INT4 INT8 INTERVAL INVISIBLE INVOKER IO IO_THREAD IPC ISOLATION ISSUER ITERATE KEYS KEY_BLOCK_SIZE
        KILL LANGUAGE LAST LEADING LEAVE LESS LEVEL LINEAR LINES LIST LOAD LOCAL LOCALTIME
        LOCALTIMESTAMP LOCK LOCKED LOCKS LOGFILE LOGS LONG LOOP LOW_PRIORITY MASTER MASTER_BIND
        MASTER_HOST MASTER_LOG_FILE MASTER_LOG_POS MASTER_PASSWORD MASTER_PORT MASTER_USER MAXVALUE
        MAX_CONNECTIONS_PER_HOUR MAX_QUERIES_PER_HOUR MAX_ROWS MAX_SIZE MAX_UPDATES_PER_HOUR
        MAX_USER_CONNECTIONS MEDIUM MEMORY MERGE MESSAGE_TEXT MICROSECOND MIGRATE MINUTE
        MINUTE_MICROSECOND MINUTE_SECOND MIN_ROWS MOD MODE MODIFIES MODIFY MONTH MUTEX MYSQL_ERRNO
        NAMES NATIONAL NCHAR NDB NDBCLUSTER NESTED NETWORK NEVER NEW NEXT NO_WAIT NO_WRITE_TO_BINLOG
        NONE NOWAIT NULLS NUMBER NVARCHAR OFF OFFLINE ONLINE ONLY OPEN OPTIMIZE OPTIMIZER_COSTS OPTION
        OPTIONALLY OPTIONS OUT OUTFILE OWNER PACK_KEYS PAGE PARSER PARTIAL PARTITION PARTITIONING
        PARTITIONS PASSWORD PHASE PLUGIN PLUGINS PLUGIN_DIR PORT PRECEDES PRECISION PREPARE PRESERVE
        PREV PRIVILEGES PRIVILEGE_CHECKS_USER PROCEDURE PROCESS PROCESSLIST PROFILE PROFILES PROXY
        PURGE QUARTER QUICK RANDOM READ READS READ_ONLY READ_WRITE REBUILD RECOVER REDO_BUFFER_SIZE
        REDUNDANT REFERENCE RELAY RELAYLOG REMOVE REORGANIZE REPAIR REPEAT REPEATABLE REPLICA
        REPLICAS REPLICATION REQUIRE RESET RESIGNAL RESOURCE RESPECT RESTART RESTORE RESUME RETURN
        RETURNS REUSE REVOKE RLIKE ROLE ROUTINE ROW_COUNT ROW_FORMAT RTREE SAVEPOINT SCHEDULE
        SCHEMA SCHEMAS SECOND SECOND_MICROSECOND SECURITY SENSITIVE SEPARATOR SERIAL SERIALIZABLE
        SERVER SESSION SHARE SHOW SHUTDOWN SIGNAL SIGNED SIMPLE SKIP SLAVE SLOW SNAPSHOT SOCKET SOME
        SONAME SOUNDS SOURCE SPATIAL SPECIFIC SQL SQLEXCEPTION SQLSTATE SQLWARNING SQL_AFTER_GTIDS
        SQL_BEFORE_GTIDS SQL_BIG_RESULT SQL_BUFFER_RESULT SQL_CACHE SQL_CALC_FOUND_ROWS SQL_NO_CACHE
        SQL_SMALL_RESULT SQL_THREAD SQL_TSI_DAY SQL_TSI_HOUR SQL_TSI_MINUTE SQL_TSI_MONTH SQL_TSI_QUARTER
        SQL_TSI_SECOND SQL_TSI_WEEK SQL_TSI_YEAR SSL START STARTING STARTS STATS_AUTO_RECALC
        STATS_PERSISTENT STATS_SAMPLE_PAGES STATUS STOP STORAGE STRAIGHT_JOIN STRING SUBCLASS_ORIGIN
        SUBJECT SUBPARTITION SUBPARTITIONS SUPER SUSPEND SWITCHES SYSTEM TABLES TABLESPACE TABLE_CHECKSUM
        TABLE_NAME TEMPORARY TEMPTABLE TERMINATED THAN THREAD_PRIORITY TIES TRAILING TRIGGERS TRUNCATE
        TYPE TYPES UNBOUNDED UNCOMMITTED UNDEFINED UNDO UNDOFILE UNDO_BUFFER_SIZE UNICODE UNINSTALL
        UNKNOWN UNLOCK UNSIGNED UNTIL UPGRADE USAGE USE USER USER_RESOURCES VALIDATION VARIABLES
        VARYING VCPU VIEW VISIBLE WAIT WARNINGS WEEK WEIGHT_STRING WHEN WHILE WORK WRAPPER WRITE
        X509 XA XID XML XOR YEAR_MONTH ZEROFILL
        """)
      typesFor("""
        TINYINT MEDIUMINT FLOAT4 FLOAT8 BIT BOOL BINARY VARBINARY LONGTEXT TINYTEXT MEDIUMTEXT
        LONGBLOB MEDIUMBLOB TINYBLOB TIME TIMESTAMP YEAR ENUM SET GEOMETRY POINT LINESTRING
        POLYGON MULTIPOINT MULTILINESTRING MULTIPOLYGON GEOMETRYCOLLECTION
        """)
      phrases += [
        "ALTER DATABASE", "ALTER USER", "ALTER VIEW", "ADD CONSTRAINT",
        "ADD UNIQUE INDEX", "UNIQUE KEY", "DEFAULT CHARACTER SET", "ON UPDATE CURRENT_TIMESTAMP",
        "RIGHT OUTER JOIN", "LOCK IN SHARE MODE", "WITH ROLLUP",
        "SHOW CREATE DATABASE", "SHOW CREATE PROCEDURE", "SHOW CREATE FUNCTION", "SHOW CREATE TRIGGER",
        "SHOW INDEX FROM", "SHOW FULL COLUMNS FROM", "SHOW COLUMNS FROM", "SHOW GRANTS FOR",
        "SHOW SESSION STATUS", "SHOW SESSION VARIABLES", "SHOW PROCEDURE STATUS", "SHOW FUNCTION STATUS",
        "ADD INDEX", "ADD PRIMARY KEY", "DROP COLUMN", "DROP DATABASE", "DROP FOREIGN KEY",
        "DROP PRIMARY KEY", "DROP USER", "DROP PROCEDURE", "DROP FUNCTION", "DROP TRIGGER",
        "CHANGE COLUMN", "MODIFY COLUMN", "CREATE DATABASE", "CREATE EVENT", "CREATE USER",
        "CREATE FUNCTION", "CREATE PROCEDURE", "CREATE TEMPORARY TABLE", "TRUNCATE TABLE",
        "RENAME TABLE", "CHARACTER SET", "CONVERT TO CHARACTER SET", "ON DUPLICATE KEY UPDATE",
        "INSERT IGNORE INTO", "INSERT INTO", "REPLACE INTO", "RIGHT JOIN", "START TRANSACTION",
        "FOR UPDATE", "LOAD DATA INFILE", "LOAD DATA LOCAL INFILE", "INTO OUTFILE",
        "SHOW CREATE TABLE", "SHOW CREATE VIEW", "SHOW DATABASES", "SHOW TABLES",
        "SHOW FULL TABLES", "SHOW FULL COLUMNS", "SHOW TABLE STATUS", "SHOW COLUMNS",
        "SHOW INDEX", "SHOW TRIGGERS", "SHOW PROCESSLIST", "SHOW FULL PROCESSLIST", "SHOW GRANTS",
        "SHOW WARNINGS", "SHOW VARIABLES", "SHOW STATUS", "SHOW ENGINES", "SHOW COLLATION",
        "SHOW CHARACTER SET", "SHOW GLOBAL STATUS", "SHOW GLOBAL VARIABLES", "SET NAMES",
        "SET SESSION", "SET GLOBAL", "SET TRANSACTION ISOLATION LEVEL",
      ]

      words("ROLLUP")
      fn("IF", "condition, yes, no")
      fn("DEFAULT", "column")
      fn("ISNULL", "expr")
      fn("CONVERT", "expr, type", "expr USING charset")
      fn("BINARY", "expr")
      fn("ROW", "expr, …")
      fn("AES_ENCRYPT AES_DECRYPT", "value, key", "value, key, iv")
      fn("BIT_AND BIT_OR BIT_XOR AVG STD STDDEV STDDEV_POP STDDEV_SAMP VAR_POP VAR_SAMP VARIANCE", "expr")
      fn("COUNT", "expr", "*", "DISTINCT expr, …")
      fn("GROUP_CONCAT", "expr", "expr ORDER BY column SEPARATOR separator")
      fn("RAND", "", "seed")
      fn("TRUNCATE", "number, digits")
      fn("FORMAT", "number, digits", "number, digits, locale")
      fn("COT CRC32 CONV BIT_COUNT BIN OCT", "number")
      fn("CONV", "number, from_base, to_base")
      fn("ATAN", "x", "y, x")
      fn("GREATEST LEAST", "value, …")
      fn("STRCMP", "left, right")
      fn("ASCII BIT_LENGTH CHAR_LENGTH CHARACTER_LENGTH LCASE UCASE OCTET_LENGTH SOUNDEX UNHEX", "text")
      fn("MD5 SHA SHA1 TO_BASE64 FROM_BASE64 COMPRESS UNCOMPRESS UNCOMPRESSED_LENGTH", "value")
      fn("SHA2", "value, bits")
      fn("RANDOM_BYTES SPACE", "length")
      fn("CHAR", "codepoint, …")
      fn("CHARSET COERCIBILITY COLLATION HEX", "expr")
      fn("QUOTE ORD REVERSE WEIGHT_STRING", "text")
      fn("ELT FIELD", "value, option, …")
      fn("EXPORT_SET", "bits, on, off", "bits, on, off, separator, width")
      fn("FIND_IN_SET", "needle, list")
      fn("INSERT", "text, start, length, replacement")
      fn("INSTR", "text, substring")
      fn("LEFT RIGHT REPEAT", "text, count")
      fn("LOCATE", "substring, text", "substring, text, start")
      fn("LPAD RPAD", "text, length, pad")
      fn("MAKE_SET", "bits, value, …")
      fn("MID", "text, position, length")
      fn("POSITION", "substring IN text")
      fn("SUBSTRING_INDEX", "text, delimiter, count")
      fn("TRIM", "text", "BOTH prefix FROM text")
      fn("CURDATE CURRENT_DATE UTC_DATE")
      fn("CURTIME CURRENT_TIME CURRENT_TIMESTAMP LOCALTIME LOCALTIMESTAMP NOW SYSDATE UTC_TIME UTC_TIMESTAMP", "", "precision")
      fn("ADDDATE SUBDATE", "date, days", "date, INTERVAL value unit")
      fn("ADDTIME SUBTIME", "time, duration")
      fn("CONVERT_TZ", "time, source_zone, target_zone")
      fn("DATE DAY DAYNAME DAYOFMONTH DAYOFWEEK DAYOFYEAR LAST_DAY MONTH MONTHNAME QUARTER TO_DAYS TO_SECONDS WEEKDAY WEEKOFYEAR YEAR", "date")
      fn("DATEDIFF", "date1, date2")
      fn("DATE_ADD DATE_SUB", "date, INTERVAL value unit")
      fn("DATE_FORMAT STR_TO_DATE", "date, format")
      fn("EXTRACT", "unit FROM date")
      fn("FROM_DAYS", "days")
      fn("FROM_UNIXTIME", "seconds", "seconds, format")
      fn("GET_FORMAT", "type, style")
      fn("HOUR MICROSECOND MINUTE SECOND TIME TIME_TO_SEC", "time")
      fn("MAKEDATE", "year, day_of_year")
      fn("MAKETIME", "hour, minute, second")
      fn("PERIOD_ADD", "period, months")
      fn("PERIOD_DIFF", "period1, period2")
      fn("SEC_TO_TIME", "seconds")
      fn("TIMEDIFF", "time1, time2")
      fn("TIMESTAMP", "date", "date, time")
      fn("TIMESTAMPADD", "unit, amount, date")
      fn("TIMESTAMPDIFF", "unit, start, end")
      fn("TIME_FORMAT", "time, format")
      fn("UNIX_TIMESTAMP", "", "date")
      fn("WEEK YEARWEEK", "date", "date, mode")
      fn("BENCHMARK", "count, expr")
      fn("CONNECTION_ID CURRENT_USER DATABASE FOUND_ROWS ROW_COUNT SCHEMA SESSION_USER SYSTEM_USER USER VERSION UUID UUID_SHORT RELEASE_ALL_LOCKS")
      fn("LAST_INSERT_ID", "", "value")
      fn("GET_LOCK", "name, timeout")
      fn("RELEASE_LOCK IS_FREE_LOCK IS_USED_LOCK", "name")
      fn("INET_ATON INET_NTOA INET6_ATON INET6_NTOA IS_IPV4 IS_IPV4_COMPAT IS_IPV4_MAPPED IS_IPV6", "address")
      fn("NAME_CONST", "name, value")
      fn("SLEEP", "seconds")
      fn("VALUES", "column")
      fn("MATCH", "column, …")
      fn("AGAINST", "search")
      fn("INTERVAL", "value, boundary, …")
      fn("IS_USED_LOCK", "name")
      fn("MASTER_POS_WAIT", "file, position", "file, position, timeout")
      fn("POINT", "x, y")
      fn("LINESTRING MULTIPOINT POLYGON MULTILINESTRING MULTIPOLYGON GEOMETRYCOLLECTION", "geometry, …")
      fn("ST_AREA ST_ASBINARY ST_ASTEXT ST_ASWKB ST_ASWKT ST_BOUNDARY ST_CENTROID ST_CONVEXHULL ST_DIMENSION ST_ENDPOINT ST_ENVELOPE ST_EXTERIORRING ST_GEOMETRYTYPE ST_ISCLOSED ST_ISEMPTY ST_ISRING ST_ISSIMPLE ST_ISVALID ST_LENGTH ST_NUMGEOMETRIES ST_NUMINTERIORRINGS ST_NUMPOINTS ST_POINTONSURFACE ST_SRID ST_STARTPOINT ST_X ST_Y", "geometry")
      fn("ST_BUFFER", "geometry, distance")
      fn("ST_DISTANCE_SPHERE", "point1, point2", "point1, point2, radius")
      fn("ST_INTERIORRINGN ST_GEOMETRYN ST_POINTN", "geometry, index")
      fn("""
        ST_CONTAINS ST_CROSSES ST_DIFFERENCE ST_DISJOINT ST_DISTANCE ST_EQUALS ST_INTERSECTION
        ST_INTERSECTS ST_OVERLAPS ST_SYMDIFFERENCE ST_TOUCHES ST_UNION ST_WITHIN MBRCONTAINS
        MBRDISJOINT MBREQUALS MBRINTERSECTS MBROVERLAPS MBRTOUCHES MBRWITHIN
        """, "geometry1, geometry2")
      fn("ST_ASGEOJSON", "geometry", "geometry, digits, options")
      fn("ST_GEOMFROMGEOJSON", "json", "json, options")
      for kind in [
        "GEOM", "GEOMETRY", "GEOMCOLL", "GEOMETRYCOLLECTION", "LINE", "LINESTRING", "MLINE",
        "MULTILINESTRING", "MPOINT", "MULTIPOINT", "MPOLY", "MULTIPOLYGON", "POINT", "POLY", "POLYGON",
      ] {
        fn("ST_\(kind)FROMTEXT", "wkt", "wkt, srid")
        fn("ST_\(kind)FROMWKB", "wkb", "wkb, srid")
      }
      if db.supports(mysql: 50708, maria: 100207) { typesFor("JSON") }
      if db.supports(mysql: 50708, maria: 100203) {
        fn("JSON_ARRAY_INSERT", "document, path, value, …")
        if db.supports(mysql: 50709, maria: 100203) {
          fn("JSON_ARRAY_APPEND", "document, path, value, …")
        }
        fn("JSON_CONTAINS", "document, candidate", "document, candidate, path")
        fn("JSON_CONTAINS_PATH", "document, mode, path, …")
        fn("JSON_DEPTH JSON_UNQUOTE", "document")
        fn("JSON_KEYS JSON_LENGTH", "document", "document, path")
        fn("JSON_MERGE", "document, other, …")
        fn("JSON_SEARCH", "document, mode, search", "document, mode, search, escape, path, …")
      }
      // 5.7 和 MariaDB 的维护分支也有回移。这里只决定补全，执行仍由后台按握手核验。
      let version = db.version ?? Int.max
      let mysql57 = version / 100 == 507
      let mariaMerge: Int
      switch version / 100 {
      case 1002: mariaMerge = 100225
      case 1003: mariaMerge = 100316
      default: mariaMerge = 100405
      }
      if db.supports(mysql: mysql57 ? 50722 : 80003, maria: mariaMerge) {
        fn("JSON_MERGE_PATCH JSON_MERGE_PRESERVE", "document, other, …")
      }
      if db.supports(mysql: mysql57 ? 50722 : 80001, maria: 100500) {
        fn("JSON_ARRAYAGG", "expr")
        fn("JSON_OBJECTAGG", "key, value")
      }
      if db.supports(mysql: 80004, maria: 100600) {
        fn("JSON_TABLE", "document, path COLUMNS (…)")
        words("ORDINALITY")
      }
      if db.supports(mysql: 80021, maria: 100203) { fn("JSON_VALUE", "document, path") }
      if db.supports(mysql: 80017, maria: 100901) { fn("JSON_OVERLAPS", "document, other") }
      if db.supports(mysql: 80000, maria: 100000) {
        fn("CURRENT_ROLE")
        words("ROLE")
      }
      if db.engine == .mysql {
        if db.supports(mysql: 50705) { fn("ANY_VALUE", "expr") }
        fn("GTID_SUBSET GTID_SUBTRACT", "set1, set2")
        fn("WAIT_FOR_EXECUTED_GTID_SET", "gtids", "gtids, timeout")
        fn("ST_GEOHASH", "point, length", "longitude, latitude, length")
        fn("ST_LATFROMGEOHASH ST_LONGFROMGEOHASH", "geohash")
        fn("ST_POINTFROMGEOHASH", "geohash, srid")
        fn("ST_MAKEENVELOPE", "point1, point2")
        fn("ST_SIMPLIFY", "geometry, tolerance")
        fn("ST_VALIDATE", "geometry")
        fn("MBRCOVEREDBY MBRCOVERS", "geometry1, geometry2")
        if db.supports(mysql: mysql57 ? 50722 : 80001) { fn("JSON_PRETTY", "document") }
        if db.supports(mysql: mysql57 ? 50722 : 80002) { fn("JSON_STORAGE_SIZE", "document") }
        if db.supports(mysql: 80002) { fn("JSON_STORAGE_FREE", "document") }
        if db.supports(mysql: 80001) { fn("GROUPING", "expr", "expr, …") }
        if db.supports(mysql: 80000) {
          fn("IS_UUID", "value")
          fn("UUID_TO_BIN BIN_TO_UUID", "value", "value, swap")
          fn("ROLES_GRAPHML")
          fn("ST_LATITUDE ST_LONGITUDE", "point", "point, coordinate")
          fn("ST_TRANSFORM", "geometry, srid")
          fn("ST_SWAPXY", "geometry")
          words("LATERAL PERSIST PERSIST_ONLY RESOURCE SECONDARY ENGINE_ATTRIBUTE SYSTEM VISIBLE")
        }
        if db.supports(mysql: 80004) {
          fn("REGEXP_LIKE", "text, pattern", "text, pattern, flags")
          fn("REGEXP_SUBSTR", "text, pattern", "text, pattern, start, occurrence, flags")
          fn("REGEXP_INSTR", "text, pattern", "text, pattern, start, occurrence, return_type, flags")
          fn("REGEXP_REPLACE", "text, pattern, replacement", "text, pattern, replacement, start, occurrence, flags")
        }
        if db.supports(mysql: 80017) {
          fn("JSON_SCHEMA_VALID JSON_SCHEMA_VALIDATION_REPORT", "schema, document")
          phrases.append("MEMBER OF")
        }
        if db.supports(mysql: 80001) { phrases += ["FOR SHARE", "SKIP LOCKED"] }
        if db.supports(mysql: 80018) { phrases.append("EXPLAIN ANALYZE") }
        if db.supports(mysql: 80022) {
          fn("FORMAT_BYTES", "bytes")
          fn("FORMAT_PICO_TIME", "ticks")
          fn("PS_CURRENT_THREAD_ID")
          fn("PS_THREAD_ID", "connection")
        }
        if db.supports(mysql: 80023) {
          fn("ST_FRECHETDISTANCE ST_HAUSDORFFDISTANCE", "geometry1, geometry2")
          fn("ST_LINEINTERPOLATEPOINT ST_LINEINTERPOLATEPOINTS", "line, fraction")
          fn("ST_POINTATDISTANCE", "line, distance")
        }
        if db.supports(mysql: 80027) { fn("SOURCE_POS_WAIT", "file, position", "file, position, timeout") }
        if db.supports(mysql: 80031) { fn("STATEMENT_DIGEST STATEMENT_DIGEST_TEXT", "statement") }
      } else {
        words("BODY DO ELSEIF ELSIF EXCEPTION EXECUTE GOTO HISTORY IMMEDIATE INET6 PACKAGE PERIOD PERSISTENT PORTION RETURNING SEQUENCE SYSTEM_TIME SYSTEM VERSIONING VIRTUAL")
        fn("ADDTIME", "time, duration")
        fn("COLUMN_ADD", "blob, name, value, …")
        fn("COLUMN_CHECK COLUMN_JSON COLUMN_LIST", "blob")
        fn("COLUMN_CREATE", "name, value, …")
        fn("COLUMN_DELETE", "blob, name, …")
        fn("COLUMN_EXISTS", "blob, name")
        fn("COLUMN_GET", "blob, name AS type")
        fn("CURRENT_ROLE CURRENT_USER DATABASE ROW_COUNT SCHEMA USER")
        fn("DECODE", "expr, search, result, …")
        fn("DECODE_HISTOGRAM", "type, histogram")
        fn("DES_DECRYPT DES_ENCRYPT", "value, key")
        fn("ENCODE", "value, secret")
        fn("EXTRACTVALUE", "xml, xpath")
        fn("UPDATEXML", "xml, xpath, value")
        fn("IFNULL NVL", "expr, fallback")
        fn("LAST_VALUE", "expr, …")
        fn("NATURAL_SORT_KEY", "text")
        fn("PASSWORD OLD_PASSWORD", "text")
        if db.supports(maria: 100005) {
          fn("REGEXP_INSTR REGEXP_SUBSTR", "text, pattern")
          fn("REGEXP_REPLACE", "text, pattern, replacement")
        }
        fn("TO_SECONDS", "date")
        fn("TO_BASE64", "value")
        if db.supports(maria: 100203) {
          fn("JSON_QUERY", "document, path")
          fn("JSON_EXISTS", "document, path")
        }
        fn("JSON_COMPACT JSON_DETAILED JSON_LOOSE JSON_NORMALIZE", "document")
        switch version {
        case 100428...100499, 100519...100599, 100612...100699, 100708...100799,
          100807...100899, 100905...100999, 101003...101099, 101102...:
          fn("JSON_PRETTY", "document")
        default: break
        }
        fn("MEDIAN PERCENTILE_CONT PERCENTILE_DISC", "expr")
        fn("MASTER_GTID_WAIT", "gtids", "gtids, timeout")
        fn("BINLOG_GTID_POS", "file, position")
        fn("POSITION", "substring IN text")
        fn("UNCOMPRESSED_LENGTH", "bytes")
        fn("SYS_GUID")
        if db.supports(maria: 100300) { fn("NEXTVAL LASTVAL", "sequence") }
        if db.supports(maria: 100500) { typesFor("INET6") }
        if db.supports(maria: 100700) { typesFor("UUID") }
        if db.supports(maria: 100800) { typesFor("INET4") }
        if db.supports(maria: 110700) { fn("UUID_V4 UUID_V7") }
      }
    }
    // 多词候选复用当前引擎的词库，例如 SHOW CREATE T 只补 TABLE。
    var next = [String: [String]]()
    for phrase in phrases {
      let parts = phrase.split(separator: " ")
      for i in 1..<parts.count {
        let key = parts.prefix(i).joined(separator: " ").uppercased()
        next[key, default: []].append(parts.dropFirst(i).joined(separator: " "))
      }
    }
    continuations = next
    self.functions = functions
    self.keywords = keywords
    self.types = types
    highlighted = keywords.union(types).union(functions.keys)
    // A word can be both a keyword and a function (e.g. REPLACE). Preserve
    // both insertion behaviours; the context ranker will put one first.
    var items = keywords.union(phrases).map { SQLCandidate($0, .keyword) }
    items += types.map { SQLCandidate($0, .type) }
    items += functions.map { SQLCandidate($0.key, .function, detail: "(" + $0.value[0] + ")") }
    candidates = items.sorted { a, b in
      a.lookup == b.lookup ? a.kind.rawValue < b.kind.rawValue : a.lookup < b.lookup
    }
  }

  func matching(_ prefix: String, fuzzy: Bool) -> ArraySlice<SQLCandidate> {
    if prefix.isEmpty || fuzzy { return candidates[...] }
    var low = 0
    var high = candidates.count
    while low < high {
      let mid = (high + low) / 2
      if candidates[mid].lookup < prefix { low = mid + 1 } else { high = mid }
    }
    var end = low
    while end < candidates.count && candidates[end].lookup.hasPrefix(prefix) { end += 1 }
    return candidates[low..<end]
  }
}
