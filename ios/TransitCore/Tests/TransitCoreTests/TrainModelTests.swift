import XCTest
@testable import TransitCore

final class TrainModelTests: XCTestCase {
    func testEveryCarFitsItsTrackAndFacesOutward() {
        for style in TrainStyle.allCases {
            let size = style.size
            for model in [style.rawValue * 2, style.rawValue * 2 + 1] {
                let car = TrainModels.car(model), long = model % 2 == 0 ? size.cab : size.middle
                XCTAssertTrue(car.count > 100 && car.count < 6_000 && car.count % 3 == 0, "\(style) \(car.count)")
                XCTAssertTrue(car.allSatisfy { abs(Double($0.x)) < size.width / 2 + 0.05 && abs(Double($0.y)) < long / 2 + 0.12 && $0.z > 0 && Double($0.z) < size.height + 0.4 }, "\(style)")
                XCTAssertTrue(car.allSatisfy { abs($0.nx * $0.nx + $0.ny * $0.ny + $0.nz * $0.nz - 1) < 0.01 }, "\(style)")
                // The winding and the light agree on which side is out.
                for i in stride(from: 0, to: car.count, by: 3) {
                    let (a, b, c) = (car[i], car[i + 1], car[i + 2])
                    let u = SIMD3(b.x - a.x, b.y - a.y, b.z - a.z), v = SIMD3(c.x - a.x, c.y - a.y, c.z - a.z)
                    let n = SIMD3(u.y * v.z - u.z * v.y, u.z * v.x - u.x * v.z, u.x * v.y - u.y * v.x)
                    let area = (n * n).sum().squareRoot()
                    if area > 1e-4 { XCTAssertGreaterThan((n * SIMD3(a.nx + b.nx + c.nx, a.ny + b.ny + c.ny, a.nz + b.nz + c.nz)).sum() / area, 0, "\(style) triangle \(i / 3)") }
                }
            }
        }
    }
    func testCarsFollowEachOtherWithoutOverlap() {
        for style in TrainStyle.allCases {
            let cars = style.cars(), size = style.size
            XCTAssertEqual(cars.count, size.cars); XCTAssertEqual(cars.first!.offset, -cars.last!.offset, accuracy: 0.001)
            XCTAssertTrue(cars.last!.reversed && !cars.first!.reversed)
            for (a, b) in zip(cars, cars.dropFirst()) {
                XCTAssertEqual(a.offset - b.offset, ((a.model % 2 == 0 ? size.cab : size.middle) + (b.model % 2 == 0 ? size.cab : size.middle)) / 2, accuracy: 0.001)
            }
        }
        XCTAssertEqual(TrainStyle.taipei.length(), 141); XCTAssertEqual(TrainStyle.taipei.cars(3).count, 3)
    }
    func testEachSystemHasItsOwnTrain() {
        let lines = ["metro:TRTC:R": TrainStyle.taipei, "metro:TRTC:BR": .wenhu, "metro:NTMC:Y": .circular, "metro:NTMC:LB": .sanying,
                     "metro:KRTC:O": .kaohsiung, "metro:KLRT:C": .kaohsiungTram, "metro:TMRT:G": .taichung,
                     "metro:TYMC:A": .airportCommuter, "metro:TYMC:AE": .airportExpress, "metro:NTDLRT:V": .danhai, "metro:NTALRT:K": .ankeng]
        for (line, style) in lines { XCTAssertEqual(TrainStyle.of(lineID: line), style, line) }
        XCTAssertEqual(TrainStyle.of(lineID: "rail:THSR", kind: .hsr), .highSpeed)
        XCTAssertEqual(TrainStyle.of(lineID: "rail:TRA", kind: .local), .commuter)
    }
    /// Writes the cars out for a look at them, when asked to.
    func testExportForPictures() throws {
        guard let path = ProcessInfo.processInfo.environment["TRAIN_MODELS"] else { throw XCTSkip("Only for pictures") }
        var text = ""
        for model in 0..<TrainModels.count {
            for v in TrainModels.car(model) { text += "\(model) \(v.x) \(v.y) \(v.z) \(v.nx) \(v.ny) \(v.nz) \(v.r) \(v.g) \(v.b) \(v.material)\n" }
        }
        try text.write(toFile: path, atomically: true, encoding: .utf8)
        let trains = TrainStyle.allCases.map { "\($0) \($0.rawValue) " + $0.cars().map { "\($0.offset),\($0.model),\($0.reversed)" }.joined(separator: " ") }
        try trains.joined(separator: "\n").write(toFile: path + ".trains", atomically: true, encoding: .utf8)
    }
}
