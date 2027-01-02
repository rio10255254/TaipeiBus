#!/usr/bin/env python3
"""The coming days' TRA and high-speed timetables, one compact file a day, for phones to download.

TRA's own open-data site publishes every day about two months ahead without a key. The high-speed days come
from TDX, one call each, at the free plan's five calls a minute. A day is written only when both are complete
(rail_timetable.problems); otherwise phones keep the copy published before."""
import argparse, datetime, gzip, hashlib, json, os, re, sys, time, urllib.parse, urllib.request
from pathlib import Path
import rail_timetable as rail

TRA = 'https://ods.railway.gov.tw'
LIST = TRA + '/tra-ods-web/ods/download/dataResource/railway_schedule/JSON/list'
TDX = 'https://tdx.transportdata.tw'


def read(url, headers=None, data=None, tries=3):
    for attempt in range(tries):
        try:
            with urllib.request.urlopen(urllib.request.Request(url, data=data, headers=headers or {}), timeout=90) as response:
                body = response.read(20 * 1024 * 1024 + 1)
            if len(body) > 20 * 1024 * 1024: raise ValueError('response over the size limit')
            return gzip.decompress(body) if body[:2] == b'\x1f\x8b' else body
        except ValueError: raise
        except Exception as error:
            if attempt == tries - 1: raise
            print('retry', type(error).__name__, flush=True); time.sleep(20)


def main():
    parser = argparse.ArgumentParser(); parser.add_argument('--days', type=int, default=14); parser.add_argument('--out', type=Path, required=True)
    args = parser.parse_args()
    if not 1 <= args.days <= 28: raise SystemExit('--days is 1 to 28')
    args.out.mkdir(parents=True, exist_ok=True)
    links = dict((name, path) for path, name in re.findall(r'href="(/tra-ods-web/ods/download/dataResource/[\w/]+)">(\d{8})\.json<', read(LIST).decode('utf-8', 'replace')))
    payload = urllib.parse.urlencode({'grant_type': 'client_credentials', 'client_id': os.environ['TDX_CLIENT_ID'], 'client_secret': os.environ['TDX_CLIENT_SECRET']}).encode()
    token = json.loads(read(TDX + '/auth/realms/TDXConnect/protocol/openid-connect/token', {'Content-Type': 'application/x-www-form-urlencoded'}, payload))['access_token']
    headers = {'Authorization': 'Bearer ' + token, 'Accept-Encoding': 'gzip'}
    taipei = datetime.timezone(datetime.timedelta(hours=8)); today = datetime.datetime.now(taipei).date()
    generated = datetime.datetime.now(taipei).isoformat(timespec='seconds'); done, missing = {}, []
    for offset in range(args.days):
        day = (today + datetime.timedelta(days=offset)).isoformat(); began = time.monotonic()
        try:
            tra = json.loads(read(TRA + links[day.replace('-', '')]).decode('utf-8-sig'))
            thsr = json.loads(read(f'{TDX}/api/basic/v2/Rail/THSR/DailyTimetable/TrainDate/{day}?$format=JSON', headers))
            document = rail.build(day, tra, thsr, generated); wrong = rail.problems(document)
            if wrong: raise ValueError('; '.join(wrong))
        except Exception as error:
            missing.append(day); print(day, 'left out:', type(error).__name__, str(error)[:300], flush=True)
        else:
            body = gzip.compress(json.dumps(document, ensure_ascii=False, separators=(',', ':')).encode(), 9, mtime=0)
            (args.out / f'rail-{day}.json.gz').write_bytes(body); done[day] = {'bytes': len(body), 'trains': len(document['trains']), 'sha256': hashlib.sha256(body).hexdigest()}
            print(day, len(document['trains']), 'trains', len(body), 'bytes', flush=True)
        if offset + 1 < args.days: time.sleep(max(0, 12.5 - (time.monotonic() - began)))
    (args.out / 'rail-manifest.json').write_text(json.dumps({'schema': 1, 'generatedAt': generated, 'days': done, 'missing': missing}, ensure_ascii=False) + '\n', 'utf-8')
    # Later days may simply not be out yet; the next three must be.
    urgent = [(today + datetime.timedelta(days=n)).isoformat() for n in range(min(3, args.days))]
    if any(day in missing for day in urgent): print('::error::the coming days are missing: ' + ', '.join(d for d in urgent if d in missing)); sys.exit(1)


if __name__ == '__main__': main()
