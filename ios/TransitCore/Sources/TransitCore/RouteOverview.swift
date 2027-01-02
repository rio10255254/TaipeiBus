import Foundation

/// Fit a route in the available phone viewport, nearly filling it. A tilted camera
/// foreshortens the far half of the view, so the zoom backs off by exactly that amount.
public struct RouteOverview: Sendable {
    public static let minimumZoom = 5.8
    public static let minimumPreviewHeight = 100.0
    /// Reserve room for endpoint signs without shrinking a short visible map to a thumbnail.
    public static func previewPadding(width: Double, height: Double) -> Double {
        guard width.isFinite, height.isFinite, width > 0, height > 0 else { return 0 }
        return min(32, min(width, height) * 0.1)
    }
    /// The area nearly all of a fleet is in. A handful of buses are always on a mountain or coast line far
    /// from the rest, and framing those too shrank thousands of buses to a smudge. Each side gives up at
    /// most 2% of the points, and only where that brings the view noticeably closer.
    public static func core(of coordinates: [Coordinate]) -> [Coordinate] {
        let points = coordinates.filter { $0.latitude.isFinite && $0.longitude.isFinite }
        guard points.count >= 50 else { return points }
        func range(_ values: [Double]) -> ClosedRange<Double> {
            let sorted = values.sorted(), cut = sorted.count / 50
            let full = sorted[0]...sorted[sorted.count - 1], core = sorted[cut]...sorted[sorted.count - 1 - cut]
            return core.upperBound - core.lowerBound < (full.upperBound - full.lowerBound) * 0.8 ? core : full
        }
        let latitudes = range(points.map(\.latitude)), longitudes = range(points.map(\.longitude))
        return [Coordinate(latitude: latitudes.lowerBound, longitude: longitudes.lowerBound),
                Coordinate(latitude: latitudes.upperBound, longitude: longitudes.upperBound)]
    }
    /// A name standing over one of the points, which has to be on screen whole: half its width to either side.
    public struct Sign: Sendable {
        public let place: Coordinate, halfWidth: Double
        public init(place: Coordinate, halfWidth: Double) { self.place = place; self.halfWidth = halfWidth }
    }
    public let center: Coordinate
    public let zoom: Double

    /// `corner` is the part at the right of the viewport under the map's own buttons, at the top or, with
    /// `cornerIsLow`, at the bottom: no signed place ends up below them.
    public init?(coordinates: [Coordinate], viewportWidth: Double, viewportHeight: Double, pitch: Double = 35, padding: Double = 16,
                 signs: [Sign] = [], corner: (width: Double, height: Double) = (0, 0), cornerIsLow: Bool = false) {
        let points = coordinates.filter { $0.latitude.isFinite && $0.longitude.isFinite &&
            (21...26).contains($0.latitude) && (119...123).contains($0.longitude) }
        guard !points.isEmpty, viewportWidth.isFinite, viewportHeight.isFinite,
              viewportWidth > 0, viewportHeight > 0 else { return nil }
        let projected = points.map(\.mercator)
        let west = projected.map { $0.x }.min()!, east = projected.map { $0.x }.max()!
        let north = projected.map { $0.y }.min()!, south = projected.map { $0.y }.max()!
        var x = (west + east) / 2
        let y = (north + south) / 2
        let edge = padding.isFinite ? max(0,padding) * 2 : 32
        let horizontal = log2(max(80, viewportWidth - edge) / (512 * max(east - west, 0.000001)))
        let vertical = log2(max(80, viewportHeight - edge) / (512 * max(south - north, 0.000001)))
        let tilt = min(60, max(0, pitch.isFinite ? pitch : 0)) * .pi / 180
        let margin = log2(1 / cos(tilt)) + 0.05
        var zoom = min(17.2, max(Self.minimumZoom, min(horizontal, vertical) - margin))
        let names = signs.filter { $0.halfWidth.isFinite && $0.halfWidth > 0 && $0.halfWidth * 2 < viewportWidth }
            .map { (x: $0.place.mercator.x, y: $0.place.mercator.y, half: $0.halfWidth) }
        if !names.isEmpty {
            // Moving the view aside is usually enough; it backs off only when both sides are needed.
            for _ in 0..<160 {
                let scale = 512 * pow(2, zoom)
                let left = names.reduce(west * scale - edge / 2) { min($0, $1.x * scale - $1.half) }
                let right = names.reduce(east * scale + edge / 2) {
                    let below = ($1.y - y) * scale + viewportHeight / 2
                    let covered = corner.width * 2 < viewportWidth &&
                        (cornerIsLow ? viewportHeight - below : below) < corner.height
                    return max($0, $1.x * scale + (covered ? max($1.half, corner.width) : $1.half))
                }
                if right - left <= viewportWidth || zoom <= Self.minimumZoom {
                    let half = viewportWidth / 2, centre = x * scale
                    x = min(max(centre, right - half), max(left + half, right - half)) / scale
                    break
                }
                zoom = max(Self.minimumZoom, zoom - 0.0125)
            }
        }
        self.zoom = zoom
        center = Coordinate(latitude: atan(sinh(.pi * (1 - 2 * y))) * 180 / .pi,
                            longitude: x * 360 - 180)
    }
}
