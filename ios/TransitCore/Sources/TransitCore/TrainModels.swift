import Foundation

/// The rolling stock of each system, drawn from its real length, width, face and colours.
/// A train is built of cars: a driving car at either end and middle cars between, so it bends along its track.
public enum TrainStyle: Int, CaseIterable, Sendable {
    case taipei, wenhu, circular, sanying, kaohsiung, kaohsiungTram, taichung
    case highSpeed, express3000, tilting, express, commuter, coach
    case airportCommuter, airportExpress, danhai, ankeng
    /// Low-floor trams in short sections, 台灣車輛's and CAF's alike.
    var isTram: Bool { self == .kaohsiungTram || self == .danhai || self == .ankeng }

    public static func of(lineID: String, kind: RailTrainKind? = nil) -> TrainStyle {
        switch kind {
        case .hsr?: return .highSpeed
        case .emu3000?: return .express3000
        case .taroko?, .puyuma?: return .tilting
        case .tzeChiang?: return .express
        case .chuKuang?, .fuHsing?, .ordinary?: return .coach
        case .fast?, .local?: return .commuter
        case nil: break
        }
        if lineID.hasSuffix("TRTC:BR") { return .wenhu }
        if lineID.contains(":TRTC:") { return .taipei }
        if lineID.hasSuffix("NTMC:Y") { return .circular }
        if lineID.hasSuffix("NTMC:LB") { return .sanying }
        if lineID.hasSuffix("TYMC:AE") { return .airportExpress }
        if lineID.contains(":TYMC:") { return .airportCommuter }
        if lineID.contains(":NTDLRT:") { return .danhai }
        if lineID.contains(":NTALRT:") { return .ankeng }
        if lineID.contains(":KLRT:") { return .kaohsiungTram }
        if lineID.contains(":TMRT:") { return .taichung }
        return lineID.contains(":KRTC:") ? .kaohsiung : .taipei
    }
    /// Metres; `pitch` counts a car with its share of the gangway.
    public struct Size: Sendable {
        public let cars: Int, cab: Double, middle: Double, width: Double, height: Double
    }
    public var size: Size {
        switch self {
        case .taipei: .init(cars: 6, cab: 23.5, middle: 23.5, width: 3.18, height: 3.7)
        case .wenhu: .init(cars: 4, cab: 13.8, middle: 13.8, width: 2.54, height: 3.53)
        case .circular: .init(cars: 4, cab: 17.1, middle: 17.1, width: 2.65, height: 3.6)
        case .sanying: .init(cars: 2, cab: 20, middle: 20, width: 2.65, height: 3.6)
        case .kaohsiung: .init(cars: 3, cab: 21.95, middle: 21.56, width: 3.15, height: 3.7)
        case .kaohsiungTram: .init(cars: 5, cab: 8.4, middle: 5.8, width: 2.65, height: 3.55)
        case .airportCommuter: .init(cars: 4, cab: 20.78, middle: 20.25, width: 3.03, height: 3.75)
        case .airportExpress: .init(cars: 5, cab: 20.78, middle: 20.25, width: 3.03, height: 3.75)
        case .danhai, .ankeng: .init(cars: 5, cab: 8.3, middle: 6, width: 2.65, height: 3.6)
        case .taichung: .init(cars: 2, cab: 22.17, middle: 22.17, width: 2.98, height: 3.78)
        case .highSpeed: .init(cars: 12, cab: 27, middle: 25, width: 3.38, height: 3.65)
        case .express3000: .init(cars: 12, cab: 20.6, middle: 19.9, width: 2.87, height: 3.85)
        case .tilting: .init(cars: 8, cab: 21.6, middle: 20.3, width: 2.85, height: 3.6)
        case .express: .init(cars: 8, cab: 20.3, middle: 20.3, width: 2.87, height: 3.75)
        case .commuter: .init(cars: 8, cab: 21.5, middle: 20.3, width: 2.9, height: 3.85)
        case .coach: .init(cars: 8, cab: 17, middle: 20.2, width: 2.85, height: 3.75)
        }
    }
    /// Where each car of a train of `count` cars stands: its middle in metres ahead of the train's middle.
    public func cars(_ count: Int? = nil) -> [(offset: Double, model: Int, reversed: Bool)] {
        let size = size, count = max(2, count ?? size.cars), total = length(count)
        var front = total / 2
        return (0..<count).map { i in
            let end = i == 0 || i == count - 1, long = end ? size.cab : size.middle
            defer { front -= long }
            return (front - long / 2, rawValue * 2 + (end ? 0 : 1), i == count - 1)
        }
    }
    public func length(_ count: Int? = nil) -> Double {
        let count = max(2, count ?? size.cars); return size.cab * 2 + size.middle * Double(count - 2)
    }
}

