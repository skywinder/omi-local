"""Managed offline Parakeet and Community-1 preparation for a new native Mac."""
from __future__ import annotations

import hashlib
import json
import os
from pathlib import Path
import platform
import shutil
import subprocess
import sys
import tempfile

from . import local_stt, stt_install

SOURCE = Path(__file__).resolve().parents[1]
ASR_MODEL = 'mlx-community/parakeet-tdt-0.6b-v3'
ASR_REVISION = 'ed2b7e8c15f9aaa0b5772e2efb986255eaef7e15'
SPEAKER_MODEL = 'pyannote/speaker-diarization-community-1'
SPEAKER_REVISION = '3533c8cf8e369892e6b79ff1bf80f7b0286a54ee'
ENGINE_REVISION = 'managed-parakeet-community1-v1'
ASSETS = {
    (ASR_MODEL, ASR_REVISION, 'config.json'): (244093, 'f320f1292511f34ec47f513755fe20fd01dbfc09a925d42730e66059a6e1ef4c'),
    (ASR_MODEL, ASR_REVISION, 'model.safetensors'): (2508288736, '05e01c7f396c298cf7d23f61da7b504adeab698f0aaeafd9c82d198625464592'),
    (SPEAKER_MODEL, SPEAKER_REVISION, 'config.yaml'): (444, '5ce2bfa9a938dc132cec1172592d65173cbb8f444ea1e4133f10f9391de155be'),
    (SPEAKER_MODEL, SPEAKER_REVISION, 'segmentation/pytorch_model.bin'): (5906507, '7ad24338d844fb95985486eb1a464e32d229f6d7a03c9abe60f978bacf3f816e'),
    (SPEAKER_MODEL, SPEAKER_REVISION, 'embedding/pytorch_model.bin'): (26646242, '6f10ff60898a1d185fa22e1d11e0bfa8a92efec811f11bca48cb8cafebefd929'),
    (SPEAKER_MODEL, SPEAKER_REVISION, 'plda/plda.npz'): (133852, '9b77bcd840692710dd3496f62ecfeed8d8e5f002fd991b785079b244eab7d255'),
    (SPEAKER_MODEL, SPEAKER_REVISION, 'plda/xvec_transform.npz'): (134376, '325f1ce8e48f7e55e9c8aa47e05d2766b7c48c4b25b8de8dd751e7a4cc5fbe8f'),
}


class InstallError(ValueError):
    """A redacted preparation failure."""


def fingerprint():
    digest = hashlib.sha256()
    for name in ('requirements-managed-parakeet.txt', 'requirements-managed-community1.txt',
                 'dev_harness/parakeet_install.py', 'dev_harness/local_parakeet.py', 'dev_harness/local_diarization.py'):
        digest.update((SOURCE / name).read_bytes())
    digest.update((ASR_REVISION + SPEAKER_REVISION).encode())
    digest.update(json.dumps(sorted((m, r, f, size, sha) for (m, r, f), (size, sha) in ASSETS.items())).encode())
    return digest.hexdigest()


def assets(cache, *, verify_hashes=False):
    for (model, revision, name), (size, digest) in ASSETS.items():
        directory = cache / ('models--' + model.replace('/', '--'))
        path = directory / 'snapshots' / revision / name
        if ((directory / 'refs/main').read_text().strip() != revision or not path.is_file()
                or path.stat().st_size != size or verify_hashes and stt_install.digest(path) != digest):
            raise InstallError('Managed model files are incomplete or changed.')


def preflight(repo):
    if platform.system() != 'Darwin' or platform.machine() != 'arm64':
        raise InstallError('Managed Parakeet requires an Apple Silicon Mac.')
    if not shutil.which('uv') or not shutil.which('ffmpeg') or not Path('/usr/bin/sandbox-exec').is_file():
        raise InstallError('Managed Parakeet requires uv, FFmpeg and sandbox-exec.')
    if shutil.disk_usage(repo).free < 8 * 1024**3:
        raise InstallError('Managed Parakeet preparation needs at least 8 GiB free.')
    try:
        assets(repo / '.local/parakeet-managed/cache')
        return
    except (OSError, ValueError):
        pass
    try:
        import httpx
        from huggingface_hub import get_token
        token = get_token()
        if not token:
            raise ValueError()
        url = f'https://huggingface.co/{SPEAKER_MODEL}/resolve/{SPEAKER_REVISION}/config.yaml'
        with httpx.Client(trust_env=False, follow_redirects=True, timeout=15) as client:
            response = client.get(url, headers={'Authorization': 'Bearer ' + token})
            response.raise_for_status()
    except Exception:
        raise InstallError('Hugging Face Community-1 access is unavailable; accept its conditions and authenticate before bootstrap.') from None


