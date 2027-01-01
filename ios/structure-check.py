"""Two things about how the app is put together that the compiler does not say (see ARCHITECTURE.md)."""
import re
from pathlib import Path

root = Path(__file__).resolve().parent
sources = sorted((root / "TaipeiBus").rglob("*.swift"))
problems = []

# A file that is not in the project is silently left out of the app.
project = (root / "TaipeiBus.xcodeproj" / "project.pbxproj").read_text()
problems += [f"{path.name} is not in the Xcode project" for path in sources if not re.search(r'[ "/]' + re.escape(path.name) + r'"?;', project)]

# The model is divided over several files, so its state cannot be `private(set)`. What a screen may set itself is listed
# here: what the rider chose, opened or closed. Everything else changes through a function of the model.
ALLOWED = set("""
    bikeStationsOn direction fareClass following followingTrain highlightVehicle mapDismissRevision mapError mapSlow mapWasMoved mode
    nightNavigation pendingAssistantRequest proNote query resumeJourneyRequested rideActivityOn selectedBikeStationID selectedTrainID
    sheetDetent showSavedJourneyRequested showingArrivingVehicles showingProPlans showingRideStops stationBrowsing stationMapResults
    tappedPlace tpassOn
""".split())
write = re.compile(r"(?<![\w.])(?:self\??\.)?model\??\.(\w+)(?:\[[^\n\]]*\]|[?!])*\s*(?:=(?!=)|\+=|-=)|\$model\.(\w+)")
for path in sources:
    if path.name.startswith("TransitAppModel"):
        continue
    for number, line in enumerate(path.read_text().splitlines(), 1):
        for match in write.finditer(line):
            name = match[1] or match[2]
            if name not in ALLOWED:
                problems.append(f"{path.name}:{number} sets model.{name}; give the model a function for it")

if problems:
    raise SystemExit("Structure check failed:\n" + "\n".join(problems))
print(f"Structure check passed: {len(sources)} files are in the project, and screens set only what is theirs.")
