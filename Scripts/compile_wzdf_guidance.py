"""Derive offline simulation cues from the supplied WZDF road graph and official GTFS."""
import argparse
from collections import defaultdict
from dataclasses import dataclass
import json
import math
from pathlib import Path
import sqlite3

from compile_route import PathLine, distance, object_point
from package_overview import envelope, origin, records


@dataclass
class Arc:
    start: tuple
    end: tuple
    road: tuple
    level: int
    kind: int
    ring: bool
    name: str
    path: PathLine


def text(pool, offset):
    return pool[offset:].split(b"\0", 1)[0].decode("utf-8", "replace") if 0 < offset < len(pool) else ""


def graph(cache, west, south, east, north):
    incoming, outgoing = defaultdict(list), defaultdict(list)
    with sqlite3.connect(cache.resolve().as_uri() + "?mode=ro&immutable=1", uri=True) as db:
        for tile, raw in db.execute("select id,data from tiles_table"):
            if tile >= 648_000_000:
                continue
            x, y, _ = origin(tile, 0)
            if x + 10_000 < west or x > east or y + 10_000 < south or y > north:
                continue
            count, section = envelope(raw)
            if count != 46 or int.from_bytes(section(26)[:4], "little") != tile:
                continue
            try:
                points = list(records(section(13), "<HH"))
                ids = [v[0] for v in records(section(14), "<I")]
                rings = {v[0] for v in records(section(12), "<H")}
                shapes = list(records(section(8), "<hh"))
                streets = list(records(section(16), "<5H"))
                ranges = list(records(section(24), "<HHH"))
                pools = [section(i) for i in (0,1,3,4)]
                kinds, levels, directions = section(30), section(32), section(15)
                lines = list(records(section(9), "<HHhH"))
            except (ValueError, IndexError):
                continue
            for i, (raw_a, raw_b, shape, street) in enumerate(lines):
                a,b = raw_a & 32767,raw_b & 32767
                if i >= min(len(kinds),len(levels),len(directions)//4) or max(a,b) >= len(points):
                    continue
                kind = kinds[i]
                if kind not in (1,2,3,4,5,6,7,9,15,16):
                    continue
                vertices = [points[a]]
                if shape >= 0:
                    if shape >= len(shapes):
                        continue
                    marker, length = shapes[shape]
                    if marker != 0 or length <= 0 or shape+length >= len(shapes):
                        continue
                    xx, yy = points[a]
                    for dx,dy in shapes[shape+1:shape+length+1]:
                        xx, yy = xx+dx, yy+dy
                        vertices.append((xx,yy))
                elif shape != -1:
                    continue
                if vertices[-1] != points[b]:
                    vertices.append(points[b])
                if any(not (0 <= px <= 10000 and 0 <= py <= 10000) for px,py in vertices):
                    continue
                shape_points = [((y+py)/1e6,(x+px)/1e6) for px,py in vertices]

                def node(idx, raw, point):
                    if idx < len(ids) and ids[idx] and not raw & 32768:
                        return (ids[idx],point)
                    return ((tile,idx),point)

                first = node(a,raw_a,shape_points[0])
                last = node(b,raw_b,shape_points[-1])
                if street != 65535:
                    street = street & 32767 if street & 32768 else ranges[street][0] & 16383 if street < len(ranges) else street
                name = " ".join(filter(None,(text(pool,off) for pool,off in zip(pools,streets[street])))) if street < len(streets) else ""
                level = levels[i] if levels[i] < 128 else levels[i]-256
                for reverse, flag in enumerate(directions[i*4:i*4+2]):
                    if not flag & 1:
                        continue
                    start,end = (last,first) if reverse else (first,last)
                    path = PathLine(shape_points[::-1] if reverse else shape_points)
                    if start == end or path.length < 2:
                        continue
                    arc = Arc(start,end,(tile,i),level,kind,i in rings,name,path)
                    outgoing[start].append(arc)
                    incoming[end].append(arc)
    return incoming,outgoing


def angle(a,b):
    return math.degrees(math.atan2((b[1]-a[1])*math.cos(math.radians(a[0])), b[0]-a[0]))


def delta(a,b):
    return (b-a+180)%360-180


def side_match(arcs, ref, at, inbound, strict=True):
    scores = []
    for arc in arcs:
        length = min(26, arc.path.length)
        if length < (14 if strict else 5):
            continue
        offsets = [distance(ref.position(at + (-d if inbound else d)),
                            arc.path.position(arc.path.length-d if inbound else d))
                   for d in (length * .45, length * .75, length)]
        if max(offsets) <= (13 if strict else 10):
            scores.append((sum(offsets),arc))
    scores.sort(key=lambda item:item[0])
    if not scores or len(scores)>1 and scores[1][0]-scores[0][0] < 7:
        return None
    return scores[0][1]


def ring_exit(entry, initial, outgoing, ref, start, level):
    visited = {entry}
    arc, travelled, exits = initial, 0.0, 0
    ring_paths = []
    while arc.end not in visited and travelled < 180:
        for step in range(4, math.ceil(arc.path.length), 4):
            point = arc.path.position(min(step, arc.path.length))
            estimate = start + travelled + step
            _, error = ref.project(point, max(start, estimate-16), min(ref.length, estimate+16), estimate)
            if error > 12:
                return None
        travelled += arc.path.length
        node = arc.end
        visited.add(node)
        if distance(ref.position(min(ref.length,start+travelled)), node[1]) > 22:
            break
        choices = [a for a in outgoing.get(node, ()) if a.level == level and a.road != arc.road]
        branches = [a for a in choices if not a.ring]
        ring_paths.append(arc.path.points)
        if branches:
            # Several directed exit edges at one node make the exit number uncertain.
            if len(branches) != 1 or branches[0].kind not in (1,2,3,4,5,6,7):
                return None
            exits += 1
            around = start+travelled
            end,offset = ref.project(node[1], max(start+3,around-17), min(ref.length,around+17), around)
            if offset < 10 and end+30 < ref.length and side_match(choices,ref,end,False) == branches[0]:
                return branches[0],end,exits,ring_paths
        next_arcs = [a for a in choices if a.ring]
        if len(next_arcs) != 1:
            break
        arc = next_arcs[0]
    return None


def route_candidates(ref, outgoing):
    grid = defaultdict(list)
    for meters in range(0, int(ref.length)+1, 15):
        lat,lon = ref.position(meters)
        grid[(int(lat*1500),int(lon*1500))].append(meters)
    for node in outgoing:
        lat,lon = node[1]
        x,y = int(lat*1500),int(lon*1500)
        candidates = [m for dx in (-1,0,1) for dy in (-1,0,1) for m in grid[x+dx,y+dy]]
        if not candidates or max(candidates)-min(candidates)>400:
            continue
        at,offset = ref.project(node[1],max(0,min(candidates)-16),min(ref.length,max(candidates)+16),candidates[0])
        if offset<=9 and 30<=at<=ref.length-35:
            yield node,at,offset


def for_route(route, incoming, outgoing):
    ref = PathLine([(p["lat"],p["lon"]) for p in route["geometry"]])
    result = []
    for node,at,offset in route_candidates(ref,outgoing):
        approach = side_match(incoming[node],ref,at,True,False)
        if approach is None or approach.ring:
            continue
        branches = [a for a in outgoing.get(node, ()) if a.level == approach.level and a.road != approach.road and a.kind in (1,2,3,4,5,6,7,9)]
        if not branches:
            continue
        if any(a.ring for a in branches):
            rings = [a for a in branches if a.ring]
            if len(rings)!=1:
                continue
            chosen = ring_exit(node,rings[0],outgoing,ref,at,approach.level)
            if chosen:
                depart,end,number,ring_paths = chosen
                ring = ring_paths[0] + [p for points in ring_paths[1:] for p in points[1:]]
                result.append((at,26,depart.name,number,offset,ring))
                result.append((end,27,depart.name,None,offset,[]))
            elif side_match(branches,ref,at,False,False) in rings:
                result.append((at,26,"",None,offset,[]))
            continue
        if len(branches)<2:
            continue
        depart = side_match(branches,ref,at,False)
        if depart is None:
            continue
        before = angle(ref.position(at-22),ref.position(at-3))
        after = angle(ref.position(at+4),ref.position(at+24))
        turn = delta(before,after)
        if approach.kind in (1,2) and depart.kind==4:
            straight = [a for a in branches if a.kind in (1,2) and a.path.length>14]
            if len(straight) != 1:
                continue
            baseline = angle(node[1], straight[0].path.position(13))
            taken = angle(node[1],depart.path.position(13))
            difference = delta(baseline,taken)
            if abs(difference) < 5:
                continue
            kind = 20 if difference>0 else 21
        elif abs(turn)>29 and abs(turn)<150:
            kind = 10 if turn>0 else 15
        else:
            continue
        limit = min(26, depart.path.length)
        branch = [p for i,p in enumerate(depart.path.points) if depart.path.cumulative[i] < limit]
        branch.append(depart.path.position(limit))
        result.append((at,kind,depart.name,None,offset,branch))

    # Existing audited provider cues remain authoritative, including the 381 lane bar.
    original = route["sections"]
    deduped = []
    for at,kind,name,number,offset,vertices in sorted(result,key=lambda r:(r[0],r[4])):
        if any(s["start"]-8 <= at <= s["end"]+8 for s in original):
            continue
        if deduped and at-deduped[-1][0]<18 and not (kind==27 and deduped[-1][1]==26):
            continue
        deduped.append((at,kind,name,number,offset,vertices))
    words = {10:"פנה ימינה",15:"פנה שמאלה",20:"צא ביציאה מימין",21:"צא ביציאה משמאל",
             26:"היכנס לכיכר",27:"צא מהכיכר"}
    extra = []
    sections = sorted(original,key=lambda s:s["start"])
    current = []
    for i,(at,kind,name,number,_,vertices) in enumerate(deduped):
        lo = max(0,at-450,max((s["end"] for s in sections if s["end"]<at),default=0))
        hi = min(ref.length,at+23,min((s["start"] for s in sections if s["start"]>at),default=ref.length))
        if not current or lo>current[-1]["end"]:
            current.append(dict(start=round(lo,3),end=round(hi,3),maneuvers=[]))
        else:
            current[-1]["end"] = round(max(hi,current[-1]["end"]),3)
        name = name.strip()
        instruction = words[kind] + (" אל " + name if name and kind != 26 else "")
        current[-1]["maneuvers"].append(dict(id=f"wzdf-{i}",meters=round(at,3),type=kind,
            instruction=instruction,turnSpeech=instruction,roundaboutExit=number,streetName=name or None,
            roadGeometry=[object_point(point) for point in vertices] or None))
    return current


def generate(cache, routes_folder):
    routes = [json.loads(p.read_bytes()) for p in sorted(routes_folder.glob("Route*.json"))]
    points = [p for route in routes for p in route["geometry"]]
    bounds = [min(p["lon"] for p in points)*1e6-10000,min(p["lat"] for p in points)*1e6-10000,
              max(p["lon"] for p in points)*1e6+10000,max(p["lat"] for p in points)*1e6+10000]
    incoming,outgoing = graph(cache,*bounds)
    result = {route["id"]:for_route(route,incoming,outgoing) for route in routes}
    for id,sections in result.items():
        turns = [t for s in sections for t in s["maneuvers"]]
        stats = {t:sum(x["type"]==t for x in turns) for t in (10,15,20,21,26,27)}
        print(id,stats,"verified exit numbers",sum(t["roundaboutExit"] is not None for t in turns))
    return result


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("cache","routes","output"):
        parser.add_argument(name,type=Path)
    args = parser.parse_args()
    args.output.write_text(json.dumps(generate(args.cache,args.routes),ensure_ascii=False,separators=(",",":")),
                           encoding="utf-8")
