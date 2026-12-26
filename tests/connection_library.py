"""Exercise only a private service, synthetic connections and disposable SQLite files."""

import json
import os
from pathlib import Path
import sqlite3
import subprocess
import tempfile
import time

BINARY = os.environ.get("SQLPIER_BIN", "target/debug/sqlpier")


def invoke(*args, data="", success=True):
    result = subprocess.run([BINARY, *map(str, args)], input=data, env=env, capture_output=True,
                            text=True, timeout=12, check=False)
    assert (result.returncode == 0) == success, (args, result.stderr)
    return result.stdout


def rpc(op, reject=False, **params):
    result = json.loads(invoke("rpc", data=json.dumps(dict(op=op, **params))))
    assert result["ok"] is not reject, (op, result.get("error"))
    return result.get("data") if not reject else result.get("error")


def wait_for(predicate):
    until = time.monotonic() + 5
    while time.monotonic() < until:
        value = predicate()
        if value:
            return value
        time.sleep(.04)
    raise TimeoutError("File event or query timed out")


def library():
    return rpc("connectionLibrary")


def query(connection, session, revision, lease=""):
    job = rpc("start", id=connection, session=session, revision=revision, lease=lease,
              sql="SELECT name FROM marker")
    wait_for(lambda: rpc("page", job=job["job"])["done"])
    result = rpc("page", job=job["job"])
    assert not result["error"], result["error"]
    rpc("release", job=job["job"])
    return result["rows"][0][0], job["lease"]


def stop():
    assert json.loads(invoke("stop"))
    wait_for(lambda: not (home / "pier.sock").exists())


