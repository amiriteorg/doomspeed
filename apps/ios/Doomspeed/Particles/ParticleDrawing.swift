import DoomCore
import simd
import UIKit

/// The places particles gather in to draw an answer. Built on the CPU, once per change.
struct ParticleDrawing {
    var targets: [ParticleTarget] = []
    var center: CGPoint
    var rotation = simd_quatf(angle: 0, axis: [0, 1, 0])
    var backLimit: Float = -1e6

    static func make(_ scene: Instant.Scene, in card: CGSize, isDark: Bool, at date: Date, capacity: Int) -> ParticleDrawing {
        let radius = Float(min(card.width * 0.4, card.height * 0.45))
        // On the left, in line with the words under it.
        var drawing = ParticleDrawing(center: CGPoint(x: CGFloat(radius), y: card.height / 2))
        switch scene {
        case .globe(let from, let to): drawing.globe(from: from, to: to, radius: radius, isDark: isDark)
        case .clock(let zone, let isNight, let frozen): drawing.clock(zone: zone, isNight: isNight, date: frozen ?? date, radius: radius)
        case .split(let shares, let tip): drawing.split(shares: shares, tip: tip, radius: radius, isDark: isDark)
        case .surface(let source):
            drawing.center.x = CGFloat(radius) * 1.25
            drawing.surface(source, radius: radius * 1.12, isDark: isDark)
        case .emoji(let emoji):
            drawing.picture(of: NSAttributedString(string: emoji, attributes: [.font: UIFont.systemFont(ofSize: 160)]), size: radius * 2, capacity: capacity)
        // The answer is a word or a colour, and the card says it already.
        case .color, .number: break
        case .days(let count): drawing.days(count, radius: radius, isDark: isDark, capacity: capacity)
        }
        return drawing
    }

    /// What was asked for is lit, everything around it is in ink.
    private static func light(_ isDark: Bool) -> SIMD4<Float> { Theme.particle(isDark ? Theme.lime : Theme.olive) }
    private static func ink(_ isDark: Bool) -> SIMD4<Float> { Theme.particle(isDark ? Theme.white : Theme.black) }

    private mutating func add(_ x: Float, _ y: Float, _ z: Float = 0, size: Float, _ color: SIMD4<Float>) {
        targets.append(ParticleTarget(place: [x, y, z, size], color: color))
    }

    private static func sphere(latitude: Double, longitude: Double) -> SIMD3<Float> {
        let latitude = latitude * .pi / 180, longitude = longitude * .pi / 180
        return [Float(cos(latitude) * sin(longitude)), Float(-sin(latitude)), Float(cos(latitude) * cos(longitude))]
    }

    // MARK: Globe

    /// Dots on land, in rows of latitude.
    private static let land: [SIMD3<Float>] = {
        var dots: [SIMD3<Float>] = []
        let step = 1.22
        for latitude in stride(from: -84.0, through: 84, by: step) {
            let count = max(1, Int((360 / step * cos(latitude * .pi / 180)).rounded()))
            for column in 0..<count {
                let longitude = -180 + (Double(column) + 0.5) * 360 / Double(count)
                if Atlas.shared.isLand(latitude: latitude, longitude: longitude) { dots.append(sphere(latitude: latitude, longitude: longitude)) }
            }
        }
        return dots
    }()

    private mutating func globe(from: Place?, to: Place?, radius: Float, isDark: Bool) {
        let ink = Self.ink(isDark), light = Self.light(isDark)
        targets.reserveCapacity(Self.land.count + 900)
        for dot in Self.land { add(dot.x * radius, dot.y * radius, dot.z * radius, size: radius * 0.0152, ink) }

        let places = [from, to].compactMap(\.self)
        for place in places {
            let spot = Self.sphere(latitude: place.latitude, longitude: place.longitude)
            let east = simd_normalize(simd_cross([0, 1, 0], spot)), north = simd_cross(spot, east)
            for index in 0..<46 {
                let angle = Float(index) * 2.39996, distance = 0.024 * (Float(index) / 46).squareRoot()
                let dot = (spot * 1.004 + (east * cos(angle) + north * sin(angle)) * distance) * radius
                add(dot.x, dot.y, dot.z, size: radius * 0.014, light)
            }
            for index in 0..<34 {
                let angle = Float(index) / 34 * 2 * .pi
                let dot = (spot * 1.004 + (east * cos(angle) + north * sin(angle)) * 0.056) * radius
                add(dot.x, dot.y, dot.z, size: radius * 0.0105, light)
            }
        }
        if let from, let to {
            let start = Self.sphere(latitude: from.latitude, longitude: from.longitude), end = Self.sphere(latitude: to.latitude, longitude: to.longitude)
            let angle = acos(min(1, max(-1, simd_dot(start, end))))
            if angle > 0.01 {
                let count = 180 + Int(angle * 210)
                for index in 0...count {
                    let t = Float(index) / Float(count)
                    let along = (start * sin((1 - t) * angle) + end * sin(t * angle)) / sin(angle)
                    let dot = along * (1.004 + 0.16 * sin(t * .pi) * min(1, angle / 1.6)) * radius
                    add(dot.x, dot.y, dot.z, size: radius * 0.0165, light)
                }
            }
        }

        // Look at the middle of the places, but not from so far north that the map stops being familiar.
        var latitude = 18.0, longitude = -32.0
        if let only = places.first {
            latitude = only.latitude * 0.75
            longitude = only.longitude
            if places.count == 2 {
                var gap = places[1].longitude - only.longitude
                if gap > 180 { gap -= 360 } else if gap < -180 { gap += 360 }
                longitude = only.longitude + gap / 2
                latitude = (only.latitude + places[1].latitude) / 2 * 0.85
            }
        }
        rotation = simd_quatf(angle: Float(-latitude * .pi / 180), axis: [1, 0, 0]) * simd_quatf(angle: Float(-longitude * .pi / 180), axis: [0, 1, 0])
        backLimit = -radius * 0.04
    }

