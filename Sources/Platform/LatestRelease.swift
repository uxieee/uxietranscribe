import Foundation

/// The newest release on GitHub. Asking sends what any download from there shows, and nothing else.
public enum LatestRelease {
    public static let page = URL(string: "https://github.com/uxieee/uxietranscribe/releases/latest")!

    public static var request: URLRequest {
        var request = URLRequest(
            url: URL(string: "https://api.github.com/repos/uxieee/uxietranscribe/releases/latest")!, timeoutInterval: 20)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        // Both would otherwise say something about this Mac: its languages, and its versions of the system.
        request.setValue("en", forHTTPHeaderField: "Accept-Language")
        request.setValue("uxietranscribe", forHTTPHeaderField: "User-Agent")
        return request
    }

    /// GitHub's answer, as it came, and empty when GitHub refuses or has no release. Throws when it wasn't reached
    /// or is at fault itself.
    public static func fetch(_ request: URLRequest = request) async throws -> Data {
        // Nothing is kept from one time to the next: no cookies, no cache, no passwords.
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        configuration.urlCredentialStorage = nil
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }
        let (data, response) = try await session.data(for: request)
        switch (response as? HTTPURLResponse)?.statusCode {
        case 200: return data
        case .some(400..<500): return Data()
        default: throw URLError(.badServerResponse)
        }
    }
}