public enum TrainModels {
    public typealias Vertex = MetroStructureMesh.Vertex
    public typealias Ink = (Float, Float, Float)
    /// Two models a style, driving car then middle car, in metres: right, forward and up from the rails.
    /// Triangles run anticlockwise seen from outside, body first and what stands proud of it after.
    /// Materials: 0 paint, 1 glass, 2 matte, 3 lamps, 5 the windows and doorways of the lit saloon.
    public static func car(_ model: Int) -> [Vertex] {
        guard let style = TrainStyle(rawValue: model / 2) else { return [] }
        var car = Car(style: style, cab: model % 2 == 0)
        car.build()
        return car.vertices
    }
    public static let count = TrainStyle.allCases.count * 2
}

private struct Car {
    typealias Ink = TrainModels.Ink
    typealias P = SIMD3<Double>
    let style: TrainStyle, cab: Bool
    let half: Double, top: Double, floor: Double
    /// The body's two ends; a driving car's face stands beyond `front`.
    let back: Double, front: Double, nose: Double, gap: Double
    var vertices: [TrainModels.Vertex] = []

    static let steel: Ink = (0.87, 0.89, 0.91), white: Ink = (1.0, 1.0, 1.0), glass: Ink = (0.15, 0.18, 0.22)
    static let black: Ink = (0.12, 0.13, 0.15), under: Ink = (0.25, 0.26, 0.28), roofGrey: Ink = (0.66, 0.68, 0.70)

    init(style: TrainStyle, cab: Bool) {
        self.style = style; self.cab = cab
        let size = style.size
        gap = style.isTram ? 0.35 : style == .highSpeed ? 0.3 : 0.55
        half = size.width / 2; top = size.height; floor = style.isTram ? 0.28 : style == .highSpeed ? 0.42 : style == .wenhu ? 0.62 : 0.85
        let long = (cab ? size.cab : size.middle)
        back = -long / 2 + gap / 2
        let ahead: Double = switch style {
        case .highSpeed: 9.6
        case .express3000: 3.6
        case .tilting: 3.2
        case .circular, .sanying: 1.7
        case .taichung, .kaohsiungTram, .danhai, .ankeng: 1.5
        case .airportCommuter, .airportExpress: 1.2
        case .commuter: 0.9
        case .taipei, .kaohsiung: 0.8
        case .wenhu: 0.35
        case .express, .coach: 0.4
        }
        nose = cab ? ahead : 0
        front = long / 2 - (cab ? nose : gap / 2)
    }

    // MARK: Paint

    /// Colour of the body at a height, `ahead` running 0 to 1 along the nose.
    func paint(_ z: Double, ahead t: Double, roof: Bool) -> Ink {
        let steel = Self.steel, white = Self.white, black = Self.black
        switch style {
        case .taipei:
            let blue: Ink = (0.10, 0.31, 0.62)
            if t > 0, z > 1.75 { return roof && t < 0.4 ? steel : black }
            return roof ? (0.78, 0.80, 0.82) : z > 1.18 && z < 1.52 ? blue : steel
        case .wenhu:
            return z < 1.45 ? (0.10, 0.37, 0.68) : z < 1.60 ? (0.42, 0.70, 0.52) : white
        case .circular:
            let yellow: Ink = (0.99, 0.80, 0.08)
            return z > 3.02 ? yellow : t > 0.25 && z > 1.5 ? yellow : white
        case .sanying:
            let blue: Ink = (0.36, 0.74, 0.88)
            return z > 3.02 && !roof || z < 1.30 || t > 0.25 && z > 1.5 && !roof ? blue : white
        case .kaohsiung:
            let green: Ink = (0.08, 0.62, 0.50)
            if t > 0 { return z > 3.0 || z > 1.18 && z < 1.62 ? green : steel }
            return roof ? (0.76, 0.78, 0.80) : steel
        case .kaohsiungTram:
            let green: Ink = (0.07, 0.30, 0.25)
            return t > 0.35 && z > 1.5 ? green : z > 3.05 && !roof ? green : roof ? (0.88, 0.90, 0.89) : white
        case .airportCommuter, .airportExpress:
            // Named after the whistling thrush: the ordinary train in blue, the express in purple.
            let colour: Ink = style == .airportCommuter ? (0.00, 0.34, 0.72) : (0.48, 0.24, 0.64)
            if t > 0.3 { return z > 1.6 ? black : z > 1.1 ? colour : steel }
            return roof ? (0.77, 0.79, 0.81) : z > 3.05 || z > 1.16 && z < 1.58 ? colour : steel
        case .danhai:
            let water: Ink = (0.20, 0.62, 0.82)
            return t > 0.35 && z > 1.5 || z > 3.05 && !roof ? water : roof ? (0.88, 0.90, 0.91) : z < 1.02 ? water : white
        case .ankeng:
            let olive: Ink = (0.62, 0.57, 0.37)
            return t > 0.35 && z > 1.5 || z > 3.05 && !roof ? olive : roof ? (0.89, 0.89, 0.88) : z < 1.02 ? olive : white
        case .taichung:
            let green: Ink = (0.49, 0.74, 0.12)
            if t > 0.3 { return z > 3.1 ? black : z > 1.2 ? (t > 0.75 ? black : green) : white }
            return z > 3.02 && !roof ? green : z < 1.28 && z > 1.12 ? green : roof ? (0.80, 0.82, 0.83) : steel
        case .highSpeed:
            let orange: Ink = (0.94, 0.45, 0.12)
            return z < 1.10 ? (0.80, 0.81, 0.82) : z < 1.52 ? orange : z < 1.62 ? (0.30, 0.30, 0.32) : white
        case .express3000:
            return t > 0.22 && z > 1.45 ? black : white
        case .tilting:
            return z > 1.2 && z < 1.62 ? (0.80, 0.13, 0.16) : t > 0.35 && z < 1.2 ? (0.80, 0.13, 0.16) : white
        case .express:
            return roof ? Self.roofGrey : z > 1.2 && z < 1.62 ? (0.93, 0.45, 0.14) : white
        case .commuter:
            let green: Ink = (0.50, 0.80, 0.18)
            if t > 0.35, z > 1.3 { return black }
            return roof ? Self.roofGrey : z > 1.18 && z < 1.60 ? green : steel
        case .coach:
            return cab ? (roof ? Self.roofGrey : z > 1.35 && z < 1.75 ? white : (0.90, 0.42, 0.12)) :
                roof ? Self.roofGrey : z > 2.95 || z < 1.35 ? (0.84, 0.34, 0.12) : (0.93, 0.87, 0.74)
        }
    }

