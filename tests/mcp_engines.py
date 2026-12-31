"""仅显式运行：用两个临时真实引擎验证 stdio 批量查询、事务回执和编辑器隔离。"""
from pathlib import Path
import sys
import tempfile

from integration import BIN, ENV, LEASES, execute, frame, isolated_server, rpc
from mcp_access import set_scope
from mcp_compat import service
from mcp_tools import bridge


def exercise(pid, name):
    def desktop(sql):
        return execute(pid, sql, confirmed=True)["rows"]

    set_scope(rpc, pid, "write", confirmWrite=True)
    with bridge(BIN, ENV, timeout=35) as client:
        def call(tool, error=None, **args):
            request = frame("tools/call", name=tool, arguments=args)
            result = client(request)["result"]
            data = result["structuredContent"]
            assert result["isError"] == bool(error) and data.get("code") == error, (tool, data.get("code"), data.get("phase"))
            return data

        listed = call("list_connections")
        assert not listed["hasMore"] and len(listed["connections"]) == 1
        profile = listed["connections"][0]
        assert profile["id"] == pid and profile["name"] == name and profile["database"] == "sqlpier_ci"
        assert profile["scope"] == "write" and not profile["readOnly"] and not profile["locked"]
        identity = call("run_query", connection=pid, sql="SELECT @@hostname,@@port,DATABASE(),CURRENT_USER()")
        assert identity["count"] == 1 and not identity["truncated"]
        host, port, database, user = identity["rows"][0]
        assert (host, port, database, user.split("@")[0]) == (name, "3306", "sqlpier_ci", "pier")

        diagnostics = call("run_query", connection=pid, database=database, statements=[
            dict(sql="SELECT @@innodb_page_size, @@GLOBAL.innodb_default_row_format, "
                     "@@innodb_file_per_table, @@innodb_buffer_pool_size, @@max_connections, @@log_bin"),
            dict(sql="SELECT @@character_set_database, @@session.collation_database, "
                     "@@default_storage_engine, @@max_allowed_packet, @@wait_timeout, @@interactive_timeout, "
                     "@@innodb_lock_wait_timeout, @@lock_wait_timeout, @@binlog_format, @@binlog_row_image"),
            dict(sql="SELECT DEFAULT_CHARACTER_SET_NAME, DEFAULT_COLLATION_NAME "
                     "FROM information_schema.SCHEMATA WHERE SCHEMA_NAME=DATABASE()"),
        ])
        engine, session, schema = [item["rows"][0] for item in diagnostics["results"]]
        assert int(engine[0]) > 0 and len(engine) == 6 and len(session) == 10
        assert session[:2] == schema and all(schema)

        def batch(items, error=None):
            preview = call("execute_sql", connection=pid, statements=items)
            assert preview["preview"] and preview["statementCount"] == len(items)
            return call("execute_sql", error, connection=pid, statements=items, confirmation=preview["confirmation"])

        desktop("CREATE TABLE pier_tx(id INT PRIMARY KEY, n INT NOT NULL) ENGINE=InnoDB")
        desktop("CREATE TABLE pier_log(id INT PRIMARY KEY) ENGINE=InnoDB")
        desktop("CREATE TABLE pier_legacy(id INT PRIMARY KEY) ENGINE=MyISAM")
        desktop("CREATE VIEW pier_view AS SELECT id,n FROM pier_tx")
        desktop_id = desktop("SELECT CONNECTION_ID()")
        desktop("START TRANSACTION")
        desktop("INSERT INTO pier_tx VALUES(8,80)")
        insert = dict(sql="INSERT INTO pier_tx(id,n) VALUES (?,?),(?,?)", params=[1,10,2,20], expectedAffectedRows=2)
        update = dict(sql="UPDATE pier_tx SET n=n+? WHERE id=?", params=[5,1], expectedAffectedRows=1)
        log = dict(sql="INSERT INTO pier_log(id) VALUES (?)", params=[1], expectedAffectedRows=1)
        committed = batch([insert,update,log])
        assert committed["transaction"] == "committed" and committed["committedRows"] == 4
        select = "SELECT id,n FROM pier_tx ORDER BY id"
        queries = [dict(sql="SELECT CONNECTION_ID()"),dict(sql=select, limit=1),dict(sql="SELECT CONNECTION_ID()")]
        data = call("run_query", connection=pid, statements=queries)
        first, second, last = data["results"]
        assert first["rows"] == last["rows"] != desktop_id
        assert second["rows"] == [["1","15"]] and second["nextOffset"] == 1
        page = call("get_query", connection=pid, task=data["task"], resultIndex=2, offset=1)
        assert page["rows"] == [["2","20"]] and not page["truncated"]
        assert desktop(select)[-1] == ["8","80"]
        desktop("ROLLBACK")
        expected = [["1","15"],["2","20"]]
        assert desktop(select) == expected and desktop("SELECT id FROM pier_log") == [["1"]]
        for second_item, code in [(log, "write_failed"), (dict(update, expectedAffectedRows=0), "affected_rows_mismatch")]:
            failed = batch([update,second_item], code)
            assert failed["failedAt"] == 2 and failed["transaction"] == "rolled_back" and not failed["committedRows"]
            assert desktop(select) == expected and desktop("SELECT id FROM pier_log") == [["1"]]
        # 超过驱动默认的 32 个句柄，全部在第一条 DML 前准备。
        many = [dict(sql=f"UPDATE pier_tx SET n=n+1 WHERE id=0 /* {i} */", expectedAffectedRows=0) for i in range(100)]
        assert batch(many)["committedRows"] == 0 and desktop(select) == expected
        desktop("CREATE TRIGGER pier_guard AFTER INSERT ON pier_log FOR EACH ROW INSERT INTO pier_legacy VALUES(NEW.id)")
        for sql in ["INSERT INTO pier_legacy VALUES (2)", "UPDATE pier_view SET n=0 WHERE id=1", "INSERT INTO pier_log VALUES (2)"]:
            rejected = batch([update,dict(sql=sql)], "transaction_unsupported")
            assert rejected["executedStatements"] == 0 and rejected["failedAt"] == 2
            assert desktop(select) == expected and not desktop("SELECT id FROM pier_legacy")
            assert desktop("SELECT id FROM pier_log") == [["1"]]
    set_scope(rpc, pid, "off")
    rpc("close", id=pid, session="main", lease=LEASES.pop((pid,"main")))
    print(name, "MCP：同连接分页、编辑器隔离、提交、回滚、100 条预处理及不可用目标检查通过", flush=True)


if __name__ == "__main__":
    if not __debug__ or sys.argv[1:] != ["--engines"]:
        raise SystemExit("仅在批准创建专用测试实例后使用 --engines")
    with tempfile.TemporaryDirectory(dir="/private/tmp", prefix="pier-mcp-engines-") as root:
        ENV["SQLPIER_HOME"] = root
        with service(Path(root)):
            for label, image in [("sqlpier-ci-maria", "mariadb:10.11"), ("sqlpier-ci-mysql", "mysql:8.4")]:
                with isolated_server(label, image, object_fixtures=True) as connection:
                    exercise(connection, label)
