#!/usr/bin/env python3
"""Owned fixture only: packaged agent survives launcher/GUI exit and updates offline.

No SMAppService registration, login item, preference or real user index is changed.
The optional native GUI binary replaces only main.swift and injects the connector.
The quit-all menu test substitutes only unregister with stopping the verified
fixture helper; no real login item is touched.
This verifies engine/client separation, not system login/approval or FDA inheritance.
"""
import argparse
import json
import os
from pathlib import Path
import shutil
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import time
import uuid

p = argparse.ArgumentParser(description=__doc__)
p.add_argument('--app', default='dist/AnyFile.app')
p.add_argument('--gui-probe')
p.add_argument('--quit-on-main-dispatch', action='store_true')
p.add_argument('--verify-quit-and-stop-menu', action='store_true')
p.add_argument('--output', required=True)
a = p.parse_args()
app = Path(a.app).resolve(strict=True)
helper = app / 'Contents/Library/LoginItems/AnyFileIndexer.app/Contents/MacOS/AnyFileIndexer'
output = Path(a.output).resolve()
assert not output.exists()
output.mkdir(parents=True)
record = dict(complete=False, app=str(app), scope=__doc__, observations=[])
agent_pid = None


def rpc(db, operation='status', **values):
    request = dict(version=1, operation=operation, top=50, workers=2, chunkSize=65536, strict=False)
    request.update(values)
    data = json.dumps(request).encode()
    with socket.socket(socket.AF_UNIX) as connection:
        connection.settimeout(5)
        connection.connect(str(db / 'service.sock'))
        connection.sendall(struct.pack('!I', len(data)) + data)

        def read(count):
            result = b''
            while len(result) < count:
                part = connection.recv(count - len(result))
                assert part, 'IPC EOF'
                result += part
            return result

        response = json.loads(read(struct.unpack('!I', read(4))[0]))
        assert 'error' not in response, response
        return response


def wait_for(predicate, label, timeout=20):
    deadline = time.monotonic() + timeout
    last = None
    while time.monotonic() < deadline:
        try:
            last = predicate()
            if last:
                return last
        except (OSError, ValueError, AssertionError) as error:
            last = repr(error)
        time.sleep(.05)
    raise AssertionError(f'{label}: {last}')


