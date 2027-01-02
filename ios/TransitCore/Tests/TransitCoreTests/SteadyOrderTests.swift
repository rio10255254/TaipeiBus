import XCTest
@testable import TransitCore

final class SteadyOrderTests: XCTestCase {
    private func entries(_ ids: String...) -> [SteadyOrder.Entry] {
        ids.map { SteadyOrder.Entry(id: $0, kind: String($0.prefix(1))) }
    }
    func testANewRankingMovesNothingBeingRead() {
        let shown = entries("a1", "b1", "c1")
        XCTAssertEqual(SteadyOrder.arrange(entries("c1", "a1", "b1"), after: shown), shown)
        XCTAssertFalse(SteadyOrder.moved(from: shown, to: shown))
    }
    func testTheSameRouteFromAnotherStopTakesItsOwnPlace() {
        XCTAssertEqual(SteadyOrder.arrange(entries("d1", "c1", "b2", "a1"), after: entries("a1", "b1", "c1")),
                       entries("a1", "b2", "c1", "d1"))
    }
    func testNewRoutesFollowAndFillAPlaceLeftEmpty() {
        let shown = entries("a1", "b1", "c1")
        let next = SteadyOrder.arrange(entries("e1", "a1", "d1", "c1"), after: shown)
        XCTAssertEqual(next, entries("a1", "e1", "c1", "d1"))
        XCTAssertTrue(SteadyOrder.moved(from: shown, to: next))
        XCTAssertFalse(SteadyOrder.moved(from: shown, to: shown + entries("d1")), "What is added below moves nothing")
    }
    func testTheFirstListIsTheRanking() {
        XCTAssertEqual(SteadyOrder.arrange(entries("b1", "a1"), after: []), entries("b1", "a1"))
        XCTAssertTrue(SteadyOrder.arrange([], after: entries("a1")).isEmpty)
    }
    func testTheRecommendationIsAlwaysBesideTheOpenRoute() {
        // Seen on the phone: the chosen bus had gone, a route 54 minutes quicker was announced, and no row showed it.
        let shown = ["chosen", "46 min", "44 min", "better"]
        XCTAssertEqual(SteadyOrder.beside("chosen", in: shown, lead: "better") { $0 != "better" }, ["better", "46 min"])
        XCTAssertEqual(SteadyOrder.beside("better", in: shown, lead: "better") { _ in true }, ["chosen", "46 min"])
        XCTAssertEqual(SteadyOrder.beside("chosen", in: shown, lead: "better") { $0 == "44 min" }, ["better", "44 min"],
                       "A known time before one still to be confirmed")
        XCTAssertEqual(SteadyOrder.beside(nil, in: [], lead: nil) { _ in true }, [])
    }
}
