"""Turns collect-city-bus.py's snapshot into the files FeedDecoder reads for Taipei, bundled so that a city's
published timetable can be planned with. Nothing here is live, and nothing is made up:

- A trip's published departure is from the first stop; the times further along are the app's estimate.
- Only the first stop's time is used even where every stop has one (Keelung): some of those are 0 or 8 minutes for a
  whole route, so they are not measured times.
- A direction without published times (mostly the way back of a route that turns around) gets the hours and headway
  of the other direction, moved by the length of the ride. With neither, the direction is left out.

  python3 -I ios/release/build-city-bus.py --raw <directory> --out ios/TaipeiBus/BusMetadata/txg \
      --provenance ios/release/bus-static-txg-provenance.json [--prefix TXG]

The prefix is the city's code in TDX (TXG, TAO, KEE); every id of the city starts with it.
"""
import argparse, collections, gzip, hashlib, json, math, re
from pathlib import Path

PACE = (6.25, 25)  # metres a second and seconds a stop, as in regions.json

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

def main():
    parser = argparse.ArgumentParser()
    for name in ('--raw', '--out', '--provenance'): parser.add_argument(name, type=Path, required=True)
    parser.add_argument('--prefix', default='TXG')
    args = parser.parse_args()
    city = args.prefix
    def name(row):
        """The route's name; an internal number in its place (「0470C」 for R82) is not on any bus."""
        own, parent = row['SubRouteName']['Zh_tw'].strip(), row['RouteName']['Zh_tw'].strip()
        return (parent, row['RouteName'].get('En', '')) if re.fullmatch(r'0\d{3}[A-Z]?', own) and parent else (own, row['SubRouteName'].get('En', ''))
    raw = {n: json.loads(gzip.open(args.raw / f'{n}.json.gz').read()) for n in ('Route', 'StopOfRoute', 'Shape', 'Schedule', 'Operator')}
    receipt = json.loads((args.raw / 'receipt.json').read_text(encoding='utf-8'))
    parents = {r['RouteUID']: r for r in raw['Route']}
    order = {(r['SubRouteUID'], r['Direction']): r for r in raw['StopOfRoute'] if len(r['Stops']) > 1 and r['Direction'] in (0, 1)}
    # Departures from the first stop and headways, by direction and day.
    times, waits = collections.defaultdict(set), collections.defaultdict(list)
    skipped = collections.Counter()
    for row in raw['Schedule']:
        key = (row['SubRouteUID'], row['Direction'])
        for trip in row.get('Timetables') or []:
            if trip['ServiceDay'].get('ServiceTag') in ('寒暑假', '臨時調度', '春節'): skipped['special days'] += 1; continue
            first = min(trip['StopTimes'], key=lambda s: s['StopSequence'])
            if first['StopSequence'] != 1: skipped['starts on the way'] += 1; continue
            for day, runs in enumerate(days(trip['ServiceDay'])):
                if runs: times[key, day].add(minutes(first['DepartureTime']))
        for band in row.get('Frequencys') or []:
            for day, runs in enumerate(days(band['ServiceDay'])):
                if runs and band['MinHeadwayMins'] > 0:
                    waits[key, day].append((minutes(band['StartTime']), minutes(band['EndTime']), band['MinHeadwayMins'], band['MaxHeadwayMins']))

    def ride(key):
        points = [(s['StopPosition']['PositionLat'], s['StopPosition']['PositionLon']) for s in order[key]['Stops']]
        return sum(metres(a, b) for a, b in zip(points, points[1:])) * 1.15 / PACE[0] / 60 + PACE[1] / 60 * (len(points) - 1)

    def service(key, day):
        """(departures, first, last, headway) of one direction on one kind of day, or None if it does not run."""
        if times[key, day]: return sorted(times[key, day]), None, None, None
        bands = waits[key, day]
        if bands: return [], min(b[0] for b in bands), max(b[1] for b in bands), (min(b[2] for b in bands), max(b[3] for b in bands))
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
    for uid in sorted({k[0] for k in order}):
        sample = order.get((uid, 0)) or order[uid, 1]; parent = parents.get(sample['RouteUID'], {})
        zh, en = name(sample)
        entry = {'Id': uid, 'pathAttributeId': uid, 'nameZh': zh, 'nameEn': en, 'pathAttributeName': zh, 'pathAttributeEname': en,
                 'departureZh': parent.get('DepartureStopNameZh', ''), 'departureEn': parent.get('DepartureStopNameEn', ''),
                 'destinationZh': parent.get('DestinationStopNameZh', ''), 'destinationEn': parent.get('DestinationStopNameEn', ''),
                 'providerId': city + str(sample['Operators'][0]['OperatorID']) if sample.get('Operators') else ''}
        directions = []
        for direction, prefix in ((0, 'go'), (1, 'back')):
            key = (uid, direction)
            if key not in order: continue
            plans = [service(key, day) for day in (0, 1)]
            if not any(plans):
                plans = [turned(key, day) for day in (0, 1)]
                kept['other direction' if any(plans) else 'no times'] += 1
                if not any(plans): continue
            else: kept['timetable' if any(p and p[0] for p in plans) else 'headway'] += 1
            directions.append(direction)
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
                identity, position = f'{uid}:{direction}:{index}', stop['StopPosition']
                stops.append({'Id': identity, 'routeId': uid, 'nameZh': stop['StopName']['Zh_tw'].strip(), 'nameEn': stop['StopName'].get('En', '').strip(),
                              'seqNo': index, 'goBack': str(direction), 'latitude': round(position['PositionLat'], 6),
                              'longitude': round(position['PositionLon'], 6), 'stopLocationId': city + '-' + stop['StationID']})
                paths.append({'pathAttributeId': uid, 'stopId': identity, 'sequenceNo': len([p for p in paths[-400:] if p['pathAttributeId'] == uid]) + 1})
    running = {r['Id'] for r in routes}
    for row in raw['Shape']:
        uid = row.get('SubRouteUID') or row['RouteUID']
        if uid in running and (uid, row.get('Direction')) in order:
            shapes.append({'RouteID': uid, 'SubRouteID': '', 'GoBack': str(row['Direction']), 'wkt': row['Geometry']})
    providers = [{'id': city + str(o['OperatorID']), 'nameZn': o['OperatorName']['Zh_tw'], 'nameEn': o['OperatorName'].get('En', '')} for o in raw['Operator']]
    stamp = max(r['UpdateTime'] for r in raw['StopOfRoute'])
    feeds = []; args.out.mkdir(parents=True, exist_ok=True)
    for name, rows in (('GetRoute', routes), ('GetStop', stops), ('GetPathDetail', paths), ('GetProvider', providers), ('GetBusShape', shapes)):
        decoded = json.dumps({'EssentialInfo': {'UpdateTime': stamp}, 'BusInfo': rows}, ensure_ascii=False, separators=(',', ':')).encode()
        packed = gzip.compress(decoded, 9, mtime=0); (args.out / f'{name}.gz').write_bytes(packed)
        feeds.append({'name': name, 'bytes': len(packed), 'decodedBytes': len(decoded), 'rows': len(rows), 'sha256': hashlib.sha256(packed).hexdigest(), 'sourceTime': stamp})
        print(name, len(packed), 'bytes', len(rows), 'rows')
    args.provenance.write_text(json.dumps({'collectedAt': receipt['collectedAt'], 'source': receipt['source'], 'license': receipt['license'],
        'directions': dict(kept), 'skippedTrips': dict(skipped), 'feeds': feeds}, ensure_ascii=False, indent=2) + '\n', encoding='utf-8')
    print(dict(kept), dict(skipped))

if __name__ == '__main__': main()
