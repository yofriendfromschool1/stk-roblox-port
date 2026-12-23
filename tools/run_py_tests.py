#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-or-later
"""Runs every converter test (tools/stk2rbx/test_*.py) with test classes spread over processes.

    python tools/run_py_tests.py [workers=10] [name filter]
"""

from __future__ import annotations

import subprocess
import sys
import time
import unittest
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]


def class_names(suite: unittest.TestSuite) -> list[str]:
    names: dict[str, int] = {}
    stack = [suite]
    while stack:
        for item in stack.pop():
            if isinstance(item, unittest.TestSuite):
                stack.append(item)
            else:
                names.setdefault(f"{type(item).__module__}.{type(item).__qualname__}", 0)
    return sorted(names)


def main() -> int:
    workers = int(sys.argv[1]) if len(sys.argv) > 1 else 10
    wanted = sys.argv[2] if len(sys.argv) > 2 else ""
    sys.path.insert(0, str(ROOT))
    modules = [f"tools.stk2rbx.{p.stem}" for p in sorted((ROOT / "tools" / "stk2rbx").glob("test_*.py"))]
    loader = unittest.TestLoader()
    names = [n for n in class_names(loader.loadTestsFromNames(modules)) if wanted in n]
    if loader.errors:
        print("\n".join(loader.errors))
        return 1

    def run(name: str) -> tuple[str, float, int, str]:
        started = time.time()
        proc = subprocess.run(
            [sys.executable, "-m", "unittest", name], cwd=ROOT, capture_output=True, text=True, encoding="utf-8", errors="replace"
        )
        return name, time.time() - started, proc.returncode, proc.stderr + proc.stdout

    failed, ran, timings = 0, 0, []
    with ThreadPoolExecutor(workers) as pool:
        for name, seconds, code, text in pool.map(run, names):
            timings.append((seconds, name))
            line = next((x for x in text.splitlines() if x.startswith("Ran ")), "")
            ran += int(line.split()[1]) if line else 0
            if code != 0:
                failed += 1
                print(f"FAILED {name}\n{text[-3000:]}")
    for seconds, name in sorted(timings, reverse=True)[:5]:
        print(f"SLOW {seconds:.1f}s {name}")
    print(f"Summary: {ran} tests in {len(names)} classes, {failed} class(es) failed")
    return 1 if failed or not names else 0


if __name__ == "__main__":
    raise SystemExit(main())
