import Combine
import Darwin
import Foundation
import Network

private struct WiFiAddress: Equatable {
    let host: String
    let address: UInt32
    let mask: UInt32

    static func current() -> Self? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return nil }
        defer { freeifaddrs(list) }
        var cursor = list
        while let node = cursor {
            let info = node.pointee
            cursor = info.ifa_next
            guard String(cString: info.ifa_name) == "en0", let ip = info.ifa_addr,
                  let netmask = info.ifa_netmask, ip.pointee.sa_family == UInt8(AF_INET),
                  info.ifa_flags & UInt32(IFF_UP) != 0 else { continue }
            let address = ip.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            let mask = netmask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            let value = UInt32(bigEndian: address)
            guard privateIPv4(value), mask != 0 else { continue }
            let host = [24, 16, 8, 0].map { String((value >> $0) & 255) }.joined(separator: ".")
            return Self(host: host, address: address, mask: mask)
        }
        return nil
    }

    private static func privateIPv4(_ value: UInt32) -> Bool {
        value >> 24 == 10 || value >> 20 == 0xAC1 || value >> 16 == 0xC0A8
    }

    func permits(_ endpoint: NWEndpoint) -> Bool {
        guard case let .hostPort(host, _) = endpoint, case let .ipv4(ip) = host else { return false }
        var parsed = in_addr()
        guard ip.rawValue.count == 4 else { return false }
        _ = withUnsafeMutableBytes(of: &parsed.s_addr) { ip.rawValue.copyBytes(to: $0) }
        return Self.privateIPv4(UInt32(bigEndian: parsed.s_addr)) && parsed.s_addr & mask == address & mask
    }
}

@MainActor final class RemoteServer: ObservableObject {
    @Published private(set) var address: String?
    @Published private(set) var code: String?
    @Published private(set) var status = "Remote is off"
    private var access = RemoteAccess()
    private var listener: NWListener?
    private var bound: WiFiAddress?
    private var connections: [UUID: NWConnection] = [:]
    private var retryAt = Date.distantPast
    private let port: NWEndpoint.Port = 8765
    private let page = Bundle.main.url(forResource: "Remote", withExtension: "html").flatMap { try? Data(contentsOf: $0) } ?? Data()
    private let script = Bundle.main.url(forResource: "Remote", withExtension: "js").flatMap { try? Data(contentsOf: $0) } ?? Data()
    private let css = Bundle.main.url(forResource: "Remote", withExtension: "css").flatMap { try? Data(contentsOf: $0) } ?? Data()
    var read: (() -> Data?)?
    var write: ((Data) throws -> Void)?
    var command: ((String, Int?) throws -> Void)?

    func update(enabled: Bool, foreground: Bool, now: Date) {
        if let expiry = access.expiry, now >= expiry { code = nil }
        guard enabled, foreground else {
            if listener != nil || code != nil { stop() }
            status = enabled ? "Open RadioClock to resume remote access" : "Remote is off"
            return
        }
        guard let wifi = WiFiAddress.current() else {
            if listener != nil || bound != nil { stop() }
            status = "Join a private Wi-Fi network"
            return
        }
        if bound != wifi {
            stop()
            bound = wifi
            retryAt = .distantPast
        }
        guard listener == nil, now >= retryAt else { return }
        retryAt = now.addingTimeInterval(5)
        do {
            let params = NWParameters.tcp
            params.requiredInterfaceType = .wifi
            params.requiredLocalEndpoint = .hostPort(host: NWEndpoint.Host(wifi.host), port: port)
            let server = try NWListener(using: params)
            listener = server
            status = "Starting local remote"
            server.stateUpdateHandler = { [weak self, weak server] state in
                Task { @MainActor in
                    guard let self = self, let server = server, self.listener === server else { return }
                    switch state {
                    case .ready:
                        guard server.port == self.port else {
                            self.stop()
                            self.status = "Could not bind the local remote port"
                            return
                        }
                        self.address = "http://\(wifi.host):\(self.port.rawValue)"
                        self.status = "Remote available on Wi-Fi"
                    case .waiting:
                        self.address = nil
                        self.status = "Check Local Network permission and Wi-Fi"
                    case .failed:
                        self.stop()
                        self.bound = wifi
                        self.status = "Could not open remote. Check Local Network permission."
                    default: break
                    }
                }
            }
            server.newConnectionHandler = { [weak self, weak server] connection in
                Task { @MainActor in
                    guard let self = self, let server = server, self.listener === server, wifi.permits(connection.endpoint),
                          self.connections.count < 12 else {
                        connection.cancel()
                        return
                    }
                    self.accept(connection)
                }
            }
            server.start(queue: .main)
        } catch {
            status = "Could not open local remote"
        }
    }

    func issue() {
        guard address != nil else { return }
        access.issue(now: Date())
        code = access.code
    }

    func revoke() {
        access.revoke()
        code = nil
    }

