import Foundation

/// The dashboard page and the JSON API behind it.
public final class API {
    private let monitor: Monitor
    private let allowedHosts: Set<String>
    private var settings: Settings { monitor.settings }
    private var claude: Claude { monitor.claude }

    init(monitor: Monitor, port: UInt16) {
        self.monitor = monitor
        allowedHosts = ["127.0.0.1:\(port)", "localhost:\(port)"]
    }

    /// Start serving. Throws when the port is taken.
    public static func serve(_ monitor: Monitor, port: UInt16) throws -> HTTPServer {
        try HTTPServer(port: port, handler: API(monitor: monitor, port: port).respond)
    }

    func respond(to request: HTTPRequest) -> HTTPResponse {
        // Block DNS-rebinding and cross-site requests to this local-only API.
        guard allowedHosts.contains(request.headers["host"] ?? "") else { return .error("bad host", status: 403) }
        if request.method == "GET" { return get(request.path) }
        guard request.headers["x-weightroom"] == "1" else { return .error("missing header", status: 403) }
        if request.body.isEmpty { return post(request.path, [:]) }
        guard let payload = try? JSON.parse(request.body) else { return .error("bad json", status: 400) }
        return post(request.path, payload)
    }

    private func get(_ path: String) -> HTTPResponse {
        switch path {
        case "/":
            guard let page = Paths.dashboardPage() else { return .error("index.html is missing", status: 500) }
            return HTTPResponse(type: "text/html; charset=utf-8", body: page)
        case "/api/state":
            return .json(monitor.dashboard())
        case "/api/settings":
            return .json(setup())
        default:
            return .error("not found", status: 404)
        }
    }

    private func post(_ path: String, _ payload: JSON) -> HTTPResponse {
        switch path {
        case "/api/model":
            guard let gb = (payload["gb"] ?? 0).lenientNumber, !gb.isNaN else {
                return .error("gb must be a number", status: 400)
            }
            let size = min(max(gb, 0), 512)
            return .json(["ok": true, "fit": monitor.plan(size), "model_gb": .double(size)])

        case "/api/check":
            if let block = claude.budgetBlock(), !(payload["force"]?.isTruthy ?? false) {
                return .json(["started": false, "blocked": .string(block)])
            }
            let started = monitor.startCheck("manual")
            return .json(["started": .bool(started), "running_since": JSON(monitor.runningSince)])

        case "/api/settings":
            return attempt(status: 400) {
                try settings.update(payload)
                return ["ok": true]
            }

        case "/api/key":
            return attempt(status: 400) {
                if payload["clear"]?.isTruthy ?? false {
                    claude.keychain.delete()
                } else {
                    try claude.keychain.save((payload["key"]?.text ?? "").trimmed)
                }
                return ["ok": true, "key_hint": JSON(claude.keychain.hint())]
            }

        case "/api/key/test":
            return .json(claude.testKey())

        case "/api/clear-history":
            monitor.clearHistory()
            return .json(["ok": true])

        case "/api/login-item":
            return attempt(status: 500) {
                try LoginItem.set(payload["enabled"]?.isTruthy ?? false)
                return ["ok": true, "login_item": .bool(LoginItem.isEnabled)]
            }

        case "/api/quit":
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { _exit(0) }  // after the reply is out
            return .json(["ok": true])

        default:
            return .error("not found", status: 404)
        }
    }

    private func attempt(status: Int, _ action: () throws -> JSON) -> HTTPResponse {
        do {
            return .json(try action())
        } catch {
            return .json(["ok": false, "error": .string(error.localizedDescription)], status: status)
        }
    }

    /// Everything the Setup tab shows.
    private func setup() -> JSON {
        let stats = UsageStats(Ledger.read())
        var sensitivity: JSON = [:]
        for level in Sensitivity.allCases {
            let limits = level.thresholds
            sensitivity[level.rawValue] = [.double(limits.availDrop), .double(limits.swapGrowth), .double(limits.appGrowth)]
        }
        return [
            "settings": settings.json, "models": .array(ClaudeModel.all.map(\.json)),
            "price_source": .string(ClaudeModel.priceSource), "key_hint": JSON(claude.keychain.hint()),
            "cli_found": .bool(claude.hasCommand), "backend": .string(claude.backend.rawValue),
            "stats": stats.json, "estimates": stats.estimates(dailyLimit: settings.dailyLimit),
            "login_item": .bool(LoginItem.isEnabled), "sensitivity": sensitivity,
            "data_dir": .string(Paths.data.path), "gpu_default": .double(monitor.defaultGPULimitGB.rounded(1)),
            "env_override": .bool(claude.isOverriddenByEnvironment),
        ]
    }
}
