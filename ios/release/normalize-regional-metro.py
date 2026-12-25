#!/usr/bin/env python3
"""Adds the metros that TDX alone describes to the bundled metro network: with --input Kaohsiung's metro and light rail
and Taichung's metro, with --north the airport line, the Danhai and Ankeng light rails and the Maokong gondola.

Input: collect-rail-data.py snapshots (rail-raw.json.gz) and ios/TaipeiBus/MetroNetwork.json.
The systems a snapshot covers are replaced; all others are kept as they are.
Where an operator publishes every station's departures (Kaohsiung), those go in as timetables, and
the running times come from them; Taichung publishes its headways and first and last trains.
"""
import argparse, collections, gzip, json, pathlib, re, statistics
from rail_geometry import Track, metres, simplify, wkt

ROOT = pathlib.Path(__file__).resolve().parents[1]
DAYS = ['Sunday', 'Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday']
# TDX gives no colour for the Kaohsiung lines; these are the operator's line colours.
COLORS = {('KRTC', 'R'): '#E20B65', ('KRTC', 'O'): '#FAA73F', ('KLRT', 'C'): '#5BA83B'}
NAMES = {('KRTC', 'R'): ('紅線', 'Red Line'), ('KRTC', 'O'): ('橘線', 'Orange Line'),
         ('KLRT', 'C'): ('環狀輕軌', 'Circular Light Rail'), ('TMRT', 'G'): ('綠線', 'Green Line'),
         ('NTDLRT', 'V'): ('淡海輕軌', 'Danhai Light Rail'), ('NTALRT', 'K'): ('安坑輕軌', 'Ankeng Light Rail'), ('TRTCMG', 'MK'): ('貓空纜車', 'Maokong Gondola'),
         # Two services on one track, as the platforms announce them.
         ('TYMC', 'A'): ('機場捷運普通車', 'Airport MRT Commuter'), ('TYMC', 'AE'): ('機場捷運直達車', 'Airport MRT Express')}
# TDX puts 台北小城 13 m from the next station, 耕莘安康院區; this is where OpenStreetMap has it.
MISPLACED = {('NTALRT', 'K03'): (121.499369, 24.953693)}
# TDX has none for the gondola, and for the Danhai line a red too bright for white lettering.
NORTH_COLORS = {'TRTCMG': '#4E8A3C', 'NTDLRT': '#E63A1E'}
SOUTH, NORTH = ('KRTC', 'KLRT', 'TMRT'), ('TYMC', 'NTDLRT', 'NTALRT', 'TRTCMG')
# Stations of two systems this close together are a walk outside the gates.
WALK_METRES = 450


def point(p): return {'latitude': round(p[1], 6), 'longitude': round(p[0], 6)}
def position(p): return (p['PositionLon'], p['PositionLat'])
def days(service): return [i for i, name in enumerate(DAYS) if service.get(name)], bool(service.get('NationalHolidays'))


def minute(text):
    """Minutes since midnight of the service day: trains before 03:00 belong to the day before."""
    hours, minutes = map(int, text.split(':')[:2]); value = hours * 60 + minutes
    return value if value >= 180 else value + 1440


def pack(values):
    """「360 5 6 6」: the first departure, then the gaps, in minutes."""
    return ' '.join(map(str, [values[0]] + [b - a for a, b in zip(values, values[1:])]))


