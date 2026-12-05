"""Снять флаг читов в сейве Barotrauma: gamesession.xml cheatsenabled="true" -> "false".
Сейв = gzip от потока записей [int32 длина имени (символов)][имя UTF-16LE][int32 длина][данные].
Порядок записей сохраняется. Запускать только при закрытой игре."""
import gzip
import struct
import sys

path = sys.argv[1]
raw = gzip.decompress(open(path, "rb").read())
i, items = 0, []
while i < len(raw):
    n = struct.unpack_from("<i", raw, i)[0]; i += 4
    name = raw[i:i + n * 2].decode("utf-16-le"); i += n * 2
    m = struct.unpack_from("<i", raw, i)[0]; i += 4
    items.append([name, raw[i:i + m]]); i += m

changed = 0
for it in items:
    if it[0].lower().endswith("gamesession.xml"):
        before = it[1]
        it[1] = before.replace(b'cheatsenabled="true"', b'cheatsenabled="false"')
        changed += before.count(b'cheatsenabled="true"')

out = bytearray()
for name, data in items:
    out += struct.pack("<i", len(name)) + name.encode("utf-16-le") + struct.pack("<i", len(data)) + data
open(path, "wb").write(gzip.compress(bytes(out)))
print("записей:", len(items), "заменено:", changed)
