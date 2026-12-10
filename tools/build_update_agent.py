"""Build the development-only update preparation worker; never install or sign it."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile

PLATFORMS = ('windows-amd64', 'darwin-amd64', 'darwin-arm64', 'linux-amd64')


def build(output: Path, platform: str, go: str):
    if platform not in PLATFORMS or output.exists():
        raise ValueError('choose a supported platform and a new output directory')
    source = Path(__file__).with_name('update_agent')
    files = {p.name: p.read_bytes() for p in source.glob('*.go') if not p.name.endswith('_test.go')}
    source_hash = hashlib.sha256(b''.join(name.encode() + b'\0' + body for name, body in sorted(files.items()))).hexdigest()
    goos, goarch = platform.split('-')
    with tempfile.TemporaryDirectory(prefix='gmssh-update-build-') as directory:
        stage = Path(directory)
        for name, body in files.items():
            (stage / name).write_bytes(body)
        filename = 'gmssh-update-prepare' + ('.exe' if goos == 'windows' else '')
        environment = {**os.environ, 'GO111MODULE': 'off', 'CGO_ENABLED': '0', 'GOOS': goos, 'GOARCH': goarch}
        subprocess.run([go, 'build', '-trimpath', '-buildvcs=false', '-o', str(stage / filename), '.'],
                       cwd=stage, env=environment, check=True)
        body = (stage / filename).read_bytes()
    # Only create output after a successful build; do not overwrite an earlier artifact.
    output.mkdir(parents=True)
    binary = output / filename
    binary.write_bytes(body)
    binary.chmod(0o700)
    metadata = {'schema': 1, 'platform': platform, 'filename': filename,
                'sha256': hashlib.sha256(body).hexdigest(), 'sourceSha256': source_hash,
                'productionConfigured': False, 'canInstall': False}
    (output / 'update-preparation-build.json').write_text(json.dumps(metadata, indent=2) + '\n')
    return metadata


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--output', type=Path, required=True)
    parser.add_argument('--platform', choices=PLATFORMS, required=True)
    parser.add_argument('--go', default='go')
    arguments = parser.parse_args()
    print(json.dumps(build(arguments.output, arguments.platform, arguments.go)))
