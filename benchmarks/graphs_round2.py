"""Draw the round-two results: Blood before and after, and app launch against Apple Mail."""
import csv
import os
import subprocess
import tempfile
from pathlib import Path
from xml.sax.saxutils import escape

from graphs import BLOOD, GRAY, MINT, NAVY, SWIFT

OUT = Path(__file__).resolve().parent / "results"
BEFORE = "#8496ab"
INBOX = [
    ("smart-tab-preview", "unique", "Custom tab, varied mail", "Every sender and subject differs"),
    ("smart-tab-preview", "default", "Custom tab, repeated mail", "Few distinct senders and subjects"),
    ("unified-page", "default", "First inbox page", "Newest 50 messages"),
    ("recipients", "default", "Recipients", "1,000 address fields"),
    ("inbox-scope", "default", "Inbox filter", "Filter by folder and account"),
    ("search-merge", "default", "Merge search results", "10,000 local and 2,000 server rows"),
    ("bulk-group", "default", "Bulk actions", "Group 2,000 moves by account"),
    ("today-tab", "default", "Today", "Filter by local calendar day"),
    ("unified-unread", "default", "Unread", "Filter and sort newest first"),
]
CONTENT = [
    ("csv", "content", "CSV search", "10,000 rows, return a page of 50"),
    ("preview", "content", "HTML previews", "1,000 distinct messages"),
    ("preview-repeat", "content", "Repeat previews", "Same 1,000 messages again"),
    ("mbox", "content", "Mbox export", "64 messages, 56 unique IDs"),
]
APPS = [("Mailflare Blood", BLOOD), ("Mailflare (Swift)", SWIFT), ("Apple Mail", "#008562")]


class Page:
    def __init__(self, number, title, subtitle):
        self.shapes = ['<svg xmlns="http://www.w3.org/2000/svg" width="1440" height="1080" viewBox="0 0 1440 1080">']
        self.box(0, 0, 1440, 1080, "#ffffff")
        self.box(0, 0, 1440, 8, NAVY)
        self.txt(60, 62, "MAILFLARE    /    ROUND TWO", 18, GRAY, 700)
        self.txt(1380, 62, f"0{number}    /    03", 18, GRAY, 700, "end")
        self.txt(58, 125, title, 48, NAVY, 700)
        self.txt(60, 168, subtitle, 22, GRAY)

    def box(self, x, y, w, h, color, r=0):
        self.shapes.append(f'<rect x="{x}" y="{y}" width="{w}" height="{h}" rx="{r}" fill="{color}"/>')

    def txt(self, x, y, value, size=20, color=NAVY, weight=400, anchor="start"):
        self.shapes.append(f'<text x="{x}" y="{y}" font-family="Helvetica, Arial, sans-serif" font-size="{size}" '
                           f'font-weight="{weight}" fill="{color}" text-anchor="{anchor}">{escape(str(value))}</text>')

    def finish(self, note):
        self.txt(60, 998, note, 18, GRAY)
        self.txt(60, 1040, "Apple M1   /   8 GiB   /   macOS 15.3.2   /   Xcode 16.4   /   Blood 0.0.23", 18, GRAY, 700)
        self.txt(1380, 1040, "arm64    •    Release", 18, GRAY, 700, "end")
        return "".join(self.shapes) + "</svg>"


def ms(value):
    return f"{value:.{1 if value >= 10 else 2 if value >= 1 else 3}f} ms"


def runtime_page(rows, number, title, subtitle, tasks, note):
    page = Page(number, title, subtitle)
    page.box(60, 202, 1320, 50, "#eef3f8", 8)
    page.txt(80, 234, "TASK", 17, GRAY, 700)
    page.txt(450, 234, "TYPICAL TIME   /   LOWER IS BETTER", 17, GRAY, 700)
    for x, label, color in [(970, "Before", BEFORE), (1100, "After", BLOOD)]:
        page.box(x - 92, 219, 15, 15, color, 3)
        page.txt(x, 234, label, 20, NAVY, 700, "end")
    page.txt(1235, 234, "Swift app", 20, GRAY, 700, "end")
    page.txt(1358, 234, "CHANGE", 17, GRAY, 700, "end")
    step = 704 / len(tasks)
    height = 15 if len(tasks) > 4 else 22
    for i, (key, fixture, label, caption) in enumerate(tasks):
        row = max((r for r in rows if (r["workload"], r["fixture"]) == (key, fixture)), key=lambda r: int(r["rows"]))
        y = 252 + step * (i + 0.5)
        before, after = float(row["before_ms"]), float(row["after_ms"])
        page.txt(80, y - 3, label, 24, NAVY, 700)
        page.txt(80, y + 23, caption, 18, GRAY)
        for value, color, dy in [(before, BEFORE, -height - 2), (after, BLOOD, 2)]:
            page.box(450, y + dy, 370, height, "#edf2f7", 4)
            page.box(450, y + dy, 370 * value / max(before, after), height, color, 4)
        page.txt(970, y + 7, ms(before), 20, NAVY, 400, "end")
        page.txt(1100, y + 7, ms(after), 20, NAVY, 700, "end")
        page.txt(1235, y + 7, ms(float(row["swift_original_ms"])), 20, GRAY, 400, "end")
        change = float(row["change_pct"])
        tone = GRAY if abs(change) < 10 else MINT if change < 0 else "#a43924"
        page.txt(1358, y + 7, f"{change:+.0f}%" if round(change) else "0%", 24, tone, 700, "end")
        page.box(60, y + step / 2, 1320, 1, "#d8e1ed")
    return page.finish(note)


