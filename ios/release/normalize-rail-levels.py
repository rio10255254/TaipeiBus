"""Match OpenStreetMap bridge tags onto the bundled railways: where 高鐵 and 台鐵 run on viaducts.

Input: the collect-metro-levels.py snapshot (rail.json) and ios/TaipeiBus/RailNetwork.json.
Output: ios/TaipeiBus/RailLevels.json, a height profile ([metres along, height]) for every line with
a viaduct. Short bridges over streams and streets stay on the ground; tunnels are not told apart.
"""
import argparse, collections, json, math, pathlib

parser = argparse.ArgumentParser()
parser.add_argument('--osm', type=pathlib.Path, required=True)
parser.add_argument('--network', type=pathlib.Path, default=pathlib.Path('ios/TaipeiBus/RailNetwork.json'))
parser.add_argument('--out', type=pathlib.Path, default=pathlib.Path('ios/TaipeiBus/RailLevels.json'))
args = parser.parse_args()
network = json.loads(args.network.read_text(encoding='utf-8'))
ways = json.loads((args.osm / 'rail.json').read_text(encoding='utf-8'))['elements']
provenance = json.loads((args.osm / 'provenance.json').read_text(encoding='utf-8'))
STEP, GAP, CELL, GRADE = 20.0, 45.0, 0.002, 0.025

def distance(a, b):  # identical to TransitCore Coordinate.distance
    return math.hypot((a[1] - b[1]) * math.cos((a[0] + b[0]) * math.pi / 360), a[0] - b[0]) * 111_320
def bearing(a, b):
    return (math.degrees(math.atan2((b[1] - a[1]) * math.cos(math.radians(a[0])), b[0] - a[0])) + 360) % 360
def decode(text):  # Coordinate.polyline
    values, index, points, lat, lon = [], 0, [], 0, 0
    while index < len(text):
        shift = result = 0
        while True:
            byte = ord(text[index]) - 63; index += 1
            result |= (byte & 31) << shift; shift += 5
            if byte < 32: break
        values.append(~(result >> 1) if result & 1 else result >> 1)
    for i in range(0, len(values), 2):
        lat += values[i]; lon += values[i + 1]; points.append((lat / 1e5, lon / 1e5))
    return points
def project(p, a, b):
    k = math.cos(math.radians(p[0]))
    ax, ay, bx, by, px, py = a[1] * k, a[0], b[1] * k, b[0], p[1] * k, p[0]
    dx, dy = bx - ax, by - ay; squared = dx * dx + dy * dy
    t = 0 if squared == 0 else max(0, min(1, ((px - ax) * dx + (py - ay) * dy) / squared))
    return distance(p, (ay + dy * t, (ax + dx * t) / k))

segments, grids = [], {True: collections.defaultdict(list), False: collections.defaultdict(list)}
for way in ways:
    tags = way.get('tags', {})
    if tags.get('service') in ('yard', 'siding', 'spur', 'crossover'): continue
    tunnel = tags.get('tunnel') not in (None, 'no', 'building_passage')
    if not tunnel and tags.get('bridge') in (None, 'no'): continue
    try: level = max(1, int(float(tags.get('layer', '1'))))
    except ValueError: level = 1
    height = 0.0 if tunnel else min(21.0, 9.0 + 4 * level)
    points = [(p['lat'], p['lon']) for p in way.get('geometry', [])]
    for a, b in zip(points, points[1:]):
        index = len(segments); segments.append((a, b, height, bearing(a, b), tunnel))
        for lat in range(int(min(a[0], b[0]) / CELL) - 1, int(max(a[0], b[0]) / CELL) + 2):
            for lon in range(int(min(a[1], b[1]) / CELL) - 1, int(max(a[1], b[1]) / CELL) + 2):
                grids[tags.get('highspeed') == 'yes'][(lat, lon)].append(index)

