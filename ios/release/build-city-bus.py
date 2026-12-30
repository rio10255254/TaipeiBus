"""Turns collect-city-bus.py's snapshot into the files FeedDecoder reads for Taipei, bundled so that a city's
published timetable can be planned with. Nothing here is live, and nothing is made up:

- A trip's published departure is from the first stop; the times further along are the app's estimate.
- A trip's times further along are kept as the ride from its first stop ("seconds"), averaged over the day and evened
  out within a few minutes, where they make a plausible speed. Keelung's do not (0 or 8 minutes for a whole route) and
  are left out with --first-stop-only. A direction without them gets the pace of the rest of its county.
- Departures that differ by day of the week, such as Friday's coaches or a market day's bus, are kept day by day.
- A direction without published times (mostly the way back of a route that turns around) gets the hours and headway
  of the other direction, moved by the length of the ride. With neither, the direction is left out.

  python3 -I ios/release/build-city-bus.py --raw <directory> --out ios/TaipeiBus/BusMetadata/txg \
      --provenance ios/release/bus-static-txg-provenance.json [--prefix TXG]
  python3 -I ios/release/build-city-bus.py --raw <InterCity> --prefix THB --area hsinchu --rename THBH ...

The prefix is the city's code in TDX (TXG, TAO, KEE); every id of the city starts with it. The highway bureau's routes
(THB) are split by where their stops are: --area keeps those of one area, or `between` those that join several, and
--rename gives each part ids of its own.
"""
import argparse, collections, datetime, gzip, hashlib, json, math, re
from pathlib import Path

PACE = (6.25, 25)  # metres a second and seconds a stop, as in regions.json
AREAS = {'north': 'TPE NWT KEE TAO', 'hsinchu': 'HSZ HSQ MIA', 'central': 'TXG CHA NAN', 'south': 'YUN CYI CYQ TNN',
         'kaohsiung': 'KHH PIF', 'yilan': 'ILA', 'east': 'HUA TTT'}
AREA = {code: area for area, codes in AREAS.items() for code in codes.split()}

WEEK = ('Sunday', 'Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday')

def metres(a, b): return math.hypot((a[0] - b[0]) * 110574, (a[1] - b[1]) * 111320 * math.cos(math.radians(a[0])))
def minutes(text): return int(text[:2]) % 24 * 60 + int(text[3:5])
def clock(value): return f'{int(value) // 60 % 24:02d}{int(value) % 60:02d}'

def days(service):
    """Which of (weekday, weekend) a published service day covers. The week's own holiday is listed with the weekend
    (Friday 25 December 2026 in Keelung), so one weekday beside Saturday or Sunday says nothing about the others."""
    working = sum(bool(service.get(d)) for d in ('Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday'))
    return [working > 1 or working == 1 and not any(service.get(d) for d in ('Saturday', 'Sunday')),
            any(service.get(d) for d in ('Saturday', 'Sunday'))]

