#!/usr/bin/env python3
"""Independent processes prove persistence, refresh semantics and partial-coverage behavior."""
import json
from pathlib import Path
import subprocess
import tempfile

binary = Path(__file__).resolve().parent.parent / '.build/release/searchbench'
with tempfile.TemporaryDirectory(prefix='searchbench-index-') as temp:
    base = Path(temp)
    root, db = base / 'source', base / 'index'
    root.mkdir()
    (root / 'original.docx').write_text('fixture')
    def run(command, *args, success=True):
        result = subprocess.run([str(binary), command, '--db', str(db), *args],
                                capture_output=True, text=True, timeout=30)
        assert (result.returncode == 0) == success, (result.stdout, result.stderr)
        return result
    run('search', '--query', 'docx', success=False)
    run('index', '--root', str(root))
    manifest = json.loads(run('status', '--json', '--verify').stdout)
    assert manifest['entryCount'] == 1 and manifest['token']['generation'] == 1
    (root / 'later.docx').write_text('later')
    result = run('search', '--query', 'docx')
    assert 'total=1 ' in result.stdout and 'later.docx' not in result.stdout
    assert 'load=' in result.stdout and 'source=disk-snapshot' in result.stderr
    run('index', '--root', str(root))
    assert 'total=2 ' in run('search', '--query', 'docx').stdout
    # An offline/moved root must not trigger an implicit rescan.
    offline = base / 'offline'
    root.rename(offline)
    assert 'total=2 ' in run('search', '--query', 'docx').stdout
    run('status', '--verify')
    run('index', '--root', str(root), success=False)
    assert json.loads(run('status', '--json').stdout)['token']['generation'] == 2
    offline.rename(root)
    run('index', '--root', str(root), '--limit', '1')
    assert 'coverage=partial' in run('search', '--query', 'docx').stdout
    run('search', '--query', 'docx', '--strict', success=False)
    run('index', '--root', str(root), '--limit', '1', '--strict', success=False)
    assert json.loads(run('status', '--json').stdout)['token']['generation'] == 3
    run('index', '--root', str(root))
    current = json.loads(run('status', '--json').stdout)
    segment = db / current['segment']
    data = bytearray(segment.read_bytes()); data[-1] ^= 1; segment.write_bytes(data)
    run('search', '--query', 'docx', success=False)
    run('status', '--verify', success=False)
    run('index', '--root', str(root))
    assert 'total=2 ' in run('search', '--query', 'docx').stdout
print('PASS: persisted queries across processes, offline source, explicit refresh, coverage, failure retention and corruption repair')
