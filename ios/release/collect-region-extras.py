"""What the cities outside Taipei publish beyond their bus network: bus fares, the YouBike stations of Taichung and
Kaohsiung, and Kaohsiung's boats. One call each of the TDX account's monthly quota, once per data update.

  python3 ios/release/collect-region-extras.py --out <directory>

`--watch Kaohsiung --hours 5` reads the city's arrivals instead and keeps only the next departure times each stop announces:
of the first stop every four minutes, or with `--every-stop` of all of them every ten, which also tells the minutes between
stops and is needed once. Only the fields used are asked for: a whole answer is 10.7 MB, all stops 1.8, the first ones 0.06,
and the account's few free points a month are the ones the phones' live arrivals live on. Kaohsiung publishes no timetable for most of its routes; the departures its own signs announce through
a day are the timetable. The answer is collected once and bundled: phones never ask TDX. Credentials never enter output.
"""
import argparse, collections, datetime, gzip, json, os, time, urllib.error, urllib.parse, urllib.request
from pathlib import Path

BASE = 'https://tdx.transportdata.tw'
CITIES = ['Taichung', 'Kaohsiung', 'Taoyuan', 'Keelung', 'Tainan', 'Hsinchu', 'HsinchuCounty', 'MiaoliCounty', 'ChanghuaCounty',
          'NantouCounty', 'YunlinCounty', 'ChiayiCounty', 'Chiayi', 'PingtungCounty', 'YilanCounty', 'HualienCounty', 'TaitungCounty']
CALLS = [('bike-' + city, f'v2/Bike/Station/City/{city}') for city in ('Taichung', 'Kaohsiung')] \
    + [('dock-' + city, f'v2/Bike/Availability/City/{city}') for city in ('Taichung', 'Kaohsiung')] \
    + [('arrivals-Kaohsiung', 'v2/Bus/EstimatedTimeOfArrival/City/Kaohsiung')] \
    + [('ship-' + name, 'v3/Ship/' + path) for name, path in (('route', 'Route'), ('port', 'Port'), ('schedule', 'GeneralSchedule/Domestic'), ('fare', 'ODFare/Domestic'))] \
    + [('fare-' + city, f'v2/Bus/RouteFare/City/{city}') for city in CITIES] + [('fare-InterCity', 'v2/Bus/RouteFare/InterCity')]
PACE = 12.5  # five calls a minute on the free plan
WIRE, DECODED = 80 * 1024 * 1024, 700 * 1024 * 1024


def read(url, headers=None, data=None):
    with urllib.request.urlopen(urllib.request.Request(url, data=data, headers=headers or {}), timeout=240) as response:
        wire = response.read(WIRE + 1)
    if len(wire) > WIRE: raise ValueError('Response size limit')
    raw = gzip.decompress(wire) if wire[:2] == b'\x1f\x8b' else wire
    if len(raw) > DECODED: raise ValueError('Decoded size limit')
    return raw


def authorize():
    payload = urllib.parse.urlencode({'grant_type': 'client_credentials', 'client_id': os.environ['TDX_CLIENT_ID'],
                                      'client_secret': os.environ['TDX_CLIENT_SECRET']}).encode()
    for attempt in range(3):
        try:
            token = json.loads(read(BASE + '/auth/realms/TDXConnect/protocol/openid-connect/token',
                                    {'Content-Type': 'application/x-www-form-urlencoded'}, payload))['access_token']
            return {'Authorization': 'Bearer ' + token, 'Accept-Encoding': 'gzip'}
        except urllib.error.HTTPError as error:
            # Only the two fields that say why; the answer to a refused sign-in holds no key.
            try: why = json.loads(error.read(4096)); why = {key: str(why.get(key, ''))[:200] for key in ('error', 'error_description')}
            except (ValueError, AttributeError): why = {}
            print('sign-in refused', error.code, why, flush=True)
            if attempt == 2: raise
        time.sleep(20)


def ask(path, headers, **only):
    query = urllib.parse.urlencode({'$' + key: value for key, value in only.items()} | {'$format': 'JSON'}, quote_via=urllib.parse.quote)
    return read(f'{BASE}/api/basic/{path}?{query}', headers)


def collect(out):
    headers, receipt = authorize(), {'source': 'MOTC TDX', 'license': 'Open Government Data License 1.0', 'feeds': {}}
    for index, (name, path) in enumerate(CALLS):
        if index: time.sleep(PACE)
        try:
            raw = ask(path, headers); value = json.loads(raw)
            rows = value if isinstance(value, list) else next((v for v in value.values() if isinstance(v, list)), [])
            receipt['feeds'][name] = {'bytes': len(raw), 'rows': len(rows)}
            (out / (name + '.json.gz')).write_bytes(gzip.compress(raw, mtime=0))
        except urllib.error.HTTPError as error: receipt['feeds'][name] = {'http': error.code}
        except (ValueError, OSError) as error: receipt['feeds'][name] = {'error': type(error).__name__ + ' ' + str(error)[:120]}
        print(name, receipt['feeds'][name], flush=True)
        (out / 'receipt.json').write_text(json.dumps(receipt, ensure_ascii=False, indent=2) + '\n', encoding='utf-8')


FIELDS = ('SubRouteUID', 'Direction', 'StopSequence', 'NextBusTime')


def watch(city, hours, out, every_stop=False):
    """Per route, direction and stop: every departure time announced, and how often it was."""
    seen, reads, failed = collections.Counter(), [], 0
    pace, only = (600, {}) if every_stop else (240, {'filter': 'StopSequence eq 1'})
    end = time.monotonic() + hours * 3600; headers, authorized = authorize(), time.monotonic()
    while True:
        began = time.monotonic()
        try:
            if began - authorized > 6 * 3600: headers, authorized = authorize(), began
            raw = ask(f'v2/Bus/EstimatedTimeOfArrival/City/{city}', headers, select=','.join(FIELDS), **only); rows = json.loads(raw)
            for row in rows:
                if row.get('NextBusTime'):
                    seen['|'.join(str(row.get(key, '')) for key in FIELDS)] += 1
            reads.append({'at': datetime.datetime.now(datetime.timezone.utc).isoformat(timespec='seconds'), 'rows': len(rows), 'bytes': len(raw)})
        except (urllib.error.HTTPError, ValueError, OSError) as error:
            failed += 1; print('missed', type(error).__name__, flush=True)
            if failed > 12: raise SystemExit('Too many missed reads')
        with gzip.open(out / f'watch-{city}.json.gz', 'wt', encoding='utf-8') as file:
            json.dump({'city': city, 'reads': reads, 'seen': seen}, file, ensure_ascii=False, separators=(',', ':'))
        print(len(reads), 'reads', len(seen), 'departures announced', sum(read['bytes'] for read in reads), 'bytes', flush=True)
        if began + pace > end: break
        time.sleep(max(0, began + pace - time.monotonic()))


def main():
    parser = argparse.ArgumentParser(); parser.add_argument('--out', type=Path, required=True)
    parser.add_argument('--watch', choices=['', *CITIES], default=''); parser.add_argument('--hours', type=float, default=5)
    parser.add_argument('--every-stop', action='store_true')
    args = parser.parse_args(); args.out.mkdir(parents=True, exist_ok=True)
    if not 0 < args.hours <= 5.5: raise SystemExit('--hours is up to 5.5')
    watch(args.watch, args.hours, args.out, args.every_stop) if args.watch else collect(args.out)


if __name__ == '__main__': main()
