import SwiftUI
import MapLibre
import CoreLocation
import MetalKit
import TransitCore

// How everything on the map looks: its layers, symbols, signs, hills, and day and night.
extension NativeBusMap.Coordinator {
    /// YouBike docks: a small coloured dot per station at street zoom, with the number of
    /// bikes standing there once the camera is close enough to read it.
    func installBikes(_ style: MLNStyle) {
        let source = MLNShapeSource(identifier: "bike-stations", shape: nil, options: nil)
        style.addSource(source); bikeSource = source
        let dots = MLNCircleStyleLayer(identifier: "bike-station-dots", source: source)
        dots.minimumZoomLevel = 14.5
        dots.circleRadius = NSExpression(mglJSONObject: ["interpolate", ["linear"], ["zoom"], 14.5, 3.0, 17, 6.2, 19, 8.5])
        dots.circleColor = NSExpression(mglJSONObject: ["to-color", ["get", "tint"]])
        dots.circleStrokeColor = NSExpression(forConstantValue: UIColor.white)
        dots.circleStrokeWidth = NSExpression(mglJSONObject: ["interpolate", ["linear"], ["zoom"], 14.5, 0.9, 17, 1.8])
        dots.circlePitchAlignment = NSExpression(forConstantValue: "map")
        // On the street, so under the buses and under a train on the viaduct above it.
        if let vehicles = style.layer(withIdentifier: "native-buses") { style.insertLayer(dots, below: vehicles) } else { style.addLayer(dots) }
        let counts = MLNSymbolStyleLayer(identifier: "bike-station-counts", source: source)
        counts.minimumZoomLevel = 16.5
        counts.text = NSExpression(forKeyPath: "label")
        counts.textFontNames = NSExpression(forConstantValue: ["Noto Sans Bold", "Noto Sans Regular"])
        counts.textFontSize = NSExpression(mglJSONObject: ["interpolate", ["linear"], ["zoom"], 16.5, 9.5, 19, 12])
        counts.textHaloWidth = NSExpression(forConstantValue: 1.6)
        counts.textTranslation = NSExpression(forConstantValue: NSValue(cgVector: CGVector(dx: 0, dy: -13)))
        style.addLayer(counts)
    }
    /// Apple Maps keeps availability readable at a glance: green is stocked, amber is
    /// nearly empty, red has nothing to rent, grey means the app has no current count.
    static func bikeTint(_ supply: BikeSupply, dark: Bool) -> String {
        switch supply {
        case .plenty: return dark ? "#30D158" : "#1E7F3C"
        case .few: return dark ? "#FF9F0A" : "#B35900"
        case .empty: return dark ? "#FF453A" : "#D70015"
        case .suspended, .unknown: return dark ? "#8E8E93" : "#8A8A8E"
        }
    }

    func addStationLayer(id: String, style: MLNStyle) -> MLNShapeSource {
        let source = MLNShapeSource(identifier: id, shape: nil, options: nil)
        style.addSource(source)
        let layer = MLNSymbolStyleLayer(identifier: "\(id)-dot", source: source)
        layer.iconImageName = NSExpression(mglJSONObject: ["coalesce", ["get", "icon"], "selected-station-marker"])
        layer.iconAllowsOverlap = NSExpression(forConstantValue: true)
        style.addLayer(layer)
        return source
    }

    private var markerBlue: UIColor { UIColor(liveHex: darkMode ? MapChrome.walkingDark : RouteTint.general) }

    /// Every line keeps its own colour whether it runs in a tunnel, at grade or on a viaduct.
    /// Only at close street zoom does a viaduct's ground line step back, because the 3D deck
    /// above it carries the same colour and a second copy offset by the camera tilt reads as clutter.
    static func metroLineOpacity(dimmed: Bool, casing: Bool) -> NSExpression {
        let f = (dimmed ? (casing ? 0.18 : 0.14) : 1.0)
        func level(_ elevated: Double) -> [Any] {
            ["*", ["case", ["get", "focus"], f, f * (casing ? 0.1 : 0.22)],
             ["match", ["get", "structure"], "elevated", elevated, 1]]
        }
        return NSExpression(mglJSONObject: ["interpolate", ["linear"], ["zoom"], 15.5, level(1), 16.5, level(casing ? 0 : 0.25)])
    }

