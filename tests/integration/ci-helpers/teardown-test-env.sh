#!/usr/bin/env bash
# Called with if: always() to clean up after a passing or failing integration run.
set -euo pipefail

# shellcheck source=tests/integration/ci-helpers/boot-test-env.sh
source "$(dirname "${BASH_SOURCE[0]}")/boot-test-env.sh"
ci_request teardown "${1:-}"
