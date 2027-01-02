"""Downloads the cities' key-less public bike files twice, some minutes apart, to see what they hold and how often they
change before the app reads them. No key and no personal data; the files are kept as a workflow artifact only.

  python3 ios/release/check-bike-feeds.py --out <directory>
"""
import argparse, json, time, urllib.request
from pathlib import Path

FEEDS = {
    'taichung': 'https://newdatacenter.taichung.gov.tw/api/v1/no-auth/resource.download?rid=bf0fee92-9980-418c-a095-2eacf2eb49f6',
    'kaohsiung': 'https://openapi.kcg.gov.tw/Api/Service/Get/b4dd9c40-9027-4125-8666-06bef1756092',
    'hsinchu': 'https://odws.hccg.gov.tw/001/Upload/25/opendataback/9059/59/5776ed30-fa3c-48f4-9876-d8fb28df0501.json',
    'taoyuan': 'https://opendata.tycg.gov.tw/api/dataset/5ca2bfc7-9ace-4719-88ae-4034b9a5a55c/resource/08274d61-edbe-419d-8fcc-7a643831283d/download',
}

parser = argparse.ArgumentParser(); parser.add_argument('--out', type=Path, required=True)
out = parser.parse_args().out; out.mkdir(parents=True, exist_ok=True)
receipt = []
for sample in range(2):
    if sample: time.sleep(330)
    for name, url in FEEDS.items():
        row = {'feed': name, 'sample': sample, 'at': time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime())}
        try:
            with urllib.request.urlopen(urllib.request.Request(url, headers={'User-Agent': 'curl/8'}), timeout=60) as response:
                raw = response.read(8 * 1024 * 1024 + 1)
                row.update(status=response.status, bytes=len(raw), headers={k: v for k, v in response.headers.items() if k.lower() in ('etag', 'last-modified', 'cache-control', 'content-type')})
            (out / f'{name}-{sample}.json').write_bytes(raw)
        except Exception as error: row['error'] = repr(error)[:300]
        receipt.append(row); print(row, flush=True)
(out / 'receipt.json').write_text(json.dumps(receipt, indent=2) + '\n', encoding='utf-8')
