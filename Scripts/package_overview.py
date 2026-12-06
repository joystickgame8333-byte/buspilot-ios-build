"""Build a local multiscale map experiment using the existing signed-coordinate WZDF format."""
import argparse
from copy import copy
import json
import math
from pathlib import Path
import re
import sqlite3
import struct
import tempfile
import zlib
from zipfile import ZipFile

from package_private_wzdf import lua_palette

PALETTE_KEYS = {"Freeways": "freeways", "Primary": "primary", "Highways": "highways", "Ramps": "ramps", "Secondary": "secondary", "Streets": "street"}

GROUPS = {1: "Freeways", 2: "Primary", 3: "Highways", 4: "Ramps", 5: "Secondary", 6: "Secondary", 7: "Streets"}
APP = "Payload/BusPilot.app/"
COVERAGE = APP + "BusPilotOverviewCoverage.json"
INVENTORY = APP + "BusPilotMapInventory.json"
MAP_BOUNDS = (34_000_000, 29_400_000, 36_100_000, 33_450_000)
PLACES = (
    ("ירושלים", 31.778, 35.235), ("תל אביב", 32.085, 34.782),
    ("באר שבע", 31.252, 34.791), ("חיפה", 32.795, 34.989),
    ("אילת", 29.557, 34.951), ("אשדוד", 31.804, 34.655),
    ("אשקלון", 31.668, 34.574), ("רהט", 31.393, 34.754),
    ("מצפה רמון", 30.610, 34.803), ("קריית שמונה", 33.208, 35.569),
    ("חברון", 31.533, 35.100), ("רמאללה", 31.903, 35.204),
    ("נצרת", 32.699, 35.303), ("טבריה", 32.793, 35.532),
)


def envelope(data):
    if data[:12] != b"WZDF\x01\0\0\0\0\0\x03\0":
        raise ValueError("Unexpected WZDF version")
    compressed, plain = struct.unpack_from("<II", data, 12)
    if compressed != len(data) - 20 or plain > 16_000_000:
        raise ValueError("Invalid tile length")
    raw = zlib.decompress(data[20:])
    if len(raw) != plain:
        raise ValueError("Invalid decoded size")
    count = struct.unpack_from("<I", raw)[0]
    head = 8 + 4 * count
    ends = (0,) + struct.unpack_from(f"<{count}I", raw, 8)
    def section(i):
        a, b = ends[i:i + 2]
        offset = head + ((a + 3) & ~3)
        if b < a or offset + b - a > len(raw):
            raise ValueError("Invalid tile section")
        return raw[offset:offset + b - a]
    return count, section


def origin(tile, zoom):
    base = 0
    for level in range(zoom + 1):
        factor = 4 ** level
        size = factor * 10_000
        rows = 179999999 // size + 1
        cols = 359999999 // size + 1
        if level == zoom:
            col, row = divmod(tile - base, rows)
            if not 0 <= col < cols:
                raise ValueError("Invalid tile coordinate")
            return col * size - 180000000, row * size - 90000000, factor
        base += rows * cols


