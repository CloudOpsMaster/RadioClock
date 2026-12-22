#!/bin/sh
set -eu
cd "$(dirname "$0")/.."

# Bind a temporary macOS test build to loopback only.
# Production Wi-Fi interface selection and iOS lifecycle remain device checks.
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
export CLANG_MODULE_CACHE_PATH="$work/modules"
sed -e 's/== "en0"/== "lo0"/' -e 's/params.requiredInterfaceType = .wifi/params.requiredInterfaceType = .loopback/' -e 's/value >> 24 == 10/value >> 24 == 127/' App/RemoteServer.swift > "$work/RemoteServer.swift"
cat > "$work/Smoke.swift" <<'SWIFT'
import Foundation

@main struct Smoke {
    @MainActor static func main() async throws {
        let server = RemoteServer()
        var settings = Settings()
        server.read = { try? JSONEncoder().encode(RemoteSettings(settings)) }
        server.write = { data in
            let update = try JSONDecoder().decode(RemoteSettings.self, from: data)
            try update.apply(to: &settings, stations: [])
        }
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.timeoutIntervalForRequest = 3
        let client = URLSession(configuration: config)
        func send(_ path: String, body: Data? = nil, origin: String? = nil, cookie: String? = nil,
                  csrf: String? = nil) async throws -> (Data, HTTPURLResponse) {
            var request = URLRequest(url: URL(string: "http://127.0.0.1:8765" + path)!)
            if let body = body {
                request.httpMethod = "POST"
                request.httpBody = body
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            }
            request.setValue(origin, forHTTPHeaderField: "Origin")
            request.setValue(cookie, forHTTPHeaderField: "Cookie")
            request.setValue(csrf, forHTTPHeaderField: "X-CSRF-Token")
            let (data, response) = try await client.data(for: request)
            return (data, response as! HTTPURLResponse)
        }
        let origin = "http://127.0.0.1:8765"
        server.update(enabled: true, foreground: true, now: Date())
        for _ in 0..<40 where server.address == nil {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        guard let address = server.address, address == origin else {
            print("Listener did not become ready: \(server.status)")
            exit(2)
        }
        let (_, unauthenticated) = try await send("/state")
        precondition(unauthenticated.statusCode == 401)
        server.issue()
        let body = try JSONEncoder().encode(["code": server.code!])
        let (_, missingOrigin) = try await send("/pair", body: body)
        precondition(missingOrigin.statusCode == 403)
        let (_, paired) = try await send("/pair", body: body, origin: origin)
        precondition(paired.statusCode == 204)
        let cookie = String(paired.value(forHTTPHeaderField: "Set-Cookie")!.split(separator: ";").first!)
        let (_, reused) = try await send("/pair", body: body, origin: origin)
        precondition(reused.statusCode == 403)
        let (json, authorized) = try await send("/state", cookie: cookie)
        precondition(authorized.statusCode == 200)
        let csrf = (try JSONSerialization.jsonObject(with: json) as! [String: Any])["csrf"] as! String
        var edited = RemoteSettings(settings)
        edited.brightness = 0.5
        let payload = try JSONEncoder().encode(edited)
        let (_, missingCSRF) = try await send("/settings", body: payload, origin: origin, cookie: cookie)
        precondition(missingCSRF.statusCode == 401)
        let (_, updated) = try await send("/settings", body: payload, origin: origin, cookie: cookie, csrf: csrf)
        precondition(updated.statusCode == 204 && settings.brightness == 0.5)
        let (_, stale) = try await send("/settings", body: payload, origin: origin, cookie: cookie, csrf: csrf)
        precondition(stale.statusCode == 409)
        let (_, invalid) = try await send("/settings", body: Data("{}".utf8), origin: origin, cookie: cookie, csrf: csrf)
        precondition(invalid.statusCode == 400)
        server.update(enabled: true, foreground: false, now: Date())
        precondition(server.address == nil)
        do {
            _ = try await send("/state", cookie: cookie)
            preconditionFailure("Remote accepted a request while backgrounded")
        } catch let error as URLError {
            precondition(error.code == .cannotConnectToHost || error.code == .networkConnectionLost)
        }
        server.update(enabled: true, foreground: true, now: Date())
        for _ in 0..<40 where server.address == nil {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        let (_, oldSession) = try await send("/state", cookie: cookie)
        precondition(oldSession.statusCode == 401)
        print("TCP smoke passed: auth, origin, CSRF, replay, revisions, validation, foreground stop and restart")
    }
}
SWIFT
swiftc -swift-version 5 -o "$work/smoke" Core/*.swift "$work/RemoteServer.swift" "$work/Smoke.swift"
"$work/smoke"
