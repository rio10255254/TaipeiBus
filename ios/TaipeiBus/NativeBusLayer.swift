import Foundation
import MapLibre
import MetalKit
import simd
import TransitCore

/// Bus geometry participates in MLNMapView's Metal render pass and native 3D depth buffer.
final class NativeBusLayer: MLNCustomStyleLayer {
    var trainMode = false
    private var trains: [PreparedMetroTrain] = []
    /// Where each live train is drawn, moving as a train can from report to report.
    private var glides: [String: (track: String, glide: TrainGlide)] = [:]
    private var trainVisible = false
    func ingestTrains(_ reports: [MetroTrainReport], network: MetroNetwork, rail: RailNetwork) {
        let now = Date()
        // A train whose track is described anew goes on from where it is drawn.
        let drawn = Dictionary(trains.compactMap { train in glides[train.report.id].map { (train.report.id, train.pose(along: $0.glide.along).coordinate) } }, uniquingKeysWith: { a, _ in a })
        if network.generatedAt != geometryGeneration { patternGeometry = [:]; geometryGeneration = network.generatedAt }
        let key = "\(network.generatedAt):\(network.heightProfiles.count):\(darkAppearance)"
        if key != structureKey {
            structureKey = key
            let metersPerWorld = Self.circumference * cos(Self.origin.latitude * .pi / 180)
            let dark = darkAppearance
            let colors = Dictionary(network.lines.map { ($0.id, Self.rgb(RouteTint.mapHex(for: $0.name, dark: dark))) }, uniquingKeysWith: { a, _ in a })
            // About a hundred thousand vertices: built off the main thread, swapped in when ready.
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                var vertices: [Vertex] = [], ranges: [(lineID: String, range: Range<Int>)] = []
                for group in MetroStructureMesh.viaductsByLine(network: network, origin: Self.origin, metersPerWorld: metersPerWorld, lineColor: { line in
                    colors[line.id] ?? (0.12, 0.44, 0.82)
                }) {
                    let start = vertices.count
                    vertices += group.vertices.map { v in
                        Vertex(position: SIMD4(v.x, v.y, v.z, 0), normal: SIMD4(v.nx, v.ny, v.nz, v.material), color: SIMD4(v.r, v.g, v.b, 1))
                    }
                    ranges.append((group.lineID, start..<vertices.count))
                }
                DispatchQueue.main.async {
                    guard let self, self.structureKey == key else { return }
                    self.structureVertices = vertices; self.structureRanges = ranges; self.structureBuffer = nil; self.structureCount = 0
                    self.setNeedsDisplay()
                }
            }
        }
        ingestRail(rail)
        trains = reports.compactMap { report in
            guard report.isEstimated, let pattern = network.pattern(report.patternID, direction: report.direction) else {
                return PreparedMetroTrain(report: report, network: network)
            }
            // Sighting-based trains share one prepared track per pattern.
            let key = pattern.id + "|" + pattern.direction
            if patternGeometry[key] == nil { patternGeometry[key] = .some(MetroPatternGeometry(pattern: pattern, profile: network.heightProfile(pattern))) }
            guard let geometry = patternGeometry[key] ?? nil else { return nil }
            return PreparedMetroTrain(report: report, network: network, geometry: geometry)
        }
        let known = Set(trains.map(\.report.id))
        glides = glides.filter { known.contains($0.key) }
        for train in trains {
            guard var held = glides[train.report.id], held.track != train.trackID else { continue }
            guard let target = train.target(at: now), let point = drawn[train.report.id], let along = train.nearest(to: point, around: target.along) else {
                glides[train.report.id] = nil; continue
            }
            held.glide.move(to: along); glides[train.report.id] = (train.trackID, held.glide)
        }
        // Each train carries its line colour as a stripe, packed into the instance for the shader.
        trainLivery = Dictionary(reports.map { report -> (String, Float) in
            let name = network.pattern(report.patternID, direction: report.direction)
                .flatMap { network.line($0.lineID)?.name } ?? ""
            return (report.id, Self.packedColor(RouteTint.mapHex(for: name, dark: darkAppearance)))
        }, uniquingKeysWith: { a, _ in a })
        setNeedsDisplay()
    }
    /// Trains drawn from the timetable: the railways, 高雄 and 台中.
    private var scheduled: [RunningTrain] = []
    private var scheduledLivery: [String: Float] = [:]
    func ingestScheduled(_ trains: [RunningTrain], lineColors: [String: String]) {
        scheduled = trains; scheduledLivery = lineColors.mapValues(Self.packedColor); setNeedsDisplay()
    }
    /// 1 when a train of this kind belongs on a map at this zoom, growing in from 0: from afar only the
    /// high-speed trains, then the expresses, and the locals once their stations can be told apart.
    private static func presence(_ kind: RailTrainKind?, zoom: Double) -> Double {
        let from = switch kind { case .hsr?: 7.6; case let kind? where !kind.isLocal: 8.8; case .some: 10.2; case nil: 10.4 }
        return min(1, max(0, (zoom - from) / 0.5))
    }
    private var trainLivery: [String: Float] = [:]
    private var patternGeometry: [String: MetroPatternGeometry?] = [:]
    /// Viaducts are static: built once per network and appearance, drawn under the trains.
    private var structureVertices: [Vertex] = []
    private var structureBuffer: MTLBuffer?
    private var structureCount = 0
    private var structureKey = ""
    private var structureRanges: [(lineID: String, range: Range<Int>)] = []
    /// The railways cross the whole island, so only the viaducts around the view are built and kept.
    private var railStretches: [MetroStructureMesh.RailStretch] = []
    private var railBuffers: [String: (buffer: MTLBuffer, count: Int)] = [:]
    private var railPending: Set<String> = []
    private var railKey = ""
    private func ingestRail(_ network: RailNetwork) {
        let key = "\(network.lines.count):\(network.stations.count):\(darkAppearance)"
        guard key != railKey else { return }
        railKey = key; railBuffers = [:]; railPending = []; railStretches = []
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let stretches = MetroStructureMesh.railStretches(network)
            DispatchQueue.main.async {
                guard let self, self.railKey == key else { return }
                self.railStretches = stretches; self.setNeedsDisplay()
            }
        }
    }
    /// The stretches in reach of the view; missing ones are built off the main thread and drawn when ready.
    private func railInView(_ center: Coordinate, reach: Double, metersPerWorld: Double, device: MTLDevice?) -> [MetroStructureMesh.RailStretch] {
        let near = railStretches.filter { $0.center.distance(to: center) < $0.radius + reach }
        let wanted = Set(near.map(\.id))
        if railBuffers.count > 60 { railBuffers = railBuffers.filter { wanted.contains($0.key) } }
        let missing = near.filter { railBuffers[$0.id] == nil && !railPending.contains($0.id) }
        if !missing.isEmpty, let device {
            railPending.formUnion(missing.map(\.id))
            let key = railKey, dark = darkAppearance
            let fast = Self.rgb(RouteTint.railHex(highSpeed: true, dark: dark)), slow = Self.rgb(RouteTint.railHex(highSpeed: false, dark: dark))
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                let built = missing.compactMap { stretch -> (String, MTLBuffer, Int)? in
                    let vertices = MetroStructureMesh.viaduct(stretch, metersPerWorld: metersPerWorld, color: stretch.isHighSpeed ? fast : slow).map { v in
                        Vertex(position: SIMD4(v.x, v.y, v.z, 0), normal: SIMD4(v.nx, v.ny, v.nz, v.material), color: SIMD4(v.r, v.g, v.b, 1))
                    }
                    guard !vertices.isEmpty, let buffer = vertices.withUnsafeBytes({ device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared) }) else { return nil }
                    return (stretch.id, buffer, vertices.count)
                }
                DispatchQueue.main.async {
                    guard let self, self.railKey == key else { return }
                    for (id, buffer, count) in built { self.railBuffers[id] = (buffer, count); self.railPending.remove(id) }
                    self.setNeedsDisplay()
                }
            }
        }
        return near
    }
    /// A bus in focus pushes the metro back; viaducts stay as quiet context.
    var dimmed = false { didSet { if dimmed != oldValue { setNeedsDisplay() } } }
    /// Lines in focus for a trip or a followed train; the others' viaducts fade like their lines.
    var focusLineIDs: Set<String> = [] { didSet { if focusLineIDs != oldValue { setNeedsDisplay() } } }
    private var doorsMoving = false
    private var trainsOnScreen = 0
    private var trainRedrawInterval: CFTimeInterval = 1 / 60
    private var lastTrainDraw: CFTimeInterval = 0
    /// Buses are redrawn as often as the fastest one on screen moves a fraction of a point, not on
    /// every frame while any bus in the city is gliding: each redraw renders the whole map.
    private var busesOnScreen = 0
    /// Where each vehicle on screen was drawn last, in points.
    private var lastPoints: [String: CGPoint] = [:]
    private var busRedrawInterval: CFTimeInterval = 1 / 60
    private var lastBusDraw: CFTimeInterval = 0
    private var geometryGeneration = ""
    /// 16 + 0xRRGGBB. Buses use this slot for wheel rotation, which stays below 2π, so the
    /// shader can tell a train livery apart from a wheel angle.
    private static func rgb(_ hex: String) -> (Float, Float, Float) {
        let value = UInt32(hex.trimmingCharacters(in: CharacterSet(charactersIn: "#")), radix: 16) ?? 0x1F6FD1
        return (Float((value >> 16) & 255) / 255, Float((value >> 8) & 255) / 255, Float(value & 255) / 255)
    }
    private static func packedColor(_ hex: String) -> Float {
        let value = UInt32(hex.trimmingCharacters(in: CharacterSet(charactersIn: "#")), radix: 16) ?? 0x1F6FD1
        return Float(16 + (value & 0xFFFFFF))
    }
    /// A live train at `now`: how far along its track, how fast and with its doors how far open.
    private func advanced(_ train: PreparedMetroTrain, to now: Date) -> TrainGlide? {
        guard let target = train.target(at: now) else { glides[train.report.id] = nil; return nil }
        // Reduced motion shows where the train is now without gliding between corrections.
        var glide = reduceMotion ? TrainGlide(target, at: now) : glides[train.report.id]?.glide ?? TrainGlide(target, at: now)
        glide.advance(toward: target, at: now)
        glides[train.report.id] = (train.trackID, glide)
        return glide
    }
    var onError: ((String) -> Void)?
    var onSelectedPoint: ((CGPoint?) -> Void)?
    var selectedID: String? {
        didSet { if selectedID != oldValue { selectionStartedAt = CACurrentMediaTime(); setNeedsDisplay() } }
    }
    var highlightSelected = true {
        didSet { if highlightSelected != oldValue { selectionStartedAt = CACurrentMediaTime(); setNeedsDisplay() } }
    }
    var emphasizedIDs: Set<String> = [] {
        didSet { if emphasizedIDs != oldValue { selectionStartedAt = CACurrentMediaTime(); setNeedsDisplay() } }
    }
    var darkAppearance = false {
        didSet { if darkAppearance != oldValue { setNeedsDisplay() } }
    }
    var reduceMotion = false {
        didSet {
            if reduceMotion != oldValue {
                if reduceMotion { motion.finishAnimations(time: CACurrentMediaTime(), now: Date()) }
                setNeedsDisplay()
            }
        }
    }
    private var selectionStartedAt: CFTimeInterval = 0
    private var motion = VehicleMotion()
    private var pipeline: MTLRenderPipelineState?
    private var outlinePipeline: MTLRenderPipelineState?
    private var shadowPipeline: MTLRenderPipelineState?
    private var normalDepth: MTLDepthStencilState?
    private var highlightDepth: MTLDepthStencilState?
    private var shadowDepth: MTLDepthStencilState?
    private var vertexBuffer: MTLBuffer?
    private var compactVertexBuffer: MTLBuffer?
    private var outlineBuffer: MTLBuffer?
    private var shadowBuffer: MTLBuffer?
    private var instanceBuffers: [MTLBuffer] = []
    private var bufferBusy = [false, false, false]
    private let bufferLock = NSLock()
    private var vertexCount = 0
    /// Where each car model of `TrainModels` lies in the vertex buffer; its shadow is six vertices at the same place in line.
    private var carRanges: [Range<Int>] = []
    private var compactVertexCount = 0
    private var outlineCount = 0
    private var drawableSize = CGSize.zero
    private var hitPoints: [(id: String, point: CGPoint, size: CGFloat)] = []
    private static let maximumDetailed = 240