def app_page(rows, number):
    page = Page(number, "Opening the app, next to Apple Mail",
                "Middle of 5 openings per app. The thin line shows the fastest and slowest opening.")
    panels = [("Time until a window appears", "window_ms_median", 1000, " s", 2),
              ("Memory 15 seconds later", "footprint_mib_median", 1, " MiB", 0),
              ("App size on disk", "bundle_mib", 1, " MiB", 1)]
    for i, (title, field, scale, unit, places) in enumerate(panels):
        top = 210 + i * 250
        page.box(60, top, 1320, 46, "#eef3f8", 8)
        page.txt(80, top + 30, title, 21, NAVY, 700)
        page.txt(1358, top + 30, "LOWER IS BETTER", 17, GRAY, 700, "end")
        timed = field == "window_ms_median"
        limit = max(float(rows[name]["window_ms_max" if timed else field]) for name, _ in APPS)
        for j, (name, color) in enumerate(APPS):
            y = top + 82 + j * 56
            value = float(rows[name][field])
            page.txt(80, y + 7, name, 22, NAVY, 700)
            page.box(330, y - 14, 850, 28, "#edf2f7", 4)
            page.box(330, y - 14, 850 * value / limit, 28, color, 4)
            if timed:
                low, high = [330 + 850 * float(rows[name][k]) / limit for k in ("window_ms_min", "window_ms_max")]
                for args in [(low, y - 2, high - low, 4), (low - 2, y - 9, 4, 18), (high - 4, y - 9, 4, 18)]:
                    page.box(args[0] - 1, args[1] - 1, args[2] + 2, args[3] + 2, "#ffffff")
                for args in [(low, y - 2, high - low, 4), (low - 2, y - 9, 4, 18), (high - 4, y - 9, 4, 18)]:
                    page.box(*args, NAVY)
            page.txt(1358, y + 8, f"{value / scale:.{places}f}{unit}", 24, NAVY, 700, "end")
    return page.finish("Apps may hold different accounts and amounts of mail. Memory leaves out helper programs. Apps had been opened recently.")


def run():
    runtime = list(csv.DictReader((OUT / "round2-runtime.csv").open()))
    apps = {row["app"]: row for row in csv.DictReader((OUT / "apple-mail.csv").open())}
    note = "Each row has its own scale, starting at zero. Change compares After with Before. Under 10% is shown in gray."
    pages = [
        ("round2-inbox", runtime_page(runtime, 1, "Inbox speed, before and after",
                                      "10,000 made-up messages, 30 timed runs per version.", INBOX, note)),
        ("round2-content", runtime_page(runtime, 2, "Files and previews, before and after",
                                        "32 timed runs per version. Output matched byte for byte.", CONTENT, note)),
        ("round2-apps", app_page(apps, 3)),
    ]
    env = dict(os.environ, XDG_CACHE_HOME=str(OUT.parent.parent / "build/bench/cache"))
    with tempfile.TemporaryDirectory() as folder:
        pdfs = []
        for name, svg in pages:
            pdfs.append(Path(folder) / (name + ".pdf"))
            for path, fmt, scale in [(OUT / (name + ".png"), "png", "1.5"), (pdfs[-1], "pdf", "0.75")]:
                subprocess.run(["rsvg-convert", "-f", fmt, "-z", scale, "-o", path], env=env, input=svg.encode(), check=True)
        subprocess.run(["pdfunite", *pdfs, OUT / "round2-graphs.pdf"], check=True)


if __name__ == "__main__":
    run()
