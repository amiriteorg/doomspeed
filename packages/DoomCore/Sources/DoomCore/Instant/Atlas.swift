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

    private let places: [Place]
    private let index: [String: Int]
    private let longestName: Int
    private let land: [UInt8]

    private init() {
        var places: [Place] = []
        var primary: [String: Int] = [:]
        var aliases: [String: Int] = [:]
        places.reserveCapacity(7400)
        primary.reserveCapacity(8000)

        let text = Self.resource("cities", "tsv").flatMap { String(data: $0, encoding: .utf8) } ?? ""
        for line in text.split(separator: "\n") {
            let fields = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard fields.count == 7, let latitude = Double(fields[4]), let longitude = Double(fields[5]) else { continue }
            let english = String(fields[2])
            let country = fields[3] == "United States of America" ? "United States" : String(fields[3])
            let place = Place(name: String(fields[0]), country: country, latitude: latitude, longitude: longitude, zone: String(fields[6]))
            let number = places.count
            // The file is sorted by population, so the first city with a name is the one people mean.
            for name in [Lexer.fold(place.name), Lexer.fold(String(fields[1]))] where primary[name] == nil { primary[name] = number }
            if !english.isEmpty {
                let name = Lexer.fold(english)
                if aliases[name] == nil { aliases[name] = number }
            }
            places.append(place)
        }
        for (alias, name) in Self.nicknames {
            if let number = primary[name] ?? aliases[name] { primary[alias] = number }
        }
        index = primary.merging(aliases) { real, _ in real }
        longestName = index.keys.reduce(1) { max($0, $1.split(separator: " ").count) }
        self.places = places
        land = Self.resource("land", "bin").map { [UInt8]($0) } ?? []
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
        guard let number = index[Lexer.fold(name)] else { return nil }
        var place = places[number]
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
