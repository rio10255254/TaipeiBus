#!/usr/bin/env python3
"""When Taipei's and New Taipei's buses leave their terminal, packed for the app.

Their own feeds name the first and last bus of most routes but not how often one comes. TDX has every departure, or the
headway by time of day, under the same route numbers. Input: one or more `Schedule.json.gz` of collect-city-bus.py, and
the cities' own GetRoute files of the same day.

  python3 -I ios/release/build-bus-schedules.py --out ios/TaipeiBus/BusMetadata/BusSchedules.gz \
      --routes <GetRoute.gz> <GetRoute.gz> --schedules <Schedule.json.gz> <Schedule.json.gz>

Per variant: [direction, [[days, departures, bands], ...]]. `days` is a bit for each weekday from Sunday; departures are
minutes of the day as 「360 5 6 6」 (the first, then the gaps); bands are [from, to, shortest gap, longest gap] in minutes.
A day no entry names has no service. `silent` lists the variants the cities name but TDX has no service for: the halves of
a route as its vehicles report them (「南京幹線去程半」, 「967甲線(車機)」), buses by appointment and those of the flower season.
"""
import argparse, collections, datetime, gzip, json
from pathlib import Path

DAYS = ['Sunday', 'Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday']


def minute(text):
    hours, minutes = map(int, text.split(':')[:2]); return hours * 60 + minutes


def runs(row, day):
    service = row.get('ServiceDay')
    return service is None or bool(service.get(day))


def pack(values): return ' '.join(map(str, [values[0]] + [b - a for a, b in zip(values, values[1:])])) if values else ''


def spell(times):
    """Departures on a day that also has headways: as bands too, an hour or so each, so both are read alike."""
    found, start = [], 0
    for index in range(1, len(times) + 1):
        if index == len(times) or times[index] - times[index - 1] > 120:
            part = times[start:index]; gaps = [b - a for a, b in zip(part, part[1:])]
            if gaps: found.append([part[0], part[-1] + 1, max(1, min(gaps)), max(gaps)])
            start = index
    return found


def day(row, name):
    times = sorted({minute(t['StopTimes'][0]['DepartureTime']) % 1440 for t in row.get('Timetables') or [] if runs(t, name) and t.get('StopTimes')})
    bands = sorted([minute(f['StartTime']), minute(f['EndTime']), f['MinHeadwayMins'], max(f['MinHeadwayMins'], f['MaxHeadwayMins'])]
                   for f in row.get('Frequencys') or [] if runs(f, name) and f['MinHeadwayMins'] > 0)
    bands = [b if b[1] > b[0] else [b[0], b[1] + 1440, b[2], b[3]] for b in bands]
    if times and bands: bands, times = sorted(bands + [b for b in spell(times) if not any(o[0] < b[1] and b[0] < o[1] for o in bands)]), []
    return pack(times), tuple(map(tuple, bands))


def main():
    parser = argparse.ArgumentParser(); parser.add_argument('--out', type=Path, required=True); 
    for name in ('--schedules', '--routes'): parser.add_argument(name, type=Path, nargs='+', required=True)
    args = parser.parse_args(); variants, kinds, updated = {}, collections.Counter(), []
    for path in args.schedules:
        for row in json.loads(gzip.decompress(path.read_bytes())):
            identity = row['SubRouteUID'][3:]; updated.append(row['UpdateTime'][:10])
            if not identity.isdigit() or row['Direction'] not in (0, 1): kinds['skipped'] += 1; continue
            days = collections.defaultdict(int)
            for index, name in enumerate(DAYS):
                value = day(row, name)
                if value != ('', ()): days[value] |= 1 << index
            if not days: kinds['empty'] += 1; continue
            assert identity not in variants, identity
            kinds['timetable' if any(times for times, _ in days) else 'headway'] += 1
            variants[identity] = [row['Direction'], [[mask, times, [list(b) for b in bands]] for (times, bands), mask in sorted(days.items(), key=lambda x: -x[1])]]
    named = {str(r['pathAttributeId']) for path in args.routes for r in json.loads(gzip.decompress(path.read_bytes()).decode('utf-8-sig'))['BusInfo']}
    silent = sorted(named - set(variants)); kinds['silent'] = len(silent); kinds['not named'] = len(set(variants) - named)
    document = {'schema': 1, 'updated': max(updated), 'source': 'MOTC TDX v2/Bus/Schedule', 'license': 'Open Government Data License 1.0', 'silent': silent, 'variants': dict(sorted(variants.items()))}
    raw = json.dumps(document, ensure_ascii=False, separators=(',', ':')).encode(); packed = gzip.compress(raw, 9, mtime=0)
    args.out.write_bytes(packed); print(len(variants), 'variants', dict(kinds), len(raw), 'bytes', len(packed), 'packed')


if __name__ == '__main__': main()
