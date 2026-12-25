import json, unittest
from pathlib import Path
import rail_timetable as rail

FIXTURE = Path(__file__).resolve().parents[1] / 'TransitCore/Tests/TransitCoreTests/Fixtures/rail-2026-12-25.json'

def tra(number='125', car='110G', note='每日行駛。', line='1', times=(('1000', '23:40:00', '23:42:00'), ('1020', '23:52:00', '23:54:00'), ('1080', '00:20:00', '00:21:00'))):
    return {'Train': number, 'CarClass': car, 'Note': note, 'Line': line,
            'TimeInfos': [{'Station': s, 'Order': str(i + 1), 'ARRTime': a, 'DEPTime': d} for i, (s, a, d) in enumerate(times)]}


class TimetableTest(unittest.TestCase):
    def test_times_run_on_past_midnight_and_survive_packing(self):
        day = rail.build('2026-12-25', {'TrainInfos': [tra()]}, [], 'now')
        operator, number, name, via, reserved, calls = next(rail.unpack(day))
        self.assertEqual((operator, number, name, via, reserved), ('TRA', '125', '3000', 1, 1))
        self.assertEqual(calls, [('TRA:1000', 1420, 1422), ('TRA:1020', 1432, 1434), ('TRA:1080', 1460, 1461)])

    def test_trains_nobody_can_plan_to_board_are_left_out(self):
        notes = ['環島之星觀光列車,需搭配套裝行程，不單售車票', '逢週五、日行駛。團體列車，不發售無座票']
        self.assertEqual(rail.build('d', {'TrainInfos': [tra(note=n) for n in notes]}, [], 'now')['trains'], [])
        # A train without standing tickets is still sold by seat.
        self.assertEqual(len(rail.build('d', {'TrainInfos': [tra(note='本列次不發售無座票')]}, [], 'now')['trains']), 1)

    def test_kinds(self):
        self.assertEqual([rail.kind(c) for c in ('1101', '1107', '110K', '1108', '110F', '1110', '1131', '1132', '1130', '1150', '1140')],
                         ['taroko', 'puyuma', '3000', 'tzeChiang', 'tzeChiang', 'chuKuang', 'local', 'fast', 'local', 'ordinary', 'ordinary'])

    def test_a_time_out_of_order_is_an_error(self):
        with self.assertRaises(ValueError):
            rail.build('d', {'TrainInfos': [tra(times=(('1000', '10:00:00', '10:02:00'), ('1020', '09:50:00', '09:51:00')))]}, [], 'now')

    def test_a_whole_official_day_passes_and_a_thin_one_does_not(self):
        day = json.loads(FIXTURE.read_text('utf-8'))
        self.assertEqual(rail.problems(day), [])
        self.assertTrue(rail.problems({**day, 'trains': [t for t in day['trains'] if t[0] == 'TRA']}))
        self.assertTrue(rail.problems({**day, 'trains': day['trains'][:400]}))


if __name__ == '__main__': unittest.main()
