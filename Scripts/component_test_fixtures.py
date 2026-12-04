"""Create isolated synthetic test inputs, without using any app container data."""

import argparse
import shutil
import sqlite3
import struct
import zlib
from contextlib import closing
from pathlib import Path
from tempfile import TemporaryDirectory
from zipfile import ZIP_DEFLATED, ZipFile


def png(width, height):
    def chunk(kind, body):
        return struct.pack(">I", len(body)) + kind + body + struct.pack(">I", zlib.crc32(kind + body))

    pixels = (b"\0" + bytes([20, 104, 131]) * width) * height
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(pixels)) + chunk(b"IEND", b""))


def envelope():
    bounds = [1] * 25 + [17] * 21
    body = (struct.pack("<" + "I" * 48, 46, 2, *bounds)
            + b"\0" + struct.pack("<iiii", 35105000, 31525000, 12, 2))
    compressed = zlib.compress(body)
    return struct.pack("<4sIIII", b"WZDF", 1, 0x00030000, len(compressed), len(body)) + compressed


def detailed_tile(sections):
    body, offsets = bytearray(), []
    for index in range(46):
        if index in sections:
            body += bytes((-len(body)) % 4)
            body += sections[index]
        elif index in (2, 17):
            body += bytes((-len(body)) % 4)
        offsets.append(len(body))
    payload = struct.pack("<48I", 46, 2, *offsets) + body
    compressed = zlib.compress(payload)
    return struct.pack("<4sIIII", b"WZDF", 1, 0x30000, len(compressed), len(payload)) + compressed


def road_fixture(output):
    tile = (3510 + 18000) * 18000 + (3152 + 9000)
    roads = {}
    roads[0] = b"\0"
    first = "60 דרך ניסוי".encode("utf-8")
    roads[1] = b"\0" + first + b"\0" + "רחוב הבדיקה".encode("utf-8") + b"\0"
    roads[7] = b"\0" + "יער הבדיקה".encode("utf-8") + b"\0"
    roads[8] = struct.pack("<hhhhhh", 0, 2, 1300, 800, -200, 700)
    roads[9] = b"".join(struct.pack("<HHhH", *line) for line in [
        (0x8000, 1, 0, 0x8000), (1, 2, -1, 0x8001), (2, 77, -1, 0xffff), (1, 2, 1, 0xffff),
    ])
    roads[12] = struct.pack("<HH", 1, 1)
    roads[13] = struct.pack("<13H", 1000, 1000, 3600, 2800, 8500, 6000,
                            4200, 3600, 5200, 4900, 6800, 3700, 0xfffe)
    roads[16] = struct.pack("<10H", 0, 1, 0, 0, 0, 0, 2 + len(first), 0, 0, 0)
    roads[18] = struct.pack("<HHHBBHHHH", 0, 3, 0, 15, 0, 0, 0, 0, 0)
    roads[18] += struct.pack("<HHHBBHHHH", 3, 3, 1, 12, 0, 0, 0, 0, 0)
    roads[19] = struct.pack("<6H", 0, 1, 2, 3, 4, 5)
    roads[26] = struct.pack("<III", tile, 0, 0)
    roads[30] = bytes([2, 7, 5, 7])
    with closing(sqlite3.connect(output / "ComponentTestRoads.db")) as connection, connection:
        connection.execute("CREATE TABLE tiles_table(id INTEGER PRIMARY KEY, data BLOB, timestamp INTEGER)")
        connection.execute("INSERT INTO tiles_table VALUES(?, ?, 0)", (tile, detailed_tile(roads)))
    with ZipFile(output / "ComponentTestRoads.zip", "w", ZIP_DEFLATED) as bundle:
        bundle.write(output / "ComponentTestRoads.db", "Library/Caches/maps/tiles_nt.db")
        bundle.writestr("unrelated.txt", "This entry must stay unread.")


