"""Offline, reversible update of an existing 0.4.0a38 Mac enhancement app.

This module runs from the release wheel using an existing Python interpreter.
It never installs a runtime, starts the app, or reads device/keychain stores.
"""
from __future__ import annotations

import argparse
import ast
import base64
import csv
from contextlib import contextmanager
from email.parser import BytesParser
import hashlib
import io
import json
import os
from pathlib import Path, PurePosixPath
import plistlib
import re
import shutil
import stat
import struct
import subprocess
import sys
import tempfile
import zipfile

from . import __version__
from .macos_launcher import write_asar

BASE_VERSION = '0.4.0a38'
APP_ID = 'local.gmssh.windows.launcher'
# This known a38 preview uses the same updater layout. Keep its identity in place:
# changing it could change macOS permissions and helper/keychain associations.
# Other preview suffixes require their own compatibility verification.
SUPPORTED_APP_IDS = frozenset({APP_ID, 'local.gmssh.windows.launcher.preview.unlock225'})
PACKAGE = 'gmssh_windows_bridge'
APP_FILES = ('Contents/Resources/app.asar', 'Contents/Info.plist',
             'Contents/MacOS/GMSSH', 'Contents/_CodeSignature/CodeResources')

def check_version(value):
    if not isinstance(value, str) or not re.fullmatch(r'[0-9]+\.[0-9]+\.[0-9]+(?:(?:a|b|rc)[0-9]+)?', value):
        raise ValueError('不支持的更新版本格式。')
    return value


def run(args):
    result = subprocess.run([str(a) for a in args], check=True, capture_output=True, text=True)
    return result.stdout


def regular(path):
    if path.is_symlink() or not path.is_file():
        raise ValueError('更新文件不是普通文件：' + str(path))
    if path.stat().st_uid != os.getuid():
        raise ValueError('请使用拥有现用客户端的账号更新。')


def tree_is_regular(root):
    if root.is_symlink() or not root.is_dir():
        raise ValueError('更新目录不能是链接或缺失。')
    for path in root.rglob('*'):
        if path.is_symlink() or not (path.is_file() or path.is_dir()):
            raise ValueError('更新目录含有链接或特殊文件。')


def runtime_fingerprint(root):
    tree_is_regular(root)
    return {path.relative_to(root).as_posix(): hashlib.sha256(path.read_bytes()).hexdigest()
            if path.is_file() else None for path in sorted(root.rglob('*'))}


def legacy_runtime_fingerprints(sources, old_dist):
    """Verify shipped a40 backups without executing code or following RECORD paths."""
    fingerprints = {name: runtime_fingerprint(root) for name, root in sources.items()}
    metadata = BytesParser().parsebytes((sources[old_dist] / 'METADATA').read_bytes())
    module = ast.parse((sources[PACKAGE] / '__init__.py').read_bytes())
    versions = [item.value.value for item in module.body if isinstance(item, ast.Assign)
                and any(isinstance(target, ast.Name) and target.id == '__version__' for target in item.targets)
                and isinstance(item.value, ast.Constant)]
    if (metadata.get('Name', '').replace('_', '-') != PACKAGE.replace('_', '-')
            or metadata.get('Version') != BASE_VERSION or versions != [BASE_VERSION]):
        raise ValueError('旧回退运行环境版本不匹配，请保留现场。')
    actual = {name + '/' + relative: digest for name, entries in fingerprints.items()
              for relative, digest in entries.items() if digest is not None}
    record = old_dist + '/RECORD'

    def cache(name):
        return '__pycache__' in PurePosixPath(name).parts and name.endswith('.pyc')

    required = {name for name in actual if name != record and not cache(name)}
    verified, seen = set(), set()
    for row in csv.reader(io.StringIO((sources[old_dist] / 'RECORD').read_text())):
        if len(row) != 3:
            raise ValueError('旧回退运行环境 RECORD 无效。')
        name, digest, length = row
        # pip also records entrypoints outside these two trees. Never access them.
        if not name.startswith((PACKAGE + '/', old_dist + '/')):
            continue
        relative = PurePosixPath(name)
        if (relative.as_posix() != name or '..' in relative.parts or '\\' in name
                or '\x00' in name or name in seen):
            raise ValueError('旧回退运行环境 RECORD 路径无效。')
        seen.add(name)
        if cache(name):
            continue  # pip leaves bytecode unhashed; capture it only after validation.
        if name == record and not digest and not length:
            continue
        if name not in required:
            raise ValueError('旧回退运行环境 RECORD 文件不匹配。')
        root, tail = name.split('/', 1)
        expected = 'sha256=' + base64.urlsafe_b64encode(bytes.fromhex(actual[name])).rstrip(b'=').decode()
        if digest != expected or length != str((sources[root] / tail).stat().st_size):
            raise ValueError('旧回退运行环境文件校验失败，请保留现场。')
        verified.add(name)
    if verified != required or record not in seen:
        raise ValueError('旧回退运行环境 RECORD 清单不完整。')
    return fingerprints


