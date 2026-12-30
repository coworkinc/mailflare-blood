"""Export only a complete default run. No compilation or timing takes place here."""
import csv
import json
import math
import statistics
import zipfile
from collections import defaultdict
from pathlib import Path

from graphs import render_graphs

BASE = Path(__file__).resolve().parent
DATA = BASE.parent / "build/bench"
OUT = BASE / "results"


def records(suite):
    return [json.loads(line) for line in (DATA / suite / "samples.jsonl").read_text().splitlines()]


def save_csv(name, rows):
    path = OUT / name
    with path.open("w", newline="", encoding="utf-8") as out:
        writer = csv.DictWriter(out, fieldnames=list(rows[0]))
        writer.writeheader()
        writer.writerows(rows)
    return path


def collect():
    groups = defaultdict(lambda: {"swift": [], "blood": []})
    samples = []
    def add(suite, task, rows, items, variant, block, sample, ms):
        groups[suite, task, rows, items, "ms"][variant].append(ms)
        samples.append(dict(suite=suite, workload=task, fixture_rows=rows, items=items,
                            variant=variant, block=block, sample_in_block=sample, elapsed_ms=ms))
    blocks = defaultdict(int)
    for batch in records("inbox"):
        size, task = batch["fixtureRows"], batch["workload"]
        blocks[size, task] += 1
        for n, ns in enumerate(batch["nanoseconds"], 1):
            add("inbox", task, size, batch["itemsPerCall"], batch["variant"].lower(),
                blocks[size, task], n, ns / 1e6)
    sizes = {"preview": 1000, "preview-repeat": 1000, "mbox": 64, "csv": 10000}
    position = defaultdict(int)
    for batch in records("content"):
        block = batch["block"] + 1
        position[block] += 1
        for task, ms in batch["ms"].items():
            add("content", task, "", sizes[task], batch["variant"], block, position[block], ms)
    apps = records("apps")
    if {(a["variant"], a["trial"], a["iteration"]) for a in apps} != {
        (v, t, i) for v in ["swift", "blood"] for t in [1, 2] for i in range(4)
    }:
        raise ValueError("Run both build rounds before exporting")
    for row in apps:
        variant = row["variant"]
        fresh = row["iteration"] == 0
        groups["apps", "fresh" if fresh else "rebuild", "", "", "s"][variant].append(row["seconds"])
        if fresh:
            for field in ["bundle", "executable"]:
                groups["apps", field, "", "", "MiB"][variant].append(row[field + "_bytes"] / 2**20)
    summary = []
    for (suite, task, rows, items, unit), pair in sorted(groups.items()):
        expected = {"inbox": 30, "content": 16, "apps": 6 if task == "rebuild" else 2}[suite]
        if any(len(values) != expected for values in pair.values()):
            raise ValueError(f"Incomplete {task} samples")
        swift, blood = [statistics.median(pair[k]) for k in ("swift", "blood")]
        result = dict(suite=suite, workload=task, fixture_rows=rows, items=items, unit=unit,
                      samples_per_variant=expected, swift_median=round(swift, 7), blood_median=round(blood, 7),
                      blood_change_pct=round(100 * (blood / swift - 1), 3), swift_over_blood=round(swift / blood, 5))
        for key, values in pair.items():
            result[key + "_p95"] = sorted(values)[math.ceil(0.95 * len(values)) - 1] if unit == "ms" else ""
            result[key + "_min"] = round(min(values), 7)
            result[key + "_max"] = round(max(values), 7)
        summary.append(result)
    if len(summary) != 24:
        raise ValueError("Expected both inbox sizes, content and app measurements")
    return summary, samples, apps


def export():
    summary, samples, apps = collect()
    OUT.mkdir(exist_ok=True)
    files = [save_csv("summary.csv", summary), save_csv("runtime-samples.csv", samples),
             save_csv("build-samples.csv", apps)]
    files.extend(render_graphs(OUT, summary))
    with zipfile.ZipFile(OUT / "mailflare-benchmarks.zip", "w", zipfile.ZIP_DEFLATED) as archive:
        for path in files + [BASE / "README.md"]:
            archive.write(path, path.name)
    print(len(samples), "runtime samples,", len(apps), "builds,", len(summary), "comparisons")


if __name__ == "__main__":
    export()
