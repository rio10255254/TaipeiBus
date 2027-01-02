import XCTest
import MapKit
@testable import TaipeiBus

@MainActor final class DirectionsBudgetTests: XCTestCase {
    func testAlternativesReserveCapacityForANewSearchAndNavigation() async throws {
        let gate = DirectionsRequestGate(window:0.25,limits:[4,3,2,1],concurrency:1,spacing:0)
        let first = try await gate.acquire(.alternatives); gate.release(first)
        do { _ = try await gate.acquire(.alternatives); XCTFail("Optional comparisons must stop before exhausting new-search capacity") }
        catch is DirectionsRequestGate.Deferred {} catch { XCTFail("Unexpected \(error)") }
        let ordinary = try await gate.acquire(.ordinary); gate.release(ordinary)
        do { _ = try await gate.acquire(.ordinary); XCTFail("A route without a bicycle has more room, not all of it") }
        catch is DirectionsRequestGate.Deferred {} catch { XCTFail("Unexpected \(error)") }
        let requested = try await gate.acquire(.firstChoice)
        gate.release(requested)
        let navigation = try await gate.acquire(.navigation)
        gate.release(navigation)
    }
    func testWholeAppWindowAndConcurrencyHoldAcrossSeveralCallers() async throws {
        let gate = DirectionsRequestGate(window:0.15,limits:[4,4,4,4],concurrency:2,spacing:0.001)
        var starts = 0, active = 0, maximum = 0
        let tasks = (0..<12).map { _ in Task {
            try await gate.execute(.firstChoice) {
                starts += 1; active += 1; maximum = max(maximum,active)
                defer { active -= 1 }
                try await Task.sleep(for:.milliseconds(8))
            }
        } }
        for task in tasks { try await task.value }
        XCTAssertEqual(starts,12); XCTAssertLessThanOrEqual(maximum,2)
        // Measured where the requests are let through: a caller resumes later when the device is busy,
        // which made two starts look closer together than the budget had allowed.
        let granted = gate.granted
        XCTAssertEqual(granted.count,12)
        for i in granted.indices.dropFirst(4) { XCTAssertGreaterThanOrEqual(granted[i]-granted[i-4],0.15-0.000_001) }
    }
    func testProviderThrottleWaitsAndRetriesInsteadOfRemovingEveryRoute() async throws {
        let gate = DirectionsRequestGate(window:0.12,limits:[4,4,4,4],concurrency:2,spacing:0)
        var calls = 0
        let began = ProcessInfo.processInfo.systemUptime
        let result = try await gate.execute(.firstChoice) {
            calls += 1
            if calls == 1 { throw NSError(domain:MKErrorDomain,code:Int(MKError.Code.loadingThrottled.rawValue)) }
            return 42
        }
        XCTAssertEqual(result,42); XCTAssertEqual(calls,2)
        XCTAssertGreaterThanOrEqual(ProcessInfo.processInfo.systemUptime-began,0.1)
    }
    func testCancelledOperationReleasesItsSlotForTheNextSearch() async throws {
        let gate = DirectionsRequestGate(window:0.1,limits:[8,8,8,8],concurrency:1,spacing:0)
        var entered = false
        let old = Task { try await gate.execute(.alternatives) { entered = true; try await Task.sleep(for:.seconds(5)) } }
        for _ in 0..<50 {
            if entered { break }
            try await Task.sleep(for:.milliseconds(2))
        }
        XCTAssertTrue(entered); old.cancel()
        do { try await old.value; XCTFail("The abandoned operation must end") } catch is CancellationError {} catch { XCTFail("Unexpected \(error)") }
        let next = try await gate.execute(.firstChoice) { 7 }
        XCTAssertEqual(next,7)
    }
    func testServiceInterruptionCanRecoverWithoutBecomingDirectionsNotFound() async throws {
        let gate = DirectionsRequestGate(window:0.05,limits:[4,4,4,4],concurrency:1,spacing:0)
        var calls = 0
        let result = try await gate.execute(.firstChoice) {
            calls += 1
            if calls == 1 { throw NSError(domain:MKErrorDomain,code:Int(MKError.Code.unknown.rawValue)) }
            return "confirmed path"
        }
        XCTAssertEqual(result,"confirmed path"); XCTAssertEqual(calls,2)
        XCTAssertFalse(gate.report(NSError(domain:MKErrorDomain,code:Int(MKError.Code.directionsNotFound.rawValue))),
            "An actual unreachable road is different from a temporarily unavailable service")
    }
    func testAnOldProviderCallbackCannotHoldTheNextDestinationsSlot() async throws {
        let gate = DirectionsRequestGate(window:0.1,limits:[8,8,8,8],concurrency:1,spacing:0)
        var entered = false, completed = false
        let old = Task { try await gate.execute(.alternatives) {
            entered = true
            let result = await withCheckedContinuation { (continuation: CheckedContinuation<Int,Never>) in
                Task { try? await Task.sleep(for:.milliseconds(350)); continuation.resume(returning:1) }
            }
            completed = true; return result
        } }
        for _ in 0..<50 {
            if entered { break }
            try await Task.sleep(for:.milliseconds(2))
        }
        XCTAssertTrue(entered); old.cancel()
        let next = try await gate.execute(.firstChoice) { 7 }
        XCTAssertEqual(next,7)
        XCTAssertFalse(completed,"A late cancelled callback must not block a new destination")
        do { _ = try await old.value; XCTFail("The old callback cannot revive a cancelled search") }
        catch is CancellationError {} catch { XCTFail("Unexpected \(error)") }
    }
}
