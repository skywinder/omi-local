"""Exercise the isolated claim review plugin without building or running an app."""
from pathlib import Path
import shutil
import subprocess
import sys

import pytest


PLUGIN = Path(__file__).resolve().parents[3] / 'clients/next/plugins/claim_review'


pytestmark = pytest.mark.skipif(sys.platform != 'darwin', reason='Apple SDKs')


def test_next_claim_review(tmp_path):
    program = tmp_path / 'claim-review'
    sources = [
        'Shared/ClaimCard.swift', 'Shared/ClaimNotification.swift', 'Phone/ClaimSnapshot.swift', 'Phone/ClaimModel.swift',
        'Phone/AppleClaimModel.swift', 'Phone/ClaimReviewSession.swift', 'Watch/ClaimWatchReader.swift',
        'Tests/ClaimReviewTests.swift',
    ]
    subprocess.run(['xcrun', 'swiftc', '-swift-version', '5', *(PLUGIN / name for name in sources),
                    '-o', program], check=True, timeout=120)
    subprocess.run([program], check=True, timeout=20)


@pytest.fixture
def review_host(tmp_path):
    host = tmp_path / 'clients/next'
    shutil.copytree(PLUGIN.parents[1], host, ignore=shutil.ignore_patterns('__pycache__'))
    subprocess.run(['git', 'apply', PLUGIN / 'integration.patch'], cwd=tmp_path, check=True)
    return host


@pytest.mark.parametrize('platform,sdk,target', [
    ('Phone', 'iphoneos', 'arm64-apple-ios15.1'),
    ('Watch', 'watchos', 'arm64_32-apple-watchos10.0'),
])
def test_claim_review_apple_interfaces(platform, sdk, target, review_host):
    path = subprocess.run(['xcrun', '--sdk', sdk, '--show-sdk-path'], text=True, capture_output=True)
    if path.returncode:
        pytest.skip(f'{sdk} SDK is unavailable')
    sources = [file for folder in ('Shared', platform) for file in sorted((PLUGIN / folder).glob('*.swift'))]
    options = []
    if platform == 'Watch':
        sources.extend(sorted((review_host / 'watch').glob('*.swift')))
        sources.append(review_host / 'ios/WatchMemo.swift')
    elif flutter := shutil.which('flutter'):
        # Compile the patched WCSession delegate together with both message handlers.
        framework = Path(flutter).resolve().parent / 'cache/artifacts/engine/ios/Flutter.xcframework/ios-arm64'
        if (framework / 'Flutter.framework').is_dir():
            options.extend(['-F', framework])
            sources.extend(review_host / 'ios' / name for name in ('NextWatch.swift', 'WatchInbox.swift', 'WatchMemo.swift'))
    subprocess.run(['xcrun', 'swiftc', '-typecheck', '-swift-version', '5', '-sdk', path.stdout.strip(),
                    '-target', target, *options, *sources], check=True, timeout=180)
