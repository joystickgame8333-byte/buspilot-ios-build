"""Compile the official Beer Sheva route families into offline BusPilot variants."""
import argparse
from collections import defaultdict
import json
import math
from pathlib import Path
import zipfile

from compile_route import PathLine, gtfs_rows, object_point, scheduled_seconds
from package_overview import inventory

SOURCE = "https://gtfs.mot.gov.il/gtfsfiles/Gtfs_10_days.zip"
GROUP = "אלקטרה אפיקים – באר שבע"
AGENCY = "אלקטרה אפיקים תחבורה"
FAMILIES = {"250": "כרמל", "252": "הר עמשא", "253": "טנא", "254": "קרית ארבע", "440": "ירושלים"}
BEER_SHEVA = "באר שבע"


def direction(route):
    name = route["route_long_name"]
    if "<->" in name:
        start, finish = name.split("<->", 1)
        start_city = start.rsplit("-", 1)[1]
        finish_city = finish.rsplit("-", 2)[1]
    else:
        start, finish = name.split(" - ", 1)
        start_city, finish_city = start.partition(":")[0], finish.partition(":")[0]
    return start_city, finish_city


def export(feed, feed_date, detail_cells, include_381=False):
    agencies = {r["agency_id"]: r["agency_name"] for r in gtfs_rows(feed, "agency")}
    routes = {}
    for row in gtfs_rows(feed, "routes"):
        number = row["route_short_name"]
        if include_381 and number == "381" and row["route_id"] in {"28084", "28085"}:
            routes[row["route_id"]] = row
            continue
        if number not in FAMILIES or agencies.get(row["agency_id"]) != AGENCY or row["route_type"] != "3":
            continue
        if set(direction(row)) == {BEER_SHEVA, FAMILIES[number]}:
            routes[row["route_id"]] = row
    expected = {(k, city) for k, town in FAMILIES.items() for city in (BEER_SHEVA, town)}
    actual = {(row["route_short_name"], direction(row)[1]) for row in routes.values()}
    if include_381:
        expected.update({("381", "ירושלים"), ("381", "הר חברון")})
    if actual != expected:
        raise ValueError(f"Unexpected official directions: {actual ^ expected}")

    trips = {row["trip_id"]: row for row in gtfs_rows(feed, "trips") if row["route_id"] in routes}
    if {t["route_id"] for t in trips.values()} != routes.keys():
        raise ValueError("An official route has no trips")
    visits = defaultdict(list)
    for row in gtfs_rows(feed, "stop_times"):
        if row["trip_id"] in trips:
            visits[row["trip_id"]].append(row)
    shapes = defaultdict(list)
    shape_ids = {t["shape_id"] for t in trips.values()}
    for row in gtfs_rows(feed, "shapes"):
        if row["shape_id"] in shape_ids:
            shapes[row["shape_id"]].append((int(row["shape_pt_sequence"]),
                                          (float(row["shape_pt_lat"]), float(row["shape_pt_lon"]))))
    requested = {stop["stop_id"] for stops in visits.values() for stop in stops}
    stops = {r["stop_id"]:r for r in gtfs_rows(feed, "stops") if r["stop_id"] in requested}
    by_route = defaultdict(list)
    seen = set()
    for trip_id, trip in sorted(trips.items()):
        route_id, shape_id = trip["route_id"], trip["shape_id"]
        times = sorted(visits[trip_id], key=lambda r: int(r["stop_sequence"]))
        pattern = tuple((r["stop_id"], r["pickup_type"], r["drop_off_type"]) for r in times)
        key = (route_id, trip["direction_id"], shape_id, pattern)
        if key in seen:
            continue
        seen.add(key)
        path = PathLine([point for _, point in sorted(shapes[shape_id])])
        stations = compile_stops(path, times, stops)
        coverage, gaps = covered(path, detail_cells)
        by_route[route_id].append((trip, path, stations, coverage, gaps))

    result = []
    for route_id, alternatives in sorted(by_route.items()):
        route = routes[route_id]
        start, finish = direction(route)
        finish = "טנא עומרים" if finish == "טנא" else finish
        for index, (trip, path, stations, coverage, gaps) in enumerate(alternatives, 1):
            number = route["route_short_name"]
            destination = finish
            if number == "381" and finish == "הר חברון":
                destination = route["route_long_name"].partition(" - ")[2].partition(": ")[2]
            identity = route_id if number == "381" and index == 1 else f"{route_id}-v{index}"
            result.append(dict(
                id=identity, officialRouteID=route_id, catalogGroup=None if number == "381" else GROUP,
                variant=index, variantCount=len(alternatives), number=number, agency=agencies[route["agency_id"]],
                direction=trip["direction_id"], directionTitle=destination, tripID=trip["trip_id"],
                shapeID=trip["shape_id"], feedDate=feed_date, source=SOURCE,
                lengthMeters=round(path.length,3), geometry=[object_point(p) for p in path.points], stops=stations,
                audit=dict(engine="GTFS", costing="bus", checkedAt=feed_date,
                           verdict="geometry-only", worstOffset=0,
                           reason="Official route and stops. Maneuvers and live driving are unverified.", fieldApproved=False),
                sections=[], wzdfCoveragePercent=coverage, wzdfGaps=gaps))
    return result, len(trips)