def spacing(times):
    """The usual gaps between departures, leaving the middle half; a day with fewer than three has none."""
    gaps = sorted(b - a for a, b in zip(times, times[1:]))
    if len(gaps) < 2: return None
    low, high = gaps[len(gaps) // 4], gaps[(len(gaps) * 3) // 4]
    return (max(1, low), max(1, high)) if high <= 120 else None

def announced(directory, expected):
    """What the stops of a city announced through the day (collect-region-extras.py --watch): by direction and kind of day the
    departures from the first stop, and the minutes from there to every stop. `expected`: about how many minutes each leg takes.

    Each reading shows only the next bus of every stop, so where buses come more often than the readings some are never the
    first stop's next one; a later stop still names them, and its times less the ride there are departures too."""
    seen = collections.defaultdict(lambda: collections.defaultdict(collections.Counter)); dates = set()
    for file in sorted(directory.rglob('watch-*.json.gz')):
        for name, times in json.loads(gzip.decompress(file.read_bytes()))['seen'].items():
            uid, direction, sequence, at = name.split('|')
            if not sequence.isdigit() or direction not in ('0', '1'): continue
            # What a bus announces is the same bus however often it was read.
            moment = datetime.datetime.fromisoformat(at); minute = moment.hour * 60 + moment.minute
            # A bus after midnight belongs to the evening before.
            day = moment.date() - datetime.timedelta(days=minute < 180); dates.add(day)
            seen[uid, int(direction)][int(sequence)][day.toordinal() * 1440 + minute + (1440 if minute < 180 else 0)] += times
    departures, rides = collections.defaultdict(dict), {}
    for key, stops in seen.items():
        total = len(expected.get(key, [])) + 1
        if total < 2 or 1 not in stops: continue
        ride = [0.0]
        for sequence in range(1, total):
            here, there = stops.get(sequence), stops.get(sequence + 1)
            if not here or not there: ride = None; break
            # The lag at which most buses of this stop are the next one's as well, then the mean around it. Where a bus comes every
            # few minutes many lags fit, and the one nearest to what the distance asks for is taken.
            usual = expected[key][sequence - 1]
            score, _, lag = max((sum((t + lag) in there for t in here) + 0.5 * sum((t + lag + 1) in there or (t + lag - 1) in there for t in here)
                                 - 0.08 * len(here) * max(0, abs(lag - usual) - 1), -abs(lag - usual), -lag) for lag in range(45))
            if score < 0.5 * min(len(here), 2): ride = None; break
            gaps = [gap for t in here for gap in (-lag - 1, -lag, -lag + 1) if t + gap in there and gap >= 0]
            ride.append(ride[-1] + (sum(gaps) / len(gaps) if gaps else -lag))
        if ride: rides[key] = ride
        votes = collections.Counter()
        for sequence, times in stops.items():
            if sequence == 1: votes.update({t: 100 for t in times})
            elif ride and sequence <= total: votes.update({round(t - ride[sequence - 1]): 1 for t in times})
        trips = []
        for minute, _ in sorted(votes.items(), key=lambda item: (-sum(votes[item[0] + d] for d in (-1, 0, 1)), -item[1], item[0])):
            near = sum(votes[minute + d] for d in (-1, 0, 1))
            if near >= max(2, total * 0.2) and all(abs(minute - other) > 3 for other in trips): trips.append(minute)
        for minute in trips:
            # The hours before the first bus are the day before's in this count.
            day = datetime.date.fromordinal(minute // 1440 if minute % 1440 >= 180 else minute // 1440 - 1)
            if day not in dates or day in HOLIDAYS: continue
            departures[key, int(day.weekday() >= 5)].setdefault(day, set()).add(minute % 1440)
    chosen = {}
    for key, days in departures.items():
        # The fullest day, with what the others add: a watch begins and ends in the middle of one.
        found = []
        for day in sorted(days, key=lambda d: -len(days[d])):
            found += [minute for minute in days[day] if all(abs(minute - other) > 3 for other in found)]
        chosen[key] = sorted(found)
    return chosen, rides

HOLIDAYS = {datetime.date(2027, 1, 1)}

def simplified(wkt, tolerance):
    """The line without points that lie within `tolerance` metres of it (Douglas–Peucker); None keeps every one."""
    if not tolerance: return wkt
    def part(match):
        points = [tuple(map(float, p.split()[:2])) for p in match.group(1).split(',')]
        if len(points) < 3: return match.group(0)
        scale = 111320 * math.cos(math.radians(points[0][1])); flat = [(x * scale, y * 110574) for x, y in points]
        keep, stack = {0, len(points) - 1}, [(0, len(points) - 1)]
        while stack:
            a, b = stack.pop(); (ax, ay), (bx, by) = flat[a], flat[b]; dx, dy = bx - ax, by - ay; length = dx * dx + dy * dy
            far, at = tolerance, None
            for i in range(a + 1, b):
                x, y = flat[i][0] - ax, flat[i][1] - ay
                t = min(1, max(0, (x * dx + y * dy) / length)) if length else 0
                gap = math.hypot(x - t * dx, y - t * dy)
                if gap > far: far, at = gap, i
            if at: keep.add(at); stack += [(a, at), (at, b)]
        return '(' + ','.join(f'{points[i][0]:.5f} {points[i][1]:.5f}' for i in sorted(keep)) + ')'
    return re.sub(r'\(([^()]+)\)', part, wkt)

def main():
    parser = argparse.ArgumentParser()
    for name in ('--raw', '--out', '--provenance'): parser.add_argument(name, type=Path, required=True)
    parser.add_argument('--prefix', default='TXG'); parser.add_argument('--rename')
    parser.add_argument('--area', choices=[*AREAS, 'between']); parser.add_argument('--simplify', type=float, default=0); parser.add_argument('--first-stop-only', action='store_true'); parser.add_argument('--watched', type=Path)
    args = parser.parse_args()
    city, own = args.prefix, args.rename or args.prefix
    def ident(uid): return own + uid[len(city):]
    def plain(text): return re.sub(r'^0(?=\d{3})', '', text) if city == 'THB' else text
    def name(row):
        """The route's name; an internal number in its place (「0470C」 for R82) is not on any bus."""
        name, parent = row['SubRouteName']['Zh_tw'].strip(), row['RouteName']['Zh_tw'].strip()
        # The highway bureau writes 968 as 0968; the bus does not.
        if city == 'THB': return plain(name or parent), plain(row['SubRouteName'].get('En') or '')
        # Tainan's own names spell out both ends: 「9路 臺南轉運站→東溪埔寮福安宮」.
        return (parent, row['RouteName'].get('En', '')) if '→' in name or re.fullmatch(r'0\d{3}[A-Z]?', name) and parent else (name, row['SubRouteName'].get('En', ''))
    raw = {n: json.loads(gzip.open(args.raw / f'{n}.json.gz').read()) for n in ('Route', 'StopOfRoute', 'Shape', 'Schedule', 'Operator')}
    # Kaohsiung publishes no timetable, only the trips of a single day, which may be months old.
    single = {n: json.loads(gzip.open(args.raw / f'{n}.json.gz').read()) if (args.raw / f'{n}.json.gz').exists() else [] for n in ('DailyTimeTable', 'DailyStopTimeTable', 'FirstLastTripInfo')}
    receipt = json.loads((args.raw / 'receipt.json').read_text(encoding='utf-8'))
    parents = {r['RouteUID']: r for r in raw['Route']}
    order = {}
    for r in raw['StopOfRoute']:
        if len(r['Stops']) < 2 or r['Direction'] not in (0, 1): continue
        if args.area:
            areas = {AREA.get(s.get('LocationCityCode')) for s in r['Stops']} - {None}
            if args.area == 'between' and len(areas) < 2 or args.area != 'between' and areas != {args.area}: continue
        # Several operators share a route; they list the same stops.
        key = (r['SubRouteUID'], r['Direction'])
        if key not in order or len(r['Stops']) > len(order[key]['Stops']): order[key] = r
    # Most counties number the two directions apart (THB096801 and THB096802): together they are one route.
    joined, sides = {}, collections.defaultdict(dict)
    for uid, direction in order: sides[order[uid, direction]['RouteUID'], uid[:-1]][uid, direction] = True
    for keys in sides.values():
        if len(keys) == 2 and {d for _, d in keys} == {0, 1} and len({u for u, _ in keys}) == 2:
            there, back = sorted(keys, key=lambda k: k[1]); joined[back[0]] = there[0]
    def route_id(uid): return joined.get(uid, uid)
    order = {(route_id(uid), direction): row for (uid, direction), row in order.items()}
    # Departures from the first stop and headways, by direction and day.
    times, waits = collections.defaultdict(set), collections.defaultdict(list)
    weeks, rides = collections.defaultdict(lambda: [set() for _ in range(7)]), collections.defaultdict(list)
    skipped = collections.Counter()
    for row in raw['Schedule']:
        key = (route_id(row['SubRouteUID']), row['Direction'])
        for trip in row.get('Timetables') or []:
            if trip['ServiceDay'].get('ServiceTag') in ('寒暑假', '臨時調度', '春節'): skipped['special days'] += 1; continue
            first = min(trip['StopTimes'], key=lambda s: s['StopSequence'])
            if first['StopSequence'] != 1: skipped['starts on the way'] += 1; continue
            for day, runs in enumerate(days(trip['ServiceDay'])):
                if runs: times[key, day].add(minutes(first['DepartureTime']))
            for index, day in enumerate(WEEK):
                if trip['ServiceDay'].get(day): weeks[key][index].add(minutes(first['DepartureTime']))
            if key in order and len(trip['StopTimes']) > 1: rides[key].append({s['StopSequence']: minutes(s['DepartureTime']) for s in trip['StopTimes']})
        for band in row.get('Frequencys') or []:
            for day, runs in enumerate(days(band['ServiceDay'])):
                if runs and band['MinHeadwayMins'] > 0:
                    waits[key, day].append((minutes(band['StartTime']), minutes(band['EndTime']), band['MinHeadwayMins'], band['MaxHeadwayMins']))

    # One day of trips says about how often the bus runs, never when: another day's may differ.
    sampled, begins = {}, {}
    for row in single['DailyTimeTable']:
        first = [t['StopTimes'][0] for t in row['Timetables'] if t['StopTimes'] and t['StopTimes'][0]['StopSequence'] == 1]
        sampled[route_id(row['SubRouteUID']), row['Direction']] = sorted({minutes(s['DepartureTime']) for s in first})
    for row in single['FirstLastTripInfo']:
        for trip in row['FirstLastTrips']:
            for day, runs in enumerate(days(trip['ServiceDay'])):
                if runs: begins[(route_id(row['SubRouteUID']), row['Direction']), day] = minutes(trip['FirstTripDepTime'])
    for row in single['DailyStopTimeTable']:
        # The feed does not say the direction; its stops do.
        listed = {s['StopUID']: [minutes(t['DepartureTime']) for t in sorted(s['TimeTables'], key=lambda t: t['Sequence'])] for s in row['Stops']}
        for direction in (0, 1):
            key = (route_id(row['SubRouteUID']), direction)
            if key not in order: continue
            uids = [s['StopUID'] for s in order[key]['Stops']]
            if len(set(uids)) != len(uids) or sum(u in listed for u in uids) < len(uids) * 0.9 or uids[0] not in listed: continue
            count = len(listed[uids[0]])
            for index in range(count):
                rides[key].append({q: listed[u][index] for q, u in enumerate(uids, 1) if len(listed.get(u, [])) == count})

    if args.watched:
        # Its own signs say more than a day of trips that may be months old.
        found, spent = announced(args.watched, {key: [metres(a, b) * 1.15 / (PACE[0] if metres(a, b) < 2000 else 14) / 60 + 0.3 for a, b in zip(points, points[1:])]
            for key, row in order.items() for points in [[(s['StopPosition']['PositionLat'], s['StopPosition']['PositionLon']) for s in row['Stops']]]})
        for key, ride in spent.items():
            if key in order: rides[key] = [dict(enumerate(ride, 1))]; skipped['rides announced'] += 1
        for (key, day), runs in found.items():
            if key not in order or times[key, day]: continue
            times[key, day] = set(runs); skipped['departures announced'] += 1
            # Of the other kind of day only the usual gap is assumed.
            if ((key, 1 - day)) not in found: sampled[key] = runs

    lines = {}
    for row in raw['Shape']:
        uid = route_id(row.get('SubRouteUID') or row['RouteUID'])
        if row['Geometry'].startswith('LINESTRING'): lines[uid, row.get('Direction')] = [(float(p.split()[1]), float(p.split()[0])) for p in row['Geometry'].split('(')[1].rstrip(')').split(',')]
    def along(key, points):
        """The length of the published line between stops, or None where it does not pass both."""
        line = lines.get(key)
        if not line or not any(metres(a, b) >= 2000 for a, b in zip(points, points[1:])): return [None] * len(points)
        run = [0.0]
        for a, b in zip(line, line[1:]): run.append(run[-1] + metres(a, b))
        spots, at = [], 0
        for point in points:
            near = min(range(at, len(line)), key=lambda i: metres(point, line[i]))
            spots.append(near if metres(point, line[near]) < 600 else None)
            if spots[-1] is not None: at = near
        return [None if a is None or b is None else run[b] - run[a] for a, b in zip(spots, spots[1:])]
    known_legs = {}
    def legs(key):
        if key not in known_legs: known_legs[key] = paced(key)
        return known_legs[key]
    def paced(key):
        """Each leg's seconds at the usual pace: on a long one the bus is on an expressway."""
        points = [(s['StopPosition']['PositionLat'], s['StopPosition']['PositionLon']) for s in order[key]['Stops']]
        gaps = [metres(a, b) for a, b in zip(points, points[1:])]
        # A long leg is as long as its road: over a mountain or around a coast, far more than the straight line.
        gaps = [g if g < 2000 or road is None else max(g, min(g * 3, road)) / 1.15 for g, road in zip(gaps, along(key, points))]
        return gaps, [g * 1.15 / (PACE[0] if g < 2000 else 11 if g < 5000 else 19) + PACE[1] for g in gaps]
    def published(key):
        """Seconds from the first stop to every stop by the timetable, or None."""
        count = len(order[key]['Stops']); usable = []
        for trip in rides.get(key, []) if not args.first_stop_only else []:
            if 1 not in trip: continue
            row, last = {}, 0
            for sequence in sorted(trip):
                value = (trip[sequence] - trip[1]) % 1440
                if value < last: row = None; break
                row[sequence] = last = value
            if row and len(row) > 1: usable.append(row)
        if not usable: return None
        gaps, pace = legs(key)
        known = [q for q in range(1, count + 1) if sum(q in r for r in usable) * 2 > len(usable)]
        mean = {q: sum(r[q] for r in usable if q in r) / sum(q in r for r in usable) * 60 for q in known}
        if count not in mean:
            # Times for the first part only: the rest goes on at the same pace beside the usual one.
            end = known[-1]; share = sum(pace[:end - 1])
            if end < 2 or share < sum(pace) * 0.3 or not mean[end]: return None
            mean[count] = mean[end] + sum(pace[end - 1:]) * min(2, max(0.6, mean[end] / share)); known.append(count)
        published_at = dict(mean)
        total = mean[count]
        if not total or not 2.2 <= sum(gaps) / total <= 25: skipped['implausible times'] += 1; return None
        # Times are whole minutes: between two points at least four minutes apart, the legs share them by their pace.
        result, anchor = [0.0] * count, 1
        for q in known[1:]:
            if mean[q] - mean[anchor] < 240 and q != count: continue
            share, spent = sum(pace[anchor - 1:q - 1]), 0
            # No faster than twice the usual pace: 16 km of mountain road are not 9 minutes.
            mean[q] = max(mean[q], mean[anchor] + share * 0.5); shift = mean[q] - published_at[q]
            for later in known:
                if later > q: mean[later] = published_at[later] + shift
            for index in range(anchor, q):
                spent += pace[index - 1]; result[index] = mean[anchor] + (max(mean[q], mean[anchor]) - mean[anchor]) * spent / share
            anchor = q
        return result
    offsets = {key: published(key) for key in order}
    ratios = sorted(offset[-1] / sum(legs(key)[1]) for key, offset in offsets.items() if offset)
    typical = min(1.2, max(0.6, ratios[len(ratios) // 2])) if ratios else None
    timed = {key: offset for key, offset in offsets.items() if offset}
    for key, offset in offsets.items():
        if offset is None and typical:
            # The way back takes about as long as the way there.
            other = timed.get((key[0], 1 - key[1])); beside = min(2, max(0.6, other[-1] / sum(legs((key[0], 1 - key[1]))[1]))) if other else typical
            total = 0; offsets[key] = [0.0] + [total := total + leg * beside for leg in legs(key)[1]]
    def ride(key): return (offsets[key][-1] if offsets[key] else sum(legs(key)[1])) / 60

    def service(key, day):
        """(departures, first, last, headway) of one direction on one kind of day, or None if it does not run."""
        if times[key, day]: return sorted(times[key, day]), None, None, None
        bands = waits[key, day]
        if bands: return [], min(b[0] for b in bands), max(b[1] for b in bands), (min(b[2] for b in bands), max(b[3] for b in bands))
        run = sampled.get(key) or []
        if len(run) > 1 and spacing(run):
            # When the first one leaves is published for each kind of day, if it can be that service's.
            first = begins.get((key, day), run[0])
            return [], first if abs(first - run[0]) <= 60 else run[0], run[-1], spacing(run)
        return None

    def turned(key, day):
        other = (key[0], 1 - key[1])
        if other not in order: return None
        known, length = service(other, day), ride(other)
        if not known: return None
        if known[0]:
            gap = spacing(known[0])
            return ([], known[0][0] + length, known[0][-1] + length, gap) if gap else None
        return [], known[1] + length, known[2] + length, known[3]

    if not all(uid.startswith(city) for uid, _ in order): raise SystemExit('An id without the prefix ' + city)
    routes, stops, paths, shapes, kept = [], [], [], [], collections.Counter()
    silent = []
    for uid in sorted({k[0] for k in order}):
        sample = order.get((uid, 0)) or order[uid, 1]; parent = parents.get(sample['RouteUID'], {})
        zh, en = name(sample)
        ends = [order[uid, d]['Stops'] for d in (0, 1) if (uid, d) in order]
        first, last = ends[0][0]['StopName'], ends[0][-1]['StopName']
        if joined and (uid, 0) not in order: first, last = last, first
        entry = {'Id': ident(sample['RouteUID']) if joined else ident(uid), 'pathAttributeId': ident(uid), 'nameZh': plain(sample['RouteName']['Zh_tw'].strip()) if joined else zh,
                 'nameEn': plain((sample['RouteName'].get('En') or '').strip()) if joined else en, 'pathAttributeName': zh, 'pathAttributeEname': en,
                 'departureZh': first['Zh_tw'].strip() if joined else parent.get('DepartureStopNameZh', ''),
                 'departureEn': (first.get('En') or '').strip() if joined else parent.get('DepartureStopNameEn', ''),
                 'destinationZh': last['Zh_tw'].strip() if joined else parent.get('DestinationStopNameZh', ''),
                 'destinationEn': (last.get('En') or '').strip() if joined else parent.get('DestinationStopNameEn', ''),
                 'providerId': own + str(sample['Operators'][0]['OperatorID']) if sample.get('Operators') else ''}
        directions = []
        for direction, prefix in ((0, 'go'), (1, 'back')):
            key = (uid, direction)
            if key not in order: continue
            plans = [service(key, day) for day in (0, 1)]
            if not any(plans):
                plans = [turned(key, day) for day in (0, 1)]
                kept['other direction' if any(plans) else 'no times'] += 1
                if not any(plans): silent.append(zh); continue
            else: kept['timetable' if any(p and p[0] for p in plans) else 'headway'] += 1
            directions.append(direction)
            if any(weeks[key]):
                week = [sorted(day) for day in weeks[key]]
                if args.first_stop_only: pass
                # Read in the week of a holiday, a local route's Friday is its weekend; Thursday says what Friday is.
                elif city != 'THB' and week[5] and week[5] == week[6] == week[0] != week[4] and week[1] == week[2] == week[3] == week[4]: week[5] = week[4]
                if not args.first_stop_only and (len({tuple(d) for d in week[1:6]}) > 1 or week[0] != week[6]):
                    entry[prefix + 'Week'] = week; kept['by day of the week'] += 1
            for day, plan in enumerate(plans):
                head = prefix if day == 0 else 'holiday' + prefix.capitalize()
                if plan is None: entry[head + 'Rests'] = True; continue
                departures, first, last, gap = plan
                if departures: entry[head + 'Departures'] = departures
                if departures and len(departures) > 1: first, last = departures[0], departures[-1]
                if first is not None: entry[head + 'FirstBusTime'], entry[head + 'LastBusTime'] = clock(first), clock(last)
                if gap and not departures: entry[head + 'Headway'] = f'{gap[0]:02d}-{gap[1]:02d}'
        if not directions: continue
        routes.append(entry)
        for direction in directions:
            for index, stop in enumerate(order[uid, direction]['Stops'], 1):
                identity, position = f'{ident(uid)}:{direction}:{index}', stop['StopPosition']
                stops.append({'Id': identity, 'routeId': ident(uid), 'nameZh': stop['StopName']['Zh_tw'].strip(), 'nameEn': stop['StopName'].get('En', '').strip(),
                              'seqNo': index, 'goBack': str(direction), 'latitude': round(position['PositionLat'], 6),
                              'longitude': round(position['PositionLon'], 6), 'stopLocationId': own + '-' + stop['StationID']})
                if offsets[uid, direction]: stops[-1]['seconds'] = round(offsets[uid, direction][index - 1])
                boarding = stop.get('StopBoarding')
                if boarding == 1 and index > 1: stops[-1]['boarding'] = 'on'
                if boarding == -1 and index < len(order[uid, direction]['Stops']): stops[-1]['boarding'] = 'off'
                # The bus calls there only for a rider who has booked.
                if '預約' in stops[-1]['nameZh']: stops[-1]['boarding'] = 'none'
                paths.append({'pathAttributeId': ident(uid), 'stopId': identity, 'sequenceNo': len([p for p in paths[-400:] if p['pathAttributeId'] == ident(uid)]) + 1})
    running = {r['pathAttributeId'] for r in routes}
    for row in raw['Shape']:
        uid = route_id(row.get('SubRouteUID') or row['RouteUID'])
        if ident(uid) in running and (uid, row.get('Direction')) in order:
            shapes.append({'RouteID': ident(row['RouteUID']) if joined else ident(uid), 'SubRouteID': ident(uid) if joined else '', 'GoBack': str(row['Direction']), 'wkt': simplified(row['Geometry'], args.simplify)})
    providers = [{'id': own + str(o['OperatorID']), 'nameZn': o['OperatorName']['Zh_tw'], 'nameEn': o['OperatorName'].get('En', '')} for o in raw['Operator'] if own + str(o['OperatorID']) in {r['providerId'] for r in routes}]
    stamp = max(r['UpdateTime'] for r in raw['StopOfRoute'])
    feeds = []; args.out.mkdir(parents=True, exist_ok=True)
    for name, rows in (('GetRoute', routes), ('GetStop', stops), ('GetPathDetail', paths), ('GetProvider', providers), ('GetBusShape', shapes)):
        decoded = json.dumps({'EssentialInfo': {'UpdateTime': stamp}, 'BusInfo': rows}, ensure_ascii=False, separators=(',', ':')).encode()
        packed = gzip.compress(decoded, 9, mtime=0); (args.out / f'{name}.gz').write_bytes(packed)
        feeds.append({'name': name, 'bytes': len(packed), 'decodedBytes': len(decoded), 'rows': len(rows), 'sha256': hashlib.sha256(packed).hexdigest(), 'sourceTime': stamp})
        print(name, len(packed), 'bytes', len(rows), 'rows')
    args.provenance.write_text(json.dumps({'collectedAt': receipt['collectedAt'], 'source': receipt['source'], 'license': receipt['license'],
        **({'typicalPace': round(typical, 3)} if typical else {}), 'directions': dict(kept), 'skippedTrips': dict(skipped), 'feeds': feeds}, ensure_ascii=False, indent=2) + '\n', encoding='utf-8')
    print('without times:', ' '.join(sorted(set(silent))))
    print(dict(kept), dict(skipped), 'pace', typical)

if __name__ == '__main__': main()