#if DEBUG
    private static let galleryDoors = ProcessInfo.processInfo.arguments.contains("--preview-train-doors") ? 1.0 : 0
    static let showsGallery = ProcessInfo.processInfo.arguments.contains("--preview-train-gallery")
    private static let galleryCentre = Coordinate(latitude: 25.0697, longitude: 121.5525)
#endif
    private(set) var inputVehicleCount = 0
    private(set) var renderedVehicleCount = 0
    private(set) var modelVehicleCount = 0
    private(set) var compactVehicleCount = 0
    private(set) var detailedVehicleCount = 0
    private(set) var lastEncodeMilliseconds = 0.0
    private(set) var sampledVehicleCount = 0
#if DEBUG
    private var denseEncodeSamples: [Double] = []
    private var denseFrameSamples: [Double] = []
    private var lastDenseFrameAt: CFTimeInterval = 0
    private var motionProbeID: String?
    private(set) var denseFrameCount = 0
    var denseEncodeP95: Double { percentile(denseEncodeSamples, 0.95) }
    var denseFrameP95: Double { percentile(denseFrameSamples, 0.95) }
    var denseFrameMedian: Double { percentile(denseFrameSamples, 0.5) }
    private func percentile(_ samples: [Double], _ fraction: Double) -> Double {
        guard !samples.isEmpty else { return 0 }
        let ordered = samples.sorted()
        return ordered[min(ordered.count - 1, Int(Double(ordered.count - 1) * fraction))]
    }