    // MARK: Shapes

    mutating func triangle(_ a: P, _ b: P, _ c: P, _ na: P, _ nb: P, _ nc: P, _ ink: Ink, _ material: Float) {
        for (p, n) in [(a, na), (b, nb), (c, nc)] {
            vertices.append(.init(x: Float(p.x), y: Float(p.y), z: Float(p.z), nx: Float(n.x), ny: Float(n.y), nz: Float(n.z),
                                  r: ink.0, g: ink.1, b: ink.2, material: material))
        }
    }
    static func cross(_ a: P, _ b: P) -> P { P(a.y * b.z - a.z * b.y, a.z * b.x - a.x * b.z, a.x * b.y - a.y * b.x) }
    static func unit(_ a: P) -> P { let l = (a * a).sum().squareRoot(); return l > 1e-9 ? a / l : P(0, 0, 1) }
    /// A flat polygon facing `out`, whichever way its corners run.
    mutating func plate(_ points: [P], out: P, _ ink: Ink, _ material: Float = 0) {
        guard points.count >= 3 else { return }
        var n = P.zero
        for i in 1..<(points.count - 1) { n += Self.cross(points[i] - points[0], points[i + 1] - points[0]) }
        n = Self.unit(n)
        let forward = (n * out).sum() >= 0, normal = forward ? n : -n
        for i in 1..<(points.count - 1) {
            triangle(points[0], points[forward ? i : i + 1], points[forward ? i + 1 : i], normal, normal, normal, ink, material)
        }
    }
    mutating func box(x: ClosedRange<Double>, y: ClosedRange<Double>, z: ClosedRange<Double>, _ ink: Ink, bottom: Bool = false) {
        let (a, b, c, d, e, f) = (x.lowerBound, x.upperBound, y.lowerBound, y.upperBound, z.lowerBound, z.upperBound)
        if bottom { plate([P(a, c, e), P(b, c, e), P(b, d, e), P(a, d, e)], out: P(0, 0, -1), ink, 2) }
        plate([P(a, c, e), P(b, c, e), P(b, c, f), P(a, c, f)], out: P(0, -1, 0), ink, 2)
        plate([P(a, d, e), P(b, d, e), P(b, d, f), P(a, d, f)], out: P(0, 1, 0), ink, 2)
        plate([P(a, c, e), P(a, d, e), P(a, d, f), P(a, c, f)], out: P(-1, 0, 0), ink, 2)
        plate([P(b, c, e), P(b, d, e), P(b, d, f), P(b, c, f)], out: P(1, 0, 0), ink, 2)
        plate([P(a, c, f), P(b, c, f), P(b, d, f), P(a, d, f)], out: P(0, 0, 1), ink, 2)
    }
    /// Heights where the paint changes: each needs an edge of its own.
    var bands: [Double] {
        switch style {
        case .taipei: return [1.18, 1.52, 1.75]
        case .wenhu: return [1.45, 1.60]
        case .circular: return [1.5, 3.02]
        case .sanying: return [1.30, 1.5, 3.02]
        case .kaohsiung: return [1.18, 1.62, 3.0]
        case .kaohsiungTram: return [1.5]
        case .danhai, .ankeng: return [1.02, 1.5, 3.05]
        case .airportCommuter, .airportExpress: return [1.16, 1.58, 3.05]
        case .taichung: return [1.12, 1.28, 3.02]
        case .highSpeed: return [1.10, 1.52, 1.62, 2.3]
        case .express3000: return [1.45, 2.3]
        case .tilting, .express: return [1.2, 1.62]
        case .commuter: return [1.18, 1.3, 1.60]
        case .coach: return [1.35, 1.75, 2.95]
        }
    }
    /// The body's outline from the lower right edge over the roof to the lower left, as (across, height, roof).
    func section() -> [(x: Double, z: Double, roof: Bool)] {
        let shoulder = top - (style == .highSpeed ? 0.75 : 0.55)
        var right: [(x: Double, z: Double, roof: Bool)] = [(half * 0.93, floor, false), (half, floor + 0.22, false)]
        right += bands.filter { $0 < shoulder - 0.02 }.map { (half, $0, false) }
        right += [(half, shoulder, false), (half * 0.975, top - 0.32, false), (half * 0.88, top - 0.13, true), (half * 0.66, top - 0.03, true), (0, top, true)]
        return right + right.dropLast().reversed().map { (-$0.x, $0.z, $0.roof) }
    }
    /// The nose at `t` of its length: how much of the width and height is left there.
    func taper(_ t: Double) -> (width: Double, top: Double, bottom: Double) {
        func ease(_ from: Double, _ power: Double) -> Double { let u = max(0, (t - from) / (1 - from)); return pow(u, power) }
        switch style {
        case .highSpeed:
            // 700 系: a long flat bill under a rounded windscreen.
            let drop = t < 0.42 ? 0.22 * ease(0, 2) / pow(0.42, 2) : 0.22 + (t - 0.42) / 0.58 * 0.40 + 0.10 * pow((t - 0.42) / 0.58, 3)
            return (1 - 0.10 * t * t - 0.42 * pow(t, 7), 1 - drop, floor - 0.12 * t)
        case .express3000: return (1 - 0.05 * t - 0.30 * pow(t, 3), 1 - 0.10 * t - 0.42 * pow(t, 2.4), floor - 0.35 * t)
        case .tilting: return (1 - 0.06 * t - 0.26 * pow(t, 3), 1 - 0.12 * t - 0.30 * pow(t, 2), floor - 0.35 * t)
        case .circular, .sanying: return (1 - 0.04 * t - 0.12 * pow(t, 3), 1 - 0.04 * t - 0.20 * pow(t, 2.5), floor - 0.30 * t)
        case .airportCommuter, .airportExpress: return (1 - 0.04 * t - 0.10 * pow(t, 3), 1 - 0.03 * t - 0.12 * pow(t, 2.5), floor - 0.30 * t)
        case .taichung, .kaohsiungTram, .danhai, .ankeng: return (1 - 0.03 * t - 0.12 * pow(t, 3), 1 - 0.03 * t - 0.16 * pow(t, 2.5), floor - (style == .taichung ? 0.35 : 0.05) * t)
        case .commuter: return (1 - 0.02 * t - 0.10 * pow(t, 3), 1 - 0.02 * t - 0.06 * pow(t, 2), floor - 0.35 * t)
        case .taipei, .kaohsiung: return (1 - 0.05 * t, 1 - 0.025 * t, floor - 0.25 * t)
        case .wenhu, .express, .coach: return (1 - 0.04 * t, 1 - 0.03 * t, floor - 0.1 * t)
        }
    }
    /// How far the face leans back above its waist, in metres at the roof.
    var lean: Double {
        switch style {
        case .highSpeed: 0
        case .express3000, .tilting: 0.5
        case .circular, .sanying, .taichung, .kaohsiungTram, .danhai, .ankeng, .airportCommuter, .airportExpress: 0.75
        case .commuter: 0.35
        case .taipei, .kaohsiung: 0.38
        default: 0.12
        }
    }
    func surface(_ point: (x: Double, z: Double, roof: Bool), _ t: Double) -> P {
        let shape = taper(t), tall = top * shape.top, share = (point.z - floor) / (top - floor)
        let z = shape.bottom + share * (tall - shape.bottom)
        let backward = lean * t * max(0, min(1, (point.z - 1.5) / (top - 1.5)))
        return P(point.x * shape.width, front + nose * t - backward, z)
    }
    /// Where the face stands at a height, for what is mounted on it.
    func face(_ x: Double, _ z: Double, proud: Double = 0.025) -> P {
        let shape = taper(1), share = (z - floor) / (top - floor)
        let y = front + nose - lean * max(0, min(1, (z - 1.5) / (top - 1.5)))
        return P(x * shape.width, y + proud, shape.bottom + share * (top * shape.top - shape.bottom))
    }
    /// Rings of the outline joined into a skin, lit as one smooth surface.
    mutating func skin(_ rings: [(points: [P], ahead: Double)], _ outline: [(x: Double, z: Double, roof: Bool)], glazed: ((Double, Double, Double) -> Bool)? = nil) {
        let columns = outline.count
        func normal(_ i: Int, _ j: Int) -> P {
            let across = rings[i].points[min(columns - 1, j + 1)] - rings[i].points[max(0, j - 1)]
            let along = rings[min(rings.count - 1, i + 1)].points[j] - rings[max(0, i - 1)].points[j]
            return Self.unit(Self.cross(along, across))
        }
        for i in 0..<(rings.count - 1) {
            for j in 0..<(columns - 1) {
                let a = rings[i].points[j], b = rings[i + 1].points[j], c = rings[i + 1].points[j + 1], d = rings[i].points[j + 1]
                let z = (outline[j].z + outline[j + 1].z) / 2, x = (outline[j].x + outline[j + 1].x) / 2, t = (rings[i].ahead + rings[i + 1].ahead) / 2
                let glass = glazed?(x, z, t) ?? false
                let ink = glass ? Self.glass : paint(z, ahead: t, roof: outline[j].roof && outline[j + 1].roof)
                let na = normal(i, j), nb = normal(i + 1, j), nc = normal(i + 1, j + 1), nd = normal(i, j + 1)
                triangle(a, b, c, na, nb, nc, ink, glass ? 1 : 0); triangle(a, c, d, na, nc, nd, ink, glass ? 1 : 0)
            }
        }
    }
    /// The same on both sides: a panel just proud of the body.
    mutating func side(_ y: ClosedRange<Double>, _ z: ClosedRange<Double>, _ ink: Ink, cabin: Bool = false, proud: Double = 0.02, slide: Double = 0) {
        let start = vertices.count
        for s in [-1.0, 1] {
            let x = s * (half + proud)
            plate([P(x, y.lowerBound, z.lowerBound), P(x, y.upperBound, z.lowerBound), P(x, y.upperBound, z.upperBound), P(x, y.lowerBound, z.upperBound)],
                  out: P(s, 0, 0), ink, cabin ? 5 : 0)
        }
        if slide != 0 { for i in start..<vertices.count { vertices[i].slide = Float(slide) } }
    }
    /// A polygon on the face: the corners of its right half round to the middle at the top, then the middle at
    /// the bottom, and any that follow it; the left half mirrors them.
    mutating func mask(_ corners: [(Double, Double)], _ ink: Ink, glass: Bool = false, proud: Double = 0.03) {
        guard let above = corners.firstIndex(where: { $0.0 == 0 }), corners.count > above + 1 else { return }
        let right = Array(corners[(above + 2)...] + corners[..<above])
        let all = [corners[above + 1]] + right + [corners[above]] + right.reversed().map { (-$0.0, $0.1) }
        plate(all.map { face($0.0, $0.1, proud: proud) }, out: P(0, 1, 0), ink, glass ? 1 : 0)
    }
    mutating func lamps(x: Double, z: Double, width: Double = 0.34, height: Double = 0.17, proud: Double = 0.05) {
        for s in [-1.0, 1] {
            let points = [(s * x - width / 2, z), (s * x + width / 2, z), (s * x + width / 2, z + height), (s * x - width / 2, z + height)]
            plate(points.map { face($0.0, $0.1, proud: proud) }, out: P(0, 1, 0), (1, 0.98, 0.90), 3)
        }
    }

