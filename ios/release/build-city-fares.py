"""What a ride costs on the buses outside Taipei, per city, from the fares in TDX (collect-region-extras.py).

  python3 -I ios/release/build-city-fares.py --extras <directory> --metadata ios/TaipeiBus/BusMetadata

Writes GetFare.gz beside each city's network: `{"routes": {"KHH100": {"0": {"rows": ["2:15 9:30"], "at": [0, 0, 1]}}}}`. For the
stop boarded at (by its place in the direction), the full fare to every later one: 15 to the stops with sequence 2 to 8 and 30
from the 9th; 0 where it is not known and -15 where it is at least 15. A direction with one price throughout is only that number.
TDX lists some pairs of stops only. A ride never costs less than a part of it nor more than one that contains it, so a pair in
between two equal prices has that price too; of any other only the least it can be is kept. Kaohsiung and Taoyuan have
one lowest fare for the whole city.
"""
import argparse, collections, gzip, json, re
from pathlib import Path

CITIES = {'khh': 'Kaohsiung', 'tyn': 'Taoyuan', 'pif': 'PingtungCounty', 'ila': 'YilanCounty', 'hsq': 'HsinchuCounty', 'cyq': 'ChiayiCounty', 'yun': 'YunlinCounty',
          'hsz': 'Hsinchu', 'ttt': 'TaitungCounty', 'nan': 'NantouCounty', 'cha': 'ChanghuaCounty', 'cyi': 'Chiayi', 'hua': 'HualienCounty', 'mia': 'MiaoliCounty',
          **{'thb' + part: 'InterCity' for part in 'acehksx'}}

FLOORS = {'khh': 15, 'tyn': 18}


def full(fares):
    """The full fare with a card where it differs from cash, at the ordinary price, not a promotion."""
    best = None
    for fare in fares:
        name = fare.get('FareName', '')
        if fare['FareClass'] != 1 or not fare.get('Price') or '優惠' in name: continue
        rank = 0 if '電子' in name or '刷卡' in name or fare['TicketType'] == 3 else 2 if '現金' in name else 1
        if best is None or (rank, -fare['Price']) < best: best = (rank, -fare['Price'])
    return -best[1] if best else None


def direction(stops, pairs, floor):
    """`pairs`: {(from, to): price} by position in `stops`."""
    if not pairs: return None, 0, 0
    n = len(stops); low = [[floor] * n for _ in range(n)]; high = [[10 ** 6] * n for _ in range(n)]
    for (a, b), price in pairs.items(): low[a][b] = max(low[a][b], price); high[a][b] = min(high[a][b], price)
    for span in range(1, n):
        for a in range(n - span):
            b = a + span
            if span > 1: low[a][b] = max(low[a][b], low[a + 1][b], low[a][b - 1])
    for span in range(n - 2, 0, -1):
        for a in range(n - span):
            b = a + span
            if a: high[a][b] = min(high[a][b], high[a - 1][b])
            if b + 1 < n: high[a][b] = min(high[a][b], high[a][b + 1])
    # Prices that contradict one another (a loop, a stop listed twice) leave their pair unknown.
    known = [[low[a][b] if low[a][b] == high[a][b] else pairs.get((a, b), -low[a][b] if low[a][b] < high[a][b] else 0) for b in range(n)] for a in range(n)]
    values = {known[a][b] for a in range(n) for b in range(a + 1, n)}
    if values == {0}: return None, 0, 0
    total = n * (n - 1) // 2; filled = sum(1 for a in range(n) for b in range(a + 1, n) if known[a][b] > 0)
    if len(values) == 1: return values.pop(), filled, total
    rows, at = [], []
    for a in range(n - 1):
        steps, last = [], None
        for b in range(a + 1, n):
            if known[a][b] != last: last = known[a][b]; steps.append(f'{stops[b][0]}:{last}')
        text = ' '.join(steps)
        if text not in rows: rows.append(text)
        at.append(rows.index(text))
    return {'rows': rows, 'at': at}, filled, total


def main():
    parser = argparse.ArgumentParser(); parser.add_argument('--extras', type=Path, required=True); parser.add_argument('--metadata', type=Path, required=True)
    args = parser.parse_args(); tables = {}
    for city, name in CITIES.items():
        if name not in tables: tables[name] = json.loads(gzip.decompress((args.extras / f'fare-{name}.json.gz').read_bytes()))
        read = lambda feed: json.loads(gzip.decompress((args.metadata / city / (feed + '.gz')).read_bytes()))['BusInfo']
        prefix = city.upper() if city.startswith('thb') else re.match('[A-Z]+', read('GetRoute')[0]['Id'])[0]
        stops = collections.defaultdict(list)
        for stop in read('GetStop'): stops[stop['routeId'], int(stop['goBack'])].append((int(stop['seqNo']), stop['nameZh']))
        found = collections.defaultdict(list); free = set()
        for row in tables[name]:
            for key in {prefix + row['SubRouteID'], prefix + row['RouteID']}:
                found[key].append(row)
                if row.get('IsFreeBus'): free.add(key)
        routes, filled, total, updated = {}, 0, 0, ''
        for (route, way), places in sorted(stops.items()):
            if route not in found: continue
            if route in free: routes.setdefault(route, {})[str(way)] = 'free'; continue
            places.sort(); where = collections.defaultdict(list); pairs = {}
            for index, (_, stop) in enumerate(places): where[stop].append(index)
            exact = [row for row in found[route] if prefix + row['SubRouteID'] == route] or found[route]
            for row in exact:
                updated = max(updated, row.get('UpdateTime', ''))
                for fare in (row.get('ODFares') or []) + (row.get('StageFares') or []):
                    if fare['Direction'] != way: continue
                    a, b = fare.get('OriginStop') or fare['OriginStage'], fare.get('DestinationStop') or fare['DestinationStage']
                    price = full(fare['Fares']); ways = [(i, j) for i in where.get(a['StopName'], []) for j in where.get(b['StopName'], []) if i < j]
                    if price and len(ways) == 1: pairs.setdefault(ways[0], price)
            value, known, all_ = direction(places, pairs, FLOORS.get(city, 0)); total += all_; filled += known
            if value: routes.setdefault(route, {})[str(way)] = value
        text = json.dumps({'source': 'MOTC TDX v2/Bus/RouteFare', 'updated': updated[:10], 'routes': routes}, ensure_ascii=False, separators=(',', ':')).encode()
        packed = gzip.compress(text, mtime=0); (args.metadata / city / 'GetFare.gz').write_bytes(packed)
        print(city, 'routes', len(routes), 'of', len({route for route, _ in stops}), 'known', f'{filled / max(1, total):.0%}', 'of pairs,', len(packed), 'bytes', flush=True)


if __name__ == '__main__': main()
