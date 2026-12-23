#!/usr/bin/env python3
"""Adds the Kaohsiung metro, Kaohsiung light rail and Taichung metro to the bundled metro network.

Input: the collect-rail-data.py snapshot (rail-raw.json.gz) and ios/TaipeiBus/MetroNetwork.json.
The Taipei systems already in the network are kept as they are; the three systems are replaced.
Where an operator publishes every station's departures (Kaohsiung), those go in as timetables, and
the running times come from them; Taichung publishes its headways and first and last trains.
"""
import argparse, collections, gzip, json, pathlib, statistics
from rail_geometry import Track, metres, simplify, wkt

ROOT = pathlib.Path(__file__).resolve().parents[1]
DAYS = ['Sunday', 'Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday']
# TDX gives no colour for the Kaohsiung lines; these are the operator's line colours.
COLORS = {('KRTC', 'R'): '#E20B65', ('KRTC', 'O'): '#FAA73F', ('KLRT', 'C'): '#5BA83B'}
NAMES = {('KRTC', 'R'): ('紅線', 'Red Line'), ('KRTC', 'O'): ('橘線', 'Orange Line'),
         ('KLRT', 'C'): ('環狀輕軌', 'Circular Light Rail'), ('TMRT', 'G'): ('烏日文心北屯線', 'Wuri-Wenxin-Beitun Line')}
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


def main():
    parser = argparse.ArgumentParser(); parser.add_argument('--input', type=pathlib.Path, required=True)
    parser.add_argument('--network', type=pathlib.Path, default=ROOT / 'TaipeiBus/MetroNetwork.json')
    args = parser.parse_args(); data = json.loads(gzip.decompress(args.input.read_bytes()))['data']
    network = json.loads(args.network.read_text('utf-8')); new = ('KRTC', 'KLRT', 'TMRT')
    ours = lambda identifier: identifier.split(':')[1] in new
    for key, field in (('lines', 'id'), ('stations', 'id'), ('patterns', 'id'), ('transfers', 'from')):
        network[key] = [x for x in network[key] if not ours(x[field])]
    network['timetables'] = []
    fresh = []
    for op in new:
        lines, stations, patterns, transfers, timetables = system(op, data); fresh += stations
        network['lines'] += lines; network['stations'] += stations; network['patterns'] += patterns
        network['transfers'] += transfers; network['timetables'] += timetables
        print(op, len(stations), 'stations', len(patterns), 'patterns', [round((sum(p['seconds']) + sum(p['dwellSeconds'])) / 60, 1) for p in patterns], 'minutes')
    linked = {(t['from'], t['to']) for t in network['transfers']}
    doors = lambda s: [(e['coordinate']['longitude'], e['coordinate']['latitude']) for e in s['exits']] or [(s['coordinate']['longitude'], s['coordinate']['latitude'])]
    for a in fresh:
        for b in fresh:
            if a['operatorID'] == b['operatorID'] or (a['id'], b['id']) in linked: continue
            away = min(metres(p, q) for p in doors(a) for q in doors(b))
            if away > WALK_METRES: continue
            network['transfers'].append({'from': a['id'], 'to': b['id'], 'seconds': round(away * 1.25 / 1.2 + 120), 'instructions': '步行轉乘 · ' + b['name'], 'external': True})
            if a['id'] < b['id']: print('walk', a['name'], '-', b['name'], round(away), 'm')
    network['source'] = 'MOTC TDX; Taipei, New Taipei, Taichung and Kaohsiung metro official routes, timetables, track geometry, exits and station-pair times'
    args.network.write_text(json.dumps(network, ensure_ascii=False, separators=(',', ':')) + '\n', 'utf-8')
    print({key: len(network[key]) for key in ('lines', 'stations', 'patterns', 'transfers', 'timetables')}, args.network.stat().st_size, 'bytes')


if __name__ == '__main__': main()