    // MARK: Building

    mutating func build() {
        let outline = section()
        // Running gear, hidden behind skirts on the trams and the high-speed trains.
        let long = front - back
        if style.isTram || style == .highSpeed {
            box(x: -half * 0.86...half * 0.86, y: back + 0.3...front - 0.1, z: 0.12...floor + 0.1, Self.under)
        } else {
            box(x: -half * 0.80...half * 0.80, y: back + long * 0.36...front - long * 0.34, z: 0.42...floor + 0.05, Self.under)
            for y in [back + long * 0.17, front - long * 0.15] {
                box(x: -half * 0.84...half * 0.84, y: y - 1.45...y + 1.45, z: 0.10...floor + 0.05, (0.19, 0.20, 0.22))
            }
        }
        // The way through to the next car.
        let gangway = half * 0.62, reach = gap / 2 + 0.02
        box(x: -gangway...gangway, y: back - reach...back + 0.05, z: floor + 0.1...top - 0.75, Self.black)
        if !cab { box(x: -gangway...gangway, y: front - 0.05...front + reach, z: floor + 0.1...top - 0.75, Self.black) }

        let ends = [back, front].map { y in (points: outline.map { P($0.x, y, $0.z) }, ahead: 0.0) }
        skin(ends, outline)
        plate(ends[0].points, out: P(0, -1, 0), (0.45, 0.47, 0.50), 2)
        if cab { buildNose(outline) } else { plate(ends[1].points, out: P(0, 1, 0), (0.45, 0.47, 0.50), 2) }
        buildSides()
        buildRoof()
    }

