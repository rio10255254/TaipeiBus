"""One service day of TRA and THSR trains in the compact form phones download (RailTimetable.swift).

{"schema": 1, "date": "2026-12-25", "generatedAt": …, "stations": ["TRA:1000", …],
 "trains": [["TRA", "125", "3000", via, reserved, [station, arrival, departure, …]]]}
Times are minutes after the service day's midnight, each written as the gap from the one before, so a
train that runs past midnight simply goes on past 1440. `via` is 1 for the mountain line, 2 for the
coast line, 0 where it does not apply."""
import re

SCHEMA = 1
# TDX TrainTypeCode families by the class id in the TRA timetable. EMU3000, Taroko and Puyuma are named apart
# from other 自強 because riders choose them apart.
KINDS = {'1101': 'taroko', '1107': 'puyuma', '110G': '3000', '110H': '3000', '110K': '3000', '110M': '3000',
         '1131': 'local', '1132': 'fast', '1141': 'local'}
FAMILIES = [('110', 'tzeChiang'), ('111', 'chuKuang'), ('1120', 'fuHsing'), ('1121', 'fuHsing'), ('113', 'local'), ('115', 'ordinary'), ('114', 'ordinary')]
UNRESERVED = {'local', 'fast', 'ordinary'}
# Tour trains are sold as packages and group trains to groups: nobody can plan to board them.
NOT_FOR_SALE = re.compile('不單售|團體列車')


def minute(text):
    hours, minutes = text.split(':')[:2]; return int(hours) * 60 + int(minutes)


def kind(car_class):
    if car_class in KINDS: return KINDS[car_class]
    return next((name for prefix, name in FAMILIES if car_class.startswith(prefix)), 'ordinary')


def stops(rows):
    """[(station, arrival, departure)] with times that never go back: past midnight they pass 1440."""
    out = []; clock = None
    for station, arrival, departure in rows:
        times = []
        for text in (arrival, departure):
            value = minute(text)
            if clock is not None:
                value += (clock // 1440) * 1440
                if value < clock - 720: value += 1440
                if value < clock: raise ValueError(f'{station} goes back in time')
            clock = value; times.append(value)
        out.append((station, *times))
    return out


def tra_trains(document):
    for train in document['TrainInfos']:
        if NOT_FOR_SALE.search(train.get('Note') or ''): continue
        rows = sorted(train['TimeInfos'], key=lambda s: int(s['Order']))
        if len(rows) < 2: continue
        name = kind(train['CarClass'])
        yield ('TRA', train['Train'], name, {'1': 1, '2': 2}.get(train['Line'], 0), 0 if name in UNRESERVED else 1,
               stops([('TRA:' + s['Station'], s['ARRTime'], s['DEPTime']) for s in rows]))


def thsr_trains(rows):
    for train in rows:
        calls = sorted(train['StopTimes'], key=lambda s: s['StopSequence'])
        if len(calls) < 2: continue
        # Every THSR train carries non-reserved cars.
        yield ('THSR', train['DailyTrainInfo']['TrainNo'], 'hsr', 0, 0,
               stops([('THSR:' + s['StationID'], s.get('ArrivalTime') or s['DepartureTime'], s.get('DepartureTime') or s['ArrivalTime']) for s in calls]))


def build(date, tra, thsr, generated):
    trains = sorted([*tra_trains(tra), *thsr_trains(thsr)], key=lambda t: (t[5][0][2], t[0], t[1]))
    stations = sorted({s[0] for t in trains for s in t[5]}); index = {s: i for i, s in enumerate(stations)}
    packed = []
    for operator, number, name, via, reserved, calls in trains:
        flat = []; clock = 0
        for station, arrival, departure in calls:
            flat += [index[station], arrival - clock, departure - arrival]; clock = departure
        packed.append([operator, number, name, via, reserved, flat])
    return {'schema': SCHEMA, 'date': date, 'generatedAt': generated, 'source': '國營臺灣鐵路股份有限公司; MOTC TDX',
            'license': 'Open Government Data License 1.0', 'stations': stations, 'trains': packed}


def unpack(document):
    for operator, number, name, via, reserved, flat in document['trains']:
        clock = 0; calls = []
        for i in range(0, len(flat), 3):
            arrival = clock + flat[i + 1]; clock = arrival + flat[i + 2]; calls.append((document['stations'][flat[i]], arrival, clock))
        yield operator, number, name, via, reserved, calls


def problems(document):
    """What must be true before phones get a day: enough trains of both, and the trunk served."""
    trains = list(unpack(document)); found = []
    count = {op: sum(t[0] == op for t in trains) for op in ('TRA', 'THSR')}
    if count['TRA'] < 700: found.append(f"only {count['TRA']} TRA trains")
    if count['THSR'] < 100: found.append(f"only {count['THSR']} THSR trains")
    if len({(t[0], t[1]) for t in trains}) != len(trains): found.append('a train number appears twice')
    for operator, number, *_, calls in trains:
        if len({c[0] for c in calls}) != len(calls): found.append(f'{operator} {number} calls at a station twice')
        if calls[-1][1] - calls[0][2] > 900: found.append(f'{operator} {number} takes over 15 hours')
    def pairs(a, b): return sum(1 for t in trains for i, c in enumerate(t[5]) if c[0] == a for e in t[5][i + 1:] if e[0] == b)
    for a, b, least in (('TRA:1000', 'TRA:4400', 15), ('TRA:4400', 'TRA:1000', 15), ('TRA:1000', 'TRA:7000', 15), ('THSR:1000', 'THSR:1070', 40), ('THSR:1070', 'THSR:1000', 40)):
        if pairs(a, b) < least: found.append(f'only {pairs(a, b)} trains {a} → {b}')
    return found
