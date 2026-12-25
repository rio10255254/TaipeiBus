"""One bounded snapshot of a city's published bus network from MOTC TDX: routes, stops in order, shapes, schedules and
running times (6 calls of the account's monthly quota, once per data update; one for Taipei and New Taipei). Never asks for live positions or
arrivals. Credentials never enter output.

  python3 ios/release/collect-city-bus.py --city Taichung --out <directory>
"""
import argparse, datetime, gzip, json, os, time, urllib.error, urllib.parse, urllib.request
from pathlib import Path

BASE = 'https://tdx.transportdata.tw'
NAMES = ['Route', 'StopOfRoute', 'Shape', 'Schedule', 'Operator', 'S2STravelTime']
LIMIT = 200 * 1024 * 1024

def read(url, headers=None, data=None):
    with urllib.request.urlopen(urllib.request.Request(url, data=data, headers=headers or {}), timeout=180) as response:
        wire = response.read(60 * 1024 * 1024 + 1)
        if len(wire) > 60 * 1024 * 1024: raise ValueError('Response size limit')
        return len(wire), gzip.decompress(wire) if wire[:2] == b'\x1f\x8b' else wire

def main():
    parser = argparse.ArgumentParser(); parser.add_argument('--out', type=Path, required=True)
    parser.add_argument('--city', choices=['Taichung', 'Kaohsiung', 'Taoyuan', 'Keelung', 'Taipei', 'NewTaipei'], required=True)
    args = parser.parse_args(); args.out.mkdir(parents=True, exist_ok=True)
    payload = urllib.parse.urlencode({'grant_type': 'client_credentials', 'client_id': os.environ['TDX_CLIENT_ID'],
                                      'client_secret': os.environ['TDX_CLIENT_SECRET']}).encode()
    token = json.loads(read(BASE + '/auth/realms/TDXConnect/protocol/openid-connect/token',
                            {'Content-Type': 'application/x-www-form-urlencoded'}, payload)[1])['access_token']
    del payload
    headers = {'Authorization': 'Bearer ' + token, 'Accept-Encoding': 'gzip'}
    receipt = {'schema': 1, 'city': args.city, 'collectedAt': datetime.datetime.now(datetime.timezone.utc).isoformat(timespec='seconds'),
               'source': 'MOTC TDX v2/Bus', 'license': 'Open Government Data License 1.0', 'feeds': {}}
    total = 0
    # Taipei and New Taipei publish everything but how often most buses run, which TDX has: one call each.
    names = ['Schedule'] if args.city in ('Taipei', 'NewTaipei') else NAMES
    for index, name in enumerate(names):
        if index: time.sleep(12.5)  # five calls a minute on the free plan
        try:
            wire, raw = read(f'{BASE}/api/basic/v2/Bus/{name}/City/{args.city}?%24format=JSON', headers)
            rows = json.loads(raw); total += len(raw)
            receipt['feeds'][name] = {'wire': wire, 'decoded': len(raw), 'rows': len(rows)}
            (args.out / f'{name}.json.gz').write_bytes(gzip.compress(raw, mtime=0))
        except urllib.error.HTTPError as error:
            receipt['feeds'][name] = {'http': error.code}
        print(name, receipt['feeds'][name], flush=True)
        (args.out / 'receipt.json').write_text(json.dumps(receipt, ensure_ascii=False, indent=2) + '\n', encoding='utf-8')
        if total > LIMIT: raise ValueError('Collection budget exceeded')
    if any('rows' not in receipt['feeds'][name] for name in names[:4]): raise SystemExit('A required feed is missing')

if __name__ == '__main__': main()