#endif
    private static let origin = Coordinate(latitude: 25.04, longitude: 121.55)
    private static let circumference = 40_075_016.68557849

    // SIMD4 alignment matches Metal: vertices 48, instances 48, uniforms 96 bytes.
    private struct Vertex { var position: SIMD4<Float>; var normal: SIMD4<Float>; var color: SIMD4<Float> }
    private struct Instance { var position: SIMD4<Float>; var style: SIMD4<Float>; var motion = SIMD4<Float>.zero }
    private struct Uniforms { var matrix: simd_float4x4; var mode: SIMD4<Float>; var viewDirection: SIMD4<Float> }

    func ingest(_ vehicles: [BusVehicle], time: TimeInterval) {
        inputVehicleCount = vehicles.count
        motion.ingest(vehicles, time: time, now: Date())
        if reduceMotion { motion.finishAnimations(time: time, now: Date()) }
#if DEBUG
        if !vehicles.contains(where: { $0.id == motionProbeID }) { motionProbeID = vehicles.first?.id }
#endif
        setNeedsDisplay()
    }
    func pose(id: String, time: TimeInterval, now: Date) -> VehiclePose? {
        if trainMode {
            return trainInMotion(id: id, now: now)?.pose
        }
        return motion.pose(id: id, time: time, now: now)
    }
    /// The chosen train for the camera that follows it: the way it points turns as gently as its middle car does.
    func trainInMotion(id: String, now: Date) -> (pose: VehiclePose, speed: Double)? {
        let track: (Double) -> VehiclePose, speed: Double, style: TrainStyle
        if let train = scheduled.first(where: { $0.id == id }) {
            let clock = ScheduleClock.now
            guard let place = train.place(at: clock) else { return nil }
            track = { train.pose(place, at: clock, offset: $0) }; speed = place.speed; style = train.train.style
        } else {
            guard let train = trains.first(where: { $0.report.id == id }), let glide = advanced(train, to: now) else { return nil }
            track = { train.pose(along: glide.along + $0) }; speed = glide.speed; style = train.style
        }
        guard let car = TrainCarPose.at(0, wheelbase: 24, style: style, on: track) else { return nil }
        return (VehiclePose(id: id, coordinate: car.coordinate, heading: car.heading, stale: false, traveledDistance: 0, observedAt: now, elevation: car.elevation), speed)
    }
    /// How often this layer wants drawing now, or nil while nothing on it moves.
    func redrawInterval(time: TimeInterval, now: Date) -> CFTimeInterval? {
        if trainMode {
            guard !trains.isEmpty || !scheduled.isEmpty else { return nil }
            // Trains are redrawn only as often as they move a fraction of a pixel, so a zoomed-out
            // network costs a few frames a second.
            return reduceMotion ? 5 : trainsOnScreen > 0 ? trainRedrawInterval : 2
        }
        if (selectedID != nil || !emphasizedIDs.isEmpty) && !reduceMotion && time - selectionStartedAt < 0.45 { return 1 / 120 }
        guard motion.isAnimating(time: time, now: now) else { return nil }
        // Off screen, a look every two seconds catches a bus driving into view.
        return busesOnScreen > 0 ? busRedrawInterval : 2
    }
    func isAnimating(time: TimeInterval, now: Date) -> Bool {
        if trainMode {
            if trains.isEmpty && scheduled.isEmpty {
                if trainVisible { trainVisible = false; setNeedsDisplay() }
                return false
            }
            trainVisible = true
        }
        guard let interval = redrawInterval(time: time, now: now) else { return false }
        return time - (trainMode ? lastTrainDraw : lastBusDraw) >= interval
    }

    override func didMove(to mapView: MLNMapView) {
        let resource = mapView.backendResource()
        guard let device = resource.device else { onError?("此裝置無法建立 Metal 地圖圖層"); return }
        do {
            let library = try device.makeDefaultLibrary(bundle: .main)
            let descriptor = MTLRenderPipelineDescriptor()
            descriptor.vertexFunction = library.makeFunction(name: "busVertex")
            descriptor.fragmentFunction = library.makeFunction(name: "busFragment")
            descriptor.colorAttachments[0].pixelFormat = resource.mtkView.colorPixelFormat
            let color = descriptor.colorAttachments[0]!
            color.isBlendingEnabled = true
            color.sourceRGBBlendFactor = .sourceAlpha
            color.destinationRGBBlendFactor = .oneMinusSourceAlpha
            color.sourceAlphaBlendFactor = .one
            color.destinationAlphaBlendFactor = .oneMinusSourceAlpha
            descriptor.depthAttachmentPixelFormat = resource.mtkView.depthStencilPixelFormat
            descriptor.stencilAttachmentPixelFormat = resource.mtkView.depthStencilPixelFormat
            descriptor.rasterSampleCount = resource.mtkView.sampleCount
            descriptor.label = "Instanced gray buses"
            pipeline = try device.makeRenderPipelineState(descriptor: descriptor)
            descriptor.inputPrimitiveTopology = .line
            descriptor.label = "Selected bus outline"
            outlinePipeline = try device.makeRenderPipelineState(descriptor: descriptor)
            descriptor.inputPrimitiveTopology = .triangle
            descriptor.vertexFunction = library.makeFunction(name: "busShadowVertex")
            descriptor.fragmentFunction = library.makeFunction(name: "busShadowFragment")
            descriptor.label = "Soft road contact shadows"
            shadowPipeline = try device.makeRenderPipelineState(descriptor: descriptor)
            let depth = MTLDepthStencilDescriptor()
            depth.depthCompareFunction = .lessEqual
            depth.isDepthWriteEnabled = true
            normalDepth = device.makeDepthStencilState(descriptor: depth)
            depth.isDepthWriteEnabled = false
            shadowDepth = device.makeDepthStencilState(descriptor: depth)
            depth.depthCompareFunction = .always
            depth.isDepthWriteEnabled = false
            highlightDepth = device.makeDepthStencilState(descriptor: depth)

            var vertices = trainMode ? [] : mesh()
            carRanges = []
            if trainMode {
                for model in 0..<TrainModels.count {
                    let start = vertices.count
                    vertices += TrainModels.car(model).map { v in
                        Vertex(position: SIMD4(v.x, v.y, v.z, v.slide), normal: SIMD4(v.nx, v.ny, v.nz, v.material), color: SIMD4(v.r, v.g, v.b, 1))
                    }
                    carRanges.append(start..<vertices.count)
                }
            }
            vertexCount = vertices.count
            vertexBuffer = vertices.withUnsafeBytes { device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared) }
            let compact = mesh(compact: true)
            compactVertexCount = compact.count
            compactVertexBuffer = compact.withUnsafeBytes { device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared) }
            let edges = outline()
            outlineCount = edges.count
            outlineBuffer = edges.withUnsafeBytes { device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared) }
            // The soft contact shadow follows the vehicle's real footprint: a bus, or each car model in turn.
            let footprints = trainMode ? TrainStyle.allCases.flatMap { style -> [SIMD2<Float>] in
                let size = style.size
                return [size.cab, size.middle].map { SIMD2(Float(size.width / 2 + 0.35), Float($0 / 2 + 0.3)) }
            } : [SIMD2<Float>(1.75, 6.4)]
            let shadow = footprints.flatMap { half -> [Vertex] in
                let corners: [SIMD2<Float>] = [SIMD2(-1, -1), SIMD2(1, -1), SIMD2(1, 1), SIMD2(-1, -1), SIMD2(1, 1), SIMD2(-1, 1)]
                return corners.map { Vertex(position: SIMD4($0.x * half.x, $0.y * half.y, 0.035, 0), normal: SIMD4($0.x, $0.y, 0, 0), color: .zero) }
            }
            shadowBuffer = shadow.withUnsafeBytes { device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared) }
            instanceBuffers = (0..<3).compactMap { _ in device.makeBuffer(length: MemoryLayout<Instance>.stride * 512, options: .storageModeShared) }
            guard instanceBuffers.count == 3, vertexBuffer != nil, compactVertexBuffer != nil,
                  outlineBuffer != nil, shadowBuffer != nil else { throw FeedError.invalid("Metal 記憶體") }
            drawableSize = resource.mtkView.drawableSize
        } catch {
            onError?("公車 3D 圖層載入失敗；仍可使用路線與站牌查詢")
        }
    }

    override func willMove(from mapView: MLNMapView) {
        structureBuffer = nil; structureCount = 0; railBuffers = [:]; railPending = []
        pipeline = nil; outlinePipeline = nil; shadowPipeline = nil
        vertexBuffer = nil; compactVertexBuffer = nil; outlineBuffer = nil; shadowBuffer = nil
        instanceBuffers = []; hitPoints = []
    }

    override func draw(in mapView: MLNMapView, with context: MLNStyleLayerDrawingContext) {
        let encodingStarted = CACurrentMediaTime()
        guard let encoder = renderEncoder, let commandBuffer, let pipeline, let outlinePipeline, let shadowPipeline,
              let vertexBuffer, let compactVertexBuffer, let outlineBuffer, let shadowBuffer, instanceBuffers.count == 3,
              let normalDepth, let highlightDepth, let shadowDepth else { return }
        bufferLock.lock()
        let slot = bufferBusy.firstIndex(of: false)
        if let slot { bufferBusy[slot] = true }
        bufferLock.unlock()
        guard let slot else { setNeedsDisplay(); return }
        commandBuffer.addCompletedHandler { [weak self] _ in
            guard let self else { return }
            self.bufferLock.lock(); self.bufferBusy[slot] = false; self.bufferLock.unlock()
        }
        let worldSize = 512 * pow(2, context.zoomLevel)
        let origin = Self.origin.mercator
        let metersPerWorld = Self.circumference * cos(Self.origin.latitude * .pi / 180)
        let pixelsPerMeter = worldSize / metersPerWorld
        var localToWorld = matrix_identity_double4x4
        localToWorld.columns.0.x = pixelsPerMeter
        localToWorld.columns.1.y = -pixelsPerMeter
        // MapLibre's native projection already converts Z meters to world pixels.
        localToWorld.columns.3 = SIMD4(origin.x * worldSize, origin.y * worldSize, 0, 1)
        // Match native buildings' near clipping. Multiplication in double avoids Mercator jitter.
        let projection = matrix(context.nearClippedProjectionMatrix) * localToWorld
        func floatColumn(_ value: SIMD4<Double>) -> SIMD4<Float> {
            SIMD4(Float(value.x), Float(value.y), Float(value.z), Float(value.w))
        }
        let gpuProjection = simd_float4x4(columns: (floatColumn(projection.columns.0), floatColumn(projection.columns.1),
                                                  floatColumn(projection.columns.2), floatColumn(projection.columns.3)))
        let heading = Float(mapView.camera.heading * .pi / 180), pitch = Float(mapView.camera.pitch * .pi / 180)
        var uniforms = Uniforms(matrix: gpuProjection, mode: SIMD4(0, 0, 1, 1),
                                viewDirection: SIMD4(-sin(heading) * sin(pitch), -cos(heading) * sin(pitch), cos(pitch), darkAppearance ? 1 : 0))
        let time = CACurrentMediaTime()
        let selection = reduceMotion ? 1 : min(1, max(0, (time - selectionStartedAt) / 0.45))
        let selectionStrength = Float(selection * selection * (3 - 2 * selection))
        let viewport = mapView.visibleCoordinateBounds
        // A generous geographic margin covers the enlarged city glyphs and a
        // trajectory crossing the edge, without evaluating off-screen bus motion.
        let marginMeters = max(trainMode ? 220 : 100, 40 * metersPerWorld / worldSize)
        let latitudeMargin = marginMeters / 111_320
        let longitudeMargin = latitudeMargin / cos(Self.origin.latitude * .pi / 180)
        let bounds = GeoBounds(south: viewport.sw.latitude - latitudeMargin, west: viewport.sw.longitude - longitudeMargin,
                               north: viewport.ne.latitude + latitudeMargin, east: viewport.ne.longitude + longitudeMargin)
        let poses = trainMode ? [] : motion.poses(time: time, now: Date(), in: bounds, including: selectedID)
        sampledVehicleCount = poses.count
        typealias Candidate = (id: String, instance: Instance, point: CGPoint, size: CGFloat, score: Double, detailed: Bool, key: String, model: Int)
        var candidates: [Candidate] = []
        candidates.reserveCapacity(poses.count)
        let minimumLength = 5.5 + min(1, max(0, (context.zoomLevel - 11) / 3)) * 1.5
        // At street zoom a train in a tunnel is drawn as a translucent ghost.
        let ghostTunnels = trainMode && context.zoomLevel >= 15
        // From afar a true-to-scale train is a hairline on its own line: it is widened to about 5.5 pt,
        // and narrows to life size by the zoom where the viaducts stand up.
        var widen = 1.0
        // How much a vehicle is enlarged in the flat middle of the view. At life size the real cars take over.
        let enlarged = max(1, minimumLength / (12 * worldSize / metersPerWorld)), close = trainMode && enlarged <= 1
        let afar = trainMode ? min(1, max(0, (16.3 - context.zoomLevel) / 1.2)) : 0
        if trainMode {
            let perMeter = worldSize / metersPerWorld, natural = 2.8 * perMeter * max(1, minimumLength / (12 * perMeter))
            let near = min(1, max(0, (context.zoomLevel - 14) / 1.6))
            widen = max(1, ((4.2 + 1.3 * min(1, max(0, context.zoomLevel - 11))) * (1 - near) + natural * near) / natural)
        }
        /// `part` is a further section of a long train; `sideways` moves it off the centre of the two tracks,
        /// in widths of the drawn train; `size` shrinks one that is only coming into view.
        func add(_ pose: VehiclePose, part: Int = 0, sideways: Double = 0, size: Double = 1, livery: Float? = nil, model: Int = -1, motion: SIMD4<Float> = .zero) {
            let mercator = pose.coordinate.mercator
            var east = (mercator.x - origin.x) * metersPerWorld
            var north = -(mercator.y - origin.y) * metersPerWorld
            // Drawn at its real depth, a train under the street stood metres beside its own line whenever the map
            // was tilted: the line is painted on the ground, and so the train runs there too.
            let up = max(0, pose.elevation), sunk = pose.elevation < 0
            let clip = projection * SIMD4(east, north, up + 1.75, 1)
            guard clip.w > 0 else { return }
            let ndc = clip / clip.w
            guard abs(ndc.x) < 1.2, abs(ndc.y) < 1.2 else { return }
            let screen = CGPoint(x: (ndc.x + 1) * context.size.width / 2,
                                 y: (1 - ndc.y) * context.size.height / 2)
            let selected = pose.id == selectedID
            let emphasized = emphasizedIDs.contains(pose.id)
            let angle = pose.heading * .pi / 180
            let front = projection * SIMD4(east + sin(angle) * 6, north + cos(angle) * 6, up + 1.75, 1)
            let screenLength = hypot((front.x / front.w - ndc.x) * context.size.width / 2,
                                     (front.y / front.w - ndc.y) * context.size.height / 2)
            let naturalLength = max(0.01, screenLength * 2)
            let scale = model >= 0 ? 1 : Float(max(1, minimumLength / naturalLength) * size)
            let aside = sideways * Double(scale) * (1 + (widen - 1) * 0.5)
            east += cos(angle) * aside; north -= sin(angle) * aside
            let buried = ghostTunnels && pose.elevation < -3
            // The chosen train is the broadest of them.
            let breadth = model >= 0 ? 1 : widen * (selected ? 1 + 0.35 * afar : 1)
            let state: Float = trainMode ? Float(buried ? 1 + breadth : 1 - breadth) : pose.stale ? 1 : 0
            let instance = Instance(position: SIMD4(Float(east), Float(north), Float(up), scale),
                                    style: SIMD4(Float(angle), selected ? selectionStrength : emphasized ? selectionStrength * 0.7 : 0,
                                                 state, trainMode ? livery ?? trainLivery[pose.id] ?? Self.packedColor(RouteTint.general) :
                                                    Float(pose.traveledDistance.truncatingRemainder(dividingBy: .pi * 0.98) / 0.49)), motion: sunk ? SIMD4(0, motion.y, motion.z, motion.w) : motion)
            candidates.append((pose.id, instance, screen, max(22, min(38, screenLength + 8)),
                               selected ? -1 : ndc.x * ndc.x + ndc.y * ndc.y, trainMode ? model >= 0 : selected || naturalLength >= 18, part == 0 ? pose.id : pose.id + "#\(part)", model))
        }
        /// A whole train on its own bit of track. Up close every car stands on its two bogies, so the train
        /// bends round a curve; from afar it is one plain model of 38 m, or several for a long one.
        func addTrain(_ id: String, _ style: TrainStyle, cars: Int, sideways: Double, size: Double = 1, livery: Float?, doors: Double, at pose: (Double) -> VehiclePose?) {
            if close {
                // The middle one comes first: the card and the camera hold on to it.
                for (part, car) in style.cars(cars).sorted(by: { abs($0.offset) < abs($1.offset) }).enumerated() {
                    guard let place = TrainCarPose.at(car.offset, wheelbase: (car.model % 2 == 0 ? style.size.cab : style.size.middle) * 0.68, style: style, reversed: car.reversed, on: pose) else { continue }
                    let aside = car.reversed ? -sideways : sideways
                    // Platforms stand outside the two tracks, as on the decks drawn under the stations.
                    add(VehiclePose(id: id, coordinate: place.coordinate, heading: place.heading, stale: false, traveledDistance: 0, observedAt: .distantPast, elevation: place.elevation),
                        part: part, sideways: aside, livery: livery, model: car.model,
                        motion: SIMD4(Float(place.pitch * .pi / 180), Float(place.roll * .pi / 180), Float(aside < 0 ? -doors : doors), car.reversed ? 1 : 0))
                }
                return
            }
            let section = 38.4 * enlarged, count = max(1, min(8, Int((style.length(cars) / section).rounded())))
            for part in 0..<count {
                let place = part % 2 == 1 ? Double(part + 1) / 2 : -Double(part) / 2
                guard let piece = pose((place - (count % 2 == 0 ? 0.5 : 0)) * section) else { continue }
                add(piece, part: part, sideways: sideways, size: size, livery: livery)
            }
        }
        if trainMode {
            let now = Date()
            doorsMoving = false
            for train in trains {
                guard let glide = advanced(train, to: now), bounds.contains(train.pose(along: glide.along).coordinate) || train.report.id == selectedID else { continue }
                if close, glide.doorsMoving { doorsMoving = true }
                addTrain(train.report.id, train.style, cars: train.cars, sideways: 1.9, livery: nil, doors: glide.doors) { train.pose(along: glide.along + $0) }
            }
        } else { for pose in poses { add(pose) } }
        if trainMode, !scheduled.isEmpty {
            let now = ScheduleClock.now
            for train in scheduled {
                let chosen = train.id == selectedID || emphasizedIDs.contains(train.id)
                let presence = chosen ? 1 : Self.presence(train.train.kind, zoom: context.zoomLevel)
                guard presence > 0, let place = train.place(at: now), bounds.contains(train.pose(place, at: now).coordinate) || train.id == selectedID else { continue }
                if close, place.doors > 0, place.doors < 1 { doorsMoving = true }
                // Trains pass each other on the left of the railways' two tracks and on the right of the metros'.
                let sideways = train.train.kind != nil ? -1.9 : 1.9, livery = scheduledLivery[train.train.lineID] ?? Self.packedColor(RouteTint.general)
                addTrain(train.id, train.train.style, cars: train.train.cars, sideways: sideways, size: 0.55 + 0.45 * presence, livery: livery, doors: place.doors) { train.pose(place, at: now, offset: $0) }
            }
        }
#if DEBUG
        // Every kind of train parked side by side, to look at in the interface checks.
        if trainMode, Self.showsGallery {
            for (row, style) in TrainStyle.allCases.enumerated() {
                let longitude = Self.galleryCentre.longitude + Double(row - 6) * 7 / (111_320 * cos(Self.galleryCentre.latitude * .pi / 180))
                addTrain("gallery-\(style)", style, cars: min(3, style.size.cars), sideways: 0.001, livery: Self.packedColor(RouteTint.general), doors: Self.galleryDoors) { offset in
                    VehiclePose(id: "gallery-\(style)", coordinate: Coordinate(latitude: Self.galleryCentre.latitude + (offset + TrainStyle.highSpeed.length(3) / 2 - style.length(min(3, style.size.cars)) / 2) / -111_320, longitude: longitude),
                                heading: 180, stale: false, traveledDistance: 0, observedAt: Date())
                }
            }
        }
#endif
        // How far the vehicles on screen actually moved since the last redraw: the next one comes
        // when the fastest has moved about 0.4 pt, which still looks continuous. A bus at a light,
        // a train at a platform or anything creeping no longer costs the whole map 120 frames a
        // second; a zoomed-out network costs a few.
        let drawn = CACurrentMediaTime(), elapsed = drawn - (trainMode ? lastTrainDraw : lastBusDraw)
        var fastest = 0.0
        if elapsed > 0.001, elapsed < 2 {
            for candidate in candidates {
                guard let before = lastPoints[candidate.key] else { continue }
                fastest = max(fastest, hypot(candidate.point.x - before.x, candidate.point.y - before.y) / elapsed)
            }
        }
        lastPoints = Dictionary(candidates.map { ($0.key, $0.point) }, uniquingKeysWith: { first, _ in first })
        let interval = min(trainMode && doorsMoving ? 1 / 30 : 0.5, fastest > 0 ? max(1 / 120, 0.4 / fastest) : 0.5)
        if trainMode { trainsOnScreen = candidates.count; lastTrainDraw = drawn; trainRedrawInterval = interval }
        else { busesOnScreen = candidates.count; lastBusDraw = drawn; busRedrawInterval = interval }
        // Both batches use the same gray body, roof, glazing and lighting. At city
        // scale we omit tiny wheel spokes, never replace a bus with an arrow.
        let eligible = candidates.filter(\.detailed)
        let limit = trainMode ? 600 : Self.maximumDetailed
        var detailed = eligible.count <= limit ? eligible : Array(eligible.sorted { $0.score < $1.score }.prefix(limit))
        if trainMode { detailed.sort { $0.model < $1.model } }
        let detailedIDs = Set(detailed.map(\.key))
        let compact = detailedIDs.isEmpty ? candidates.map(\.instance) :
            candidates.compactMap { detailedIDs.contains($0.key) || $0.model >= 0 ? nil : $0.instance }
        hitPoints = candidates.map { ($0.id, $0.point, $0.size) }
        var instances = compact + detailed.map(\.instance)
        let selected = candidates.first { $0.id == selectedID }
        onSelectedPoint?(selected?.point)
        let selectedOffset = instances.count * MemoryLayout<Instance>.stride
        // The farthest car first: seen through buildings, the nearer ones are painted over it.
        var selectedCars = candidates.filter { $0.id == selectedID }
        if close {
            func depth(_ car: Candidate) -> Double { (projection * SIMD4(Double(car.instance.position.x), Double(car.instance.position.y), Double(car.instance.position.z), 1)).w }
            selectedCars.sort { depth($0) > depth($1) }
        }
        let selectedParts = selectedCars.map(\.instance)
        instances += selectedParts
        /// Runs of the same car model, drawn together.
        var groups: [(model: Int, start: Int, count: Int)] = []
        if trainMode {
            for (i, car) in detailed.enumerated() {
                if groups.last?.model == car.model { groups[groups.count - 1].count += 1 } else { groups.append((car.model, i, 1)) }
            }
        }
        let bytesNeeded = max(1, instances.count) * MemoryLayout<Instance>.stride
        if instanceBuffers[slot].length < bytesNeeded {
            guard let device = mapView.backendResource().device,
                  let larger = device.makeBuffer(length: max(bytesNeeded, instanceBuffers[slot].length * 2), options: .storageModeShared) else {
                onError?("公車圖層記憶體不足"); return
            }
            instanceBuffers[slot] = larger
        }
        let buffer = instanceBuffers[slot]
        instances.withUnsafeBytes { bytes in
            if let address = bytes.baseAddress, bytes.count > 0 { buffer.contents().copyMemory(from: address, byteCount: bytes.count) }
        }
        drawableSize = mapView.backendResource().mtkView.drawableSize
        // Custom layers inherit a 2D sublayer depth range. Restore the native 3D viewport.
        encoder.setViewport(MTLViewport(originX: 0, originY: 0, width: drawableSize.width, height: drawableSize.height, znear: 0, zfar: 1))
        encoder.setCullMode(.none)
        if trainMode, context.zoomLevel >= 12.5, !structureVertices.isEmpty {
            if structureBuffer == nil, let device = mapView.backendResource().device {
                structureBuffer = structureVertices.withUnsafeBytes { device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared) }
                structureCount = structureBuffer == nil ? 0 : structureVertices.count
            }
            if let structureBuffer, structureCount > 0 {
                // Fades in toward street zoom; one identity instance places the static mesh.
                let fade = Float(min(1, max(0, context.zoomLevel - 12.5)))
                var identity = Instance(position: SIMD4(0, 0, 0, 1), style: .zero)
                encoder.setRenderPipelineState(pipeline)
                encoder.setDepthStencilState(normalDepth)
                encoder.setVertexBuffer(structureBuffer, offset: 0, index: 0)
                encoder.setVertexBytes(&identity, length: MemoryLayout<Instance>.stride, index: 2)
                // Focused lines first so faded viaducts behind them never punch through.
                let ordered = structureRanges.sorted { (focusLineIDs.contains($0.lineID) ? 0 : 1) < (focusLineIDs.contains($1.lineID) ? 0 : 1) }
                for group in ordered where group.range.upperBound <= structureCount {
                    let inFocus = focusLineIDs.isEmpty || focusLineIDs.contains(group.lineID)
                    var structureUniforms = uniforms
                    structureUniforms.mode = SIMD4(0, 0, 1, fade * (dimmed ? 0.45 : 1) * (inFocus ? 1 : 0.25))
                    encoder.setVertexBytes(&structureUniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
                    encoder.setFragmentBytes(&structureUniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
                    encoder.drawPrimitives(type: .triangle, vertexStart: group.range.lowerBound, vertexCount: group.range.count, instanceCount: 1)
                }
            }
        }
        if trainMode, context.zoomLevel >= 12.5, !railStretches.isEmpty {
            let fade = Float(min(1, max(0, context.zoomLevel - 12.5))) * (dimmed ? 0.45 : 1) * (focusLineIDs.isEmpty ? 1 : 0.25)
            let camera = Coordinate(latitude: context.centerCoordinate.latitude, longitude: context.centerCoordinate.longitude)
            var identity = Instance(position: SIMD4(0, 0, 0, 1), style: .zero)
            encoder.setRenderPipelineState(pipeline)
            encoder.setDepthStencilState(normalDepth)
            encoder.setVertexBytes(&identity, length: MemoryLayout<Instance>.stride, index: 2)
            for stretch in railInView(camera, reach: min(12_000, 1_500 * pow(2, 16 - context.zoomLevel)), metersPerWorld: metersPerWorld, device: mapView.backendResource().device) {
                guard let mesh = railBuffers[stretch.id] else { continue }
                let place = stretch.center.mercator
                var move = matrix_identity_double4x4
                move.columns.3 = SIMD4((place.x - origin.x) * metersPerWorld, -(place.y - origin.y) * metersPerWorld, 0, 1)
                let placed = projection * move
                var railUniforms = uniforms
                railUniforms.matrix = simd_float4x4(columns: (floatColumn(placed.columns.0), floatColumn(placed.columns.1),
                                                              floatColumn(placed.columns.2), floatColumn(placed.columns.3)))
                railUniforms.mode = SIMD4(0, 0, 1, fade)
                encoder.setVertexBuffer(mesh.buffer, offset: 0, index: 0)
                encoder.setVertexBytes(&railUniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
                encoder.setFragmentBytes(&railUniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
                encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: mesh.count, instanceCount: 1)
            }
        }
        if !compact.isEmpty {
            let distanceBlend = Float(min(1, max(0, (context.zoomLevel - 11) / 4)))
            let definition = distanceBlend * distanceBlend * (3 - 2 * distanceBlend)
            var compactUniforms = uniforms
            compactUniforms.mode.y = 1 - definition
            compactUniforms.mode.w = 0.68 + definition * 0.32
            if trainMode {
                compactUniforms.mode.y = Float(afar)
                compactUniforms.mode.w = 1
            }
            encoder.setRenderPipelineState(pipeline)
            encoder.setDepthStencilState(normalDepth)
            encoder.setVertexBuffer(compactVertexBuffer, offset: 0, index: 0)
            encoder.setVertexBytes(&compactUniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
            encoder.setFragmentBytes(&compactUniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
            encoder.setVertexBuffer(buffer, offset: 0, index: 2)
            encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: compactVertexCount, instanceCount: compact.count)
        }
        let modelOffset = compact.count * MemoryLayout<Instance>.stride
        encoder.setRenderPipelineState(shadowPipeline)
        encoder.setDepthStencilState(shadowDepth)
        encoder.setVertexBuffer(shadowBuffer, offset: 0, index: 0)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
        encoder.setVertexBuffer(buffer, offset: modelOffset, index: 2)
        if trainMode {
            for group in groups {
                encoder.setVertexBufferOffset(modelOffset + group.start * MemoryLayout<Instance>.stride, index: 2)
                encoder.drawPrimitives(type: .triangle, vertexStart: group.model * 6, vertexCount: 6, instanceCount: group.count)
            }
        } else if !detailed.isEmpty { encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 6, instanceCount: detailed.count) }
        encoder.setRenderPipelineState(pipeline)
        encoder.setDepthStencilState(normalDepth)
        encoder.setVertexBuffer(vertexBuffer, offset: 0, index: 0)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
        encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
        encoder.setVertexBuffer(buffer, offset: modelOffset, index: 2)
        let normalCount = detailed.count
        if trainMode {
            // Only the outsides of the cars: which way round that is on screen depends on the map's projection.
            if let place = detailed.first?.instance.position {
                func onScreen(_ east: Double, _ north: Double) -> SIMD2<Double> {
                    let clip = projection * SIMD4(Double(place.x) + east, Double(place.y) + north, Double(place.z), 1)
                    return SIMD2(clip.x / clip.w, clip.y / clip.w)
                }
                let corner = onScreen(0, 0), east = onScreen(1, 0) - corner, north = onScreen(0, 1) - corner
                encoder.setFrontFacing(east.x * north.y - east.y * north.x > 0 ? .counterClockwise : .clockwise)
                encoder.setCullMode(.back)
            }
            for group in groups {
                encoder.setVertexBufferOffset(modelOffset + group.start * MemoryLayout<Instance>.stride, index: 2)
                encoder.drawPrimitives(type: .triangle, vertexStart: carRanges[group.model].lowerBound, vertexCount: carRanges[group.model].count, instanceCount: group.count)
            }
        } else if normalCount > 0 { encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: vertexCount, instanceCount: normalCount) }
        if selected != nil {
            encoder.setVertexBuffer(buffer, offset: selectedOffset, index: 2)
            // From afar the chosen train is already in full view, in the same white as the others.
            if highlightSelected, !trainMode || close {
                encoder.setDepthStencilState(highlightDepth)
                uniforms.mode.x = 1
                encoder.setVertexBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
                encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
                if close {
                    for (i, car) in selectedCars.enumerated() where car.model >= 0 {
                        encoder.setVertexBufferOffset(selectedOffset + i * MemoryLayout<Instance>.stride, index: 2)
                        encoder.drawPrimitives(type: .triangle, vertexStart: carRanges[car.model].lowerBound, vertexCount: carRanges[car.model].count, instanceCount: 1)
                    }
                } else { encoder.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: vertexCount, instanceCount: selectedParts.count) }
            }
        }
        encoder.setCullMode(.none)
        // Up close a chosen train stands on a band of light instead of in a frame.
        if selected != nil, !close {
            encoder.setVertexBuffer(buffer, offset: selectedOffset, index: 2)
            uniforms.mode.x = 2
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
            encoder.setFragmentBytes(&uniforms, length: MemoryLayout<Uniforms>.stride, index: 1)
            encoder.setRenderPipelineState(outlinePipeline)
            encoder.setVertexBuffer(outlineBuffer, offset: 0, index: 0)
            encoder.drawPrimitives(type: .line, vertexStart: 0, vertexCount: outlineCount, instanceCount: selectedParts.count)
        }
        renderedVehicleCount = candidates.count
        compactVehicleCount = compact.count
        detailedVehicleCount = detailed.count
        modelVehicleCount = compact.count + detailed.count
        lastEncodeMilliseconds = (CACurrentMediaTime() - encodingStarted) * 1000
#if DEBUG
        if compact.count >= 2000, selectedID == nil {
            denseFrameCount += 1
            if denseEncodeSamples.count == 360 { denseEncodeSamples.removeFirst() }
            denseEncodeSamples.append(lastEncodeMilliseconds)
            if lastDenseFrameAt > 0 {
                if denseFrameSamples.count == 360 { denseFrameSamples.removeFirst() }
                denseFrameSamples.append((encodingStarted - lastDenseFrameAt) * 1000)
            }
            lastDenseFrameAt = encodingStarted
        } else { lastDenseFrameAt = 0 }
#endif
    }

    func hitTest(_ point: CGPoint) -> (id: String, distance: CGFloat)? {
        hitPoints.map { (id: $0.id, distance: hypot($0.point.x - point.x, $0.point.y - point.y), reach: $0.size) }
            .filter { $0.distance <= $0.reach }.min { $0.distance < $1.distance }.map { ($0.id, $0.distance) }
    }
