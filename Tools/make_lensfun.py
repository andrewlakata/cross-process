#!/usr/bin/env python3
"""Turns Lensfun's lens database (its version_1 XML files) into
Sources/Lenses/Data/lensfun.json, the compact form the app reads.

    python3 Tools/make_lensfun.py /path/to/lensfun/version_1

Lensfun's database is by the Lensfun contributors, under CC BY-SA 3.0
(https://creativecommons.org/licenses/by-sa/3.0/): see
Sources/Lenses/Data/LENSFUN-LICENSE.txt. Only rectilinear lenses are kept,
and only what the app uses of each: names, mounts, crop factor, aspect
ratio, and the distortion, TCA and vignetting calibrations.
"""
import glob, json, os, sys
import xml.etree.ElementTree as ET

def names(el, tag):
    """Every spelling of a name: the plain one first, then translations."""
    found = [e.text.strip() for e in el.findall(tag) if e.text and 'lang' not in e.attrib]
    found += [e.text.strip() for e in el.findall(tag) if e.text and 'lang' in e.attrib]
    return list(dict.fromkeys(found))

def num(v, default=0.0):
    try: return float(v)
    except (TypeError, ValueError): return default

def aspect(text):
    if not text: return 1.5
    if ':' in text:
        a, b = text.split(':'); a, b = float(a), float(b)
    else:
        a, b = float(text), 1.0
    return max(a, b) / min(a, b)

src = sys.argv[1]
out = {"source": "Lensfun database (lensfun.github.io), CC BY-SA 3.0", "mounts": {}, "cameras": [], "lenses": []}
for path in sorted(glob.glob(os.path.join(src, '*.xml'))):
    root = ET.parse(path).getroot()
    for m in root.findall('mount'):
        out["mounts"].setdefault(m.findtext('name').strip(), []).extend(
            c.text.strip() for c in m.findall('compat') if c.text)
    for c in root.findall('camera'):
        crop = num(c.findtext('cropfactor'), 1.0)
        out["cameras"].append({"maker": names(c, 'maker'), "model": names(c, 'model'),
                               "mount": (c.findtext('mount') or '').strip(), "crop": crop})
    for l in root.findall('lens'):
        kind = (l.findtext('type') or 'rectilinear').strip()
        if kind != 'rectilinear': continue
        cal = l.find('calibration')
        if cal is None: continue
        lens = {"maker": names(l, 'maker'), "model": names(l, 'model'),
                "mounts": [m.text.strip() for m in l.findall('mount') if m.text],
                "crop": num(l.findtext('cropfactor'), 1.0), "aspect": aspect(l.findtext('aspect-ratio'))}
        dist, tca, vig = [], [], []
        for d in cal.findall('distortion'):
            model = d.get('model', 'ptlens'); f = num(d.get('focal'))
            if model == 'ptlens': dist.append([f, 0, num(d.get('a')), num(d.get('b')), num(d.get('c'))])
            elif model == 'poly3': dist.append([f, 1, num(d.get('k1')), 0, 0])
            elif model == 'poly5': dist.append([f, 2, num(d.get('k1')), num(d.get('k2')), 0])
        for t in cal.findall('tca'):
            model = t.get('model', 'poly3'); f = num(t.get('focal'))
            if model == 'linear':
                tca.append([f, num(t.get('kr'), 1), 0, 0, num(t.get('kb'), 1), 0, 0])
            elif model == 'poly3':
                tca.append([f, num(t.get('vr'), 1), num(t.get('cr')), num(t.get('br')),
                            num(t.get('vb'), 1), num(t.get('cb')), num(t.get('bb'))])
        for v in cal.findall('vignetting'):
            if v.get('model', 'pa') != 'pa': continue
            vig.append([num(v.get('focal')), num(v.get('aperture')), num(v.get('distance'), 1000),
                        num(v.get('k1')), num(v.get('k2')), num(v.get('k3'))])
        if not (dist or tca or vig): continue
        # Distortion and TCA entries as given; vignetting kept at the
        # farthest distance calibrated for each focal length and aperture.
        far = {}
        for e in vig:
            key = (e[0], e[1])
            if key not in far or e[2] > far[key][2]: far[key] = e
        lens.update(distortion=sorted(dist), tca=sorted(tca),
                    vignetting=sorted([e[0], e[1], e[3], e[4], e[5]] for e in far.values()))
        out["lenses"].append(lens)
for k in out["mounts"]: out["mounts"][k] = sorted(set(out["mounts"][k]))
dest = os.path.join(os.path.dirname(__file__), '..', 'Sources', 'Lenses', 'Data', 'lensfun.json')
with open(dest, 'w') as f: json.dump(out, f, separators=(',', ':'))
print(f"{len(out['lenses'])} lenses, {len(out['cameras'])} cameras -> {os.path.normpath(dest)} "
      f"({os.path.getsize(dest) // 1024} KB)")
