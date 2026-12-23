#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
source scripts/swift-env.sh

# A menu command posted by a test reaches every window open in the process, so tests with windows take turns.
if [[ "${SLATRIX_HOSTED_UI_CHECKS:-}" == 1 ]]; then swift_test_args+=(--no-parallel); fi

scripts/build-sdk.sh
swift test "${swift_test_args[@]}" "$@"
