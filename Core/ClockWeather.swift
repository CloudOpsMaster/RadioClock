import Foundation

#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

struct ClockWeather: Decodable {
    let temperature: Double
    let wind: Double
    let code: Int
    let daylight: Int

    enum CodingKeys: String, CodingKey {
        case temperature = "temperature_2m"
        case wind = "wind_speed_10m"
        case code = "weather_code"
        case daylight = "is_day"
    }

    var condition: (name: String, icon: String) {
        switch code {
        case 0: return daylight == 1 ? ("Sunny", "sun.max.fill") : ("Clear", "moon.stars.fill")
        case 1...2: return ("Partly cloudy", daylight == 1 ? "cloud.sun.fill" : "cloud.moon.fill")
        case 3: return ("Cloudy", "cloud.fill")
        case 45, 48: return ("Fog", "cloud.fog.fill")
        case 56, 57, 66, 67: return ("Freezing rain", "cloud.sleet.fill")
        case 51...55, 61...65, 80...82: return ("Rain", "cloud.rain.fill")
        case 71...77, 85, 86: return ("Snow", "cloud.snow.fill")
        case 95...99: return ("Thunderstorms", "cloud.bolt.rain.fill")
        default: return ("Conditions unavailable", "cloud")
        }
    }
}

struct WeatherPlace: Codable, Identifiable, Equatable {
    let id: Int
    let name: String
    let latitude: Double
    let longitude: Double
    let admin1: String?
    let country: String?

    var detail: String { [admin1, country].compactMap { $0 }.joined(separator: ", ") }
}

struct WeatherService {
    private struct Places: Decodable { let results: [WeatherPlace]? }
    private struct Forecast: Decodable { let current: ClockWeather }

    func places(named query: String) async throws -> [WeatherPlace] {
        let reply: Places = try await request("https://geocoding-api.open-meteo.com/v1/search", [
            "name": query, "count": "8", "language": "en"
        ])
        return reply.results ?? []
    }

    func current(at place: WeatherPlace) async throws -> ClockWeather {
        let reply: Forecast = try await request("https://api.open-meteo.com/v1/forecast", [
            "latitude": String(place.latitude), "longitude": String(place.longitude),
            "current": "temperature_2m,weather_code,is_day,wind_speed_10m"
        ])
        return reply.current
    }

    private func request<Response: Decodable>(_ address: String, _ query: [String: String]) async throws -> Response {
        guard var components = URLComponents(string: address) else { throw URLError(.badURL) }
        components.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) }
        guard let url = components.url else { throw URLError(.badURL) }
        let (data, response) = try await URLSession.shared.data(for: URLRequest(url: url, timeoutInterval: 12))
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return try JSONDecoder().decode(Response.self, from: data)
    }
}
