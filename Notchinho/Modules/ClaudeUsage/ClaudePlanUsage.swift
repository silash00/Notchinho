import Foundation
import Security

/// One rate-limit window ("five_hour" session or "seven_day" week).
struct ClaudeUsageWindow: Sendable, Equatable {
    /// Percent of the window used, 0–100.
    var percent: Double
    var resetsAt: Date?
}

struct ClaudePlanUsage: Sendable, Equatable {
    var session: ClaudeUsageWindow?
    var week: ClaudeUsageWindow?
}

enum ClaudePlanUsageError: Error, Equatable {
    case noCredentials
    case keychainDenied
    case expired
    case unauthorized
    case rateLimited(until: Date)
    case badResponse(Int)
    case network

    var message: String {
        switch self {
        case .noCredentials: "Sign in to Claude Code first"
        case .keychainDenied: "Keychain access denied"
        case .expired, .unauthorized: "Open Claude Code to refresh login"
        case .rateLimited: "Rate limited, retrying later"
        case .badResponse(let code): "Usage API error (\(code))"
        case .network: "Offline"
        }
    }
}

/// Reads plan limits the same way Claude Code's `/usage` does: the OAuth usage endpoint,
/// authenticated with the token Claude Code stores in the login Keychain.
///
/// The endpoint is undocumented and may change. The token is only read (never refreshed,
/// which would rotate Claude Code's credentials) and is only sent to api.anthropic.com.
enum ClaudePlanUsageClient {
    private static let keychainService = "Claude Code-credentials"
    private static let endpoint = URL(string: "https://api.anthropic.com/api/oauth/usage")!
    private static let betaHeader = "oauth-2025-04-20"

    static func fetch() async throws(ClaudePlanUsageError) -> ClaudePlanUsage {
        // Keychain reads can block on a permission prompt, so keep them off the main thread.
        let token: String
        do {
            token = try await Task.detached(priority: .utility) { try readAccessToken() }.value
        } catch let error as ClaudePlanUsageError {
            throw error
        } catch {
            throw .noCredentials
        }

        var request = URLRequest(url: endpoint)
        request.timeoutInterval = 20
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(betaHeader, forHTTPHeaderField: "anthropic-beta")
        request.setValue("Notchinho/\(appVersion) (macOS)", forHTTPHeaderField: "User-Agent")

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request, delegate: NoRedirects.shared)
        } catch {
            throw .network
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        switch status {
        case 200:
            return try decode(data)
        case 401, 403:
            throw .unauthorized
        case 429:
            let retryAfter = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Retry-After")
                .flatMap(TimeInterval.init) ?? 15 * 60
            throw .rateLimited(until: Date().addingTimeInterval(retryAfter))
        default:
            throw .badResponse(status)
        }
    }

    private static var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    private static func readAccessToken() throws(ClaudePlanUsageError) -> String {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        switch status {
        case errSecSuccess: break
        case errSecItemNotFound: throw .noCredentials
        default: throw .keychainDenied
        }
        guard let data = item as? Data,
              let root = try? JSONDecoder().decode(CredentialsFile.self, from: data),
              let oauth = root.claudeAiOauth,
              let token = oauth.accessToken, !token.isEmpty else { throw .noCredentials }
        if let expiresAt = oauth.expiresAt, Date(timeIntervalSince1970: expiresAt / 1000) <= Date() {
            throw .expired
        }
        return token
    }

    private struct CredentialsFile: Decodable {
        struct OAuth: Decodable {
            let accessToken: String?
            let expiresAt: Double?
        }
        let claudeAiOauth: OAuth?
    }

    private static func decode(_ data: Data) throws(ClaudePlanUsageError) -> ClaudePlanUsage {
        struct Window: Decodable {
            let utilization: Double?
            let resets_at: String?
        }
        struct Body: Decodable {
            let five_hour: Window?
            let seven_day: Window?
        }
        guard let body = try? JSONDecoder().decode(Body.self, from: data) else { throw .badResponse(200) }

        func window(_ raw: Window?) -> ClaudeUsageWindow? {
            guard let raw, let utilization = raw.utilization else { return nil }
            return ClaudeUsageWindow(percent: min(max(utilization, 0), 100), resetsAt: raw.resets_at.flatMap(parseDate))
        }
        return ClaudePlanUsage(session: window(body.five_hour), week: window(body.seven_day))
    }

    private static func parseDate(_ string: String) -> Date? {
        let withFraction = ISO8601DateFormatter()
        withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return withFraction.date(from: string) ?? ISO8601DateFormatter().date(from: string)
    }
}

/// Refuses redirects, so the login token is only ever sent to api.anthropic.com.
private final class NoRedirects: NSObject, URLSessionTaskDelegate, Sendable {
    static let shared = NoRedirects()

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest) async -> URLRequest? {
        nil
    }
}
