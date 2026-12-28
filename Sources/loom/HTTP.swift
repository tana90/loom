import Foundation
import Network

typealias Connection = NetworkConnection<TCP>

/// An error the client is told about.
struct Failure: LocalizedError {
    let status: Int
    let message: String
    var code: String?

    var errorDescription: String? { message }
}

/// The client closed the connection, so there is nobody left to answer.
struct ClientGone: Error {}

struct HTTPRequest {
    private static let largestBody = 64 << 20

    let method: String
    let path: String
    let bodyLength: Int
    /// Whether the client asks if it may send the body.
    private(set) var asksFirst = false
    var body = Data()

    init(head: Data) throws {
        let lines = String(decoding: head, as: UTF8.self).split(separator: "\r\n")
        let start = lines.first?.split(separator: " ") ?? []
        guard start.count == 3 else { throw Failure(status: 400, message: "Malformed HTTP request.") }
        var bodyLength = 0
        for line in lines.dropFirst() {
            let field = line.split(separator: ":", maxSplits: 1)
            guard field.count == 2 else { continue }
            switch field[0].lowercased() {
            case "content-length":
                guard let length = Int(field[1].trimmingCharacters(in: .whitespaces)),
                    (0...Self.largestBody).contains(length)
                else { throw Failure(status: 413, message: "The request body is too large.") }
                bodyLength = length
            case "expect":
                asksFirst = field[1].trimmingCharacters(in: .whitespaces).lowercased() == "100-continue"
            case "transfer-encoding":
                throw Failure(status: 411, message: "Send the request body with a Content-Length.")
            default: break
            }
        }
        method = String(start[0])
        path = String(start[1].prefix { $0 != "?" })
        self.bodyLength = bodyLength
    }
}

/// Enough of HTTP/1.1 for one request per connection.
extension NetworkConnection where ApplicationProtocol == TCP {
    func readRequest() async throws -> HTTPRequest {
        var received = Data()
        while true {
            if let end = received.range(of: Data("\r\n\r\n".utf8)) {
                var request = try HTTPRequest(head: received[..<end.lowerBound])
                request.body = Data(received[end.upperBound...])
                // Without an answer curl waits a second before it sends a picture.
                if request.asksFirst, request.body.count < request.bodyLength {
                    try await send(Data("HTTP/1.1 100 Continue\r\n\r\n".utf8))
                }
                while request.body.count < request.bodyLength {
                    request.body += try await readBytes(atMost: request.bodyLength - request.body.count)
                }
                return request
            }
            guard received.count < 64 << 10 else {
                throw Failure(status: 431, message: "The request header is too large.")
            }
            received += try await readBytes(atMost: 64 << 10)
        }
    }

    func readBytes(atMost count: Int) async throws -> Data {
        let content = try await receive(atMost: count).content
        guard !content.isEmpty else { throw ClientGone() }
        return content
    }

    /// Returns once the client hangs up. Whatever it still sends is ignored.
    func waitUntilClosed() async {
        do {
            while true { _ = try await readBytes(atMost: 1024) }
        } catch {
            // However the read ends, so did the connection.
        }
    }

    func respond(status: Int = 200, with value: some Encodable) async throws {
        let body = try JSON.encode(value)
        let head = makeHead(
            status: status, "Content-Type: application/json", "Content-Length: \(body.count)")
        try await send(head + body, endOfStream: true)
    }

    func openEventStream() async throws {
        try await send(
            makeHead(status: 200, "Content-Type: text/event-stream", "Cache-Control: no-cache"))
    }

    func sendEvent(_ value: some Encodable) async throws {
        try await send(Data("data: ".utf8) + JSON.encode(value) + Data("\n\n".utf8))
    }

    func closeEventStream() async throws {
        try await send(Data("data: [DONE]\n\n".utf8), endOfStream: true)
    }

    private func makeHead(status: Int, _ fields: String...) -> Data {
        let start = "HTTP/1.1 \(status) \(status == 200 ? "OK" : "Error")"
        let lines = [start] + fields + ["Connection: close", "", ""]
        return Data(lines.joined(separator: "\r\n").utf8)
    }
}
