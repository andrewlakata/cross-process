#!/usr/bin/env python3
"""Convert a Look profile (.xmp) into open files.

Writes, per profile, a folder holding:
  preset.json      the draft preset, in this app's proposed format
  rgb-table.cube   the profile's 3D RGB table, if it has one
  look-table.json  the profile's hue/saturation/value table, if it has one

Usage:
  python3 convert_profile.py <profile.xmp or folder of them> <output folder>

Format notes (reverse-engineered; check against reference renders):
- Each table is stored as crs:Table_<id>: a base-85 alphabet, groups of
  5 characters -> 4 bytes little-endian, least significant digit first. The
  first 4 bytes are the uncompressed size, then a zlib stream.
- Look table: uint32 type (0), version (1), hue, sat and value divisions, then
  hue*sat*val float32 triples (hue shift in degrees, saturation scale, value
  scale), then a uint32 encoding (0 = linear, as in the DNG spec).
- RGB table: uint32 type (1), version (1), dimensions (3), divisions (N), then
  N^3 int16 triples, each a delta from the identity grid value on a 0..65535
  scale, then trailer fields read here as primaries, gamma, gamut handling and
  the amount range.
- RGB axis orientation: outermost index and first channel = red. Confirmed
  against reference renders of a ColorChecker, as were the stages: the HSV
  table on scene-linear ProPhoto, the curve and RGB table on ProPhoto gamma
  1.8 after the display transform.

Checks: that calibration holds for profiles built the same way. Each
profile is compared against it (table colour space and gamma, base profile,
channel curves, saturation refinement, any other develop settings); those
that differ are still converted, with warnings printed and stored in
preset.json under "warnings", and should be checked against a reference
render before use.
"""
import json
import re
import struct
import sys
import zlib
from pathlib import Path

SWAP_RB = False

ALPHABET = "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ.-:+=^!/*?`'|()[]{}@%$#"
INDEX = {c: i for i, c in enumerate(ALPHABET)}

# Trailer enums, as guessed from the DNG SDK's naming. Unconfirmed.
PRIMARIES = {0: "sRGB", 1: "Adobe RGB", 2: "ProPhoto RGB", 3: "Display P3", 4: "Rec. 2020"}
GAMMA = {0: "linear", 1: "sRGB", 2: "gamma 1.8", 3: "gamma 2.2", 4: "Rec. 2020"}


def unescape(s):
    return (s.replace("&quot;", '"').replace("&apos;", "'")
             .replace("&lt;", "<").replace("&gt;", ">").replace("&amp;", "&"))


def decode_table(text):
    out = bytearray()
    for i in range(0, len(text), 5):
        chunk = text[i:i + 5]
        v = 0
        for c in reversed(chunk):
            v = v * 85 + INDEX[c]
        n = 4 if len(chunk) == 5 else len(chunk) - 1
        out += struct.pack("<I", v & 0xFFFFFFFF)[:n]
    declared = struct.unpack("<I", out[:4])[0]
    raw = zlib.decompress(bytes(out[4:]))
    if len(raw) != declared:
        raise ValueError(f"table size {len(raw)} != declared {declared}")
    return raw


def attr(src, name):
    m = re.search(rf'crs:{name}="([^"]*)"', src)
    return unescape(m.group(1)) if m else None


def alt_text(src, name):
    m = re.search(rf"<crs:{name}>.*?<rdf:li[^>]*>([^<]*)</rdf:li>", src, re.S)
    return unescape(m.group(1)) if m else ""


def curve(src, name):
    m = re.search(rf"<crs:{name}>(.*?)</crs:{name}>", src, re.S)
    if not m:
        return None
    pts = re.findall(r"<rdf:li>\s*(\d+)\s*,\s*(\d+)\s*</rdf:li>", m.group(1))
    pts = [[int(a), int(b)] for a, b in pts]
    return None if pts == [[0, 0], [255, 255]] else pts


def parse_look(raw):
    kind, version, hd, sd, vd = struct.unpack("<5I", raw[:20])
    if kind != 0 or version != 1:
        raise ValueError(f"unexpected look table header {kind}, {version}")
    n = hd * sd * vd
    flat = struct.unpack(f"<{n * 3}f", raw[20:20 + n * 12])
    tail = raw[20 + n * 12:]
    encoding = struct.unpack("<I", tail[:4])[0] if len(tail) >= 4 else 0
    entries = [[round(x, 6) for x in flat[i:i + 3]] for i in range(0, len(flat), 3)]
    return {
        "hueDivisions": hd, "satDivisions": sd, "valDivisions": vd,
        "order": "value outermost, then hue, then saturation (DNG LookTable order)",
        "entry": ["hueShiftDegrees", "saturationScale", "valueScale"],
        "encoding": "linear" if encoding == 0 else f"unknown ({encoding})",
        "entries": entries,
    }


