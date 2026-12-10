import ClashYuerHelperProtocol
import Darwin
import Foundation
import Network
import XCTest

@testable import ClashYuerKit

extension RunningCoreInfo {
    static func testFixture(tunEnabled: Bool = false) -> Self {
        .init(
            pid: 9999, engineID: "mihomo", installationID: UUID(), subscriptionID: UUID(),
            compiledSHA256: "abc", hotPatchBaseSHA256: "abc", version: "v1.19.34",
            endpoint: .init(host: "127.0.0.1", port: 9090, secret: ""),
            listeners: .init(), tunEnabled: tunEnabled, tunDeviceName: tunEnabled ? "utun1989" : nil,
            autoDNSAllowed: tunEnabled, tunDNSServers: tunEnabled ? ["198.18.0.2"] : [],
            observedConfig: .init(
                mode: .rule, tunEnabled: tunEnabled, allowLAN: false, ipv6: false,
                logLevel: .info, mixedPort: 7890, httpPort: 0, socksPort: 0))
    }
}

extension XCTestCase {
    // Unlike XCTest's autoclosure, an evaluated argument can contain an async call.
    func expectEqual<T: Equatable>(
        _ actual: T, _ expected: T, file: StaticString = #filePath, line: UInt = #line
    ) {
        XCTAssertEqual(actual, expected, file: file, line: line)
    }

    func startTestCore(in storage: ClashYuerKit.AppStorage) throws -> (Process, String, XCTestExpectation) {
        try storage.ensureDirectories()
        let binary = storage.coreBinaryURL(engineID: "mihomo", id: UUID())
        try FileManager.default.copyItem(at: URL(fileURLWithPath: "/bin/sleep"), to: binary)
        let child = Process()
        child.executableURL = binary
        child.arguments = ["60"]
        let exited = expectation(description: "Registered child exited")
        child.terminationHandler = { _ in exited.fulfill() }
        try child.run()
        addTeardownBlock { if child.isRunning { child.terminate() } }
        return (child, binary.path, exited)
    }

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

    func makeTempStorage(writes: DispatchQueue? = nil) -> ClashYuerKit.AppStorage {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("clashyuer-\(type(of: self))-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return ClashYuerKit.AppStorage(rootURL: dir, saveQueueTarget: writes)
    }
}

@MainActor
func drainMainRunLoop(iterations: Int = 6, sliceSeconds: TimeInterval = 0.015) {
    for _ in 0..<iterations {
        autoreleasepool { RunLoop.main.run(until: Date(timeIntervalSinceNow: sliceSeconds)) }
    }
}

@MainActor
func waitUntil(_ ready: @autoclosure () -> Bool, attempts: Int, intervalMS: Int) async throws {
    for _ in 0..<attempts {
        if ready() { return }
        try await Task.sleep(for: .milliseconds(intervalMS))
    }
}

@MainActor
func assertEventually(
    _ ready: @autoclosure () -> Bool, attempts: Int = 100, intervalMS: Int = 10,
    file: StaticString = #filePath, line: UInt = #line
) async throws {
    defer { XCTAssertTrue(ready(), file: file, line: line) }
    try await waitUntil(ready(), attempts: attempts, intervalMS: intervalMS)
}

@MainActor
func assertCoreActivation(
    _ state: AppState, _ ready: @autoclosure () -> Bool, attempts: Int = 500,
    file: StaticString = #filePath, line: UInt = #line
) async throws {
    try await assertEventually(
        state.coreOps.activationTask == nil && ready(), attempts: attempts, file: file, line: line)
}

@MainActor
func holdMockRequest<T: Sendable>(
    _ name: String, in storage: AppStorage, _ operation: @escaping @MainActor () async throws -> T
) async throws -> (Task<T, Error>, URL) {
    let waiting = storage.runtimeDir.appendingPathComponent(name + ".waiting")
    try Data().write(to: storage.runtimeDir.appendingPathComponent(name + ".gate"))
    let task = Task { try await operation() }
    try await waitUntil(FileManager.default.fileExists(atPath: waiting.path), attempts: 500, intervalMS: 10)
    guard FileManager.default.fileExists(atPath: waiting.path) else {
        throw AppError.network("Missing mock request: " + name)
    }
    return (task, waiting)
}

@MainActor
func quitDuringCommit(
    _ state: AppState, writes: DispatchQueue, operation: @escaping @MainActor () async throws -> String?
) async throws -> String? {
    let generation = state.storage.confirmedSaveGenerationForTesting
    writes.suspend()
    let commit = Task { try await operation() }
    try? await waitUntil(
        state.storage.confirmedSaveGenerationForTesting > generation, attempts: 500, intervalMS: 10)
    _ = state.prepareShutdown()
    let quit = Task { await state.persistFinalState() }
    try? await waitUntil(
        state.coreOps.settingsGate.hasWaitersForTesting
            || state.storage.confirmedSaveGenerationForTesting > generation + 1, attempts: 500, intervalMS: 10
    )
    XCTAssertTrue(state.coreOps.settingsGate.hasWaitersForTesting)
    writes.resume()
    let result = try await commit.value
    await quit.value
    return result
}

actor GatedProxyPreferences: SystemProxyPreferences {
    private var commitBeforeReply: Bool?
    private var heldSet: CheckedContinuation<Bool, Never>?
    private var failClear = false
    private(set) var appliedFields: HelperProxyFields?

    func holdNextSet(commitBeforeReply: Bool = false) { self.commitBeforeReply = commitBeforeReply }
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
        if let commitBeforeReply {
            self.commitBeforeReply = nil
            if commitBeforeReply { appliedFields = fields }
            let failed = await withCheckedContinuation { heldSet = $0 }
            if failed { throw AppError.helper("Proxy write failed") }
        }
        appliedFields = fields
    }

