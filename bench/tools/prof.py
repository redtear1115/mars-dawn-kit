import sys, collections, xml.etree.ElementTree as ET
ids = {}
def res(e):
    while e is not None and 'ref' in e.attrib: e = ids[e.attrib['ref']]
    return e
rows = []
for ev, e in ET.iterparse(sys.argv[1], events=('end',)):
    if 'id' in e.attrib: ids[e.attrib['id']] = e
    if e.tag != 'row': continue
    ch = {c.tag: res(c) for c in e}
    # note: res() of c with ref returns the stored element
    proc = ch['process'].attrib['fmt'] if 'process' in ch else '?'
    t = int(ch['sample-time'].text); w = int(res(ch['weight']).text) if 'weight' in ch else 1000000
    bt = ch.get('tagged-backtrace')
    frames = []
    if bt is not None:
        for f in bt.iter('frame'):
            f = res(f)
            b = f.find('binary'); b = res(b) if b is not None else None
            frames.append((f.attrib.get('name', '?'), b.attrib.get('name', '?') if b is not None else '?'))
    rows.append((t, proc, w, frames))
    e.clear() if False else None
procs = collections.Counter(); 
bench = [r for r in rows if r[1].startswith('marsdawn-bench')]
t0 = min(r[0] for r in bench); t1 = max(r[0] for r in bench)
print(f"bench window {(t1-t0)/1e9:.2f}s")
inwin = [r for r in rows if t0 <= r[0] <= t1]
for r in inwin: procs[r[1]] += r[2]
print("CPU ms per process in window (top 12):")
for p, w in procs.most_common(12): print(f"  {w/1e6:9.0f} ms  {p}")
def report(match, label, n=14):
    rs = [r for r in inwin if match(r[1])]
    tot = sum(r[2] for r in rs)
    print(f"\n== {label}: total {tot/1e6:.0f} ms CPU in window")
    byb = collections.Counter(); byl = collections.Counter(); incl = collections.Counter()
    for t, p, w, fr in rs:
        if fr:
            byb[fr[0][1]] += w; byl[fr[0][0]] += w
            for nm in set(f[0] for f in fr): incl[nm] += w
    print(" leaf by binary:");  [print(f"   {w/tot*100:5.1f}%  {k}") for k, w in byb.most_common(n)]
    print(" leaf symbols:");    [print(f"   {w/tot*100:5.1f}%  {k[:110]}") for k, w in byl.most_common(n)]
    print(" inclusive symbols:"); [print(f"   {w/tot*100:5.1f}%  {k[:110]}") for k, w in incl.most_common(n+10)]
report(lambda p: p.startswith('marsdawn-bench'), 'marsdawn-bench (Swift host process)')
report(lambda p: 'WebContent' in p and True, 'WebContent processes')
report(lambda p: 'GPU' in p and 'WebKit' in p, 'WebKit GPU process', 6)

print("\n=== host process: inclusive CPU of kit-owned frames (binary marsdawn-bench) and key system entry points")
rs = [r for r in inwin if r[1].startswith('marsdawn-bench')]
tot = sum(r[2] for r in rs)
kit = collections.Counter()
for t, p, w, fr in rs:
    seen = set()
    for nm, b in fr:
        if b == 'marsdawn-bench' and nm not in seen:
            seen.add(nm); kit[nm] += w
for nm, w in kit.most_common(25): print(f"   {w/tot*100:5.1f}%  {nm[:130]}")
keys = ['ToUnicodeRepair', 'MarkdownRenderer', 'PDFDocument', 'runManual', 'runHandout', 'DocumentExporter.run(', 'CGPDFScannerScan', 'deflate', '_renderCurrentPageForPrintOperation', 'ManualLayout', 'evaluateJavaScript', 'PDFDocument']
inc = collections.Counter()
for t, p, w, fr in rs:
    for k in keys:
        if any(k in f[0] for f in fr): inc[k] += w
print("key inclusive:"); [print(f"   {w/tot*100:5.1f}%  {k}") for k, w in inc.most_common()]
print("\nprocess names with 'WebKit' or 'Web' in window:")
for p, w in procs.most_common():
    if 'Web' in p or 'print' in p.lower() or 'pbs' in p.lower() or 'cfprefs' in p: print(f"  {w/1e6:9.0f} ms  {p}")
