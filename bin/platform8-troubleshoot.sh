#!/usr/bin/env bash
################################################################################
# Find out what is wrong with the installed platform, why, and how to fix it.
# Run with --help for the options.
################################################################################
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../lib/platform.sh"
run_tool troubleshoot "$@"
