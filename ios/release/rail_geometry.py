"""Track geometry shared by the rail normalizers: official WKT lines, stations projected onto
them, and the shortest way along the track between two stations. Standard library only."""
import heapq, math, re


def metres(a, b):
    return math.hypot((a[0] - b[0]) * 111320 * math.cos(math.radians((a[1] + b[1]) / 2)), (a[1] - b[1]) * 110574)


def wkt(text):
    """The coordinate chunks of a LINESTRING or MULTILINESTRING, as (longitude, latitude)."""
    return [[tuple(map(float, p.strip().split()[:2])) for p in chunk.split(',')] for chunk in re.findall(r'\(([^()]+)\)', text)]


def simplify(points, tolerance):
    """Douglas-Peucker in metres; the ends always stay."""
    if len(points) < 3: return list(points)
    keep = {0, len(points) - 1}; stack = [(0, len(points) - 1)]
    while stack:
        first, last = stack.pop(); a, b = points[first], points[last]
        scale = 111320 * math.cos(math.radians(a[1])); dx, dy = (b[0] - a[0]) * scale, (b[1] - a[1]) * 110574
        length = dx * dx + dy * dy; worst, index = tolerance, None
        for i in range(first + 1, last):
            x, y = (points[i][0] - a[0]) * scale, (points[i][1] - a[1]) * 110574
            t = max(0, min(1, (x * dx + y * dy) / length)) if length else 0
            d = math.hypot(x - t * dx, y - t * dy)
            if d > worst: worst, index = d, i
        if index is not None: keep.add(index); stack += [(first, index), (index, last)]
    return [points[i] for i in sorted(keep)]


def encode(points):
    """Google polyline encoding at 1e-5 degrees (about a metre)."""
    out = []; previous = (0, 0)
    for lon, lat in points:
        now = (round(lat * 1e5), round(lon * 1e5))
        for value in (now[0] - previous[0], now[1] - previous[1]):
            value = ~(value << 1) if value < 0 else value << 1
            while value >= 0x20: out.append(chr((0x20 | (value & 0x1f)) + 63)); value >>= 5
            out.append(chr(value + 63))
        previous = now
    return ''.join(out)


class Track:
    """The official line drawing as a graph, so parallel and branching pieces keep their own way."""

    def __init__(self, chunks, joins=5):
        self.edges = {}; self.anchors = {}
        for chunk in chunks:
            for a, b in zip(chunk, chunk[1:]): self._add(self._key(a), self._key(b))
        # A drawing in many pieces: each loose end goes to the nearest track that is not simply the piece
        # it ends, whether that is another end or the middle of a passing track.
        for end in [n for n, near in self.edges.items() if len(near) == 1]:
            own = self._piece(end, joins * 4)
            found = self._nearest(end, joins, lambda a, b: a in own or b in own)
            if found:
                d, a, b, p = found; self._split(a, b, p); self._add(end, p)

    def _piece(self, start, reach):
        """The nodes within `reach` along the track, which are close to an end without being a way on."""
        seen = {start: 0}; queue = [start]
        while queue:
            node = queue.pop()
            for near, d in self.edges[node].items():
                if seen[node] + d < seen.get(near, reach): seen[near] = seen[node] + d; queue.append(near)
        return seen

    def _nearest(self, target, limit, skip=lambda a, b: False):
        best = None; scale = math.cos(math.radians(target[1])); margin = limit / 100000
        for a, near in self.edges.items():
            for b in near:
                if a > b or min(a[0], b[0]) - margin > target[0] or max(a[0], b[0]) + margin < target[0] or \
                   min(a[1], b[1]) - margin > target[1] or max(a[1], b[1]) + margin < target[1] or skip(a, b): continue
                dx, dy = (b[0] - a[0]) * scale, b[1] - a[1]
                t = max(0, min(1, ((target[0] - a[0]) * scale * dx + (target[1] - a[1]) * dy) / (dx * dx + dy * dy)))
                p = self._key((a[0] + t * (b[0] - a[0]), a[1] + t * (b[1] - a[1]))); d = metres(target, p)
                if d <= limit and (best is None or d < best[0]): best = (d, a, b, p)
        return best

    def _split(self, a, b, p):
        if p in (a, b): return
        self.edges[a].pop(b); self.edges[b].pop(a); self._add(a, p); self._add(p, b)

    @staticmethod
    def _key(p): return (round(p[0], 6), round(p[1], 6))

    def _add(self, a, b):
        if a == b: return
        d = metres(a, b); self.edges.setdefault(a, {})[b] = d; self.edges.setdefault(b, {})[a] = d

    def anchor(self, name, target):
        """Projects a station onto the nearest track and returns how far away that is."""
        found = next(f for f in (self._nearest(target, reach) for reach in (100, 1000, 100000)) if f)
        d, a, b, p = found; self._split(a, b, p)
        self.anchors[name] = p
        return d

    def platforms(self, name, width):
        """Links the other tracks through a station to its anchor. Double track is drawn as two separate
        lines, and neighbouring stations may be nearest to different ones."""
        anchor = self.anchors[name]
        for _ in range(3):
            own = self._piece(anchor, 500); found = self._nearest(anchor, width, lambda a, b: a in own or b in own)
            if not found: return
            d, a, b, p = found; self._split(a, b, p); self._add(anchor, p)

    def path(self, start, end):
        """The shortest way along the track between two anchored stations, or None."""
        start, end = self.anchors[start], self.anchors[end]
        best = {start: 0}; before = {}; queue = [(0, start)]
        while queue:
            cost, node = heapq.heappop(queue)
            if node == end: break
            if cost > best[node]: continue
            for near, d in self.edges[node].items():
                if cost + d < best.get(near, math.inf):
                    best[near] = cost + d; before[near] = node; heapq.heappush(queue, (cost + d, near))
        if end not in best: return None
        path = [end]
        while path[-1] != start: path.append(before[path[-1]])
        return path[::-1]