def system(op, data):
    prefix = f'metro:{op}:'
    get = lambda name: data.get(f'{op}/{name}') or []
    exits = collections.defaultdict(list)
    for e in get('StationExit'):
        exits[e['StationID']].append({'id': f"{prefix}{e['StationID']}:exit:{e['ExitID']}", 'name': e['ExitName'].get('Zh_tw', ''),
            'englishName': e['ExitName'].get('En', ''), 'coordinate': point(position(e['ExitPosition'])), 'accessible': bool(e.get('Elevator'))})
    where, stations = {}, []
    for s in get('Station'):
        where[s['StationID']] = position(s['StationPosition']); name = s['StationName']['Zh_tw'].split('(')[0]
        # The light rail list says 「凱旋公園站」 for some stops and leaves 站 out for others.
        if op == 'KLRT': name = name.removesuffix('站')
        stations.append({'id': prefix + s['StationID'], 'operatorID': op, 'code': s['StationID'], 'name': name,
            'englishName': s['StationName'].get('En', '').split('(')[0].strip(), 'coordinate': point(where[s['StationID']]), 'exits': exits[s['StationID']]})

    tables = collections.defaultdict(dict)
    for t in get('StationTimeTable'):
        tag = (tuple(days(t['ServiceDay'])[0]), days(t['ServiceDay'])[1])
        values = sorted({minute(x.get('DepartureTime') or x['ArrivalTime']) for x in t['Timetables']})
        assert (t['StationID'], str(t['Direction']), tag) not in tables or tables[(t['StationID'], str(t['Direction']))].get(tag) is None
        tables[(t['StationID'], str(t['Direction']))][tag] = values

    lines, patterns, timetables = [], [], []
    for row in get('Line'):
        line = row['LineID']; name, english = NAMES[(op, line)]
        shape = next(s for s in get('Shape') if s['LineID'] == line); track = Track(wkt(shape['Geometry']))
        used = {s['StationID'] for r in get('StationOfRoute') if r['LineID'] == line for s in r['Stations']}
        for station in sorted(used):
            away = track.anchor(station, where[station])
            if away > 150: raise SystemExit(f'{op} {station} is {away:.0f} m from its track')
        lines.append({'id': prefix + line, 'operatorID': op, 'code': line, 'name': name, 'englishName': english,
                      'color': row.get('LineColor') or COLORS[(op, line)], 'mode': 'lightRail' if op == 'KLRT' else 'metro', 'coordinates': []})
        for route in [r for r in get('StationOfRoute') if r['LineID'] == line]:
            direction = str(route['Direction']); ids = [s['StationID'] for s in sorted(route['Stations'], key=lambda s: s['Sequence'])]
            runs = {(t['FromStationID'], t['ToStationID']): t for r in get('S2STravelTime') if r['RouteID'] == route['RouteID'] for t in r['TravelTimes']}
            loop = ids[0] == ids[-1]
            chain = ids[:-1] if loop else ids

            def leg(a, b):
                """Seconds from leaving a to leaving b, from the published departures, else the running time."""
                # Where a line's tables begin and end (the circle's first station) the same stretch the
                # other way has them.
                for start, end, way in ((a, b, direction), (b, a, '1' if direction == '0' else '0')):
                    gaps = []; trains = 0
                    for tag, values in tables.get((start, way), {}).items():
                        after = tables.get((end, way), {}).get(tag, []); trains += len(after)
                        gaps += [y - x for x, y in zip(reversed(values), reversed(after)) if 0 < y - x < 10]
                    if trains and len(gaps) >= trains * 0.8: return statistics.mean(gaps) * 60
                run = runs.get((a, b)) or runs[(b, a)]
                return run['RunTime']

            def dwell(station):
                stop = [t['StopTime'] for (a, _), t in runs.items() if a == station]
                value = min(stop) if stop else 25
                # The terminals' value is the turn-round, not a stop on the way.
                return value if 0 < value <= 60 else 25

            def pattern(suffix, stops, headsign=None):
                seconds, dwells, path, windows = [], [0], [], []
                for a, b in zip(stops, stops[1:]):
                    last = b == stops[-1] and not loop
                    seconds.append(max(30, round(leg(a, b) - (0 if last or not tables.get((b, direction)) else dwell(b)))))
                    dwells.append(0 if last else dwell(b))
                    piece = track.path(a, b)
                    if not piece or len(piece) < 2: raise SystemExit(f'{op} track broken between {a} and {b}')
                    # Between stations only, so every station stays exactly on its track.
                    piece = simplify(piece, 0.8); path += piece if not path else piece[1:]
                for station in stops[:-1]:
                    table = tables.get((station, direction))
                    if table: first, last = min(v[0] for v in table.values()), max(v[-1] for v in table.values())
                    else:
                        rows = [r for r in get('FirstLastTimetable') if r['StationID'] == station and r.get('DestinationStaionID') == ids[-1] and r.get('FirstTrainTime')]
                        if not rows: continue
                        first, last = min(minute(r['FirstTrainTime']) for r in rows), max(minute(r['LastTrainTime']) for r in rows)
                    windows.append({'stationID': prefix + station, 'first': f'{first // 60 % 24:02d}:{first % 60:02d}', 'last': f'{last // 60 % 24:02d}:{last % 60:02d}'})
                periods = []
                for f in [f for f in get('Frequency') if f['RouteID'] == route['RouteID']]:
                    weekdays, holiday = days(f['ServiceDay'])
                    for h in f['Headways']:
                        low, high = h['MinHeadwayMins'], h['MaxHeadwayMins']
                        end = h['EndTime'] if h['EndTime'] < '24:00' else f"{int(h['EndTime'][:2]) - 24:02d}{h['EndTime'][2:]}"
                        periods.append({'weekdays': weekdays, 'holiday': holiday, 'start': h['StartTime'], 'end': end,
                                        'minimumSeconds': (low or high) * 60, 'maximumSeconds': high * 60})
                value = {'id': prefix + route['RouteID'] + suffix, 'lineID': prefix + line, 'direction': direction,
                    'stationIDs': [prefix + s for s in stops], 'stationCoordinates': [point(track.anchors[s]) for s in stops],
                    'coordinates': [point(p) for p in path], 'seconds': seconds, 'dwellSeconds': dwells,
                    'firstDeparture': windows[0]['first'], 'lastDeparture': windows[0]['last'],
                    'headwaySeconds': max([p['maximumSeconds'] for p in periods] or [900]), 'periods': periods, 'stationWindows': windows}
                if headsign: value['headsign'], value['englishHeadsign'] = headsign
                return value

            if loop:
                # A circle has no terminal. Two open chains, cut on opposite sides, hold every ride of up to
                # half the circle without a station appearing twice; the same trains run both.
                half = len(chain) // 2; sign = ('順行', 'Clockwise') if direction == '0' else ('逆行', 'Counterclockwise')
                patterns += [pattern('', chain, sign), pattern('-B', chain[half:] + chain[:half], sign)]
            else: patterns.append(pattern('', chain))
        own = [p for p in patterns if p['lineID'] == prefix + line and p['direction'] == '0']; full = max(own, key=lambda p: len(p['stationIDs']))
        lines[-1]['coordinates'] = list(full['coordinates'])
        if op == 'KLRT':
            a, b = full['stationIDs'][-1].rsplit(':', 1)[1], full['stationIDs'][0].rsplit(':', 1)[1]
            lines[-1]['coordinates'] += [point(p) for p in simplify(track.path(a, b), 0.8)[1:]]
        for (station, direction), table in sorted(tables.items()):
            if station not in used: continue
            timetables.append({'stationID': prefix + station, 'lineID': prefix + line, 'direction': direction,
                'days': [{'weekdays': list(tag[0]), 'holiday': tag[1], 'departures': pack(values)} for tag, values in sorted(table.items())]})
    transfers = [{'from': prefix + t['FromStationID'], 'to': prefix + t['ToStationID'], 'seconds': float(t['TransferTime']) * 60,
                  'instructions': '站內轉乘 · ' + t['ToStationName']['Zh_tw'], 'external': False} for t in get('LineTransfer')]
    return lines, stations, patterns, transfers, timetables


