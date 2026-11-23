#!/usr/bin/env python3
"""Run isolated ABI contracts concurrently, retaining every log and failure."""
import argparse
from concurrent.futures import ThreadPoolExecutor, as_completed
import json
from pathlib import Path
import subprocess
import sys
import time


def run_contract(script, output_directory):
    started = time.monotonic()
    log = output_directory / (script.stem.replace("_", "-") + "-tests.log")
    with log.open("w", encoding="utf-8") as output:
        result = subprocess.run([sys.executable, str(script)], stdout=output, stderr=subprocess.STDOUT)
    return {"script": str(script), "exitCode": result.returncode,
            "seconds": round(time.monotonic() - started, 2), "log": str(log)}


def main():
    # Windows runners may otherwise use a legacy console code page for paths.
    sys.stdout.reconfigure(encoding="utf-8")
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--output-directory", type=Path, required=True)
    parser.add_argument("--workers", type=int, default=4)
    parser.add_argument("scripts", nargs="+", type=Path)
    args = parser.parse_args()
    if args.workers < 1:
        parser.error("--workers must be positive")
    if len({script.stem for script in args.scripts}) != len(args.scripts):
        parser.error("contract names must be unique")
    for script in args.scripts:
        if not script.is_file():
            parser.error(f"missing contract: {script}")
    args.output_directory.mkdir(parents=True, exist_ok=True)
    results = []
    with ThreadPoolExecutor(max_workers=args.workers) as pool:
        pending = {pool.submit(run_contract, script, args.output_directory): script for script in args.scripts}
        for future in as_completed(pending):
            result = future.result()
            results.append(result)
            status = "PASS" if result["exitCode"] == 0 else "FAIL"
            print(f"[{status}] {result['script']} ({result['seconds']}s): {result['log']}", flush=True)
            if result["exitCode"]:
                print(Path(result["log"]).read_text(encoding="utf-8", errors="replace")[-8000:], flush=True)
    results.sort(key=lambda result: result["script"])
    (args.output_directory / "contract-results.json").write_text(
        json.dumps(results, ensure_ascii=False, indent=2) + "\n", encoding="utf-8")
    return int(any(result["exitCode"] != 0 for result in results))


if __name__ == "__main__":
    sys.exit(main())