    // MARK: Clock

    private mutating func clock(zone: String, isNight: Bool, date: Date, radius: Float) {
        let ink = Self.ink(isNight), light = Self.light(isNight)
        for ring in 0..<2 {
            let distance = radius * (ring == 0 ? 1 : 0.986), count = 620
            for index in 0..<count {
                let angle = Float(index) / Float(count) * 2 * .pi
                add(cos(angle) * distance, sin(angle) * distance, size: radius * 0.0095, ink * [1, 1, 1, ring == 0 ? 1 : 0.45])
            }
        }
        for hour in 0..<12 {
            let angle = Float(hour) / 12 * 2 * .pi
            for step in 0..<14 {
                let distance = radius * (0.8 + 0.085 * Float(step) / 13)
                add(sin(angle) * distance, -cos(angle) * distance, size: radius * 0.021, ink)
            }
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: zone) ?? .current
        let parts = calendar.dateComponents([.hour, .minute, .second], from: date)
        let second = Float(parts.second ?? 0), minute = Float(parts.minute ?? 0) + second / 60, hour = Float((parts.hour ?? 0) % 12) + minute / 60
        hand(turn: hour / 12, from: -0.06, to: 0.5, width: 5, dots: 150, radius: radius, size: 0.03, ink)
        hand(turn: minute / 60, from: -0.06, to: 0.76, width: 4, dots: 190, radius: radius, size: 0.024, ink)
        hand(turn: second / 60, from: -0.16, to: 0.86, width: 1, dots: 190, radius: radius, size: 0.013, light)
        for index in 0..<50 {
            let angle = Float(index) * 2.39996, distance = radius * 0.034 * (Float(index) / 50).squareRoot()
            add(cos(angle) * distance, sin(angle) * distance, size: radius * 0.016, light)
        }
    }

    private mutating func hand(turn: Float, from: Float, to: Float, width: Int, dots: Int, radius: Float, size: Float, _ color: SIMD4<Float>) {
        let angle = turn * 2 * .pi, along = SIMD2<Float>(sin(angle), -cos(angle)), across = SIMD2<Float>(cos(angle), sin(angle))
        let rows = dots / width
        for row in 0..<rows {
            let distance = radius * (from + (to - from) * Float(row) / Float(rows - 1))
            for column in 0..<width {
                let place = along * distance + across * (Float(column) - Float(width - 1) / 2) * radius * size * 0.42
                add(place.x, place.y, size: radius * size, color)
            }
        }
    }

    // MARK: Bills and days

    private mutating func split(shares: Int, tip: Double, radius: Float, isDark: Bool) {
        let ink = Self.ink(isDark), light = Self.light(isDark)
        let total = 2600, each = max(12, total / shares)
        let columns = Int(ceil((Double(shares) * 1.0).squareRoot())), rows = (shares + columns - 1) / columns
        let cell = radius * 2 / Float(max(columns, rows)), disc = shares == 1 ? radius : cell * 0.47
        let dot = disc / Float(each).squareRoot() * 1.12
        // The tip is the outer rim of every share, in proportion.
        let rim = Int((Double(each) * tip / (1 + tip)).rounded())
        for share in 0..<shares {
            let row = share / columns, inRow = min(columns, shares - row * columns), column = share % columns
            let x = (Float(column) - Float(inRow - 1) / 2) * cell, y = (Float(row) - Float(rows - 1) / 2) * cell
            for index in 0..<each {
                let angle = Float(index) * 2.39996, distance = disc * ((Float(index) + 0.5) / Float(each)).squareRoot()
                add(x + cos(angle) * distance, y + sin(angle) * distance, size: dot, index >= each - rim ? light : ink)
            }
        }
    }

