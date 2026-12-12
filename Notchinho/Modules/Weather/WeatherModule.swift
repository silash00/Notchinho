import CoreLocation
import MapKit
import SwiftUI

/// Current weather from Open-Meteo (free, no key), for the Mac's location or a chosen city.
@MainActor
@Observable
final class WeatherModule: NSObject, NotchModule, CLLocationManagerDelegate {
    let id = "weather"
    let name = "Weather"
    let symbol = "cloud.sun.fill"

    struct Weather: Equatable {
        var temperature: Double
        var apparent: Double
        var code: Int
        var isDay: Bool
        var high: Double?
        var low: Double?
        var rainChance: Int?
        var place: String?
    }

    let settings = WeatherSettings()
    private(set) var weather: Weather?
    private(set) var problem: String?

    @ObservationIgnored private var refreshTask: Task<Void, Never>?
    @ObservationIgnored private var locationManager: CLLocationManager?
    @ObservationIgnored private var locationContinuation: CheckedContinuation<CLLocation?, Never>?
    @ObservationIgnored private var cachedCity: (query: String, latitude: Double, longitude: Double, name: String)?

    private static let interval: TimeInterval = 30 * 60

    func start(context: ModuleContext) {
        refreshTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                try? await Task.sleep(for: .seconds(Self.interval))
            }
        }
    }

    func stop() {
        refreshTask?.cancel()
        refreshTask = nil
        locationManager?.delegate = nil
        locationManager = nil
        locationContinuation?.resume(returning: nil)
        locationContinuation = nil
    }

    func makeCard() -> AnyView? { AnyView(WeatherCard(module: self)) }
    func makeSettings() -> AnyView? { AnyView(WeatherSettingsView(module: self)) }

    func refreshNow() {
        Task { await refresh() }
    }

    // MARK: - Refresh

    private func refresh() async {
        guard let place = await resolvePlace() else { return }
        let unit = Locale.current.measurementSystem == .us ? "fahrenheit" : "celsius"
        var components = URLComponents(string: "https://api.open-meteo.com/v1/forecast")!
        components.queryItems = [
            URLQueryItem(name: "latitude", value: String(format: "%.2f", place.latitude)), // ~1 km is enough
            URLQueryItem(name: "longitude", value: String(format: "%.2f", place.longitude)),
            URLQueryItem(name: "current", value: "temperature_2m,apparent_temperature,weather_code,is_day"),
            URLQueryItem(name: "daily", value: "temperature_2m_max,temperature_2m_min,precipitation_probability_max"),
            URLQueryItem(name: "forecast_days", value: "1"),
            URLQueryItem(name: "timezone", value: "auto"),
            URLQueryItem(name: "temperature_unit", value: unit),
        ]
        struct Response: Decodable {
            struct Current: Decodable {
                let temperature_2m: Double
                let apparent_temperature: Double
                let weather_code: Int
                let is_day: Int
            }
            struct Daily: Decodable {
                let temperature_2m_max: [Double?]
                let temperature_2m_min: [Double?]
                let precipitation_probability_max: [Int?]?
            }
            let current: Current
            let daily: Daily?
        }
        do {
            let (data, _) = try await URLSession.shared.data(from: components.url!)
            let response = try JSONDecoder().decode(Response.self, from: data)
            weather = Weather(
                temperature: response.current.temperature_2m,
                apparent: response.current.apparent_temperature,
                code: response.current.weather_code,
                isDay: response.current.is_day == 1,
                high: response.daily?.temperature_2m_max.first ?? nil,
                low: response.daily?.temperature_2m_min.first ?? nil,
                rainChance: response.daily?.precipitation_probability_max?.first ?? nil,
                place: place.name
            )
            problem = nil
        } catch {
            problem = weather == nil ? "Weather unavailable" : nil // keep showing the last reading
            notchLog.notice("weather refresh failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func resolvePlace() async -> (latitude: Double, longitude: Double, name: String?)? {
        if settings.useLocation {
            guard let location = await currentLocation() else { return nil }
            let name = await placeName(for: location)
            return (location.coordinate.latitude, location.coordinate.longitude, name)
        }
        let query = settings.city.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else {
            problem = "Choose a city in Settings"
            return nil
        }
        if let cachedCity, cachedCity.query == query {
            return (cachedCity.latitude, cachedCity.longitude, cachedCity.name)
        }
        var components = URLComponents(string: "https://geocoding-api.open-meteo.com/v1/search")!
        components.queryItems = [
            URLQueryItem(name: "name", value: query),
            URLQueryItem(name: "count", value: "1"),
            URLQueryItem(name: "language", value: Locale.current.language.languageCode?.identifier ?? "en"),
        ]
        struct Search: Decodable {
            struct Result: Decodable {
                let name: String
                let latitude: Double
                let longitude: Double
            }
            let results: [Result]?
        }
        guard let (data, _) = try? await URLSession.shared.data(from: components.url!),
              let result = (try? JSONDecoder().decode(Search.self, from: data))?.results?.first else {
            problem = "City not found"
            return nil
        }
        cachedCity = (query, result.latitude, result.longitude, result.name)
        return (result.latitude, result.longitude, result.name)
    }

    // MARK: - Location

    /// City name for a coordinate (MapKit on macOS 26+, CLGeocoder before).
    private func placeName(for location: CLLocation) async -> String? {
        if #available(macOS 26, *) {
            guard let request = MKReverseGeocodingRequest(location: location) else { return nil }
            return try? await request.mapItems.first?.addressRepresentations?.cityName
        } else {
            return try? await CLGeocoder().reverseGeocodeLocation(location).first?.locality
        }
    }

    private func currentLocation() async -> CLLocation? {
        let manager = locationManager ?? CLLocationManager()
        if locationManager == nil {
            manager.delegate = self
            manager.desiredAccuracy = kCLLocationAccuracyKilometer
            locationManager = manager
        }
        switch manager.authorizationStatus {
        case .denied, .restricted:
            problem = "Allow Location in System Settings, or choose a city"
            return nil
        case .notDetermined:
            manager.requestWhenInUseAuthorization()
        default:
            break
        }
        locationContinuation?.resume(returning: nil)
        return await withCheckedContinuation { continuation in
            locationContinuation = continuation
            manager.requestLocation()
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        let location = locations.last
        MainActor.assumeIsolated {
            locationContinuation?.resume(returning: location)
            locationContinuation = nil
        }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        let status = manager.authorizationStatus
        MainActor.assumeIsolated {
            // While permission is pending, wait for the authorization change instead.
            guard status != .notDetermined else { return }
            problem = "Location unavailable"
            locationContinuation?.resume(returning: nil)
            locationContinuation = nil
        }
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        MainActor.assumeIsolated {
            switch status {
            case .authorizedAlways:
                if locationContinuation != nil { locationManager?.requestLocation() }
            case .denied, .restricted:
                problem = "Allow Location in System Settings, or choose a city"
                locationContinuation?.resume(returning: nil)
                locationContinuation = nil
            default:
                break
            }
        }
    }

    // MARK: - Presentation

    /// SF Symbol and label for a WMO weather code.
    static func describe(code: Int, isDay: Bool) -> (symbol: String, text: String) {
        switch code {
        case 0: (isDay ? "sun.max.fill" : "moon.stars.fill", "Clear")
        case 1, 2: (isDay ? "cloud.sun.fill" : "cloud.moon.fill", "Partly cloudy")
        case 3: ("cloud.fill", "Cloudy")
        case 45, 48: ("cloud.fog.fill", "Fog")
        case 51, 53, 55: ("cloud.drizzle.fill", "Drizzle")
        case 56, 57, 66, 67: ("cloud.sleet.fill", "Freezing rain")
        case 61, 63: ("cloud.rain.fill", "Rain")
        case 65: ("cloud.heavyrain.fill", "Heavy rain")
        case 71, 73, 75, 77, 85, 86: ("cloud.snow.fill", "Snow")
        case 80, 81: (isDay ? "cloud.sun.rain.fill" : "cloud.moon.rain.fill", "Showers")
        case 82: ("cloud.heavyrain.fill", "Heavy showers")
        case 95, 96, 99: ("cloud.bolt.rain.fill", "Thunderstorm")
        default: ("cloud.fill", "—")
        }
    }
}

@MainActor
@Observable
final class WeatherSettings {
    @ObservationIgnored private let defaults = UserDefaults.standard

    var useLocation: Bool { didSet { defaults.set(useLocation, forKey: Key.useLocation) } }
    var city: String { didSet { defaults.set(city, forKey: Key.city) } }

    private enum Key {
        static let useLocation = "weather.useLocation"
        static let city = "weather.city"
    }

    init() {
        defaults.register(defaults: [Key.useLocation: true, Key.city: ""])
        useLocation = defaults.bool(forKey: Key.useLocation)
        city = defaults.string(forKey: Key.city) ?? ""
    }
}

private struct WeatherCard: View {
    let module: WeatherModule

    var body: some View {
        Group {
            if let weather = module.weather {
                let look = WeatherModule.describe(code: weather.code, isDay: weather.isDay)
                HStack(spacing: 10) {
                    Image(systemName: look.symbol)
                        .symbolRenderingMode(.multicolor)
                        .font(.system(size: 22))
                    VStack(alignment: .leading, spacing: 1) {
                        HStack(alignment: .firstTextBaseline, spacing: 5) {
                            Text("\(Int(weather.temperature.rounded()))°")
                                .font(.system(size: 17, weight: .semibold))
                            Text(look.text)
                                .font(.system(size: 10))
                                .foregroundStyle(.white.opacity(0.6))
                                .lineLimit(1)
                        }
                        Text(detail(weather))
                            .font(.system(size: 9.5))
                            .foregroundStyle(.white.opacity(0.5))
                            .lineLimit(1)
                        if let place = weather.place {
                            Text(place)
                                .font(.system(size: 9.5))
                                .foregroundStyle(.white.opacity(0.4))
                                .lineLimit(1)
                        }
                    }
                    Spacer(minLength: 0)
                }
            } else {
                Label(module.problem ?? "Loading weather…", systemImage: "cloud.sun")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.white.opacity(0.55))
                    .lineLimit(2)
            }
        }
        .moduleCardStyle()
        .contentShape(Rectangle())
        .onTapGesture(perform: module.refreshNow)
        .help(weatherHelp)
    }

    private func detail(_ weather: WeatherModule.Weather) -> String {
        var parts: [String] = []
        if let high = weather.high, let low = weather.low {
            parts.append("↑\(Int(high.rounded()))° ↓\(Int(low.rounded()))°")
        }
        if let rain = weather.rainChance, rain > 0 { parts.append("☂︎ \(rain)%") }
        return parts.joined(separator: "  ")
    }

    private var weatherHelp: String {
        guard let weather = module.weather else { return "Click to refresh" }
        return "Feels like \(Int(weather.apparent.rounded()))° · click to refresh"
    }
}

private struct WeatherSettingsView: View {
    let module: WeatherModule

    var body: some View {
        @Bindable var settings = module.settings
        Toggle("Use my location", isOn: $settings.useLocation)
            .onChange(of: settings.useLocation) { module.refreshNow() }
        if !settings.useLocation {
            TextField("City", text: $settings.city, prompt: Text("e.g. São Paulo"))
                .onSubmit { module.refreshNow() }
        }
        Text("Data from Open-Meteo. Updates every 30 minutes; click the card to refresh.")
            .font(.caption)
            .foregroundStyle(.secondary)
    }
}

#if DEBUG
extension WeatherModule {
    /// Fake state for README screenshots (`--demo`).
    func applyDemo(_ weather: Weather) {
        self.weather = weather
    }
}
#endif
