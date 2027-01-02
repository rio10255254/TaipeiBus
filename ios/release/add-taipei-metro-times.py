"""Every departure of every station of Taipei Metro's red, green, blue and orange lines, into MetroNetwork.json.

The operator publishes them as open data (data.taipei, 「臺北捷運站別時刻表資料服務」, one Big5 table for each line and kind of
day; the Government Open Data License). The brown line runs without a timetable, and the yellow line's operator publishes
none: they keep their headways.

A train is listed under the pattern whose stations it serves: one from Beitou to the end of the red line is a full-length
train that starts late. Those that turn back where no published pattern ends (all the way from the red line's first station
to Beitou, and to Kunyang on the blue line) get a pattern of their own, cut from the whole line's.

  python3 -I ios/release/add-taipei-metro-times.py --tables <directory of the tables> [--network ios/TaipeiBus/MetroNetwork.json]
"""
import argparse, collections, csv, json, math, re
from pathlib import Path

PREFIX = 'metro:TRTC:'
# As in ServiceDays: Monday to Sunday, then the national holidays.
WEEKDAYS = (1, 2, 3, 4, 5, 6, 0)


# Services the network has no pattern for: the pattern they are cut from, and between which stations.
SHORT = {'R-4': ('R-1', '0', 'R01', 'R22'), 'BL-3': ('BL-2', '0', 'BL05', 'BL21')}


def metres(a, b):
    """As Coordinate.distance has it."""
    x = math.radians(b['longitude'] - a['longitude']) * math.cos(math.radians((a['latitude'] + b['latitude']) / 2))
    return math.hypot(x, math.radians(b['latitude'] - a['latitude'])) * 6371000


def cut(whole, name, first, last):
    a, b = whole['stationIDs'].index(PREFIX + first), whole['stationIDs'].index(PREFIX + last)
    path = whole['coordinates']
    near = lambda place: min(range(len(path)), key=lambda i: metres(path[i], place))
    start, end = near(whole['stationCoordinates'][a]), near(whole['stationCoordinates'][b])
    if a or start: raise SystemExit(f'{name} does not begin where {whole["id"]} does')
    return {**whole, 'id': PREFIX + name, 'stationIDs': whole['stationIDs'][:b + 1], 'stationCoordinates': whole['stationCoordinates'][:b + 1],
            'coordinates': path[:end + 1], 'seconds': whole['seconds'][:b], 'dwellSeconds': whole['dwellSeconds'][:b] + [0],
            # How often they run is in their timetable alone.
            'headwaySeconds': 0, 'periods': [], 'stationWindows': []}


def pack(times):
    return ' '.join(str(b - a) for a, b in zip([0] + times, times))


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--tables', type=Path, required=True)
    parser.add_argument('--network', type=Path, default=Path(__file__).parent.parent / 'TaipeiBus/MetroNetwork.json')
    parser.add_argument('--levels', type=Path, default=Path(__file__).parent.parent / 'TaipeiBus/MetroLevels.json')
    args = parser.parse_args()
    network = json.loads(args.network.read_text('utf-8'))
    levels = json.loads(args.levels.read_text('utf-8'))
    every = [p for p in network['patterns'] if p['id'].removeprefix(PREFIX) not in SHORT]
    for name, (whole, direction, first, last) in SHORT.items():
        source = next(p for p in every if p['id'] == PREFIX + whole and p['direction'] == direction)
        own = cut(source, name, first, last)
        # Before the line's other short workings: a train seen on its way to Beitou stays one train past Daan.
        every.insert(next(i for i, p in enumerate(every) if p['id'].startswith(PREFIX + name.split('-')[0] + '-2')), own)
        length = sum(metres(a, b) for a, b in zip(own['coordinates'], own['coordinates'][1:]))
        heights = levels['profiles'][f"{source['id']}|{direction}"]
        levels['profiles'][f"{own['id']}|{direction}"] = [h for h in heights if h[0] < length] + [next(([round(length, 1), h[1]] for h in heights if h[0] >= length), [round(length, 1), heights[-1][1]])]
    network['patterns'] = every
    patterns = [p for p in every if p['id'].startswith(PREFIX)]
    listed = collections.defaultdict(lambda: collections.defaultdict(set)); left = collections.Counter()
    for file in sorted(args.tables.glob('*.csv')):
        for row in csv.DictReader(file.read_text('cp950', 'replace').splitlines()):
            if not row['StationID']: continue
            service = [int(x) for x in re.findall(r'\b[01]\b', row['ServiceDays'])]; time = re.search(r'(\d\d):(\d\d)', row['DepartureTimes'])
            if len(service) != 8 or not time: raise SystemExit(f'{file.name}: {row}')
            station, last = PREFIX + row['StationID'], PREFIX + row['DestinationStaionID']
            line, minute = PREFIX + row['RouteID'].split('-')[0], int(time[1]) * 60 + int(time[2])
            if minute < 240: minute += 1440
            # The Xiaobitan shuttle's directions are the other way round in these tables: where it goes says which it is.
            own = [p for p in patterns if p['lineID'] == line and (p['direction'] == row['Direction'] or row['RouteID'] == 'G-3') and p['stationIDs'][-1] == last and station in p['stationIDs'][:-1]]
            # What leaves a pattern's last station goes to the siding.
            if not own: left[(row['RouteID'], row['Direction'], row['DestinationStaionID'])] += 1; continue
            # The published service where it goes that far, else the one that does.
            # A train to Beitou from Daan on is one of both services that end there: the same departure, counted once.
            days = (tuple(d for d, runs in zip(WEEKDAYS, service) if runs), bool(service[7]))
            for p in own: listed[(p['id'], p['lineID'], p['direction'], station)][days].add(minute)
    fresh = []
    for (pattern, line, direction, station), days in sorted(listed.items()):
        fresh.append({'stationID': station, 'lineID': line, 'direction': direction, 'patternID': pattern,
                      'days': [{'weekdays': list(k[0]), 'holiday': k[1], 'departures': pack(sorted(v))} for k, v in sorted(days.items())]})
    # A line that has some has all: a station without would seem closed.
    lines = {t['lineID'] for t in fresh}; have = {(t['patternID'], t['direction'], t['stationID']) for t in fresh}
    for p in patterns:
        if p['lineID'] in lines:
            gone = [s for s in p['stationIDs'][:-1] if (p['id'], p['direction'], s) not in have]
            if gone: print('no departures:', p['id'], p['direction'], gone)
    def clock(minute): return f'{minute // 60 % 24:02d}:{minute % 60:02d}'
    for p in patterns:
        if p['id'].removeprefix(PREFIX) not in SHORT: continue
        for station in p['stationIDs'][:-1]:
            times = [t for d in listed[(p['id'], p['lineID'], p['direction'], station)].values() for t in d]
            p['stationWindows'].append({'stationID': station, 'first': clock(min(times)), 'last': clock(max(times))})
        p['firstDeparture'], p['lastDeparture'] = p['stationWindows'][0]['first'], p['stationWindows'][0]['last']
    network['timetables'] = [t for t in network['timetables'] if t['lineID'] not in lines] + fresh
    args.network.write_text(json.dumps(network, ensure_ascii=False, separators=(',', ':')), 'utf-8')
    args.levels.write_text(json.dumps(levels, ensure_ascii=False, separators=(',', ':')), 'utf-8')
    print({'stations': len(fresh), 'departures': sum(len(d['departures'].split()) for t in fresh for d in t['days']), 'left out': dict(left)}, args.network.stat().st_size, 'bytes')


main()
