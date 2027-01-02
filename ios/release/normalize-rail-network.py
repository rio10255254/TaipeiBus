#!/usr/bin/env python3
"""TRA and THSR stations, tracks and fares for the app, from the official snapshots.

Input: the collect-rail-data.py snapshot, and TRA's own fare file between every pair of stations
(ods.railway.gov.tw, 臺鐵鐵路票價). Writes RailNetwork.json: stations with exits, track between neighbouring
stations (encoded polylines), the lines the map draws, walks between stations, and the fares.
"""
import argparse, base64, collections, gzip, json, math, pathlib, struct
from rail_geometry import Track, encode, metres, simplify, wkt

ROOT = pathlib.Path(__file__).resolve().parents[1]
# TRA publishes no line colours; one blue for the system, the high-speed line in its own orange.
TRA_COLOR, THSR_COLOR = '#2B5CA8', '#D2571C'
# Fare classes by the train kinds of rail_timetable.py, as class codes of TRA's fare file.
TRA_FARES = [('express', 1), ('chuKuang', 4), ('local', 6)]


def point(p): return {'latitude': round(p[1], 6), 'longitude': round(p[0], 6)}
def position(p): return (p['PositionLon'], p['PositionLat'])
def plain(name): return name.replace('臺', '台')


def tracks(operator, line, stations, where, chunks, joins, tolerance, notes):
    track = Track([simplify(c, 2) for c in chunks], joins); edges = []
    for s in stations:
        away = track.anchor(s, where[s])
        if away > 300: notes.append(f'{operator} {line} {s} is {away:.0f} m from its track')
        track.platforms(s, 60)
    for a, b in zip(stations, stations[1:]):
        path = track.path(a, b); straight = metres(where[a], where[b])
        if path is None or sum(metres(p, q) for p, q in zip(path, path[1:])) > max(1500, straight * 2.2):
            notes.append(f'{operator} {line} {a}-{b} has no continuous track; straight {straight / 1000:.1f} km'); path = [where[a], where[b]]
        edges.append([f'{operator}:{a}', f'{operator}:{b}', encode(simplify(path, tolerance))])
    return edges


