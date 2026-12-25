"""The area the app serves, read from the regions file the app bundles
(TransitCore/Sources/TransitCore/Regions/regions.json), so collected data covers exactly that area."""
import json
from pathlib import Path

FILE = Path(__file__).resolve().parents[1] / 'TransitCore/Sources/TransitCore/Regions/regions.json'

def boxes():
    """The boxes of every region with live sources, as (south, west, north, east). A region that only
    has metro, trains and a bundled timetable (Taichung, Kaohsiung) has nothing for the bus and YouBike collectors to cover."""
    document = json.loads(FILE.read_text(encoding='utf-8'))
    kinds = {entry['id']: entry['kind'] for entry in document['sources']}
    return [tuple(box) for region in document['regions'] if any(kinds[s] != 'timetable' for s in region['sources']) for box in region['bounds']]

def contains(lat, lon):
    return any(south <= lat <= north and west <= lon <= east for south, west, north, east in boxes())

def envelope():
    """One box around every region, (south, north, west, east), for sources that take a single box."""
    all_boxes = boxes()
    return (min(b[0] for b in all_boxes), max(b[2] for b in all_boxes), min(b[1] for b in all_boxes), max(b[3] for b in all_boxes))

def source(source_id):
    """A source's entry (id, name, kind, feed, idPrefix) from the same file."""
    document = json.loads(FILE.read_text(encoding='utf-8'))
    return next(entry for entry in document['sources'] if entry['id'] == source_id)

def sources(kind):
    """Every region's sources of a kind: the home region's first, in its order."""
    document = json.loads(FILE.read_text(encoding='utf-8'))
    by_id = {entry['id']: entry for entry in document['sources']}
    regions = sorted(document['regions'], key=lambda region: region['id'] != document['home'])
    return [by_id[key] for region in regions for key in region['sources'] if by_id[key]['kind'] == kind]
