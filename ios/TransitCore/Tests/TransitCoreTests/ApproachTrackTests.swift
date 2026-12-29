import XCTest
@testable import TransitCore

final class ApproachTrackTests: XCTestCase {
    func testVehiclesKeepTheirOrderAndNeverCoverOneAnother() {
        for metres: [Double?] in [[10, 20, 30], [0, 4_900, 5_000], [9_000, 9_100, nil], [300], [nil, nil], [0, 0, 0]] {
            let placed = ApproachTrack.centres(metres: metres, width: 280, slot: 88)
            XCTAssertEqual(placed.count, metres.count)
            for (near, far) in zip(placed, placed.dropFirst()) { XCTAssertGreaterThanOrEqual(near - far, 88 - 0.001) }
            XCTAssertLessThanOrEqual(placed.first ?? 0, 280 - 44 + 0.001)
            XCTAssertGreaterThanOrEqual(placed.last ?? 0, 44 - 0.001)
        }
    }
    func testABusMovesTowardsTheStopAsItComes() {
        let along = [5_000.0, 2_000, 800, 200, 0].map { ApproachTrack.centres(metres: [$0], width: 280, slot: 88)[0] }
        XCTAssertEqual(along, along.sorted()); XCTAssertEqual(along.last, 236)
    }
    func testANarrowLineSharesItsWidth() {
        let placed = ApproachTrack.centres(metres: [100, 200, 300], width: 150, slot: 88)
        XCTAssertEqual(placed, [125, 75, 25])
        XCTAssertTrue(ApproachTrack.centres(metres: [], width: 150, slot: 88).isEmpty)
    }
    func testTheRideIsMeasuredFromTheStopsLeft() {
        XCTAssertEqual(ApproachTrack.ridden(stops: 10, remaining: 10), 0.05)
        XCTAssertEqual(ApproachTrack.ridden(stops: 10, remaining: 1), 0.95)
        XCTAssertEqual(ApproachTrack.ridden(stops: 10, remaining: 0), 1)
        XCTAssertEqual(ApproachTrack.ridden(stops: 0, remaining: 3), 0)
    }
}
