import Foundation
import Network

enum PracticeError: LocalizedError {
    case server, clip, unavailable(String)
    var errorDescription: String? {
        switch self {
        case .server: "Choose a OneMotion server in Settings. Use a local address or HTTPS."
        case .clip: "Choose one shot in MOV or MP4, up to 12 seconds, 50 MB, 4K and 120 fps."
        case .unavailable(let message): message
        }
    }
}

struct Server: Sendable {
    let url: URL

    init(_ input: String) throws {
        let input = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parts = URLComponents(string: input), let url = parts.url,
              let host = parts.host?.lowercased(), !host.isEmpty,
              parts.query == nil, parts.fragment == nil, parts.user == nil, parts.password == nil,
              parts.path.isEmpty || parts.path == "/",
              parts.scheme == "https" || (parts.scheme == "http" && Self.local(host)) else {
            throw PracticeError.server
        }
        self.url = url
    }

    private static func local(_ host: String) -> Bool {
        if ["localhost", "[::1]"].contains(host) || host.hasSuffix(".local") { return true }
        guard let address = IPv4Address(host) else { return false }
        let bytes = address.rawValue
        return bytes[0] == 127 || bytes[0] == 10 ||
            (bytes[0] == 192 && bytes[1] == 168) ||
            (bytes[0] == 172 && (16...31).contains(bytes[1]))
    }

    func athleteLink(id: String, inferWebPort: Bool = true) -> URL {
        var parts = URLComponents(url: url.appending(path: "analyze"), resolvingAgainstBaseURL: false)!
        // The gateway serves both routes on a single port. The dev servers use a pair.
        if inferWebPort && parts.port == 8000 { parts.port = 3000 }
        parts.queryItems = [.init(name: "analysis", value: id), .init(name: "view", value: "athlete")]
        return parts.url!
    }
}

private final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

struct AnalysisService: Sendable {
    let server: Server
    private static let session = URLSession(configuration: .ephemeral, delegate: NoRedirect(), delegateQueue: nil)

    private struct APIError: Decodable { let detail: String }
    struct Replay: Decodable, Sendable {
        let analysisId: String
        let playerSequence: PlayerTrack
        let templateSequence: PlayerTrack
        let templatePhases: [Report.Phase]
        let templateVideoUrl: String?
    }

    static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(T.self, from: data)
    }

    private func checked(_ response: (Data, URLResponse)) throws -> Data {
        let (data, response) = response
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            let detail = try? Self.decode(APIError.self, from: data).detail
            throw PracticeError.unavailable(detail ?? "Check your server address and try again.")
        }
        return data
    }

    func check() async throws {
        let request = URLRequest(url: server.url.appending(path: "ready"), timeoutInterval: 8)
        struct Readiness: Decodable { let status: String }
        let data = try checked(await Self.session.data(for: request))
        guard try Self.decode(Readiness.self, from: data).status == "ready" else {
            throw PracticeError.unavailable("The analysis server is still starting.")
        }
    }

    func analyze(file: URL) async throws -> Report {
        var request = URLRequest(url: server.url.appending(path: "api/v1/analysis"), timeoutInterval: 125)
        request.httpMethod = "POST"
        let boundary = UUID().uuidString
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        let body = try PracticeFiles.temporaryURL(ext: "multipart")
        defer { try? FileManager.default.removeItem(at: body) }
        try Self.writeUpload(file: file, to: body, boundary: boundary)
        let data = try checked(await Self.session.upload(for: request, fromFile: body))
        return try Self.decode(Report.self, from: data)
    }

    static func writeUpload(file: URL, to destination: URL, boundary: String) throws {
        let ext = file.pathExtension.lowercased()
        guard ["mov", "mp4"].contains(ext),
              let bytes = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              (1...ClipLimits.maxBytes).contains(bytes) else { throw PracticeError.clip }
        let mime = ext == "mov" ? "video/quicktime" : "video/mp4"
        let header = "--\(boundary)\r\nContent-Disposition: form-data; name=\"video\"; filename=\"shot.\(ext)\"\r\nContent-Type: \(mime)\r\n\r\n"
        try Data(header.utf8).write(to: destination, options: .withoutOverwriting)
        let writer = try FileHandle(forWritingTo: destination)
        defer { try? writer.close() }
        let reader = try FileHandle(forReadingFrom: file)
        defer { try? reader.close() }
        try writer.seekToEnd()
        while let chunk = try reader.read(upToCount: 256 * 1024), !chunk.isEmpty {
            try Task.checkCancellation()
            try writer.write(contentsOf: chunk)
        }
        try writer.write(contentsOf: Data("\r\n--\(boundary)--\r\n".utf8))
    }

    func track(id: String) async throws -> PlayerTrack {
        try await replay(id: id).playerSequence
    }

    func replay(id: String) async throws -> Replay {
        let url = server.url.appending(path: "api/v1/analysis").appending(component: id).appending(path: "replay")
        let data = try checked(await Self.session.data(from: url))
        let replay = try Self.decode(Replay.self, from: data)
        guard replay.analysisId == id else { throw PracticeError.unavailable("Replay mismatch.") }
        return replay
    }
}
