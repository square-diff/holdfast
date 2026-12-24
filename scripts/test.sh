#!/bin/sh
# Builds once, then runs the test groups at the same time. Prints only what matters.
cd "$(dirname "$0")/.." || exit 1
mkdir -p .build
filter() { grep -E "error:|✘|↳|warning:|Test run with" "$1" | grep -vE "Target Platform|Library Version" | cut -c1-300 | sort -u; }
swift build --build-tests > .build/build.log 2>&1 || { filter .build/build.log; exit 1; }
filter .build/build.log
pids=""
for group in ScanTests CheckTests RepairTests ShareTests DriveTests HoldfastCoreTests.ReviewTests SecondReviewTests Recovery ${HOLDFAST_SCREENSHOTS:+ScreenshotTests}; do
  swift test --skip-build --ignore-lock --filter "$group" > ".build/test-$group.log" 2>&1 &
  pids="$pids $!:$group"
done
status=0
for item in $pids; do
  wait "${item%%:*}" || status=1
  echo "${item#*:}: $(filter ".build/test-${item#*:}.log")"
done
exit $status
