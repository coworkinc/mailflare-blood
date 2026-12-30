"""Measure unsigned arm64 builds in isolated, disposable Xcode workspaces."""
import json
import shutil
import subprocess
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
OUT = ROOT / "build/bench/apps"


def stage(work, name):
    source = ROOT if name == "blood" else ROOT.parent / "mailflare-macos"
    dest = work / source.name
    shutil.copytree(source / "Mailflare", dest / "Mailflare")
    project = Path("Mailflare.xcodeproj/project.pbxproj")
    (dest / project.parent).mkdir()
    shutil.copyfile(source / project, dest / project)
    if name == "blood":
        shutil.copytree(source / "scripts", dest / "scripts")
        for path in source.glob("*.blood"):
            shutil.copyfile(path, dest / path.name)
    return dest


def measure(dest, name, trial, iteration):
    app_name = "Mailflare Blood" if name == "blood" else "Mailflare"
    derived = dest.parent / ("Derived-" + name)
    command = ["xcodebuild", "-project", "Mailflare.xcodeproj", "-scheme", "Mailflare",
               "-configuration", "Release", "-destination", "platform=macOS,arch=arm64",
               "-derivedDataPath", str(derived), "CODE_SIGNING_ALLOWED=NO", "-quiet", "build"]
    log = OUT / f"{trial}-{name}-{iteration}.log"
    with log.open("w") as output:
        start = time.perf_counter()
        result = subprocess.run(command, cwd=dest, stdout=output, stderr=subprocess.STDOUT)
        elapsed = time.perf_counter() - start
    if result.returncode:
        raise RuntimeError(f"Build failed, see {log}")
    app = derived / "Build/Products/Release" / (app_name + ".app")
    return dict(variant=name, trial=trial, iteration=iteration, seconds=elapsed,
                executable_bytes=(app / "Contents/MacOS" / app_name).stat().st_size,
                bundle_bytes=sum(p.stat().st_size for p in app.rglob("*") if p.is_file() and not p.is_symlink()))


def run():
    OUT.mkdir(parents=True, exist_ok=True)
    with (OUT / "samples.jsonl").open("w") as samples:
        for trial, order in enumerate([("swift", "blood"), ("blood", "swift")], 1):
            with tempfile.TemporaryDirectory(dir=OUT) as folder:
                work = Path(folder)
                (work / "mailflare-core").symlink_to(ROOT.parent / "mailflare-core", target_is_directory=True)
                projects = {name: stage(work, name) for name in order}
                for iteration in range(4):
                    for name in order:
                        row = measure(projects[name], name, trial, iteration)
                        print(json.dumps(row), file=samples, flush=True)
                        print(name, trial, iteration, round(row["seconds"], 3), flush=True)


if __name__ == "__main__":
    run()