    private func stop() {
        listener?.cancel()
        listener = nil
        bound = nil
        address = nil
        connections.values.forEach { $0.cancel() }
        connections.removeAll()
        revoke()
    }

    private func accept(_ connection: NWConnection) {
        let id = UUID()
        connections[id] = connection
        connection.start(queue: .main)
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in self?.close(id) }
        receive(id, buffer: Data())
    }

    private func close(_ id: UUID) { connections.removeValue(forKey: id)?.cancel() }

    private func receive(_ id: UUID, buffer: Data) {
        connections[id]?.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] data, _, complete, error in
            Task { @MainActor in
                guard let self = self, self.connections[id] != nil else { return }
                guard error == nil, let data = data else { self.close(id); return }
                let combined = buffer + data
                do {
                    if let request = try RemoteRequest.parse(combined) {
                        self.respond(id, self.route(request))
                    } else if !complete {
                        self.receive(id, buffer: combined)
                    } else { self.close(id) }
                } catch { self.respond(id, Reply("400 Bad Request")) }
            }
        }
    }

    private struct Reply {
        var status: String
        var data: Data
        var type: String
        var cookie: String?

        init(_ status: String = "200 OK", _ data: Data = Data(), type: String = "application/json", cookie: String? = nil) {
            self.status = status
            self.data = data
            self.type = type
            self.cookie = cookie
        }
    }

    private func respond(_ id: UUID, _ reply: Reply) {
        var headers = [
            "HTTP/1.1 \(reply.status)", "Connection: close", "Content-Type: \(reply.type)",
            "Content-Length: \(reply.data.count)", "Cache-Control: no-store", "X-Content-Type-Options: nosniff",
            "Referrer-Policy: no-referrer",
            "Content-Security-Policy: default-src 'none'; script-src 'self'; style-src 'self'; connect-src 'self'; frame-ancestors 'none'; base-uri 'none'; form-action 'self'"
        ]
        if let cookie = reply.cookie { headers.append("Set-Cookie: \(cookie)") }
        let payload = Data((headers.joined(separator: "\r\n") + "\r\n\r\n").utf8) + reply.data
        connections[id]?.send(content: payload, completion: .contentProcessed { [weak self] _ in
            Task { @MainActor in self?.close(id) }
        })
    }

    private struct Pair: Decodable { let code: String }
    private struct Command: Decodable { let action: String; let minutes: Int? }

    private func route(_ request: RemoteRequest) -> Reply {
        guard let address = address, request.headers["host"] == String(address.dropFirst(7)) else {
            return Reply("403 Forbidden")
        }
        let mutation = request.method == "POST"
        if mutation {
            guard request.headers["origin"] == address, request.headers["content-type"] == "application/json" else {
                return Reply("403 Forbidden")
            }
        } else {
            switch request.path {
            case "/": return Reply("200 OK", page, type: "text/html; charset=utf-8")
            case "/remote.js": return Reply("200 OK", script, type: "text/javascript; charset=utf-8")
            case "/remote.css": return Reply("200 OK", css, type: "text/css; charset=utf-8")
            default: break
            }
        }
        let now = Date()
        if mutation, request.path == "/pair" {
            guard let pair = try? JSONDecoder().decode(Pair.self, from: request.body), pair.code.utf8.count == 6,
                  pair.code.utf8.allSatisfy({ (48...57).contains($0) }) else { return Reply("400 Bad Request") }
            guard let session = access.pair(pair.code, now: now) else { return Reply("403 Forbidden") }
            code = nil
            return Reply("204 No Content", cookie: "rc=\(session.token); Path=/; HttpOnly; SameSite=Strict; Max-Age=43200")
        }
        let token = request.headers["cookie"]?.split(separator: ";")
            .map { $0.trimmingCharacters(in: .whitespaces) }.first { $0.hasPrefix("rc=") }.map { String($0.dropFirst(3)) }
        guard let session = access.authorize(token: token, csrf: request.headers["x-csrf-token"], mutation: mutation, now: now) else {
            return Reply("401 Unauthorized")
        }
        do {
            switch (request.method, request.path) {
            case ("GET", "/state"):
                guard let data = read?(), let state = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    return Reply("503 Service Unavailable")
                }
                var response = state
                response["csrf"] = session.csrf
                return Reply("200 OK", try JSONSerialization.data(withJSONObject: response))
            case ("POST", "/settings"):
                guard let write = write else { return Reply("503 Service Unavailable") }
                try write(request.body)
            case ("POST", "/command"):
                guard let command = command else { return Reply("503 Service Unavailable") }
                let request = try JSONDecoder().decode(Command.self, from: request.body)
                try command(request.action, request.minutes)
            default: return Reply("404 Not Found")
            }
            return Reply("204 No Content")
        } catch RemoteSettings.Rejected.stale {
            return Reply("409 Conflict")
        } catch RemoteSettings.Rejected.invalid {
            return Reply("400 Bad Request")
        } catch is DecodingError {
            return Reply("400 Bad Request")
        } catch {
            return Reply("503 Service Unavailable")
        }
    }
}
