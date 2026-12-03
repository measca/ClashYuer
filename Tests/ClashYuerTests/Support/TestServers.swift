import ClashYuerHelperProtocol
import Darwin
import Foundation
import Network
import XCTest

@testable import ClashYuerKit

extension XCTestCase {
    func ageFixture() throws -> (ciphertext: Data, identity: String, yaml: String, sha: String) {
        let dir = try XCTUnwrap(Bundle.module.url(forResource: "Fixtures/AgeRoundTrip", withExtension: nil))
        func read(_ name: String) throws -> String {
            try String(contentsOf: dir.appendingPathComponent(name), encoding: .utf8)
        }
        return try (
            Data(contentsOf: dir.appendingPathComponent("ciphertext.age")), read("identity.txt"),
            read("expected.yaml"), read("expected-sha256.txt").trimmingCharacters(in: .whitespacesAndNewlines)
        )
    }

    func makeTempStorage() -> ClashYuerKit.AppStorage {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("clashyuer-\(type(of: self))-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return ClashYuerKit.AppStorage(rootURL: dir)
    }
}

@MainActor
func waitUntil(_ ready: @autoclosure () -> Bool, attempts: Int, intervalMS: Int) async throws {
    for _ in 0..<attempts {
        if ready() { return }
        try await Task.sleep(for: .milliseconds(intervalMS))
    }
}

actor GatedProxyPreferences: SystemProxyPreferences {
    private var hold = false
    private var heldSet: CheckedContinuation<Bool, Never>?
    private var failClear = false
    private(set) var appliedFields: HelperProxyFields?

    func holdNextSet() { hold = true }
    func waitForHeldSet() async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while heldSet == nil {
            guard ContinuousClock.now < deadline else { throw AppError.network("Proxy write did not start") }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    func releaseSet(failing: Bool = false, failNextClear: Bool = false) {
        failClear = failNextClear
        heldSet?.resume(returning: failing)
        heldSet = nil
    }

    func setSystemProxy(_ fields: HelperProxyFields) async throws {
        if hold {
            hold = false
            let failed = await withCheckedContinuation { heldSet = $0 }
            if failed { throw AppError.helper("Proxy write failed") }
        }
        appliedFields = fields
    }

    func clearSystemProxy(force: Bool, timeoutSeconds: Double) throws {
        if failClear {
            failClear = false
            throw AppError.helper("Proxy restoration failed")
        }
        appliedFields = nil
    }

    func cleanupShutdown(
        corePID: Int32?, tunSessionID: UUID?, clearProxy: Bool, clearDNS: Bool, timeoutSeconds: Double
    ) {
        if clearProxy { appliedFields = nil }
    }
}

enum TestNet {
    static func freeLoopbackPort() throws -> Int {
        let listener = try openStalledLoopbackListener()
        Darwin.close(listener.fd)
        return listener.port
    }

    /// Opens a loopback listening socket that accepts TCP connections without replying (simulating a stalled WS handshake).
    static func openStalledLoopbackListener() throws -> (fd: Int32, port: Int) {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw AppError.network("socket() failed") }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard rc == 0, Darwin.listen(fd, 8) == 0 else {
            Darwin.close(fd)
            throw AppError.network("bind/listen failed")
        }
        var bound = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &len)
            }
        }
        return (fd, Int(UInt16(bigEndian: bound.sin_port)))
    }

    static func gzipData(_ raw: Data) throws -> Data {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/gzip")
        process.arguments = ["-c"]
        let inPipe = Pipe()
        let outPipe = Pipe()
        process.standardInput = inPipe
        process.standardOutput = outPipe
        try process.run()
        DispatchQueue.global().async {
            try? inPipe.fileHandleForWriting.write(contentsOf: raw)
            try? inPipe.fileHandleForWriting.close()
        }
        let out = outPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw AppError.coreProcessFailed("gzip failed")
        }
        return out
    }
}

enum MockMihomoBinary {
    static func subscription(nodes: [String], rules: [String] = ["MATCH,Proxy"]) -> String {
        let entries = nodes.enumerated().map { index, name in
            "  - { name: \(name), type: http, server: 127.0.0.1, port: \(index + 1) }"
        }
        return
            (["mode: rule", "proxies:"] + entries + [
                "proxy-groups:",
                "  - { name: Proxy, type: select, proxies: [\(nodes.joined(separator: ", "))] }",
                "rules:",
            ] + rules.map { "  - " + $0 }).joined(separator: "\n")
    }