def fixed_route_fixture(output):
    tile = 387246154
    nodes = [(1100, 5200), (3100, 5200), (3350, 4880), (4970, 4700), (4980, 5100),
             (5010, 7900), (5150, 2500), (3200, 5540), (3630, 5160), (1040, 5500)]
    edges = {0: (6, 3, 1, 1), 1: (3, 4, 1, 1), 3: (5, 4, 1, 1), 4: (1, 2, 1, 0), 5: (1, 0, 0, 1),
             6: (2, 8, 1, 0), 7: (8, 7, 1, 0), 8: (7, 1, 1, 0), 9: (7, 9, 1, 0), 12: (3, 2, 0, 1)}
    lines = [edges.get(index, (0, 0, 0, 0)) for index in range(13)]
    sections = {
        0: b"\0",
        9: b"".join(struct.pack("<HHhH", a, b, -1, 0xffff) for a, b, _, _ in lines),
        12: struct.pack("<4H", 4, 6, 7, 8),
        13: b"".join(struct.pack("<HH", *node) for node in nodes),
        15: b"".join(bytes((f, r, 0, 0)) for _, _, f, r in lines),
        26: struct.pack("<III", tile, 0, 0),
        30: bytes(5 if index in edges else 0 for index in range(13)),
        32: bytes(13),
        43: bytes(13),
    }
    with closing(sqlite3.connect(output / "ComponentTestFixed.db")) as connection, connection:
        connection.execute("CREATE TABLE tiles_table(id INTEGER PRIMARY KEY, data BLOB, timestamp INTEGER)")
        connection.execute("INSERT INTO tiles_table VALUES(?, ?, 0)", (tile, detailed_tile(sections)))
    with ZipFile(output / "ComponentTestFixed.zip", "w", ZIP_DEFLATED) as bundle:
        bundle.write(output / "ComponentTestFixed.db", "tiles_nt.db")


def racheli_fixture(output, tone):
    phrases = ["פְּנֵה יָמִינָה", "בעוד 200 מטרים", "בַּכִּכָּר צא ביציאה השניה אל 3268",
               "בַּכִּכָּר צא ביציאה השניה אל שד' כלב בן יפונה", "ברוכים הבאים"]
    root = "Library/Caches/tts/"
    with TemporaryDirectory() as temp:
        index = Path(temp) / "tts.db"
        files = [(phrase, f"database//Racheli//1-1-{i}.tts") for i, phrase in enumerate(phrases)]
        with closing(sqlite3.connect(index)) as conn, conn:
            conn.execute("CREATE TABLE Racheli(text TEXT PRIMARY KEY, data BLOB, path TEXT, storage_type INTEGER)")
            conn.executemany("INSERT INTO Racheli VALUES (?, NULL, ?, 2)", files)
        shutil.copyfile(index, output / "ComponentTestRacheli.db")
        with ZipFile(output / "ComponentTestRacheli.zip", "w", ZIP_DEFLATED) as bundle:
            bundle.write(index, root + "tts.db")
            for _, path in files:
                bundle.write(tone, root + path.replace("//", "/"))
            bundle.writestr("Library/unrelated-fixture.txt", "Must be ignored by the archive importer.")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("output", type=Path)
    args = parser.parse_args()
    args.output.mkdir(parents=True, exist_ok=True)
    cache = args.output / "ComponentTestCache.db"
    payload = envelope()
    with sqlite3.connect(cache) as con:
        con.execute("CREATE TABLE tiles_table(id INTEGER PRIMARY KEY, data BLOB, timestamp INTEGER)")
        con.executemany("INSERT INTO tiles_table VALUES(?, ?, 0)", [
            (1, payload), (2, payload), (3, payload[:-1]), (4, b"unsupported"),
        ])
    (args.output / "ComponentTestDictionary.txt").write_text(
        "turn=בעוד %d מטרים פנה אל %s\nturn=סימולציה %%\nstraight=המשך ישר\n",
        encoding="utf-8")
    (args.output / "ComponentTestShield.png").write_bytes(png(24, 16))
    tone = Path(__file__).resolve().parents[1] / "Tests/ComponentChecks/tone.mp3"
    shutil.copyfile(tone, args.output / "ComponentTestTone.mp3")
    racheli_fixture(args.output, tone)
    road_fixture(args.output)
    fixed_route_fixture(args.output)


if __name__ == "__main__":
    main()
