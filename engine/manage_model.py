"""Explicit, user-initiated model install. Never reads meeting audio or transcripts."""
import argparse
import hashlib
from http.client import HTTPException
import json
import os
from pathlib import Path
import shutil
import threading
import time
from urllib.error import HTTPError
from urllib.request import Request, urlopen

# Apply to both the app and command-line setup before importing Hugging Face.
# The public model needs no account, implicit saved token or telemetry.
os.environ['HF_HUB_DISABLE_TELEMETRY'] = '1'
os.environ['HF_HUB_DISABLE_IMPLICIT_TOKEN'] = '1'

OFFICIAL_ENDPOINT = 'https://huggingface.co'
CN_MIRROR_ENDPOINT = 'https://hf-mirror.com'


def choose_endpoints(download_source, repo, timeout=3.0) -> list[str]:
    if download_source == 'official':
        return [OFFICIAL_ENDPOINT]
    if download_source == 'cn_mirror':
        return [CN_MIRROR_ENDPOINT]
    try:
        with urlopen(Request(f'{OFFICIAL_ENDPOINT}/api/models/{repo}', method='HEAD'), timeout=timeout) as response:
            reachable = response.status < 500
    except HTTPError as exc:
        reachable = exc.code < 500
        exc.close()
    except (OSError, HTTPException):
        reachable = False
    return [OFFICIAL_ENDPOINT, CN_MIRROR_ENDPOINT] if reachable else [CN_MIRROR_ENDPOINT, OFFICIAL_ENDPOINT]

def emit(kind, **values):
    print(json.dumps({'type': kind, **values}), flush=True)


def verify(folder, manifest):
    total = sum(v['size'] for v in manifest['files'].values())
    finished = 0
    for name, expected in manifest['files'].items():
        path = folder / name
        if not path.is_file() or path.stat().st_size != expected['size']:
            raise ValueError(f'Model file missing or incomplete: {name}')
        digest = hashlib.sha256()
        with path.open('rb') as stream:
            for block in iter(lambda: stream.read(1024 * 1024), b''):
                digest.update(block); finished += len(block)
                if finished % (32 * 1024 * 1024) < len(block):
                    emit('progress', phase='verifying', fraction=finished / total)
        if digest.hexdigest() != expected['sha256']:
            raise ValueError(f'Model checksum mismatch: {name}')
    emit('progress', phase='verifying', fraction=1)


def install(destination, manifest, source=None, download_source='auto'):
    target = destination / manifest['directory']
    if target.exists():
        verify(target, manifest)
        return target
    stage = destination / ('.download-' + manifest['directory'])
    stage.mkdir(parents=True, exist_ok=True)
    if source:
        for name in manifest['files']:
            emit('progress', phase='copying', fraction=0)
            shutil.copy2(source / name, stage / name)
    else:
        from huggingface_hub import snapshot_download
        total = sum(v['size'] for v in manifest['files'].values())
        def size(path):
            try:
                return path.stat().st_size
            except FileNotFoundError:
                return 0  # The downloader may have just moved a partial file.

        def report(endpoint):
            complete = sum(size(stage / name) for name in manifest['files'])
            partial = sum(size(path) for path in stage.rglob('*.incomplete'))
            emit('progress', phase='downloading', fraction=min(0.99, (complete + partial) / total),
                 endpoint=endpoint)

        def progress(done, endpoint):
            while not done.wait(0.5):
                report(endpoint)

        endpoints = choose_endpoints(download_source, manifest['repository'])
        for index, endpoint in enumerate(endpoints):
            report(endpoint)
            done = threading.Event()
            reporter = threading.Thread(target=progress, args=(done, endpoint), daemon=True)
            reporter.start()
            try:
                snapshot_download(manifest['repository'], revision=manifest['revision'], endpoint=endpoint,
                                  local_dir=stage, allow_patterns=list(manifest['files']), token=False)
                # The hub can return a local directory after a connection
                # failure even when the staged snapshot is incomplete.
                if any(size(stage / name) != entry['size'] for name, entry in manifest['files'].items()):
                    raise ValueError('Model download is missing files or contains incomplete files')
                break
            except Exception:
                if index == len(endpoints) - 1:
                    raise
            finally:
                done.set()
                reporter.join()
    verify(stage, manifest)
    # Publish only a completely verified model. A paused download remains in stage.
    stage.rename(target)
    return target


MANIFESTS = {'bf16': 'model-manifest.json', '8bit': 'model-manifest-8bit.json',
             'aligner_8bit': 'aligner-manifest-8bit.json'}


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--destination', type=Path, required=True)
    parser.add_argument('--import-folder', type=Path)
    parser.add_argument('--variant', choices=MANIFESTS, default='bf16')
    parser.add_argument('--download-source', choices=('auto', 'official', 'cn_mirror'), default='auto')
    args = parser.parse_args()
    manifest = json.loads(Path(__file__).with_name(MANIFESTS[args.variant]).read_text())
    try:
        args.destination.mkdir(parents=True, exist_ok=True)
        target = install(args.destination, manifest, args.import_folder, args.download_source)
        emit('ready', path=str(target))
    except Exception as exc:
        emit('error', message=str(exc))
        return 1
    return 0


if __name__ == '__main__':
    raise SystemExit(main())
