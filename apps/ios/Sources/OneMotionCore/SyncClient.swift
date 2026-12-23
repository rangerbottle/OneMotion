import Foundation
import CryptoKit
import Security

struct SyncProfile: Codable, Sendable {
    let id: UUID
    let name, language: String
    let revision: Int
}

struct SyncIndex: Decodable, Sendable {
    struct Session: Decodable, Sendable {
        let id: UUID
        let revision: Int
        let movie: Bool
        let media: String
    }
    let profile: SyncProfile
    let sessions: [Session]
}

enum SyncFailure: Error {
    case invalid, revoked, stale, unavailable, storage, unsupported
}

struct SyncLink: Codable, Sendable {
    let url: URL
    let pin: String?
    let device, account: UUID
    let token: String
    let name: String

    struct Ticket: Decodable, Sendable {
        let url: String
        let pin: String?
        let code: String
        let account: UUID

        func validate() throws -> URL {
            let address = try Server(url).url
            guard address.scheme == "https", code.utf8.count == 43 else { throw SyncFailure.invalid }
            if let pin {
                guard pin.count == 64, pin.allSatisfy(\.isHexDigit) else { throw SyncFailure.invalid }
            }
            return address
        }
    }

    static func pair(_ text: String) async throws -> (Self, SyncProfile) {
        struct Claim: Codable { let code: String }
        struct Response: Decodable {
            let token: String
            let device: UUID
            let profile: SyncProfile
        }
        guard text.utf8.count < 2048 else { throw SyncFailure.invalid }
        let ticket = try JSONDecoder().decode(Ticket.self, from: Data(text.utf8))
        let url = try ticket.validate()
        let client = SyncClient(url: url, pin: ticket.pin)
        let entry: Response = try await client.request("pair", "POST", body: try JSONEncoder().encode(Claim(code: ticket.code)))
        guard entry.profile.id == ticket.account else { throw SyncFailure.invalid }
        let link = Self(url: url, pin: ticket.pin, device: entry.device, account: entry.profile.id,
                        token: entry.token, name: entry.profile.name)
        return (link, entry.profile)
    }
}

private extension Data {
    var hex: String { map { String(format: "%02x", $0) }.joined() }
}

/// Only this URLSession trusts the exact local certificate in the physical invitation.
/// Remote origins follow platform trust. Redirects never receive device credentials.
private final class Trust: NSObject, URLSessionTaskDelegate {
    let pin: String?
    init(_ pin: String?) { self.pin = pin }
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping @Sendable (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        guard let pin else { completionHandler(.performDefaultHandling, nil); return }
        guard challenge.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              let trust = challenge.protectionSpace.serverTrust,
              let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let leaf = chain.first,
              Data(SHA256.hash(data: SecCertificateCopyData(leaf) as Data)).hex == pin,
              SecTrustSetAnchorCertificates(trust, [leaf] as CFArray) == errSecSuccess,
              SecTrustSetAnchorCertificatesOnly(trust, true) == errSecSuccess,
              SecTrustEvaluateWithError(trust, nil) else {
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }
}

final class SyncClient: Sendable {
    private let origin: URL
    private let token: String?
    private let session: URLSession

    init(url: URL, pin: String?, token: String? = nil) {
        origin = url.appending(path: "sync/v1")
        self.token = token
        let config = URLSessionConfiguration.ephemeral
        config.allowsCellularAccess = false
        config.httpShouldSetCookies = false
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 15
        session = URLSession(configuration: config, delegate: Trust(pin), delegateQueue: nil)
    }

    convenience init(_ link: SyncLink) {
        self.init(url: link.url, pin: link.pin, token: link.token)
    }
    deinit { session.invalidateAndCancel() }

    private func make(_ path: String, _ method: String, query: [URLQueryItem] = []) -> URLRequest {
        var address = origin.appending(path: path)
        if !query.isEmpty { address.append(queryItems: query) }
        var req = URLRequest(url: address)
        req.httpMethod = method
        if let token { req.setValue("Bearer "+token, forHTTPHeaderField: "Authorization") }
        return req
    }

    private func check(_ response: URLResponse) throws {
        switch (response as? HTTPURLResponse)?.statusCode {
        case 200, 201: break
        case 401: throw SyncFailure.revoked
        case 409: throw SyncFailure.stale
        case 413, 415, 422: throw SyncFailure.unsupported
        default: throw SyncFailure.unavailable
        }
    }

    func request<T: Decodable>(_ path: String, _ method: String = "GET", body: Data? = nil) async throws -> T {
        var req = make(path, method)
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = body
        }
        let (data, response) = try await session.data(for: req)
        try check(response)
        return try JSONDecoder().decode(T.self, from: data)
    }

    func language(_ code: String, revision: Int) async throws -> SyncProfile {
        struct Change: Encodable { let language: String; let revision: Int }
        return try await request("language", "PATCH", body: JSONEncoder().encode(Change(language: code, revision: revision)))
    }

    func fetch(_ id: UUID) async throws -> SyncRecord { try await request("workouts/"+id.uuidString) }

    func put(_ item: SyncRecord) async throws -> SyncRecord {
        try await request("workouts/"+item.id.uuidString, "PUT", body: JSONEncoder().encode(item))
    }

    func download(_ id: UUID, to url: URL) async throws {
        let (temp, response) = try await session.download(for: make("workouts/"+id.uuidString+"/replay", "GET"))
        try check(response)
        try Task.checkCancellation()
        guard response.mimeType == "video/mp4" else { throw SyncFailure.invalid }
        try FileManager.default.moveItem(at: temp, to: url)
    }

    struct Media: Decodable {
        let offset: Int
        let state: String
    }

    /// File is an immutable hard link. Each chunk is retried from the server's
    /// committed offset, never from a guessed local progress counter.
    func upload(_ id: UUID, file: URL, onProgress: @escaping @Sendable (Double) async -> Void) async throws -> String {
        let path = "workouts/"+id.uuidString+"/media"
        var status: Media = try await request(path)
        if ["processing", "available"].contains(status.state) { return status.state }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let size = Int(try handle.seekToEnd())
        guard (16...2_147_483_648).contains(size) else { throw SyncFailure.unsupported }
        try handle.seek(toOffset: 0)
        var hash = SHA256()
        let block = 4*1024*1024
        while let data = try handle.read(upToCount: block), !data.isEmpty {
            try Task.checkCancellation()
            hash.update(data: data)
        }
        let digest = Data(hash.finalize()).hex
        guard (0..<size).contains(status.offset) else { throw SyncFailure.invalid }
        try handle.seek(toOffset: UInt64(status.offset))
        while status.offset < size {
            try Task.checkCancellation()
            guard let data = try handle.read(upToCount: block), !data.isEmpty else { throw SyncFailure.storage }
            var req = make(path,"PUT",query: [
                .init(name:"size", value:String(size)), .init(name:"offset",value:String(status.offset)),
                .init(name:"digest",value:digest)])
            req.setValue("application/octet-stream", forHTTPHeaderField:"Content-Type")
            let (reply, response) = try await session.upload(for:req,from:data)
            try check(response)
            let next = try JSONDecoder().decode(Media.self, from: reply)
            guard next.offset > status.offset && next.offset <= size else { throw SyncFailure.invalid }
            status = next
            await onProgress(Double(status.offset)/Double(size))
        }
        return status.state
    }
}
