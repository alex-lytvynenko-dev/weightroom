import Foundation

/// Minimal blocking HTTP requests; only ever called from background threads.
enum HTTP {
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpShouldSetCookies = false
        return URLSession(configuration: configuration)
    }()

    static func send(_ request: URLRequest) throws -> (status: Int, body: Data) {
        var outcome: Result<(status: Int, body: Data), Error> = .failure(URLError(.unknown))
        let done = DispatchSemaphore(value: 0)
        session.dataTask(with: request) { data, response, error in
            if let error {
                outcome = .failure(error)
            } else if let response = response as? HTTPURLResponse {
                outcome = .success((response.statusCode, data ?? Data()))
            }
            done.signal()
        }.resume()
        done.wait()  // URLSession enforces the request's own timeout
        return try outcome.get()
    }

    /// A JSON document, or nil when the server is not there or does not answer properly.
    static func getJSON(_ url: String, timeout: Double) -> JSON? {
        guard let url = URL(string: url) else { return nil }
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        guard let reply = try? send(request), (200..<300).contains(reply.status) else { return nil }
        return try? JSON.parse(reply.body)
    }
}
