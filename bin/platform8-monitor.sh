#!/usr/bin/env bash
################################################################################
# Live dashboard of the platform. Run with --help for the keys and options.
################################################################################
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../lib/platform.sh"
run_tool monitor "$@"
