import Foundation

public struct Place: Sendable, Hashable, Codable {
    public var name: String
    public var country: String
    public var latitude: Double
    public var longitude: Double
    public var zone: String

    /// Great-circle distance in kilometres.
    public func distance(to other: Place) -> Double {
        let radians = Double.pi / 180
        let latitudes = (latitude * radians, other.latitude * radians)
        let deltaLatitude = latitudes.1 - latitudes.0
        let deltaLongitude = (other.longitude - longitude) * radians
        let a = pow(sin(deltaLatitude / 2), 2) + cos(latitudes.0) * cos(latitudes.1) * pow(sin(deltaLongitude / 2), 2)
        return 2 * 6371.0088 * asin(min(1, sqrt(a)))
    }
}

/// Cities, countries' time zones and the shape of the land. Data: Natural Earth, public domain.
public final class Atlas: Sendable {
    public static let shared = Atlas()

    public static let landWidth = 1024
    public static let landHeight = 512

    /// One city per line. A line is only read when somebody asks for it: there are thousands, and the first letter that
    /// is typed may have to wait for all of this.
    private let text: [UInt8]
    private let lines: [Range<Int>]
    private let index: [String: Int]
    private let longestName: Int
    private let land: [UInt8]

    private init() {
        let text = Self.resource("cities", "tsv").map { [UInt8]($0) } ?? []
        var lines: [Range<Int>] = [], index: [String: Int] = [:], aliases: [String: Int] = [:]
        lines.reserveCapacity(7400)
        index.reserveCapacity(10_000)

        var start = 0
        while start < text.count {
            let end = text[start...].firstIndex(of: 10) ?? text.count
            let names = text[start..<end].split(separator: 9, maxSplits: 3, omittingEmptySubsequences: false)
            defer { start = end + 1 }
            guard names.count == 4 else { continue }
            // The file is sorted by population, so the first city with a name is the one people mean.
            for (number, name) in names.prefix(3).enumerated() where !name.isEmpty && (number == 0 || name != names[number - 1]) {
                let folded = Lexer.fold(String(decoding: name, as: UTF8.self))
                if number == 2 { if aliases[folded] == nil { aliases[folded] = lines.count } } else if index[folded] == nil { index[folded] = lines.count }
            }
            lines.append(start..<end)
        }
        for (alias, name) in Self.nicknames {
            if let number = index[name] ?? aliases[name] { index[alias] = number }
        }
        index.merge(aliases) { real, _ in real }
        longestName = index.keys.reduce(1) { longest, name in max(longest, name.utf8.count { $0 == 32 } + 1) }
        (self.text, self.lines, self.index) = (text, lines, index)
        land = Self.resource("land", "bin").map { [UInt8]($0) } ?? []
    }

    private func place(_ number: Int) -> Place? {
        let fields = String(decoding: text[lines[number]], as: UTF8.self).split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
        guard fields.count == 7, let latitude = Double(fields[4]), let longitude = Double(fields[5]) else { return nil }
        return Place(name: fields[0], country: fields[3] == "United States of America" ? "United States" : fields[3], latitude: latitude, longitude: longitude, zone: fields[6])
    }

    private static let nicknames = [
        "nyc": "new york", "new york city": "new york", "la": "los angeles", "sf": "san francisco",
        "vegas": "las vegas", "dc": "washington", "washington dc": "washington", "hk": "hong kong",
        "bombay": "mumbai", "saigon": "ho chi minh city", "rio": "rio de janeiro", "cph": "copenhagen", "peking": "beijing",
    ]

    private static func resource(_ name: String, _ type: String) -> Data? {
        Bundle.module.url(forResource: name, withExtension: type).flatMap { try? Data(contentsOf: $0, options: .mappedIfSafe) }
    }

    public func place(named name: String) -> Place? {
        guard let number = index[Lexer.fold(name)], var place = place(number) else { return nil }
        // Answer with the name that was asked for, so "copenhagen" doesn't come back as "København".
        if Lexer.fold(place.name) != Lexer.fold(name), !Self.nicknames.keys.contains(Lexer.fold(name)) {
            place.name = name.split(separator: " ").map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined(separator: " ")
        }
        return place
    }

    /// The longest place name at the start of the tokens, and how many tokens it used.
    func place(startingWith tokens: ArraySlice<Token>) -> (place: Place, count: Int)? {
        let words = tokens.prefix(longestName)
        for count in stride(from: words.count, to: 0, by: -1) {
            let candidate = words.prefix(count)
            guard candidate.allSatisfy({ $0.kind == .word || $0.text == "-" || $0.text == "." }) else { continue }
            let name = candidate.map(\.text).joined(separator: " ").replacingOccurrences(of: " - ", with: "-")
            if let place = place(named: name) { return (place, count) }
        }
        return nil
    }

    /// The city this phone's time zone is named after. Good enough for "from here", and needs no location permission.
    public func home(in zone: TimeZone = .current) -> Place? {
        guard let city = zone.identifier.split(separator: "/").last else { return nil }
        return place(named: city.replacingOccurrences(of: "_", with: " "))
    }

    public func isLand(latitude: Double, longitude: Double) -> Bool {
        guard !land.isEmpty else { return false }
        let row = min(Self.landHeight - 1, max(0, Int((90 - latitude) / 180 * Double(Self.landHeight))))
        let column = min(Self.landWidth - 1, max(0, Int((longitude + 180) / 360 * Double(Self.landWidth))))
        let bit = row * Self.landWidth + column
        return land[bit >> 3] >> UInt8(bit & 7) & 1 == 1
    }
}
