"""Compare launch time, memory and size of the mail apps, as seen from outside."""
import argparse
import csv
import json
import statistics
import subprocess
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
OUT = ROOT / "build/bench/apple-mail"
APPS = {
    "Mailflare Blood": ROOT / "build/Build/Products/Release/Mailflare Blood.app",
    "Mailflare (Swift)": ROOT / "build/bench/round2/swift-app/derived/Build/Products/Release/Mailflare.app",
    "Apple Mail": Path("/System/Applications/Mail.app"),
}


def bundle_bytes(app):
    return sum(p.stat().st_size for p in app.rglob("*") if p.is_file() and not p.is_symlink())


def run():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--runs", type=int, default=5, choices=range(1, 6))
    parser.add_argument("--settle", type=float, default=15, help="seconds before reading memory")
    parser.add_argument("--blood", type=Path, default=APPS["Mailflare Blood"])
    parser.add_argument("--swift", type=Path, default=APPS["Mailflare (Swift)"])
    args = parser.parse_args()
    apps = dict(APPS, **{"Mailflare Blood": args.blood.resolve(), "Mailflare (Swift)": args.swift.resolve()})
    OUT.mkdir(parents=True, exist_ok=True)
    probe = OUT / "probe"
    subprocess.run(["xcrun", "swiftc", "-parse-as-library", "-O", "-module-cache-path", OUT / "modules",
                    ROOT / "benchmarks/AppLaunchProbe.swift", "-o", probe], check=True)
    samples = {name: [] for name in apps}
    skipped = {name: "app not built" for name, app in apps.items() if not app.is_dir()}
    # Rotate which app goes first so none always gets the same place.
    names = list(apps)
    for round_ in range(args.runs):
        for name in names[round_ % len(names):] + names[:round_ % len(names)]:
            if name in skipped:
                continue
            result = json.loads(subprocess.check_output([probe, apps[name], str(args.settle)], text=True))
            print(name, round_ + 1, result, flush=True)
            if result["status"] != "ok":
                skipped[name] = result["status"]
                continue
            samples[name].append(result)
            time.sleep(3)
    target = ROOT / "benchmarks/results/apple-mail.csv"
    with target.open("w", newline="") as file:
        out = csv.writer(file, lineterminator="\n")
        out.writerow(["app", "runs", "window_ms_median", "window_ms_min", "window_ms_max",
                      "footprint_mib_median", "bundle_mib", "note"])
        for name, app in apps.items():
            size = f"{bundle_bytes(app) / 2**20:.2f}" if app.is_dir() else ""
            rows = samples[name]
            values = ["", "", "", ""]
            if rows:
                windows = [r["window_ms"] for r in rows]
                memory = [r["footprint_bytes"] / 2**20 for r in rows if "footprint_bytes" in r]
                values = [f"{statistics.median(windows):.0f}", f"{min(windows):.0f}", f"{max(windows):.0f}",
                          f"{statistics.median(memory):.1f}" if memory else ""]
            out.writerow([name, len(rows), *values, size, skipped.get(name, "")])
    print(target.read_text())


if __name__ == "__main__":
    run()