def read_asar(path):
    regular(path)
    raw = path.read_bytes()
    if len(raw) < 16 or len(raw) > 32 * 1024 * 1024:
        raise ValueError('增强端 ASAR 大小不受支持。')
    marker, length, payload, size = struct.unpack_from('<4I', raw)
    if marker != 4 or length != payload + 4 or size > length - 8 or 8 + length > len(raw):
        raise ValueError('增强端 ASAR 头无效。')
    header = raw[16:16 + size]
    files = {}
    for name, entry in json.loads(header)['files'].items():
        if '/' in name or '\\' in name or name in ('.', '..') or set(entry) - {'size', 'offset', 'integrity'}:
            raise ValueError('只支持本项目的平面增强 ASAR。')
        start, count = 8 + length + int(entry['offset']), entry['size']
        if not isinstance(count, int) or count < 0 or start < 8 + length or start + count > len(raw):
            raise ValueError('增强端 ASAR 文件范围无效。')
        body = raw[start:start + count]
        if entry.get('integrity', {}).get('hash') != hashlib.sha256(body).hexdigest():
            raise ValueError('增强端 ASAR 文件完整性不匹配。')
        files[name] = body
    return files, hashlib.sha256(header).hexdigest()


def read_wheel(path, target_version=__version__):
    check_version(target_version)
    regular(path)
    files = {}
    dist = f'{PACKAGE}-{target_version}.dist-info'
    with zipfile.ZipFile(path) as archive:
        for item in archive.infolist():
            name = item.filename
            if (item.is_dir() or name in files or PurePosixPath(name).is_absolute()
                    or '..' in PurePosixPath(name).parts or '\\' in name
                    or not name.startswith((PACKAGE + '/', dist + '/'))
                    or stat.S_ISLNK(item.external_attr >> 16) or item.file_size > 16 * 1024 * 1024):
                raise ValueError('更新 wheel 含有不支持的路径或文件。')
            files[name] = archive.read(item)
            if len(files) > 2000 or sum(map(len, files.values())) > 64 * 1024 * 1024:
                raise ValueError('更新 wheel 超出大小限制。')
    record = dist + '/RECORD'
    rows = list(csv.reader(io.StringIO(files[record].decode())))
    if len(rows) != len(files) or {r[0] for r in rows} != files.keys():
        raise ValueError('更新 wheel 的 RECORD 清单不完整。')
    for name, digest, length in rows:
        if name == record and not digest and not length:
            continue
        expected = 'sha256=' + base64.urlsafe_b64encode(hashlib.sha256(files[name]).digest()).rstrip(b'=').decode()
        if digest != expected or length != str(len(files[name])):
            raise ValueError('更新 wheel 文件校验失败。')
    try:
        tree = ast.parse(files.get(PACKAGE + '/__init__.py', b''))
    except (SyntaxError, UnicodeError) as error:
        raise ValueError('更新 wheel 版本元数据无效。') from error
    versions = [node.value.value for node in tree.body if isinstance(node, ast.Assign)
                and any(isinstance(target, ast.Name) and target.id == '__version__' for target in node.targets)
                and isinstance(node.value, ast.Constant)]
    metadata = BytesParser().parsebytes(files.get(dist+'/METADATA', b''))
    if (versions != [target_version] or metadata.get('Version') != target_version
            or metadata.get('Name', '').replace('_', '-') != PACKAGE.replace('_', '-')):
        raise ValueError('更新 wheel 版本不匹配。')
    return files, dist


