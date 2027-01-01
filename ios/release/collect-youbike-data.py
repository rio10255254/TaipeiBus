"""Bundled YouBike 2.0 station list for the cities whose live counts need no key (Taipei, New Taipei, Taoyuan, Taichung, Kaohsiung).

Each city's public immediate feed carries both the static station record (name, address,
coordinate, dock count) and the live counts. Only the static half is bundled; the app reads
the live half at runtime. No credentials and no live counts are written. The feeds are the
bike sources in Regions/regions.json; New Taipei's names its fields differently and Taoyuan's
wraps its rows in `retVal`.

Python 3.13 refuses New Taipei's certificate chain (its CA certificates carry no key identifier,
which phones and curl do not require). Save each feed with curl and pass the copies with --input.

Taichung's and Kaohsiung's files answer in Taiwan only, so their stations come from TDX, which publishes the same list
(collect-region-extras.py): `--tdx <directory>` adds them to the list already in --out, leaving its other stations as they are.
"""
import argparse, datetime, gzip, hashlib, json, re, urllib.request
from pathlib import Path

import service_area

LIMIT = 12 * 1024 * 1024


def read(url):
    with urllib.request.urlopen(url, timeout=45) as response:
        raw = response.read(LIMIT + 1)
    if len(raw) > LIMIT: raise ValueError('YouBike feed size limit')
    return raw


def name(value):
    text = str(value or '').strip()
    for prefix in ('YouBike2.0_', 'YouBike2.0 ', 'YouBike1.0_'):
        if text.startswith(prefix): text = text[len(prefix):]
    return text.strip()


# Slips in the English the operators publish. Only English words: a place's own spelling is theirs.
MISSPELT = {
    'Stataion': 'Station', 'Vilage': 'Village', 'Cente': 'Center', 'Squar': 'Square', 'Schoo': 'School', 'chool': 'School', 'Offic': 'Office',
    'Elementarty': 'Elementary', 'Technotogy': 'Technology', 'Koahsiung': 'Kaohsiung', 'oppisite': 'opposite', 'Norheast': 'Northeast', 'Northwast': 'Northwest',
    'Collage': 'College', 'intersecion': 'intersection', 'ntersection': ' Intersection',
    **dict.fromkeys(('Intersction', 'Imtersection', 'Intersecrtion', 'Intersectio', 'Interstction', 'Intersecton', 'Intersetion', 'Intersecion', 'Intersecrion'), 'Intersection'),
}


def english(value):
    """An English name or address with half-width punctuation and its plain slips put right."""
    text = re.sub('[A-Za-z]+', lambda word: MISSPELT.get(word[0], word[0]), name(value))
    return re.sub(r' +', ' ', re.sub(r' *，[ \u3000]*', ', ', text).replace('（', ' (').replace('）', ')')).strip().strip(',')


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--out', type=Path, required=True, help='BikeNetwork.json to write')
    parser.add_argument('--provenance', type=Path)
    parser.add_argument('--input', type=Path, action='append', default=[],
                        help='A saved copy of each feed, in the order of Regions/regions.json, instead of the network')
    parser.add_argument('--tdx', type=Path, help='A directory of collect-region-extras.py: adds the cities in TDX to --out')
    args = parser.parse_args()
    if args.tdx: return add_tdx(args)
    feeds = [feed for feed in service_area.sources('bike') if feed['id'] not in TDX]
    if args.input and len(args.input) != len(feeds): raise ValueError('One saved copy per YouBike feed')
    stations, skipped, records = {}, 0, []
    for index, feed in enumerate(feeds):
        raw = args.input[index].read_bytes() if args.input else read(feed['feed'])
        rows = json.loads(raw)
        if isinstance(rows, dict): rows = rows.get('retVal')
        if not isinstance(rows, list) or not rows: raise ValueError('YouBike feed shape: ' + feed['id'])
        before = len(stations)
        skipped += collect(rows, stations)
        if len(stations) - before < 500: raise ValueError('YouBike station count too low: %s %d' % (feed['id'], len(stations) - before))
        records.append({'source': feed['feed'], 'sha256': hashlib.sha256(raw).hexdigest(), 'stations': len(stations) - before})
    network = {
        'schema': 1,
        'generatedAt': datetime.datetime.now(datetime.timezone.utc).replace(microsecond=0).isoformat().replace('+00:00', 'Z'),
        'source': 'Taipei City, New Taipei City and Taoyuan City YouBike 2.0 open data',
        'license': 'Open Government Data License 1.0',
        'stations': [stations[key] for key in sorted(stations)],
    }
    # One compact line, like the bundled metro network: generated data, not hand edited.
    text = json.dumps(network, ensure_ascii=False, separators=(',', ':'))
    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.write_text(text, encoding='utf-8')
    print('stations', len(stations), 'skipped', skipped, 'bytes', len(text.encode()))
    if args.provenance:
        args.provenance.write_text(json.dumps({
            'schema': 1,
            'collectedAt': network['generatedAt'],
            'feeds': records,
            'license': network['license'],
            'outputSha256': hashlib.sha256(text.encode()).hexdigest(),
            'stations': len(stations),
            'skipped': skipped,
            'note': 'Static fields only; live bike and dock counts are never bundled.',
        }, ensure_ascii=False, indent=2) + '\n', encoding='utf-8')


