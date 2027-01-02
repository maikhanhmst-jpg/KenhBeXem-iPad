import Foundation
import Network

/// Lightweight loopback-only HTTP server on a fixed localhost port so:
/// 1. YouTube IFrame API gets a valid HTTP origin & Referer (`localhost`, avoids Error 150/153).
/// 2. localStorage and IndexedDB keep the exact same origin across every launch.
/// 3. Offline videos stored in `Documents/OfflineVideos/` stream with HTTP 206 Range support
///    to both the iPad WKWebView and HDMI TV WKWebView without loading full videos into RAM.
final class LocalWebServer {
    static let shared = LocalWebServer()

    private let preferredPorts: [UInt16] = [47260, 47261, 47262, 47263, 47264]
    private let queue = DispatchQueue(label: "com.kenhbexem.localwebserver", qos: .userInitiated)
    private var listener: NWListener?
    private var currentPort: UInt16 = 47260
    private var isReady = false
    private var htmlData: Data = Data()
    private var tvHtmlData: Data = Data()
    private var readyCallbacks: [(URL) -> Void] = []
    private var waitingFallbackWorkItem: DispatchWorkItem?
    // v44 (Hướng 1): Lightweight in-memory Virtual HLS v7 fMP4 playlist registry (text only, zero video proxying)
    private let virtualHLSLock = NSLock()
    private var virtualHLSSessions: [String: [String: String]] = [:]
    private var virtualHLSOrder: [String] = []

    /// Use `localhost` (not raw IP `127.0.0.1`) so YouTube embeds accept the Referer header and avoid Error 150.
    var baseURL: URL {
        URL(string: "http://localhost:\(currentPort)/")!
    }

    var ipBaseURL: URL {
        URL(string: "http://127.0.0.1:\(currentPort)/")!
    }

    var tvURL: URL {
        URL(string: "http://localhost:\(currentPort)/tv.html")!
    }

    var bundledIndexHTMLString: String {
        String(data: htmlData, encoding: .utf8) ?? ""
    }

    @discardableResult
    func registerVirtualHLS(sessionId: String? = nil, files: [String: String]) -> String {
        let sid = (sessionId?.isEmpty == false)
            ? sessionId!
            : UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        virtualHLSLock.lock()
        virtualHLSSessions[sid] = files
        virtualHLSOrder.removeAll { $0 == sid }
        virtualHLSOrder.append(sid)
        while virtualHLSOrder.count > 12 {
            let old = virtualHLSOrder.removeFirst()
            virtualHLSSessions.removeValue(forKey: old)
        }
        virtualHLSLock.unlock()
        return sid
    }

    func virtualHLSMasterURL(sessionId: String) -> URL? {
        URL(string: "http://127.0.0.1:\(currentPort)/hls/\(sessionId)/master.m3u8")
    }

    private func lookupVirtualHLS(sessionId: String, fileName: String) -> Data? {
        virtualHLSLock.lock()
        let text = virtualHLSSessions[sessionId]?[fileName]
        virtualHLSLock.unlock()
        return text.map { Data($0.utf8) }
    }

    private init() {
        loadBundledHTML()
    }