    struct Options: Sendable {
        var version: String = "v1.19.34-test"
        var failValidateAlways: Bool = false
        var failOnStart: Bool = false
        var failTunValidateWithConflict: Bool = false
        var validateLogURL: URL? = nil
        var rejectDirectModePatch: Bool = false
        var warmupZeroMemoryFrame: Bool = false
        var scopedConnectionsMode: Bool = false
    }

    static func write(to url: URL, options: Options = .init()) throws {
        let validateLogLiteral = options.validateLogURL.map { String(reflecting: $0.path) } ?? "None"
        let script = """
            #!/usr/bin/python3
            import base64, hashlib, json, os, re, signal, sys, threading, time
            from http.server import HTTPServer, BaseHTTPRequestHandler
            from socketserver import ThreadingMixIn
            from urllib.parse import urlparse, parse_qs, unquote

            VERSION = \(String(reflecting: options.version))
            FAIL_VALIDATE = \(options.failValidateAlways ? "True" : "False")
            FAIL_TUN_CONFLICT = \(options.failTunValidateWithConflict ? "True" : "False")
            VALIDATE_LOG = \(validateLogLiteral)
            REJECT_DIRECT_PATCH = \(options.rejectDirectModePatch ? "True" : "False")
            WARMUP_ZERO_MEM = \(options.warmupZeroMemoryFrame ? "True" : "False")
            SCOPED_CONNS = \(options.scopedConnectionsMode ? "True" : "False")

            if "-v" in sys.argv:
                print(f"Mihomo Meta {VERSION} darwin arm64")
                sys.exit(0)

            cfg_path = None
            for i, a in enumerate(sys.argv):
                if a == "-f" and i + 1 < len(sys.argv):
                    cfg_path = sys.argv[i + 1]

            def load_text(p):
                return open(p, "r", encoding="utf-8").read() if p and os.path.exists(p) else ""

            text = load_text(cfg_path)

            if "-t" in sys.argv:
                if VALIDATE_LOG:
                    with open(VALIDATE_LOG, "a", encoding="utf-8") as f:
                        f.write("1\\n")
                if FAIL_VALIDATE or "invalid-trigger" in text:
                    sys.stderr.write("FATA[0000] configuration validation failed: invalid-trigger is forbidden\\n")
                    sys.exit(1)
                if FAIL_TUN_CONFLICT and re.search(r'(?ms)^tun:\\s*\\n(?:  .*\\n)*?  enable:\\s*true', text):
                    sys.stderr.write("FATA[0000] configure tun interface: route ip+net: already present\\n")
                    sys.exit(1)
                print("configuration test is successful")
                sys.exit(0)

            signal.signal(signal.SIGTERM, lambda *_: os._exit(0))
            gate = os.path.join(os.path.dirname(cfg_path), "refresh-edit.gate")
            if "hold-refresh-edit" in text and os.path.exists(gate):
                with open(gate, "w") as f: f.write("ready")
                deadline = time.monotonic() + 8
                while os.path.exists(gate) and time.monotonic() < deadline: time.sleep(0.01)
            if "crash-on-start" in text or \(options.failOnStart ? "True" : "False"):
                sys.stderr.write("FATA[0000] Start Mixed server error: listen tcp 127.0.0.1:7890: bind: address already in use\\n")
                sys.stderr.flush()
                sys.exit(1)
            if "runtime-fail-trigger" in text:
                sys.stderr.write("FATA[0000] runtime bind failed\\n")
                sys.exit(1)
            if "slow-reload-trigger" in text:
                time.sleep(0.35)

            def extract(txt, pattern, default):
                m = re.search(pattern, txt, re.M)
                return m.group(1).strip().strip('"').strip("'") if m else default

            def parse_nodes(txt):
                nodes = []
                in_proxies = False
                for line in txt.splitlines():
                    if re.match(r'^proxies:\\s*$', line):
                        in_proxies = True
                        continue
                    if in_proxies and re.match(r'^[^\\s#-][^:]*:', line):
                        in_proxies = False
                        continue
                    if in_proxies:
                        m_flow = re.search(r'\\{\\s*name:\\s*([^,}\\n]+)', line)
                        m_block = re.match(r'^\\s*(?:-\\s*)?name:\\s*(.+?)\\s*$', line)
                        raw = m_flow.group(1) if m_flow else (m_block.group(1) if m_block else None)
                        if raw:
                            nodes.append(raw.strip().strip('"').strip("'"))
                return nodes if nodes else ["HK-01", "JP-02"]

            ec = extract(text, r'^external-controller:\\s*(.+)$', '127.0.0.1:9090')
            port = int(ec.split(':')[-1])
            secret = extract(text, r'^secret:\\s*(.+)$', '')

            def runtime_config(text):
                nodes = parse_nodes(text)
                return {
                    "mode": extract(text, r'^mode:\\s*(.+)$', 'rule'),
                    "log-level": extract(text, r'^log-level:\\s*(.+)$', 'info'),
                    "allow-lan": extract(text, r'^allow-lan:\\s*(.+)$', 'false') == 'true',
                    "ipv6": extract(text, r'^ipv6:\\s*(.+)$', 'false') == 'true',
                    "mixed-port": int(extract(text, r'^mixed-port:\\s*(\\d+)', '7890')),
                    "port": 0,
                    "socks-port": 0,
                    "tun": {"enable": False},
                    "nodes": nodes,
                    "selected": nodes[0],
                }

            lock = threading.Lock()
            state = {
                **runtime_config(text),
                "hk_delay": None if WARMUP_ZERO_MEM else 35,
                "mem_connects": 0,
                "delay_in_flight": 0,
                "fail_next_reload": False,
            }

            def new_stats():
                return {"proxyDelayCalls": [], "delayCount": 0, "peakDelayInFlight": 0,
                        "reloadCount": 0, "lastReloadForce": "", "deleteAllCount": 0, "deletedIDs": []}

            stats = new_stats()
            stats["groupDelayCount"] = 0

            def ws_send(sock, payload):
                data = payload.encode("utf-8")
                hdr = bytearray([0x81])
                n = len(data)
                if n < 126:
                    hdr.append(n)
                elif n < 65536:
                    hdr.append(126)
                    hdr.extend(n.to_bytes(2, "big"))
                else:
                    hdr.append(127)
                    hdr.extend(n.to_bytes(8, "big"))
                sock.sendall(bytes(hdr) + data)

            class Server(ThreadingMixIn, HTTPServer):
                daemon_threads = True
                allow_reuse_address = True
                def server_bind(self):
                    super(HTTPServer, self).server_bind()
                    self.server_name = "127.0.0.1"
                    self.server_port = self.server_address[1]

            class Handler(BaseHTTPRequestHandler):
                protocol_version = "HTTP/1.1"
                def log_message(self, *args): pass

                def check_auth(self):
                    if secret and self.headers.get("Authorization") != f"Bearer {secret}":
                        self.send_json(401, {"message": "unauthorized"})
                        return False
                    return True

                def send_json(self, code, obj):
                    body = json.dumps(obj).encode("utf-8")
                    self.send_response(code)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("Content-Length", str(len(body)))
                    self.end_headers()
                    self.wfile.write(body)

                def read_json(self):
                    n = int(self.headers.get("Content-Length", "0"))
                    return json.loads(self.rfile.read(n).decode("utf-8") or "{}") if n > 0 else {}

                def handle_ws(self, path, qs):
                    key = self.headers.get("Sec-WebSocket-Key", "")
                    acc = base64.b64encode(hashlib.sha1((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").encode()).digest()).decode()
                    self.connection.sendall(f"HTTP/1.1 101 Switching Protocols\\r\\nUpgrade: websocket\\r\\nConnection: Upgrade\\r\\nSec-WebSocket-Accept: {acc}\\r\\n\\r\\n".encode())
                    try:
                        conn_idx = 0
                        if path == "/memory" and WARMUP_ZERO_MEM:
                            with lock:
                                state["mem_connects"] += 1
                                conn_idx = state["mem_connects"]
                        for idx in range(60):
                            if path == "/traffic":
                                payload = {"up": 0, "down": 0} if WARMUP_ZERO_MEM else {"up": 1234, "down": 5678}
                                ws_send(self.connection, json.dumps(payload))
                            elif path == "/memory":
                                if WARMUP_ZERO_MEM:
                                    target = 88290304 if conn_idx == 1 else 89128960
                                    val = 0 if idx == 0 else target
                                else:
                                    val = 16777216
                                ws_send(self.connection, json.dumps({"inuse": val, "oslimit": 0}))
                            elif path == "/connections":
                                with lock:
                                    sel = state["selected"]
                                ws_send(self.connection, json.dumps({
                                    "downloadTotal": 9000, "uploadTotal": 1000,
                                    "connections": [{
                                        "id": "conn-1",
                                        "metadata": {"network": "tcp", "type": "HTTP", "sourceIP": "127.0.0.1", "sourcePort": "50000", "destinationIP": "140.82.121.6", "destinationPort": "443", "host": "api.github.com", "process": "curl"},
                                        "upload": 100, "download": 500, "start": "2026-11-25T13:00:00Z",
                                        "chains": [sel, "Proxy"], "rule": "DOMAIN-SUFFIX", "rulePayload": "github.com"
                                    }]
                                }))
                            elif path == "/logs":
                                lvl = qs.get("level", ["info"])[0]
                                ws_send(self.connection, json.dumps({"type": lvl, "payload": f"{lvl}-stream-ok"}))
                            time.sleep(0.06)
                    except Exception:
                        pass
                    finally:
                        self.close_connection = True

                def do_GET(self):
                    if not self.check_auth(): return
                    parsed = urlparse(self.path)
                    qs = parse_qs(parsed.query)
                    if self.headers.get("Upgrade", "") == "websocket":
                        self.handle_ws(parsed.path, qs)
                        return
                    p = parsed.path
                    if p == "/version":
                        self.send_json(200, {"version": VERSION})
                    elif p == "/configs":
                        with lock:
                            snap = {k: state[k] for k in ("mode", "log-level", "allow-lan", "ipv6", "mixed-port", "port", "socks-port", "tun")}
                        self.send_json(200, snap)
                    elif p == "/proxies":
                        with lock:
                            nodes = list(state["nodes"])
                            sel = state["selected"] if state["selected"] in nodes else nodes[0]
                            hk_d = state["hk_delay"]
                        pmap = {
                            "GLOBAL": {"name": "GLOBAL", "type": "Selector", "now": "Proxy", "all": ["Proxy"]},
                            "Proxy": {"name": "Proxy", "type": "Selector", "now": sel, "all": nodes},
                        }
                        for n in nodes:
                            entry = {"name": n, "type": "Shadowsocks", "alive": True}
                            d = hk_d if n == "HK-01" else (42 if n == "JP-02" else 38)
                            if d is not None:
                                entry["history"] = [{"time": "2026-11-25T13:00:00Z", "delay": d}]
                            pmap[n] = entry
                        self.send_json(200, {"proxies": pmap})
                    elif p.startswith("/proxies/") and p.endswith("/delay"):
                        url_arg = qs.get("url", [""])[0]
                        with lock:
                            stats["proxyDelayCalls"].append({"path": p, "url": url_arg, "timeout": qs.get("timeout", [""])[0]})
                            stats["delayCount"] += 1
                            state["delay_in_flight"] += 1
                            stats["peakDelayInFlight"] = max(stats["peakDelayInFlight"], state["delay_in_flight"])
                        try:
                            m_hold = re.search(r'holdMs=(\\d+)', url_arg)
                            if m_hold:
                                time.sleep(int(m_hold.group(1)) / 1000.0)
                            self.send_json(200, {"delay": 42})
                        finally:
                            with lock:
                                state["delay_in_flight"] -= 1
                    elif p.startswith("/group/") and p.endswith("/delay"):
                        with lock:
                            stats["groupDelayCount"] += 1
                            nodes = list(state["nodes"])
                        self.send_json(200, {n: (42 if n == "JP-02" else 35) for n in nodes})
                    elif p == "/rules":
                        self.send_json(200, {"rules": [
                            {"type": "DOMAIN-SUFFIX", "payload": "google.com", "proxy": "Proxy"},
                            {"type": "MATCH", "payload": "", "proxy": "DIRECT"},
                        ]})
                    elif p == "/providers/proxies":
                        self.send_json(200, {"providers": {"airport": {"name": "airport", "vehicleType": "HTTP", "proxies": [{}, {}]}}})
                    elif p == "/providers/rules":
                        self.send_json(200, {"providers": {"direct-rules": {"name": "direct-rules", "vehicleType": "HTTP", "ruleCount": 12}}})
                    elif p == "/connections":
                        with lock:
                            sel = state["selected"]
                        if SCOPED_CONNS:
                            conns = [
                                {"id": "conn-proxy-1", "chains": [sel, "Proxy"]},
                                {"id": "conn-proxy-2", "chains": [sel, "Auto", "Proxy"]},
                                {"id": "conn-direct", "chains": ["DIRECT"]},
                                {"id": "conn-extra", "chains": [sel, "ProxyExtra"]},
                            ]
                        else:
                            conns = [{
                                "id": "conn-1",
                                "metadata": {"network": "tcp", "type": "HTTP", "host": "api.github.com", "destinationPort": "443", "process": "curl"},
                                "upload": 100, "download": 500, "start": "2026-11-25T13:00:00Z",
                                "chains": [sel, "Proxy"], "rule": "MATCH", "rulePayload": ""
                            }]
                        self.send_json(200, {"downloadTotal": 9000, "uploadTotal": 1000, "connections": conns})
                    elif p in ("/test-stats", "/test-delay-stats", "/test-hr-stats"):
                        with lock:
                            snap = {k: v.copy() if isinstance(v, list) else v for k, v in stats.items()}
                        self.send_json(200, snap)
                    else:
                        self.send_json(404, {"message": "not found"})

                def do_PATCH(self):
                    if not self.check_auth(): return
                    body = self.read_json()
                    if urlparse(self.path).path == "/configs" and REJECT_DIRECT_PATCH and body.get("mode") == "direct":
                        self.send_json(500, {"message": "simulated patch error"})
                        return
                    with lock:
                        for k, v in body.items():
                            state[k] = v
                    self.send_response(204); self.send_header("Content-Length", "0"); self.end_headers()

                def do_PUT(self):
                    if not self.check_auth(): return
                    parsed = urlparse(self.path)
                    qs = parse_qs(parsed.query)
                    body = self.read_json()
                    if parsed.path == "/configs":
                        with lock:
                            fail = state["fail_next_reload"]
                            state["fail_next_reload"] = False
                        if fail:
                            self.send_json(500, {"message": "simulated hot reload failure"})
                            return
                        new_txt = load_text(body.get("path", cfg_path))
                        config = runtime_config(new_txt)
                        with lock:
                            stats["reloadCount"] += 1
                            stats["lastReloadForce"] = qs.get("force", [""])[0]
                            state.update(config)
                        self.send_response(204); self.send_header("Content-Length", "0"); self.end_headers()
                        return
                    if parsed.path.startswith("/proxies/") and "name" in body:
                        with lock:
                            state["selected"] = body["name"]
                    self.send_response(204); self.send_header("Content-Length", "0"); self.end_headers()

                def do_DELETE(self):
                    if not self.check_auth(): return
                    p = urlparse(self.path).path
                    with lock:
                        if p == "/connections":
                            stats["deleteAllCount"] += 1
                        elif p.startswith("/connections/"):
                            stats["deletedIDs"].append(unquote(p[len("/connections/"):]))
                    self.send_response(204); self.send_header("Content-Length", "0"); self.end_headers()

                def do_POST(self):
                    if not self.check_auth(): return
                    p = urlparse(self.path).path
                    body = self.read_json()
                    if p == "/test-hr-control":
                        with lock:
                            if body.get("reset"):
                                stats.update(new_stats())
                            if "failNextReload" in body:
                                state["fail_next_reload"] = bool(body["failNextReload"])
                        self.send_json(200, {"ok": True})
                        return
                    if p == "/test-set-hk-delay":
                        with lock:
                            state["hk_delay"] = 48
                        self.send_json(200, {"ok": True})
                        return
                    self.send_response(204); self.send_header("Content-Length", "0"); self.end_headers()

            Server(("127.0.0.1", port), Handler).serve_forever()
            """
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(script.utf8).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }
}

