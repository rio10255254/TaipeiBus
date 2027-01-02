import XCTest
@testable import TransitCore

final class SideWorkTests: XCTestCase {
    /// The queue's only thread is the one asking: work left to it would never begin.
    func testNeverWaitsForWorkThatHasNotBegun() {
        let queue = DispatchQueue(label: "one"), finished = expectation(description: "finished")
        queue.async {
            XCTAssertEqual(SideWork(on: queue) { 7 }.value(), 7); finished.fulfill()
        }
        wait(for: [finished], timeout: 5)
    }
    func testWorkIsDoneOnce() {
        let lock = NSLock(); var runs = 0
        for index in 0..<300 {
            let side = SideWork { () -> Int in lock.lock(); runs += 1; lock.unlock(); return index }
            if index % 3 == 0 { usleep(50) }
            XCTAssertEqual(side.value(), index)
        }
        usleep(20_000); lock.lock(); XCTAssertEqual(runs, 300); lock.unlock()
    }
}
