#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
python3 -I - "$ROOT" <<'PY'
import contextlib
import hashlib
import io
import os
from pathlib import Path
import runpy
import shutil
import subprocess
import sys
import tempfile

repo = Path(sys.argv[1])
scan = repo / 'scripts/privacy-audit.sh'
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
    # License text is not a privacy concern: a missing or nonstandard LICENSE must not block.
    (root / 'LICENSE').write_text('Custom terms.\n')
    assert run().returncode == 0
    sample = root / 'fixture.txt'
    ss_scheme = 'ss://'
    backslash = chr(92)
    at = '@'
    benign = (
        '192.0.2.42 198.51.100.4 203.0.113.6 8.8.8.8 1.1.1.1\n'
        '127.1.2.3 10.1.2.3 172.16.0.1 172.31.255.254 192.168.9.9 169.254.9.9\n'
        '198.18.0.1 198.19.255.254 100.64.0.1 100.127.255.254 0.0.0.0 255.255.255.255\n'
        'socks5://fixture:fixture@192.0.2.5:1080\n'
        'socks5://fixture:fixture@example.com:1080\n'
        'socks5://fixture:fixture@a.b.EXAMPLE.com.:1080\n'
        'placeholder="vless://…@node.example.com:443?security=reality"\n'
        'placeholder="socks5://…:…@gateway.demo.dev:1080"\n'
        f'return shadowsocks("{ss_scheme}{backslash}(userinfo){at}{backslash}(whole[whole.index(after: at)...])")\n'
        'let url = format!("ss://{safe}@{endpoint}{}", suffix);\n'
        '/Users/you /Users/alice /Users/example noreply@github.com contact@example.com\n'
        'systemctl enable getty@tty1.service serial-getty@hvc0.service\n'
    )
    sample.write_text(benign)
    git('add', 'fixture.txt')
    assert run('--git-history').returncode == 0

    values = ['/Users/' + 'privacy-audit-fixture/project', 'privacy-audit-fixture' + '@' + 'outlook.com',
              '-----BEGIN ' + 'OPENSSH PRIVATE KEY-----', 'ghp_' + 's' * 24,
              '.'.join(['172', '32', '12', '13']) + '.', f'socks5://fixture:fixture{at}node.example.com.demo.dev:1080',
              'https://example.com/subscription?token=' + 'A9z' * 8]
    sample.write_text('\n'.join(values) + '\n')
    (root / 'untracked.txt').write_text(values[1])
    (root / '.gitignore').write_text('ignored.txt\nlogs/\n')
    (root / 'ignored.txt').write_text(values[0])
    (root / 'logs').mkdir()
    (root / 'logs/session.log').write_text(values[1])
    for dirname in ('.git', '.runtime', 'app/.build', 'rust/target'):
        skip = root / dirname
        skip.mkdir(parents=True, exist_ok=True)
        (skip / 'excluded.txt').write_text(values[1])
    git('add', 'fixture.txt')
    previous = commit(b'old fixture\n')
    current = run()
    assert current.returncode == 1, current.stderr
    labels = ['personal-home-path', 'personal-email', 'private-key', 'credential', 'non-example-ipv4', 'uri-credential', 'uri-credential']
    for line, label in enumerate(labels, 1):
        assert f'worktree:fixture.txt:{line}: {label}' in current.stdout
    assert all(value not in current.stdout + current.stderr for value in values)
    # New untracked files are still scanned; .gitignore'd local logs and notes are not.
    assert 'worktree:untracked.txt:1: personal-email' in current.stdout
    assert 'ignored.txt' not in current.stdout
    assert 'session.log' not in current.stdout
    assert 'excluded.txt' not in current.stdout

    (root / 'untracked.txt').unlink()
    sample.write_text(benign)
    git('add', 'fixture.txt')
    commit(b'clean fixture\n', previous)
    assert run().returncode == 0  # ignored.txt and logs/ still hold findings
    audit = run('--git-history')
    assert audit.returncode == 1 and f'git:{previous}:fixture.txt:2: personal-email' in audit.stdout
    assert all(value not in audit.stdout + audit.stderr for value in values)

    # A cached path whose ancestor became a symlink must fail closed without following it out of the worktree.
    nested = root / 'nested'
    nested.mkdir()
    (nested / 'inner.txt').write_text('benign\n')
    git('add', 'nested/inner.txt')
    commit(b'nested fixture\n', git('rev-parse', 'HEAD'))
    with tempfile.TemporaryDirectory() as outside:
        (Path(outside) / 'inner.txt').write_text(values[1])
        (nested / 'inner.txt').unlink()
        nested.rmdir()
        nested.symlink_to(outside, target_is_directory=True)
        result = run()
        assert result.returncode == 1, (result.stdout, result.stderr)
        assert 'worktree:nested/inner.txt:1: symlink-parent-dir' in result.stdout, result.stdout
        assert values[1] not in result.stdout + result.stderr
    nested.unlink()
    nested.write_text('benign\n')
    result = run()
    assert result.returncode == 0, (result.stdout, result.stderr)
    nested.unlink()
    nested.mkdir()
    (nested / 'inner.txt').write_text('benign\n')

    private_uri = f'socks5://literal:literal{at}gateway.demo.dev:1080'
    sample.write_text('\n'.join([
        f'vless://literal{at}node.demo.dev:443#…',
        f'socks5://…:literal{at}gateway.demo.dev:1080',
        f'socks5://literal:literal{at}…:1080',
        private_uri + '?name={a}',
        f'vless://literal{at}[broken:443',
        'https://front.example.com/subscription?token=' + 'A9z' * 8,
        'socks5://…:…@' + values[4].rstrip('.') + ':1080',
        'socks5://' + 'ghp_' + 's' * 24 + '@example.com:1080',
    ]) + '\n')
    result = run()
    assert result.returncode == 1, result.stderr
    for line in range(1, 7):
        assert f'worktree:fixture.txt:{line}: uri-credential' in result.stdout, result.stdout
    assert 'worktree:fixture.txt:7: non-example-ipv4' in result.stdout
    assert 'worktree:fixture.txt:7: uri-credential' not in result.stdout
    assert 'worktree:fixture.txt:8: credential' in result.stdout

    scanner = runpy.run_path(str(scan.with_suffix('.py')))
    scan_globals = scanner['hits'].__globals__
    fixture_path = b'app/Tests/BoundaryTests.swift'
    def digest(line):
        return hashlib.sha256(line).hexdigest()

    public_ip = values[4].rstrip('.').encode()
    fixture = b'assert("' + public_ip + b'")'
    email = values[1].encode()
    path = values[0].encode()
    private_uri = private_uri.encode()
    scan_globals['APPROVED_FIXTURES'] = {fixture_path: {
        digest(fixture): 'non-example-ipv4',
        digest(email): 'personal-email',  # forbidden even if registered
        digest(path): 'personal-home-path',  # forbidden even if registered
        digest(fixture + b' ' + private_uri): 'non-example-ipv4',
    }}
    hits = scanner['hits']
    assert list(hits([fixture + b'\r\n'], fixture_path)) == []
    assert (1, 'non-example-ipv4') in hits([fixture], b'docs/BoundaryTests.swift')
    assert (1, 'non-example-ipv4') in hits([fixture])  # symlink targets and metadata
    # Approval follows the line content, not its number: moved lines stay approved.
    assert list(hits([b'', b'// moved', fixture], fixture_path)) == []
    assert (1, 'non-example-ipv4') in hits([fixture + b' ' + public_ip], fixture_path)
    # Inline markers cannot self-exempt: any edit to the reviewed line voids its approval.
    assert (1, 'non-example-ipv4') in hits([fixture + b' // privacy-audit:allow-fixture'], fixture_path)
    assert (1, 'non-example-ipv4') in hits([b'assert("' + public_ip + b'") // privacy-audit:ignore'], fixture_path)
    findings = list(hits([fixture, email, path, fixture + b' ' + private_uri], fixture_path))
    assert (2, 'personal-email') in findings
    assert (3, 'personal-home-path') in findings
    assert (4, 'uri-credential') in findings
    assert all(kind != 'non-example-ipv4' for _, kind in findings)

    sample.write_text(benign)
    test_source = root / os.fsdecode(fixture_path)
    doc_source = root / 'docs/BoundaryTests.swift'
    for source in (test_source, doc_source):
        source.parent.mkdir(parents=True, exist_ok=True)
        source.write_bytes(fixture + b'\n')
    git('add', os.fsdecode(fixture_path), 'docs/BoundaryTests.swift')
    shared_blob_commit = commit(b'one blob in two locations\n', git('rev-parse', 'HEAD'))
    findings_output = io.StringIO()
    with contextlib.redirect_stdout(findings_output):
        assert scanner['scan_worktree'](root) == 1
        assert scanner['scan_history'](root) > 0
    locations = findings_output.getvalue()
    assert 'worktree:docs/BoundaryTests.swift:1: non-example-ipv4' in locations
    assert f'git:{shared_blob_commit}:docs/BoundaryTests.swift:1: non-example-ipv4' in locations
    assert 'app/Tests/BoundaryTests.swift:1: non-example-ipv4' not in locations
    # The DMG staging tree contains the same guest resources, including non-executable ELF files.
    app = root / 'payload/cchouse.app'
    guest = app / 'Contents/Resources/guest'
    guest.mkdir(parents=True)
    scheme = guest / 'cch-set-color-scheme'
    shutil.copy(repo / 'guest-image/cchbin' / scheme.name, scheme)
    scheme.chmod(0o755)
    result = run('--bundle', app)
    assert result.returncode == 0, (result.stdout, result.stderr)

    original = scheme.read_bytes()
    socket = b'/tmp/.X11-unix/X0'
    statement, = [line for line in original.splitlines() if socket in line]
    for replacement, expected in (
        (statement.replace(socket, socket + b'1'), {'build-machine-path'}),
        (statement + b' # /tmp/build/source', {'build-machine-path'}),
        (statement + b'\t# changed', {'build-machine-path'}),
        (statement + b' # ' + values[3].encode(), {'build-machine-path', 'credential'}),
        (statement + b'\n# ' + values[0].encode(), {'personal-home-path'}),
    ):
        scheme.write_bytes(original.replace(statement, replacement))
        result = run('--bundle', app)
        assert result.returncode == 1, (result.stdout, result.stderr)
        assert {line.rsplit(': ', 1)[1] for line in result.stdout.splitlines()} == expected, result.stdout
    scheme.write_bytes(original)
    other = guest / 'other'
    scheme.rename(other)
    result = run('--bundle', app)
    assert result.returncode == 1 and 'build-machine-path' in result.stdout, result
    other.unlink()

    elf = guest / 'cch-guestd'
    build_paths = [values[0].encode(), b'/home/' + b'build-user/project',
                   b'/build/' + b'.cargo/registry/src/dependency/lib.rs',
                   b'/tmp/' + b'private-build/source.rs', b'/private/var/folders/' + b'xy/temp/source.rs']
    for build_path in build_paths:
        elf.write_bytes(b'\x7fELF\0' + build_path + b'\0')
        result = run('--bundle', app)
        assert result.returncode == 1, (result.stdout, result.stderr)
        assert 'bundle strings:Contents/Resources/guest/cch-guestd:' in result.stdout
        assert build_path.decode() not in result.stdout + result.stderr
    elf.write_bytes(b'\x7fELF\0/src/cch-guestd/src/lib.rs\0/deps/dependency/lib.rs\0')
    assert run('--bundle', app).returncode == 0
    custom_home = '/Volumes/' + 'fixture-home'
    elf.write_bytes(b'\x7fELF\0' + os.fsencode(custom_home) + b'/source.rs\0')
    result = subprocess.run([scan, '--bundle', app], env=dict(env, HOME=custom_home), capture_output=True, text=True)
    assert result.returncode == 1 and 'build-machine-path' in result.stdout, result
    assert custom_home not in result.stdout + result.stderr

    # Unquoted secret assignments, public IPv6 literals, UTF-16 & binary plist decoding,
    # commit-range --git-history, and optional external extra patterns file.
    git('rm', '-q', os.fsdecode(fixture_path), 'docs/BoundaryTests.swift')
    commit(b'remove boundary fixtures\n', git('rev-parse', 'HEAD'))
    unquoted_key = 'API' + '_KEY=' + 'RealUnquotedSecret99'
    unquoted_pw = 'pass' + 'word: ' + 'hunter2-real-secret'
    pub6_full = ':'.join(['2606', '2800', '220', '1', '248', '1893', '25c8', '1946'])
    pub6_short = ':'.join(['2400', 'cb00', '2048', '1', '', 'c629', 'd7a2'])
    pub6_compact = ':'.join(['2001', '', '1'])
    pub6_mapped = '::ffff:' + values[4].rstrip('.')
    sample.write_text(
        unquoted_key + '\n'
        + unquoted_pw + '\n'
        + 'let secret = inspected.fixedNodeSecret\n'
        + 'let secret: exportedSecret\n'
        + 'client_secret = placeholder_secret_value\n'
        + 'pub6 = ' + pub6_full + '\n'
        + 'short6 = ' + pub6_short + '\n'
        + 'compact6 = ' + pub6_compact + '\n'
        + 'mapped6 = ' + pub6_mapped + '\n'
        + 'doc6 = 2001:db8::8a2e:370:7334 3fff::1 fe80::1 fd00::1 ::1 2606:4700:4700::1111 2001:4860:4860::8888 ::ffff:198.51.100.1\n'
    )
    result = run()
    assert result.returncode == 1, (result.stdout, result.stderr)
    assert 'worktree:fixture.txt:1: credential' in result.stdout, result.stdout
    assert 'worktree:fixture.txt:2: credential' in result.stdout, result.stdout
    assert 'worktree:fixture.txt:3:' not in result.stdout, result.stdout
    assert 'worktree:fixture.txt:4:' not in result.stdout, result.stdout
    assert 'worktree:fixture.txt:5:' not in result.stdout, result.stdout
    assert 'worktree:fixture.txt:6: non-example-ipv6' in result.stdout, result.stdout
    assert 'worktree:fixture.txt:7: non-example-ipv6' in result.stdout, result.stdout
    assert 'worktree:fixture.txt:8: non-example-ipv6' in result.stdout, result.stdout
    assert 'worktree:fixture.txt:9: non-example-ipv6' in result.stdout, result.stdout
    assert 'worktree:fixture.txt:10:' not in result.stdout, result.stdout
    assert 'RealUnquotedSecret99' not in result.stdout + result.stderr
    assert pub6_full not in result.stdout + result.stderr

    # UTF-16 (with BOM and BOM-less) and binary plist files in worktree must be decoded, not skipped on NUL bytes.
    import plistlib
    sample.write_text(benign)
    utf16_bom = root / 'utf16-bom.strings'
    utf16_bom.write_bytes(('"contact" = "' + values[1] + '";\n').encode('utf-16'))
    utf16_nobom = root / 'utf16-nobom.txt'
    utf16_nobom.write_bytes(('API' + '_KEY=' + 'UnquotedUtf16Secret99\n').encode('utf-16-le'))
    bplist = root / 'sample.plist'
    bplist.write_bytes(plistlib.dumps({'owner_email': values[1], 'nested': {'api_' + 'key': 'BinaryPlistSecret99'}}, fmt=plistlib.FMT_BINARY))
    result = run()
    assert result.returncode == 1, (result.stdout, result.stderr)
    assert 'worktree:utf16-bom.strings:1: personal-email' in result.stdout, result.stdout
    assert 'worktree:utf16-nobom.txt:1: credential' in result.stdout, result.stdout
    assert 'worktree:sample.plist:' in result.stdout and 'personal-email' in result.stdout and 'credential' in result.stdout, result.stdout
    assert values[1] not in result.stdout + result.stderr
    assert 'BinaryPlistSecret99' not in result.stdout + result.stderr
    utf16_bom.unlink()
    utf16_nobom.unlink()
    bplist.unlink()
    assert run().returncode == 0

    # Commit-range --git-history catches secrets introduced and later removed within a range,
    # while allowing GitHub privacy noreply addresses in commit metadata.
    range_base = git('rev-parse', 'HEAD')
    sample.write_text('API' + '_KEY=' + 'TransientRangeSecret99\n')
    git('add', 'fixture.txt')
    gh_noreply = '12345+fixture' + at + 'users.noreply.github.com'
    bot_noreply = 'noreply' + at + 'anthropic.com'
    gh_env = dict(env, GIT_AUTHOR_EMAIL=gh_noreply, GIT_COMMITTER_EMAIL='noreply' + at + 'github.com')
    tree1 = subprocess.check_output(['git', 'write-tree'], cwd=root, env=gh_env).strip().decode()
    mid = subprocess.check_output(['git', 'commit-tree', tree1, '-p', range_base],
                                  input=('add secret\n\nCo-authored-by: Bot <' + bot_noreply + '>\n').encode(),
                                  cwd=root, env=gh_env).strip().decode()
    git('update-ref', 'HEAD', mid)
    sample.write_text(benign)
    git('add', 'fixture.txt')
    tree2 = subprocess.check_output(['git', 'write-tree'], cwd=root, env=gh_env).strip().decode()
    range_head = subprocess.check_output(['git', 'commit-tree', tree2, '-p', mid],
                                         input=b'remove secret\n', cwd=root, env=gh_env).strip().decode()
    git('update-ref', 'HEAD', range_head)
    assert run().returncode == 0
    ranged = run('--git-history', f'{range_base}..{range_head}')
    assert ranged.returncode == 1, (ranged.stdout, ranged.stderr)
    assert f'git:{mid}:fixture.txt:1: credential' in ranged.stdout, ranged.stdout
    assert 'personal-email' not in ranged.stdout, ranged.stdout
    # Clean single commit with GitHub noreply email passes ranged history audit.
    clean_ranged = run('--git-history', f'{mid}..{range_head}')
    assert clean_ranged.returncode == 0, (clean_ranged.stdout, clean_ranged.stderr)
    # Invalid flag-like range fails closed.
    bad_ranged = run('--git-history', '--all')
    assert bad_ranged.returncode == 2, (bad_ranged.stdout, bad_ranged.stderr)

    # Optional external custom patterns file via CCH_PRIVACY_EXTRA_PATTERNS_FILE.
    patterns_file = root / 'extra-patterns.txt'
    patterns_file.write_text('# comment line\n\nsecret-codename-alpha\nre:internal[-_]project[-_]\\d+\n')
    (root / '.gitignore').write_text('ignored.txt\nlogs/\nextra-patterns.txt\n')
    sample.write_text('mentions SECRET-CODENAME-ALPHA\nmentions internal_project_42\n')
    extra_res = subprocess.run([scan], cwd=root, env=dict(env, CCH_PRIVACY_EXTRA_PATTERNS_FILE=str(patterns_file)),
                               capture_output=True, text=True)
    assert extra_res.returncode == 1, (extra_res.stdout, extra_res.stderr)
    assert 'worktree:fixture.txt:1: custom-pattern' in extra_res.stdout, extra_res.stdout
    assert 'worktree:fixture.txt:2: custom-pattern' in extra_res.stdout, extra_res.stdout
    assert 'SECRET-CODENAME-ALPHA' not in extra_res.stdout + extra_res.stderr
    assert 'internal_project_42' not in extra_res.stdout + extra_res.stderr
    missing_res = subprocess.run([scan], cwd=root, env=dict(env, CCH_PRIVACY_EXTRA_PATTERNS_FILE=str(root / 'missing.txt')),
                                 capture_output=True, text=True)
    assert missing_res.returncode == 2, (missing_res.stdout, missing_res.stderr)
    sample.write_text(benign)
print('privacy-audit: URI placeholders, content-pinned fixture exceptions, git-visible worktree scope, history, guest X11 and ELF passed')
PY
