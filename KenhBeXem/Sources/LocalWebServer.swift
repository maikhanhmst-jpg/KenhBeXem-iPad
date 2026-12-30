import Foundation
import Network

/// Lightweight loopback-only HTTP server on a fixed localhost port so:
/// 1. YouTube IFrame API gets a valid HTTP origin & Referer (avoids Error 153).
/// 2. localStorage and IndexedDB keep the exact same origin across every launch.
final class LocalWebServer {
    static let shared = LocalWebServer()

    private let preferredPorts: [UInt16] = [47260, 47261, 47262, 47263, 47264]
    private let queue = DispatchQueue(label: "com.kenhbexem.localwebserver")
    private var listener: NWListener?
    private var currentPort: UInt16 = 47260
    private var isReady = false
    private var htmlData: Data = Data()
    private var tvHtmlData: Data = Data()
    private var readyCallbacks: [(URL) -> Void] = []

    /// Use `localhost` (not raw IP `127.0.0.1`) so YouTube embeds accept the Referer header and avoid Error 150.
    var baseURL: URL {
        URL(string: "http://localhost:\(currentPort)/")!
    }

    var tvURL: URL {
        URL(string: "http://localhost:\(currentPort)/tv.html")!
    }

    private init() {
        loadBundledHTML()
    }

    private func loadBundledHTML() {
        if let url = Bundle.main.url(forResource: "index", withExtension: "html"),
           let data = try? Data(contentsOf: url) {
            htmlData = data
        } else {
            let fallback = "<!doctype html><html><body style='background:#000;color:#fff;font-family:-apple-system;padding:40px'><h2>Không tìm thấy index.html trong gói ứng dụng.</h2></body></html>"
            htmlData = Data(fallback.utf8)
        }

        if let tvUrl = Bundle.main.url(forResource: "tv", withExtension: "html"),
           let data = try? Data(contentsOf: tvUrl) {
            tvHtmlData = data
        } else {
            let fallback = "<!doctype html><html><body style='background:#000;color:#fff;font-family:-apple-system;padding:40px'><h2>Kênh Bé Xem TV</h2></body></html>"
            tvHtmlData = Data(fallback.utf8)
        }
    }

    func start(completion: @escaping (URL) -> Void) {
        queue.async { [weak self] in
            guard let self = self else { return }
            if self.isReady, self.listener != nil {
                let url = self.baseURL
                DispatchQueue.main.async { completion(url) }
                return
            }
            self.readyCallbacks.append(completion)
            if self.listener == nil {
                self.startListening(portIndex: 0)
            }
        }
    }

    func ensureRunning() {
        queue.async { [weak self] in
            guard let self = self else { return }
            if self.listener == nil || !self.isReady {
                self.listener?.cancel()
                self.listener = nil
                self.isReady = false
                self.startListening(portIndex: 0)
            }
        }
    }

    private func startListening(portIndex: Int) {
        let portValue: UInt16 = portIndex < preferredPorts.count ? preferredPorts[portIndex] : 0
        guard let nwPort = NWEndpoint.Port(rawValue: portValue) else {
            notifyReady(with: baseURL)
            return
        }

        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true

        do {
            let newListener = try NWListener(using: params, on: nwPort)
            self.listener = newListener

            newListener.stateUpdateHandler = { [weak self] state in
                guard let self = self else { return }
                switch state {
                case .ready:
                    if let assigned = newListener.port?.rawValue, assigned > 0 {
                        self.currentPort = assigned
                    }
                    self.isReady = true
                    self.notifyReady(with: self.baseURL)
                case .failed:
                    self.isReady = false
                    newListener.cancel()
                    self.listener = nil
                    if portIndex + 1 < self.preferredPorts.count {
                        self.startListening(portIndex: portIndex + 1)
                    } else {
                        self.notifyReady(with: self.baseURL)
                    }
                case .cancelled:
                    self.isReady = false
                default:
                    break
                }
            }

            newListener.newConnectionHandler = { [weak self] connection in
                self?.handle(connection: connection)
            }

            newListener.start(queue: queue)
        } catch {
            if portIndex + 1 < preferredPorts.count {
                startListening(portIndex: portIndex + 1)
            } else {
                notifyReady(with: baseURL)
            }
        }
    }

    private func notifyReady(with url: URL) {
        let callbacks = readyCallbacks
        readyCallbacks.removeAll()
        DispatchQueue.main.async {
            callbacks.forEach { $0(url) }
        }
    }

    private func isLoopbackConnection(_ connection: NWConnection) -> Bool {
        switch connection.endpoint {
        case .hostPort(let host, _):
            let raw = "\(host)".lowercased()
            return raw.contains("127.0.0.1") || raw == "::1" || raw.contains("localhost") || raw.contains("::ffff:127.0.0.1")
        default:
            return true
        }
    }

    private func handle(connection: NWConnection) {
        guard isLoopbackConnection(connection) else {
            connection.cancel()
            return
        }

        connection.start(queue: queue)
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, _, error in
            guard let self = self else {
                connection.cancel()
                return
            }
            if error != nil {
                connection.cancel()
                return
            }

            let requestText = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            let firstLine = requestText.components(separatedBy: "\r\n").first ?? "GET / HTTP/1.1"
            let parts = firstLine.split(separator: " ")
            let method = parts.count > 0 ? String(parts[0]).uppercased() : "GET"
            let rawPath = parts.count > 1 ? String(parts[1]) : "/"
            let path = rawPath.components(separatedBy: "?").first ?? "/"

            let responseData: Data
            if path == "/favicon.ico" {
                let header = "HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n"
                responseData = Data(header.utf8)
            } else if path == "/" || path == "/index.html" || path == "/tv.html" {
                let body = (path == "/tv.html") ? self.tvHtmlData : self.htmlData
                let header =
                    "HTTP/1.1 200 OK\r\n" +
                    "Content-Type: text/html; charset=utf-8\r\n" +
                    "Content-Length: \(body.count)\r\n" +
                    "Cache-Control: no-store\r\n" +
                    "Referrer-Policy: strict-origin-when-cross-origin\r\n" +
                    "Connection: close\r\n\r\n"
                var buf = Data(header.utf8)
                if method != "HEAD" {
                    buf.append(body)
                }
                responseData = buf
            } else {
                let notFound = Data("Not Found".utf8)
                let header =
                    "HTTP/1.1 404 Not Found\r\n" +
                    "Content-Type: text/plain; charset=utf-8\r\n" +
                    "Content-Length: \(notFound.count)\r\n" +
                    "Connection: close\r\n\r\n"
                var buf = Data(header.utf8)
                buf.append(notFound)
                responseData = buf
            }

            connection.send(content: responseData, completion: .contentProcessed { _ in
                connection.cancel()
            })
        }
    }
}