def runtime_layout(python):
    script = """import json,sys,sysconfig
print(json.dumps({'prefix':sys.prefix,'base':sys.base_prefix,'site':sysconfig.get_path('purelib'),'version':list(sys.version_info[:2])}))"""
    value = json.loads(run([python, '-I', '-c', script]))
    prefix, site = Path(value['prefix']).resolve(), Path(value['site']).resolve()
    if (prefix == Path(value['base']).resolve() or not site.is_relative_to(prefix) or site == prefix
            or tuple(value['version']) < (3, 10) or prefix.stat().st_uid != os.getuid()):
        raise ValueError('只更新增强端现有的独立运行环境，不修改共享或系统 Python。')
    return prefix, site


def ensure_stopped(app):
    for line in run(['/bin/ps', '-ww', '-axo', 'pid=,comm=']).splitlines():
        parts = line.strip().split(None, 1)
        if len(parts) == 2 and parts[1].startswith(str(app) + '/'):
            raise ValueError('请先从菜单正常退出 GMSSH 增强端，再运行更新；不要强制结束进程。')


def executable_uuid(path):
    raw = path.read_bytes()
    if len(raw) < 32 or struct.unpack_from('<I', raw)[0] != 0xFEEDFACF:
        raise ValueError('增强端程序不是受支持的 64 位 Mach-O。')
    commands, size = struct.unpack_from('<II', raw, 16)
    offset, end = 32, 32 + size
    if end > len(raw):
        raise ValueError('增强端程序头无效。')
    for _ in range(commands):
        if offset + 8 > end:
            break
        command, length = struct.unpack_from('<II', raw, offset)
        if length < 8 or offset + length > end:
            break
        if command == 0x1B and length == 24:
            return raw[offset + 8:offset + 24]
        offset += length
    raise ValueError('增强端缺少有效的主程序 UUID。')


def inspect(app, recovery=None, *, supported_versions=None):
    app = app.expanduser().resolve(strict=True)
    if app.suffix != '.app':
        raise ValueError('请选择现用的增强端 App。')
    source = recovery if recovery else app
    for name in APP_FILES:
        regular(source / name)
    if not recovery:
        run(['/usr/bin/codesign', '--verify', '--deep', '--strict', app])
    info = plistlib.loads((source / 'Contents/Info.plist').read_bytes())
    version = info.get('GMSSHBridgeVersion')
    if version not in (supported_versions if supported_versions is not None else (BASE_VERSION, __version__)):
        allowed = supported_versions if supported_versions is not None else (BASE_VERSION, __version__)
        raise ValueError(f'不支持的增强端版本：{version!r}。支持版本：{", ".join(allowed)}，请保留当前应用。')
    app_id = info.get('CFBundleIdentifier')
    if not isinstance(app_id, str) or app_id not in SUPPORTED_APP_IDS:
        raise ValueError(f'不支持的应用标识：{app_id!r}。'
                         '仅支持标准增强端及已确认的 preview.unlock225 预览版；请勿修改标识绕过检查。')
    executable_uuid(source / 'Contents/MacOS/GMSSH')
    files, digest = read_asar(source / APP_FILES[0])
    if info['ElectronAsarIntegrity']['Resources/app.asar']['hash'] != digest:
        raise ValueError('App 元数据与增强 ASAR 不一致。')
    config = json.loads(files['launcher-config.json'])
    python = config['python']
    if not isinstance(python, str) or not Path(python).is_absolute():
        raise ValueError('现用运行环境路径无效。')
    prefix, site = runtime_layout(python)
    if not recovery:
        tree_is_regular(site / PACKAGE)
        installed = site / f'{PACKAGE}-{version}.dist-info'
        tree_is_regular(installed)
        regular(installed / 'METADATA')
        metadata = BytesParser().parsebytes((installed / 'METADATA').read_bytes())
        if (metadata.get('Name', '').replace('_', '-') != PACKAGE.replace('_', '-')
                or metadata.get('Version') != version):
            raise ValueError('独立运行环境版本与现有增强端不一致，请保留当前应用。')
    regular(app / 'Contents/Resources/launcher-entitlements.plist')
    ensure_stopped(app)
    return {'app': app, 'info': info, 'files': files, 'python': python, 'prefix': prefix, 'site': site}


