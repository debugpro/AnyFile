#!/usr/bin/env python3
"""Packaged app helper: real IPC, metadata, events, restart and owning-process death."""
import json
import os
from pathlib import Path
import signal
import socket
import struct
import subprocess
import tempfile
import time
import uuid
import re

repo = Path(__file__).resolve().parents[1]
binary = Path(os.environ.get('APP_BINARY', str(repo / 'dist/AnyFile.app/Contents/MacOS/AnyFile'))).resolve()


def rpc(db, operation, ok=True, **values):
    request = dict(version=1, operation=operation, top=500, workers=2,
                   chunkSize=65536, strict=False)
    request.update(values)
    data = json.dumps(request).encode()
    with socket.socket(socket.AF_UNIX) as client:
        client.settimeout(5)
        client.connect(str(db / 'service.sock'))
        client.sendall(struct.pack('!I', len(data)) + data)

        def read(size):
            data = b''
            while len(data) < size:
                part = client.recv(size - len(data))
                assert part, 'unexpected EOF'
                data += part
            return data

        response = json.loads(read(struct.unpack('!I', read(4))[0]))
        if ok:
            assert 'error' not in response, response
        return response


def call(db, query='', top=500):
    return rpc(db, 'search', query=query, top=top)


def wait_for(predicate, label, timeout=20):
    deadline = time.monotonic() + timeout
    last = None
    while time.monotonic() < deadline:
        try:
            last = predicate()
            if last:
                return last
        except (OSError, AssertionError, ValueError) as error:
            last = repr(error)
        time.sleep(.05)
    raise AssertionError(f'{label}: {last}')


