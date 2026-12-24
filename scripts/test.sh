#!/bin/sh
# Runs the tests and prints only what matters.
cd "$(dirname "$0")/.." || exit 1
swift test > .build/test.log 2>&1
status=$?
grep -E "error:|✘|warning:|Test run with" .build/test.log | cut -c1-300 | sort -u
exit $status
