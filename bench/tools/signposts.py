import sys, xml.etree.ElementTree as ET, statistics
tree = ET.parse(sys.argv[1]); ids = {}
def val(e):
    if e is None: return None
    if 'ref' in e.attrib: e = ids[e.attrib['ref']]
    return e
rows = []
for row in tree.getroot().iter('row'):
    for e in row.iter():
        if 'id' in e.attrib: ids[e.attrib['id']] = e
    cols = [val(c) for c in row]
    def t(i): return (cols[i].attrib.get('fmt') if cols[i] is not None else None)
    # time, thread, process, event-type, scope, identifier, name, fmt, backtrace, subsystem, category, message
    rows.append(dict(time=int(cols[0].text), ev=t(3), ident=cols[5].text if cols[5] is not None else None, name=t(6), sub=t(9)))
open_ = {}; durs = {}
for r in rows:
    if r['sub'] != 'dev.southern-light.marsdawn-kit': continue
    k = (r['name'], r['ident'])
    if r['ev'] == 'Begin': open_[k] = r['time']
    elif r['ev'] == 'End' and k in open_:
        durs.setdefault(r['name'], []).append((open_.pop(k), (r['time'] - open_.get(k, 0)) if False else r['time']))
for name, lst in sorted(durs.items()):
    d = [(e - b) / 1e6 for b, e in lst]
    warm = d[1:]
    print(f"{name:16s} n={len(d)} first={d[0]:.1f}ms warm_median={statistics.median(warm) if warm else 0:.1f}ms all=" + ' '.join(f"{x:.0f}" for x in d))