    private mutating func buildNose(_ outline: [(x: Double, z: Double, roof: Bool)]) {
        let steps = style == .highSpeed ? 16 : [.express3000, .tilting].contains(style) ? 10 : nose > 1 ? 6 : 3
        let rings = (0...steps).map { i -> (points: [P], ahead: Double) in
            let t = Double(i) / Double(steps); return (outline.map { surface($0, t) }, t)
        }
        // On the long noses the windscreen is part of the skin; the others carry theirs on a flat face.
        let bill = style == .highSpeed
        let long = style == .express3000 || style == .tilting
        func windscreen(_ x: Double, _ z: Double, _ t: Double) -> Bool {
            if bill { return t > 0.24 && t < 0.46 && z > 2.9 && abs(x) < 1.55 }
            return t > 0.32 && t < 0.92 && z > 2.75 && abs(x) < 1.35
        }
        skin(rings, outline, glazed: bill || long ? windscreen : nil)
        let tip = rings.last!.points
        plate(tip, out: P(0, 1, 0), bill || style == .sanying ? Self.white : paint(style == .wenhu ? 2 : 1, ahead: 1, roof: false))
        buildFace()
    }

    private mutating func buildFace() {
        let w = half
        switch style {
        case .taipei:
            mask([(w * 0.95, 1.18), (w * 0.95, 1.46), (0, 1.46), (0, 1.18)], (0.10, 0.31, 0.62))
            mask([(w * 0.95, 1.72), (w * 0.95, 3.30), (w * 0.72, 3.58), (0, 3.62), (0, 1.52)], Self.black, proud: 0.04)
            for s in [-1.0, 1] { pane(s * w * 0.62, 0.62, 1.95...3.10) }
            pane(0, 0.72, 1.75...3.10); lamps(x: w * 0.68, z: 1.50)
        case .kaohsiung:
            mask([(w * 0.96, 1.12), (w * 0.96, 1.42), (0, 1.22), (0, 0.92)], (0.08, 0.62, 0.50))
            mask([(w * 0.96, 3.10), (w * 0.94, 3.42), (w * 0.7, 3.60), (0, 3.64), (0, 3.10)], (0.08, 0.62, 0.50))
            mask([(w * 0.95, 1.72), (w * 0.95, 3.12), (0, 3.12), (0, 1.52)], Self.black, proud: 0.04)
            for s in [-1.0, 1] { pane(s * w * 0.67, 0.72, 1.85...3.0) }
            pane(0, 0.84, 1.55...3.05); lamps(x: w * 0.76, z: 1.20)
        case .wenhu:
            mask([(w * 0.96, 0.80), (w * 0.96, 1.36), (0, 1.36), (0, 0.80)], (0.10, 0.37, 0.68))
            mask([(w * 0.78, 1.95), (w * 0.88, 2.15), (w * 0.88, 3.02), (w * 0.76, 3.20), (0, 3.22), (0, 1.95)], Self.glass, glass: true, proud: 0.05)
            lamps(x: w * 0.62, z: 1.58, width: 0.42)
        case .circular, .sanying:
            mask([(w * 0.74, 1.66), (w * 0.91, 2.00), (w * 0.92, 3.12), (w * 0.78, 3.42), (0, 3.48), (0, 1.66)], Self.glass, glass: true, proud: 0.05)
            lamps(x: w * 0.76, z: 1.34, width: 0.46, height: 0.2)
        case .taichung:
            mask([(w * 0.93, 1.72), (w * 0.95, 3.12), (w * 0.78, 3.48), (0, 3.56), (0, 1.30), (w * 0.45, 1.36)], Self.black, proud: 0.04)
            mask([(w * 0.80, 1.98), (w * 0.84, 3.05), (w * 0.70, 3.24), (0, 3.28), (0, 1.90)], Self.glass, glass: true, proud: 0.06)
            lamps(x: w * 0.80, z: 1.30, width: 0.26, height: 0.32)
        case .airportCommuter, .airportExpress:
            mask([(w * 0.90, 1.70), (w * 0.94, 2.05), (w * 0.93, 3.15), (w * 0.76, 3.46), (0, 3.54), (0, 1.58)], Self.black, proud: 0.04)
            mask([(w * 0.78, 1.95), (w * 0.83, 2.20), (w * 0.82, 3.02), (w * 0.68, 3.22), (0, 3.26), (0, 1.90)], Self.glass, glass: true, proud: 0.06)
            lamps(x: w * 0.76, z: 1.34, width: 0.42, height: 0.2)
        case .kaohsiungTram, .danhai, .ankeng:
            mask([(w * 0.84, 1.30), (w * 0.92, 1.60), (w * 0.92, 3.10), (w * 0.72, 3.40), (0, 3.44), (0, 1.30)], Self.black, proud: 0.04)
            mask([(w * 0.80, 1.55), (w * 0.84, 2.92), (0, 2.96), (0, 1.55)], Self.glass, glass: true, proud: 0.06)
            lamps(x: w * 0.72, z: 1.02, width: 0.36)
        case .commuter:
            mask([(w * 0.74, 1.42), (w * 0.93, 1.80), (w * 0.93, 3.30), (w * 0.78, 3.60), (0, 3.66), (0, 1.42)], Self.black, proud: 0.04)
            mask([(w * 0.70, 2.10), (w * 0.82, 2.35), (w * 0.82, 3.12), (0, 3.18), (0, 2.10)], Self.glass, glass: true, proud: 0.06)
            lamps(x: w * 0.74, z: 1.86, width: 0.30); lamps(x: w * 0.55, z: 3.32, width: 0.24, height: 0.15, proud: 0.07)
        case .express, .coach:
            mask([(w * 0.86, 2.25), (w * 0.86, 3.12), (0, 3.16), (0, 2.25)], Self.glass, glass: true, proud: 0.05)
            lamps(x: w * 0.66, z: 1.42)
        case .express3000, .tilting:
            lamps(x: w * 0.72, z: 1.62, width: 0.34, height: 0.24, proud: 0.03)
        case .highSpeed:
            for s in [-1.0, 1] {
                func on(_ t: Double, _ x: Double, _ z: Double) -> P { surface((s * x * w, z, false), t) + P(0, 0.02, 0.03) }
                plate([on(0.50, 0.975, top - 0.32), on(0.62, 0.975, top - 0.32), on(0.60, 0.88, top - 0.13), on(0.50, 0.88, top - 0.13)],
                      out: P(s * 0.4, 0.3, 1), (1, 0.98, 0.90), 3)
            }
        }
    }
    private mutating func pane(_ x: Double, _ width: Double, _ z: ClosedRange<Double>) {
        let points = [(x - width / 2, z.lowerBound), (x + width / 2, z.lowerBound), (x + width / 2, z.upperBound), (x - width / 2, z.upperBound)]
        plate(points.map { face($0.0, $0.1, proud: 0.06) }, out: P(0, 1, 0), (0.27, 0.32, 0.38), 1)
    }