def main():
    parser = argparse.ArgumentParser(); parser.add_argument('--input', type=pathlib.Path, required=True)
    parser.add_argument('--tra-fares', type=pathlib.Path, required=True)
    parser.add_argument('--out', type=pathlib.Path, default=ROOT / 'TaipeiBus/RailNetwork.json')
    args = parser.parse_args(); data = json.loads(gzip.decompress(args.input.read_bytes()))['data']; notes = []
    # The island is a circle, so TRA lists every pair both ways round; trains take the shorter one.
    best = {}
    for row in json.loads(args.tra_fares.read_text('utf-8')):
        key = (row['startStaCode'], row['endStaCode'])
        if key not in best or row['mileage'] < best[key][0]:
            best[key] = (row['mileage'], {d['trnclassCode']: d['adultTktPrice'] for d in row['details']})
    # Passenger stations only: signal stations and yards have no fare, and one tour stop is on no line.
    public = {a for a, _ in best} & {s['StationID'] for l in data['TRA/StationOfLine'] for s in l['Stations']}
    notes.append('not for passengers: ' + ', '.join(s['StationName']['Zh_tw'] for s in data['TRA/Station'] if s['StationID'] not in public))
    exits = collections.defaultdict(list)
    for e in data['THSR/StationExit']:
        exits['THSR:' + e['StationID']].append({'id': f"rail:THSR:{e['StationID']}:exit:{e['ExitID']}", 'name': e['ExitName']['Zh_tw'],
            'englishName': e['ExitName'].get('En', ''), 'coordinate': point(position(e['ExitPosition'])), 'accessible': bool(e.get('Elevator'))})
    stations, where = [], {'TRA': {}, 'THSR': {}}
    for operator in ('THSR', 'TRA'):
        for s in data[operator + '/Station']:
            if operator == 'TRA' and s['StationID'] not in public: continue
            key = f"{operator}:{s['StationID']}"; where[operator][s['StationID']] = position(s['StationPosition'])
            # 0 special and 1 first-class stations are the ones riders look for from far out.
            rank = 0 if operator == 'THSR' else int(s.get('StationClass') or 5)
            stations.append({'id': key, 'name': plain(s['StationName']['Zh_tw']), 'englishName': s['StationName'].get('En', ''),
                'coordinate': point(where[operator][s['StationID']]), 'rank': rank, 'exits': exits[key]})
    lines = []
    order = [s['StationID'] for s in sorted(data['THSR/StationOfLine'][0]['Stations'], key=lambda s: s['Sequence'])]
    lines.append({'id': 'THSR', 'operatorID': 'THSR', 'name': '高鐵', 'englishName': 'High Speed Rail', 'color': THSR_COLOR,
                  'tracks': tracks('THSR', 'HSRL', order, where['THSR'], [c for s in data['THSR/Shape'] for c in wkt(s['Geometry'])], 5, 6, notes)})
    names = {l['LineID']: (l['LineNameZh'], l['LineNameEn']) for l in data['TRA/Line']}
    shapes = {s['LineID']: wkt(s['Geometry']) for s in data['TRA/Shape']}
    for l in data['TRA/StationOfLine']:
        order = [s['StationID'] for s in sorted(l['Stations'], key=lambda s: s['Sequence']) if s['StationID'] in public]
        # The junction at the end of a branch is drawn on the main line.
        chunks = shapes[l['LineID']] + (shapes['WL'] + shapes['EL'] + shapes['WL-C'] if l['LineID'] not in ('WL', 'EL') else [])
        lines.append({'id': 'TRA:' + l['LineID'], 'operatorID': 'TRA', 'name': plain(names[l['LineID']][0]), 'englishName': names[l['LineID']][1],
                      'color': TRA_COLOR, 'tracks': tracks('TRA', l['LineID'], order, where['TRA'], chunks, 80, 6, notes)})
    # Walks between two systems' stations, door to door: the published exits, else the station itself.
    transfers = []
    door = {s['id']: [(e['coordinate']['longitude'], e['coordinate']['latitude']) for e in s['exits']] or [(s['coordinate']['longitude'], s['coordinate']['latitude'])] for s in stations}
    for a in (s for s in stations if s['id'].startswith('THSR')):
        near = min(((min(metres(p, q) for p in door[a['id']] for q in door[b['id']]), b) for b in stations if b['id'].startswith('TRA')), key=lambda x: x[0])
        if near[0] > 700: notes.append(f"{a['name']}: nearest TRA station {near[1]['name']} {near[0] / 1000:.1f} km, no transfer"); continue
        # Through both gates and along the concourse; the walk outdoors at 1.2 m/s with a quarter more for the way round.
        transfers.append({'from': a['id'], 'to': near[1]['id'], 'seconds': 480 + round(near[0] * 1.25 / 1.2)})
    thsr = [s['id'] for s in stations if s['id'].startswith('THSR')]; index = {s: i for i, s in enumerate(thsr)}
    hsr = {name: [[0] * len(thsr) for _ in thsr] for name in ('reserved', 'unreserved', 'business')}
    for row in data['THSR/ODFare']:
        i, j = index['THSR:' + row['OriginStationID']], index['THSR:' + row['DestinationStationID']]
        for f in row['Fares']:
            if f['TicketType'] == 1 and f['FareClass'] == 1:
                name = {1: 'reserved', 2: 'business', 3: 'unreserved'}.get(f['CabinClass'])
                if name: hsr[name][i][j] = f['Price']
    codes = sorted(public); classes = {}
    for name, code in TRA_FARES:
        values = []
        for i, a in enumerate(codes):
            for b in codes[i + 1:]:
                if best[(a, b)][1][code] != best[(b, a)][1][code]: notes.append(f'fare {name} {a}-{b} differs by direction')
                values.append(best[(a, b)][1][code])
        classes[name] = base64.b64encode(struct.pack(f'<{len(values)}H', *values)).decode()
    out = {'schema': 1, 'source': 'MOTC TDX; 國營臺灣鐵路股份有限公司', 'license': 'Open Government Data License 1.0', 'stations': stations, 'lines': lines,
           'transfers': transfers, 'thsrFares': {'stations': thsr, **hsr}, 'traFares': {'stations': ['TRA:' + c for c in codes], **classes}}
    args.out.write_text(json.dumps(out, ensure_ascii=False, separators=(',', ':')) + '\n', 'utf-8')
    print('stations', len(stations), 'lines', len(lines), 'tracks', sum(len(l['tracks']) for l in lines), 'bytes', args.out.stat().st_size)
    print('walks', [(t['from'], t['to'], t['seconds']) for t in transfers])
    for note in notes[:60]: print('note:', note)


if __name__ == '__main__': main()
