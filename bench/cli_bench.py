#!/usr/bin/env python3
"""End-to-end wall-clock benchmark of `marsdawn export` (kit #321).

Usage: bench/cli_bench.py [--runs N] [--bin PATH] [--out report.json]
Each workload is exported N times to a temp dir with --force; reports min/median/max/stdev
of wall time, plus child user+sys CPU and peak RSS from /usr/bin/time -l (CLI process only;
WebKit's WebContent/GPU/Networking processes are separate and NOT included).
"""
import argparse, json, os, re, statistics, subprocess, sys, tempfile, time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CORPUS = os.path.join(ROOT, "Tests/MarsDawnExportTests/Corpus")
WORKLOADS = [  # name, corpus dir, extra args
    ("mixed-real (655 B, 2 mermaid)", "mixed-real", []),
    ("blocks (9 KB, mermaid+math+code)", "blocks", []),
    ("handout-en (4 KB, mermaid+math)", "handout-en", ["--layout", "handout"]),
    ("manual-en (24 KB, handbook)", "manual-en", ["--layout", "handbook"]),
    ("manual-long-en (79 KB, 30+ pages)", "manual-long-en", ["--layout", "handbook"]),
]

def one(binary, doc, out, extra):
    cmd = ["/usr/bin/time", "-l", binary, "export", doc, "-o", out, "--force", "--json"] + extra
    t0 = time.perf_counter()
    p = subprocess.run(cmd, capture_output=True, text=True)
    wall = time.perf_counter() - t0
    if p.returncode != 0:
        raise SystemExit(f"export failed ({p.returncode}): {p.stdout[:300]} {p.stderr[:300]}")
    rss = int(re.search(r"(\d+)\s+maximum resident set size", p.stderr).group(1))
    user = float(re.search(r"([\d.]+)\s+user", p.stderr).group(1))
    sysc = float(re.search(r"([\d.]+)\s+sys", p.stderr).group(1))
    pages = json.loads(p.stdout).get("pages")
    return wall, user + sysc, rss / 1e6, pages

def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--runs", type=int, default=7)
    ap.add_argument("--bin", default=os.path.join(ROOT, ".build/release/marsdawn"))
    ap.add_argument("--out")
    a = ap.parse_args()
    tmp = tempfile.mkdtemp(prefix="kit321-")
    results = {}
    for name, d, extra in WORKLOADS:
        doc = os.path.join(CORPUS, d, "document.md")
        out = os.path.join(tmp, d + ".pdf")
        one(a.bin, doc, out, extra)  # discarded warm-up (page cache, dyld)
        rows = [one(a.bin, doc, out, extra) for _ in range(a.runs)]
        w = [r[0] for r in rows]
        results[name] = dict(
            runs=a.runs, pages=rows[0][3],
            wall_min=min(w), wall_median=statistics.median(w), wall_max=max(w),
            wall_stdev=statistics.stdev(w) if len(w) > 1 else 0.0,
            cli_cpu_median=statistics.median(r[1] for r in rows),
            cli_rss_mb_median=statistics.median(r[2] for r in rows),
            wall_all=[round(x, 3) for x in w],
        )
        r = results[name]
        print(f"{name:42s} pages={r['pages']:>3} wall median {r['wall_median']:.3f}s "
              f"(min {r['wall_min']:.3f} max {r['wall_max']:.3f} sd {r['wall_stdev']:.3f}) "
              f"cliCPU {r['cli_cpu_median']:.2f}s rss {r['cli_rss_mb_median']:.0f}MB", flush=True)
    if a.out:
        json.dump(results, open(a.out, "w"), indent=2)

if __name__ == "__main__":
    main()