def sync_directory(path):
    descriptor = os.open(path, os.O_RDONLY)
    try:
        os.fsync(descriptor)
    finally:
        os.close(descriptor)


def durable_rename(source, destination):
    source.rename(destination)
    for directory in {source.parent, destination.parent}:
        sync_directory(directory)


def sync_tree(folder):
    for path in sorted(folder.rglob('*'), reverse=True):
        if path.is_dir():
            sync_directory(path)
        else:
            regular(path)
            with path.open('rb') as source:
                os.fsync(source.fileno())
    sync_directory(folder)


def replace_bytes(path, body, mode):
    descriptor, staged = tempfile.mkstemp(prefix='.gmssh-update-', dir=path.parent)
    try:
        with os.fdopen(descriptor, 'wb') as handle:
            handle.write(body)
            handle.flush()
            os.fsync(handle.fileno())
        os.chmod(staged, mode)
        os.replace(staged, path)
        sync_directory(path.parent)
    finally:
        if os.path.exists(staged):
            os.unlink(staged)


@contextmanager
def update_lock(prefix):
    import fcntl
    # The kernel releases this lock even after an interrupted updater. Keep the
    # inode in place so another invocation cannot accidentally lock a new file.
    descriptor = os.open(prefix / '.gmssh-update.lock', os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)
    with os.fdopen(descriptor, 'r+b') as handle:
        item = os.fstat(handle.fileno())
        if not stat.S_ISREG(item.st_mode) or item.st_uid != os.getuid() or item.st_nlink != 1:
            raise ValueError('更新锁文件不受支持。')
        try:
            fcntl.flock(handle.fileno(), fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError as error:
            raise ValueError('另一个更新或回退正在运行，请稍后再试。') from error
        yield


def restore(state, backup, *, base_version=BASE_VERSION, target_version=__version__):
    check_version(base_version)
    check_version(target_version)
    app, site = state['app'], state['site']
    manifest = json.loads((backup / 'manifest.json').read_text())
    if (manifest.get('baseVersion', BASE_VERSION) != base_version
            or manifest.get('targetVersion', __version__) != target_version):
        raise ValueError('回退记录的基线或目标版本不匹配。')
    if manifest['app'] != str(app) or manifest['site'] != str(site):
        raise ValueError('回退记录不属于此客户端和运行环境。')
    for name in APP_FILES:
        regular(backup / name)
        if hashlib.sha256((backup / name).read_bytes()).hexdigest() != manifest['files'][name]:
            raise ValueError('回退文件校验失败，请保留现场。')
    old_dist = f'{PACKAGE}-{base_version}.dist-info'
    new_dist = f'{PACKAGE}-{target_version}.dist-info'
    # A missing original may mean an interrupted update never moved it, or an
    # interrupted rollback already restored it. Verify bytes before deciding.
    sources = {}
    moves = []
    for old_name, new_name in ((PACKAGE, PACKAGE), (old_dist, new_dist)):
        original = backup / ('runtime-' + old_name)
        restored = site / old_name
        destination = site / new_name
        displaced = backup / ('replaced-' + new_name)
        if original.exists() or original.is_symlink():
            sources[old_name] = original
            if ((old_name != new_name and (restored.exists() or restored.is_symlink()))
                    or ((displaced.exists() or displaced.is_symlink())
                        and (destination.exists() or destination.is_symlink()))):
                raise ValueError('回退运行环境目标已存在，请保留现场。')
            moves.append((original, destination, displaced, restored))
        else:
            if old_name != new_name and (destination.exists() or destination.is_symlink()):
                raise ValueError('回退运行环境目标已存在，请保留现场。')
            sources[old_name] = restored
    try:
        fingerprints = {name: runtime_fingerprint(root) for name, root in sources.items()}
        recorded = manifest.get('runtime')
        if recorded is None:
            if base_version != BASE_VERSION or target_version != __version__:
                raise ValueError('后续版本回退必须有完整运行时摘要。')
            fingerprints = legacy_runtime_fingerprints(sources, old_dist)
        elif fingerprints != recorded:
            raise ValueError('回退运行环境文件校验失败，请保留现场。')
    except (ValueError, OSError, SyntaxError, UnicodeError, csv.Error) as error:
        raise ValueError('回退运行环境备份缺失或无效，请保留现场。') from error
    # Reject unexpected/missing app parents before moving runtime components.
    # codesign can remove this directory during an interrupted signing attempt.
    signature = app / 'Contents/_CodeSignature'
    for name in APP_FILES:
        parent = app
        for part in Path(name).parts[:-1]:
            parent = parent / part
            if parent == signature and not parent.exists() and not parent.is_symlink():
                continue
            if parent.is_symlink() or not parent.is_dir():
                raise ValueError('回退应用目录缺失或含有链接，请保留现场。')
    if recorded is None:
        # Upgrade legacy records before any move so a second interruption can be
        # recovered with the same fingerprints, including previously unhashed caches.
        manifest['runtime'] = fingerprints
        replace_bytes(backup / 'manifest.json', json.dumps(manifest, ensure_ascii=False).encode(), 0o600)
    signature.mkdir(exist_ok=True)
    # Preserve the replaced version as evidence; never recursively delete installed files.
    for original, destination, displaced, restored in moves:
        if destination.exists() or destination.is_symlink():
            durable_rename(destination, displaced)
        durable_rename(original, restored)
    for name in APP_FILES:
        source = backup / name
        regular(source)
        replace_bytes(app / name, source.read_bytes(), stat.S_IMODE(source.stat().st_mode))
    run(['/usr/bin/codesign', '--verify', '--deep', '--strict', app])
    (backup / 'ROLLED_BACK').write_text('Restored original application and runtime files.\n')


def apply(state, wheel_files, dist, *, base_version=BASE_VERSION, target_version=__version__, wrapper_updates=None, checkpoint=None):
    check_version(base_version)
    check_version(target_version)
    app, site, prefix = state['app'], state['site'], state['prefix']
    old_dist = f'{PACKAGE}-{base_version}.dist-info'
    if state['info']['GMSSHBridgeVersion'] == target_version:
        raise ValueError('此客户端已是当前版本，未重复更新。')
    if state['info']['GMSSHBridgeVersion'] != base_version or dist != f'{PACKAGE}-{target_version}.dist-info':
        raise ValueError('更新基线或目标版本不匹配。')
    tree_is_regular(site / old_dist)
    if (site / dist).exists():
        raise ValueError('目标版本的运行环境记录已存在，请保留现场。')
    backup = prefix / '.gmssh-updates' / target_version
    backup.parent.mkdir(mode=0o700, exist_ok=True)
    if backup.exists():
        raise ValueError('已有此版本的更新记录，请先检查：' + str(backup))
    with update_lock(prefix):
        with tempfile.TemporaryDirectory(prefix='.gmssh-update-stage-', dir=site) as directory:
            stage = Path(directory)
            for name, body in wheel_files.items():
                path = stage / name
                path.parent.mkdir(parents=True, exist_ok=True)
                path.write_bytes(body)
                path.chmod(0o644)
            run([state['python'], '-I', '-c',
                 "import sys;sys.path.insert(0,sys.argv[1]);import gmssh_windows_bridge.desktop,websockets,paramiko", stage])
            files = dict(state['files'])
            if wrapper_updates is None:
                files['gmssh-workspace.js'] = wheel_files[PACKAGE + '/desktop_web/gmssh-workspace.js']
            else:
                if 'launcher-config.json' in wrapper_updates or 'package.json' in wrapper_updates:
                    raise ValueError('更新不能覆盖本机配置或原程序入口元数据。')
                files.update(wrapper_updates)
            digest = write_asar(stage / 'app.asar', files)
            info = dict(state['info'])
            info['ElectronAsarIntegrity'] = dict(info['ElectronAsarIntegrity'])
            info['ElectronAsarIntegrity']['Resources/app.asar'] = dict(info['ElectronAsarIntegrity']['Resources/app.asar'], hash=digest)
            info['GMSSHBridgeVersion'] = target_version
            original_uuid = executable_uuid(app / 'Contents/MacOS/GMSSH')
            ensure_stopped(app)
            backup.mkdir(mode=0o700)
            for name in APP_FILES:
                target = backup / name
                target.parent.mkdir(parents=True, exist_ok=True)
                shutil.copy2(app / name, target)
            sync_tree(backup)
            sync_directory(backup.parent)
            sync_tree(stage)
            replace_bytes(backup / 'manifest.json', json.dumps({'app': str(app), 'site': str(site),
                'baseVersion': base_version, 'targetVersion': target_version,
                'files': {name: hashlib.sha256((backup / name).read_bytes()).hexdigest() for name in APP_FILES},
                'runtime': {name: runtime_fingerprint(site / name) for name in (PACKAGE, old_dist)}}, ensure_ascii=False).encode(), 0o600)
            def mark(phase):
                if checkpoint:
                    checkpoint(phase, backup)
            mark('prepared')
            try:
                durable_rename(site / PACKAGE, backup / ('runtime-' + PACKAGE))
                mark('package-backed-up')
                durable_rename(site / old_dist, backup / ('runtime-' + old_dist))
                mark('metadata-backed-up')
                durable_rename(stage / PACKAGE, site / PACKAGE)
                mark('package-switched')
                durable_rename(stage / dist, site / dist)
                mark('metadata-switched')
                replace_bytes(app / APP_FILES[0], (stage / 'app.asar').read_bytes(), 0o644)
                replace_bytes(app / APP_FILES[1], plistlib.dumps(info), 0o644)
                mark('app-switched')
                run(['/usr/bin/codesign', '--force', '--sign', '-', '--entitlements',
                     app / 'Contents/Resources/launcher-entitlements.plist', app])
                run(['/usr/bin/codesign', '--verify', '--deep', '--strict', app])
                signed_info = plistlib.loads((app / 'Contents/Info.plist').read_bytes())
                if any(signed_info.get(key) != state['info'].get(key)
                       for key in ('CFBundleIdentifier', 'CFBundleName')):
                    raise ValueError('应用标识或 helper 名称发生变化，已停止更新。')
                if executable_uuid(app / 'Contents/MacOS/GMSSH') != original_uuid:
                    raise ValueError('主程序 UUID 发生变化，已停止更新。')
                if read_asar(app / APP_FILES[0])[0]['launcher-config.json'] != state['files']['launcher-config.json']:
                    raise ValueError('连接配置校验未通过。')
                for name in APP_FILES:
                    regular(app/name)
                    with (app/name).open('rb') as current:
                        os.fsync(current.fileno())
                    sync_directory((app/name).parent)
                run([state['python'], '-I', '-c',
                     "import gmssh_windows_bridge as b;import gmssh_windows_bridge.desktop;assert b.__version__==" + repr(target_version)])
                mark('healthy')
            except BaseException:
                restore(state, backup, base_version=base_version, target_version=target_version)
                raise
    return backup


def main():
    parser = argparse.ArgumentParser(description='更新现有 GMSSH 增强端；先正常退出客户端。')
    parser.add_argument('--wheel', type=Path, required=True)
    parser.add_argument('--app', type=Path, default=Path.home() / 'Applications/GMSSH 局域网增强端.app')
    parser.add_argument('--check', action='store_true')
    parser.add_argument('--rollback', type=Path)
    args = parser.parse_args()
    if sys.platform != 'darwin':
        parser.exit(1, '此更新器仅在 Mac 本机运行。\n')
    try:
        wheel_files, dist = read_wheel(args.wheel)
        state = inspect(args.app, recovery=args.rollback)
        if args.rollback:
            expected = state['prefix'] / '.gmssh-updates' / __version__
            if args.rollback.resolve() != expected.resolve():
                raise ValueError('请选择此运行环境保存的更新回退目录。')
            with update_lock(state['prefix']):
                restore(state, expected)
            print('已恢复更新前的客户端与组件；应用保持关闭。')
        elif args.check:
            print('更新前置检查通过：' + state['info']['CFBundleIdentifier']
                  + '；将原位更新并保留应用标识。未修改客户端或运行环境。')
        else:
            backup = apply(state, wheel_files, dist)
            print('更新完成：' + __version__ + '。请打开原来的增强端查看新界面。')
            print('回退文件保存在：' + str(backup))
    except (ValueError, OSError, KeyError, zipfile.BadZipFile, subprocess.CalledProcessError) as error:
        print('更新未完成：' + str(error), file=sys.stderr)
        return 1
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
