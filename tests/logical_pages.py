"""本机合成负载；--bench 兼容只支持物理页的旧后台。"""
import contextlib
import os
from pathlib import Path
import statistics
import subprocess
import sys
import tempfile
import time
from typing import TYPE_CHECKING

if TYPE_CHECKING:
    from .catalog import NAMES, fixture
    from .desktop_channel import channel
    from .transport import stop_fixture
else:
    from catalog import NAMES, fixture
    from desktop_channel import channel
    from transport import stop_fixture


def series(n, fields="n, 'SQLPier'"):
    return ("WITH RECURSIVE x(n) AS (SELECT 1 UNION ALL SELECT n+1 FROM x WHERE n<"
            f"{n}) SELECT {fields} FROM x")


@contextlib.contextmanager
def local(binary, peaks, block_spill=False):
    with tempfile.TemporaryDirectory(dir="/tmp", prefix="pier-pages-") as home:
        env = dict(os.environ, SQLPIER_HOME=home)
        if block_spill:
            env['TMPDIR'] = str(Path(home, 'missing'))
        path = Path(home, "pier.sock")
        child = subprocess.Popen([binary, "serve"], env=env, stdin=subprocess.DEVNULL)
        try:
            deadline = time.monotonic() + 5
            while not path.is_socket():
                assert time.monotonic() < deadline and child.poll() is None
                time.sleep(.01)
            with channel(path) as (rpc, _, _, _):
                info = rpc("ping")
                assert info["pid"] == child.pid
                yield rpc, info.get("resultPage") == 1
            subprocess.run([binary, "stop"], env=env, check=True, capture_output=True, timeout=6)
            deadline = time.monotonic() + 6
            while True:
                pid, status, usage = os.wait4(child.pid, os.WNOHANG)
                if pid:
                    child.returncode = os.waitstatus_to_exitcode(status)
                    assert child.returncode == 0 and not path.exists()
                    peaks.append(usage.ru_maxrss / (1024 if sys.platform == 'darwin' else 1))
                    break
                assert time.monotonic() < deadline
                time.sleep(.01)
        finally:
            stop_fixture(child)


def benchmark(binary):
    samples, peaks = [], []
    logical = False
    for _ in range(5):
        with local(binary, peaks) as (rpc, logical):
            def run(n):
                start = time.perf_counter()
                entry = rpc("start", id="demo", session="bench", confirmed=True,
                            deferCells=True, sql=series(n))
                job = entry["job"]

                def read(page, **kw):
                    if logical:
                        return rpc("resultPage", job=job, set=0, page=page, pageSize=250, **kw)
                    return rpc("page", job=job, typed=True, page=page, **kw)

                first = read(0, waitMs=1000, observed=0)
                first_ms = (time.perf_counter() - start) * 1000
                assert first["rows"][0][0] == "1" and len(first["rows"]) == min(n, 250)
                end = first
                while not end["done"]:
                    assert time.perf_counter() - start < 10
                    end = read(0, waitMs=750, observed=end["total"])
                assert end["error"] is None and end["count"] == n
                assert end.get("displayPages", end["pages"]) == (n + 249) // 250
                timings = [first_ms, end["ms"]]
                if n > 250:
                    for stride in (1, 137):
                        times = []
                        for i in range(1, 101):
                            p = (stride * i) % 4000
                            before = time.perf_counter()
                            rows = read(p)["rows"]
                            times.append((time.perf_counter() - before) * 1000)
                            assert len(rows) == 250 and int(rows[0][0]) == 250 * p + 1
                        timings.append(statistics.median(times))
                    assert read(3999)["rows"][-1][0] == "1000000"
                rpc("release", job=job)
                assert rpc("close", id="demo", session="bench", lease=entry["lease"])
                return timings

            run(21)
            small = statistics.median(run(21)[0] for _ in range(10))
            samples.append([small] + run(1_000_000))
    print('logical', logical, 'median ms: 21, first, 1M server, sequential, random:',
          [round(statistics.median(a), 4) for a in zip(*samples)],
          'peak RSS KiB (median/max)', statistics.median(peaks), max(peaks))


