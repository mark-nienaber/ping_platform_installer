#!/usr/bin/env bash
################################################################################
# Read every product's log as one timeline, find errors, see who signed in and
# trace a request through AM, IDM and DS. Run with --help for the options.
################################################################################
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/../lib/platform.sh"
run_tool logs "$@"