final class TestLoopbackHTTPServer: @unchecked Sendable {
    struct RouteResponse: Sendable {
        let status: Int
        let headers: [String: String]
        let body: Data
        let delayMs: Int

        init(status: Int = 200, headers: [String: String] = [:], body: Data, delayMs: Int = 0) {
            self.status = status
            self.headers = headers
            self.body = body
            self.delayMs = delayMs
        }
    }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "com.clashyuer.tests.http")
    private let lock = NSLock()
    private var routes: [String: RouteResponse] = [:]
    private var dynamicRoutes: [String: @Sendable ([String: String]) -> RouteResponse] = [:]
    private var counts: [String: Int] = [:]
    private(set) var port: UInt16 = 0

    private init(listener: NWListener) {
        self.listener = listener
    }

    static func start() async throws -> TestLoopbackHTTPServer {
        let listener = try NWListener(using: .tcp)
        let server = TestLoopbackHTTPServer(listener: listener)
        listener.newConnectionHandler = { [weak server] conn in server?.handle(conn) }

        final class Once: @unchecked Sendable {
            private let lock = NSLock()
            private var fired = false
            func take() -> Bool {
                lock.withLock {
                    guard !fired else { return false }
                    fired = true
                    return true
                }
            }
        }
        let bound: UInt16 = try await withCheckedThrowingContinuation { cont in
            let once = Once()
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if let p = listener.port?.rawValue, once.take() { cont.resume(returning: p) }
                case .failed(let err):
                    if once.take() { cont.resume(throwing: err) }
                default: break
                }
            }
            listener.start(queue: DispatchQueue(label: "com.clashyuer.tests.http.listener"))
        }
        server.port = bound
        return server
    }

    func url(for path: String) -> URL {
        URL(string: "http://127.0.0.1:\(port)\(path)")!
    }

    func setRoute(_ path: String, response: RouteResponse) {
        lock.withLock {
            dynamicRoutes.removeValue(forKey: path)
            routes[path] = response
        }
    }

    func setRoute(
        _ path: String,
        status: Int = 200,
        body: Data,
        headers: [String: String] = [:],
        delayMs: Int = 0
    ) {
        setRoute(
            path, response: RouteResponse(status: status, headers: headers, body: body, delayMs: delayMs))
    }

    func setDynamicRoute(
        _ path: String,
        handler: @escaping @Sendable ([String: String]) -> RouteResponse
    ) {
        lock.withLock {
            routes.removeValue(forKey: path)
            dynamicRoutes[path] = handler
        }
    }

    func resetCount(for path: String) {
        lock.withLock { counts[path] = 0 }
    }

    func requestCount(for path: String) -> Int {
        lock.withLock { counts[path] ?? 0 }
    }

    func stop() {
        listener.cancel()
    }

    private func handle(_ conn: NWConnection) {
        conn.start(queue: queue)
        conn.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, _, _ in
            guard let self, let data, let req = String(data: data, encoding: .utf8) else {
                conn.cancel()
                return
            }
            let headerSection = req.components(separatedBy: "\r\n\r\n").first ?? req
            let lines = headerSection.components(separatedBy: "\r\n")
            let parts = (lines.first ?? "").split(separator: " ")
            let path = parts.count >= 2 ? String(parts[1]) : "/"
            var reqHeaders: [String: String] = [:]
            for line in lines.dropFirst() {
                guard let colon = line.firstIndex(of: ":") else { continue }
                let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                reqHeaders[key] = value
            }
            let (dyn, stat) = self.lock.withLock {
                self.counts[path, default: 0] += 1
                return (self.dynamicRoutes[path], self.routes[path])
            }
            let resp =
                dyn?(reqHeaders)
                ?? stat
                ?? RouteResponse(status: 404, headers: [:], body: Data("not found".utf8))
            let sendBlock: @Sendable () -> Void = {
                var head = "HTTP/1.1 \(resp.status) \(resp.status == 200 ? "OK" : "Error")\r\n"
                head += "Content-Length: \(resp.body.count)\r\nConnection: close\r\n"
                for (k, v) in resp.headers { head += "\(k): \(v)\r\n" }
                head += "\r\n"
                var payload = Data(head.utf8)
                payload.append(resp.body)
                conn.send(content: payload, completion: .contentProcessed { _ in conn.cancel() })
            }
            if resp.delayMs > 0 {
                self.queue.asyncAfter(deadline: .now() + .milliseconds(resp.delayMs), execute: sendBlock)
            } else {
                sendBlock()
            }
        }
    }
}

extension AppState {
    func installMockCoreOnFreePorts(options: MockMihomoBinary.Options = .init()) async throws {
        try storage.ensureDirectories()
        let binary = storage.rootURL.appendingPathComponent("mock-mihomo")
        try MockMihomoBinary.write(to: binary, options: options)
        settings.controller.port = try TestNet.freeLoopbackPort()
        settings.proxy.listeners.mixed = .init(number: try TestNet.freeLoopbackPort(), enabled: true)
        try await installTestCoreBinary(url: binary)
    }

    func installTestCoreBinary(url: URL) async throws {
        let engineID = ProductInfo.defaultEngineID
        let id = UUID()
        let dest = storage.coreBinaryURL(engineID: engineID, id: id)
        try storage.ensureDirectories()
        let bytes = try Data(contentsOf: url)
        let sha = AppStorage.sha256Hex(bytes)
        try bytes.write(to: dest, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dest.path)
        let version = try await MihomoDriver().probeVersion(binaryURL: dest)
        let record = CoreInstallation(
            id: id, engineID: engineID, version: version, binaryPath: dest.path, sha256: sha)
        installations.append(record)
        if selectedInstallationID == nil { selectedInstallationID = id }
        saveData()
    }
}
