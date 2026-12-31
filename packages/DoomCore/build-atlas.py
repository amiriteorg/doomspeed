#!/usr/bin/env python3
"""Build the globe's land mask and the city list from Natural Earth (public domain).

    scripts/build-atlas.py <ne_50m_land.geojson> <ne_10m_populated_places.geojson>

Both files come from https://github.com/nvkelso/natural-earth-vector (geojson/).
Standard library only. Writes into Sources/DoomCore/Resources.
"""
import json
import math
import pathlib
import sys

WIDTH, HEIGHT = 1024, 512
OUT = pathlib.Path(__file__).resolve().parent / "Sources/DoomCore/Resources"


def land_mask(path):
    """One bit per cell, row 0 at the north pole, column 0 at 180 degrees west."""
    rows = [[] for _ in range(HEIGHT)]
    for feature in json.load(open(path))["features"]:
        geometry = feature["geometry"]
        polygons = geometry["coordinates"]
        if geometry["type"] == "Polygon":
            polygons = [polygons]
        for polygon in polygons:
            for ring in polygon:
                for (x0, y0, *_), (x1, y1, *_) in zip(ring, ring[1:]):
                    if y0 == y1:
                        continue
                    if y0 < y1:
                        x0, y0, x1, y1 = x1, y1, x0, y0
                    first = max(0, math.ceil((90 - y0) / 180 * HEIGHT - 0.5))
                    last = min(HEIGHT - 1, math.floor((90 - y1) / 180 * HEIGHT - 0.5))
                    for row in range(first, last + 1):
                        latitude = 90 - (row + 0.5) / HEIGHT * 180
                        if y1 <= latitude < y0:
                            rows[row].append(x0 + (latitude - y0) / (y1 - y0) * (x1 - x0))
    mask = bytearray(WIDTH * HEIGHT // 8)
    for row, crossings in enumerate(rows):
        crossings.sort()
        for west, east in zip(crossings[::2], crossings[1::2]):
            first = max(0, math.ceil((west + 180) / 360 * WIDTH - 0.5))
            last = min(WIDTH - 1, math.floor((east + 180) / 360 * WIDTH - 0.5))
            for column in range(first, last + 1):
                bit = row * WIDTH + column
                mask[bit >> 3] |= 1 << (bit & 7)
    return bytes(mask)


def cities(path):
    places = [feature["properties"] for feature in json.load(open(path))["features"]]
    zoned = [p for p in places if p.get("TIMEZONE")]

    def zone(place):
        if place.get("TIMEZONE"):
            return place["TIMEZONE"]
        candidates = [z for z in zoned if z["ADM0_A3"] == place["ADM0_A3"]] or zoned
        scale = math.cos(math.radians(place["LATITUDE"]))
        nearest = min(candidates, key=lambda z: (z["LATITUDE"] - place["LATITUDE"]) ** 2
                      + ((z["LONGITUDE"] - place["LONGITUDE"]) * scale) ** 2)
        return nearest["TIMEZONE"]

    lines = []
    for place in sorted(places, key=lambda p: -p["POP_MAX"]):
        fields = [place["NAME"], place["NAMEASCII"] or "", place.get("NAME_EN") or "", place["ADM0NAME"],
                  f"{place['LATITUDE']:.3f}", f"{place['LONGITUDE']:.3f}", zone(place)]
        lines.append("\t".join(field.replace("\t", " ") for field in fields))
    return "\n".join(lines) + "\n"


if __name__ == "__main__":
    land, places = sys.argv[1:3]
    OUT.mkdir(parents=True, exist_ok=True)
    (OUT / "land.bin").write_bytes(land_mask(land))
    (OUT / "cities.tsv").write_text(cities(places), encoding="utf-8")
