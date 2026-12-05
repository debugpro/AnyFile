#!/usr/bin/env python3
"""Exercise release CLI coverage reporting with real filesystem permission failures."""
import os
from pathlib import Path
import subprocess
import tempfile

binary = Path(__file__).resolve().parent.parent / '.build/release/searchbench'
assert os.geteuid() != 0, 'Run without sudo so permission failures are exercised'
with tempfile.TemporaryDirectory(prefix='searchbench-permissions-') as temp:
    root = Path(temp)
    blocked = root / 'blocked'
    blocked.mkdir()
    (blocked / 'hidden.docx').touch()
    (root / 'visible.docx').touch()
    blocked.chmod(0)
    def run(command, *options):
        return subprocess.run([str(binary), command, '--root', str(root), '--query', 'docx', *options],
                              capture_output=True, text=True, timeout=30)
    try:
        result = run('search')
        assert result.returncode == 0, result.stderr
        assert 'visible.docx' in result.stdout and 'hidden.docx' not in result.stdout, result.stdout
        assert 'total=1 ' in result.stdout and 'coverage=partial' in result.stdout, result.stdout
        assert 'skipped ' in result.stderr and 'blocked' in result.stderr, result.stderr
        for command, options in [('search', ['--strict']), ('verify', []), ('bench', ['--runs', '1'])]:
            result = run(command, *options)
            assert result.returncode != 0 and 'error:' in result.stderr, (command, result)
        blocked.chmod(0o700)
        result = run('search', '--limit', '1')
        assert result.returncode == 0 and 'coverage=partial' in result.stdout, result
        assert '--limit reached' in result.stderr, result.stderr
        result = run('search')
        assert result.returncode == 0 and 'total=2 ' in result.stdout, result
        assert 'coverage=no-reported-errors' in result.stdout, result.stdout
    finally:
        blocked.chmod(0o700)
print('PASS: CLI skips unreadable children, reports partial coverage and limits, and preserves strict validation')
