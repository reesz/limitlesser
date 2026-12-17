#!/usr/bin/env bash
# Test, archive and upload a TestFlight build via fastlane.
# Usage: scripts/release-testflight.sh [notes:"What to test"] [skip_tests:true] [build_only:true]
set -euo pipefail
cd "$(dirname "$0")/../ios"
exec fastlane release "$@"