def northern(op, data):
    """Systems whose trains on one track stop differently or turn off: a pattern for each way of stopping, with the
    departures of its own trains. The gondola publishes only its first and last cabin."""
    prefix = f'metro:{op}:'
    get = lambda name: data.get(f'{op}/{name}') or []
    lines, stations, _, _, _ = system(op, {k: v for k, v in data.items() if k.split('/')[1] in ('Station', 'StationExit')})
    for s in stations:
        # 「A3 新北產業園區站」 is 新北產業園區 at the Circular Line's side, but 台北車站 keeps its name.
        if not s['name'].endswith('車站'): s['name'] = s['name'].removesuffix('站')
        if s['englishName'] != 'Taipei Main Station': s['englishName'] = s['englishName'].removesuffix(' Station')
        # 「Exit1」 on the airport line: the number on the sign is read after a space.
        for e in s['exits']: e['englishName'] = re.sub(r'^Exit(?=\w)', 'Exit ', e['englishName'])
        if op == 'TRTCMG': s['name'], s['englishName'] = '貓纜' + s['name'], 'Maokong Gondola ' + s['englishName']
    where = {s['StationID']: MISPLACED.get((op, s['StationID']), position(s['StationPosition'])) for s in get('Station')}
    for s in stations: s['coordinate'] = point(where[s['code']])
    row = get('Line')[0]; code = row['LineID']; track = Track(wkt(get('Shape')[0]['Geometry']))
    for station in where:
        away = track.anchor(station, where[station])
        if away > 150: raise SystemExit(f'{op} {station} is {away:.0f} m from its track')
    routes = {(r['RouteID'], str(r['Direction'])): [s['StationID'] for s in sorted(r['Stations'], key=lambda s: s['Sequence'])] for r in get('StationOfRoute')}
    whole = {d: max((v for (_, way), v in routes.items() if way == d), key=len) for d in '01'}
    runs = {(x['FromStationID'], x['ToStationID']): x['RunTime'] for t in get('S2STravelTime') for x in sorted(t['TravelTimes'], key=lambda x: -x['RunTime'])}

    services = {}  # (route, way of stopping, direction, last station) -> days -> station -> departures
    for t in get('StationTimeTable'):
        weekdays, holiday = days(t['ServiceDay'])
        for x in t['Timetables']:
            key = (t['RouteID'], x.get('StoppingPatternID') or '', str(t['Direction']), t['DestinationStaionID'])
            services.setdefault(key, {}).setdefault((tuple(weekdays), holiday), {}).setdefault(t['StationID'], set()).add(minute(x['DepartureTime']))
    if not services:
        for d in '01': services[(f'{code}-1', '', d, whole[d][-1])] = {}

    def hops(tables, stops):
        """The usual minutes between departures at neighbouring stops."""
        result = {}
        for a, b in zip(stops, stops[1:]):
            gaps = collections.Counter(y - max(x for x in table[a] if x < y) for table in tables.values() if a in table for y in table.get(b, ()) if min(table[a]) < y)
            if gaps: result[(a, b)] = gaps.most_common(1)[0][0]
        return result

    patterns, timetables, codes = [], [], []
    for (route, stopping, direction, last), tables in sorted(services.items()):
        order = routes.get((route, direction), whole[direction])
        if last not in order: order = whole[direction]
        stops = [s for s in order if not tables or s == last or any(s in table for table in tables.values())]
        stops = stops[:stops.index(last) + 1]
        usual = hops(tables, stops)
        # V06 lists both branches' holiday trains under each: a departure that follows none from the stop before is another train's.
        for table in tables.values():
            for a, b, c in zip(stops, stops[1:], stops[2:]):
                if min(len(table.get(a, ())), len(table.get(c, ())) or 999) * 1.2 < len(table.get(b, ())):
                    kept = {y for y in table[b] if any(abs(y - x - usual[(a, b)]) <= 1 for x in table[a])}
                    print(op, route, direction, b, 'dropped', len(table[b]) - len(kept), 'of', len(table[b]), 'departures'); table[b] = kept
        seconds, dwells, path = [], [0], []
        other = {}
        for (r, sp, way, _), v in sorted(services.items(), key=lambda item: item[0][:2] == (route, stopping)):
            if way != direction: other |= hops(v, [s for s in routes.get((r, way), whole[way]) if any(s in t for t in v.values())])
        for i, (a, b) in enumerate(zip(stops, stops[1:])):
            final = b == last; official = runs.get((a, b)) or runs.get((b, a)); taken = usual.get((a, b))
            if op == 'TRTCMG':
                first = {(f['StationID'], f['DestinationStaionID']): minute(f['FirstTrainTime']) for f in get('FirstLastTimetable')}
                ends = lambda s, way: next((v for (station, end), v in first.items() if station == s and end.endswith(whole[way][-1][-1])), None)
                back = '1' if direction == '0' else '0'
                gap = ends(b, direction) - ends(a, direction) if not final else ends(a, back) - ends(b, back)
                run, dwell = gap * 60, 0
            elif taken and not final:
                # From leaving one station to leaving the next: the official running time, and the rest is the stop
                # there, minutes long where an ordinary train lets an express by.
                run = min(official or 9999, taken * 60 - 25); dwell = taken * 60 - run
            else:
                run, dwell = official or other[(b, a)] * 60 - 25, 0
            if final: dwell = 0
            seconds.append(max(30, run)); dwells.append(dwell)
            piece = track.path(a, b)
            if not piece or len(piece) < 2: raise SystemExit(f'{op} track broken between {a} and {b}')
            piece = simplify(piece, 0.8); path += piece if not path else piece[1:]
        windows, periods = [], []
        for station in stops[:-1]:
            if tables: first, close = min(min(t[station]) for t in tables.values() if t.get(station)), max(max(t[station]) for t in tables.values() if t.get(station))
            else:
                rows = [r for r in get('FirstLastTimetable') if r['StationID'] == station and r['DestinationStaionID'] == last]
                first, close = min(minute(r['FirstTrainTime']) for r in rows), max(minute(r['LastTrainTime']) for r in rows)
            windows.append({'stationID': prefix + station, 'first': f'{first // 60 % 24:02d}:{first % 60:02d}', 'last': f'{close // 60 % 24:02d}:{close % 60:02d}'})
        for (weekdays, holiday), table in sorted(tables.items()):
            # How often they leave the first stop, hour by hour.
            times = sorted(table[stops[0]])
            for hour in range(times[0] // 60, times[-1] // 60 + 1):
                gaps = [b - a for a, b in zip(times, times[1:]) if b > hour * 60 and a < hour * 60 + 60]
                low, high = (min(gaps), max(gaps)) if gaps else (60, 60)
                period = {'weekdays': list(weekdays), 'holiday': holiday, 'start': f'{hour % 24:02d}:00', 'end': f'{(hour + 1) % 24:02d}:00', 'minimumSeconds': low * 60, 'maximumSeconds': high * 60}
                if periods and periods[-1]['weekdays'] == list(weekdays) and (periods[-1]['minimumSeconds'], periods[-1]['maximumSeconds'], periods[-1]['end']) == (low * 60, high * 60, period['start']): periods[-1]['end'] = period['end']
                else: periods.append(period)
        if op == 'TRTCMG':
            # Cabins follow one another within a minute or so; most of the wait is the queue. None runs on Mondays.
            open_ = [i for i in range(7) if any(r['ServiceDay'][DAYS[i]] for r in get('FirstLastTimetable'))]
            periods = [{'weekdays': [i for i in range(7) if i not in open_], 'holiday': False, 'start': '00:00', 'end': '23:59', 'minimumSeconds': 0, 'maximumSeconds': 0},
                       {'weekdays': open_, 'holiday': True, 'start': '00:00', 'end': '23:59', 'minimumSeconds': 60, 'maximumSeconds': 240}]
        express = any(s not in stops for s in order[order.index(stops[0]):order.index(last)])
        line = code + 'E' if express else code
        if line not in codes: codes.append(line)
        identifier = prefix + route + (('-' + stopping) if stopping and len({sp for (r, sp, _, _) in services if r == route}) > 1 else '')
        patterns.append({'id': identifier, 'lineID': prefix + line, 'direction': direction,
            'stationIDs': [prefix + s for s in stops], 'stationCoordinates': [point(track.anchors[s]) for s in stops], 'coordinates': [point(p) for p in path],
            'seconds': seconds, 'dwellSeconds': dwells, 'firstDeparture': windows[0]['first'], 'lastDeparture': windows[0]['last'],
            'headwaySeconds': max(p['maximumSeconds'] for p in periods), 'periods': periods, 'stationWindows': windows})
        for station in stops[:-1]:
            listed = [{'weekdays': list(k[0]), 'holiday': k[1], 'departures': pack(sorted(t[station]))} for k, t in sorted(tables.items()) if t.get(station)]
            if listed: timetables.append({'stationID': prefix + station, 'lineID': prefix + line, 'direction': direction, 'patternID': identifier, 'days': listed})
    for line in sorted(codes):
        name, english = NAMES[(op, line)]; own = [p for p in patterns if p['lineID'] == prefix + line and p['direction'] == '0']
        lines.append({'id': prefix + line, 'operatorID': op, 'code': code, 'name': name, 'englishName': english, 'color': NORTH_COLORS.get(op) or row['LineColor'],
                      'mode': {'TYMC': 'metro', 'TRTCMG': 'gondola'}.get(op, 'lightRail'), 'coordinates': list(max(own, key=lambda p: len(p['stationIDs']))['coordinates'])})
    return lines, stations, patterns, [], timetables


def main():
    parser = argparse.ArgumentParser(); parser.add_argument('--input', type=pathlib.Path); parser.add_argument('--north', type=pathlib.Path)
    parser.add_argument('--network', type=pathlib.Path, default=ROOT / 'TaipeiBus/MetroNetwork.json')
    args = parser.parse_args(); data = {}
    for path in filter(None, (args.input, args.north)): data |= json.loads(gzip.decompress(path.read_bytes()))['data']
    network = json.loads(args.network.read_text('utf-8')); new = (SOUTH if args.input else ()) + (NORTH if args.north else ())
    ours = lambda identifier: identifier.split(':')[1] in new
    for key, field in (('lines', 'id'), ('stations', 'id'), ('patterns', 'id'), ('transfers', 'from')):
        network[key] = [x for x in network[key] if not ours(x[field])]
    network['transfers'] = [t for t in network['transfers'] if not ours(t['to'])]
    network['timetables'] = [t for t in network['timetables'] if not ours(t['stationID'])]
    fresh = []
    for op in new:
        lines, stations, patterns, transfers, timetables = (northern if op in NORTH else system)(op, data); fresh += stations
        network['lines'] += lines; network['stations'] += stations; network['patterns'] += patterns
        network['transfers'] += transfers; network['timetables'] += timetables
        print(op, len(stations), 'stations', len(patterns), 'patterns', [round((sum(p['seconds']) + sum(p['dwellSeconds'])) / 60, 1) for p in patterns], 'minutes')
    linked = {(t['from'], t['to']) for t in network['transfers']}
    doors = lambda s: [(e['coordinate']['longitude'], e['coordinate']['latitude']) for e in s['exits']] or [(s['coordinate']['longitude'], s['coordinate']['latitude'])]
    middle = lambda s: (s['coordinate']['longitude'], s['coordinate']['latitude']); added = {s['id'] for s in fresh}
    for i, a in enumerate(network['stations']):
        for b in network['stations'][i + 1:]:
            if a['operatorID'] == b['operatorID'] or not {a['id'], b['id']} & added or (a['id'], b['id']) in linked: continue
            away = min(metres(p, q) for p in doors(a) for q in doors(b))
            if away > WALK_METRES: continue
            # Doors can stand side by side over platforms far apart, as the airport line's do at 台北車站.
            if {a['operatorID'], b['operatorID']} & set(NORTH): away = max(away, metres(middle(a), middle(b)))
            for x, y in ((a, b), (b, a)):
                network['transfers'].append({'from': x['id'], 'to': y['id'], 'seconds': round(away * 1.25 / 1.2 + 120), 'instructions': '步行轉乘 · ' + y['name'], 'external': True})
            print('walk', a['name'], a['code'], '-', b['name'], b['code'], round(away), 'm')
    network['source'] = 'MOTC TDX; Taipei, New Taipei, Taoyuan, Taichung and Kaohsiung metro official routes, timetables, track geometry, exits and station-pair times'
    args.network.write_text(json.dumps(network, ensure_ascii=False, separators=(',', ':')) + '\n', 'utf-8')
    print({key: len(network[key]) for key in ('lines', 'stations', 'patterns', 'transfers', 'timetables')}, args.network.stat().st_size, 'bytes')


if __name__ == '__main__': main()
