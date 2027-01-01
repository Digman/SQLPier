#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
app=${1:?Build a test bundle first with bash scripts/build.sh target/UITests.app --ui-tests}
case ${SQLPIER_UI_GROUP:-} in
    '') unset SQLPIER_UI_GROUP ;;
    schema|mcp|paging|table|editor|compare)
        if [[ ${SQLPIER_GRID_REVIEW:-0} == 1 || -n ${SQLPIER_LAB_ID:-} ]]; then
            printf '%s\n' 'Run a focused group separately from grid or lab fixtures.' >&2
            exit 2
        fi
        export SQLPIER_LAYOUT_REVIEW=1 ;;
    *) printf '%s\n' 'Unknown SQLPIER_UI_GROUP: choose schema, mcp, paging, table, editor or compare.' >&2; exit 2 ;;
esac
python3 scripts/check_package.py "$app" --ui-tests
out=${2:-target/visual-$(date +%s)}
mkdir -p "$out"
out=$(cd "$out" && pwd -P)
SQLPIER_HOME=$(mktemp -d /tmp/sqlpier-visual.XXXXXXXX)
export SQLPIER_HOME
helper="$app/Contents/Helpers/sqlpier"
"$helper" serve </dev/null &
service_pid=$!
finish_preview() {
    local rc=0
    if [[ -S "$SQLPIER_HOME/pier.sock" ]]; then
        "$helper" stop >/dev/null || rc=1
    else
        rc=1
    fi
    if [[ "$rc" != 0 ]]; then
        if [[ $(ps -p "$service_pid" -o ppid= | tr -d '[:space:]') == "$$" ]]; then
            kill -TERM "$service_pid" 2>/dev/null || true
        fi
    fi
    wait "$service_pid" || rc=1
    rm -f "$SQLPIER_HOME/service.lock" "$SQLPIER_HOME/connections.json" "$SQLPIER_HOME/connection-state.json" "$SQLPIER_HOME/connection-events" "$SQLPIER_HOME/pier.sock"
    rm -f "$SQLPIER_HOME/audit.sqlite3" "$SQLPIER_HOME/audit.sqlite3-journal"
    python3 - "$SQLPIER_HOME" <<'CLEAN_FIXTURE'
from pathlib import Path
from uuid import UUID
import sys
home=Path(sys.argv[1])
for fixture in home.glob("*.sql"):
    if (fixture.is_file() and not fixture.is_symlink() and UUID(fixture.stem).version==4
            and fixture.stat().st_size in (15,16)
            and fixture.read_bytes() in ("SELECT '香港'".encode(), "SELECT '香港';".encode())):
        fixture.unlink()
for fixture in home.glob("*.sqlite"):
    if fixture.is_file() and not fixture.is_symlink() and fixture.stat().st_size==0 and UUID(fixture.stem).version==4:
        fixture.unlink()
CLEAN_FIXTURE
    rmdir "$SQLPIER_HOME"
    return "$rc"
}
trap finish_preview EXIT
for _ in {1..120}; do
    [[ -S "$SQLPIER_HOME/pier.sock" ]] && break
    kill -0 "$service_pid"
    sleep 0.05
done
[[ -S "$SQLPIER_HOME/pier.sock" ]]
for lang in zh-Hans en; do
    if [[ ${SQLPIER_GRID_REVIEW:-0} == 1 ]]; then
        SQLPIER_LANGUAGE=$lang SQLPIER_RENDER="$out" SQLPIER_PREVIEW_BACKGROUND=1 SQLPIER_LAYOUT_REVIEW=1 \
            python3 -B tests/grid_fixture.py "$app/Contents/MacOS/SQLPier"
        "$helper" ping | python3 -c 'import json,sys; assert json.load(sys.stdin)["pid"]==int(sys.argv[1])' "$service_pid"
        continue
    fi
    if [[ ${SQLPIER_LAYOUT_REVIEW:-0} == 1 ]]; then
        SQLPIER_LANGUAGE=$lang SQLPIER_RENDER="$out" SQLPIER_PREVIEW_BACKGROUND=1 \
            python3 - "$app/Contents/MacOS/SQLPier" <<'PY'
import os, subprocess, sys

group = os.getenv('SQLPIER_UI_GROUP')
result = subprocess.run([sys.argv[1]], timeout=90, text=True,
                        stdout=subprocess.PIPE if group else None)
if result.returncode:
    if group:
        print('\n'.join(result.stdout.splitlines()[-8:]), file=sys.stderr)
    result.check_returncode()
if group:
    marker = f"QA group OK: {group} {os.environ['SQLPIER_LANGUAGE']}"
    if marker not in result.stdout.splitlines():
        sys.exit('Missing completion marker: ' + marker)
    print(marker)
PY
        "$helper" ping | python3 -c 'import json,sys; assert json.load(sys.stdin)["pid"]==int(sys.argv[1])' "$service_pid"
        continue
    fi
    SQLPIER_LANGUAGE=$lang SQLPIER_RENDER="$out" python3 - "$app/Contents/MacOS/SQLPier" <<'PY'
# MySQL protocol error before authentication. Never collect credentials.
from concurrent.futures import ThreadPoolExecutor
import os, socket, subprocess, sys, threading, time


def refuse(server, done):
    server.settimeout(.1)
    while not done.is_set():
        try:
            client, _ = server.accept()
        except socket.timeout:
            continue
        with client:
            payload = b"\xff\x15\x04#28000Access denied by SQLPier test fixture"
            client.sendall(len(payload).to_bytes(3, "little") + b"\x00" + payload)
        return


with socket.socket() as reserved, ThreadPoolExecutor(1) as pool:
    reserved.bind(("127.0.0.1", 0))
    reserved.listen(1)
    done = threading.Event()
    peer = pool.submit(refuse, reserved, done)
    env = dict(os.environ, SQLPIER_TEST_PORT=str(reserved.getsockname()[1]))
    started = time.monotonic()
    try:
        subprocess.run([sys.argv[1]], env=env, check=True, timeout=90)
    finally:
        done.set()
    peer.result()
    print(f'AppKit checks completed in {time.monotonic() - started:.2f}s')
PY
    "$helper" ping | python3 -c 'import json,sys; data=json.load(sys.stdin); assert data["pid"]==int(sys.argv[1]);print(data)' "$service_pid"
done
echo "$out"