#if DEBUG
    func testMotionPose() -> VehiclePose? {
        guard let id = selectedID ?? motionProbeID else { return nil }
        return motion.pose(id: id, time: CACurrentMediaTime(), now: Date())
    }
    func testMotionObservation() -> BusVehicle? {
        guard let id = selectedID ?? motionProbeID else { return nil }
        return motion.observation(id: id)
    }
    func testVisiblePoint(in bounds: CGRect) -> (id: String, point: CGPoint)? {
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        return hitPoints.filter { bounds.contains($0.point) }
            .min { hypot($0.point.x - center.x, $0.point.y - center.y) < hypot($1.point.x - center.x, $1.point.y - center.y) }
            .map { ($0.id, $0.point) }
    }
#endif

    private func matrix(_ m: MLNMatrix4) -> simd_double4x4 {
        // MLNMatrix4 stores four consecutive columns, matching the SDK's official Metal example.
        simd_double4x4(columns: (SIMD4(m.m00, m.m01, m.m02, m.m03), SIMD4(m.m10, m.m11, m.m12, m.m13),
                                SIMD4(m.m20, m.m21, m.m22, m.m23), SIMD4(m.m30, m.m31, m.m32, m.m33)))
    }

    private func mesh(compact: Bool = false) -> [Vertex] {
        if trainMode { return trainMesh() }
        var vertices: [Vertex] = []
        func triangle(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ c: SIMD3<Float>, color: SIMD3<Float>,
                      normal: SIMD3<Float>? = nil, material: Float = 0, wheelY: Float = 0) {
            let n = normal ?? simd_normalize(simd_cross(b - a, c - a))
            for p in [a,b,c] {
                vertices.append(Vertex(position: SIMD4(p.x,p.y,p.z,wheelY), normal: SIMD4(n.x,n.y,n.z,material),
                                       color: SIMD4(color.x,color.y,color.z,1)))
            }
        }
        func quad(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ c: SIMD3<Float>, _ d: SIMD3<Float>,
                  color: SIMD3<Float>, normal: SIMD3<Float>? = nil, material: Float = 0, wheelY: Float = 0) {
            triangle(a,b,c,color:color,normal:normal,material:material,wheelY:wheelY)
            triangle(a,c,d,color:color,normal:normal,material:material,wheelY:wheelY)
        }
        func shell(_ rings: [[SIMD3<Float>]], shade: Float) {
            for level in 1..<rings.count {
                for i in 0..<8 {
                    let j = (i + 1) % 8
                    quad(rings[level-1][i],rings[level-1][j],rings[level][j],rings[level][i], color: SIMD3(repeating: shade))
                }
            }
            let roof = rings.last!, center = roof.reduce(SIMD3<Float>.zero, +) / 8
            for i in 0..<8 { triangle(center,roof[i],roof[(i+1)%8],color:SIMD3(repeating: shade + 0.06),normal:SIMD3(0,0,1)) }
        }
        // Chamfered corners and a bevel into the roof retain the simple gray silhouette.
        let body = [bodyRing(width:2.42,length:11.66,z:0.42),bodyRing(width:2.55,length:11.8,z:0.64),
                    bodyRing(width:2.55,length:11.8,z:3.15),bodyRing(width:2.30,length:11.54,z:3.40)]
        shell(compact ? [body[0], body[2], body[3]] : body, shade:0.73)
        shell([bodyRing(width:1.65,length:3.8,z:3.40,y:-0.45),bodyRing(width:1.53,length:3.68,z:3.55,y:-0.45)],shade:0.77)
        let glass = SIMD3<Float>(0.33,0.36,0.38)
        quad(SIMD3(-1.04,5.91,1.99),SIMD3(1.04,5.91,1.99),SIMD3(1.04,5.91,3.05),SIMD3(-1.04,5.91,3.05),
             color:glass,normal:SIMD3(0,1,0),material:1)
        quad(SIMD3(-0.98,-5.91,2.11),SIMD3(0.98,-5.91,2.11),SIMD3(0.98,-5.91,3.0),SIMD3(-0.98,-5.91,3.0),
             color:glass,normal:SIMD3(0,-1,0),material:1)
        for side: Float in [-1,1] {
            let x = side * 1.281
            for (start, end): (Float, Float) in [(-5.2,-2.9),(-2.75,-0.45),(-0.30,2.0),(2.15,5.18)] {
                quad(SIMD3(x,start,1.92),SIMD3(x,end,1.92),SIMD3(x,end,3.0),SIMD3(x,start,3.0),
                     color:glass,normal:SIMD3(side,0,0),material:1)
            }
            for wheelY: Float in [-3.55,3.65] {
                if compact {
                    // The same four tire silhouettes, without subpixel cylinders/spokes.
                    let tireX = side * 1.38
                    quad(SIMD3(tireX,wheelY-0.43,0.12),SIMD3(tireX,wheelY+0.43,0.12),
                         SIMD3(tireX,wheelY+0.43,0.90),SIMD3(tireX,wheelY-0.43,0.90),
                         color:SIMD3(repeating:0.22),normal:SIMD3(side,0,0),material:2)
                    continue
                }
                let inner = side * 1.18, outer = side * 1.38, radius: Float = 0.49
                let hub = SIMD3<Float>(outer,wheelY,0.51)
                for i in 0..<20 {
                    let a = Float(i) * .pi / 10, b = Float(i+1) * .pi / 10
                    let p = SIMD3<Float>(outer,wheelY + cos(a)*radius,0.51 + sin(a)*radius)
                    let q = SIMD3<Float>(outer,wheelY + cos(b)*radius,0.51 + sin(b)*radius)
                    triangle(hub,p,q,color:SIMD3(repeating:0.22),normal:SIMD3(side,0,0),material:2,wheelY:wheelY)
                    quad(SIMD3(inner,p.y,p.z),p,q,SIMD3(inner,q.y,q.z),color:SIMD3(repeating:0.20),
                         normal:SIMD3(0,cos((a+b)/2),sin((a+b)/2)),material:2,wheelY:wheelY)
                    let hubP = SIMD3<Float>(outer + side*0.008,wheelY + cos(a)*0.235,0.51 + sin(a)*0.235)
                    let hubQ = SIMD3<Float>(outer + side*0.008,wheelY + cos(b)*0.235,0.51 + sin(b)*0.235)
                    triangle(SIMD3(outer + side*0.008,wheelY,0.51),hubP,hubQ,color:SIMD3(repeating:0.48),
                             normal:SIMD3(side,0,0),wheelY:wheelY)
                }
                // Four small spokes make rolling visible when zoomed in, without extra textures.
                for i in 0..<4 {
                    let a = Float(i) * .pi / 2
                    let along = SIMD2<Float>(cos(a),sin(a)), cross = SIMD2<Float>(-sin(a),cos(a)) * 0.025
                    let center = SIMD2<Float>(wheelY,0.51)
                    let short = along * Float(0.06), long = along * Float(0.23)
                    let innerSpoke = center + short, outerSpoke = center + long
                    let points: [SIMD2<Float>] = [innerSpoke - cross,outerSpoke - cross,outerSpoke + cross,innerSpoke + cross]
                    let x = outer + side*0.012
                    quad(SIMD3(x,points[0].x,points[0].y),SIMD3(x,points[1].x,points[1].y),
                         SIMD3(x,points[2].x,points[2].y),SIMD3(x,points[3].x,points[3].y),color:SIMD3(repeating:0.31),
                         normal:SIMD3(side,0,0),wheelY:wheelY)
                }
            }
            let lightX = side * 0.88
            quad(SIMD3(lightX-0.20,5.915,1.12),SIMD3(lightX+0.20,5.915,1.12),
                 SIMD3(lightX+0.20,5.915,1.25),SIMD3(lightX-0.20,5.915,1.25),
                 color:SIMD3(0.92,0.92,0.88),normal:SIMD3(0,1,0),material:3)
            quad(SIMD3(lightX-0.07,-5.915,1.14),SIMD3(lightX+0.07,-5.915,1.14),
                 SIMD3(lightX+0.07,-5.915,1.45),SIMD3(lightX-0.07,-5.915,1.45),
                 color:SIMD3(0.56,0.24,0.22),normal:SIMD3(0,-1,0),material:3)
        }
        return vertices
    }

    /// A train from afar: four plain cars on a plate of the line's colour. Up close `TrainModels` draws the real one.
    private func trainMesh() -> [Vertex] {
        var vertices: [Vertex] = []
        func quad(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ c: SIMD3<Float>, _ d: SIMD3<Float>, shade: SIMD3<Float>) {
            let n = simd_normalize(simd_cross(b - a, c - a))
            for p in [a, b, c, a, c, d] {
                vertices.append(Vertex(position: SIMD4(p.x, p.y, p.z, 0), normal: SIMD4(n.x, n.y, n.z, 0), color: SIMD4(shade.x, shade.y, shade.z, 1)))
            }
        }
        let top = SIMD3<Float>(0.74, 0.76, 0.79), side = SIMD3<Float>(0.60, 0.62, 0.66), end = SIMD3<Float>(0.52, 0.54, 0.58)
        let carLength: Float = 9.0, gap: Float = 0.6, halfWidth: Float = 1.4, floor: Float = 0.35, roof: Float = 3.35
        let total = carLength * 4 + gap * 3
        for car in 0..<4 {
            let y0 = -total / 2 + Float(car) * (carLength + gap), y1 = y0 + carLength
            let p = { (x: Float, y: Float, z: Float) in SIMD3<Float>(x, y, z) }
            quad(p(-halfWidth, y0, roof), p(halfWidth, y0, roof), p(halfWidth, y1, roof), p(-halfWidth, y1, roof), shade: top)
            quad(p(halfWidth, y0, floor), p(halfWidth, y1, floor), p(halfWidth, y1, roof), p(halfWidth, y0, roof), shade: side)
            quad(p(-halfWidth, y1, floor), p(-halfWidth, y0, floor), p(-halfWidth, y0, roof), p(-halfWidth, y1, roof), shade: side)
            quad(p(halfWidth, y1, floor), p(-halfWidth, y1, floor), p(-halfWidth, y1, roof), p(halfWidth, y1, roof), shade: end)
            quad(p(-halfWidth, y0, floor), p(halfWidth, y0, floor), p(halfWidth, y0, roof), p(-halfWidth, y0, roof), shade: end)
        }
        // The plate; material 4 takes the line's colour.
        let x = halfWidth + 0.62, y = total / 2 + 2, z = floor + 0.02
        for corner in [(-x, -y), (x, -y), (x, y), (-x, -y), (x, y), (-x, y)] {
            vertices.append(Vertex(position: SIMD4(corner.0, corner.1, z, 0), normal: SIMD4(0, 0, 1, 4), color: SIMD4(0.5, 0.5, 0.5, 1)))
        }
        return vertices
    }
    private func bodyRing(width: Float, length: Float, z: Float, y: Float = 0) -> [SIMD3<Float>] {
        let x = width/2, l = length/2, bevel: Float = min(0.22,width/5)
        return [SIMD3(-x+bevel,y-l,z),SIMD3(x-bevel,y-l,z),SIMD3(x,y-l+bevel,z),SIMD3(x,y+l-bevel,z),
                SIMD3(x-bevel,y+l,z),SIMD3(-x+bevel,y+l,z),SIMD3(-x,y+l-bevel,z),SIMD3(-x,y-l+bevel,z)]
    }

    private func outline() -> [Vertex] {
        let lower = bodyRing(width:trainMode ? 2.9 : 2.56,length:trainMode ? 37.9 : 11.81,z:trainMode ? 0.35 : 0.43), upper = bodyRing(width:trainMode ? 2.9 : 2.32,length:trainMode ? 37.9 : 11.56,z:trainMode ? 3.35 : 3.42)
        var edges: [(SIMD3<Float>,SIMD3<Float>)] = []
        for i in 0..<8 {
            edges.append((lower[i],lower[(i+1)%8])); edges.append((upper[i],upper[(i+1)%8]))
            if i % 2 == 0 { edges.append((lower[i],upper[i])) }
        }
        return edges.flatMap { a,b in [a,b].map { p in Vertex(position:SIMD4(p.x,p.y,p.z,0),normal:SIMD4(0,0,1,0),color:SIMD4(0.12,0.42,0.96,1)) } }
    }
}
