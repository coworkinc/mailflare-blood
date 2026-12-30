"""Compile both app implementations, isolate attachment storage and compare results."""
import json
import os
import statistics
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
OUT = ROOT / "build/bench/content"
LIB = OUT.parent / "lib"


def compile_content(name, source):
    dest = OUT / name
    dest.mkdir(parents=True, exist_ok=True)
    chat = (source / "AI/ChatFiles.swift").read_text()
    start = chat.index("private static var root: URL {")
    end = chat.index("private static func folder", start)
    isolated = 'private static var root: URL { URL(fileURLWithPath: ProcessInfo.processInfo.environment["BENCH_FIXTURE"]!, isDirectory: true) }\n'
    (dest / "ChatFiles.swift").write_text(chat[:start] + isolated + chat[end:])
    exporter = (source / "Store/MailExporter.swift").read_text()
    actor = exporter[exporter.index("actor MboxWriter {"):exporter.index("/// What an export needs")]
    (dest / "MboxWriter.swift").write_text("import Foundation\n" + actor)
    args = ["xcrun", "swiftc", "-parse-as-library", "-target", "arm64-apple-macosx15.3",
            "-Osize", "-whole-module-optimization", "-module-cache-path", OUT / "modules",
            ROOT / "benchmarks/ContentRunner.swift", ROOT / "benchmarks/ContentWorkloads.swift",
            dest / "ChatFiles.swift", dest / "MboxWriter.swift", source / "Support/PreviewText.swift"]
    if name == "blood":
        args += [source / "Support/BloodBridge.swift", source / "AI/TableTypes.swift",
                 "-import-objc-header", LIB / "MailflareBlood.h", LIB / "libMailflareBlood.a"]
    subprocess.run(args + ["-o", dest / "run"], check=True)


def run():
    samples = []
    with tempfile.TemporaryDirectory(dir=OUT) as folder:
        reference = None
        for block, name in enumerate(["swift", "blood", "blood", "swift"]):
            dest = Path(folder) / str(block)
            env = dict(os.environ, BENCH_FIXTURE=str(dest), TZ="UTC", LC_ALL="en_US.UTF-8")
            lines = subprocess.check_output([OUT / name / "run"], env=env, text=True).splitlines()
            if reference is None:
                reference = dest
            for index in range(10):
                for file in [f"output-{index}.json", f"export-{index}.mbox"]:
                    if (dest / file).read_bytes() != (reference / file).read_bytes():
                        raise ValueError(f"Different outputs in block {block}, {file}")
            samples.extend(dict(variant=name, block=block, ms=json.loads(line)) for line in lines)
    (OUT / "samples.jsonl").write_text("".join(json.dumps(row) + "\n" for row in samples))
    for workload in sorted(samples[0]["ms"]):
        values = [statistics.median(row["ms"][workload] for row in samples if row["variant"] == variant)
                  for variant in ("swift", "blood")]
        print(workload, *values, "ms", values[0] / values[1], "x")


if __name__ == "__main__":
    if "--run" not in sys.argv:
        compile_content("swift", ROOT.parent / "mailflare-macos/Mailflare")
        compile_content("blood", ROOT / "Mailflare")
    if "--prepare" not in sys.argv:
        run()
