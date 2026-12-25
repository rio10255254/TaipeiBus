import XCTest
@testable import TransitCore

final class CompactRouteOverviewTests: XCTestCase {
    private func assertFits(_ points: [Coordinate], width: Double, height: Double, file: StaticString = #filePath, line: UInt = #line) throws -> RouteOverview {
        let padding = RouteOverview.previewPadding(width: width, height: height)
        let view = try XCTUnwrap(RouteOverview(coordinates: points, viewportWidth: width, viewportHeight: height, pitch: 0, padding: padding), file: file, line: line)
        let center = view.center.mercator, scale = 512 * pow(2, view.zoom)
        for point in points {
            XCTAssertLessThan(abs(point.mercator.x - center.x) * scale, width / 2, file: file, line: line)
            XCTAssertLessThan(abs(point.mercator.y - center.y) * scale, height / 2, file: file, line: line)
        }
        let xs = points.map { $0.mercator.x }, ys = points.map { $0.mercator.y }
        let utilization = max((xs.max()! - xs.min()!) * scale / width, (ys.max()! - ys.min()!) * scale / height)
        XCTAssertGreaterThan(utilization, 0.72, file: file, line: line)
        return view
    }
    func testRouteUsesTheMapLeftAboveBothCompactSheetSizes() throws {
        let points = [Coordinate(latitude: 25.083, longitude: 121.595), Coordinate(latitude: 25.044, longitude: 121.516)]
        for height in [139.0, 180.0, 270.0] {
            _ = try assertFits(points, width: 378, height: height)
        }
    }
    func testLongRegionalRouteIsNotClippedByThePreviousZoomFloor() throws {
        let points = [Coordinate(latitude: 25.33, longitude: 121.45), Coordinate(latitude: 24.91, longitude: 121.54)]
        let view = try assertFits(points, width: 296, height: 139)
        XCTAssertLessThan(view.zoom, 9)
        XCTAssertGreaterThanOrEqual(view.zoom, RouteOverview.minimumZoom)
    }
    func testPreviewPaddingRemainsBoundedForLargeAndInvalidViewports() {
        XCTAssertEqual(RouteOverview.previewPadding(width: 390, height: 700), 32)
        XCTAssertEqual(RouteOverview.previewPadding(width: 378, height: 180), 18)
        XCTAssertEqual(RouteOverview.previewPadding(width: .nan, height: 180), 0)
    }

    func testCityFramingLeavesOutAHandfulOfFarBuses() throws {
        // An even city fleet keeps every bus in view.
        let city = (0..<50).flatMap { row in (0..<50).map { column in
            Coordinate(latitude: 24.95 + Double(row) * 0.004, longitude: 121.40 + Double(column) * 0.005) } }
        let even = RouteOverview.core(of: city)
        XCTAssertEqual(try XCTUnwrap(even.first), Coordinate(latitude: 24.95, longitude: 121.40))
        XCTAssertEqual(try XCTUnwrap(even.last).longitude, 121.40 + 49 * 0.005, accuracy: 1e-9)
        // Twenty buses on the far coast do not pull the whole view out to them.
        let far = (0..<20).map { Coordinate(latitude: 25.02, longitude: 121.85 + Double($0) * 0.02) }
        let core = RouteOverview.core(of: city + far)
        XCTAssertLessThan(try XCTUnwrap(core.last).longitude, 121.70)
        let near = try XCTUnwrap(RouteOverview(coordinates: core, viewportWidth: 390, viewportHeight: 560, pitch: 0))
        let wide = try XCTUnwrap(RouteOverview(coordinates: city + far, viewportWidth: 390, viewportHeight: 560, pitch: 0))
        XCTAssertGreaterThan(near.zoom, wide.zoom + 1)
        // Too few buses to call any of them an outlier.
        XCTAssertEqual(RouteOverview.core(of: far).count, 20)
    }
}