with tempfile.TemporaryDirectory(prefix='anyfile-background-', dir='/private/tmp') as temporary:
    base = Path(temporary).resolve()
    root, db = base / 'files', base / 'index'
    root.mkdir(); db.mkdir(mode=0o700)
    (root / 'original.txt').write_text('original')
    # Exercise the real launchd argument/configuration path, including finding
    # the containing app from its separately signed nested helper bundle.
    fixture_app = base / 'AnyFile.app'
    shutil.copytree(app, fixture_app, symlinks=True)
    fixture_helper = fixture_app / helper.relative_to(app)
    initial_configuration = dict(version=1, generation=str(uuid.uuid4()), root=str(root),
        directory=str(db), limit=20_000_000,
        build=subprocess.check_output(['/usr/libexec/PlistBuddy', '-c', 'Print :CFBundleVersion',
                                       str(fixture_app / 'Contents/Info.plist')], text=True).strip())
    config_folder = base / 'AnyFileIndex'
    config_folder.mkdir(mode=0o700)
    config_file = config_folder / 'background-service.json'
    config_file.write_text(json.dumps(initial_configuration)); config_file.chmod(0o600)
    log_path = output / 'agent.log'
    try:
        command = [str(fixture_helper), '--background-agent']
        # The real immediate parent exits before any client connects. The test
        # never adopts the agent as a child and never registers a persistent job.
        launcher = """import json,subprocess,sys
with open(sys.argv[1], 'wb') as log:
    child = subprocess.Popen(json.loads(sys.argv[2]), stdout=log, stderr=log, start_new_session=True)
    print(child.pid, flush=True)
"""
        result = subprocess.run([sys.executable, '-c', launcher, str(log_path), json.dumps(command)],
                                capture_output=True, text=True, timeout=10)
        assert result.returncode == 0, result.stderr
        agent_pid = int(result.stdout.strip())
        # A provisional empty manifest can be searchable before initial scan
        # completion. Establish the baseline after that first scan, otherwise
        # its eventual completion looks like a GUI-induced rebuild.
        first = wait_for(lambda: (s if (s := rpc(db)).get('status', {}).get('manifest')
            and s['status'].get('fullScans', 0) >= 1
            and not s['status'].get('reconciling', False) else None), 'initial scan complete')
        identity = first['service']
        assert identity['pid'] == agent_pid and identity['mode'] == 'background'
        assert uuid.UUID(identity['generation']) == uuid.UUID(initial_configuration['generation'])
        assert identity['build'] == initial_configuration['build']
        scans = first['status']['fullScans']
        token = first['status']['manifest']['token']
        configuration = dict(version=1, generation=identity['generation'], root=str(root), directory=str(db),
                             limit=20_000_000, build=identity['build'])
        record.update(agentPID=agent_pid, initialFullScans=scans, initialToken=token)

        def gui(query, expected, close_window, stop_all=False):
            if not a.gui_probe:
                return
            number = len(record['observations'])
            report = base / f'gui-{number}.json'
            config_path = base / f'input-{number}.json'
            config_path.write_text(json.dumps(dict(configuration=configuration, query=query, expected=expected,
                output=str(report), closeWindow=close_window, expires=time.time()+25,
                quitOnMainDispatch=a.quit_on_main_dispatch, quitAndStopIndexing=stop_all, agentPID=agent_pid)))
            env = dict(os.environ, ANYFILE_BACKGROUND_GUI_PROBE=str(config_path))
            with (output / f'gui-{number}.log').open('w') as log:
                process = subprocess.run([str(Path(a.gui_probe).resolve())], env=env, stdout=log, stderr=log, timeout=35)
            assert process.returncode == 0
            observation = json.loads(report.read_text())
            assert observation['complete'], observation
            assert 'Keep Indexing in Background' not in observation['applicationMenu'], observation
            if a.quit_on_main_dispatch or stop_all:
                assert 0 <= observation['quitToWillTerminateMs'] < 3000, observation
            shutil.copy2(report, output / report.name)
            if report.with_suffix('.png').exists():
                shutil.copy2(report.with_suffix('.png'), output / report.with_suffix('.png').name)
            record['observations'].append(observation)
            if stop_all:
                wait_for(lambda: not (db / 'service.sock').exists(), 'quit-all stopped the test helper')
            else:
                assert rpc(db)['service'] == identity, 'closing/quitting GUI must preserve the same agent'

        gui('abc123', 0, True)
        folder = root / 'abc123'
        began = time.monotonic(); folder.mkdir()
        created = wait_for(lambda: (r if (r := rpc(db, 'search', query='abc123')).get('total') == 1 else None), 'create while GUI absent')
        record['createToSearchMs'] = (time.monotonic() - began) * 1000
        original_id = created['hits'][0]['identity']
        gui('abc123', 1, False)
        renamed = root / 'xyz987'; folder.rename(renamed)
        wait_for(lambda: rpc(db, 'search', query='abc123').get('total') == 0 and
                 rpc(db, 'search', query='xyz987').get('total') == 1, 'rename while GUI absent')
        assert rpc(db, 'search', query='xyz987')['hits'][0]['identity'] == original_id
        renamed.rename(folder)
        wait_for(lambda: rpc(db, 'search', query='abc123').get('total') == 1, 'rename back')
        began = time.monotonic(); folder.rmdir()
        wait_for(lambda: rpc(db, 'search', query='abc123').get('total') == 0, 'delete while GUI absent')
        record['deleteToSearchMs'] = (time.monotonic() - began) * 1000
        gui('abc123', 0, True)
        final = rpc(db)
        assert final['service'] == identity
        assert final['status']['fullScans'] == scans, 'GUI reopen must not rebuild the index'
        assert final['status']['identitySession'] == first['status']['identitySession']
        duplicate = subprocess.run(command, capture_output=True, timeout=10)
        assert duplicate.returncode != 0, 'a duplicate writer must fail'
        assert rpc(db)['service'] == identity
        rpc(db, 'reconcile')
        manual = wait_for(lambda: (s if (s := rpc(db)['status'])['fullScans'] == scans + 1 else None),
                          'explicit reconnect reconciliation')
        record.update(complete=True, finalFullScans=final['status']['fullScans'], finalToken=final['status']['manifest']['token'],
                      fullScansAfterExplicitReconcile=manual['fullScans'],
                      checks=['nested helper finds host app and saved configuration', 'launcher exit survives', 'create/rename/delete without GUI', 'stable rename identity',
                              'same PID and generation across clients', 'no GUI-triggered full scan', 'duplicate writer isolation',
                              'explicit reconciliation over IPC'])
        if a.gui_probe:
            record['checks'] += ['real AppKit close window', 'real AppKit quit', 'reopen displays current results']
        if a.verify_quit_and_stop_menu:
            assert a.gui_probe, 'menu verification requires the native GUI probe'
            gui('abc123', 0, False, stop_all=True)
            record['checks'] += ['actual Quit AnyFile and Stop Indexing menu selector; fixture stop replaces only SMAppService unregister']
    except BaseException as error:
        record['error'] = repr(error)
        raise
    finally:
        if agent_pid is not None:
            # Stop only the fixture PID returned by our launcher. Nothing was
            # registered with launchd, so this cannot restart on its own.
            try:
                os.kill(agent_pid, signal.SIGTERM)
                wait_for(lambda: not (db / 'service.sock').exists(), 'agent graceful shutdown', timeout=15)
                record['socketRemovedOnStop'] = True
            except ProcessLookupError:
                record['alreadyStopped'] = True
                record['socketRemovedOnStop'] = not (db / 'service.sock').exists()
            except BaseException:
                try:
                    os.kill(agent_pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
                record['forcedFixtureCleanup'] = True
                record['complete'] = False
        (output / 'validation.json').write_text(json.dumps(record, indent=2, ensure_ascii=False)+'\n')
print(json.dumps(record, ensure_ascii=False))