def installed(repo):
    root = repo / '.local/parakeet-managed'
    try:
        if root.is_symlink() or (root / '.omi-parakeet-managed').is_symlink() or (root / '.omi-parakeet-managed').read_text() != 'omi-parakeet-managed-v1\n':
            raise ValueError()
        receipt = json.loads((root / 'ready.json').read_text())
        if receipt != {'version': 1, 'fingerprint': fingerprint()}:
            raise ValueError()
        for path in (root / 'asr/bin/python', root / 'diarization/bin/python', root / 'cache'):
            if not path.exists():
                raise ValueError()
        assets(root / 'cache')
        return root
    except (OSError, ValueError, TypeError):
        raise InstallError('Managed Parakeet or Community-1 is not prepared.') from None


def engine_settings(repo):
    root = repo / '.local/parakeet-managed'
    return {'engine': 'parakeet-mlx', 'model': ASR_MODEL, 'language': 'auto', 'device': 'gpu',
            'compute_type': 'float32', 'diarization_model': 'none', 'python': str(root / 'asr/bin/python'),
            'assets_path': str(root / 'cache'), 'speaker_model': SPEAKER_MODEL,
            'speaker_python': str(root / 'diarization/bin/python'), 'speaker_cache': str(root / 'cache'),
            'speaker_device': 'cpu', 'speaker_threads': 4, 'speaker_count': 0,
            'runtime_revision': ENGINE_REVISION}


def install(repo, *, shared_lock=None):
    """Install only into an owned directory; publish readiness after real offline inference."""
    if shared_lock is None:
        raise InstallError('Managed preparation requires the shared transcription lock.')
    root = repo / '.local/parakeet-managed'
    marker = root / '.omi-parakeet-managed'
    if root.exists() and (root.is_symlink() or not marker.is_file() or marker.is_symlink()
                          or marker.read_text() != 'omi-parakeet-managed-v1\n'):
        raise InstallError('Managed Parakeet directory is not owned by this installer.')
    if not root.exists():
        root.mkdir(mode=0o700, parents=True)
        marker.write_text('omi-parakeet-managed-v1\n')
        marker.chmod(0o600)
    cache = root / 'cache'
    try:
        for env_name, requirements in (('asr', 'requirements-managed-parakeet.txt'),
                                       ('diarization', 'requirements-managed-community1.txt')):
            env_dir = root / env_name
            clean = {k: v for k, v in os.environ.items() if k in {'HOME', 'PATH', 'TMPDIR', 'LANG', 'SSL_CERT_FILE'}}
            clean['UV_CACHE_DIR'] = str(root / 'uv-cache')
            if not env_dir.exists():
                subprocess.run(['uv', 'venv', '--python', sys.executable, str(env_dir)], check=True,
                               env=clean, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=300)
            subprocess.run(['uv', 'pip', 'sync', '--require-hashes', '--default-index', 'https://pypi.org/simple', '--python', str(env_dir / 'bin/python'),
                            str(SOURCE / requirements)], check=True, env=clean,
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=1800)
        program = '''import pathlib,sys\nfrom huggingface_hub import snapshot_download\ncache=pathlib.Path(sys.argv[1])\nfor model,revision in ((sys.argv[2],sys.argv[3]),(sys.argv[4],sys.argv[5])):\n snapshot_download(model,revision=revision,cache_dir=str(cache),max_workers=2)\n ref=cache/('models--'+model.replace('/','--'))/'refs'/'main'\n ref.parent.mkdir(parents=True,exist_ok=True)\n ref.write_text(revision)\n'''
        env = os.environ.copy()
        env.update(HF_HUB_DISABLE_TELEMETRY='1', HF_HUB_DISABLE_PROGRESS_BARS='1')
        subprocess.run([str(root / 'diarization/bin/python'), '-c', program, str(cache), ASR_MODEL, ASR_REVISION,
                        SPEAKER_MODEL, SPEAKER_REVISION], check=True, env=env,
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=3600)
        assets(cache, verify_hashes=True)
        audio = SOURCE / 'fixtures/speech-check.wav'
        engine = local_stt.EngineConfig(**engine_settings(repo))
        with tempfile.TemporaryDirectory(dir=root, prefix='.verify-') as folder:
            raw = local_stt.run_parakeet(engine, audio, Path(folder), {'audio_sha256': stt_install.digest(audio)})
            result = local_stt.apply_diarization(engine, audio, Path(folder), {'audio_sha256': stt_install.digest(audio)}, raw)
            if not result.get('segments') or not result.get('diarization'):
                raise InstallError('Managed transcription verification did not produce a result.')
        local_stt.atomic_json(root / 'ready.json', {'version': 1, 'fingerprint': fingerprint()})
        installed(repo)
    except (OSError, subprocess.SubprocessError, local_stt.TranscriptionError, ValueError):
        raise InstallError('Parakeet preparation failed. Verify Hugging Face Community-1 access and retry.') from None
