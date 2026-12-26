import Foundation
import Testing
@testable import Notchinho

/// What the Weather module tells its scheduler when there's nothing to look up. Only the
/// paths that need no network or Location; settings live in a temporary suite.
@MainActor
@Suite("Weather module", .temporaryHome, .timeLimit(.minutes(1)))
struct WeatherModuleTests {
    @Test func noCityIsCheckedAgainAtTheUsualPace() async throws {
        let defaults = try #require(UserDefaults(suiteName: try temporaryHome().appendingPathComponent("defaults").path))
        let settings = WeatherSettings(defaults: defaults)
        settings.useLocation = false
        settings.city = "  "
        let module = WeatherModule(settings: settings)

        // Not paused: a city typed without pressing Return is picked up 30 min later.
        #expect(await module.refreshForTesting() == .retryAfter(30 * 60))
        #expect(module.problem == "Choose a city in Settings")
        #expect(module.weather == nil)
    }
}