def parse_rgb(raw):
    kind, version, dims, n = struct.unpack("<4I", raw[:16])
    if kind != 1 or dims != 3:
        raise ValueError(f"unexpected RGB table header {kind}, {dims}")
    count = n ** 3 * 3
    deltas = struct.unpack(f"<{count}h", raw[16:16 + count * 2])
    tail = raw[16 + count * 2:]
    fields = struct.unpack(f"<{len(tail) // 4}I", tail[: len(tail) // 4 * 4])
    nominal = [i * 65535 / (n - 1) for i in range(n)]

    def sample(a, b, c):  # a outermost index
        k = ((a * n) + b) * n + c
        d = deltas[3 * k:3 * k + 3]
        idx = (a, b, c)
        return [((round(nominal[idx[j]]) + d[j]) & 0xFFFF) / 65535 for j in range(3)]

    meta = {
        "size": n,
        "primaries": PRIMARIES.get(fields[0], f"unknown ({fields[0]})") if fields else "unknown",
        "transfer": GAMMA.get(fields[1], f"unknown ({fields[1]})") if len(fields) > 1 else "unknown",
        "amountMax": struct.unpack("<f", struct.pack("<I", fields[-1]))[0] if fields else 1.0,
        "trailerFields": list(fields),
        "note": "primaries, transfer and axis order are inferred, not confirmed",
    }
    return sample, meta


def write_cube(path, title, sample, n):
    lines = [f'TITLE "{title}"', f"LUT_3D_SIZE {n}", "DOMAIN_MIN 0 0 0", "DOMAIN_MAX 1 1 1"]
    # .cube order: red changes fastest, blue slowest.
    for b in range(n):
        for g in range(n):
            for r in range(n):
                if SWAP_RB:
                    v = sample(b, g, r)[::-1]
                else:
                    v = sample(r, g, b)
                lines.append(" ".join(f"{x:.6f}" for x in v))
    path.write_text("\n".join(lines) + "\n")


# What the calibrated profile looked like.
CALIBRATED_TRAILER = (2, 2, 0, 0, 0, 0)   # ProPhoto, gamma 1.8, then four fields seen as zero
CALIBRATED_BASE = "Adobe Standard"
# crs: names a Look profile carries besides its tables and curve.
PROFILE_FIELDS = {
    "PresetType", "LookTable", "RGBTable", "UUID", "ProcessVersion", "CameraProfile", "Cluster",
    "SupportsAmount", "SupportsColor", "SupportsMonochrome", "SupportsHighDynamicRange",
    "SupportsNormalDynamicRange", "SupportsSceneReferred", "SupportsOutputReferred", "RequiresRGBTables",
    "CameraModelRestriction", "Copyright", "ContactInfo", "Version", "ConvertToGrayscale", "ShowInPresets",
    "ShowInQuickActions", "HasSettings", "Group", "Name", "ShortName", "SortName", "Amount", "Description",
    "CameraProfileDigest", "ToneCurvePV2012", "ToneCurvePV2012Red", "ToneCurvePV2012Green",
    "ToneCurvePV2012Blue", "CurveRefineSaturation",
}


def checks(src, trailer, hsv_encoding):
    """How this profile differs from the calibrated one; empty if it does not."""
    out = []
    if trailer is not None and tuple(trailer[:-1]) != CALIBRATED_TRAILER:
        out.append(f"RGB table colour space / gamma fields {list(trailer[:-1])}, "
                   f"calibrated {list(CALIBRATED_TRAILER)}: the app reads every table as ProPhoto gamma 1.8")
    if hsv_encoding not in (None, "linear"):
        out.append(f"HSV table encoding {hsv_encoding}, calibrated linear")
    base = attr(src, "CameraProfile")
    if base != CALIBRATED_BASE:
        out.append(f"built on {base!r}, calibrated on {CALIBRATED_BASE!r}: expect a looser match")
    for channel in ("Red", "Green", "Blue"):
        if curve(src, f"ToneCurvePV2012{channel}"):
            out.append(f"has a {channel.lower()} channel curve, which the app does not apply")
    refine = attr(src, "CurveRefineSaturation")
    if refine not in (None, "100"):
        out.append(f"CurveRefineSaturation {refine}, calibrated 100")
    names = set(re.findall(r'crs:(\w+)="', src)) | set(re.findall(r"<crs:(\w+)>", src))
    other = sorted(n for n in names if n not in PROFILE_FIELDS and not n.startswith("Table_"))
    if other:
        out.append("other develop settings, not converted: " + ", ".join(other))
    return out


def slug(name):
    # Keep the sign of a nonzero number: "+1EV" and "-1EV" are different
    # profiles. Zero stays unsigned ("+0EV" -> "0ev").
    signed = re.sub(r"([+-])(0*[1-9][0-9]*(?:\.[0-9]+)?)",
                    lambda m: ("plus" if m.group(1) == "+" else "minus") + m.group(2), name.lower())
    return re.sub(r"[^a-z0-9]+", "-", signed).strip("-") or "profile"


WRITTEN = set()


def convert(xmp, out_root):
    src = xmp.read_text(encoding="utf-8")
    if attr(src, "PresetType") != "Look":
        print(f"skip {xmp.name}: not a Look profile")
        return None
    name = alt_text(src, "Name") or xmp.stem
    out = out_root / slug(name)
    if out in WRITTEN:   # two profiles with one name in this run: keep both
        n = 2
        while out_root / f"{slug(name)}-{n}" in WRITTEN:
            n += 1
        out = out_root / f"{slug(name)}-{n}"
    WRITTEN.add(out)
    out.mkdir(parents=True, exist_ok=True)
    look = {}
    trailer, hsv_encoding = None, None

    look_id = attr(src, "LookTable")
    if look_id:
        table = parse_look(decode_table(attr(src, f"Table_{look_id}")))
        hsv_encoding = table.get("encoding")
        (out / "look-table.json").write_text(json.dumps(table))
        look["hsvTable"] = {"file": "look-table.json", "hueDivisions": table["hueDivisions"],
                            "satDivisions": table["satDivisions"], "valDivisions": table["valDivisions"]}

    rgb_id = attr(src, "RGBTable")
    amount_max = 1.0
    if rgb_id:
        sample, meta = parse_rgb(decode_table(attr(src, f"Table_{rgb_id}")))
        trailer = meta["trailerFields"]
        write_cube(out / "rgb-table.cube", name, sample, meta["size"])
        amount_max = meta.pop("amountMax")
        look["rgbTable"] = {"file": "rgb-table.cube", **meta}

    curves = {k: curve(src, f"ToneCurvePV2012{s}") for k, s in
              [("master", ""), ("red", "Red"), ("green", "Green"), ("blue", "Blue")]}
    curves = {k: v for k, v in curves.items() if v}
    if curves:
        look["toneCurve"] = {"scale": "0-255 input, 0-255 output", **curves}

    look["amount"] = {"default": 1.0, "min": 0.0, "max": amount_max}

    preset = {
        "format": "preset/0.1-draft",
        "name": name,
        "group": alt_text(src, "Group"),
        "source": {
            "type": "Look profile (.xmp)",
            "file": xmp.name,
            "uuid": attr(src, "UUID"),
            "processVersion": attr(src, "ProcessVersion"),
        },
        "baseProfile": {
            "name": attr(src, "CameraProfile"),
            "note": "The camera profile it was built on. A faithful match needs it as the input profile; "
                    "otherwise the look sits on this app's own matrix or DCP.",
        },
        "look": look,
        "settings": {},
    }
    warnings = checks(src, trailer, hsv_encoding)
    if warnings:
        preset["warnings"] = warnings
    (out / "preset.json").write_text(json.dumps(preset, indent=2) + "\n")
    print(f"wrote {out}" + "".join(f"\n  warning: {w}" for w in warnings))
    return not warnings


def main():
    if len(sys.argv) != 3:
        sys.exit(__doc__)
    src, out_root = Path(sys.argv[1]), Path(sys.argv[2])
    files = sorted(src.glob("**/*.xmp")) if src.is_dir() else [src]
    tally = {True: 0, False: 0, None: 0, "failed": 0}
    for f in files:
        try:
            tally[convert(f, out_root)] += 1
        except Exception as e:  # keep going through a whole pack
            print(f"failed {f.name}: {e}")
            tally["failed"] += 1
    print(f"{tally[True]} converted as calibrated, {tally[False]} with warnings, "
          f"{tally[None]} skipped, {tally['failed']} failed")


if __name__ == "__main__":
    main()
