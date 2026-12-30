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
# プロパティの名前は版で違うので、値から見分ける: 名前は最初の文字列、事業者は4社の名前を含む値、系統はそれ以外の文字列
out_stops = []
opcount = collections.Counter()
for f in stops:
    p = f["properties"]
    g = f["geometry"]
    if not g or g["type"] != "Point":
        continue
    lon, lat = g["coordinates"][:2]
    items = list(p.items())
    name = str(items[0][1]) if items else ""
    entries = collections.defaultdict(set)  # 会社 → 系統
    # P11 v3 は 事業者名(…_003_x) と 系統(…_004_x) が同じ番号で並ぶ。番号ごとに組にする
    ops_by_idx, routes_by_idx = {}, {}
    for k, v in items[1:]:
        if v in (None, "", "0"):
            continue
        parts = k.split("_")
        idx = parts[-1] if len(parts) >= 3 else "0"
        code = op_of(str(v))
        if code:
            ops_by_idx[idx] = code
        elif isinstance(v, str):
            routes_by_idx.setdefault(idx, set()).add(v)
    for idx, code in ops_by_idx.items():
        entries[code] |= routes_by_idx.get(idx, set())
    for code, rs in entries.items():
        opcount[code] += 1
        out_stops.append({"n": name, "o": code, "la": round(lat, 6), "lo": round(lon, 6), "r": sorted(rs)})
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
