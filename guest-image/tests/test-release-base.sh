#!/usr/bin/env bash
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
export CCHOUSE_HOME=''
python3 -I -B - "$ROOT" <<'PY'
import hashlib
import io
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tarfile
import tempfile

root = Path(sys.argv[1])
with tempfile.TemporaryDirectory() as directory:
    temp = Path(directory)
    base = temp / 'base'
    base.mkdir()
    raw = base / 'debian13-arm64.raw'
    efi = base / 'debian13-arm64.efi'
    with raw.open('wb') as stream:
        stream.seek(24 * 1024 * 1024)
        stream.write(b'a sparse member')
    efi.write_bytes(b'EFI data')
    digest = lambda path: hashlib.sha256(path.read_bytes()).hexdigest()
    manifest = {
        'version': 'v0.1.0-beta',
        'disk': {'file': raw.name, 'size_bytes': raw.stat().st_size, 'sha256': digest(raw)},
        'efi': {'file': efi.name, 'sha256': digest(efi)},
        'release_policy': {'host_ssh_keys_included': False, 'claude_code_baked': False},
    }
    manifest_path = base / 'manifest.json'
    manifest_path.write_text(json.dumps(manifest))
    release = temp / 'release'
    release.mkdir()
    sums = release / 'SHA256SUMS'
    existing_dmg = f"{'b' * 64}  cchouse-v0.1.0-beta-arm64.dmg\n".encode()
    sums.write_bytes(existing_dmg)
    export = [root / 'guest-image/export-release.sh', '--base', base, '--out', release]
    subprocess.run(export, check=True, capture_output=True)
    bundle = release / 'cchouse-base-v0.1.0-beta-arm64.tar.zst'
    prior = sums.read_bytes()
    assert prior == existing_dmg + f'{digest(bundle)}  {bundle.name}\n'.encode()
    tar_bytes = subprocess.check_output(['zstd', '-qdc', bundle])
    with tarfile.open(fileobj=io.BytesIO(tar_bytes)) as archive:
        assert archive.getmember(raw.name).sparse
        assert all(m.uid == m.gid == 0 and m.uname in ('', 'root') and m.gname in ('', 'root') for m in archive)
    dest = temp / 'installed'
    dest.mkdir()  # App creates an empty base at startup.
    unpack = [root / 'scripts/base-unpack.sh', bundle, '--out', dest]
    subprocess.run(unpack, check=True, capture_output=True)
    assert {item.name for item in dest.iterdir()} == {raw.name, efi.name, manifest_path.name}
    assert digest(raw) == digest(dest / raw.name)
    assert (dest / raw.name).stat().st_blocks * 512 < raw.stat().st_size // 8
    assert efi.read_bytes() == (dest / efi.name).read_bytes()
    assert subprocess.run(unpack, capture_output=True).returncode != 0
    assert digest(raw) == digest(dest / raw.name)

    sums.write_text(f"{'0' * 64}  {bundle.name}\n")
    rejected = temp / 'checksum-failed'
    fake_tools = temp / 'fake-tools'
    fake_tools.mkdir()
    decoder = fake_tools / 'zstd'
    decoder.write_text('#!/bin/sh\n: > "$TEST_DECODED"\nexit 99\n')
    decoder.chmod(0o700)
    decoder_started = temp / 'unexpected-decoder'
    verify_env = dict(os.environ, PATH=f'{fake_tools}:{os.environ["PATH"]}', TEST_DECODED=str(decoder_started))
    assert subprocess.run(unpack[:-1] + [rejected], env=verify_env, capture_output=True).returncode != 0
    assert not decoder_started.exists()
    assert not rejected.exists()
    data_home = temp / 'default-data-home'
    install_env = dict(os.environ, CCHOUSE_HOME=str(data_home))
    default_unpack = [unpack[0], bundle]
    assert subprocess.run(default_unpack, env=install_env, capture_output=True).returncode != 0
    assert not data_home.exists()
    sums.write_bytes(prior)
    subprocess.run(default_unpack, env=install_env, check=True, capture_output=True)
    assert (data_home / 'layout-version').read_text() == '1\n'
    assert digest(data_home / 'base' / raw.name) == digest(raw)
    migrated_home = temp / 'migrated-home'
    migrated_home.mkdir()
    marker = migrated_home / 'layout-version'
    marker.write_text('2\n')
    subprocess.run(default_unpack, env=dict(install_env, CCHOUSE_HOME=str(migrated_home)), check=True, capture_output=True)
    assert marker.read_text() == '2\n'
    assert digest(migrated_home / 'base' / raw.name) == digest(raw)

    # A writer changing the input in place after verification cannot affect zstd's input.
    changing = temp / 'changing-input'
    changing.mkdir()
    opened = changing / bundle.name
    shutil.copyfile(bundle, opened)
    (changing / 'SHA256SUMS').write_bytes(prior)
    decoder.write_text('#!/bin/sh\nprintf tampered > "$TEST_ARCHIVE"\nexec "$TEST_REAL_ZSTD" "$@"\n')
    snapshot_env = dict(verify_env, TEST_ARCHIVE=str(opened), TEST_REAL_ZSTD=shutil.which('zstd'))
    snapshot_dest = temp / 'verified-snapshot'
    subprocess.run([unpack[0], opened, '--out', snapshot_dest], env=snapshot_env, check=True, capture_output=True)
    assert opened.read_bytes() == b'tampered'
    assert digest(snapshot_dest / raw.name) == digest(raw)

    # Even with a valid outer checksum, an archive may only contain plain base members.
    for kind in ['traversal', 'symlink', 'duplicate', 'changed-efi']:
        wire = io.BytesIO()
        with tarfile.open(fileobj=wire, mode='w') as archive:
            archive.add(manifest_path, arcname='manifest.json')
            if kind == 'traversal':
                archive.add(efi, arcname='../outside')
            elif kind == 'symlink':
                member = tarfile.TarInfo(efi.name)
                member.type = tarfile.SYMTYPE
                member.linkname = '../outside'
                archive.addfile(member)
            elif kind == 'duplicate':
                archive.add(manifest_path, arcname='manifest.json')
            else:
                archive.add(raw, arcname=raw.name)
                archive.add(manifest_path, arcname=efi.name)
        bad_dir = temp / f'bad-{kind}'
        bad_dir.mkdir()
        bad = bad_dir / bundle.name
        subprocess.run(['zstd', '-qo', str(bad)], input=wire.getvalue(), check=True)
        (bad_dir / 'SHA256SUMS').write_text(f'{digest(bad)}  {bad.name}\n')
        assert subprocess.run([unpack[0], bad, '--out', rejected], capture_output=True).returncode != 0
        assert not rejected.exists() and not (temp / 'outside').exists()
    assert not list(temp.glob('.cch-base-unpack.*'))

    # A sparse archive with a huge logical disk is rejected before that disk exists.
    oversized = dict(manifest, disk=dict(manifest['disk'], size_bytes=16 * 1024**3 + 1))
    wire = io.BytesIO()
    with tarfile.open(fileobj=wire, mode='w') as archive:
        metadata = json.dumps(oversized).encode()
        member = tarfile.TarInfo('manifest.json')
        member.size = len(metadata)
        archive.addfile(member, io.BytesIO(metadata))
    huge = temp / 'logical-bomb.tar.zst'
    subprocess.run(['zstd', '-qo', str(huge)], input=wire.getvalue(), check=True)
    huge_sums = temp / 'huge.sha256'
    huge_sums.write_text(f'{digest(huge)}  {huge.name}\n')
    result = subprocess.run([unpack[0], huge, '--sha256', huge_sums, '--out', rejected], capture_output=True)
    assert result.returncode != 0 and b'16 GiB unpack limit' in result.stderr
    assert not rejected.exists()

    oversized_header = tarfile.TarInfo('PaxHeader')
    oversized_header.type = tarfile.XHDTYPE
    oversized_header.size = 1024**3
    subprocess.run(['zstd', '-qfo', str(huge)], input=oversized_header.tobuf(), check=True)
    huge_sums.write_text(f'{digest(huge)}  {huge.name}\n')
    result = subprocess.run([unpack[0], huge, '--sha256', huge_sums, '--out', rejected], capture_output=True)
    assert result.returncode != 0 and b'tar metadata exceeds' in result.stderr
    assert not rejected.exists()

    # The stream ceiling also covers frames after a valid tar end marker. Shrink
    # only the ceiling in the child so this regression does not inflate 16 GiB.
    tail_frame = subprocess.check_output(['zstd', '-qc'], input=bytes(1024 * 1024))
    huge.write_bytes(bundle.read_bytes() + tail_frame * 26)
    huge_sums.write_text(f'{digest(huge)}  {huge.name}\n')
    helper = root / 'guest-image/scripts/release-base.py'
    limited_cli = '''
import importlib.util, sys
spec = importlib.util.spec_from_file_location('release_base', sys.argv[1])
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)
module.MAX_UNPACKED = 25 * 1024**2
sys.argv = sys.argv[1:]
module.main()
'''
    result = subprocess.run([sys.executable, '-I', '-B', '-c', limited_cli, helper, 'unpack', huge,
                             '--sha256', huge_sums, '--out', rejected], capture_output=True)
    assert result.returncode != 0 and b'decompressed archive exceeds' in result.stderr
    assert not rejected.exists() and not list(temp.glob('.cch-base-unpack.*'))

    release_args = export[:-1] + [temp / 'private-output']
    for key in manifest['release_policy']:
        manifest['release_policy'][key] = True
        manifest_path.write_text(json.dumps(manifest))
        assert subprocess.run(release_args, capture_output=True).returncode != 0
        manifest['release_policy'][key] = False
    manifest.pop('release_policy')
    manifest_path.write_text(json.dumps(manifest))
    assert subprocess.run(release_args, capture_output=True).returncode != 0
    assert not (temp / 'private-output').exists()
print('base release: sparse round-trip, checksum before decoding, verified snapshot and both output limits passed')
PY