    private func loadBundledHTML() {
        if let url = Bundle.main.url(forResource: "index", withExtension: "html"),
           let data = try? Data(contentsOf: url) {
            htmlData = data
        } else {
            let fallback = "<!doctype html><html><body style='background:#0F2438;color:#fff;font-family:-apple-system;padding:40px'><h2>Không tìm thấy index.html trong gói ứng dụng.</h2></body></html>"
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
                self.startListening(portIndex: 0, loopbackOnly: true)
            }
            // Safety deadline so iOS 15 Local Network / NWListener quirks can never deadlock startup
            self.queue.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                guard let self = self, !self.readyCallbacks.isEmpty else { return }
                self.notifyReady(with: self.baseURL)
            }
        }
    }

    func ensureRunning() {
        queue.async { [weak self] in
            guard let self = self else { return }
            if self.listener == nil || !self.isReady {
                let idx = self.preferredPorts.firstIndex(of: self.currentPort) ?? 0
                self.waitingFallbackWorkItem?.cancel()
                self.waitingFallbackWorkItem = nil
                self.listener?.cancel()
                self.listener = nil
                self.isReady = false
                self.startListening(portIndex: idx, loopbackOnly: true)
            }
        }
    }

    /// v44 FIX: iOS 15-16 silently reclaims NWListener sockets during prolonged background/overnight sleep
    /// without always marking `isReady = false`. Re-bind cleanly on the exact same `currentPort` on foreground return.
    func rebindAfterBackground() {
        queue.async { [weak self] in
            guard let self = self else { return }
            let idx = self.preferredPorts.firstIndex(of: self.currentPort) ?? 0
            self.waitingFallbackWorkItem?.cancel()
            self.waitingFallbackWorkItem = nil
            self.listener?.cancel()
            self.listener = nil
            self.isReady = false
            self.startListening(portIndex: idx, loopbackOnly: true)
        }
    }

    private func retryNextListener(portIndex: Int, loopbackOnly: Bool) {
        waitingFallbackWorkItem?.cancel()
        waitingFallbackWorkItem = nil
        if loopbackOnly {
            // Fall back to wildcard TCP listener on same port if .loopback interface binding is rejected
            startListening(portIndex: portIndex, loopbackOnly: false)
        } else if portIndex + 1 < preferredPorts.count {
            startListening(portIndex: portIndex + 1, loopbackOnly: true)
        } else {
            notifyReady(with: baseURL)
        }
    }

    private func startListening(portIndex: Int, loopbackOnly: Bool) {
        let portValue: UInt16 = portIndex < preferredPorts.count ? preferredPorts[portIndex] : 0
        guard let nwPort = NWEndpoint.Port(rawValue: portValue) else {
            notifyReady(with: baseURL)
            return
        }

        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        if loopbackOnly {
            params.requiredInterfaceType = .loopback
        }

        do {
            let newListener = try NWListener(using: params, on: nwPort)
            self.listener = newListener

            newListener.stateUpdateHandler = { [weak self] state in
                guard let self = self, self.listener === newListener else { return }
                switch state {
                case .ready:
                    self.waitingFallbackWorkItem?.cancel()
                    self.waitingFallbackWorkItem = nil
                    if let assigned = newListener.port?.rawValue, assigned > 0 {
                        self.currentPort = assigned
                    }
                    self.isReady = true
                    self.notifyReady(with: self.baseURL)
                case .waiting:
                    // On iOS 15, NWListener may stall in .waiting; recover after 0.6s instead of hanging black
                    self.waitingFallbackWorkItem?.cancel()
                    let work = DispatchWorkItem { [weak self] in
                        guard let self = self, self.listener === newListener, !self.isReady else { return }
                        newListener.cancel()
                        self.listener = nil
                        self.retryNextListener(portIndex: portIndex, loopbackOnly: loopbackOnly)
                    }
                    self.waitingFallbackWorkItem = work
                    self.queue.asyncAfter(deadline: .now() + 0.6, execute: work)
                case .failed:
                    self.waitingFallbackWorkItem?.cancel()
                    self.waitingFallbackWorkItem = nil
                    self.isReady = false
                    newListener.cancel()
                    self.listener = nil
                    self.retryNextListener(portIndex: portIndex, loopbackOnly: loopbackOnly)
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
            retryNextListener(portIndex: portIndex, loopbackOnly: loopbackOnly)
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
            switch host {
            case .ipv4(let addr):
                let s = "\(addr)".lowercased()
                return s.hasPrefix("127.") || s.contains("127.0.0.1")
            case .ipv6(let addr):
                // On iOS 15, IPv6 loopback often includes interface scope suffix (`::1%lo0`)
                let s = "\(addr)".lowercased()
                return s.hasPrefix("::1") || s.contains("::1") || s.contains("127.0.0.1") || s.contains("0:0:0:0:0:0:0:1")
            case .name(let name, _):
                let s = name.lowercased()
                return s == "localhost" || s.hasPrefix("127.") || s.hasPrefix("::1")
            @unknown default:
                let raw = "\(host)".lowercased()
                return raw.contains("127.0.0.1") || raw.contains("::1") || raw.contains("localhost")
            }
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
        receiveHeaders(on: connection, buffer: Data())
    }

    private func receiveHeaders(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self = self else {
                connection.cancel()
                return
            }
            if error != nil {
                connection.cancel()
                return
            }
            var acc = buffer
            if let chunk = data {
                acc.append(chunk)
            }

            let sep = Data("\r\n\r\n".utf8)
            if let range = acc.range(of: sep) {
                let headerData = acc.subdata(in: 0..<range.lowerBound)
                let bodyPrefix = acc.subdata(in: range.upperBound..<acc.count)
                self.dispatchRequest(connection: connection, headerData: headerData, bodyPrefix: bodyPrefix)
                return
            }

            if isComplete || acc.count > 65536 {
                connection.cancel()
                return
            }
            self.receiveHeaders(on: connection, buffer: acc)
        }
    }

    private func parseQuery(_ rawTarget: String) -> (path: String, query: [String: String]) {
        guard let comps = URLComponents(string: "http://localhost" + rawTarget) else {
            let path = rawTarget.components(separatedBy: "?").first ?? "/"
            return (path, [:])
        }
        var q: [String: String] = [:]
        for item in comps.queryItems ?? [] {
            q[item.name] = item.value ?? ""
        }
        return (comps.path.isEmpty ? "/" : comps.path, q)
    }

    private func dispatchRequest(connection: NWConnection, headerData: Data, bodyPrefix: Data) {
        let headerText = String(data: headerData, encoding: .utf8) ?? ""
        let lines = headerText.components(separatedBy: "\r\n")
        let firstLine = lines.first ?? "GET / HTTP/1.1"
        let parts = firstLine.split(separator: " ")
        let method = parts.count > 0 ? String(parts[0]).uppercased() : "GET"
        let rawTarget = parts.count > 1 ? String(parts[1]) : "/"
        let parsed = parseQuery(rawTarget)
        let path = parsed.path
        let query = parsed.query

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let idx = line.firstIndex(of: ":") {
                let k = line[..<idx].trimmingCharacters(in: .whitespaces).lowercased()
                let v = line[line.index(after: idx)...].trimmingCharacters(in: .whitespaces)
                headers[k] = v
            }
        }

        if method == "OPTIONS" {
            sendSimple(connection: connection, status: "204 No Content", contentType: "text/plain", body: Data())
            return
        }

        if path == "/favicon.ico" {
            sendSimple(connection: connection, status: "204 No Content", contentType: "text/plain", body: Data())
            return
        }

        if path == "/" || path == "/index.html" || path == "/tv.html" {
            let body = (path == "/tv.html") ? tvHtmlData : htmlData
            let header =
                "HTTP/1.1 200 OK\r\n" +
                "Content-Type: text/html; charset=utf-8\r\n" +
                "Content-Length: \(body.count)\r\n" +
                "Cache-Control: no-store\r\n" +
                "Referrer-Policy: strict-origin-when-cross-origin\r\n" +
                "Connection: close\r\n\r\n"
            var buf = Data(header.utf8)
            if method != "HEAD" { buf.append(body) }
            connection.send(content: buf, completion: .contentProcessed { _ in connection.cancel() })
            return
        }

        if path.hasPrefix("/hls/") && (method == "GET" || method == "HEAD") {
            let comps = path.dropFirst("/hls/".count).split(separator: "/")
            if comps.count == 2 {
                let sid = String(comps[0])
                let fname = String(comps[1])
                if let m3u8Data = lookupVirtualHLS(sessionId: sid, fileName: fname) {
                    let header =
                        "HTTP/1.1 200 OK\r\n" +
                        "Content-Type: application/vnd.apple.mpegurl; charset=utf-8\r\n" +
                        "Content-Length: \(m3u8Data.count)\r\n" +
                        "Cache-Control: no-store\r\n" +
                        "Connection: close\r\n\r\n"
                    var buf = Data(header.utf8)
                    if method != "HEAD" { buf.append(m3u8Data) }
                    connection.send(content: buf, completion: .contentProcessed { _ in connection.cancel() })
                    return
                }
            }
            sendSimple(connection: connection, status: "404 Not Found", contentType: "text/plain", body: Data("Not Found".utf8))
            return
        }

        // Offline media list API
        if path == "/api/media/list" && method == "GET" {
            let list = OfflineMediaManager.shared.listStoredMedia()
            let totalBytes = list.reduce(Int64(0)) { $0 + $1.size }
            let filesArr: [[String: Any]] = list.map {
                ["key": $0.key, "filename": $0.filename, "size": $0.size]
            }
            sendJSON(connection: connection, object: [
                "ok": true,
                "files": filesArr,
                "totalBytes": totalBytes
            ])
            return
        }

        // Clear all offline media files
        if path == "/api/media/clear" && method == "POST" {
            OfflineMediaManager.shared.clearAll()
            sendJSON(connection: connection, object: ["ok": true])
            return
        }

        // YouTube Discover recommendations (POST /api/yt/discover)
        if path == "/api/yt/discover" && method == "POST" {
            let contentLength = Int(headers["content-length"] ?? "0") ?? 0
            readSmallJSONBody(connection: connection, initialBody: bodyPrefix, expected: contentLength) { [weak self] json in
                guard let self = self else { connection.cancel(); return }
                let seeds = (json?["seeds"] as? [String]) ?? []
                let token = json?["token"] as? String
                let mode = json?["mode"] as? String
                let audience = (json?["audience"] as? String) ?? "kid"
                YouTubeDiscoverService.shared.discover(seeds: seeds, token: token, mode: mode, audience: audience) { result in
                    self.queue.async {
                        self.sendJSON(connection: connection, object: result)
                    }
                }
            }
            return
        }

        // YouTube Search (POST /api/yt/search)
        if path == "/api/yt/search" && method == "POST" {
            let contentLength = Int(headers["content-length"] ?? "0") ?? 0
            readSmallJSONBody(connection: connection, initialBody: bodyPrefix, expected: contentLength) { [weak self] json in
                guard let self = self else { connection.cancel(); return }
                let q = (json?["query"] as? String) ?? ""
                let token = json?["token"] as? String
                YouTubeDiscoverService.shared.search(query: q, token: token) { result in
                    self.queue.async {
                        self.sendJSON(connection: connection, object: result)
                    }
                }
            }
            return
        }

        // YouTube Batch Video Metadata (POST /api/yt/meta) — viewCount & publishDate
        if path == "/api/yt/meta" && method == "POST" {
            let contentLength = Int(headers["content-length"] ?? "0") ?? 0
            readSmallJSONBody(connection: connection, initialBody: bodyPrefix, expected: contentLength) { [weak self] json in
                guard let self = self else { connection.cancel(); return }
                let ids = (json?["ids"] as? [String]) ?? []
                YouTubeDiscoverService.shared.fetchVideoMetadata(videoIds: ids) { items in
                    self.queue.async {
                        self.sendJSON(connection: connection, object: [
                            "ok": true,
                            "items": items
                        ])
                    }
                }
            }
            return
        }

        // Streamed upload of offline video straight to disk
        if path == "/api/media/upload" && method == "POST" {
            let contentLength = Int64(headers["content-length"] ?? "0") ?? 0
            let key = query["key"] ?? "local_\(Int(Date().timeIntervalSince1970))"
            let ext = query["ext"] ?? "mp4"
            handleMediaUpload(
                connection: connection,
                key: key,
                ext: ext,
                contentLength: contentLength,
                initialBody: bodyPrefix
            )
            return
        }

        // Delete a specific offline video file
        if path.hasPrefix("/api/media/") && method == "DELETE" {
            let rawKey = String(path.dropFirst("/api/media/".count))
            let decodedKey = rawKey.removingPercentEncoding ?? rawKey
            OfflineMediaManager.shared.deleteMedia(forKey: decodedKey)
            sendJSON(connection: connection, object: ["ok": true, "key": decodedKey])
            return
        }

        // Stream offline video file with HTTP 206 Partial Content Range support
        if path.hasPrefix("/media/") && (method == "GET" || method == "HEAD") {
            let rawKey = String(path.dropFirst("/media/".count))
            let decodedKey = rawKey.removingPercentEncoding ?? rawKey
            let baseKey = (decodedKey as NSString).deletingPathExtension
            let url = OfflineMediaManager.shared.mediaURL(forKey: decodedKey)
                ?? OfflineMediaManager.shared.mediaURL(forKey: baseKey)
            guard let fileURL = url else {
                sendSimple(connection: connection, status: "404 Not Found", contentType: "text/plain; charset=utf-8", body: Data("Media Not Found".utf8))
                return
            }
            serveMediaFile(connection: connection, fileURL: fileURL, method: method, rangeHeader: headers["range"])
            return
        }

        sendSimple(connection: connection, status: "404 Not Found", contentType: "text/plain; charset=utf-8", body: Data("Not Found".utf8))
    }

    private func sendSimple(connection: NWConnection, status: String, contentType: String, body: Data) {
        let header =
            "HTTP/1.1 \(status)\r\n" +
            "Content-Type: \(contentType)\r\n" +
            "Content-Length: \(body.count)\r\n" +
            "Cache-Control: no-store\r\n" +
            "Connection: close\r\n\r\n"
        var buf = Data(header.utf8)
        if !body.isEmpty { buf.append(body) }
        connection.send(content: buf, completion: .contentProcessed { _ in connection.cancel() })
    }

    private func sendJSON(connection: NWConnection, status: String = "200 OK", object: [String: Any]) {
        let data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{\"ok\":false}".utf8)
        sendSimple(connection: connection, status: status, contentType: "application/json; charset=utf-8", body: data)
    }

    private func readSmallJSONBody(
        connection: NWConnection,
        initialBody: Data,
        expected: Int,
        completion: @escaping ([String: Any]?) -> Void
    ) {
        let maxAllowed = min(max(expected, 0), 65536)
        if maxAllowed == 0 || initialBody.count >= maxAllowed {
            let slice = maxAllowed > 0 ? initialBody.prefix(maxAllowed) : initialBody
            let obj = (try? JSONSerialization.jsonObject(with: slice)) as? [String: Any]
            completion(obj)
            return
        }
        receiveSmallBodyChunk(connection: connection, buffer: initialBody, expected: maxAllowed, completion: completion)
    }

    private func receiveSmallBodyChunk(
        connection: NWConnection,
        buffer: Data,
        expected: Int,
        completion: @escaping ([String: Any]?) -> Void
    ) {
        let remaining = expected - buffer.count
        if remaining <= 0 {
            let obj = (try? JSONSerialization.jsonObject(with: buffer.prefix(expected))) as? [String: Any]
            completion(obj)
            return
        }
        connection.receive(minimumIncompleteLength: 1, maximumLength: remaining) { [weak self] data, _, isComplete, error in
            guard let self = self, error == nil else {
                completion(nil)
                return
            }
            var acc = buffer
            if let chunk = data { acc.append(chunk) }
            if acc.count >= expected || isComplete {
                let obj = (try? JSONSerialization.jsonObject(with: acc.prefix(expected))) as? [String: Any]
                completion(obj)
                return
            }
            self.receiveSmallBodyChunk(connection: connection, buffer: acc, expected: expected, completion: completion)
        }
    }

    // MARK: - Streaming Media Upload (POST /api/media/upload)

    private func handleMediaUpload(
        connection: NWConnection,
        key: String,
        ext: String,
        contentLength: Int64,
        initialBody: Data
    ) {
        guard contentLength > 0 else {
            sendJSON(connection: connection, status: "400 Bad Request", object: ["ok": false, "error": "Empty upload body"])
            return
        }

        let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent("upload_\(UUID().uuidString).tmp")
        FileManager.default.createFile(atPath: tempURL.path, contents: nil)
        guard let handle = try? FileHandle(forWritingTo: tempURL) else {
            sendJSON(connection: connection, status: "500 Internal Server Error", object: ["ok": false, "error": "Cannot create temp file"])
            return
        }

        var received: Int64 = 0
        if !initialBody.isEmpty {
            let take = Int(min(Int64(initialBody.count), contentLength))
            do {
                try handle.write(contentsOf: initialBody.prefix(take))
                received += Int64(take)
            } catch {
                try? handle.close()
                try? FileManager.default.removeItem(at: tempURL)
                sendJSON(connection: connection, status: "500 Internal Server Error", object: ["ok": false, "error": "Write failed"])
                return
            }
        }

        if received >= contentLength {
            finishMediaUpload(connection: connection, handle: handle, tempURL: tempURL, key: key, ext: ext)
            return
        }

        receiveUploadBody(
            connection: connection,
            handle: handle,
            tempURL: tempURL,
            key: key,
            ext: ext,
            received: received,
            expected: contentLength
        )
    }

    private func receiveUploadBody(
        connection: NWConnection,
        handle: FileHandle,
        tempURL: URL,
        key: String,
        ext: String,
        received: Int64,
        expected: Int64
    ) {
        let remaining = expected - received
        if remaining <= 0 {
            finishMediaUpload(connection: connection, handle: handle, tempURL: tempURL, key: key, ext: ext)
            return
        }

        let maxRead = Int(min(remaining, 256 * 1024))
        connection.receive(minimumIncompleteLength: 1, maximumLength: maxRead) { [weak self] data, _, isComplete, error in
            guard let self = self else {
                try? handle.close()
                try? FileManager.default.removeItem(at: tempURL)
                connection.cancel()
                return
            }
            if error != nil {
                try? handle.close()
                try? FileManager.default.removeItem(at: tempURL)
                connection.cancel()
                return
            }
            var nextReceived = received
            if let chunk = data, !chunk.isEmpty {
                do {
                    try handle.write(contentsOf: chunk)
                    nextReceived += Int64(chunk.count)
                } catch {
                    try? handle.close()
                    try? FileManager.default.removeItem(at: tempURL)
                    self.sendJSON(connection: connection, status: "500 Internal Server Error", object: ["ok": false, "error": "Disk write error"])
                    return
                }
            }
            if nextReceived >= expected {
                self.finishMediaUpload(connection: connection, handle: handle, tempURL: tempURL, key: key, ext: ext)
                return
            }
            if isComplete {
                try? handle.close()
                try? FileManager.default.removeItem(at: tempURL)
                self.sendJSON(connection: connection, status: "400 Bad Request", object: ["ok": false, "error": "Incomplete upload"])
                return
            }
            self.receiveUploadBody(
                connection: connection,
                handle: handle,
                tempURL: tempURL,
                key: key,
                ext: ext,
                received: nextReceived,
                expected: expected
            )
        }
    }

    private func finishMediaUpload(connection: NWConnection, handle: FileHandle, tempURL: URL, key: String, ext: String) {
        try? handle.close()
        do {
            let info = try OfflineMediaManager.shared.saveUploadedFile(from: tempURL, key: key, ext: ext)
            sendJSON(connection: connection, object: [
                "ok": true,
                "key": info.key,
                "filename": info.filename,
                "size": info.size
            ])
        } catch {
            try? FileManager.default.removeItem(at: tempURL)
            sendJSON(connection: connection, status: "500 Internal Server Error", object: [
                "ok": false,
                "error": error.localizedDescription
            ])
        }
    }

    // MARK: - Streaming Media Download with HTTP 206 Range Support (GET /media/<key>)

    private func serveMediaFile(connection: NWConnection, fileURL: URL, method: String, rangeHeader: String?) {
        let attrs = (try? FileManager.default.attributesOfItem(atPath: fileURL.path)) ?? [:]
        let totalSize = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        guard totalSize > 0 else {
            sendSimple(connection: connection, status: "404 Not Found", contentType: "text/plain", body: Data("Empty file".utf8))
            return
        }

        let mime = OfflineMediaManager.shared.mimeType(for: fileURL)
        var start: Int64 = 0
        var end: Int64 = totalSize - 1
        var isPartial = false

        if let range = rangeHeader, range.lowercased().hasPrefix("bytes=") {
            let spec = String(range.dropFirst(6)).components(separatedBy: ",").first ?? ""
            let bounds = spec.split(separator: "-", omittingEmptySubsequences: false)
            if bounds.count == 2 {
                let sStr = String(bounds[0]).trimmingCharacters(in: .whitespaces)
                let eStr = String(bounds[1]).trimmingCharacters(in: .whitespaces)
                if sStr.isEmpty, let suffix = Int64(eStr), suffix > 0 {
                    start = max(0, totalSize - suffix)
                    end = totalSize - 1
                    isPartial = true
                } else if let sVal = Int64(sStr) {
                    start = max(0, sVal)
                    if let eVal = Int64(eStr) {
                        end = min(totalSize - 1, eVal)
                    } else {
                        end = totalSize - 1
                    }
                    isPartial = true
                }
            }
        }

        if start >= totalSize || end < start {
            let header =
                "HTTP/1.1 416 Range Not Satisfiable\r\n" +
                "Content-Range: bytes */\(totalSize)\r\n" +
                "Connection: close\r\n\r\n"
            connection.send(content: Data(header.utf8), completion: .contentProcessed { _ in connection.cancel() })
            return
        }

        let length = end - start + 1
        var header = isPartial ? "HTTP/1.1 206 Partial Content\r\n" : "HTTP/1.1 200 OK\r\n"
        header += "Content-Type: \(mime)\r\n"
        header += "Accept-Ranges: bytes\r\n"
        header += "Content-Length: \(length)\r\n"
        if isPartial {
            header += "Content-Range: bytes \(start)-\(end)/\(totalSize)\r\n"
        }
        header += "Cache-Control: no-store\r\n"
        header += "Connection: close\r\n\r\n"

        if method == "HEAD" {
            connection.send(content: Data(header.utf8), completion: .contentProcessed { _ in connection.cancel() })
            return
        }

        guard let fileHandle = try? FileHandle(forReadingFrom: fileURL) else {
            sendSimple(connection: connection, status: "500 Internal Server Error", contentType: "text/plain", body: Data("Read error".utf8))
            return
        }

        do {
            try fileHandle.seek(toOffset: UInt64(start))
        } catch {
            try? fileHandle.close()
            connection.cancel()
            return
        }

        connection.send(content: Data(header.utf8), completion: .contentProcessed { [weak self] error in
            guard let self = self, error == nil else {
                try? fileHandle.close()
                connection.cancel()
                return
            }
            self.streamFileChunk(connection: connection, handle: fileHandle, remaining: length)
        })
    }

    private func streamFileChunk(connection: NWConnection, handle: FileHandle, remaining: Int64) {
        if remaining <= 0 {
            try? handle.close()
            connection.cancel()
            return
        }
        let chunkLen = Int(min(remaining, 256 * 1024))
        let chunk = (try? handle.read(upToCount: chunkLen)) ?? Data()
        if chunk.isEmpty {
            try? handle.close()
            connection.cancel()
            return
        }
        let nextRemaining = remaining - Int64(chunk.count)
        connection.send(content: chunk, completion: .contentProcessed { [weak self] error in
            guard let self = self, error == nil else {
                try? handle.close()
                connection.cancel()
                return
            }
            self.streamFileChunk(connection: connection, handle: handle, remaining: nextRemaining)
        })
    }
}
