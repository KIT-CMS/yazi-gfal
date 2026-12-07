#!/bin/sh
# Run all gfal.yazi unit tests. Usage (from anywhere):  tests/run.sh
# Uses luajit if available, else lua.
set -e
cd "$(dirname "$0")/.."
LUA=$(command -v luajit || command -v lua)
status=0
for t in tests/*_test.lua; do
	"$LUA" "$t" || status=1
done
exit $status
