#!/usr/bin/env bash
set -euo pipefail
source "$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)/test-env.sh"
SCHED_TEST_SUBCASE=release_consistency SCHED_TEST_PART=17 bash "$(dirname -- "${BASH_SOURCE[0]}")/scheduler-gates.test.sh"
