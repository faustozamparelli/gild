#!/bin/sh
# Builds and opens Ciak. Extra arguments go to the app (e.g. --selftest 6).
set -eu
cd "$(dirname "$0")/.."
scripts/build.sh
if [ $# -gt 0 ]; then open -n build/Gild.app --args "$@"; else open build/Gild.app; fi
