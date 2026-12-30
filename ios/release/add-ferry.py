"""Adds Kaohsiung's harbour ferry to the bundled network as a line of its own.

  python3 ios/release/add-ferry.py

The crossing between Gushan and Cijin, as 高雄市輪船公司 announces it at https://kcs.kcg.gov.tw/Content_List.aspx?n=2EDF685BBC9D2857
(timetable and fares read 2026-12-30): its quays, how often a boat leaves through the day and what a passenger on foot pays.
Its other crossing (前鎮－中洲) is closed until 2027-02-02 for work on the pontoon and is left out. The line is drawn where
OpenStreetMap has the boats go.
"""
import json, pathlib

ROOT = pathlib.Path(__file__).resolve().parents[1]
NETWORK, LEVELS, FARES = ROOT / 'TaipeiBus/MetroNetwork.json', ROOT / 'TaipeiBus/MetroLevels.json', ROOT / 'TransitCore/Sources/TransitCore/Fares/fares.json'
PREFIX, LINE = 'metro:KCS:', 'metro:KCS:F'
STATIONS = [('F1', '鼓山輪渡站', 'Gushan Ferry Pier', (22.61974, 120.26989)), ('F2', '旗津輪渡站', 'Cijin Ferry Pier', (22.61414, 120.26981))]
PATH = [(22.61974, 120.26989), (22.61957, 120.26971), (22.61945, 120.26969), (22.61786, 120.26982), (22.6175, 120.26987), (22.61725, 120.26994), (22.61676, 120.27021),
        (22.61619, 120.2706), (22.61572, 120.27084), (22.61554, 120.27087), (22.6153, 120.2709), (22.61518, 120.2709), (22.615, 120.27085), (22.6148, 120.2707), (22.61463, 120.27053), (22.61449, 120.27035), (22.61414, 120.26981)]
# (from, to, least and most minutes between boats). The announced crossing takes 5 to 10 minutes.
WEEKDAY = [('00:00', '02:05', 30, 30), ('05:00', '06:40', 30, 30), ('06:40', '08:30', 6, 8), ('08:30', '09:50', 8, 12), ('09:50', '16:10', 12, 15), ('16:10', '20:00', 8, 12), ('20:00', '23:59', 12, 15)]
HOLIDAY = [('00:00', '02:05', 30, 30), ('05:00', '06:00', 30, 30), ('06:00', '08:20', 12, 15), ('08:20', '12:20', 8, 12), ('12:20', '19:40', 6, 8), ('19:40', '21:00', 8, 12), ('21:00', '23:59', 12, 15)]
HOURS, CROSSING = {'F1': ('05:15', '02:00'), 'F2': ('05:00', '02:00')}, 450
FARE = {'adult': 30, 'student': 25, 'child': 15, 'elderly': 15, 'disabled': 15}


def point(place): return {'latitude': place[0], 'longitude': place[1]}


def main():
    network = json.loads(NETWORK.read_text('utf-8')); ours = lambda key: key.startswith(PREFIX)
    for key, field in (('lines', 'id'), ('stations', 'id'), ('patterns', 'id'), ('transfers', 'from')): network[key] = [x for x in network[key] if not ours(x[field])]
    network['transfers'] = [t for t in network['transfers'] if not ours(t['to'])]
    network['lines'].append({'id': LINE, 'operatorID': 'KCS', 'code': 'F', 'name': '旗津渡輪', 'englishName': 'Cijin Ferry', 'color': '#0B6E99', 'mode': 'ferry', 'coordinates': [point(p) for p in PATH]})
    for code, name, english, place in STATIONS:
        network['stations'].append({'id': PREFIX + code, 'operatorID': 'KCS', 'code': code, 'name': name, 'englishName': english, 'coordinate': point(place),
                                    'exits': [{'id': f'{PREFIX}{code}:exit:0', 'name': name + '入口', 'englishName': english + ' entrance', 'coordinate': point(place), 'accessible': True}]})
    # Sizihwan station's first exit is four hundred metres from the pier, a little more than stations count as neighbours.
    for other, name, metres in (('metro:KRTC:O1', '哈瑪星', 440), ('metro:KLRT:C14', '哈瑪星', 646)):
        for a, b, to in ((other, PREFIX + 'F1', '鼓山輪渡站'), (PREFIX + 'F1', other, name)):
            network['transfers'].append({'from': a, 'to': b, 'seconds': round(metres * 1.25 / 1.2 + 120), 'instructions': '步行轉乘 · ' + to, 'external': True})
    periods = [{'weekdays': days, 'holiday': holiday, 'start': a, 'end': b, 'minimumSeconds': low * 60, 'maximumSeconds': high * 60}
               for days, holiday, table in (([1, 2, 3, 4, 5], False, WEEKDAY), ([0, 6], True, HOLIDAY)) for a, b, low, high in table]
    for direction, codes in (('0', ['F1', 'F2']), ('1', ['F2', 'F1'])):
        track = PATH if direction == '0' else PATH[::-1]; first, last = HOURS[codes[0]]
        network['patterns'].append({'id': LINE + '-1', 'lineID': LINE, 'direction': direction, 'stationIDs': [PREFIX + c for c in codes], 'stationCoordinates': [point(track[0]), point(track[-1])],
            'coordinates': [point(p) for p in track], 'seconds': [CROSSING], 'dwellSeconds': [0, 0], 'firstDeparture': first, 'lastDeparture': last, 'headwaySeconds': 1800, 'periods': periods,
            'stationWindows': [{'stationID': PREFIX + codes[0], 'first': first, 'last': last}]})
    NETWORK.write_text(json.dumps(network, ensure_ascii=False, separators=(',', ':')) + '\n', 'utf-8')
    # On the water, not on a viaduct.
    levels = json.loads(LEVELS.read_text('utf-8'))
    for direction in '01': levels['profiles'][f'{LINE}-1|{direction}'] = [[0.0, 0.0], [5.0, 0.0], [660.0, 0.0], [670.0, 0.0]]
    LEVELS.write_text(json.dumps(levels, ensure_ascii=False, separators=(',', ':')) + '\n', 'utf-8')
    fares = json.loads(FARES.read_text('utf-8')); prices = sorted(set(FARE.values()))
    fares['metro']['KCS'] = {'stations': ['F1', 'F2'], 'classes': {name: prices.index(value) for name, value in FARE.items()}, 'matrices': [[[0, value], [value, 0]] for value in prices]}
    FARES.write_text(json.dumps(fares, ensure_ascii=False, separators=(',', ':')) + '\n', 'utf-8')
    print({key: len(network[key]) for key in ('lines', 'stations', 'patterns')})


if __name__ == '__main__': main()
