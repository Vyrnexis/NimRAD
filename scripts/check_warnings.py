"""Check warning counts per module and category with the pinned Linux compiler."""
import argparse
from collections import Counter
from pathlib import Path
import re
import subprocess
import sys

ROOT = Path(__file__).resolve().parents[1]
BASELINE = ROOT / "scripts/warnings.txt"
ENTRIES = ["src/nimrad.nim"]
WARNING = re.compile(r"^(.+\.nim)\((\d+, \d+)\) Warning: (.*)$")


def collect():
    seen = {}
    for entry in ENTRIES:
        run = subprocess.run(["nim", "check", "--colors:off", "--hints:off", entry],
                             cwd=ROOT, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                             text=True)
        if run.returncode:
            sys.exit(run.stdout or f"nim check failed for {entry}")
        for line in run.stdout.splitlines():
            match = WARNING.match(line)
            if not match:
                if " Warning: " in line:
                    sys.exit(f"Unexpected diagnostic format: {line}")
                continue
            path, location, message = match.groups()
            source = (ROOT / path).resolve()
            if not source.is_relative_to(ROOT):
                continue
            relative = source.relative_to(ROOT)
            if (relative.parts[0] not in ("src", "tools") or "third_party" in relative.parts
                    or relative.parts[:4] == ("src", "nimvcl", "private", "nif")):
                continue
            kind = re.search(r"\[(\w+)\]$", message)
            key = (relative.as_posix(), kind[1] if kind else "Other")
            seen[key, location] = line
    return seen


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--update", action="store_true")
    args = parser.parse_args()
    version = subprocess.check_output(["nim", "--version"], text=True).splitlines()[0]
    if not version.startswith("Nim Compiler Version 2.4.4 [Linux: amd64]"):
        sys.exit(f"Expected Nim 2.4.4 on Linux amd64, found {version}")
    seen = collect()
    counts = Counter(key for key, location in seen)
    print(f"{len(seen)} unique warnings across {len(ENTRIES)} compiler runs")
    if args.update:
        BASELINE.write_text("".join(f"{path} {kind} {count}\n"
                                    for (path, kind), count in sorted(counts.items())))
        return
    allowed = Counter()
    for line in BASELINE.read_text().splitlines():
        path, kind, count = line.rsplit(" ", 2)
        allowed[path, kind] = int(count)
    increases = counts - allowed
    for key in sorted(increases):
        print(f"{key[0]} [{key[1]}] {allowed[key]} -> {counts[key]}")
        for (group, location), diagnostic in seen.items():
            if group == key:
                print(diagnostic)
    if increases:
        sys.exit("Compiler warning counts increased")


if __name__ == "__main__":
    main()