def streaming(binary, baseline=False):
    for count, delays in [(21, {i: .15 for i in range(1, 21)}),
                          (250, {12: .18, 90: .18, 230: .18}), (21, {0: 5.0})]:
        with fixture(binary, count) as (peer, _, profile, env, _):
            peer.resume()
            peer.delays = delays
            expected = [[r[0].decode()] for r in peer.records(False)]
            with channel(Path(env['SQLPIER_HOME'], 'pier.sock')) as (call, _, _, _):
                entry = call('start', id=profile['id'], session='paced', sql=NAMES.decode(),
                             confirmed=False, deferCells=True)
                job = entry['job']
                deadline = time.monotonic() + 10
                found = []
                partial = False
                if not baseline:
                    while True:
                        assert time.monotonic() < deadline
                        v = call('resultPage', job=job, set=0, page=0, pageSize=250,
                                 offset=len(found), observed=len(found), waitMs=180)
                        assert v['offset'] == len(found) and v['displayPages'] <= 1
                        found.extend(v.get('rows', []))
                        assert found == expected[:len(found)]
                        if v['done']:
                            break
                        partial |= bool(found)
                    assert found == expected and v['error'] is None
                    if len(delays) > 1:
                        assert partial
                v = call('page', job=job, typed=True, waitMs=900, observed=1)
                while not v['done']:
                    assert time.monotonic() < deadline
                    v = call('page', job=job, typed=True, waitMs=900, observed=1)
                chunks = [call('page', job=job, typed=True, page=i)['rows'] for i in range(v['pages'])]
                assert [r for chunk in chunks for r in chunk] == expected and peer.scans == [NAMES]
                print('paced', count, 'physical', list(map(len, chunks)), 'logical rows', len(found), flush=True)
                if len(delays) > 1:
                    assert len(chunks) > 1
                assert call('close', id=profile['id'], session='paced', lease=entry['lease'])


def spill_failure(binary):
    # 仅使隔离后台无法创建匿名文件，不改变当前进程或系统临时目录。
    with local(binary, [], block_spill=True) as (rpc, _):
        for n, fields in [(21, 'n'), (500, "n,printf('%020000d',n)"), (3, 'n,zeroblob(2097153)'), (21, 'n')]:
            entry = rpc('start', id='demo', session='spill', sql=series(n, fields),
                        deferCells=True, confirmed=True)
            job = entry['job']
            v = rpc('resultPage', job=job, set=0, page=0, pageSize=250, waitMs=1000, observed=1)
            assert v['done']
            if n == 21:
                assert v['count'] == n and v['error'] is None
            else:
                assert '无法创建临时结果缓存' in v['error'] and 'transactionActive' not in v
                if n == 500:
                    assert 0 < v['count'] < n and v['rows'][0][0] == '1'
                else:
                    assert v['count'] == 0 and v.get('deferredCells') is None
                    rpc('cell', job=job, set=0, page=0, row=0, column=1, offset=0, length=1, reject=True)
            assert rpc('close', id='demo', session='spill', lease=entry['lease'])


