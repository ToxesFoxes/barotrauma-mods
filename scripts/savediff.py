"""Сравнение двух сейвов Barotrauma: где лежат предметы до/после (только чтение).
Сейв = gzip от потока записей [int32 длина имени][имя UTF-16][int32 длина][данные]; .sub внутри - тоже gzip."""
import gzip
import struct
import sys
import xml.etree.ElementTree as ET
from collections import Counter, defaultdict


def entries(path):
    data = gzip.decompress(open(path, "rb").read())
    i, out = 0, {}
    while i < len(data):
        n = struct.unpack_from("<i", data, i)[0]; i += 4
        name = data[i:i + n * 2].decode("utf-16-le"); i += n * 2
        m = struct.unpack_from("<i", data, i)[0]; i += 4
        out[name] = data[i:i + m]; i += m
    return out


def main_sub(path):
    ents = entries(path)
    subs = {k: v for k, v in ents.items() if k.lower().endswith(".sub")}
    name = max(subs, key=lambda k: len(subs[k]))
    raw = subs[name]
    if raw[:2] == b"\x1f\x8b":
        raw = gzip.decompress(raw)
    return name, ET.fromstring(raw.decode("utf-8-sig"))


def load(path):
    name, root = main_sub(path)
    items = {}
    for el in root.iter("Item"):
        iid = el.get("ID")
        if iid is None:
            continue
        cont = None
        for ic in el.findall("ItemContainer"):
            if ic.get("contained"):
                cont = ic.get("contained")
                break
        cs = el.find("ConditionStorage")
        items[iid] = {
            "id": el.get("identifier"), "cond": el.get("condition") or el.get("conditionpercentage"),
            "name": el.get("identifier"), "contained": cont,
            "box": (cs.get("ItemIdentifier") or cs.get("itemidentifier"), cs.get("currentItemCount") or cs.get("currentitemcount")) if cs is not None else None,
            "tags": el.get("tags"),
        }
    # родитель по спискам contained ("id,id;id" - ячейки через ;, предметы в ячейке через ,)
    parent = {}
    for iid, it in items.items():
        if it["contained"]:
            for slot, part in enumerate(it["contained"].split(";")):
                for cid in part.split(","):
                    if cid:
                        parent[cid] = (iid, slot)
    return name, items, parent


def path_of(iid, items, parent):
    parts, guard = [], 0
    p = parent.get(iid)
    while p and guard < 10:
        pid, slot = p
        parts.insert(0, f"{items.get(pid, {}).get('id', '?')}#{pid}[{slot + 1}]")
        p = parent.get(pid); guard += 1
    return " > ".join(parts) if parts else "(пол/вне контейнера)"


a_name, A, PA = load(sys.argv[1])
b_name, B, PB = load(sys.argv[2])
print("лодка:", a_name, "|", b_name)
print("предметов:", len(A), "->", len(B))

watch = set(sys.argv[3].split(",")) if len(sys.argv) > 3 else {"coilgunammobox"}
moved = defaultdict(list)
for iid, it in B.items():
    if it["id"] in watch:
        pa = path_of(iid, A, PA) if iid in A else "(не было)"
        pb = path_of(iid, B, PB)
        if pa != pb:
            moved[(pa, pb)].append((iid, it["cond"]))
print(f"\n== переехали ({', '.join(sorted(watch))}) ==")
for (pa, pb), lst in sorted(moved.items(), key=lambda kv: -len(kv[1])):
    conds = Counter(c for _, c in lst)
    print(f"{len(lst):3} шт  {pa}\n        -> {pb}   прочность: {dict(conds)}")

gone = [iid for iid, it in A.items() if it["id"] in watch and iid not in B]
print(f"\nпропали: {len(gone)}")

# lootbelt'ы и их содержимое после
print("\n== lootbelt после ==")
for iid, it in B.items():
    if it["id"] and "lootbelt" in it["id"].lower():
        cnt = Counter()
        for cid, (pid, slot) in PB.items():
            if pid == iid:
                cnt[B.get(cid, {}).get("id")] += 1
        if cnt:
            print(f"  {it['id']}#{iid} в {path_of(iid, B, PB)}: {dict(cnt)}")

# ящики Item IO: запас до/после
print("\n== ящики Item IO (тип: запас до -> после) ==")
for iid, it in B.items():
    if it["box"] and it["box"][0]:
        before = A.get(iid, {}).get("box")
        if before != it["box"]:
            print(f"  #{iid} {it['box'][0]}: {before[1] if before else '-'} -> {it['box'][1]}")

print("\n== пропавшие: где были ==")
for iid in gone:
    print(f"  #{iid} {A[iid]['id']} прочность {A[iid]['cond']}  был: {path_of(iid, A, PA)}")
print("\n== lootbelt#7123 до/после ==")
for tag, I, P in (("до", A, PA), ("после", B, PB)):
    cnt = Counter(I.get(c, {}).get('id') for c, (pid, _) in P.items() if pid == "7123")
    print(" ", tag, dict(cnt), "в", path_of("7123", I, P) if "7123" in I else "(не было)")