    private mutating func days(_ count: Int, radius: Float, isDark: Bool, capacity: Int) {
        let shown = max(1, min(count, capacity)), ink = Self.ink(isDark), light = Self.light(isDark)
        let dot = min(radius * 1.2, radius / Float(shown).squareRoot() * 1.25)
        for index in 0..<shown {
            let angle = Float(index) * 2.39996, distance = (radius - dot / 2) * ((Float(index) + 0.5) / Float(shown)).squareRoot()
            // Today is in the middle.
            add(shown == 1 ? 0 : cos(angle) * distance, shown == 1 ? 0 : sin(angle) * distance, size: dot, index == 0 ? light : ink)
        }
    }

    // MARK: Surfaces

    private mutating func surface(_ source: String, radius: Float, isDark: Bool) {
        guard let function = Expression(source) else { return }
        let side = 92, span = 2 * Double.pi
        var heights: [Float] = []
        heights.reserveCapacity(side * side)
        for row in 0..<side {
            for column in 0..<side {
                let x = (Double(column) / Double(side - 1) * 2 - 1) * span, y = (Double(row) / Double(side - 1) * 2 - 1) * span
                heights.append(Float(function(x: x, y: y)))
            }
        }
        // Poles, as in 1/x, would flatten everything else. Scale to what most of the surface does.
        let finite = heights.filter(\.isFinite).sorted()
        guard let first = finite.first, let last = finite.last else { return }
        var low = finite[finite.count / 50], high = finite[finite.count - 1 - finite.count / 50]
        if last - first < (high - low) * 1.6 { (low, high) = (first, last) }
        let range = max(high - low, 1e-6)

        let tilt = simd_quatf(angle: -0.62, axis: [1, 0, 0]) * simd_quatf(angle: 0.6, axis: [0, 1, 0])
        for row in 0..<side {
            for column in 0..<side {
                let height = heights[row * side + column]
                guard height.isFinite, height >= low - range * 0.05, height <= high + range * 0.05 else { continue }
                let level = high - low < 1e-6 ? 0.5 : min(max((height - low) / range, 0), 1)
                let flat = SIMD3<Float>((Float(column) / Float(side - 1) * 2 - 1) * radius * 0.86, -(level - 0.5) * radius * 0.82, -(Float(row) / Float(side - 1) * 2 - 1) * radius * 0.86)
                let place = tilt.act(flat), near = (place.z / radius + 1.2) / 2.4
                add(place.x, place.y, place.z, size: 1.1 + 1.7 * near, Self.height(level, isDark))
            }
        }
        targets.sort { $0.place.z < $1.place.z }
    }

    /// The higher, the further from the ground: out of the dark through chartreuse to white, or the other way round on paper.
    private static func height(_ level: Float, _ isDark: Bool) -> SIMD4<Float> {
        let (low, high) = isDark ? (Theme.olive, Theme.white) : (Theme.chartreuse, Theme.black), middle = isDark ? Theme.chartreuse : Theme.olive
        return level < 0.5
            ? simd_mix(Theme.particle(low), Theme.particle(middle), SIMD4(repeating: level * 2))
            : simd_mix(Theme.particle(middle), Theme.particle(high), SIMD4(repeating: level * 2 - 1))
    }

    // MARK: Pictures

    /// Draws an emoji small and turns every pixel into a particle.
    private mutating func picture(of text: NSAttributedString, size: Float, capacity: Int) {
        let line = CTLineCreateWithAttributedString(text), box = CTLineGetBoundsWithOptions(line, .useGlyphPathBounds)
        let bounds = box.isEmpty || box.width.isInfinite ? CTLineGetBoundsWithOptions(line, []) : box
        guard bounds.width > 0, bounds.height > 0 else { return }
        let aspect = Float(bounds.width / bounds.height)
        // As many pixels as there are particles, or as few as still look crisp.
        let rows = max(min(Int(size / 1.9), Int((Float(capacity) * 1.25 / aspect).squareRoot())), 8), columns = max(Int(Float(rows) * aspect), 4), padding = 1
        guard let context = CGContext(
            data: nil, width: columns + padding * 2, height: rows + padding * 2, bitsPerComponent: 8, bytesPerRow: (columns + padding * 2) * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return }
        let scale = CGFloat(rows) / bounds.height
        context.translateBy(x: CGFloat(padding), y: CGFloat(padding))
        context.scaleBy(x: scale, y: scale)
        context.textPosition = CGPoint(x: -bounds.minX, y: -bounds.minY)
        CTLineDraw(line, context)
        guard let data = context.data else { return }
        let bytes = data.bindMemory(to: UInt8.self, capacity: context.bytesPerRow * context.height), gap = size / Float(rows)
        for row in 0..<context.height {
            for column in 0..<context.width {
                let pixel = bytes + row * context.bytesPerRow + column * 4
                guard pixel[3] > 110, targets.count < capacity else { continue }
                let alpha = Float(pixel[3])
                let x = (Float(column) - Float(context.width - 1) / 2) * gap, y = (Float(row) - Float(context.height - 1) / 2) * gap
                add(x, y, size: gap * 1.22, [Float(pixel[0]) / alpha, Float(pixel[1]) / alpha, Float(pixel[2]) / alpha, 1])
            }
        }
    }
}