    private mutating func buildSides() {
        let long = front - back
        /// Doors along the car as shares of its length, their width, and where glass starts and ends.
        struct Plan { var doors: [Double], width: Double, ink: Ink, sill: Double, head: Double }
        let plan: Plan = switch style {
        case .taipei: Plan(doors: [0.12, 0.373, 0.627, 0.88], width: 1.7, ink: (0.70, 0.72, 0.75), sill: 1.80, head: 2.85)
        case .kaohsiung: Plan(doors: [0.12, 0.373, 0.627, 0.88], width: 1.7, ink: (0.66, 0.69, 0.71), sill: 1.75, head: 2.88)
        case .wenhu: Plan(doors: [0.27, 0.73], width: 1.7, ink: (0.93, 0.94, 0.95), sill: 1.68, head: 2.95)
        case .circular, .sanying: Plan(doors: [0.2, 0.5, 0.8], width: 1.6, ink: (0.86, 0.88, 0.89), sill: 1.70, head: 2.88)
        case .taichung: Plan(doors: [0.12, 0.37, 0.63, 0.88], width: 1.6, ink: (0.70, 0.72, 0.74), sill: 1.72, head: 2.92)
        case .airportCommuter, .airportExpress: Plan(doors: [0.18, 0.5, 0.82], width: 1.5, ink: (0.70, 0.72, 0.74), sill: 1.76, head: 2.90)
        case .kaohsiungTram, .danhai, .ankeng:
            Plan(doors: cab ? [0.62] : [0.5], width: 1.5, ink: style == .danhai ? (0.12, 0.44, 0.62) : style == .ankeng ? (0.45, 0.41, 0.26) : (0.07, 0.30, 0.25), sill: 1.15, head: 2.98)
        case .commuter: Plan(doors: [0.16, 0.5, 0.84], width: 1.5, ink: (0.68, 0.70, 0.73), sill: 1.80, head: 2.80)
        case .highSpeed: Plan(doors: cab ? [0.05] : [0.04, 0.96], width: 0.9, ink: (0.90, 0.91, 0.91), sill: 1.95, head: 2.55)
        case .express3000, .tilting, .express: Plan(doors: cab ? [0.07] : [0.06, 0.94], width: 0.9, ink: (0.86, 0.87, 0.88), sill: 1.85, head: 2.65)
        case .coach: Plan(doors: cab ? [] : [0.05, 0.95], width: 0.9, ink: (0.60, 0.26, 0.12), sill: 1.85, head: 2.70)
        }
        let doors = plan.doors, doorWidth = plan.width, door = plan.ink, sill = plan.sill, head = plan.head
        let places = doors.map { back + $0 * long }
        // Windows fill what is left between the doors, in panes of the system's own rhythm.
        if style == .coach && cab { return side(front - 1.6...front - 0.5, 2.2...3.0, Self.glass, cabin: true) }
        let pane: Double, gap: Double
        switch style {
        case .highSpeed: (pane, gap) = (0.62, 0.42)
        case .express3000, .tilting, .express, .coach: (pane, gap) = (1.15, 0.5)
        case .commuter: (pane, gap) = (1.3, 0.25)
        case .kaohsiungTram, .danhai, .ankeng: (pane, gap) = (1.9, 0.06)
        default: (pane, gap) = (1.45, 0.14)
        }
        var edges = [back + 0.45]
        for y in places { edges += [y - doorWidth / 2 - 0.28, y + doorWidth / 2 + 0.28] }
        edges.append(front - (cab ? 0.35 : 0.45))
        for k in stride(from: 0, to: edges.count - 1, by: 2) {
            let room = edges[k + 1] - edges[k]
            guard room > 0.55 else { continue }
            let count = max(1, Int(((room + gap) / (pane + gap)).rounded(.down))), step = (room + gap) / Double(count)
            // Long rows keep their panes' width; short ones fill the space.
            let width = pane < 1.3 && count > 3 ? pane : step - gap
            for i in 0..<count {
                let start = edges[k] + Double(i) * step + (step - gap - width) / 2
                side(start...start + width, sill...head, Self.glass, cabin: true)
            }
        }
        // The doors last: their leaves slide open over the windows beside them.
        for y in places {
            let double = doorWidth > 1.2, leaf = double ? doorWidth / 2 : doorWidth
            side((y - doorWidth / 2)...(y + doorWidth / 2), (floor + 0.12)...(head + 0.14), (0.60, 0.58, 0.54), cabin: true, proud: 0.012)
            let marks = [floor + 0.12] + bands.filter { $0 > floor + 0.2 && $0 < head } + [head + 0.14]
            for s in double ? [-1.0, 1] : [y > (front + back) / 2 ? -1 : 1] {
                let middle = double ? y + s * leaf / 2 : y, slide = s * leaf * 0.94
                // The stripes run on across the doors, which are a shade darker than the body.
                for (low, high) in zip(marks, marks.dropFirst()) {
                    let body = paint((low + high) / 2, ahead: 0, roof: false)
                    side((middle - leaf / 2 + 0.01)...(middle + leaf / 2 - 0.01), low...high,
                         style.isTram || style == .coach ? door : (body.0 * 0.92, body.1 * 0.92, body.2 * 0.92), proud: 0.03, slide: slide)
                }
                side((middle - leaf * 0.32)...(middle + leaf * 0.32), (double ? sill - 0.25 : sill)...head, Self.glass, cabin: true, proud: 0.042, slide: slide)
            }
        }
        if cab, nose > 1, style != .highSpeed {
            // The driver's side window sweeps into the nose.
            for s in [-1.0, 1] {
                func on(_ t: Double, _ z: Double) -> P { surface((s * half, z, false), t) + P(s * 0.025, 0, 0) }
                plate([on(0.02, 1.95), on(0.42, 2.05), on(0.36, 2.75), on(0.02, 2.85)], out: P(s, 0.1, 0), Self.glass, 1)
            }
        }
    }