with tempfile.TemporaryDirectory(prefix='em-app-', dir='/private/tmp') as temporary:
    base = Path(temporary)
    root, db = base / 'source', base / 'index'
    root.mkdir()
    nested = root / '中文目录'
    nested.mkdir()
    for i in range(620):
        (nested / f'报告-{i:04}.txt').write_text(f'payload {i}\n', encoding='utf-8')
    command = [str(binary), '--index-service', '--root', str(root), '--db', str(db),
               '--parent-pid', str(os.getpid())]
    process = None
    with open(base / 'helper.log', 'w+') as log:
        def start():
            global process
            process = subprocess.Popen(command, stdout=log, stderr=log)
            response = wait_for(lambda: call(db), 'service ready')
            assert process.poll() is None
            expected = os.environ.get('EXPECTED_SERVICE_EXECUTABLE')
            if expected:
                # The host entrypoint must exec the indexer, preserving the PID
                # tracked by parent ownership and shutdown. No second child.
                image = subprocess.check_output(['ps', '-p', str(process.pid), '-o', 'command='], text=True).strip()
                assert image.startswith(str(Path(expected).resolve()) + ' --index-service '), image
                log.flush()
                ready_pids = re.findall(r'Resident ready: pid=(\d+)', Path(log.name).read_text())
                assert ready_pids and int(ready_pids[-1]) == process.pid, ready_pids
            return response

        def stop():
            if process and process.poll() is None:
                process.terminate()
                assert process.wait(timeout=15) == 0

        try:
            response = start()
            assert response['total'] == 621 and len(response['hits']) == 500
            if os.environ.get('VERIFY_STARTUP_DETAILS') == '1':
                initial_status = wait_for(lambda: (s if (s := rpc(db, 'status')['status']).get('fullScans') == 1
                    and 'commit' in s.get('startupStageMs', {}) else None), 'completed startup diagnostics')
                assert initial_status.get('startupPhase') is None
                assert initial_status.get('scannedEntries') is None
                assert all(initial_status['startupStageMs'][key] >= 0 for key in ['scan', 'canonicalColumns', 'commit'])
                print('INITIAL_STARTUP_DIAGNOSTICS: ' + json.dumps({key: initial_status.get(key)
                    for key in ['recovery', 'fullScans', 'searchableAfterMs', 'startupStageMs', 'startupPhase']}), flush=True)
            response = call(db, top=1000)
            original = {hit['path']: hit['identity'] for hit in response['hits']}
            for hit in response['hits']:
                path = Path(hit['path'])
                stat = path.stat()
                assert hit['size'] == stat.st_size
                assert hit['modificationSeconds'] == stat.st_mtime_ns // 1_000_000_000
                assert hit['isDirectory'] == path.is_dir()
                if path.parent != root:
                    assert hit['parentIdentity'] == original[str(path.parent)]
            assert len(call(db, '中文目录')['hits']) == 1
            assert call(db, 'no-such-file')['total'] == 0
            second = subprocess.run(command, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=10)
            assert second.returncode != 0, 'second writer should fail'
            assert call(db)['total'] == 621, 'existing service must remain usable'

            client = str(uuid.uuid4())

            def browse(query='*报告*.txt', sort='name', ascending=True, selection=None):
                args = dict(client=client, query=query, sort=sort, ascending=ascending)
                if selection is not None:
                    args['selection'] = selection
                job = rpc(db, 'browse', **args)['resultID']
                first = wait_for(lambda: (r if (r := rpc(db, 'page', client=client, resultID=job, offset=0, pageSize=127))['resultState'] == 'ready' else None), 'browse ready')
                return job, first

            def pages(job, total):
                result = []
                for offset in range(0, total, 127):
                    page = rpc(db, 'page', client=client, resultID=job, offset=offset, pageSize=127)
                    assert page['resultState'] == 'ready' and page['offset'] == offset
                    result += page['hits']
                return result

            def natural(name):
                return [int(p) if p.isdigit() else p.lower() for p in re.split(r'(\d+)', name)]

            # Compare every row, across multiple IPC pages, in every column/direction.
            paths = [Path(path) for path in original]
            # An explicit unsorted request keeps canonical index order, even
            # when the caller supplies descending. It still exposes every page.
            for ascending in [True, False]:
                job, first = browse(query='*', sort='index', ascending=ascending)
                actual = pages(job, first['total'])
                assert [hit['path'] for hit in actual] == sorted(original, key=lambda path: path.encode())
            for sort in ['name', 'path', 'size', 'modified']:
                def key(path):
                    stat = path.stat()
                    return {'name': natural(path.name), 'path': (str(path.parent), natural(path.name)),
                            'size': 0 if path.is_dir() else stat.st_size, 'modified': stat.st_mtime_ns}[sort]
                for ascending in [True, False]:
                    job, first = browse(query='*', sort=sort, ascending=ascending)
                    # Python's stable sort retains the canonical byte-path tie break.
                    expected = sorted(sorted(paths, key=lambda p: str(p).encode()), key=key, reverse=not ascending)
                    actual = pages(job, first['total'])
                    assert len(actual) == 621
                    assert [h['path'] for h in actual] == [str(p) for p in expected], (sort, ascending)
                    assert 'error' in rpc(db, 'page', ok=False, client=client, resultID=job, offset=622, pageSize=127)
                    assert 'error' in rpc(db, 'page', ok=False, client=client, resultID=job, offset=0, pageSize=513)

            # Production predecessor handoff: browse captures the prior lease before
            # the GUI cancels it, including metadata refresh and changed file names.
            def replace_from(previous_client, previous_job, query='报告', sort='name', selection=None):
                replacement_client = str(uuid.uuid4())
                arguments = dict(client=replacement_client, resultID=previous_job, query=query,
                                 sort=sort, ascending=True)
                if selection is not None:
                    arguments['selection'] = selection
                replacement_job = rpc(db, 'browse', **arguments)['resultID']
                rpc(db, 'cancel', client=previous_client)
                response = wait_for(lambda: (r if (r := rpc(db, 'page', client=replacement_client,
                    resultID=replacement_job, offset=0, pageSize=127))['resultState'] == 'ready' else None),
                    'predecessor replacement')
                actual = []
                for offset in range(0, response['total'], 127):
                    page = rpc(db, 'page', client=replacement_client, resultID=replacement_job,
                               offset=offset, pageSize=127)
                    assert page['resultState'] == 'ready'
                    actual += page['hits']
                assert len(actual) == response['total']
                assert rpc(db, 'page', client=previous_client, resultID=previous_job,
                           offset=0, pageSize=1)['resultState'] == 'expired'
                if selection is not None:
                    assert actual[response['selectedRow']]['identity'] == selection
                return replacement_client, replacement_job, actual

            old_job, _ = browse(query='')
            current_client, current_job, actual = replace_from(client, old_job, selection=original[str(nested / '报告-0005.txt')])
            expected = sorted(nested.iterdir(), key=lambda p: natural(p.name))
            assert [h['path'] for h in actual] == [str(p) for p in expected]
            # A completed subset retains full paging and stable selection.
            current_client, current_job, actual = replace_from(current_client, current_job,
                query='*报告-00*.txt', selection=original[str(nested / '报告-0005.txt')])
            assert [h['path'] for h in actual] == [str(p) for p in expected[:100]]
            # Widen again (must fall back), then refresh current metadata through
            # the same query without carrying old size/time cells forward.
            current_client, current_job, actual = replace_from(current_client, current_job)
            changed_file = nested / '报告-0005.txt'
            original_bytes = changed_file.read_bytes()
            changed_file.write_text('metadata predecessor handoff\n' * 100)
            wait_for(lambda: call(db, '报告-0005')['hits'][0]['size'] == changed_file.stat().st_size,
                     'predecessor metadata published')
            current_client, current_job, actual = replace_from(current_client, current_job)
            changed_hit = next(hit for hit in actual if hit['path'] == str(changed_file))
            assert changed_hit['size'] == changed_file.stat().st_size
            assert changed_hit['identity'] == original[str(changed_file)]
            extras = [nested / '报告-新建A.txt', nested / '报告-新建B.txt']
            for path in extras:
                path.write_text('new file')
            wait_for(lambda: call(db, '报告', top=1000)['total'] == 622, 'predecessor created files')
            current_client, current_job, actual = replace_from(current_client, current_job)
            assert [h['path'] for h in actual] == [str(p) for p in sorted(nested.iterdir(), key=lambda p: natural(p.name))]
            moved_extra = nested / '报告-改名A.txt'
            extras[0].rename(moved_extra); extras[1].unlink()
            wait_for(lambda: call(db, '报告', top=1000)['total'] == 621 and call(db, '改名A')['total'] == 1,
                     'predecessor rename and delete')
            current_client, current_job, actual = replace_from(current_client, current_job)
            assert [h['path'] for h in actual] == [str(p) for p in sorted(nested.iterdir(), key=lambda p: natural(p.name))]
            # Expired/unknown predecessor IDs safely take the full path.
            rpc(db, 'cancel', client=current_client)
            current_client, current_job, actual = replace_from(current_client, current_job)
            assert len(actual) == 621
            rpc(db, 'cancel', client=current_client)
            moved_extra.unlink(); changed_file.write_bytes(original_bytes)
            wait_for(lambda: call(db, '报告', top=1000)['total'] == 620 and
                     call(db, '报告-0005')['hits'][0]['size'] == len(original_bytes), 'predecessor fixture cleanup')
            # Regression: a new empty directory appears for an unchanged wildcard query.
            empty_job, empty = browse(query='*samplefolder*')
            assert empty['total'] == 0
            created = root / 'samplefolder123'
            created.mkdir()
            wait_for(lambda: call(db, 'samplefolder')['total'] == 1, 'empty folder create')
            assert rpc(db, 'page', client=client, resultID=empty_job, offset=0, pageSize=1)['total'] == 0
            _, fresh = browse(query='*samplefolder*')
            assert fresh['total'] == 1 and fresh['hits'][0]['path'] == str(created)
            moved = root / 'samplefolder456'
            created.rename(moved)
            wait_for(lambda: call(db, 'samplefolder')['hits'][0]['path'] == str(moved), 'empty folder rename')
            moved.rmdir()
            wait_for(lambda: call(db, 'samplefolder')['total'] == 0, 'empty folder delete')

            old_job, first = browse()
            assert first['total'] == 620
            assert len(pages(old_job, 620)) == 620, 'results after row 500 must be reachable'

            before = nested / '报告-0000.txt'
            after = nested / '已改名-报告.txt'
            before.rename(after)
            renamed = wait_for(lambda: (r if (r := call(db, '已改名'))['total'] == 1 else None), 'rename')
            assert renamed['hits'][0]['identity'] == original[str(before)]
            frozen = pages(old_job, 620)
            assert str(before) in {h['path'] for h in frozen}, 'paged result must retain its generation during updates'
            assert str(after) not in {h['path'] for h in frozen}
            # GUI refresh holds the displayed lease while a second client prepares its replacement.
            refresh_client = str(uuid.uuid4())
            refresh_job = rpc(db, 'browse', client=refresh_client, query='*报告*.txt', sort='name', ascending=True)['resultID']
            fresh = wait_for(lambda: (r if (r := rpc(db, 'page', client=refresh_client, resultID=refresh_job,
                offset=512, pageSize=108))['resultState'] == 'ready' else None), 'replacement visible page')
            assert fresh['total'] == 620
            assert pages(old_job, 620) == frozen, 'displayed lease must remain pageable during replacement'
            rpc(db, 'cancel', client=refresh_client)
            assert rpc(db, 'page', client=client, resultID=old_job, offset=0, pageSize=1)['resultState'] == 'ready'
            new_job, first = browse(query='*报告*.txt', sort='name', ascending=False, selection=original[str(before)])
            selected = rpc(db, 'page', client=client, resultID=new_job, offset=first['selectedRow'], pageSize=1)
            assert selected['hits'][0]['path'] == str(after)
            assert rpc(db, 'page', client=client, resultID=old_job, offset=0, pageSize=1)['resultState'] == 'expired'
            rpc(db, 'cancel', client=client)
            assert rpc(db, 'page', client=client, resultID=new_job, offset=0, pageSize=1)['resultState'] == 'expired'
            after.write_text('metadata after rename\n' * 50)
            wait_for(lambda: call(db, '已改名')['hits'][0]['size'] == after.stat().st_size, 'metadata update')
            stop()
            offline = root / '离线新增.txt'
            offline.write_text('offline')
            response = start()
            response = wait_for(lambda: (r if (r := call(db, top=1000))['total'] == 622 else None), 'restart')
            ids = {hit['path']: hit['identity'] for hit in response['hits']}
            assert ids[str(after)] == original[str(before)]
            assert all(ids[path] == identity for path, identity in original.items() if path != str(before))
            stop()
            assert not (db / 'service.sock').exists(), 'graceful shutdown should remove socket'

            # A different process owns the helper, then dies without explicitly stopping it.
            wrapper = '''import json, os, subprocess, sys, time
args = json.loads(sys.argv[1])
child = subprocess.Popen(args + ['--parent-pid', str(os.getpid())], stdout=sys.stderr, stderr=sys.stderr)
print(child.pid, flush=True)
time.sleep(60)
'''
            parent = subprocess.Popen(['python3', '-c', wrapper, json.dumps(command[:-2])],
                                      stdout=subprocess.PIPE, stderr=log, text=True)
            child_pid = int(parent.stdout.readline())
            try:
                wait_for(lambda: call(db), 'owned helper ready')
                parent.kill(); parent.wait(timeout=5)
                wait_for(lambda: not (db / 'service.sock').exists(), 'parent death closes helper')

                def child_gone():
                    try:
                        os.kill(child_pid, 0)
                        # An adopted zombie can linger briefly; it cannot hold the writer lock.
                        result = subprocess.run(['ps', '-o', 'stat=', '-p', str(child_pid)], capture_output=True, text=True)
                        return result.returncode != 0 or result.stdout.strip().startswith('Z')
                    except ProcessLookupError:
                        return True

                wait_for(child_gone, 'orphan process gone')
            finally:
                if parent.poll() is None:
                    parent.kill(); parent.wait(timeout=5)
                try:
                    os.kill(child_pid, signal.SIGTERM)
                except ProcessLookupError:
                    pass
            # Reconnecting after a permission change must explicitly recheck the
            # scope, even when the ordinary restart checkpoint is still valid.
            command.append('--reconcile')
            start()
            forced = wait_for(lambda: (s if (s := rpc(db, 'status')['status']).get('fullScans', 0) >= 1 else None), 'explicit reconciliation')
            assert 'explicitly requested' in forced['recovery'] and not forced.get('lastError')
            stop()  # Lock is released and persistence is recoverable.
        finally:
            if process and process.poll() is None:
                process.terminate(); process.wait(timeout=15)
        log.flush()

print('PASS: packaged helper, legacy Top K, unlimited browse pages, all four sorts in both directions, glob Unicode, predecessor lease handoff during narrowing/metadata/create/rename/delete, pinned generation during rename, selection identity, cancellation, metadata, offline restart, writer isolation, graceful exit and owner death')