def run():
    file = home / "connections.json"
    doc = dict(format="sqlpier.connections/1", folders=[
        dict(id="parent", name="Development"), dict(id="sub", parent="parent", name="子目录"),
        dict(id="empty", name="Empty")], connections=[
        dict(name="test", host="localhost", user="sample", database="example", folder="sub"),
        dict(name="duplicate", host="LOCALHOST", user="sample", database="example", folder="parent")
    ])
    src = home / "synthetic.json"
    src.write_text(json.dumps(doc))
    assert json.loads(invoke("connections", "validate", src))["connections"] == 2
    assert not file.exists()
    preview = json.loads(invoke("connections", "preview", src))
    parents = preview["layout"]["parents"]
    assert parents[preview["rows"][0]["id"]] == "sub" and parents["sub"] == "parent"
    assert [group["name"] for group in preview["layout"]["folders"]] == ["Development", "子目录", "Empty"]
    assert [r["duplicate"] for r in preview["rows"]] == [False, True]
    assert preview["passwordSync"] and all(r["passwordState"] == "ambiguous" for r in preview["rows"])
    assert len(rpc("list")) == 1
    production = dict(name="Production", user="fixture", environment="Production")
    access = rpc("previewConnections", document=json.dumps(dict(doc, connections=[
        production, dict(production, name="Explicit", readonly=False)])))
    assert [row["readonly"] for row in access["rows"]] == [True, False]
    invalid = [dict(doc, password="fake"), dict(doc, folders=[dict(id="cycle", name="a", parent="cycle")]),
               dict(doc, connections=[dict(name="b", user="u", folder="unknown")]),
               dict(doc, connections=[dict(name="b", user="u", mode="Light")]),
               dict(doc, connections=[dict(name="b", user="u", id="demo")]),
               dict(doc, connections=[dict(name="b", user="u", remember=True)]),
               dict(doc, connections=[dict(name="b", user="u", tls=False, ca="/invalid")]),
               dict(doc, connections=[dict(name="b", user="u", readonly="false", environment="Production")]),
               dict(doc, folders=[dict(id="a", name="A"), dict(id="b", name=" a ")]),
               dict(doc, connections=[dict(name="b", user="u", database="one", databases=["two"])]),
               dict(doc, connections=[dict(name="b", user="u", mcp=True)]),
               dict(doc, connections=[dict(name="b", user="u", password="canary-private")]),
               dict(doc, connections=[dict(name="a", user="u", id="x"), dict(name="b", user="u", id="x")])]
    for bad in invalid:
        error = rpc("previewConnections", reject=True, document=json.dumps(bad))
        assert "canary-private" not in error
    request = dict(token=preview["token"], document=src.read_text())
    rpc("importConnections", reject=True, indices=[0, 0], **request)
    rpc("importConnections", reject=True, indices=[0], credentials=[dict(index=1, password="synthetic")], **request)
    rpc("importConnections", reject=True, indices=[0], token=preview["token"], document=src.read_text()+" ")
    rpc("importConnections", reject=True, indices=[1], **request)
    assert len(rpc("list")) == 1
    result = json.loads(invoke("connections", "import", src))
    assert (result["imported"], result["skipped"], result["folders"]) == (1, 1, 3)
    rpc("importConnections", reject=True, indices=[0], allowDuplicates=True, **request)
    assert len(rpc("list")) == 2
    rpc("importConnections", reject=True, indices=[0], **request)
    assert json.loads(invoke("connections", "import", src))["imported"] == 0
    net = rpc("list")[1]
    assert net["locked"] and not net["mcp"] and not net["remember"] and net["port"] == 3306
    assert net["mode"] == "Auto" and not net["readonly"] and not net["tls"]
    assert file.stat().st_mode & 0o077 == 0
    out = home / "export.json"
    invoke("connections", "export", out, net["id"])
    assert len(json.loads(out.read_text())["folders"]) == 2
    assert not any(x in out.read_text() for x in ("password", "remember", "revision", "mcp", "accessRevision"))
    invoke("connections", "export", out, success=False)
    assert len(json.loads(out.read_text())["folders"]) == 2
    assert out.stat().st_mode & 0o077 == 0
    unique = out.read_text()
    match = rpc("previewConnections", document=unique)
    row = match["rows"][0]
    assert row["duplicate"] and row["passwordState"] == "missing"
    assert match["profileUpdates"] and "updateID" not in row
    assert (row["targetID"], row["targetRevision"]) == (net["id"], net["revision"])
    update = dict(token=match["token"], document=unique, indices=[], sync=[dict(index=0, id=net["id"])])
    rpc("importConnections", reject=True, credentials=[], **update)
    assert rpc("list")[1] == net
    rpc("permission", id=net["id"], enabled=True)
    shared = rpc("previewConnections", document=unique)["rows"][0]
    assert shared["passwordState"] == "shared" and "targetID" not in shared
    rpc("importConnections", reject=True, credentials=[], **update)
    before = file.read_text()
    generation = library()["generation"]
    file.write_text('{"format": "canary-private",')
    issue = wait_for(lambda: library()["issue"])
    assert "line" in issue and "canary-private" not in issue
    rpc("save_locked", reject=True, profile=dict(name="lost", user="x"))
    assert len(rpc("list")) == 2 and library()["generation"] != generation
    rpc("permission", id=net["id"], enabled=False)
    assert not rpc("list")[1]["mcp"]
    stop()
    assert library()["issue"] and len(rpc("list")) == 2
    file.write_text(before)
    wait_for(lambda: library()["issue"] is None)
    rpc("unlock", id=net["id"], revision=0, password="canary-private")
    rpc("permission", id=net["id"], accessRevision=2, enabled=True)
    data = json.loads(file.read_text())
    data["connections"][0]["name"] = "Renamed"
    data["connections"][0]["environment"] = "Staging"
    atomic = home / "save.tmp"
    atomic.write_text(json.dumps(data))
    os.replace(atomic, file)
    wait_for(lambda: rpc("list")[1]["name"] == "Renamed")
    net = rpc("list")[1]
    assert net["mcp"] and net["viewRevision"] == 1 and not net["locked"]
    assert net["environment"] == "Staging" and net["revision"] == 0
    data["connections"][0]["host"] = "127.0.0.1"
    file.write_text(json.dumps(data))
    wait_for(lambda: rpc("list")[1]["revision"] == 1)
    net = rpc("list")[1]
    assert not net["mcp"] and net["locked"]
    assert "canary-private" not in (home / "connection-state.json").read_text()
    for name in ("left", "right"):
        db = sqlite3.connect(home / name)
        db.execute("CREATE TABLE marker(name TEXT)")
        db.execute("INSERT INTO marker VALUES (?)", (name,))
        db.commit()
        db.close()
    # Preview binds the actual source file, even if a path is an alias.
    alias = home / "source.sqlite"
    alias.symlink_to(home / "left")
    portable = json.dumps(dict(format="sqlpier.connections/1",
                               connections=[dict(name="Local", sqlite=str(alias))]))
    pending = rpc("previewConnections", document=portable)
    assert pending["rows"][0]["sqlite"] == str(home / "left")
    temp_link = home / "new-link"
    temp_link.symlink_to(home / "right")
    os.replace(temp_link, alias)
    rpc("importConnections", reject=True, token=pending["token"], document=portable, indices=[0])
    pending = rpc("previewConnections", document=portable)
    with sqlite3.connect(home / "replacement.sqlite") as replacement:
        replacement.execute("CREATE TABLE marker(name TEXT)")
        replacement.execute("INSERT INTO marker VALUES ('right')")
    replacement.close()
    os.replace(home / "replacement.sqlite", home / "right")
    rpc("importConnections", reject=True, token=pending["token"], document=portable, indices=[0])
    assert len(rpc("list")) == 2
    data["connections"].append(dict(name="Local", sqlite=str(home / "left")))
    file.write_text(json.dumps(data))
    wait_for(lambda: len(rpc("list")) == 3)
    local = rpc("list")[2]["id"]
    marker, lease = query(local, "original", 0)
    assert marker == "left"
    # Updating a label and loading preference cannot change a live binding.
    prior = rpc("list")[2]
    imported = dict(name="From file", mode="Manual", sqlite=str(home / "left"),
                    environment="Production", readonly=True)
    alias_left = home / "left-alias"
    alias_left.symlink_to(home / "left")
    duplicates = dict(format="sqlpier.connections/1", connections=[
        imported, dict(imported, sqlite=str(alias_left))])
    ambiguous = rpc("previewConnections", document=json.dumps(duplicates))
    assert all(row["duplicate"] and "updateID" not in row for row in ambiguous["rows"])
    update_text = json.dumps(dict(format="sqlpier.connections/1", connections=[imported]))
    preview = rpc("previewConnections", document=update_text)
    row = preview["rows"][0]
    assert row["updateID"] == local and row["updateName"] == prior["name"]
    assert row["updateFields"] == ["name", "mode"]
    for local_key, preview_key in (("revision", "updateRevision"), ("accessRevision", "updateAccessRevision"),
                                   ("mcp", "updateMCP"), ("remember", "updateRemember"),
                                   ("readonly", "updateReadonly")):
        assert row[preview_key] == prior[local_key]
    patch = dict(index=0, id=local, viewRevision=row["updateViewRevision"])
    update = dict(token=preview["token"], document=update_text, indices=[], updates=[patch])
    result = rpc("importConnections", **update)
    assert result["updated"] == 1 and result["updatedIDs"] == [local] and result["skipped"] == 0
    assert rpc("list")[2] == dict(prior, name="From file", mode="Manual",
                                 viewRevision=prior["viewRevision"] + 1)
    assert query(local, "original", 0, lease) == ("left", lease)
    rpc("importConnections", reject=True, **update)
    assert "updateID" not in rpc("previewConnections", document=update_text)["rows"][0]
    data = json.loads(file.read_text())
    data["connections"][1]["sqlite"] = str(home / "right")
    atomic.write_text(json.dumps(data))
    os.replace(atomic, file)
    wait_for(lambda: rpc("list")[2]["revision"] == 1)
    assert query(local, "original", 0, lease) == ("left", lease)
    marker, new_lease = query(local, "new", 1)
    assert marker == "right"
    rpc("start", reject=True, id=local, session="stale", revision=0, sql="SELECT 1")
    rpc("close", id=local, session="original", lease=lease)
    rpc("close", id=local, session="new", lease=new_lease)
    original = library()["layout"]
    moved = dict(original, parents={**original["parents"], local: original["folders"][0]["id"]})
    assert rpc("setFolders", before=original, layout=moved)
    rpc("setFolders", reject=True, before=original, layout=original)
    assert library()["layout"] == moved
    # Folder IDs from a portable file have no authority over destination IDs.
    portable = json.dumps(dict(format="sqlpier.connections/1",
                               folders=[dict(name=" DEVELOPMENT ", id="portable")],
                               connections=[dict(name="Extra", folder="portable", user="other",
                                                 tls=True, ca="/fixture/test.pem")]))
    pending = rpc("previewConnections", document=portable)
    assert pending["rows"][0]["ca"] == "/fixture/test.pem"
    added = rpc("importConnections", document=portable, indices=[0], token=pending["token"])
    assert added["folders"] == 0
    assert library()["layout"]["parents"][added["ids"][0]] == moved["folders"][0]["id"]
    rpc("remove", id=added["ids"][0], revision=0)
    assert library()["layout"] == moved
    stop()
    assert library()["layout"] == moved and rpc("list")[2]["revision"] == 1
    assert not library()["issue"]
    print("Connection library OK: preview, duplicate updates, live bindings, invalid recovery, file events, "
          "credentials, grants, leases, folders and restart")


with tempfile.TemporaryDirectory(dir="/private/tmp", prefix="pier-connections-") as root:
    home = Path(root)
    env = dict(os.environ, SQLPIER_HOME=str(home))
    try:
        run()
    finally:
        if (home / "pier.sock").exists():
            stop()