    private mutating func buildRoof() {
        let long = front - back, middle = (front + back) / 2
        switch style {
        case .highSpeed:
            // Two low air conditioning humps; every third car would carry a pantograph, left out as too fine to see.
            for y in [middle - long * 0.26, middle + long * 0.22] { box(x: -0.75...0.75, y: y - 1.6...y + 1.6, z: top - 0.06...top + 0.10, (0.86, 0.87, 0.88)) }
        case .kaohsiungTram, .danhai, .ankeng:
            box(x: -0.95...0.95, y: back + 0.5...front - (cab ? 2.2 : 0.5), z: top - 0.06...top + 0.26, (0.80, 0.82, 0.82))
        case .wenhu:
            box(x: -0.62...0.62, y: middle - 1.6...middle + 1.6, z: top - 0.05...top + 0.12, (0.86, 0.87, 0.88))
        case .coach where cab:
            box(x: -0.7...0.7, y: middle - 3...middle + 3, z: top - 0.05...top + 0.35, Self.roofGrey)
        default:
            let tall = [.commuter, .express3000, .express, .coach, .tilting].contains(style) ? 0.26 : 0.16
            for y in [back + long * 0.27, back + long * 0.73] {
                box(x: -0.95...0.95, y: y - 1.7...y + 1.7, z: top - 0.08...top + tall, style == .express3000 ? (0.88, 0.89, 0.90) : (0.72, 0.74, 0.76))
            }
        }
    }
}