    func clearSystemProxy(timeoutSeconds: Double) throws {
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
        var warmupProxyListeners: Bool = false
        var scopedConnectionsMode: Bool = false
    }

    /// The Helper checks the registered process's real executable path.
    static func writeNativeLauncher(script: URL, to url: URL) async throws {
        let sourceURL = url.appendingPathExtension("c")
        let source = """
            #include <errno.h>
            #include <signal.h>
            #include <sys/wait.h>
            #include <unistd.h>

            static volatile sig_atomic_t worker;

            static void forward(int signal_number) {
                if (worker > 0) kill(worker, signal_number);
            }

            int main(int argc, char **argv) {
                char *arguments[argc + 2];
                arguments[0] = "/usr/bin/python3";
                arguments[1] = \(String(reflecting: script.path));
                for (int index = 1; index <= argc; ++index) arguments[index + 1] = argv[index];

                signal(SIGTERM, forward);
                signal(SIGINT, forward);
                worker = fork();
                if (worker == 0) {
                    execv(arguments[0], arguments);
                    _exit(127);
                }
                if (worker < 0) return 127;

                int status;
                while (waitpid(worker, &status, 0) < 0) {
                    if (errno != EINTR) return 127;
                }
                return WIFEXITED(status) ? WEXITSTATUS(status) : 128 + WTERMSIG(status);
            }
            """
        try source.write(to: sourceURL, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: sourceURL) }
        let compiled = try await SubprocessRunner.run(
            executable: URL(fileURLWithPath: "/usr/bin/clang"),
            arguments: [sourceURL.path, "-o", url.path])
        guard compiled.exitCode == 0 else {
            throw AppError.coreProcessFailed(String(decoding: compiled.stderr, as: UTF8.self))
        }
    }

    static func write(to url: URL, options: Options = .init()) throws {
        let validateLogLiteral = options.validateLogURL.map { String(reflecting: $0.path) } ?? "None"
        let script = """
            #!/usr/bin/python3
            import base64, hashlib, json, os, re, signal, struct, sys, threading, time
            from http.server import ThreadingHTTPServer, BaseHTTPRequestHandler
            from socketserver import TCPServer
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

            cfg_path = sys.argv[sys.argv.index("-f") + 1] if "-f" in sys.argv[1:-1] else None

            def load_text(p):
                return open(p, "r", encoding="utf-8").read() if p and os.path.exists(p) else ""

            def wait_for_gate(name):
                base = os.path.join(os.path.dirname(cfg_path), name)
                try: os.rename(base + ".gate", base + ".waiting")
                except FileNotFoundError: return
                deadline = time.monotonic() + 8
                while os.path.exists(base + ".waiting") and time.monotonic() < deadline: time.sleep(0.01)

            text = load_text(cfg_path)

            if "-t" in sys.argv:
                if VALIDATE_LOG:
                    with open(VALIDATE_LOG, "a", encoding="utf-8") as f:
                        f.write("1\\n")
                if FAIL_VALIDATE or "invalid-trigger" in text:
                    sys.exit("FATA[0000] configuration validation failed: invalid-trigger is forbidden")
                if FAIL_TUN_CONFLICT and re.search(r'(?ms)^tun:\\s*\\n(?:  .*\\n)*?  enable:\\s*true', text):
                    sys.exit("FATA[0000] configure tun interface: route ip+net: already present")
                print("configuration test is successful")
                sys.exit(0)

            signal.signal(signal.SIGTERM, lambda *_: os._exit(0))
            gate = os.path.join(os.path.dirname(cfg_path), "refresh-edit.gate")
            if "hold-refresh-edit" in text and os.path.exists(gate):
                with open(gate, "w") as f: f.write("ready")
                deadline = time.monotonic() + 8
                while os.path.exists(gate) and time.monotonic() < deadline: time.sleep(0.01)
            if "crash-on-start" in text or \(options.failOnStart ? "True" : "False"):
                stream = sys.stderr if "crash-on-start" in text else sys.stdout
                print("FATA[0000] Start Mixed server error: listen tcp 127.0.0.1:7890: bind: address already in use", file=stream)
                sys.exit(1)
            if "runtime-fail-trigger" in text:
                sys.exit("FATA[0000] runtime bind failed")
            if "slow-reload-trigger" in text:
                time.sleep(0.35)

            def extract(txt, pattern, default):
                m = re.search(pattern, txt, re.M)
                return m.group(1).strip().strip('"').strip("'") if m else default

            def parse_nodes(txt):
                nodes = []
                in_proxies = False
                for line in txt.splitlines():
                    if re.match(r'^[^\\s#-][^:]*:', line):
                        in_proxies = line.strip() == "proxies:"
                    elif in_proxies:
                        name = re.search(r'\\{\\s*name:\\s*([^,}\\n]+)', line) or re.match(r'^\\s*(?:-\\s*)?name:\\s*(.+?)\\s*$', line)
                        if name: nodes.append(name.group(1).strip().strip('"').strip("'"))
                return nodes or ["HK-01", "JP-02"]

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
                    "port": int(extract(text, r'^port:\\s*(\\d+)', '0')),
                    "socks-port": int(extract(text, r'^socks-port:\\s*(\\d+)', '0')),
                    "tun": {"enable": False},
                    "nodes": nodes,
                    "selected": nodes[0],
                }

            lock = threading.Lock()
            pending_listeners = \(options.warmupProxyListeners ? #"["mixed-port", "port", "socks-port"]"# : "[]")
            state = {
                **runtime_config(text),
                "hk_delay": None if WARMUP_ZERO_MEM else 35,
                "mem_connects": 0,
                "delay_in_flight": 0,
                "fail_next_reload": False,
            }

            def new_stats():
                return {"proxyDelayCalls": [], "delayCount": 0, "peakDelayInFlight": 0, "groupDelayCount": 0,
                        "reloadCount": 0, "lastReloadForce": "", "deleteAllCount": 0, "deletedIDs": []}

            stats = new_stats()

            def connections(stream=False):
                with lock:
                    selected = state["selected"]
                if SCOPED_CONNS and not stream:
                    rows = [{"id": "conn-proxy-1", "chains": [selected, "Proxy"]},
                            {"id": "conn-proxy-2", "chains": [selected, "Auto", "Proxy"]},
                            {"id": "conn-direct", "chains": ["DIRECT"]},
                            {"id": "conn-extra", "chains": [selected, "ProxyExtra"]}]
                else:
                    metadata = {"network": "tcp", "type": "HTTP", "host": "api.github.com",
                                "destinationPort": "443", "process": "curl"}
                    if stream:
                        metadata.update(sourceIP="127.0.0.1", sourcePort="50000", destinationIP="140.82.121.6")
                    rows = [{"id": "conn-1", "metadata": metadata, "upload": 100, "download": 500,
                             "start": "2026-11-25T13:00:00Z", "chains": [selected, "Proxy"],
                             "rule": "DOMAIN-SUFFIX" if stream else "MATCH", "rulePayload": "github.com" if stream else ""}]
                return {"downloadTotal": 9000, "uploadTotal": 1000, "connections": rows * (2 if stream else 1)}

            def ws_send(sock, payload):
                data = payload.encode("utf-8")
                size = len(data)
                if size < 126:
                    header = bytes((0x81, size))
                elif size < 65536:
                    header = struct.pack("!BBH", 0x81, 126, size)
                else:
                    header = struct.pack("!BBQ", 0x81, 127, size)
                sock.sendall(header + data)

            class Server(ThreadingHTTPServer):
                def server_bind(self):
                    TCPServer.server_bind(self)
                    self.server_name, self.server_port = self.server_address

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
                            elif path == "/memory":
                                if WARMUP_ZERO_MEM:
                                    target = 88290304 if conn_idx == 1 else 89128960
                                    val = 0 if idx == 0 else target
                                else:
                                    val = 16777216
                                payload = {"inuse": val, "oslimit": 0}
                            elif path == "/connections":
                                payload = connections(stream=True)
                            elif path == "/logs":
                                lvl = qs.get("level", ["info"])[0]
                                payload = {"type": lvl, "payload": f"{lvl}-stream-ok"}
                            ws_send(self.connection, json.dumps(payload))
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
                        wait_for_gate("configs")
                        with lock:
                            snap = {k: state[k] for k in ("mode", "log-level", "allow-lan", "ipv6", "mixed-port", "port", "socks-port", "tun")}
                            if pending_listeners: snap[pending_listeners.pop(0)] = 0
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
                        if os.path.exists(os.path.join(os.path.dirname(cfg_path), "reject-selection")):
                            pmap["Alternate"] = dict(pmap["Proxy"], name="Alternate", now=state.get("alternate", nodes[0]))
                        placeholder = load_text(os.path.join(os.path.dirname(cfg_path), "placeholder"))
                        if placeholder == "error": return self.send_json(503, {})
                        if placeholder == "empty": return self.send_json(200, {"proxies": {}})
                        if placeholder:
                            pmap["Proxy"].update(now="DIRECT", all=[] if placeholder == "nodes" else [placeholder])
                        for n in nodes:
                            entry = {"name": n, "type": "Shadowsocks", "alive": True}
                            d = hk_d if n == "HK-01" else (42 if n == "JP-02" else 38)
                            if d is not None:
                                entry["history"] = [{"time": "2026-11-25T13:00:00Z", "delay": d}]
                            pmap[n] = entry
                        wait_for_gate("proxies")
                        self.send_json(200, {"proxies": pmap})
                    elif p.startswith("/proxies/") and p.endswith("/delay"):
                        wait_for_gate("delay")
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
                        wait_for_gate("rules")
                        self.send_json(200, {"rules": [
                            {"type": "DOMAIN-SUFFIX", "payload": "google.com", "proxy": "Proxy"},
                            {"type": "MATCH", "payload": "", "proxy": "DIRECT"},
                        ]})
                    elif p == "/providers/proxies":
                        self.send_json(200, {"providers": {"airport": {"name": "airport", "vehicleType": "HTTP", "proxies": [{}, {}]}}})
                    elif p == "/providers/rules":
                        self.send_json(200, {"providers": {"direct-rules": {"name": "direct-rules", "vehicleType": "HTTP", "ruleCount": 12}}})
                    elif p == "/connections":
                        self.send_json(200, connections())
                    elif p in ("/test-stats", "/test-delay-stats", "/test-hr-stats"):
                        with lock:
                            snap = {k: v.copy() if isinstance(v, list) else v for k, v in stats.items()}
                        self.send_json(200, snap)
                    else:
                        self.send_json(404, {"message": "not found"})

                def handle_mutation(self):
                    if not self.check_auth(): return
                    parsed = urlparse(self.path)
                    p = parsed.path
                    body = {} if self.command == "DELETE" else self.read_json()
                    if self.command == "PATCH":
                        if p == "/configs" and REJECT_DIRECT_PATCH and body.get("mode") == "direct":
                            return self.send_json(500, {"message": "simulated patch error"})
                        with lock:
                            state.update(body)
                    elif self.command == "PUT" and p == "/configs":
                        with lock:
                            fail = state["fail_next_reload"]
                            state["fail_next_reload"] = False
                        if fail:
                            return self.send_json(500, {"message": "simulated hot reload failure"})
                        config = runtime_config(load_text(body.get("path", cfg_path)))
                        with lock:
                            stats["reloadCount"] += 1
                            stats["lastReloadForce"] = parse_qs(parsed.query).get("force", [""])[0]
                            state.update(config)
                    elif self.command == "PUT" and p.startswith("/proxies/") and "name" in body:
                        wait_for_gate("selection")
                        if p.endswith("/Proxy") and os.path.exists(os.path.join(os.path.dirname(cfg_path), "reject-selection")):
                            return self.send_json(503, {"message": "selection unavailable"})
                        with lock:
                            state["alternate" if p.endswith("/Alternate") else "selected"] = body["name"]
                    elif self.command == "DELETE":
                        with lock:
                            if p == "/connections":
                                stats["deleteAllCount"] += 1
                            elif p.startswith("/connections/"):
                                stats["deletedIDs"].append(unquote(p[len("/connections/"):]))
                    elif self.command == "POST" and p in ("/test-hr-control", "/test-set-hk-delay"):
                        with lock:
                            if p == "/test-set-hk-delay":
                                state["hk_delay"] = 48
                            else:
                                if body.get("reset"):
                                    stats.update(new_stats())
                                if "failNextReload" in body:
                                    state["fail_next_reload"] = bool(body["failNextReload"])
                        return self.send_json(200, {"ok": True})
                    self.send_response(204)
                    self.send_header("Content-Length", "0")
                    self.end_headers()

                do_PATCH = do_PUT = do_DELETE = do_POST = handle_mutation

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
        var status = 200
        var headers: [String: String] = [:]
        let body: Data
        var includeContentLength = true
        var delayMs = 0
    }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "com.clashyuer.tests.http")
    private let lock = NSLock()
    private var routes: [String: @Sendable ([String: String]) -> RouteResponse] = [:]
    private var counts: [String: Int] = [:]
    private(set) var port: UInt16 = 0

    private init(listener: NWListener) {
        self.listener = listener
    }

    static func start() async throws -> TestLoopbackHTTPServer {
        let listener = try NWListener(using: .tcp)
        let server = TestLoopbackHTTPServer(listener: listener)
        listener.newConnectionHandler = { [weak server] conn in server?.handle(conn) }

        server.port = try await withAsyncTimeoutAndCancellation(
            timeoutSeconds: 5, timeoutError: { AppError.network("Test listener timed out") },
            onTimeout: { listener.cancel() }, onCancel: { listener.cancel() }
        ) { finish in
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if let port = listener.port { _ = finish(.success(port.rawValue)) }
                case .failed(let error): _ = finish(.failure(error))
                case .cancelled: _ = finish(.failure(CancellationError()))
                default: break
                }
            }
            listener.start(queue: DispatchQueue(label: "com.clashyuer.tests.http.listener"))
        }
        listener.stateUpdateHandler = nil
        return server
    }

    func url(for path: String) -> URL {
        URL(string: "http://127.0.0.1:\(port)\(path)")!
    }

    func setRoute(
        _ path: String,
        status: Int = 200,
        body: Data,
        headers: [String: String] = [:],
        delayMs: Int = 0
    ) {
        let response = RouteResponse(status: status, headers: headers, body: body, delayMs: delayMs)
        setDynamicRoute(path) { _ in response }
    }

    func setDynamicRoute(
        _ path: String,
        handler: @escaping @Sendable ([String: String]) -> RouteResponse
    ) {
        lock.withLock { routes[path] = handler }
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
            let handler = self.lock.withLock {
                self.counts[path, default: 0] += 1
                return self.routes[path]
            }
            let resp = handler?(reqHeaders) ?? RouteResponse(status: 404, body: Data("not found".utf8))
            let sendBlock: @Sendable () -> Void = {
                var head = "HTTP/1.1 \(resp.status) \(resp.status == 200 ? "OK" : "Error")\r\n"
                if resp.includeContentLength { head += "Content-Length: \(resp.body.count)\r\n" }
                head += "Connection: close\r\n"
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
    func installMockCoreOnFreePorts(
        options: MockMihomoBinary.Options = .init(), useNativeLauncher: Bool = false
    ) async throws {
        try storage.ensureDirectories()
        let script = storage.rootURL.appendingPathComponent("mock-mihomo")
        try MockMihomoBinary.write(to: script, options: options)
        let binary: URL
        if useNativeLauncher {
            binary = storage.rootURL.appendingPathComponent("mock-mihomo-launcher")
            try await MockMihomoBinary.writeNativeLauncher(script: script, to: binary)
        } else {
            binary = script
        }
        settings.controller.port = try TestNet.freeLoopbackPort()
        settings.proxy.listeners.mixed = .init(number: try TestNet.freeLoopbackPort(), enabled: true)
        try await installTestCoreBinary(url: binary)
    }

    func installTestRelease(_ binary: URL, version: String, server: TestLoopbackHTTPServer) async throws
        -> String?
    {
        let data = try TestNet.gzipData(Data(contentsOf: binary))
        let name = "mihomo-\(version).gz"
        server.setRoute("/" + name, body: data)
        let asset = CoreReleaseAsset(
            downloadURL: server.url(for: "/" + name),
            expectedSize: Int64(data.count), expectedSHA256: AppStorage.sha256Hex(data))
        let release = CoreReleaseInfo(version: version, asset: asset)
        return await coreUpgrader.installRelease(release, showErrorToast: false)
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
