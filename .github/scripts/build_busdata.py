"""国土数値情報のバス停留所（P11）とバスルート（N07）から、4社分だけを取り出してアプリ用のJSONにする。"""
import json, sys, os, glob, collections

raw, out = sys.argv[1], sys.argv[2]
os.makedirs(out, exist_ok=True)
OPS = {"kanachu": ["神奈川中央交通", "神奈中"], "enoden": ["江ノ電バス", "江ノ島電鉄"], "sotetsu": ["相鉄バス"], "odakyu": ["小田急バス"]}

def load(pattern):
    files = [f for f in glob.glob(os.path.join(raw, pattern), recursive=True) if f.endswith(".geojson")]
    print("geojson:", files)
    if not files:
        return []
    for enc in ("utf-8", "utf-8-sig", "cp932"):
        try:
            with open(files[0], encoding=enc) as fp:
                return json.load(fp)["features"]
        except Exception as e:
            print("enc", enc, e)
    return []

def op_of(text):
    for code, words in OPS.items():
        if any(w in text for w in words):
            return code
    return None

stops = load("p11/**/*")
print("P11 features:", len(stops))
if stops:
    print("P11 keys:", list(stops[0]["properties"].keys())[:40])
    for f in stops:
        p = f["properties"]
        if any(str(v) in ("矢沢", "本郷小学校前", "鍛冶ケ谷", "鍛冶ヶ谷") for v in p.values()):
            print("SAMPLE", json.dumps(p, ensure_ascii=False)[:600], f["geometry"]["coordinates"])

routes = load("n07/**/*")
print("N07 features:", len(routes))
if routes:
    print("N07 keys:", list(routes[0]["properties"].keys()))
    print("N07 sample:", json.dumps(routes[0]["properties"], ensure_ascii=False), routes[0]["geometry"]["type"])

# ---- 停留所 ----
# P11_001 = 停留所名、P11_002 = 事業者名（1件に1社）、P11_003_xx = 系統（「船05,船19」のように並ぶ。「港87・88」は港87と港88）
import re
def expand(route_text):
    out = set()
    for r in re.split(r"[,、，]", route_text):
        r = r.strip()
        if not r:
            continue
        m = re.match(r"^(\D*)(\d+)((?:・\d+)+)$", r)
        if m:
            out.add(m.group(1) + m.group(2))
            for n in m.group(3).split("・")[1:]:
                out.add(m.group(1) + n)
        else:
            out.add(r)
    return out

out_stops = []
opcount = collections.Counter()
for f in stops:
    p = f["properties"]
    g = f["geometry"]
    if not g or g["type"] != "Point":
        continue
    code = op_of(str(p.get("P11_002") or ""))
    if not code:
        continue
    lon, lat = g["coordinates"][:2]
    rs = set()
    for k, v in p.items():
        if k.startswith("P11_003") and v:
            rs |= expand(str(v))
    opcount[code] += 1
    out_stops.append({"n": str(p.get("P11_001") or ""), "o": code, "la": round(lat, 6), "lo": round(lon, 6), "r": sorted(rs)})
print("stops by operator:", dict(opcount))
for s in out_stops:
    if s["n"] in ("矢沢", "本郷小学校前"):
        print("OUT", s)
with open(os.path.join(out, "stops.json"), "w", encoding="utf-8") as fp:
    json.dump(out_stops, fp, ensure_ascii=False, separators=(",", ":"))

# ---- 路線の道の形 ----
lines = collections.defaultdict(list)
for f in routes:
    p = f["properties"]
    text = " ".join(str(v) for v in p.values())
    code = op_of(text)
    if not code or not f["geometry"]:
        continue
    g = f["geometry"]
    parts = g["coordinates"] if g["type"] == "MultiLineString" else [g["coordinates"]]
    for part in parts:
        lines[code].append([[round(c[1], 5), round(c[0], 5)] for c in part])
print("route lines by operator:", {k: len(v) for k, v in lines.items()})
with open(os.path.join(out, "routes.json"), "w", encoding="utf-8") as fp:
    json.dump(lines, fp, ensure_ascii=False, separators=(",", ":"))
for fn in ("stops.json", "routes.json"):
    print(fn, os.path.getsize(os.path.join(out, fn)), "bytes")
