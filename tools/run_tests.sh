#!/usr/bin/env bash
# SPDX-License-Identifier: GPL-3.0-or-later
# Runs the whole Lune suite in parallel shards and fails if any shard fails. Usage: tools/run_tests.sh [shards=12]
cd "$(dirname "$0")/.." || exit 1
shards=${1:-12}
out=$(mktemp -d)
pids=()
for i in $(seq 1 "$shards"); do
	lune run tests/run.luau "$i/$shards" >"$out/$i.txt" 2>&1 &
	pids+=($!)
done
status=0
for pid in "${pids[@]}"; do wait "$pid" || status=1; done
grep -h "^FAIL" "$out"/*.txt
for i in $(seq 1 "$shards"); do
	grep -q "^Summary:" "$out/$i.txt" || { echo "shard $i did not finish:"; tail -5 "$out/$i.txt"; status=1; }
done
grep -h "^SLOW" "$out"/*.txt | sort -t' ' -k2 -rn | head -12
grep -h "^Summary:" "$out"/*.txt | awk '{p+=$2; f+=$4} END {printf "Summary: %d passed, %d failed\n", p, f}'
rm -r "$out"
exit $status
