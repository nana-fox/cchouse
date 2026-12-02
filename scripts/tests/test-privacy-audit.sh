#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
python3 -I - "$ROOT" <<'PY'
import os
from pathlib import Path
import subprocess
import sys
import tempfile

scan = Path(sys.argv[1]) / 'scripts/privacy-audit.sh'
with tempfile.TemporaryDirectory() as directory:
    root = Path(directory)
    env = dict(os.environ, GIT_AUTHOR_NAME='Fixture', GIT_AUTHOR_EMAIL='fixture@example.invalid',
               GIT_COMMITTER_NAME='Fixture', GIT_COMMITTER_EMAIL='fixture@example.invalid')

    def git(*args, data=None):
        return subprocess.check_output(['git', *args], input=data, cwd=root, env=env).strip().decode()

    def commit(message, parent=None):
        args = ['commit-tree', git('write-tree')]
        if parent is not None:
            args += ['-p', parent]
        oid = git(*args, data=message)
        git('update-ref', 'HEAD', oid)
        return oid

    def run(*args):
        return subprocess.run([scan, *args], cwd=root, capture_output=True, text=True)

    git('init', '-q')
    sample = root / 'fixture.txt'
    benign = '192.0.2.42 198.51.100.4 203.0.113.6 8.8.8.8 10.98.0.2\nsocks5://fixture:fixture@192.0.2.5:1080\n'
    sample.write_text(benign)
    git('add', 'fixture.txt')
    assert run('--git-history').returncode == 0

    values = ['/Users/' + 'privacy-audit-fixture/project', 'privacy-audit-fixture' + '@' + 'gmail.com',
              '-----BEGIN ' + 'OPENSSH PRIVATE KEY-----', 'ghp_' + 's' * 24,
              '.'.join(['172', '17', '12', '13']), 'socks5://' + 'fixture:fixture@private-node.example.com:1080',
              'https://example.com/subscription?token=' + 'A9z' * 8]
    sample.write_text('\n'.join(values) + '\n')
    (root / 'untracked.txt').write_text(values[1])
    git('add', 'fixture.txt')
    previous = commit(b'old fixture\n')
    current = run()
    assert current.returncode == 1, current.stderr
    labels = ['personal-home-path', 'personal-gmail', 'private-key', 'credential', 'non-example-ipv4', 'uri-credential', 'uri-credential']
    for line, label in enumerate(labels, 1):
        assert f'worktree:fixture.txt:{line}: {label}' in current.stdout
    assert all(value not in current.stdout + current.stderr for value in values)
    assert 'untracked.txt' not in current.stdout

    sample.write_text(benign)
    git('add', 'fixture.txt')
    commit(b'clean fixture\n', previous)
    assert run().returncode == 0
    audit = run('--git-history')
    assert audit.returncode == 1 and f'git:{previous}:fixture.txt:2: personal-gmail' in audit.stdout
    assert all(value not in audit.stdout + audit.stderr for value in values)
print('privacy-audit: detects each category and historical deletion, reports locations only, and accepts reserved fixtures')
PY
