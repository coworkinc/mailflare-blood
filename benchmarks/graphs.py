"""Draw comparable elapsed times with a separate zero-based scale for each pair."""
import os
import subprocess
import tempfile
from pathlib import Path
from xml.sax.saxutils import escape

NAVY = "#122844"
GRAY = "#526881"
SWIFT = "#3163c4"
BLOOD = "#c14a27"
MINT = "#00715c"
INBOX = [
    ("today-tab", "Today", "Filter by local calendar day"),
    ("unified-unread", "Unified unread", "Filter and sort newest first"),
    ("unified-page", "Unified page", "Sort and select 50 messages"),
    ("smart-tab-preview", "Nested smart tab", "Text, date and flag rules"),
    ("bulk-group", "Bulk actions", "Group {bulk} moves by account"),
    ("recipients", "Recipient parsing", "{fields} address fields"),
    ("inbox-scope", "Inbox scope", "Filter by folder and account"),
    ("search-merge", "Merge search results", "{count} local and {server} server rows"),
]
CONTENT = [
    ("csv", "CSV search", "10,000 rows, return a page of 50"),
    ("mbox", "Mbox export", "64 messages, 56 unique IDs"),
    ("preview", "HTML previews", "1,000 distinct messages"),
    ("preview-repeat", "Repeat previews", "Same 1,000 messages immediately"),
]
APPS = [
    ("fresh", "Fresh build", "2 builds per variant"),
    ("rebuild", "Unchanged sources", "6 rebuilds per variant"),
    ("bundle", "App bundle", "Regular files in the fresh .app"),
    ("executable", "Executable", "Main binary in the fresh .app"),
]


def draw(summary, number, suite, rows, title, subtitle, tasks, note):
    shapes = ['<svg xmlns="http://www.w3.org/2000/svg" width="1440" height="1080" viewBox="0 0 1440 1080">']
    def box(x, y, w, h, color, r=0):
        shapes.append(f'<rect x="{x}" y="{y}" width="{w}" height="{h}" rx="{r}" fill="{color}"/>')
    def txt(x, y, value, size=20, color=NAVY, weight=400, anchor="start"):
        shapes.append(f'<text x="{x}" y="{y}" font-family="Helvetica, Arial, sans-serif" font-size="{size}" font-weight="{weight}" fill="{color}" text-anchor="{anchor}">{escape(str(value))}</text>')
    box(0, 0, 1440, 1080, "#ffffff")
    box(0, 0, 1440, 8, NAVY)
    txt(60, 62, "MAILFLARE    /    MACOS PERFORMANCE", 18, GRAY, 700)
    txt(1380, 62, f"0{number}    /    04", 18, GRAY, 700, "end")
    txt(58, 125, title, 48, NAVY, 700)
    txt(60, 168, subtitle, 22, GRAY)
    box(60, 202, 1320, 50, "#eef3f8", 8)
    txt(80, 234, "WORKLOAD", 17, GRAY, 700)
    txt(450, 234, "MEDIAN   /   LOWER IS BETTER" if suite != "apps" else "MEDIAN   /   TIME OR SIZE", 17, GRAY, 700)
    for x, label, color in [(1020, "Swift", SWIFT), (1170, "Blood", BLOOD)]:
        box(x-91, 219, 15, 15, color, 3)
        txt(x, 234, label, 20, color, 700, "end")
    txt(1358, 234, "CHANGE", 17, GRAY, 700, "end")
    step = 704 / len(tasks)
    for i, (key, label, caption) in enumerate(tasks):
        row = next(v for v in summary if (v["suite"], v["workload"], v["fixture_rows"]) == (suite, key, rows))
        y = 252 + step * (i + 0.5)
        n = rows or 0
        txt(80, y-3, label, 24, NAVY, 700)
        txt(80, y+23, caption.format(bulk=f"{n//5:,}", fields=f"{n//10:,}", count=f"{n:,}", server=f"{n//5:,}"), 18, GRAY)
        a, b, unit = row["swift_median"], row["blood_median"], row["unit"]
        h = 15 if rows else 22
        for value, color, x, dy in [(a, SWIFT, 1020, -h-3), (b, BLOOD, 1170, 3)]:
            box(450, y+dy, 420, h, "#edf2f7", 4)
            box(450, y+dy, 420*value/max(a,b), h, color, 4)
            places = 2 if unit != "ms" or value >= 10 else (4 if value < 0.1 else 3)
            txt(x, y+7, f"{value:.{places}f} {unit}", 20, color, 700, "end")
        change = row["blood_change_pct"]
        tone = GRAY if abs(change) < 5 else (MINT if change < 0 else "#a43924")
        txt(1358, y+7, f"{change:+.1f}%", 24, tone, 700, "end")
        box(60, y+step/2, 1320, 1, "#d8e1ed")
    txt(60, 998, "Each row starts at zero and scales independently. Change is Blood relative to Swift. " + note, 18, GRAY)
    txt(60, 1040, "Apple M1   /   8 GiB   /   macOS 15.3.2   /   Xcode 16.4   /   Blood 0.0.23", 18, GRAY, 700)
    txt(1380, 1040, "arm64    •    Release", 18, GRAY, 700, "end")
    return "".join(shapes) + "</svg>"


def render_graphs(out, summary):
    pages = [
        ("inbox-10000", "inbox", 10000, "Inbox with 10,000 messages"),
        ("inbox-1000", "inbox", 1000, "Inbox with 1,000 messages"),
        ("content", "content", "", "Attachments, exports and previews"),
        ("builds", "apps", "", "Build time and application size"),
    ]
    details = {
        "inbox": ("30 timed calls per variant and workload. The Blood column includes Swift adapter costs.", INBOX, "The mailbox is synthetic."),
        "content": ("16 timed calls per variant and workload. The exported bytes, preview strings and CSV pages matched.", CONTENT, "File tasks include local I/O."),
        "apps": ("Unsigned Xcode builds in two rounds with reversed build order. Sizes use fresh builds only.", APPS, "System caches stayed warm."),
    }
    paths = []
    env = dict(os.environ, XDG_CACHE_HOME=str(out.parent.parent / "build/bench/cache"))
    with tempfile.TemporaryDirectory() as folder:
        pages_pdf = []
        for number, (name, suite, rows, title) in enumerate(pages, 1):
            data = draw(summary, number, suite, rows, title, *details[suite]).encode()
            png, pdf = out / (name + ".png"), Path(folder) / (name + ".pdf")
            for path, fmt, scale in [(png, "png", "1.5"), (pdf, "pdf", "0.75")]:
                subprocess.run(["rsvg-convert", "-f", fmt, "-z", scale, "-o", path], env=env, input=data, check=True)
            paths.append(png)
            pages_pdf.append(pdf)
        combined = out / "graphs.pdf"
        subprocess.run(["pdfunite", *pages_pdf, combined], check=True)
        paths.append(combined)
    return paths