def checks(binary):
    with local(binary, []) as (rpc, logical):
        assert logical

        def query(sql):
            entry = rpc('start', id='demo', session='pages', deferCells=True, confirmed=True, sql=sql)
            assert entry['resultPage'] == 1
            job = entry['job']
            data = rpc('resultPage', job=job, set=0, page=0, pageSize=250, waitMs=1000)
            deadline = time.monotonic() + 10
            while not data['done']:
                assert time.monotonic() < deadline
                data = rpc('resultPage', job=job, set=0, page=0, pageSize=250, waitMs=500,
                           observed=data['total'])
            assert data['error'] is None and data['transactionActive'] is False
            return entry, data

        def close(entry):
            assert rpc('release', job=entry['job'])
            rpc('resultPage', job=entry['job'], set=0, page=0, pageSize=250, reject=True)
            assert rpc('close', id='demo', session='pages', lease=entry['lease'])

        entry, data = query(series(251, "CASE n WHEN 251 THEN 1e999 WHEN 250 THEN -1e999 ELSE n END AS v") + '; SELECT 1')
        job = entry['job']
        assert data['nonFinite'] and data['rows'][-1] == ['-inf']
        assert rpc('page', job=job, typed=True, page=0)['nonFinite']
        assert rpc('resultPage', job=job, set=0, page=1, pageSize=250)['rows'] == [['inf']]
        assert 'nonFinite' not in rpc('resultPage', job=job, set=1, page=0, pageSize=250)
        q = dict(set=0, pages=data['pages'], count=251, lite=True, columns=['v'],
                 truncated=False, search='', order=dict(column=0, ascending=True))
        view = rpc('project', job=job, pageSize=500, projection=q)
        assert view['nonFinite'] and view['rows'][0] == ['-inf'] and view['rows'][-1] == ['inf']
        close(entry)

        for count in (100, 250, 251, 501):
            entry, data = query(series(count) + ';SELECT NULL WHERE 0;SELECT 2')
            job = entry['job']
            assert data['sets'] == 3 and data['total'] == count + 1
            for size in (100, 250, 500, 1000):
                found = []
                for page in range((count + size - 1) // size):
                    part = rpc('resultPage', job=job, set=0, page=page, pageSize=size)
                    assert part['displayPages'] == (count + size - 1) // size
                    assert len(part['rows']) == min(size, count - len(found))
                    found.extend(int(r[0]) for r in part['rows'])
                assert found == list(range(1, count + 1))
            assert rpc('resultPage', job=job, set=1, page=0, pageSize=250)['displayPages'] == 0
            assert rpc('resultPage', job=job, set=2, page=0, pageSize=250)['rows'] == [['2']]
            for bad in [dict(pageSize=n) for n in (0, 101, 249, 1001, '250', None)] + [
                    dict(page=2**64-1), dict(page=-1), dict(set=3), dict(offset=251), dict(take=1)]:
                rpc('resultPage', reject=True, **dict(dict(job=job, set=0, page=0, pageSize=250), **bad))
            close(entry)

        entry, data = query(series(501, "n, CASE n WHEN 301 THEN zeroblob(4200000) "
                                   "WHEN 309 THEN x'00ff' WHEN 310 THEN NULL ELSE printf('%04096d', n) END"))
        job = entry['job']
        assert data['pages'] > data['displayPages'] == 3
        page = rpc('resultPage', job=job, set=0, page=1, pageSize=250)
        assert page['deferredCells'][0]['row'] == 50 and page['binaryCells'] == [[58, 1]]
        assert page['sqliteTypes'][58:60] == ['ib', 'in'] and page['rows'][59][1] is None
        physical, slot = page['origins'][50]
        assert rpc('cell', job=job, set=0, page=physical, row=slot, column=1,
                   offset=4199997, length=4)['data'] == 'AAAA'
        q = dict(set=0, pages=data['pages'], count=501, lite=True, columns=data['columns'],
                 truncated=False, search='', order=dict(column=0, ascending=False))
        sorted_page = rpc('project', job=job, pageSize=100, projection=q)
        rpc('project', job=job, pageSize=100, offset=1, projection=q, reject=True)
        assert sorted_page['displayPages'] == 6 and sorted_page['rows'][0][0] == '501'
        bigger = rpc('projectPage', job=job, view=sorted_page['view'], set=0, page=0, pageSize=1000)
        assert len(bigger['rows']) == 501 and bigger['origins'][200] == [physical, slot]
        assert bigger['deferredCells'][0]['row'] == 200
        assert rpc('resultPage', job=job, set=0, page=1, pageSize=250) == page
        close(entry)

        entry, data = query(series(270, "n, printf('%0110000d',n)"))
        assert data['pageLimit'] < 250 and data['displayPages'] == 2
        found = []
        for i in range(data['displayPages']):
            offset = 0
            while offset < min(data['effectiveSize'], 270 - i * data['effectiveSize']):
                segment = rpc('resultPage', job=entry['job'], set=0, page=i, pageSize=250, offset=offset)
                assert segment['offset'] == offset and segment['rows']
                assert len(segment['rows']) * 110000 <= 6 << 20
                found.extend(int(row[0]) for row in segment['rows'])
                offset += len(segment['rows'])
        assert found == list(range(1, 271))
        close(entry)
        print('Logical boundaries, multi-set, invalid positions, deferred origins, sort resize and wide segments OK')


if __name__ == '__main__':
    if not __debug__:
        raise RuntimeError('Assertions required')
    executable = Path(os.environ.get('SQLPIER_BIN', 'target/release/sqlpier')).resolve()
    if '--bench' in sys.argv:
        benchmark(executable)
    elif '--baseline-stream' in sys.argv:
        streaming(executable, baseline=True)
    else:
        checks(executable)
        spill_failure(executable)
        streaming(executable)