    /// The metro is drawn as part of the map itself, like Apple Maps' transit lines: full
    /// line colours on the ground beneath buildings and labels, widening with zoom.
    func installMetro(_ style: MLNStyle) {
        // The base map's grey OSM metro tracks would double every coloured line.
        for id in ["tunnel_transit_rail", "tunnel_transit_rail_hatching", "road_transit_rail",
                   "road_transit_rail_hatching", "bridge_transit_rail", "bridge_transit_rail_hatching"] {
            style.layer(withIdentifier: id)?.isVisible = false
        }
        func zoomed(_ stops: [Double: Double]) -> NSExpression {
            let head: [Any] = ["interpolate", ["exponential", 1.5], ["zoom"]]
            let tail: [Any] = stops.sorted { $0.key < $1.key }.flatMap { [$0.key, $0.value] as [Any] }
            return NSExpression(mglJSONObject: head + tail)
        }
        let source = MLNShapeSource(identifier: "metro-network", shape: nil, options: nil)
        style.addSource(source); metroSource = source
        let casing = MLNLineStyleLayer(identifier: "metro-network-casing", source: source)
        casing.lineColor = NSExpression(forConstantValue: UIColor.white)
        casing.lineWidth = zoomed([9: 2.6, 12: 4.8, 14: 6.8, 16: 8.6, 18: 11])
        casing.lineJoin = NSExpression(forConstantValue: "round"); casing.lineCap = NSExpression(forConstantValue: "round")
        let lines = MLNLineStyleLayer(identifier: "metro-network-lines", source: source)
        lines.lineColor = NSExpression(mglJSONObject: ["to-color", ["get", "color"]])
        lines.lineWidth = zoomed([9: 1.4, 12: 2.8, 14: 4.2, 16: 5.6, 18: 7.5])
        lines.lineJoin = NSExpression(forConstantValue: "round"); lines.lineCap = NSExpression(forConstantValue: "round")
        casing.lineOpacity = Self.metroLineOpacity(dimmed: false, casing: true)
        lines.lineOpacity = Self.metroLineOpacity(dimmed: false, casing: false)
        // Ground level: above streets, under 3D buildings and every label.
        if let below = style.layer(withIdentifier: "building") {
            style.insertLayer(casing, below: below); style.insertLayer(lines, below: below)
        } else { style.addLayer(casing); style.addLayer(lines) }
        installRail(style, below: casing)
        let stations = MLNShapeSource(identifier: "metro-stations", shape: nil, options: nil)
        style.addSource(stations); metroStationsSource = stations
        let dots = MLNCircleStyleLayer(identifier: "metro-station-dots", source: stations)
        dots.minimumZoomLevel = 11.5
        // Interchanges read as larger white stops with a dark rim, like the official map.
        dots.circleRadius = NSExpression(mglJSONObject: ["interpolate", ["linear"], ["zoom"],
            11.5, ["case", ["get", "transfer"], 3.4, 2.2], 14, ["case", ["get", "transfer"], 5.6, 3.8],
            17, ["case", ["get", "transfer"], 8, 5.6]])
        dots.circleColor = NSExpression(forConstantValue: UIColor.white)
        dots.circleStrokeColor = NSExpression(mglJSONObject: ["to-color", ["get", "rim"]])
        dots.circleStrokeWidth = NSExpression(mglJSONObject: ["interpolate", ["linear"], ["zoom"], 11.5, 1.2, 15, 2.2])
        dots.circlePitchAlignment = NSExpression(forConstantValue: "map")
        style.addLayer(dots)
        let names = MLNSymbolStyleLayer(identifier: "metro-station-names", source: stations)
        names.minimumZoomLevel = 12.5
        names.text = NSExpression(forKeyPath: "name")
        names.textFontNames = NSExpression(forConstantValue: ["Noto Sans Bold", "Noto Sans Regular"])
        names.textFontSize = NSExpression(mglJSONObject: ["interpolate", ["linear"], ["zoom"], 12.5, 10.5, 16, 13])
        names.textHaloWidth = NSExpression(forConstantValue: 1.6)
        names.textVariableAnchor = NSExpression(forConstantValue: ["top", "bottom", "left", "right"])
        names.textRadialOffset = NSExpression(forConstantValue: 0.95)
        names.symbolSortKey = NSExpression(mglJSONObject: ["case", ["get", "transfer"], 0, 1])
        // Interchanges stay labelled first; ordinary stations appear as room allows.
        style.addLayer(names)
        let exits = MLNShapeSource(identifier: "metro-exits", shape: nil, options: nil)
        style.addSource(exits); metroExitsSource = exits
        let labels = MLNSymbolStyleLayer(identifier: "metro-exit-labels", source: exits)
        labels.minimumZoomLevel = 16; labels.iconImageName = NSExpression(forKeyPath: "icon")
        labels.iconPadding = NSExpression(forConstantValue: 3)
        style.addLayer(labels)
    }
    /// 台鐵 and 高鐵 under the metro: the railway's own striped line, and the high-speed line in orange.
    private func installRail(_ style: MLNStyle, below: MLNStyleLayer) {
        let source = MLNShapeSource(identifier: "rail-network", shape: nil, options: nil)
        style.addSource(source); railSource = source
        func width(_ values: [Double]) -> NSExpression {
            NSExpression(mglJSONObject: ["interpolate", ["exponential", 1.5], ["zoom"], 6, values[0], 9, values[1], 12, values[2], 15, values[3], 18, values[4]])
        }
        let lines = MLNLineStyleLayer(identifier: "rail-network-lines", source: source)
        lines.lineColor = NSExpression(mglJSONObject: ["to-color", ["get", "color"]])
        lines.lineWidth = width([1.1, 1.7, 2.6, 4, 6.5]); lines.lineJoin = NSExpression(forConstantValue: "round")
        let ties = MLNLineStyleLayer(identifier: "rail-network-ties", source: source)
        ties.predicate = NSPredicate(format: "fast == NO"); ties.minimumZoomLevel = 9
        ties.lineColor = NSExpression(forConstantValue: UIColor.white)
        ties.lineWidth = width([0.5, 0.8, 1.4, 2.4, 4.3]); ties.lineDashPattern = NSExpression(forConstantValue: [4, 4])
        style.insertLayer(lines, below: below); style.insertLayer(ties, below: below)
        let stations = MLNShapeSource(identifier: "rail-stations", shape: nil, options: nil)
        style.addSource(stations); railStationsSource = stations
        // The stations most trains call at come first; the small ones appear with the towns around them.
        for (suffix, condition, dotZoom, nameZoom) in [("major", "major == YES", 7.5, 8.5), ("minor", "major == NO", 10.5, 11.5)] {
            let dots = MLNCircleStyleLayer(identifier: "rail-station-dots-" + suffix, source: stations)
            dots.predicate = NSPredicate(format: condition); dots.minimumZoomLevel = Float(dotZoom)
            dots.circleRadius = NSExpression(mglJSONObject: ["interpolate", ["linear"], ["zoom"], 7.5, 2.2, 12, 3.6, 17, 7])
            dots.circleColor = NSExpression(forConstantValue: UIColor.white)
            dots.circleStrokeColor = NSExpression(mglJSONObject: ["to-color", ["get", "color"]])
            dots.circleStrokeWidth = NSExpression(mglJSONObject: ["interpolate", ["linear"], ["zoom"], 7.5, 1.2, 15, 2.4])
            dots.circlePitchAlignment = NSExpression(forConstantValue: "map")
            style.addLayer(dots)
            let names = MLNSymbolStyleLayer(identifier: "rail-station-names-" + suffix, source: stations)
            names.predicate = NSPredicate(format: condition); names.minimumZoomLevel = Float(nameZoom)
            names.text = NSExpression(forKeyPath: "name")
            names.textFontNames = NSExpression(forConstantValue: ["Noto Sans Bold", "Noto Sans Regular"])
            names.textFontSize = NSExpression(mglJSONObject: ["interpolate", ["linear"], ["zoom"], 8.5, 11, 16, 13.5])
            names.textHaloWidth = NSExpression(forConstantValue: 1.6)
            names.textVariableAnchor = NSExpression(forConstantValue: ["top", "bottom", "left", "right"])
            names.textRadialOffset = NSExpression(forConstantValue: 0.95)
            style.addLayer(names)
        }
    }

