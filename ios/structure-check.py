"""Two things about how the app is put together that the compiler does not say (see ARCHITECTURE.md)."""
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

if problems:
    raise SystemExit("Structure check failed:\n" + "\n".join(problems))
print(f"Structure check passed: {len(sources)} files are in the project, and screens set only what is theirs.")
