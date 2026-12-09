import Foundation
import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// What the stub answers every request of its sessions with.
enum StubAnswer: Sendable {
    case http(Int, String)
    /// As without a network.
    case offline
    /// Never: only cancelling ends the request.
    case hang
}

/// A request as the stub saw it.
struct StubRequest: Sendable {
    let method: String?
    let url: String?
    /// With their names in small letters.
    let headers: [String: String]
    let body: Data

    var key: String? { headers["x-api-key"] }
}

/// Every request of a session from `ClaudeStub.session` ends here, so no test reaches the network. A test tells its
/// requests from those of earlier tests by the made-up key it used.
final class ClaudeStub: URLProtocol, @unchecked Sendable {
    private static let state = StubState()

    static func session(_ answer: StubAnswer) -> URLSession {
        state.answer(answer)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [ClaudeStub.self]
        return URLSession(configuration: configuration)
    }

    static func seen(key: String) -> [StubRequest] {
        state.seen.filter { request -> Bool in request.key == key }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }

    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        var headers: [String: String] = [:]
        for (name, value) in request.allHTTPHeaderFields ?? [:] { headers[name.lowercased()] = value }
        let seen = StubRequest(
            method: request.httpMethod, url: request.url?.absoluteString, headers: headers, body: Self.body(request))
        switch Self.state.record(seen) {
        case .http(let status, let body):
            guard let url = request.url,
                  let response = HTTPURLResponse(
                      url: url, statusCode: status, httpVersion: "HTTP/1.1",
                      headerFields: ["content-type": "application/json"])
            else { return }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        case .offline:
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
        case .hang:
            break
        }
    }

    override func stopLoading() {}

    /// On Apple's systems the body comes as a stream.
    private static func body(_ request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4_096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(buffer, count: count)
        }
        return data
    }
}

private final class StubState: @unchecked Sendable {
    private let lock = NSLock()
    private var current = StubAnswer.hang
    private var requests: [StubRequest] = []

    func answer(_ answer: StubAnswer) {
        lock.lock()
        defer { lock.unlock() }
        current = answer
    }

    func record(_ request: StubRequest) -> StubAnswer {
        lock.lock()
        defer { lock.unlock() }
        requests.append(request)
        return current
    }

    var seen: [StubRequest] {
        lock.lock()
        defer { lock.unlock() }
        return requests
    }
}

/// Any JSON, to compare two texts by what they say rather than by their spacing or the order of their keys.
enum JSONValue: Decodable, Equatable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([JSONValue])
    case object([String: JSONValue])

    init(_ data: Data) throws {
        self = try JSONDecoder().decode(JSONValue.self, from: data)
    }

    init(from decoder: any Decoder) throws {
        let value = try decoder.singleValueContainer()
        if value.decodeNil() {
            self = .null
        } else if let flag = try? value.decode(Bool.self) {
            self = .bool(flag)
        } else if let number = try? value.decode(Double.self) {
            self = .number(number)
        } else if let text = try? value.decode(String.self) {
            self = .string(text)
        } else if let items = try? value.decode([JSONValue].self) {
            self = .array(items)
        } else {
            self = .object(try value.decode([String: JSONValue].self))
        }
    }
}
