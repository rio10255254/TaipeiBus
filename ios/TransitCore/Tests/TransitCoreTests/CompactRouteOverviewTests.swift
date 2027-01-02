import XCTest
@testable import TransitCore

final class CompactRouteOverviewTests: XCTestCase {
    /// The end of a walk stood under the two round buttons at the top right.
    func testAPlaceAtTheTopRightStaysClearOfTheMapButtons() throws {
        let start = Coordinate(latitude: 25.0377, longitude: 121.5600), end = Coordinate(latitude: 25.0413, longitude: 121.5630)
        let width = 369.0, height = 480.0, reach = 68.0
        func spot(_ place: Coordinate, _ view: RouteOverview) -> (x: Double, y: Double) {
            let scale = 512 * pow(2, view.zoom)
            return ((place.mercator.x - view.center.mercator.x) * scale + width / 2, (place.mercator.y - view.center.mercator.y) * scale + height / 2)
        }
        func view(_ from: Coordinate, _ to: Coordinate) throws -> RouteOverview {
            try XCTUnwrap(RouteOverview(coordinates: [from, to], viewportWidth: width, viewportHeight: height, pitch: 0,
                                        signs: [.init(place: to, halfWidth: 24)], corner: (reach, 130)))
        }
        for (east, north) in [(0.0030, 0.0036), (0.0050, 0.0036), (0.0090, 0.0110)] {
            let to = Coordinate(latitude: start.latitude + north, longitude: start.longitude + east), shown = try view(start, to), place = spot(to, shown)
            if place.y < 130 { XCTAssertLessThanOrEqual(place.x, width - reach + 0.5) }
            XCTAssertGreaterThanOrEqual(spot(start, shown).x, 0); XCTAssertLessThanOrEqual(place.x, width)
        }
        // Low on the screen there is nothing to stay clear of.
        let low = try view(end, start), plain = try XCTUnwrap(RouteOverview(coordinates: [end, start], viewportWidth: width, viewportHeight: height, pitch: 0))
        XCTAssertEqual(low.zoom, plain.zoom, accuracy: 0.001)
    }
    /// While routes are compared the location button is low at the right, and the corner above it is the route's to fill.
    func testARouteFillsTheMapBesideTheButtonThatIsReallyThere() throws {
        let width = 378.0, height = 282.0
        let points = [Coordinate(latitude: 25.0837, longitude: 121.5945), Coordinate(latitude: 25.0462, longitude: 121.5175)]
        func view(_ boarding: Coordinate, low: Bool) throws -> (usage: Double, x: Double, y: Double) {
            let shown = try XCTUnwrap(RouteOverview(coordinates: points, viewportWidth: width, viewportHeight: height, pitch: 0,
                padding: RouteOverview.previewPadding(width: width, height: height),
                signs: [.init(place: points[1], halfWidth: 45), .init(place: boarding, halfWidth: 38)], corner: (68, low ? 72 : 130), cornerIsLow: low))
            let scale = 512 * pow(2, shown.zoom)
            return (abs(points[0].mercator.x - points[1].mercator.x) * scale / width,
                    (boarding.mercator.x - shown.center.mercator.x) * scale + width / 2, (boarding.mercator.y - shown.center.mercator.y) * scale + height / 2)
        }
        XCTAssertGreaterThan(try view(points[0], low: true).usage, 0.74)
        XCTAssertLessThan(try view(points[0], low: false).usage, 0.72)
        let corner = try view(.init(latitude: points[1].latitude, longitude: points[0].longitude), low: true)
        if corner.y > height - 72 { XCTAssertLessThanOrEqual(corner.x, width - 68 + 0.5) }
    }
    /// The destination stood at the left side of the screen and lost the first character of its name.
    func testTheDestinationsNameIsWholeOnScreen() throws {
        for (points, width, height) in [
            ([Coordinate(latitude: 25.052, longitude: 121.544), .init(latitude: 25.056, longitude: 121.5365)], 370.0, 420.0),
            ([Coordinate(latitude: 25.052, longitude: 121.544), .init(latitude: 25.0522, longitude: 121.5365)], 370, 420),
            ([Coordinate(latitude: 25.040, longitude: 121.5366), .init(latitude: 25.056, longitude: 121.5365)], 370, 420)] {
            let plain = try XCTUnwrap(RouteOverview(coordinates: points, viewportWidth: width, viewportHeight: height, pitch: 0))
            let view = try XCTUnwrap(RouteOverview(coordinates: points, viewportWidth: width, viewportHeight: height, pitch: 0,
                                                   signs: [.init(place: points[1], halfWidth: 56), .init(place: points[0], halfWidth: 40)]))
            let scale = 512 * pow(2, view.zoom), end = (points[1].mercator.x - view.center.mercator.x) * scale
            XCTAssertLessThanOrEqual(abs(end) + 56, width / 2 + 0.01)
            XCTAssertLessThanOrEqual(abs((points[0].mercator.x - view.center.mercator.x) * scale) + 40, width / 2 + 0.01)
            for point in points {
                XCTAssertLessThanOrEqual(abs(point.mercator.x - view.center.mercator.x) * scale, width / 2 - 15.9)
                XCTAssertLessThanOrEqual(abs(point.mercator.y - view.center.mercator.y) * scale, height / 2 - 15.9)
            }
            XCTAssertGreaterThan(view.zoom, plain.zoom - 0.35, "Room for a name costs little of the map")
        }
    }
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
