"""Add a private WZDF cache to an already built unsigned BusPilot IPA on this computer."""

import argparse
import hashlib
import json
from pathlib import Path
import plistlib
import re
import sqlite3
import struct
from tempfile import NamedTemporaryFile
from zipfile import ZIP_DEFLATED, ZipFile

APP = "Payload/BusPilot.app/"
CACHE = APP + "tiles_nt.db"
INDEX = APP + "BusPilotWZDFIndex.txt"
STROKES = APP + "BusPilotWZDFStrokes.json"


def lua_palette(archive, mode):
    source = archive.read(f"Payload/Waze.app/skins/default/skin_values.{mode}.lua").decode("utf-8-sig")
    match = re.search(r"local\s+Palette\s*=\s*\{(.*?)^\}", source, re.M | re.S)
    if not match:
        raise ValueError(f"Missing {mode} Lua Palette")
    values = {key: int(rgb, 16) for key, rgb in re.findall(
        r"^\s*(\w+)\s*=\s*rgb\(0x([0-9A-Fa-f]{6})\)", match[1], re.M)}
    required = {"map_background", "freeways", "primary", "secondary", "highways", "street", "ramps", "private"}
    if not required <= values.keys():
        raise ValueError(f"Incomplete {mode} Lua Palette")
    return values


def original_strokes(waze_ipa):
    groups = ("Freeways", "Secondary", "Highways", "Streets")
    strokes = {}
    with ZipFile(waze_ipa) as archive:
        for mode in ("day", "night"):
            source = archive.read(f"Payload/Waze.app/skins/default/schema_{mode}").decode("utf-8-sig")
            profile = {}
            for group in groups:
                pattern = rf"^{re.escape(group)}\.Thickness:\s*(\d+(?:\.\d+)?)\s*$"
                matches = re.findall(pattern, source, re.MULTILINE)
                if len(matches) != 1 or not 0 < float(matches[0]) < 100:
                    raise ValueError(f"Could not validate {mode} width for {group}.")
                profile[group] = float(matches[0])
            profile.update({"palette." + key: value for key, value in lua_palette(archive, mode).items()})
            strokes[mode] = profile
    return json.dumps(strokes, sort_keys=True, separators=(",", ":")).encode()


def package(binary_ipa, database, output, waze_ipa):
    if output.resolve() in (binary_ipa.resolve(), database.resolve(), waze_ipa.resolve()):
        raise ValueError("Choose a separate output path.")
    if not 16 < database.stat().st_size <= 48 * 1024 * 1024:
        raise ValueError("The cache exceeds the import size limit.")
    with sqlite3.connect(database.resolve().as_uri() + "?mode=ro&immutable=1", uri=True) as connection:
        if connection.execute("PRAGMA quick_check").fetchone() != ("ok",):
            raise ValueError("SQLite integrity validation failed.")
        tiles = connection.execute("SELECT count(*) FROM tiles_table WHERE substr(data,1,4)=x'575A4446'").fetchone()[0]
        if not 0 < tiles <= 10_000:
            raise ValueError("The supplied database has an unsupported number of WZDF tiles.")
    raw = database.read_bytes()
    digest = hashlib.sha256(raw).hexdigest()
    identifier = (digest + "\n").encode("ascii")
    strokes = original_strokes(waze_ipa)
    output.parent.mkdir(parents=True, exist_ok=True)
    with NamedTemporaryFile(dir=output.parent, delete=False) as handle:
        staged = Path(handle.name)
    try:
        with ZipFile(binary_ipa) as source:
            names = source.namelist()
            if (len(set(names)) != len(names) or any(
                name.lower() in {CACHE.lower(), INDEX.lower(), STROKES.lower(), APP.lower() + "embedded.mobileprovision"}
                or name.startswith(APP + "_CodeSignature/") for name in names
            )):
                raise ValueError("Supply a clean unsigned build without a bundled cache.")
            info = plistlib.loads(source.read(APP + "Info.plist"))
            if (info["CFBundleIdentifier"], info["CFBundleShortVersionString"], info["CFBundleVersion"]) != (
                "app.buspilot.driver.lab", "0.6.7", "15"
            ):
                raise ValueError("Supply the BusPilot 0.6.7 device build.")
            if struct.unpack_from("<II", source.read(APP + "BusPilot")) != (0xFEEDFACF, 0x0100000C):
                raise ValueError("The app is not an arm64 device build.")
            with ZipFile(staged, "w", ZIP_DEFLATED) as release:
                for entry in source.infolist():
                    release.writestr(entry, source.read(entry))
                release.writestr(CACHE, raw)
                release.writestr(INDEX, identifier)
                release.writestr(STROKES, strokes)
        with ZipFile(staged) as release:
            if (release.testzip() is not None or release.read(CACHE) != raw or release.read(INDEX) != identifier
                    or release.read(STROKES) != strokes):
                raise ValueError("The assembled IPA failed integrity verification.")
        staged.replace(output)
    finally:
        staged.unlink(missing_ok=True)
    print(f"Packaged {tiles} original WZDF records locally. Cache SHA-256 {digest}.")
    with output.open("rb") as handle:
        print(f"IPA SHA-256 {hashlib.file_digest(handle, 'sha256').hexdigest()}.")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    for argument in ("build", "database", "output"):
        parser.add_argument(argument, type=Path)
    parser.add_argument("--waze-ipa", type=Path, required=True)
    args = parser.parse_args()
    package(args.build, args.database, args.output, args.waze_ipa)
