import Foundation
import Platform
import Testing

struct LatestReleaseTests {
    @Test func theRequestHoldsNothingPersonal() {
        let request = LatestRelease.request
        #expect(request.url?.absoluteString == "https://api.github.com/repos/uxieee/uxietranscribe/releases/latest")
        #expect(request.httpMethod == "GET")
        #expect(request.httpBody == nil)
        #expect(request.allHTTPHeaderFields == [
            "Accept": "application/vnd.github+json", "Accept-Language": "en", "User-Agent": "uxietranscribe",
        ])
    }

    /// What leaves the Mac, caught by a listener of our own in GitHub's place.
    @Test func whatIsSentHoldsNothingPersonal() async throws {
        let server = try Listener()
        var request = LatestRelease.request
        request.url = URL(string: "http://127.0.0.1:\(server.port)/repos/uxieee/uxietranscribe/releases/latest")
        async let sent = server.answer("200 OK", body: #"{"tag_name":"v1.1"}"#)
        let answer = try await LatestRelease.fetch(request)
        let lines = try await sent.components(separatedBy: "\r\n").filter { !$0.isEmpty }
        #expect(answer == Data(#"{"tag_name":"v1.1"}"#.utf8))
        #expect(lines.first == "GET /repos/uxieee/uxietranscribe/releases/latest HTTP/1.1")
        let names = Set(lines.dropFirst().map { String($0.prefix { $0 != ":" }) })
        #expect(names.isSubset(of: ["Host", "Accept", "Accept-Language", "Accept-Encoding", "Connection", "User-Agent"]))
        #expect(lines.contains("User-Agent: uxietranscribe"))
        #expect(lines.contains("Accept-Language: en"))
        print(lines.joined(separator: "\n"))
    }

    /// No release yet, or GitHub says no: it was reached, and there is nothing to show.
    @Test(arguments: ["404 Not Found", "403 Forbidden", "429 Too Many Requests"])
    func aRefusalIsAnAnswerWithNothingInIt(status: String) async throws {
        let server = try Listener()
        var request = LatestRelease.request
        request.url = URL(string: "http://127.0.0.1:\(server.port)/")
        async let sent = server.answer(status, body: #"{"message":"no"}"#)
        #expect(try await LatestRelease.fetch(request).isEmpty)
        _ = try await sent
    }

    @Test func aFaultAtGitHubIsAFailedTry() async throws {
        let server = try Listener()
        var request = LatestRelease.request
        request.url = URL(string: "http://127.0.0.1:\(server.port)/")
        async let sent = server.answer("503 Service Unavailable", body: "")
        await #expect(throws: (any Error).self) { try await LatestRelease.fetch(request) }
        _ = try await sent
    }

    @Test func downloadOpensTheReleasePage() {
        #expect(LatestRelease.page.absoluteString == "https://github.com/uxieee/uxietranscribe/releases/latest")
    }
}

/// One request on 127.0.0.1: what arrived, and an answer to it.
private final class Listener: Sendable {
    let port: UInt16
    private let socket: Int32

    init() throws {
        socket = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let socket = socket
        let ok = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(socket, $0, length) == 0 && listen(socket, 1) == 0 && getsockname(socket, $0, &length) == 0
            }
        }
        guard ok else { throw URLError(.cannotConnectToHost) }
        port = UInt16(bigEndian: address.sin_port)
    }

    deinit { close(socket) }

    @concurrent func answer(_ status: String, body: String) async throws -> String {
        // accept waits for ever on its own.
        var waiting = pollfd(fd: socket, events: Int16(POLLIN), revents: 0)
        guard poll(&waiting, 1, 20_000) == 1 else { throw URLError(.timedOut) }
        let client = accept(socket, nil, nil)
        guard client >= 0 else { throw URLError(.timedOut) }
        defer { close(client) }
        var bytes = [UInt8](repeating: 0, count: 8_192)
        var sent = ""
        while !sent.contains("\r\n\r\n") {
            let count = recv(client, &bytes, bytes.count, 0)
            guard count > 0 else { break }
            sent += String(decoding: bytes[0..<count], as: UTF8.self)
        }
        let reply = "HTTP/1.1 \(status)\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
        _ = reply.withCString { send(client, $0, strlen($0), 0) }
        return sent
    }
}