def records(data, pattern):
    layout = struct.Struct(pattern)
    return layout.iter_unpack(data[:len(data) // layout.size * layout.size])


def inventory(database, detail_cells=None):
    layouts = {}
    details = set()
    levels = {}
    mismatched = 0
    with sqlite3.connect(database.resolve().as_uri() + "?mode=ro&immutable=1", uri=True) as db:
        for row, payload in db.execute("SELECT id,data FROM tiles_table"):
            count, section = envelope(payload)
            tile, scale, _ = struct.unpack("<III", section(26))
            label = f"{count}/{scale}"
            layouts[label] = layouts.get(label, 0) + 1
            if row != tile:
                mismatched += 1
            if count != 46 or row != tile:
                continue
            west, south, factor = origin(tile, scale)
            levels[scale] = levels.get(scale, 0) + 1
            if scale != 0 or not section(9):
                continue
            points = list(records(section(13), "<HH"))
            shapes = list(records(section(8), "<hh"))
            if any(i < len(section(30)) and section(30)[i] in (1,2,3,4,5,6,7,9,15,16)
                   and (a & 32767) != (b & 32767) and max(a & 32767,b & 32767) < len(points)
                   and (shape == -1 or (0 <= shape < len(shapes) and shapes[shape][0] == 0
                        and 0 < shapes[shape][1] < len(shapes) - shape))
                   for i,(a,b,shape,_) in enumerate(records(section(9), "<HHhH"))):
                details.add(((west + 180_000_000) // 10_000, (south + 90_000_000) // 10_000))
    if detail_cells is not None:
        detail_cells.update(details)
    places = []
    for name, lat, lon in PLACES:
        x, y = int((lon + 180)*100), int((lat + 90)*100)
        count = sum((x+dx,y+dy) in details for dx in range(-2,3) for dy in range(-2,3))
        places.append(dict(name=name, latitude=lat, longitude=lon, detail=count, center=(x,y) in details))
    return dict(records=sum(layouts.values()), layouts=layouts,
                levels={str(k):v for k,v in levels.items()}, mismatched=mismatched, places=places)


def overview(database, bounds, scales=(1, 2), cells=None):
    groups = {}
    with sqlite3.connect(database.resolve().as_uri() + "?mode=ro&immutable=1", uri=True) as connection:
        for tile, data in connection.execute("SELECT id,data FROM tiles_table"):
            count, section = envelope(data)
            if count != 46:
                continue
            identifier, level, _ = struct.unpack("<III", section(26))
            if identifier != tile or level not in scales:
                continue
            west, south, factor = origin(tile, level)
            size = 10_000 * factor
            if west > bounds[2] or south > bounds[3] or west + size < bounds[0] or south + size < bounds[1]:
                continue
            points = list(records(section(13), "<HH"))
            shapes = list(records(section(8), "<hh"))
            kinds, levels, attributes = section(30), section(32), section(36)
            for i, (a, b, shape, _) in enumerate(records(section(9), "<HHhH")):
                a, b = a & 32767, b & 32767
                if i >= len(kinds) or kinds[i] not in GROUPS or max(a,b) >= len(points):
                    continue
                x,y = points[a]
                vertices = [(x,y)]
                if shape >= 0:
                    if shape >= len(shapes):
                        continue
                    marker, n = shapes[shape]
                    if marker or n <= 0 or shape + n >= len(shapes):
                        continue
                    for dx,dy in shapes[shape+1:shape+n+1]:
                        x += dx
                        y += dy
                        vertices.append((x,y))
                elif shape != -1:
                    continue
                if vertices[-1] != points[b]:
                    vertices.append(points[b])
                if len(vertices) < 2 or any(not (0 <= x <= 10000 and 0 <= y <= 10000) for x,y in vertices):
                    continue
                elevation = struct.unpack_from("<b",levels,i)[0] if i < len(levels) else 0
                if i * 4 < len(attributes) and attributes[i * 4] & 1:
                    elevation = min(-1, elevation)
                coords = [[(west+x*factor)/1e6,(south+y*factor)/1e6] for x,y in vertices]
                key = (level, elevation, GROUPS[kinds[i]])
                groups.setdefault(key, []).append(coords)
                if cells is not None:
                    x = (west + 180_000_000) // size
                    y = (south + 90_000_000) // size
                    cells.setdefault(key, set()).add(f"{x},{y}")
    return groups


def schema_values(schema):
    return dict(re.findall(r"^([^#\s][^:\r\n]*):[ \t]*([^\r\n]+)", schema, re.M))


def lua_thickness(structure, group):
    start = structure.index(f'Category("{group}")')
    end = structure.find('Category("', start + 1)
    category = structure[start:end if end != -1 else len(structure)]
    stops = []
    thickness = None
    for units, block in re.findall(r"(?:MinZoom|Zoom\((\d+)\))\s*\{(.*?)\}", category, re.S):
        match = re.search(r"\bthickness\s*=\s*([\d.]+)", block)
        if match:
            thickness = float(match[1])
        if thickness is not None:
            stops.append((int(units) if units else 1, thickness))
    return stops


def make_style(template, groups, schema, structure, latitude, palette, detail_cells=None, regional_cells=None):
    style = json.loads(template)
    features = []
    values = schema_values(schema)
    style["layers"] = [layer for layer in style["layers"] if not layer["id"].startswith("overview-")]
    ground = next(layer for layer in style["layers"] if layer["id"] == "ground")
    ground["paint"]["background-color"] = f"#{palette['map_background']:06x}"
    for level, elevation, group in sorted(groups, key=lambda key: (key[0], key[1], -list(GROUPS.values()).index(key[2]))):
        lines = groups[level, elevation, group]
        ident = f"overview-{level}-{elevation}-{group}"
        features.append(dict(type="Feature", properties={"group": ident},
                             geometry=dict(type="MultiLineString", coordinates=lines)))
        color = f"#{palette[PALETTE_KEYS[group]]:06x}"
        width = float(values[group + ".Thickness"])
        visibility = float(values[group + ".Declutter"])
        # Legacy zoom is latitude microdegrees per reference screen unit.
        # MapLibre at pitch zero uses a nominal 512-unit world at zoom zero.
        units_per_world = 360_000_000 * math.cos(math.radians(latitude)) / 512
        def zoom(units):
            return math.log2(units_per_world / units)
        low, high = {5: (4, 4.6), 4: (4.6, 5.5), 3: (5.5, 7), 2: (7, 10), 1: (10, 13), 0: (13, 24)}[level]
        low = max(low, zoom(visibility))
        if low >= high:
            continue
        stops = lua_thickness(structure, group)
        expression = ["interpolate", ["linear"], ["zoom"]]
        for units, thickness in reversed(stops):
            expression.extend([zoom(units), thickness])
        style["layers"].append(dict(id=ident, type="line", source="wzdf-overview", minzoom=low, maxzoom=high,
            filter=["==", "group", ident], layout={"line-cap": "round", "line-join": "round"},
            paint={"line-color": color, "line-width": expression if len(stops) >= 2 else width}))
    if detail_cells is not None:
        add_uncovered_detail_fallback(style, groups, features, detail_cells, regional_cells or set(), palette)
    style["sources"]["wzdf-overview"] = dict(type="geojson", tolerance=0,
        data=dict(type="FeatureCollection",features=features))
    return json.dumps(style,separators=(",",":")).encode()


def add_uncovered_detail_fallback(style, groups, features, detail_cells, regional_cells, palette):
    """Keep existing coarse geometry at zoom transitions where finer cells are absent."""
    def cell(point, scale):
        step = 10_000 * 4 ** scale
        return int(((point[0] + 180) * 1e6 + 1e-5) // step), int(((point[1] + 90) * 1e6 + 1e-5) // step)

    def add(lines, label, group, low, high, blocked, scale):
        visible = []
        for line in lines:
            chain = []
            for a, b in zip(line, line[1:]):
                same_cell = cell(a, scale) == cell(b, scale) and not blocked(a)
                if not same_cell:
                    if len(chain) > 1:
                        visible.append(chain)
                    chain = []
                else:
                    if not chain:
                        chain = [a]
                    chain.append(b)
            if len(chain) > 1:
                visible.append(chain)
        if visible:
            features.append(dict(type="Feature", properties={"group": label},
                                 geometry=dict(type="MultiLineString", coordinates=visible)))
            style["layers"].append(dict(id=label, type="line", source="wzdf-overview", minzoom=low, maxzoom=high,
                                        filter=["==", "group", label], layout={"line-join": "round"},
                                        paint={"line-color": f"#{palette[PALETTE_KEYS[group]]:06x}",
                                               "line-width": 2.5, "line-opacity": 0.65}))

    # Coarser fallback goes down first. Never turn an overview chord into
    # detailed road data or insert it into the route matching graph.
    for (scale, elevation, group), lines in sorted(groups.items(), reverse=True):
        label = f"overview-fallback-{scale}-{elevation}-{group}"
        if scale == 2:
            add(lines, label + "-regional", group, 10, 13, lambda p: cell(p, 1) in regional_cells, 1)
            add(lines, label + "-detail", group, 13, 24,
                lambda p: cell(p, 1) in regional_cells or cell(p, 0) in detail_cells, 0)
        elif scale == 1:
            add(lines, label + "-detail", group, 13, 24, lambda p: cell(p, 0) in detail_cells, 0)


def build(base, database, skins, output, guidance=None):
    if output.resolve() in {p.resolve() for p in (base,database,skins)}:
        raise ValueError("Choose a distinct output file")
    if guidance is not None and output.resolve() == guidance.resolve():
        raise ValueError("Output would overwrite guidance")
    with ZipFile(base) as app, ZipFile(skins) as resources:
        if app.read(APP+"tiles_nt.db") != database.read_bytes():
            raise ValueError("Cache differs from the embedded map")
        bounds = MAP_BOUNDS
        cells = {}
        groups = overview(database, bounds, scales=(1, 2, 3, 4, 5), cells=cells)
        if not {1, 2} <= {k[0] for k in groups}:
            raise ValueError("Missing multiscale geometry")
        regional_cells = {tuple(map(int, cell.split(",")))
                          for key, cell_ids in cells.items() if key[0] == 1 for cell in cell_ids}
        changes = {}
        coverage = {}
        detail_cells = set()
        map_inventory = inventory(database, detail_cells)
        for mode in ("day","night"):
            name=APP+"WZDF"+mode.title()+".json"
            schema=resources.read("Payload/Waze.app/skins/default/schema_"+mode).decode("utf-8-sig")
            structure = resources.read("Payload/Waze.app/skins/default/skin_structure.main.lua").decode("utf-8-sig")
            changes[name] = make_style(app.read(name), groups, schema, structure, (bounds[1] + bounds[3]) / 2e6, lua_palette(resources, mode), detail_cells=detail_cells, regional_cells=regional_cells)
            layers = {layer["id"]: layer for layer in json.loads(changes[name])["layers"]}
            coverage[mode] = {
                f"{level}-{elevation}-{group}": {"minimum": layer["minzoom"], "cells": sorted(keys)}
                for (level, elevation, group), keys in cells.items()
                if (layer := layers.get(f"overview-{level}-{elevation}-{group}"))
            }
        changes[INVENTORY] = json.dumps(map_inventory, ensure_ascii=False).encode()
        changes[COVERAGE] = json.dumps(coverage, sort_keys=True).encode()
        guidance_name = APP + "BusPilotLocalGuidance.json"
        if guidance is not None:
            payload = guidance.read_bytes()
            if not isinstance(json.loads(payload), dict):
                raise ValueError("Invalid guidance manifest")
            changes[guidance_name] = payload
        output.parent.mkdir(parents=True,exist_ok=True)
        with tempfile.NamedTemporaryFile(dir=output.parent,delete=False) as temp:
            staged=Path(temp.name)
        try:
            with ZipFile(staged,"w") as result:
                for entry in app.infolist():
                    result.writestr(copy(entry), changes.get(entry.filename, app.read(entry.filename)))
                for resource in (COVERAGE, INVENTORY, guidance_name):
                    if resource in changes and resource not in app.namelist():
                        result.writestr(resource, changes[resource])
            with ZipFile(staged) as result:
                if (result.testzip() or any(result.read(n) != changes[n] for n in (COVERAGE, INVENTORY, guidance_name) if n in changes)
                        or any(result.read(n) != changes.get(n, app.read(n)) for n in app.namelist())):
                    raise ValueError("Bundle integrity failed")
            staged.replace(output)
        finally:
            staged.unlink(missing_ok=True)
        print({level: sum(len(v) for k,v in groups.items() if k[0] == level) for level in sorted({k[0] for k in groups})})
        print("Style layers by theme:", {name: len(json.loads(data)["layers"]) for name, data in changes.items() if name not in (COVERAGE, INVENTORY, guidance_name)})


if __name__=="__main__":
    parser=argparse.ArgumentParser(description=__doc__)
    for name in ("base","database","skins","output"):
        parser.add_argument(name,type=Path)
    parser.add_argument("--guidance", type=Path)
    args=parser.parse_args()
    build(args.base,args.database,args.skins,args.output,args.guidance)