TDX = {'bike-txg': 'Taichung', 'bike-khh': 'Kaohsiung'}


def add_tdx(args):
    network, record = json.loads(args.out.read_text(encoding='utf-8')), json.loads(args.provenance.read_text(encoding='utf-8'))
    stations, skipped = {}, 0
    for source, city in TDX.items():
        raw = gzip.decompress((args.tdx / f'bike-{city}.json.gz').read_bytes()); before = len(stations)
        rows = []
        for row in json.loads(raw):
            address = str(row['StationAddress'].get('Zh_tw') or '').strip()
            district = re.match(r'(?:臺中市|台中市|高雄市)?(\w{1,3}區)', address)
            rows.append({'sno': row['StationID'], 'sna': row['StationName'].get('Zh_tw'), 'snaen': row['StationName'].get('En'), 'ar': address,
                         'aren': row['StationAddress'].get('En'), 'sarea': district and district[1], 'lat': row['StationPosition']['PositionLat'],
                         'lng': row['StationPosition']['PositionLon'], 'tot': row['BikesCapacity']})
        skipped += collect(rows, stations)
        if len(stations) - before < 500: raise ValueError('YouBike station count too low: ' + city)
        record['feeds'] = [feed for feed in record['feeds'] if not feed['source'].endswith('/' + city)] + [
            {'source': 'https://tdx.transportdata.tw/api/basic/v2/Bike/Station/City/' + city, 'sha256': hashlib.sha256(raw).hexdigest(), 'stations': len(stations) - before}]
    network['stations'] = sorted([s for s in network['stations'] if s['id'] not in stations] + list(stations.values()), key=lambda s: s['id'])
    network['source'] = 'Taipei, New Taipei, Taoyuan, Taichung and Kaohsiung YouBike 2.0 open data'
    text = json.dumps(network, ensure_ascii=False, separators=(',', ':')); args.out.write_text(text, encoding='utf-8')
    record.update(collectedAt=datetime.datetime.now(datetime.timezone.utc).replace(microsecond=0).isoformat().replace('+00:00', 'Z'),
                  outputSha256=hashlib.sha256(text.encode()).hexdigest(), stations=len(network['stations']), skipped=record['skipped'] + skipped)
    args.provenance.write_text(json.dumps(record, ensure_ascii=False, indent=2) + '\n', encoding='utf-8')
    print('stations', len(network['stations']), 'skipped', skipped, 'bytes', len(text.encode()))


def collect(rows, stations):
    """Adds a feed's stations; returns how many rows were skipped. Taipei's rows say latitude and
    Quantity, New Taipei's lat and tot_quantity."""
    skipped = 0
    for row in rows:
        try:
            identifier = str(row['sno']).strip()
            latitude, longitude = float(row.get('latitude', row.get('lat'))), float(row.get('longitude', row.get('lng')))
            capacity = int(row.get('Quantity') or row.get('tot_quantity') or row.get('tot') or 0)
        except (KeyError, TypeError, ValueError):
            skipped += 1; continue
        if not identifier or identifier in stations: skipped += 1; continue
        if not service_area.contains(latitude, longitude): skipped += 1; continue
        if not 0 <= capacity <= 200: skipped += 1; continue
        title = name(row.get('sna'))
        if not title: skipped += 1; continue
        stations[identifier] = {
            'id': identifier, 'name': title, 'englishName': english(row.get('snaen')),
            'district': str(row.get('sarea') or '').strip(), 'englishDistrict': english(row.get('sareaen')),
            'address': str(row.get('ar') or '').strip(), 'englishAddress': english(row.get('aren')),
            'coordinate': {'latitude': round(latitude, 6), 'longitude': round(longitude, 6)},
            'capacity': capacity,
        }
    return skipped


if __name__ == '__main__':
    main()
