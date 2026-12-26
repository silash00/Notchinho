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

    let settings: WeatherSettings
    private(set) var weather: Weather?
    private(set) var problem: String?

    @ObservationIgnored private var scheduler: RefreshScheduler?
    /// Bumped by every refresh, by `refreshNow()` and by `stop()`: a refresh only applies its
    /// result if nothing newer was asked for meanwhile, so a slow reply for the old city can't win.
    @ObservationIgnored private var generation = 0
    /// The place the shown `weather` belongs to ("location" or "city:<query>").
    @ObservationIgnored private var weatherPlace: String?
    @ObservationIgnored private var locationManager: CLLocationManager?
    @ObservationIgnored private var locationContinuation: CheckedContinuation<CLLocation?, Never>?
    @ObservationIgnored private var locationRequest = 0
    @ObservationIgnored private var cachedCity: (query: String, latitude: Double, longitude: Double, name: String)?

    private static let interval: TimeInterval = 30 * 60
    private static let locationDenied = "Allow Location in System Settings, or choose a city"
    /// A location fix normally takes a second or two; don't wait forever for one.
    private static let locationTimeout: Duration = .seconds(20)

    /// Tests pass settings backed by their own suite, never the app's defaults.
    init(settings: WeatherSettings = WeatherSettings()) {
        self.settings = settings
        super.init()
    }

    func start(context: ModuleContext) {
        let scheduler = RefreshScheduler(interval: Self.interval) { [weak self] in
            await self?.refresh() ?? .paused
        }
        self.scheduler = scheduler
        scheduler.start(isAway: context.isUserAway())
    }

    func stop() {
        scheduler?.stop()
        scheduler = nil
        generation &+= 1
        locationManager?.delegate = nil
        locationManager = nil
        finishLocation(nil)
    }

    func makeCard() -> AnyView? { AnyView(WeatherCard(module: self)) }
    func makeSettings() -> AnyView? { AnyView(WeatherSettingsView(module: self)) }

    func presenceChanged(isAway: Bool) {
        scheduler?.presenceChanged(isAway: isAway)
    }

    /// Card click or a settings change: starts over. A refresh in flight may be for the
    /// previous place, so its result is dropped and the scheduler runs again right after it
    /// (never two at once); a location wait it was in is cut short.
    func refreshNow() {
        guard let scheduler else { return }
        generation &+= 1
        finishLocation(nil)
        scheduler.refreshNow()
    }

    // MARK: - Refresh

    private struct Forecast: Decodable, Sendable {
        struct Current: Decodable, Sendable {
            let temperature_2m: Double
            let apparent_temperature: Double
            let weather_code: Int
            let is_day: Int
        }
        struct Daily: Decodable, Sendable {
            let temperature_2m_max: [Double?]
            let temperature_2m_min: [Double?]
            let precipitation_probability_max: [Int?]?
        }
        let current: Current
        let daily: Daily?
    }

    private struct Search: Decodable, Sendable {
        struct Result: Decodable, Sendable {
            let name: String
            let latitude: Double
            let longitude: Double
        }
        let results: [Result]?
    }

    /// Where the weather is for, or why there's none: `problem` is what the card shows (nil
    /// when the location code already set it), `outcome` what the scheduler does next.
    private enum PlaceLookup {
        case found(latitude: Double, longitude: Double, name: String?)
        case unavailable(problem: String?, outcome: RefreshOutcome)
    }

    private func refresh() async -> RefreshOutcome {
        generation &+= 1
        let mine = generation
        let key = settings.useLocation
            ? "location" : "city:" + settings.city.trimmingCharacters(in: .whitespaces).lowercased()
        // Another place: don't keep showing the previous one's weather while loading or
        // if this one fails (the card shows `problem` instead).
        if key != weatherPlace {
            weather = nil
            weatherPlace = nil
            problem = nil
        }

        let place: (latitude: Double, longitude: Double, name: String?)
        switch await resolvePlace() {
        case .found(let latitude, let longitude, let name):
            place = (latitude, longitude, name)
        case .unavailable(let problem, let outcome):
            // Superseded: `refreshNow()` already queued the next run, the outcome is moot.
            guard mine == generation else { return .failure }
            if let problem { self.problem = problem }
            return outcome
        }
        guard mine == generation else { return .failure }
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
        do {
            let response = try await JSONFetch.get(Forecast.self, from: components.url!)
            guard mine == generation else { return .failure }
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
            weatherPlace = key
            problem = nil
            return .success
        } catch {
            guard mine == generation else { return .failure }
            problem = weather == nil ? "Weather unavailable" : nil // keep showing the last reading
            notchLog.notice("weather refresh failed: \(error.localizedDescription, privacy: .public)")
            return .failure
        }
    }

    private func resolvePlace() async -> PlaceLookup {
        if settings.useLocation {
            guard let location = await currentLocation() else {
                // Denied: check again at the usual pace (costs no request; the authorization
                // callback refreshes sooner if the user allows it). No fix in time: try again soon.
                let status = locationManager?.authorizationStatus
                let denied = status == .denied || status == .restricted
                return .unavailable(problem: nil, outcome: denied ? .retryAfter(Self.interval) : .failure)
            }
            let name = await placeName(for: location)
            return .found(latitude: location.coordinate.latitude, longitude: location.coordinate.longitude, name: name)
        }
        let query = settings.city.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else {
            // Checked again at the usual pace: picks up a city typed without pressing Return.
            return .unavailable(problem: "Choose a city in Settings", outcome: .retryAfter(Self.interval))
        }
        if let cachedCity, cachedCity.query == query {
            return .found(latitude: cachedCity.latitude, longitude: cachedCity.longitude, name: cachedCity.name)
        }
        var components = URLComponents(string: "https://geocoding-api.open-meteo.com/v1/search")!
        components.queryItems = [
            URLQueryItem(name: "name", value: query),
            URLQueryItem(name: "count", value: "1"),
            URLQueryItem(name: "language", value: Locale.current.language.languageCode?.identifier ?? "en"),
        ]
        let search: Search
        do {
            search = try await JSONFetch.get(Search.self, from: components.url!)
        } catch {
            // Offline or a server error: the city may well exist.
            notchLog.notice("city search failed: \(error.localizedDescription, privacy: .public)")
            return .unavailable(problem: "Weather unavailable", outcome: .failure)
        }
        guard let result = search.results?.first else {
            // Asking again soon won't find it: wait for the usual pace (or a new name, a click).
            return .unavailable(problem: "City not found", outcome: .retryAfter(Self.interval))
        }
        cachedCity = (query, result.latitude, result.longitude, result.name)
        return .found(latitude: result.latitude, longitude: result.longitude, name: result.name)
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
            problem = Self.locationDenied
            return nil
        case .notDetermined:
            manager.requestWhenInUseAuthorization()
        default:
            break
        }
        finishLocation(nil)
        locationRequest &+= 1
        let request = locationRequest
        Task { [weak self] in
            try? await Task.sleep(for: Self.locationTimeout)
            // Still waiting for this same request (unanswered permission prompt, no fix).
            guard let self, self.locationRequest == request, self.locationContinuation != nil else { return }
            self.problem = "Location unavailable"
            self.finishLocation(nil)
        }
        return await withCheckedContinuation { continuation in
            locationContinuation = continuation
            manager.requestLocation()
        }
    }

    /// Resumes the pending location request, if any (exactly once).
    private func finishLocation(_ location: CLLocation?) {
        locationContinuation?.resume(returning: location)
        locationContinuation = nil
    }

    // CLLocationManager calls its delegate on the thread it was created on: the main thread.
    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        let location = locations.last
        MainActor.assumeIsolated { finishLocation(location) }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        let status = manager.authorizationStatus
        MainActor.assumeIsolated {
            // While permission is pending, wait for the authorization change instead.
            guard status != .notDetermined else { return }
            problem = "Location unavailable"
            finishLocation(nil)
        }
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        let status = manager.authorizationStatus
        MainActor.assumeIsolated {
            switch status {
            case .authorizedAlways, .authorizedWhenInUse:
                if locationContinuation != nil {
                    locationManager?.requestLocation()
                } else if settings.useLocation, weather == nil || problem == Self.locationDenied {
                    // Allowed after the request gave up (or in System Settings): try now,
                    // rather than at the next 30-minute check.
                    refreshNow()
                }
            case .denied, .restricted:
                problem = Self.locationDenied
                finishLocation(nil)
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
    @ObservationIgnored private let defaults: UserDefaults

    var useLocation: Bool { didSet { defaults.set(useLocation, forKey: Key.useLocation) } }
    var city: String { didSet { defaults.set(city, forKey: Key.city) } }

    private enum Key {
        static let useLocation = "weather.useLocation"
        static let city = "weather.city"
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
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

    /// Tests: one refresh as the scheduler runs it, without `start(context:)`.
    func refreshForTesting() async -> RefreshOutcome {
        await refresh()
    }
}
#endif