    /// Street-level stop: a white disc with a blue rim and bus glyph, like Apple Maps transit stops.
    private func stationIcon(size: CGFloat, symbol: String = "bus.fill") -> UIImage {
        UIGraphicsImageRenderer(size: CGSize(width: size + 6, height: size + 6)).image { context in
            let rect = CGRect(x: 3, y: 3, width: size, height: size)
            context.cgContext.setShadow(offset: CGSize(width: 0, height: 1), blur: 2.5, color: UIColor.black.withAlphaComponent(0.25).cgColor)
            let disc = UIBezierPath(ovalIn: rect)
            UIColor(liveHex: darkMode ? "#2C2C2E" : "#FFFFFF").setFill(); disc.fill()
            context.cgContext.setShadow(offset: .zero, blur: 0, color: nil)
            markerBlue.setStroke(); disc.lineWidth = max(1.5, size * 0.09); disc.stroke()
            let glyph = UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: size * 0.48, weight: .semibold))?
                .withTintColor(markerBlue, renderingMode: .alwaysOriginal)
            glyph?.draw(in: rect.insetBy(dx: size * 0.25, dy: size * 0.25))
        }
    }

    /// A teardrop pin whose tip sits at the image centre, so every symbol layer
    /// can keep its default centre anchor and existing hit testing.
    /// `label` draws a number instead of a symbol: the stops of a trip with several stops.
    func pinIcon(symbol: String, color: UIColor, width: CGFloat = 30, label: String? = nil) -> UIImage {
        let height = width * 1.3
        return UIGraphicsImageRenderer(size: CGSize(width: width + 6, height: height * 2)).image { context in
            let tip = CGPoint(x: 3 + width / 2, y: height)
            let radius = width / 2
            let center = CGPoint(x: tip.x, y: tip.y - height + radius + 1)
            let path = UIBezierPath()
            path.move(to: tip)
            path.addCurve(to: CGPoint(x: center.x - radius, y: center.y), controlPoint1: CGPoint(x: tip.x - radius * 0.35, y: tip.y - radius * 0.45),
                          controlPoint2: CGPoint(x: center.x - radius, y: center.y + radius * 0.75))
            path.addArc(withCenter: center, radius: radius, startAngle: .pi, endAngle: 0, clockwise: true)
            path.addCurve(to: tip, controlPoint1: CGPoint(x: center.x + radius, y: center.y + radius * 0.75),
                          controlPoint2: CGPoint(x: tip.x + radius * 0.35, y: tip.y - radius * 0.45))
            path.close()
            context.cgContext.setShadow(offset: CGSize(width: 0, height: 1.5), blur: 3, color: UIColor.black.withAlphaComponent(0.3).cgColor)
            color.setFill(); path.fill()
            context.cgContext.setShadow(offset: .zero, blur: 0, color: nil)
            UIColor.white.setStroke(); path.lineWidth = 1.5; path.stroke()
            let glyphSize = radius * 1.05
            if let label {
                let text = NSAttributedString(string: label, attributes: [
                    .font: UIFont.systemFont(ofSize: radius * 1.15, weight: .heavy), .foregroundColor: UIColor.white])
                let size = text.size()
                text.draw(at: CGPoint(x: center.x - size.width / 2, y: center.y - size.height / 2))
                return
            }
            UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: glyphSize, weight: .bold))?
                .withTintColor(.white, renderingMode: .alwaysOriginal)
                .draw(in: CGRect(x: center.x - glyphSize / 2, y: center.y - glyphSize / 2, width: glyphSize, height: glyphSize))
        }
    }

    private func journeyStopIcon(color: UIColor? = nil) -> UIImage {
        UIGraphicsImageRenderer(size: CGSize(width: 14, height: 14)).image { _ in
            let circle = UIBezierPath(ovalIn: CGRect(x: 2.5, y: 2.5, width: 9, height: 9))
            UIColor(liveHex: darkMode ? "#2C2C2E" : "#FFFFFF").setFill(); circle.fill()
            (color ?? markerBlue).setStroke(); circle.lineWidth = 2.2; circle.stroke()
        }
    }
    func tripIcon(_ kind: String, route: String) -> String {
        let hex = RouteTint.mapHex(for: route, dark: darkMode)
        let name = "journey-\(kind)-\(hex)"
        guard !tintedTripIcons.contains(name), let style = map?.style else { return name }
        let color = UIColor(liveHex: hex)
        let image = kind == "waypoint" ? journeyStopIcon(color: color)
            : journeyEndpointIcon(symbol: kind == "alighting" ? "arrow.down" : RouteTint.train(route) != nil ? "train.side.front.car" : model.metadata.metro.lines.first(where: { $0.name == route }).map { $0.mode == .ferry ? "ferry.fill" : "tram.fill" } ?? "bus.fill", color: color)
        style.setImage(image, forName: name); tintedTripIcons.insert(name)
        return name
    }

    /// The yellow exit plate of `ExitSign`, larger and with the walking person where a route uses the exit.
    func exitSign(_ number: String?, entering: Bool? = nil) -> String {
        let text = number ?? ExitSign.unnumbered
        let name = "exit-sign-\(text)" + (entering.map { $0 ? "-in" : "-out" } ?? "")
        guard !tintedTripIcons.contains(name), let style = map?.style else { return name }
        let rounded = UIFont.systemFont(ofSize: entering == nil ? 11 : 14, weight: .bold)
        let font = rounded.fontDescriptor.withDesign(.rounded).map { UIFont(descriptor: $0, size: rounded.pointSize) } ?? rounded
        let label = NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: UIColor(liveHex: ExitSign.ink)])
        let person = entering.flatMap {
            UIImage(systemName: ExitSign.symbol(entering: $0), withConfiguration: UIImage.SymbolConfiguration(pointSize: 12, weight: .bold))?
                .withTintColor(UIColor(liveHex: ExitSign.ink), renderingMode: .alwaysOriginal)
        }
        let words = label.size(), height: CGFloat = entering == nil ? 17 : 23
        let content = words.width + (person.map { $0.size.width + 3 } ?? 0)
        let plate = CGRect(x: 3, y: 3, width: max(height, ceil(content) + 10), height: height)
        style.setImage(UIGraphicsImageRenderer(size: CGSize(width: plate.width + 6, height: height + 6)).image { context in
            let path = UIBezierPath(roundedRect: plate, cornerRadius: entering == nil ? 4.5 : 6)
            context.cgContext.setShadow(offset: CGSize(width: 0, height: 1), blur: 2, color: UIColor.black.withAlphaComponent(0.28).cgColor)
            UIColor(liveHex: ExitSign.yellow).setFill(); path.fill()
            context.cgContext.setShadow(offset: .zero, blur: 0, color: nil)
            UIColor.white.setStroke(); path.lineWidth = 1.5; path.stroke()
            var x = plate.midX - content / 2
            if let person {
                person.draw(at: CGPoint(x: x, y: plate.midY - person.size.height / 2)); x += person.size.width + 3
            }
            label.draw(at: CGPoint(x: x, y: plate.midY - words.height / 2))
        }, forName: name)
        tintedTripIcons.insert(name)
        return name
    }

    func journeyEndpointIcon(symbol: String, color: UIColor) -> UIImage {
        UIGraphicsImageRenderer(size: CGSize(width: 30, height: 30)).image { context in
            let circle = UIBezierPath(ovalIn: CGRect(x: 4, y: 4, width: 22, height: 22))
            context.cgContext.setShadow(offset: CGSize(width: 0, height: 1), blur: 2.5, color: UIColor.black.withAlphaComponent(0.28).cgColor)
            color.setFill(); circle.fill()
            context.cgContext.setShadow(offset: .zero, blur: 0, color: nil)
            UIColor.white.setStroke(); circle.lineWidth = 2; circle.stroke()
            UIImage(systemName: symbol, withConfiguration: UIImage.SymbolConfiguration(pointSize: 11, weight: .bold))?
                .withTintColor(.white, renderingMode: .alwaysOriginal).draw(in: CGRect(x: 9.5, y: 9.5, width: 11, height: 11))
        }
    }

    /// Direction marks drawn along the selected line; the image points along +x.
    func routeChevron() -> UIImage {
        UIGraphicsImageRenderer(size: CGSize(width: 12, height: 12)).image { _ in
            let path = UIBezierPath()
            path.move(to: CGPoint(x: 4, y: 2.5)); path.addLine(to: CGPoint(x: 8.5, y: 6)); path.addLine(to: CGPoint(x: 4, y: 9.5))
            UIColor.white.setStroke(); path.lineWidth = 2; path.lineCapStyle = .round; path.lineJoinStyle = .round; path.stroke()
        }
    }

    /// Point-of-interest categories, coloured like Apple Maps. Keep in sync with taipei.json.
    static let poiCategories: [(name: String, symbol: String, hex: String, darkHex: String, classes: [String])] = [
        ("poi-food", "fork.knife", "#E8730C", "#FF9F45", ["restaurant", "fast_food", "bar", "beer", "bakery", "ice_cream"]),
        ("poi-cafe", "cup.and.saucer.fill", "#E8730C", "#FF9F45", ["cafe"]),
        ("poi-shop", "bag.fill", "#C99700", "#F2C94C", ["shop", "clothing_store", "alcohol_shop", "butcher", "jewelry", "books", "mobile_phone", "music"]),
        ("poi-grocery", "cart.fill", "#C99700", "#F2C94C", ["grocery"]),
        ("poi-health", "cross.fill", "#E0405E", "#FF7A93", ["hospital", "pharmacy", "dentist", "doctors", "veterinary"]),
        ("poi-education", "graduationcap.fill", "#9A6B3F", "#D4A373", ["school", "college", "library", "kindergarten"]),
        ("poi-park", "leaf.fill", "#3E9B4F", "#6FCF7F", ["park", "garden", "playground", "zoo"]),
        ("poi-culture", "star.fill", "#C2479C", "#E889CB", ["museum", "art_gallery", "attraction", "monument", "castle", "theatre", "cinema"]),
        ("poi-lodging", "bed.double.fill", "#7B61D9", "#A99BFF", ["lodging"]),
        ("poi-service", "building.columns.fill", "#6E7C91", "#A7B3C6", ["bank", "post", "town_hall", "police", "fire_station"]),
        ("poi-worship", "building.fill", "#8A8A8E", "#B8B8BD", ["place_of_worship"]),
        ("poi-rail", "tram.fill", "#2F7BE5", "#6EA8FF", ["railway"]),
    ]
    /// Category colours lifted for the dark map, matched on the place class.
    static let poiDarkTextColor: NSExpression = {
        var match: [Any] = ["match", ["get", "class"]]
        for category in poiCategories { match.append(category.classes); match.append(category.darkHex) }
        match.append("#C7C9CF")
        return NSExpression(mglJSONObject: ["to-color", match])
    }()
    private func poiIcon(symbol: String, color: UIColor) -> UIImage {
        UIGraphicsImageRenderer(size: CGSize(width: 24, height: 24)).image { _ in
            let disc = UIBezierPath(ovalIn: CGRect(x: 1.5, y: 1.5, width: 21, height: 21))
            color.setFill(); disc.fill()
            UIColor.white.setStroke(); disc.lineWidth = 1.5; disc.stroke()
            let configuration = UIImage.SymbolConfiguration(pointSize: 10.5, weight: .bold)
            if let glyph = UIImage(systemName: symbol, withConfiguration: configuration)?.withTintColor(.white, renderingMode: .alwaysOriginal) {
                glyph.draw(in: CGRect(x: 12 - glyph.size.width / 2, y: 12 - glyph.size.height / 2, width: glyph.size.width, height: glyph.size.height))
            }
        }
    }
    func installMarkerImages(_ style: MLNStyle) {
        tintedTripIcons = []
        for category in Self.poiCategories {
            style.setImage(poiIcon(symbol: category.symbol, color: UIColor(liveHex: darkMode ? category.darkHex : category.hex)), forName: category.name)
        }
        style.setImage(stationIcon(size: 22), forName: "station-marker")
        style.setImage(stationIcon(size: 22, symbol: "tram.fill"), forName: "metro-station-marker")
        style.setImage(stationIcon(size: 22, symbol: "ferry.fill"), forName: "pier-station-marker")
        style.setImage(stationIcon(size: 22, symbol: "train.side.front.car"), forName: "rail-station-marker")
        style.setImage(pinIcon(symbol: "train.side.front.car", color: markerBlue), forName: "selected-rail-station-marker")
        style.setImage(pinIcon(symbol: "bus.fill", color: markerBlue), forName: "selected-station-marker")
        style.setImage(pinIcon(symbol: "tram.fill", color: markerBlue), forName: "selected-metro-station-marker")
        style.setImage(pinIcon(symbol: "flag.fill", color: UIColor(liveHex: darkMode ? "#FF6961" : "#D93636"), width: 26), forName: "destination-marker")
        style.setImage(journeyStopIcon(), forName: "journey-waypoint")
        style.setImage(journeyEndpointIcon(symbol: "bus.fill", color: markerBlue), forName: "journey-boarding")
        style.setImage(journeyEndpointIcon(symbol: "arrow.down", color: markerBlue), forName: "journey-alighting")
        style.setImage(journeyEndpointIcon(symbol: "figure.walk", color: markerBlue), forName: "journey-entrance")
        style.setImage(pinIcon(symbol: "flag.fill", color: UIColor(liveHex: darkMode ? "#FF6961" : "#D93636"), width: 26), forName: "journey-destination")
    }

    func captureDayPalette(_ style: MLNStyle) {
        dayPaints = [:]
        // Metro layers carry their own line colours in both appearances.
        for layer in style.layers where !layer.identifier.hasPrefix("metro-") {
            var paints: [String: NSExpression] = [:]
            if let layer = layer as? MLNBackgroundStyleLayer { paints["background"] = layer.backgroundColor }
            if let layer = layer as? MLNFillStyleLayer {
                paints["fill"] = layer.fillColor; paints["outline"] = layer.fillOutlineColor
                paints["pattern"] = layer.fillPattern
            }
            if let layer = layer as? MLNLineStyleLayer { paints["line"] = layer.lineColor }
            if let layer = layer as? MLNSymbolStyleLayer {
                paints["text"] = layer.textColor; paints["halo"] = layer.textHaloColor
                paints["labelField"] = layer.text
            }
            dayPaints[layer.identifier] = paints
        }
    }

    /// Terrain relief is baked ahead of time, as mainstream maps do, into one bundled
    /// Web-Mercator image for greater Taipei. Drawing it is a plain texture blend, so camera
    /// flights never wait on on-device elevation processing.
    /// Shaded hills: greater Taipei in fine detail inside the whole island, one fading into the other.
    func installRelief(_ style: MLNStyle) {
        guard style.source(withIdentifier: "relief") == nil else { return }
        for (id, file, north, south, west, east) in [("relief-island", "hillshade-island", 25.40, 21.80, 119.95, 122.10),
                                                     ("relief", "hillshade-taipei", 25.36, 24.55, 120.95, 122.10)] {
            guard let url = Bundle.main.url(forResource: file, withExtension: "png"), let image = UIImage(contentsOfFile: url.path) else { continue }
            let quad = MLNCoordinateQuad(topLeft: CLLocationCoordinate2D(latitude: north, longitude: west),
                                         bottomLeft: CLLocationCoordinate2D(latitude: south, longitude: west),
                                         bottomRight: CLLocationCoordinate2D(latitude: south, longitude: east),
                                         topRight: CLLocationCoordinate2D(latitude: north, longitude: east))
            let source = MLNImageSource(identifier: id, coordinateQuad: quad, image: image)
            style.addSource(source)
            let layer = MLNRasterStyleLayer(identifier: id, source: source)
            layer.maximumZoomLevel = 15
            layer.rasterFadeDuration = NSExpression(forConstantValue: 0)
            if let water = style.layer(withIdentifier: "waterway_tunnel") { style.insertLayer(layer, below: water) }
            else { style.addLayer(layer) }
        }
        applyReliefAppearance()
    }
    private func applyReliefAppearance() {
        // Relief reads as a backdrop, like the mainstream maps: strongest when the whole region
        // is in view, eased off at city scale where buses and labels need the contrast.
        let peak = darkMode ? 0.5 : 0.78
        for id in ["relief-island", "relief"] {
            guard let layer = map?.style?.layer(withIdentifier: id) as? MLNRasterStyleLayer else { continue }
            layer.rasterOpacity = NSExpression(mglJSONObject: ["interpolate", ["linear"], ["zoom"],
                5, 0, 7, peak * 0.8, 9, peak, 10, peak * 0.85, 12, peak * 0.7, 13.5, peak * 0.35, 14.5, 0])
            // Dark mode keeps the shadows but dims the highlights so slopes do not glow; light mode
            // lifts the deepest shadows a little so valleys stay green rather than turning muddy.
            layer.maximumRasterBrightness = NSExpression(forConstantValue: darkMode ? 0.35 : 1)
            layer.minimumRasterBrightness = NSExpression(forConstantValue: darkMode ? 0 : 0.1)
        }
    }

    /// The layers the map's style fills with a picture (ios/structure-check.py compares them with it).
    private static let patternedFills: Set<String> = ["landcover_wetland", "road_area_pattern"]
    private func applyBasePalette(_ style: MLNStyle) {
        func color(_ value: String) -> NSExpression { NSExpression(forConstantValue: UIColor(liveHex: value)) }
        for (id, day) in dayPaints {
            guard let layer = style.layer(withIdentifier: id) else { continue }
            if let layer = layer as? MLNBackgroundStyleLayer {
                layer.backgroundColor = darkMode ? color("#1C1D20") : day["background"]
            }
            if let layer = layer as? MLNFillStyleLayer {
                let shade: String
                if id.contains("water") { shade = "#1D3A52" }
                else if ["park", "wood", "grass", "wetland", "cemetery", "pitch", "farmland"].contains(where: id.contains) { shade = "#21352A" }
                else if id.contains("commercial") { shade = "#2B2826" }
                else if id.contains("industrial") { shade = "#26252B" }
                else if id.contains("building") { shade = "#2E3035" }
                else if id.contains("hospital") { shade = "#33282B" }
                else if id.contains("sand") { shade = "#2F2D25" }
                else { shade = "#222327" }
                layer.fillColor = darkMode ? color(shade) : day["fill"]
                layer.fillOutlineColor = darkMode ? color(shade) : day["outline"]
                // A pattern is a picture made for the day and covers the colour. Writing a captured empty
                // pattern back to ordinary fills stops them drawing, so water and parks vanished.
                if Self.patternedFills.contains(id) { layer.fillPattern = darkMode ? nil : day["pattern"] }
            }
            if let layer = layer as? MLNLineStyleLayer {
                let shade: String
                if id.contains("casing") { shade = "#151618" }
                else if id.contains("water") { shade = "#24465F" }
                else if id.contains("boundary") { shade = "#5A5D66" }
                else if id.contains("motorway") { shade = "#7B6838" }
                else if id.contains("trunk") { shade = "#5E5A4C" }
                else if id.contains("rail") { shade = "#4A4C52" }
                else { shade = "#45474D" }
                layer.lineColor = darkMode ? color(shade) : day["line"]
            }
            if let layer = layer as? MLNSymbolStyleLayer {
                if id.hasPrefix("poi") {
                    // Places keep their category colour, lifted for the dark map.
                    layer.textColor = darkMode ? Self.poiDarkTextColor : day["text"]
                } else {
                    layer.textColor = darkMode ? color(id.contains("water") ? "#7FB2DA" : "#C7C9CF") : day["text"]
                }
                layer.textHaloColor = darkMode ? color("#1C1D20") : day["halo"]
            }
        }
    }

    func applyAppearance(_ style: MLNStyle) {
        applyBasePalette(style)
        applyReliefAppearance()
        applyLabelLanguage(style)
        // Light map colours come from the bundled style; dark mode uses the
        // neutral palette in applyBasePalette. Route lines carry their own tint.
        (style.layer(withIdentifier: "selected-route-casing") as? MLNLineStyleLayer)?.lineColor = NSExpression(forConstantValue: UIColor(liveHex: darkMode ? "#101215" : "#FFFFFF"))
        (style.layer(withIdentifier: "journey-walking-line") as? MLNLineStyleLayer)?.lineColor = NSExpression(forConstantValue: UIColor(liveHex: darkMode ? MapChrome.walkingDark : MapChrome.walkingLight))
        (style.layer(withIdentifier: "journey-walking-casing") as? MLNLineStyleLayer)?.lineColor = NSExpression(forConstantValue: UIColor(liveHex: darkMode ? "#101215" : "#FFFFFF"))
        (style.layer(withIdentifier: "journey-cycling-casing") as? MLNLineStyleLayer)?.lineColor = NSExpression(forConstantValue: UIColor(liveHex: darkMode ? "#101215" : "#FFFFFF"))
        (style.layer(withIdentifier: "building-3d") as? MLNFillExtrusionStyleLayer)?.fillExtrusionColor = NSExpression(forConstantValue: UIColor(liveHex: darkMode ? "#34363C" : "#E6E3DB"))
        for id in ["journey-stop-names", "journey-flagged-names", "journey-local-names", "journey-waypoint-names", "journey-destination-name", "nearby-station-names", "bike-station-counts"] {
            if let names = style.layer(withIdentifier: id) as? MLNSymbolStyleLayer {
                names.textColor = NSExpression(forConstantValue: UIColor(liveHex: darkMode ? "#F2F2F7" : "#1F3F66"))
                names.textHaloColor = NSExpression(forConstantValue: UIColor(liveHex: darkMode ? "#1C1D20" : "#FFFFFF"))
                names.textHaloWidth = NSExpression(forConstantValue: 2)
            }
        }
        installMarkerImages(style)
    }

    func applyLabelLanguage(_ style: MLNStyle) {
        for (id, fields) in dayPaints {
            guard let layer = style.layer(withIdentifier: id) as? MLNSymbolStyleLayer,
                  let original = fields["labelField"], String(describing: original.mgl_jsonExpressionObject).contains("name:zh") else { continue }
            layer.text = model.language == .english
                ? NSExpression(mglJSONObject: ["coalesce", ["get", "name:en"], ["get", "name_en"], ["get", "name:latin"], ["get", "name"]]) : original
        }
    }
}
