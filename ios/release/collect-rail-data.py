"""Bounded official snapshot for the rail design: THSR, TRA, Kaohsiung and Taichung metro, and how large
those two cities' live bus feeds are
(--part live, worth running only while buses are). Uses about 60 calls of the account's monthly quota. Credentials never enter output."""
import argparse, datetime, gzip, json, os, time, urllib.error, urllib.parse, urllib.request
from pathlib import Path

BASE = 'https://tdx.transportdata.tw'
LIMIT = 100 * 1024 * 1024
METRO = ['Line', 'Route', 'Station', 'StationOfRoute', 'StationExit', 'LineTransfer', 'Shape', 'S2STravelTime',
         'Frequency', 'FirstLastTimetable', 'StationTimeTable', 'ODFare', 'LiveBoard']
MISSING = {('KLRT', 'StationExit'), ('KLRT', 'LineTransfer'), ('KLRT', 'Frequency'),
           ('TMRT', 'LineTransfer'), ('TMRT', 'StationTimeTable'), ('TMRT', 'LiveBoard')}

def requests_for(day):
    top = '&$top=40'
    yield from ((f'THSR/{n}', f'v2/Rail/THSR/{n}', '') for n in
                ['Station', 'StationExit', 'StationOfLine', 'ODFare', 'Shape', 'GeneralTimetable', 'AlertInfo'])
    yield 'THSR/Dates', 'v2/Rail/THSR/DailyTimetable/TrainDates', ''
    yield 'THSR/Daily', f'v2/Rail/THSR/DailyTimetable/TrainDate/{day}', ''
    yield 'THSR/FreeSeating', f'v2/Rail/THSR/DailyFreeSeatingCar/TrainDate/{day}', ''
    yield from ((f'TRA/{n}', f'v2/Rail/TRA/{n}', '') for n in ['Station', 'Line', 'StationOfLine', 'TrainType', 'Shape', 'LiveTrainDelay'])
    yield 'TRA/FareFromTaipei', 'v2/Rail/TRA/ODFare', "&$filter=OriginStationID eq '1000'"
    for operator in ['KRTC', 'KLRT', 'TMRT']:
        yield from ((f'{operator}/{n}', f'v2/Rail/Metro/{n}/{operator}', '') for n in METRO if (operator, n) not in MISSING)
    yield 'KLRT/LivePosition', 'v2/Rail/Metro/LivePosition/KLRT', ''
    for city in ['Kaohsiung', 'Taichung']:
        yield f'Bus/{city}/Arrivals', f'v2/Bus/EstimatedTimeOfArrival/City/{city}', ''
        yield f'Bus/{city}/Positions', f'v2/Bus/RealTimeByFrequency/City/{city}', ''
        yield f'Bus/{city}/ScheduleSample', f'v2/Bus/Schedule/City/{city}', top

LIVE = ['THSR/AlertInfo', 'TRA/LiveTrainDelay', 'KRTC/LiveBoard', 'KLRT/LiveBoard', 'KLRT/LivePosition',
        'Bus/Kaohsiung/Arrivals', 'Bus/Kaohsiung/Positions', 'Bus/Taichung/Arrivals', 'Bus/Taichung/Positions']

def read(url, headers=None, data=None):
    with urllib.request.urlopen(urllib.request.Request(url, data=data, headers=headers or {}), timeout=60) as response:
        wire = response.read(40 * 1024 * 1024 + 1)
        if len(wire) > 40 * 1024 * 1024: raise ValueError('Response size limit')
        return len(wire), gzip.decompress(wire) if wire[:2] == b'\x1f\x8b' else wire

def main():
    parser = argparse.ArgumentParser(); parser.add_argument('--out', type=Path, required=True)
    parser.add_argument('--part', choices=['static', 'live'], required=True)
    args = parser.parse_args(); args.out.mkdir(parents=True, exist_ok=True)
    cid, secret = os.environ['TDX_CLIENT_ID'], os.environ['TDX_CLIENT_SECRET']
    payload = urllib.parse.urlencode({'grant_type': 'client_credentials', 'client_id': cid, 'client_secret': secret}).encode()
    token = json.loads(read(BASE + '/auth/realms/TDXConnect/protocol/openid-connect/token',
                            {'Content-Type': 'application/x-www-form-urlencoded'}, payload)[1])['access_token']
    del cid, secret, payload
    headers = {'Authorization': 'Bearer ' + token, 'Accept-Encoding': 'gzip'}
    taipei = datetime.timezone(datetime.timedelta(hours=8))
    day = (datetime.datetime.now(taipei) + datetime.timedelta(days=1)).strftime('%Y-%m-%d')
    report = {'schema': 1, 'generatedAt': datetime.datetime.now(datetime.timezone.utc).isoformat(), 'serviceDay': day,
              'source': 'MOTC TDX', 'license': 'Open Government Data License 1.0', 'sizes': {}, 'data': {}}
    decoded = 0
    for index, (name, path, query) in enumerate(r for r in requests_for(day) if (r[0] in LIVE) == (args.part == 'live')):
        if index: time.sleep(12.2)  # five calls a minute on the free plan
        url = f'{BASE}/api/basic/{path}?$format=JSON' + urllib.parse.quote(query, safe="&$=")
        try:
            wire, raw = read(url, headers)
            decoded += len(raw); report['data'][name] = json.loads(raw)
            report['sizes'][name] = {'wire': wire, 'decoded': len(raw), 'at': datetime.datetime.now(taipei).isoformat(timespec='seconds')}
            print(name, wire, len(raw), flush=True)
        except urllib.error.HTTPError as error:
            report['sizes'][name] = {'http': error.code}
            print(name, 'unavailable', error.code, flush=True)
        (args.out / 'rail-raw.json.gz').write_bytes(gzip.compress(json.dumps(report, ensure_ascii=False, separators=(',', ':')).encode()))
        if decoded > LIMIT: raise ValueError('Collection budget exceeded')

if __name__ == '__main__': main()
