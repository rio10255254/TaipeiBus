import XCTest
@testable import TransitCore

final class TrainMotionTests: XCTestCase {
    /// Every kind of run starts and stops without a jolt, on time, and never harder than riders stand up to.
    func testRunsAreSmoothAndArriveOnTime() {
        for (style, length, duration) in [(TrainStyle.taipei, 1_000.0, 80.0), (.wenhu, 800, 75), (.kaohsiungTram, 500, 80), (.highSpeed, 72_000, 1_500), (.commuter, 4_000, 240), (.coach, 9_000, 700)] {
            let step = 0.05; var last = (distance: 0.0, speed: 0.0), pull = 0.0
            for t in stride(from: step, through: duration, by: step) {
                let now = TrainPhysics.run(t, duration: duration, length: length, style: style)
                XCTAssertGreaterThanOrEqual(now.distance, last.distance)
                XCTAssertEqual((now.distance - last.distance) / step, (now.speed + last.speed) / 2, accuracy: 0.02, "\(style) speed is the rate of the distance")
                let next = (now.speed - last.speed) / step
                XCTAssertLessThan(abs(next), style.acceleration * 1.51, "\(style)")
                XCTAssertLessThan(abs(next - pull) / step, 0.6, "\(style) has no jolt"); pull = next; last = now
            }
            XCTAssertEqual(last.distance, length, accuracy: 0.1); XCTAssertEqual(last.speed, 0, accuracy: 0.01)
        }
        XCTAssertEqual(TrainPhysics.run(30, duration: 30, length: 900, style: .taipei).distance, 900, accuracy: 0.1, "a hurried hop is on time too")
    }
    private func ring(radius: Double, right: Bool, climb: Double = 0) -> (Double) -> VehiclePose? {
        { along in
            let turn = along / radius, side = right ? 1.0 : -1
            // Northbound at 0.
            return VehiclePose(id: "t", coordinate: Coordinate(latitude: 25 + sin(turn) * radius / 111_320, longitude: 121 + side * (1 - cos(turn)) * radius / (111_320 * cos(25 * .pi / 180))),
                               heading: 0, stale: false, traveledDistance: 0, observedAt: Date(), elevation: along * climb)
        }
    }
    func testCarsLeanIntoTheBendAndTakeTheSlope() throws {
        let right = try XCTUnwrap(TrainCarPose.at(0, wheelbase: 14, style: .taipei, on: ring(radius: 300, right: true)))
        let left = try XCTUnwrap(TrainCarPose.at(0, wheelbase: 14, style: .taipei, on: ring(radius: 300, right: false)))
        XCTAssertGreaterThan(right.roll, 2.5); XCTAssertLessThan(right.roll, 4.5); XCTAssertEqual(left.roll, -right.roll, accuracy: 0.05)
        let last = try XCTUnwrap(TrainCarPose.at(0, wheelbase: 14, style: .taipei, reversed: true, on: ring(radius: 300, right: true, climb: 0.03)))
        XCTAssertEqual(last.roll, -right.roll, accuracy: 0.05, "the last car faces back and leans the same way")
        XCTAssertEqual(last.pitch, -1.72, accuracy: 0.05); XCTAssertEqual(last.heading, 180, accuracy: 0.5)
        XCTAssertEqual(try XCTUnwrap(TrainCarPose.at(0, wheelbase: 6, style: .kaohsiungTram, on: ring(radius: 40, right: true))).roll, 0, "streets are level")
        XCTAssertGreaterThan(try XCTUnwrap(TrainCarPose.at(0, wheelbase: 14, style: .tilting, on: ring(radius: 400, right: true))).roll,
                             try XCTUnwrap(TrainCarPose.at(0, wheelbase: 14, style: .express, on: ring(radius: 400, right: true))).roll + 2, "太魯閣 tilts further than 自強")
    }
    /// A report 200 m ahead and one 80 m behind: the train changes speed, but never jumps, reverses or jerks.
    func testCorrectionsAreDrivenNotSlidThrough() {
        for error in [200.0, -80, -300, 40] {
            let start = Date(timeIntervalSince1970: 0), step = 1.0 / 60
            var glide = TrainGlide(TrainTarget(along: 1_000, speed: 15, atPlatform: false, untilDeparture: .infinity), at: start), speed = glide.speed, along = glide.along
            for i in 1...(60 * 90) {
                let t = Double(i) * step
                glide.advance(toward: TrainTarget(along: 1_000 + error + 15 * t, speed: 15, atPlatform: false, untilDeparture: .infinity), at: start + t)
                XCTAssertGreaterThanOrEqual(glide.along, along, "never backwards")
                XCTAssertLessThan(abs(glide.speed - speed) / step, 1.32, "\(error)"); XCTAssertLessThan(glide.speed, 23.1)
                along = glide.along; speed = glide.speed
            }
            XCTAssertEqual(glide.along, 1_000 + error + 15 * 90, accuracy: 2, "\(error) is made up")
        }
    }
    func testDoorsOpenOnlyAtAStandAndShutBeforeLeaving() {
        let start = Date(timeIntervalSince1970: 0), step = 1.0 / 30, brake = 40.0, dwell = 25.0
        func target(_ t: Double) -> TrainTarget {
            if t < brake { let r = TrainPhysics.run(t + 40, duration: 80, length: 1_000, style: .taipei); return TrainTarget(along: r.distance, speed: r.speed, atPlatform: false, untilDeparture: .infinity) }
            if t < brake + dwell { return TrainTarget(along: 1_000, speed: 0, atPlatform: true, untilDeparture: brake + dwell - t) }
            let r = TrainPhysics.run(t - brake - dwell, duration: 80, length: 1_000, style: .taipei); return TrainTarget(along: 1_000 + r.distance, speed: r.speed, atPlatform: false, untilDeparture: .infinity)
        }
        var glide = TrainGlide(target(0), at: start), widest = 0.0
        for i in 1...Int(110 / step) {
            glide.advance(toward: target(Double(i) * step), at: start + Double(i) * step)
            if glide.doors > 0 { XCTAssertLessThan(glide.speed, 0.05); XCTAssertEqual(glide.along, 1_000, accuracy: 3) }
            widest = max(widest, glide.doors)
        }
        XCTAssertEqual(widest, 1); XCTAssertEqual(glide.along, target(110).along, accuracy: 3)
    }
}