def classify(point, heading, fast):
    """Height, None where nothing is mapped, or 'T' in a tunnel."""
    best = None
    for index in grids[fast].get((int(point[0] / CELL), int(point[1] / CELL)), []):
        a, b, h, way, tunnel = segments[index]
        gap = project(point, a, b)
        turn = abs((way - heading + 540) % 360 - 180); turn = min(turn, 180 - turn)
        if gap > GAP or turn > 30: continue
        score = gap + turn * 0.4
        if best is None or score < best[0]: best = (score, 'T' if tunnel else h)
    return None if best is None else best[1]

def runs(values):
    out = []
    for i, v in enumerate(values):
        if out and out[-1][0] == v: out[-1][2] = i + 1
        else: out.append([v, i, i + 1])
    return out

profiles = {}
for line in network['lines']:
    fast = line['operatorID'] == 'THSR'
    path = []
    for _, _, text in line['tracks']:
        track = decode(text); path += track if not path else track[1:]
    cumulative = [0.0]
    for a, b in zip(path, path[1:]): cumulative.append(cumulative[-1] + distance(a, b))
    samples, segment, along = [], 0, STEP / 2
    while along < cumulative[-1]:
        while cumulative[segment + 1] < along: segment += 1
        a, b = path[segment], path[segment + 1]
        t = (along - cumulative[segment]) / max(1e-9, cumulative[segment + 1] - cumulative[segment])
        samples.append(classify((a[0] + (b[0] - a[0]) * t, a[1] + (b[1] - a[1]) * t), bearing(a, b), fast)); along += STEP
    up = [isinstance(v, float) and v > 0 for v in samples]
    # A station on a viaduct is often mapped without the bridge tag: close the gap it leaves.
    for value, i, j in runs(up):
        if not value and 0 < i and j < len(up) and (j - i) * STEP <= (800 if fast else 400) and 'T' not in samples[i:j]: up[i:j] = [True] * (j - i)
    for value, i, j in runs(up):
        if value and (j - i) * STEP < (400 if fast else 600): up[i:j] = [False] * (j - i)
    if not any(up): continue
    heights = [0.0] * len(up)
    for value, i, j in runs(up):
        if not value: continue
        # One level per viaduct: the layers OpenStreetMap needs at a crossing are not real steps.
        found = sorted(v for v in samples[i:j] if isinstance(v, float)); level = min(17.0, found[len(found) // 2])
        for k in range(i, j): heights[k] = round(min(level, 1 + GRADE * STEP * min(k - i if i else 1e9, j - 1 - k if j < len(up) else 1e9)), 2)
    points = [(round((i + 0.5) * STEP, 1), h) for i, h in enumerate(heights)]
    frames = [points[0]]
    for i in range(1, len(points) - 1):
        (x0, h0), (x1, h1), (x2, h2) = frames[-1], points[i], points[i + 1]
        if abs(h0 + (h2 - h0) * (x1 - x0) / (x2 - x0) - h1) > 0.2: frames.append(points[i])
    frames.append(points[-1])
    profiles['rail:' + line['id']] = [[0.0, frames[0][1]]] + [list(f) for f in frames] + [[round(cumulative[-1], 1), frames[-1][1]]]
    print(line['id'], line['name'], 'km', round(cumulative[-1] / 1000, 1), 'on viaducts', round(sum(up) * STEP / 1000, 1), 'matched tunnel', round(samples.count('T') * STEP / 1000, 1),
          [(round(i * STEP / 1000, 1), round(j * STEP / 1000, 1)) for v, i, j in runs(up) if v][:60])
args.out.write_text(json.dumps({'schema': 1, 'source': 'OpenStreetMap bridge tags matched onto MOTC TDX railway geometry',
    'license': provenance['license'], 'networkGeneratedAt': '', 'osmBase': provenance['files']['rail']['osmBase'], 'profiles': profiles},
    ensure_ascii=False, separators=(',', ':')), encoding='utf-8')
