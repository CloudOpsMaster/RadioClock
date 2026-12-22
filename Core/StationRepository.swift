import Foundation

protocol StationCatalog {
    func search(_ name: String, limit: Int) async throws -> [Station]
}

struct StationRepository: StationCatalog {
    let cache: URL
    private let mirrors = ["de1.api.radio-browser.info", "nl1.api.radio-browser.info", "at1.api.radio-browser.info"]

    private struct Entry: Decodable {
        let stationuuid: UUID
        let name: String
        let url_resolved: String
        let countrycode: String
        let tags: String?
    }

    static func parse(_ data: Data) throws -> [Station] {
        var seen = Set<UUID>()
        return try JSONDecoder().decode([Entry].self, from: data).compactMap { entry in
            let name = entry.name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard entry.countrycode == "US", !name.isEmpty,
                  let url = Station.streamURL(entry.url_resolved), seen.insert(entry.stationuuid).inserted else { return nil }
            return Station(id: entry.stationuuid, name: name, url: url, tags: entry.tags ?? "")
        }
    }

    func search(_ name: String, limit: Int = 100) async throws -> [Station] {
        let file = cache.appendingPathComponent(Data(name.lowercased().utf8).map { String(format: "%02x", $0) }.joined() + "-\(limit).json")
        var lastError: Error = URLError(.cannotConnectToHost)
        for mirror in mirrors {
            try Task.checkCancellation()
            var components = URLComponents()
            components.scheme = "https"
            components.host = mirror
            components.path = "/json/stations/search"
            components.queryItems = [
                URLQueryItem(name: "name", value: name), .init(name: "countrycode", value: "US"),
                .init(name: "order", value: "votes"), .init(name: "reverse", value: "true"),
                .init(name: "hidebroken", value: "true"), .init(name: "limit", value: String(limit))
            ]
            guard let url = components.url else { throw URLError(.badURL) }
            do {
                var request = URLRequest(url: url, timeoutInterval: 6)
                request.setValue("RadioClock/1.0 (iOS bedside radio)", forHTTPHeaderField: "User-Agent")
                let (data, response) = try await URLSession.shared.data(for: request)
                guard (response as? HTTPURLResponse)?.statusCode == 200, response.url?.scheme == "https" else {
                    throw URLError(.badServerResponse)
                }
                let stations = try Self.parse(data)
                try? FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
                try? data.write(to: file, options: .atomic)
                return stations
            } catch { lastError = error }
        }
        try Task.checkCancellation()
        if let data = try? Data(contentsOf: file), let stations = try? Self.parse(data) { return stations }
        let catalogFile = cache.appendingPathComponent("-100.json")
        if !name.isEmpty, let data = try? Data(contentsOf: catalogFile), let stations = try? Self.parse(data) {
            return Array(stations.filter { $0.name.localizedCaseInsensitiveContains(name) }.prefix(limit))
        }
        throw lastError
    }
}