def compile_stops(path, times, names):
    result = []
    baseline = scheduled_seconds(times[0]["arrival_time"])
    feed_length = float(times[-1]["shape_dist_traveled"] or 0)
    if feed_length <= 0 or path.length <= 0:
        raise ValueError("Invalid official route length")
    for index, row in enumerate(times, 1):
        stop = names[row["stop_id"]]
        point = float(stop["stop_lat"]), float(stop["stop_lon"])
        estimate = float(row["shape_dist_traveled"]) * path.length / feed_length
        low = max(0, estimate - 150, (result[-1]["meters"] + 0.01) if result else 0)
        high = min(path.length, estimate + 150)
        meters, offset = path.project(point, low, high, estimate)
        if offset > 90 or result and meters <= result[-1]["meters"]:
            raise ValueError(f"Review stop {row['stop_id']} on trip {row['trip_id']}: offset {offset:.1f}m")
        result.append(dict(sequence=index, code=stop["stop_code"], stopID=row["stop_id"],
                           hebrew=stop["stop_name"], arabic="", point=object_point(point),
                           meters=round(meters, 3), seconds=scheduled_seconds(row["arrival_time"]) - baseline,
                           officialSequence=int(row["stop_sequence"]), pickupType=row["pickup_type"], dropOffType=row["drop_off_type"]))
    return result


def covered(path, cells):
    step = 25
    uncovered = []
    start = None
    covered_meters = 0.0
    for meter in range(0, math.ceil(path.length), step):
        end = min(meter + step, path.length)
        lat, lon = path.position((meter + end) / 2)
        has_detail = (int((lon + 180) * 100), int((lat + 90) * 100)) in cells
        if has_detail:
            covered_meters += end - meter
            if start is not None:
                uncovered.append(dict(start=start, end=meter, point=object_point(path.position((start + meter) / 2))))
                start = None
        elif start is None:
            start = meter
    if start is not None:
        uncovered.append(dict(start=start, end=round(path.length, 1),
                              point=object_point(path.position((start + path.length) / 2))))
    return round(100 * covered_meters / path.length, 1), uncovered


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    for name in ("feed", "cache", "output"):
        parser.add_argument(name, type=Path)
    parser.add_argument("--feed-date", required=True)
    parser.add_argument("--coverage-report", type=Path)
    parser.add_argument("--include-381", action="store_true")
    args = parser.parse_args()
    cells = set()
    inventory(args.cache, detail_cells=cells)
    with zipfile.ZipFile(args.feed) as feed:
        routes, trip_count = export(feed, args.feed_date, cells, args.include_381)
    args.output.mkdir(parents=True, exist_ok=True)
    if args.coverage_report:
        args.coverage_report.write_text(json.dumps([
            {k: route[k] for k in ("id", "number", "directionTitle", "wzdfCoveragePercent", "wzdfGaps")}
            for route in routes
        ], ensure_ascii=False, indent=2), encoding="utf8")
    for route in routes:
        stem = "Route381" if route["id"] == "28085" else "Route381Return" if route["id"] == "28084" else None
        if stem is None:
            prefix = "Route381" if route["number"] == "381" else "RouteElectra"
            stem = f"{prefix}-{route['id']}"
        path = args.output / (stem + ".json")
        public = {k: v for k, v in route.items() if k not in {"wzdfCoveragePercent", "wzdfGaps"}}
        path.write_text(json.dumps(public, ensure_ascii=False, separators=(",", ":")) + "\n", encoding="utf8")
        print(route["id"], route["number"], route["directionTitle"], route["lengthMeters"],
              len(route["stops"]), route["wzdfCoveragePercent"], flush=True)
    print(f"{trip_count} trips, {len(routes)} official variants")
