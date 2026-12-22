import Darwin
import Foundation

struct HTTPRequest {
    var method: String
    var path: String  // without the query string
    var headers: [String: String]  // names in lower case
    var body: Data
}

struct HTTPResponse {
    var status = 200
    var type = "application/json"
    var body: Data

    static func json(_ value: JSON, status: Int = 200) -> HTTPResponse {
        HTTPResponse(status: status, body: Data(value.serialized().utf8))
    }

    static func error(_ message: String, status: Int) -> HTTPResponse {
        json(["error": .string(message)], status: status)
    }
}

/// A small web server for this Mac only: one short-lived thread per request, one request per connection.
public final class HTTPServer {
    private static let headerLimit = 65536, bodyLimit = 65536
    private static let reasons = [200: "OK", 400: "Bad Request", 403: "Forbidden", 404: "Not Found",
                                  500: "Internal Server Error", 501: "Not Implemented"]

    private let listener: Int32
    private let handler: (HTTPRequest) -> HTTPResponse

    /// Binds to 127.0.0.1. Throws when the port is taken.
    init(port: UInt16, handler: @escaping (HTTPRequest) -> HTTPResponse) throws {
        self.handler = handler
        listener = socket(AF_INET, SOCK_STREAM, 0)
        guard listener >= 0 else { throw Failure("could not open a socket: \(String(cString: strerror(errno)))") }
        _ = fcntl(listener, F_SETFD, FD_CLOEXEC)
        var yes: Int32 = 1
        setsockopt(listener, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let fd = listener
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0, listen(listener, 16) == 0 else {
            let reason = String(cString: strerror(errno))
            close(listener)
            throw Failure("could not listen on port \(port): \(reason)")
        }
    }

    /// The port in use, also when the system was left to choose one (port 0).
    var port: UInt16 {
        var address = sockaddr_in()
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(listener, $0, &size) }
        }
        return UInt16(bigEndian: address.sin_port)
    }

    /// Serve requests on background threads.
    public func start() {
        Thread.detachNewThread { [self] in
            while true {
                let connection = accept(listener, nil, nil)
                guard connection >= 0 else {
                    Thread.sleep(forTimeInterval: 0.05)
                    continue
                }
                Thread.detachNewThread { [self] in autoreleasepool { serve(connection) } }
            }
        }
    }

    private func serve(_ connection: Int32) {
        defer { close(connection) }
        _ = fcntl(connection, F_SETFD, FD_CLOEXEC)
        var yes: Int32 = 1
        setsockopt(connection, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
        var patience = timeval(tv_sec: 30, tv_usec: 0)
        setsockopt(connection, SOL_SOCKET, SO_RCVTIMEO, &patience, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(connection, SOL_SOCKET, SO_SNDTIMEO, &patience, socklen_t(MemoryLayout<timeval>.size))

        guard let request = readRequest(connection) else { return }
        let response = ["GET", "POST"].contains(request.method)
            ? handler(request) : .error("unsupported method", status: 501)
        let head = """
            HTTP/1.0 \(response.status) \(HTTPServer.reasons[response.status] ?? "")\r
            Content-Type: \(response.type)\r
            Content-Length: \(response.body.count)\r
            Cache-Control: no-store\r
            Connection: close\r
            \r

            """
        send(Data(head.utf8) + response.body, to: connection)
    }

    /// Nil when the client hangs up, is too slow or does not speak HTTP.
    private func readRequest(_ connection: Int32) -> HTTPRequest? {
        var data = Data()
        let separator = Data("\r\n\r\n".utf8)
        var headEnd: Data.Index?
        while headEnd == nil {
            guard data.count <= HTTPServer.headerLimit, let chunk = receive(connection) else { return nil }
            data.append(chunk)
            headEnd = data.range(of: separator)?.lowerBound
        }
        let lines = String(decoding: data[..<headEnd!], as: UTF8.self).components(separatedBy: "\r\n")
        let start = lines[0].split(separator: " ")
        guard start.count == 3, start[2].hasPrefix("HTTP/") else { return nil }

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = String(line[line.index(after: colon)...]).trimmed
        }
        let length = min(max(Int(headers["content-length"] ?? "") ?? 0, 0), HTTPServer.bodyLimit)
        var body = Data(data[(headEnd! + separator.count)...])
        while body.count < length {
            guard let chunk = receive(connection) else { return nil }
            body.append(chunk)
        }
        let path = start[1].split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false)[0]
        return HTTPRequest(method: String(start[0]), path: String(path), headers: headers, body: Data(body.prefix(length)))
    }

    private func receive(_ connection: Int32) -> Data? {
        var buffer = [UInt8](repeating: 0, count: 16384)
        let count = recv(connection, &buffer, buffer.count, 0)
        return count > 0 ? Data(buffer[..<count]) : nil
    }

    private func send(_ data: Data, to connection: Int32) {
        data.withUnsafeBytes { bytes in
            var sent = 0
            while sent < bytes.count {
                let count = Darwin.send(connection, bytes.baseAddress! + sent, bytes.count - sent, 0)
                guard count > 0 else { return }
                sent += count
            }
        }
    }
}
