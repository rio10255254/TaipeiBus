"""A few things about how the app is put together that the compiler does not say (see ARCHITECTURE.md)."""
import re
from pathlib import Path

root = Path(__file__).resolve().parent
sources = sorted((root / "TaipeiBus").rglob("*.swift"))
problems = []

# A file that is not in the project is silently left out of the app.
project = (root / "TaipeiBus.xcodeproj" / "project.pbxproj").read_text()
problems += [f"{path.name} is not in the Xcode project" for path in sources if not re.search(r'[ "/]' + re.escape(path.name) + r'"?;', project)]

# The models are divided over several files, so their state cannot be `private(set)`. What others may set themselves is
# listed here: what the rider chose, opened or closed. Everything else changes through a function of the model.
MODELS = [
    ("TransitAppModel", "model", """
        bikeStationsOn direction fareClass following followingTrain highlightVehicle mapDismissRevision mapError mapSlow mapWasMoved mode
        nightNavigation pendingAssistantRequest proNote query resumeJourneyRequested rideActivityOn selectedBikeStationID selectedTrainID
        sheetDetent showSavedJourneyRequested showingArrivingVehicles showingProPlans showingRideStops stationBrowsing stationMapResults
        tappedPlace tpassOn
    """),
    ("JourneyPlannerModel", "planner", """
        addingCities constraints fixtureClock holdsBikeStations onCarStarted onNavigationChange preferredMode readingAll startsElsewhere
    """),
]
for owner, called, allowed in MODELS:
    allowed = set(allowed.split())
    write = re.compile(r"(?<![\w.])(?:self\??\.)?(?:model\??\.)?" + called + r"\??\.(\w+)(?:\[[^\n\]]*\]|[?!])*\s*(?:=(?!=)|\+=|-=)"
                       r"|\$(?:model\.)?" + called + r"\.(\w+)")
    for path in sources:
        if path.name.startswith(owner):
            continue
        for number, line in enumerate(path.read_text().splitlines(), 1):
            for match in write.finditer(line):
                name = match[1] or match[2]
                if name not in allowed:
                    problems.append(f"{path.name}:{number} sets {called}.{name}; give {owner} a function for it")

# The notes under the lists share one look; without it a sheet's first one was at times drawn like a heading.
for path in sources:
    lines = path.read_text().splitlines()
    for number, line in enumerate(lines, 1):
        if "footer: {" in line and "sectionNote()" not in "\n".join(lines[number - 1:number + 6]):
            problems.append(f"{path.name}:{number} has a note under a list without sectionNote()")

# Times that change by the quarter of a minute change together, or one page tells two of them for a while.
for path in sources:
    for number, line in enumerate(path.read_text().splitlines(), 1):
        if re.search(r"\.periodic\(from:.*by: (?!1\))", line):
            problems.append(f"{path.name}:{number} redraws its time on a beat of its own; use .together(seconds)")

if problems:
    raise SystemExit("Structure check failed:\n" + "\n".join(problems))
print(f"Structure check passed: {len(sources)} files are in the project, screens set only what is theirs, notes under lists look alike, and times change together.")
