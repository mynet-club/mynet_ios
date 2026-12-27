import Foundation

struct ApiResult {
    let ok: Bool
    let httpCode: Int
    let data: [String: Any]?
    let message: String
    let needLogin: Bool
    let raw: [String: Any]?
}

enum LocalApiClient {
    static let baseURL = "http://127.0.0.1:8096"

    static func login(email: String, password: String) async -> ApiResult {
        await request("POST", "/api/v1/wizard/login", body: ["email": email, "password": password])
    }

    static func logout() async -> ApiResult {
        await request("POST", "/api/v1/wizard/logout", body: [:])
    }

    static func getGateway() async -> ApiResult {
        await request("GET", "/api/v1/config/gateway")
    }

    static func setGateway(_ hostOrUrl: String) async -> ApiResult {
        await request("PUT", "/api/v1/config/gateway", body: ["gateway": hostOrUrl])
    }

    static func getZoneContext() async -> ApiResult {
        await request("GET", "/api/v1/wizard/zone-context")
    }

    static func getIdentity() async -> ApiResult {
        await request("GET", "/api/v1/config/identity")
    }

    static func getCloudNodes() async -> ApiResult {
        await request("GET", "/api/v1/config/cloud", timeout: 25)
    }

    static func accelerationExits(_ node: String) async -> ApiResult {
        await request("GET", "/api/v1/acceleration/devices?include_offline=1&consumer_node_id=" + node)
    }

    static func getProxyPolicy() async -> ApiResult {
        await request("GET", "/api/v1/plugin/proxy")
    }

    static func setProxyPolicy(enabled: Bool, exitNodeId: String?, exitVia: String?, region: String, consumer: String? = nil) async -> ApiResult {
        var exits: [[String: Any]] = []
        if enabled, let nid = exitNodeId?.trimmingCharacters(in: .whitespaces), !nid.isEmpty {
            var exit: [String: Any] = [
                "node_id": nid,
                "weight": 100,
                "order": 1,
                "enabled": true,
            ]
            if let via = exitVia?.trimmingCharacters(in: .whitespaces), !via.isEmpty {
                exit["via"] = via
            }
            exits.append(exit)
        }
        let safeRegion = region == "international" ? "international" : "domestic"
        let policy: [String: Any] = [
            "enabled": enabled && !exits.isEmpty,
            "local_only": true,
            "role": "client",
            "region": safeRegion,
            "policy": "whitelist",
            "exits": exits,
        ]
        var body: [String: Any] = ["policy": policy]
        if enabled, let consumer { body["acceleration_consumer_node_id"] = consumer }
        return await request("POST", "/api/v1/plugin/proxy", body: body)
    }

    static func getPeerNames(ids: [String] = []) async -> [String: String] {
        var path = "/api/v1/peers/names"
        if !ids.isEmpty {
            let joined = ids.joined(separator: ",")
            let encoded = joined.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? joined
            path += "?ids=\(encoded)"
        }
        let res = await request("GET", path)
        guard res.ok, let names = res.data?["names"] as? [String: Any] else { return [:] }
        var out: [String: String] = [:]
        for (k, v) in names {
            let s = String(describing: v).trimmingCharacters(in: .whitespaces)
            if !k.isEmpty && !s.isEmpty && s != "null" { out[k] = s }
        }
        return out
    }

    static func request(_ method: String, _ path: String, body: [String: Any]? = nil, timeout: TimeInterval = 20) async -> ApiResult {
        guard let url = URL(string: baseURL + path) else {
            return ApiResult(ok: false, httpCode: 0, data: nil, message: "无效的本地服务地址", needLogin: false, raw: nil)
        }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = timeout
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if let body {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        }
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let rawText = String(data: data, encoding: .utf8) ?? ""
            guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                return ApiResult(
                    ok: (200...299).contains(code),
                    httpCode: code,
                    data: nil,
                    message: rawText.isEmpty ? "HTTP \(code)" : rawText,
                    needLogin: false,
                    raw: nil
                )
            }
            let ok = (obj["success"] as? Bool) ?? (200...299).contains(code)
            let dataObj = obj["data"] as? [String: Any]
            let msgRaw = (obj["message"] as? String) ?? (obj["error"] as? String) ?? ""
            let needLogin = (obj["need_login"] as? Bool) ?? (code == 401)
            return ApiResult(
                ok: ok,
                httpCode: code,
                data: dataObj,
                message: msgRaw.isEmpty ? (ok ? "" : "HTTP \(code)") : msgRaw,
                needLogin: needLogin,
                raw: obj
            )
        } catch {
            return ApiResult(
                ok: false,
                httpCode: 0,
                data: nil,
                message: error.localizedDescription,
                needLogin: false,
                raw: nil
            )
        }
    }
}
