"""Build only the synthetic, host-side claim review test on macOS."""
from pathlib import Path
import subprocess
import sys

import pytest


PLUGIN = Path(__file__).resolve().parents[3] / 'clients/next/plugins/claim_review'


@pytest.mark.skipif(sys.platform != 'darwin', reason='Apple Foundation and Combine')
def test_next_claim_review(tmp_path):
    program = tmp_path / 'claim-review'
    sources = [
        'Shared/ClaimCard.swift', 'Phone/ClaimSnapshot.swift', 'Phone/ClaimModel.swift',
        'Phone/AppleClaimModel.swift', 'Phone/ClaimReviewSession.swift', 'Tests/ClaimReviewTests.swift',
    ]
    subprocess.run(['xcrun', 'swiftc', '-swift-version', '5', *(PLUGIN / name for name in sources),
                    '-o', program], check=True, timeout=120)
    subprocess.run([program], check=True, timeout=20)
