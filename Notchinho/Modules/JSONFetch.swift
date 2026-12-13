import Foundation

/// GET + decode for the modules that read a small public JSON API (Weather, Markets).
/// Non-2xx responses are errors, and the request and decoding run off the main actor.
enum JSONFetch {
    nonisolated static func get<T: Decodable & Sendable>(_ type: T.Type, from url: URL,
                                                         timeout: TimeInterval = 15) async throws -> T {
        var request = URLRequest(url: url)
        request.timeoutInterval = timeout
        request.setValue("Notchinho (macOS)", forHTTPHeaderField: "User-Agent")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let status = (response as? HTTPURLResponse)?.statusCode, (200..<300).contains(status) else {
            throw URLError(.badServerResponse)
        }
        return try JSONDecoder().decode(T.self, from: data)
    }
}
