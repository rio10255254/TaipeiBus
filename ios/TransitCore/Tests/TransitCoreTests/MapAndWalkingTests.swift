import XCTest
@testable import TransitCore

final class MapAndWalkingTests: XCTestCase {
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    func point(_ x: Double, _ y: Double = 0) -> Coordinate {
        Coordinate(latitude: 25.04 + y / 111_320, longitude: 121.55 + x / (111_320 * cos(25.04 * .pi / 180)))
    }
    func bus(_ id: Int, _ from: Coordinate, _ to: Coordinate, seconds: Double) -> BusVehicle {
        BusVehicle(id: String(id), plate: "TEST-\(id)", routeID: "route", parentRouteID: "family", routeName: "630",
            direction: "0", destination: "stop", coordinate: to, rawCoordinate: to, heading: 90, speed: 18,
            observedAt: now.addingTimeInterval(seconds), status: "0", lowFloor: true, provider: nil,
            aligned: true, path: [from, to])
    }
    func testViewportCullingPreservesReceivedMotionAndCrossingTrajectories() throws {
        var motion = VehicleMotion()
        let first = (0..<2500).map { bus($0, point(Double($0)*20), point(Double($0)*20), seconds: 0) }
        motion.ingest(first, time: 0, now: now)
        let second = (0..<2500).map { bus($0, point(Double($0)*20), point(Double($0)*20+50), seconds: 10) }
        motion.ingest(second, time: 10, now: now.addingTimeInterval(10))
        let bounds = GeoBounds([point(20,-20), point(40,20)])
        for time in [10.0, 12, 16, 20] {
            let date = now.addingTimeInterval(time)
            let all = Dictionary(uniqueKeysWithValues: motion.poses(time: time, now: date).map { ($0.id, $0) })
            let subset = motion.poses(time: time, now: date, in: bounds, including: "2499")
            XCTAssertLessThan(subset.count, 10)
            XCTAssertTrue(subset.contains { $0.id == "0" }, "A trajectory crossing the view remains eligible even when its received endpoint is outside.")
            XCTAssertTrue(subset.contains { $0.id == "2499" }, "The selected physical bus stays available during camera travel.")
            for pose in subset {
                let original = try XCTUnwrap(all[pose.id])
                XCTAssertLessThan(pose.coordinate.distance(to: original.coordinate), 0.001)
                XCTAssertEqual(pose.observedAt, original.observedAt); XCTAssertEqual(pose.heading, original.heading)
            }
        }
    }
    func testWalkingProgressFollowsVerifiedRoadAndRejectsPoorFixes() {
        var progress = WalkingProgress(coordinates: [point(0),point(100)], distance: 100, seconds: 80)
        XCTAssertTrue(progress.update(coordinate: point(10,2), accuracy: 5, timestamp: now, now: now))
        XCTAssertEqual(progress.remainingDistance, 90, accuracy: 1)
        XCTAssertTrue(progress.update(coordinate: point(20), accuracy: 5, timestamp: now.addingTimeInterval(5), now: now.addingTimeInterval(5)))
        XCTAssertEqual(progress.remainingSeconds, 64, accuracy: 1)
        XCTAssertFalse(progress.update(coordinate: point(95), accuracy: 150, timestamp: now.addingTimeInterval(6), now: now.addingTimeInterval(6)))
        XCTAssertEqual(progress.remainingDistance, 80, accuracy: 1)
        XCTAssertFalse(progress.locationConfirmed)
        XCTAssertFalse(progress.update(coordinate: point(90), accuracy: 3, timestamp: now, now: now.addingTimeInterval(30)))
        XCTAssertEqual(progress.remainingCoordinates.last, point(100))
    }
    /// Nanjing Fuxing: off the brown line, told to leave by exit 1, 220 m away.
    func testTheWalkOutOfAStationWaitsForItsExit() {
        let station = Coordinate(latitude: 25.052044, longitude: 121.544303), exit = Coordinate(latitude: 25.052709, longitude: 121.542323)
        func inside(_ latitude: Double, _ longitude: Double) -> Bool {
            StationExitWalk.stillInside(rider: .init(latitude: latitude, longitude: longitude), exit: exit, station: station)
        }
        XCTAssertTrue(inside(25.0521, 121.5443), "On the platform")
        XCTAssertTrue(inside(25.0523, 121.5433), "In the passage")
        XCTAssertTrue(inside(25.0527, 121.5422), "At the exit")
        XCTAssertFalse(inside(25.0550, 121.5442), "Up the road from another exit")
        XCTAssertFalse(inside(25.0527, 121.5395), "Well on the way")
    }
    /// North, right at 200 m, left at 500 m, there at 700 m.
    func testTheNextTurnIsToldOnTheWayAndTheLastOneIsTheArrival() {
        let line = RouteLine(coordinates: [point(0), point(0, 200), point(300, 200), point(300, 400)])
        let turns = WalkingTurn.make([("往北走復興北路", point(0)), ("", point(0, 90)), ("右轉到長春路", point(2, 199)),
                                      ("左轉到建國北路", point(300, 201)), ("目的地在你的左側", point(300, 398))], on: line)
        XCTAssertEqual(turns.map(\.direction), [.straight, .right, .left, .straight])
        XCTAssertEqual(turns.map(\.arrives), [false, false, false, true])
        XCTAssertEqual(turns[1].along, 200, accuracy: 2); XCTAssertEqual(turns[2].along, 500, accuracy: 3)
        XCTAssertEqual(WalkingTurn.next(turns, after: 0)?.text, "右轉到長春路")
        XCTAssertEqual(WalkingTurn.next(turns, after: 185)?.text, "右轉到長春路", "Until the corner itself")
        XCTAssertEqual(WalkingTurn.next(turns, after: 196)?.text, "左轉到建國北路")
        XCTAssertNil(WalkingTurn.next(turns, after: 510), "Only the arrival is left")
        XCTAssertTrue(WalkingTurn.make([("右轉", point(0))], on: RouteLine(coordinates: [])).isEmpty)
    }
    /// Apple's own answer from 仁愛路 to 信義光復路口, on 2026-12-29: the words belong to the end of their piece.
    func testAppleSaysWhatToDoWhereEachStepEnds() {
        func at(_ latitude: Double, _ longitude: Double) -> Coordinate { Coordinate(latitude: latitude, longitude: longitude) }
        let start = at(25.0385913, 121.5596036), path = at(25.0387335, 121.5595312), bend = at(25.0387462, 121.5583148)
        let crossing = at(25.0387915, 121.5579537), corner = at(25.0386621, 121.5577394), stop = at(25.0332734, 121.5576288)
        // Ten metres from the rider to the footpath, where the walk 「begins」.
        let rider = at(25.0385013, 121.5596036)
        let turns = WalkingTurn.make(steps: [("從仁愛路四段出發", [start]), ("左轉", [start, path]), ("靠右前進", [path, bend]),
            ("左轉", [bend, crossing]), ("左轉進入光復南路", [crossing, corner]), ("抵達目的地", [corner, stop])],
            on: RouteLine(coordinates: [rider, start, path, bend, crossing, corner, stop]))
        for (turn, metres) in zip(turns, [27.0, 150, 186, 212, 811]) { XCTAssertEqual(turn.along, metres, accuracy: 6, turn.text) }
        XCTAssertEqual(WalkingTurn.next(turns, after: 190)?.text, "左轉進入光復南路")
        XCTAssertEqual(WalkingTurn.next(turns, after: 190)?.direction, .left)
        XCTAssertNil(WalkingTurn.next(turns, after: 215), "Six hundred metres straight on, then the arrival")
        XCTAssertEqual(WalkingTurn.next(turns, after: 0)?.text, "左轉", "Setting off is no turn")
        XCTAssertEqual(turns.map(\.arrives), [false, false, false, false, true])
    }
    func testTheArrowFollowsThePathAndNeverContradictsTheWords() {
        // A corner cut by a short diagonal, and a bend too gentle for a turn.
        let cut = RouteLine(coordinates: [point(0), point(0, 97), point(3, 100), point(200, 100)])
        XCTAssertEqual(WalkingTurn.make([("Turn right onto Changchun Rd", point(0, 97))], on: cut).first?.direction, .right)
        let bend = RouteLine(coordinates: [point(0), point(0, 100), point(20, 200)])
        XCTAssertEqual(WalkingTurn.make([("沿著左營路走", point(0, 100))], on: bend).first?.direction, .straight, "左 in a road's name is no turn")
        XCTAssertEqual(WalkingTurn.make([("左轉到巷子", point(0, 100))], on: bend).first?.direction, .left)
        let aside = RouteLine(coordinates: [point(0), point(0, 100), point(20, 120)])
        XCTAssertEqual(WalkingTurn.make([("穿越光復南路並繼續直行", point(0, 100))], on: aside).first?.direction, .straight, "A sidestep to the crossing")
        XCTAssertEqual(WalkingTurn.make([("沿著步道走", point(0, 100))], on: aside).first?.direction, .slightRight)
        let back = RouteLine(coordinates: [point(0), point(0, 100), point(4, 100), point(4, 0)])
        XCTAssertEqual(WalkingTurn.make([("迴轉", point(0, 100))], on: back).first?.direction, .back)
        XCTAssertEqual(WalkingTurn.shownMeters(123), 120); XCTAssertEqual(WalkingTurn.shownMeters(3), 10)
    }
    func testWalkingDoesNotJumpAcrossParallelReturnPaths() {
        var progress = WalkingProgress(coordinates: [point(0),point(100),point(100,5),point(0,5)], distance: 205, seconds: 170)
        XCTAssertTrue(progress.update(coordinate: point(10), accuracy: 5, timestamp: now, now: now))
        XCTAssertTrue(progress.update(coordinate: point(12,4), accuracy: 5, timestamp: now.addingTimeInterval(3), now: now.addingTimeInterval(3)))
        XCTAssertGreaterThan(progress.remainingDistance, 180, "GPS drift onto a nearby parallel leg must not jump to the destination.")
    }
    func testActualWalkingPaceRefinesTimeWithoutMistakingCyclingForWalking() {
        var walking = WalkingProgress(coordinates:[point(0),point(500)],distance:500,seconds:500)
        var bike = WalkingProgress(coordinates:[point(0),point(500)],distance:500,seconds:120,learnsWalkingPace:false)
        for second in stride(from:0,through:60,by:10) {
            let date = now.addingTimeInterval(Double(second)), location = point(Double(second)*1.6)
            XCTAssertTrue(walking.update(coordinate:location,accuracy:5,timestamp:date,now:date))
            XCTAssertTrue(bike.update(coordinate:location,accuracy:5,timestamp:date,now:date))
        }
        XCTAssertEqual(walking.observedWalkingSpeed ?? 0,1.6,accuracy:0.05)
        XCTAssertLessThan(walking.remainingSeconds,walking.remainingDistance)
        XCTAssertGreaterThan(walking.remainingSeconds,walking.remainingDistance/1.6)
        XCTAssertNil(bike.observedWalkingSpeed)
        XCTAssertEqual(bike.remainingSeconds,120*bike.remainingDistance/500,accuracy:0.01)
        let resume = now.addingTimeInterval(120)
        _ = walking.update(coordinate:point(100),accuracy:5,timestamp:resume,now:resume)
        XCTAssertNil(walking.observedWalkingSpeed,"A reporting gap must not preserve an old walking speed indefinitely")
    }
    func testOffRouteRequiresRepeatedFreshEvidenceAndResetsAfterRecovery() {
        var progress = WalkingProgress(coordinates: [point(0),point(100)], distance: 100, seconds: 80)
        _ = progress.update(coordinate: point(10), accuracy: 5, timestamp: now, now: now)
        for t in [1.0, 5, 9, 13, 17] {
            _ = progress.update(coordinate: point(20,60), accuracy: 5, timestamp: now.addingTimeInterval(t), now: now.addingTimeInterval(t))
            if t < 17 { XCTAssertFalse(progress.needsReroute) }
        }
        XCTAssertTrue(progress.needsReroute)
        _ = progress.update(coordinate: point(20), accuracy: 5, timestamp: now.addingTimeInterval(20), now: now.addingTimeInterval(20))
        XCTAssertFalse(progress.needsReroute); XCTAssertTrue(progress.locationConfirmed)
    }
    func testCameraChoosesClearDirectionAndFallsBackToOverhead() {
        let target = point(0)
        let south = MapBuilding(rings: [[point(-12,-35),point(12,-35),point(12,-12),point(-12,-12)]], height: 90)
        XCTAssertTrue(CameraVisibility.isBlocked(target: target, altitude: 245, heading: 0, pitch: 57, buildings: [south]))
        let angle = CameraVisibility.clearAngle(target: target, altitude: 245, heading: 0, pitch: 57, buildings: [south])
        XCTAssertNotEqual(angle.heading, 0)
        XCTAssertFalse(CameraVisibility.isBlocked(target: target, altitude: 245, heading: angle.heading, pitch: angle.pitch, buildings: [south]))
        let surrounded = MapBuilding(rings: [[point(-100,-100),point(100,-100),point(100,100),point(-100,100)]], height: 300)
        XCTAssertEqual(CameraVisibility.clearAngle(target: target, altitude: 245, heading: 0, pitch: 57, buildings: [surrounded]).pitch, 0)
        let bridge = MapBuilding(rings: south.rings, height: 120, baseHeight: 80)
        XCTAssertFalse(CameraVisibility.isBlocked(target: target, altitude: 245, heading: 0, pitch: 57, buildings: [bridge]))
    }
}
