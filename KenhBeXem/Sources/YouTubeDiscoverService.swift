import Foundation

/// Fetches YouTube recommendations (`/youtubei/v1/next`) and search results (`/youtubei/v1/search`)
/// directly from Swift without CORS restrictions or API keys.
/// Supports YouTube's modern `lockupViewModel` as well as `videoRenderer` and `compactVideoRenderer`.
final class YouTubeDiscoverService {
    static let shared = YouTubeDiscoverService()

    private let session: URLSession

    private init() {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 14
        cfg.timeoutIntervalForResource = 18
        cfg.httpAdditionalHeaders = [
            "User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15",
            "Accept-Language": "vi-VN,vi;q=0.9,en-US;q=0.8,en;q=0.7"
        ]
        self.session = URLSession(configuration: cfg)
    }

    private func clientContext() -> [String: Any] {
        [
            "client": [
                "clientName": "WEB",
                "clientVersion": "2.20250101.00.00",
                "hl": "vi",
                "gl": "VN"
            ]
        ]
    }

    func discover(
        seeds: [String],
        token: String?,
        mode: String?,
        audience: String,
        completion: @escaping ([String: Any]) -> Void
    ) {
        let cleanToken = (token ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanToken.isEmpty {
            let endpoint = (mode == "search") ? "search" : "next"
            let body: [String: Any] = [
                "context": clientContext(),
                "continuation": cleanToken
            ]
            performRequest(endpoint: endpoint, body: body, mode: endpoint, completion: completion)
            return
        }

        let validSeeds = seeds.filter { isValidVideoId($0) }
        if let seedId = validSeeds.first {
            let body: [String: Any] = [
                "context": clientContext(),
                "videoId": seedId
            ]
            performRequest(endpoint: "next", body: body, mode: "next", completion: completion)
            return
        }

        // Fallback when warehouse has no YouTube videos yet
        let fallbackQuery = (audience == "parent")
            ? "video giải trí tin tức phim hay việt nam"
            : "nhạc thiếu nhi hoạt hình vui nhộn cho bé"
        search(query: fallbackQuery, token: nil, completion: completion)
    }

    func search(
        query: String,
        token: String?,
        completion: @escaping ([String: Any]) -> Void
    ) {
        let cleanToken = (token ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        var body: [String: Any] = ["context": clientContext()]
        if !cleanToken.isEmpty {
            body["continuation"] = cleanToken
        } else if !cleanQuery.isEmpty {
            body["query"] = cleanQuery
        } else {
            completion(["ok": false, "items": [], "error": "Thiếu từ khóa tìm kiếm."])
            return
        }
        performRequest(endpoint: "search", body: body, mode: "search", completion: completion)
    }

    private func performRequest(
        endpoint: String,
        body: [String: Any],
        mode: String,
        completion: @escaping ([String: Any]) -> Void
    ) {
        guard let url = URL(string: "https://www.youtube.com/youtubei/v1/\(endpoint)?prettyPrint=false"),
              let bodyData = try? JSONSerialization.data(withJSONObject: body) else {
            completion(["ok": false, "items": [], "error": "Không tạo được yêu cầu YouTube."])
            return
        }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = bodyData

        let task = session.dataTask(with: req) { [weak self] data, response, error in
            guard let self = self else { return }
            if let error = error {
                completion(["ok": false, "items": [], "error": error.localizedDescription])
                return
            }
            guard let data = data,
                  let root = try? JSONSerialization.jsonObject(with: data) else {
                completion(["ok": false, "items": [], "error": "Không đọc được phản hồi từ YouTube."])
                return
            }

            var items: [[String: Any]] = []
            var seenIds = Set<String>()
            var nextToken = ""
            self.collectItems(from: root, items: &items, seenIds: &seenIds, nextToken: &nextToken)

            completion([
                "ok": true,
                "mode": mode,
                "items": items,
                "continuation": nextToken
            ])
        }
        task.resume()
    }

    private func isValidVideoId(_ str: String) -> Bool {
        guard str.count == 11 else { return false }
        for scalar in str.unicodeScalars {
            let v = scalar.value
            let ok = (v >= 48 && v <= 57) || (v >= 65 && v <= 90) || (v >= 97 && v <= 122) || v == 45 || v == 95
            if !ok { return false }
        }
        return true
    }

    private func extractText(_ node: Any?) -> String {
        guard let dict = node as? [String: Any] else {
            return (node as? String) ?? ""
        }
        if let simple = dict["simpleText"] as? String {
            return simple.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let content = dict["content"] as? String {
            return content.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let runs = dict["runs"] as? [[String: Any]] {
            let joined = runs.compactMap { $0["text"] as? String }.joined()
            return joined.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return ""
    }

    private func collectItems(
        from node: Any,
        items: inout [[String: Any]],
        seenIds: inout Set<String>,
        nextToken: inout String
    ) {
        if let dict = node as? [String: Any] {
            if let lockup = dict["lockupViewModel"] as? [String: Any],
               let parsed = parseLockup(lockup),
               let ytId = parsed["ytId"] as? String,
               !seenIds.contains(ytId) {
                seenIds.insert(ytId)
                items.append(parsed)
                return
            }

            if let vr = dict["videoRenderer"] as? [String: Any],
               let parsed = parseVideoRenderer(vr),
               let ytId = parsed["ytId"] as? String,
               !seenIds.contains(ytId) {
                seenIds.insert(ytId)
                items.append(parsed)
                return
            }

            if let cvr = dict["compactVideoRenderer"] as? [String: Any],
               let parsed = parseVideoRenderer(cvr),
               let ytId = parsed["ytId"] as? String,
               !seenIds.contains(ytId) {
                seenIds.insert(ytId)
                items.append(parsed)
                return
            }

            if nextToken.isEmpty,
               let contCmd = dict["continuationCommand"] as? [String: Any],
               let tok = contCmd["token"] as? String,
               !tok.isEmpty {
                nextToken = tok
            }

            for (_, value) in dict {
                collectItems(from: value, items: &items, seenIds: &seenIds, nextToken: &nextToken)
            }
        } else if let arr = node as? [Any] {
            for elem in arr {
                collectItems(from: elem, items: &items, seenIds: &seenIds, nextToken: &nextToken)
            }
        }
    }

    private func parseLockup(_ lockup: [String: Any]) -> [String: Any]? {
        if let ctype = lockup["contentType"] as? String,
           !ctype.isEmpty,
           !ctype.contains("VIDEO") {
            return nil
        }
        guard let ytId = lockup["contentId"] as? String, isValidVideoId(ytId) else {
            return nil
        }
        guard let metadata = lockup["metadata"] as? [String: Any],
              let lvm = metadata["lockupMetadataViewModel"] as? [String: Any] else {
            return nil
        }
        let title = extractText(lvm["title"])
        guard !title.isEmpty else { return nil }

        var channel = "YouTube"
        var viewCountText = ""
        var publishedText = ""
        if let innerMeta = lvm["metadata"] as? [String: Any],
           let cmvm = innerMeta["contentMetadataViewModel"] as? [String: Any],
           let rows = cmvm["metadataRows"] as? [[String: Any]] {
            if let firstRow = rows.first,
               let parts = firstRow["metadataParts"] as? [[String: Any]],
               let firstPart = parts.first {
                let ch = extractText(firstPart["text"])
                if !ch.isEmpty { channel = ch }
            }
            // Collect remaining metadata parts across rows for view count & relative publish time
            var extraParts: [String] = []
            for (rIdx, row) in rows.enumerated() {
                guard let parts = row["metadataParts"] as? [[String: Any]] else { continue }
                for (pIdx, part) in parts.enumerated() {
                    if rIdx == 0 && pIdx == 0 { continue }
                    let txt = extractText(part["text"])
                    if !txt.isEmpty { extraParts.append(txt) }
                }
            }
            for txt in extraParts {
                let low = txt.lowercased()
                if viewCountText.isEmpty && (low.contains("lượt xem") || low.contains("view") || low.contains("đang xem") || low.contains("watching")) {
                    viewCountText = txt
                } else if publishedText.isEmpty && (low.contains("trước") || low.contains("ago") || low.contains("phát trực tiếp") || low.contains("streamed") || low.contains("công chiếu") || low.contains("premiered")) {
                    publishedText = txt
                }
            }
            if viewCountText.isEmpty && extraParts.count >= 1 {
                viewCountText = extraParts[0]
            }
            if publishedText.isEmpty && extraParts.count >= 2 && extraParts[1] != viewCountText {
                publishedText = extraParts[1]
            }
        }

        var duration = ""
        if let contentImage = lockup["contentImage"] as? [String: Any],
           let tvm = contentImage["thumbnailViewModel"] as? [String: Any],
           let overlays = tvm["overlays"] as? [[String: Any]] {
            for ov in overlays {
                if let bot = ov["thumbnailBottomOverlayViewModel"] as? [String: Any],
                   let badges = bot["badges"] as? [[String: Any]] {
                    for b in badges {
                        if let bvm = b["thumbnailBadgeViewModel"] as? [String: Any],
                           let txt = bvm["text"] as? String,
                           !txt.isEmpty {
                            duration = txt
                            break
                        }
                    }
                }
                if !duration.isEmpty { break }
            }
        }

        return [
            "ytId": ytId,
            "title": title,
            "channel": channel,
            "duration": duration,
            "viewCountText": viewCountText,
            "publishedText": publishedText,
            "url": "https://www.youtube.com/watch?v=\(ytId)",
            "thumb": "https://i.ytimg.com/vi/\(ytId)/hqdefault.jpg"
        ]
    }

    private func parseVideoRenderer(_ vr: [String: Any]) -> [String: Any]? {
        guard let ytId = vr["videoId"] as? String, isValidVideoId(ytId) else {
            return nil
        }
        let title = extractText(vr["title"])
        guard !title.isEmpty else { return nil }

        var channel = extractText(vr["ownerText"])
        if channel.isEmpty { channel = extractText(vr["longBylineText"]) }
        if channel.isEmpty { channel = extractText(vr["shortBylineText"]) }
        if channel.isEmpty { channel = "YouTube" }

        let duration = extractText(vr["lengthText"])
        var viewCountText = extractText(vr["shortViewCountText"])
        if viewCountText.isEmpty { viewCountText = extractText(vr["viewCountText"]) }
        let publishedText = extractText(vr["publishedTimeText"])

        return [
            "ytId": ytId,
            "title": title,
            "channel": channel,
            "duration": duration,
            "viewCountText": viewCountText,
            "publishedText": publishedText,
            "url": "https://www.youtube.com/watch?v=\(ytId)",
            "thumb": "https://i.ytimg.com/vi/\(ytId)/hqdefault.jpg"
        ]
    }

    // MARK: - Batch Video Metadata (View Count + Publish Date) via InnerTube /player

    func fetchVideoMetadata(
        videoIds: [String],
        completion: @escaping ([String: [String: Any]]) -> Void
    ) {
        var uniqueIds: [String] = []
        var seen = Set<String>()
        for raw in videoIds {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if isValidVideoId(trimmed) && !seen.contains(trimmed) {
                seen.insert(trimmed)
                uniqueIds.append(trimmed)
                if uniqueIds.count >= 12 { break }
            }
        }
        if uniqueIds.isEmpty {
            completion([:])
            return
        }

        let syncQueue = DispatchQueue(label: "com.kenhbexem.ytmeta.sync")
        var results: [String: [String: Any]] = [:]
        let group = DispatchGroup()

        for vid in uniqueIds {
            group.enter()
            fetchSingleVideoMeta(videoId: vid) { info in
                if let info = info {
                    syncQueue.async {
                        results[vid] = info
                        group.leave()
                    }
                } else {
                    group.leave()
                }
            }
        }

        group.notify(queue: syncQueue) {
            let snapshot = results
            completion(snapshot)
        }
    }

    private func fetchSingleVideoMeta(
        videoId: String,
        completion: @escaping ([String: Any]?) -> Void
    ) {
        guard let url = URL(string: "https://www.youtube.com/youtubei/v1/player?prettyPrint=false") else {
            completion(nil)
            return
        }
        let body: [String: Any] = [
            "context": clientContext(),
            "videoId": videoId,
            "contentCheckOk": true,
            "racyCheckOk": true
        ]
        guard let bodyData = try? JSONSerialization.data(withJSONObject: body) else {
            completion(nil)
            return
        }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = bodyData

        let task = session.dataTask(with: req) { data, _, error in
            guard error == nil,
                  let data = data,
                  let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
                completion(nil)
                return
            }

            let videoDetails = root["videoDetails"] as? [String: Any]
            let microformat = root["microformat"] as? [String: Any]
            let pmr = microformat?["playerMicroformatRenderer"] as? [String: Any]

            let rawViewsStr = (videoDetails?["viewCount"] as? String)
                ?? (pmr?["viewCount"] as? String)
                ?? ""
            let viewCount = Int64(rawViewsStr) ?? -1

            var publishDate = (pmr?["publishDate"] as? String)
                ?? (pmr?["uploadDate"] as? String)
                ?? ""
            publishDate = publishDate.trimmingCharacters(in: .whitespacesAndNewlines)

            var out: [String: Any] = [:]
            if viewCount >= 0 { out["viewCount"] = viewCount }
            if !publishDate.isEmpty { out["publishDate"] = publishDate }
            if let title = videoDetails?["title"] as? String, !title.isEmpty {
                out["title"] = title
            }
            if let author = videoDetails?["author"] as? String, !author.isEmpty {
                out["channel"] = author
            } else if let owner = pmr?["ownerChannelName"] as? String, !owner.isEmpty {
                out["channel"] = owner
            }

            completion(out.isEmpty ? nil : out)
        }
        task.resume()
    }

    // MARK: - On-device YouTube Audio Stream Resolver (Fallback for Native Background AVPlayer)

    struct ResolvedAudioStream {
        let url: URL
        let userAgent: String
        let isHLS: Bool
    }

    private struct AudioClientProfile {
        let endpoint: String
        let userAgent: String
        let headers: [String: String]
        let client: [String: Any]
        let thirdParty: [String: Any]?
    }

    func resolveAudioStreamURL(
        videoId: String,
        completion: @escaping (ResolvedAudioStream?) -> Void
    ) {
        let trimmed = videoId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isValidVideoId(trimmed) else {
            completion(nil)
            return
        }

        let profiles: [AudioClientProfile] = [
            AudioClientProfile(
                endpoint: "https://youtubei.googleapis.com/youtubei/v1/player?prettyPrint=false",
                userAgent: "com.google.ios.youtube/20.14.2 (iPhone16,2; U; CPU iOS 18_4 like Mac OS X;)",
                headers: [
                    "X-Youtube-Client-Name": "5",
                    "X-Youtube-Client-Version": "20.14.2"
                ],
                client: [
                    "clientName": "IOS",
                    "clientVersion": "20.14.2",
                    "deviceMake": "Apple",
                    "deviceModel": "iPhone16,2",
                    "osName": "iPhone",
                    "osVersion": "18.4.0.22E240",
                    "hl": "vi",
                    "gl": "VN"
                ],
                thirdParty: nil
            ),
            AudioClientProfile(
                endpoint: "https://www.youtube.com/youtubei/v1/player?prettyPrint=false",
                userAgent: "com.google.android.apps.youtube.vr.oculus/1.62.27 (Linux; U; Android 12L; eureka-user Build/SQ3A.220605.009.A1) gzip",
                headers: [
                    "X-Youtube-Client-Name": "28",
                    "X-Youtube-Client-Version": "1.62.27"
                ],
                client: [
                    "clientName": "ANDROID_VR",
                    "clientVersion": "1.62.27",
                    "deviceMake": "Oculus",
                    "deviceModel": "Quest 3",
                    "androidSdkVersion": 32,
                    "osName": "Android",
                    "osVersion": "12L",
                    "hl": "vi",
                    "gl": "VN"
                ],
                thirdParty: nil
            ),
            AudioClientProfile(
                endpoint: "https://youtubei.googleapis.com/youtubei/v1/player?prettyPrint=false",
                userAgent: "com.google.ios.youtubemusic/8.10.51 (iPhone16,2; U; CPU iOS 18_4 like Mac OS X;)",
                headers: [
                    "X-Youtube-Client-Name": "26",
                    "X-Youtube-Client-Version": "8.10.51"
                ],
                client: [
                    "clientName": "IOS_MUSIC",
                    "clientVersion": "8.10.51",
                    "deviceMake": "Apple",
                    "deviceModel": "iPhone16,2",
                    "osName": "iPhone",
                    "osVersion": "18.4.0.22E240",
                    "hl": "vi",
                    "gl": "VN"
                ],
                thirdParty: nil
            ),
            AudioClientProfile(
                endpoint: "https://www.youtube.com/youtubei/v1/player?prettyPrint=false",
                userAgent: "Mozilla/5.0 (iPhone; CPU iPhone OS 16_7 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/16.6 Mobile/15E148 Safari/604.1",
                headers: [
                    "X-Youtube-Client-Name": "85",
                    "X-Youtube-Client-Version": "2.0"
                ],
                client: [
                    "clientName": "TVHTML5_SIMPLY_EMBEDDED_PLAYER",
                    "clientVersion": "2.0",
                    "hl": "vi",
                    "gl": "VN"
                ],
                thirdParty: [
                    "embedUrl": "https://www.youtube.com/"
                ]
            ),
            AudioClientProfile(
                endpoint: "https://m.youtube.com/youtubei/v1/player?prettyPrint=false",
                userAgent: "Mozilla/5.0 (iPhone; CPU iPhone OS 16_6 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/16.6 Mobile/15E148 Safari/604.1",
                headers: [
                    "X-Youtube-Client-Name": "2",
                    "X-Youtube-Client-Version": "2.20250401.01.00",
                    "Origin": "https://m.youtube.com",
                    "Referer": "https://m.youtube.com/"
                ],
                client: [
                    "clientName": "MWEB",
                    "clientVersion": "2.20250401.01.00",
                    "hl": "vi",
                    "gl": "VN"
                ],
                thirdParty: nil
            )
        ]

        tryResolveAudioProfile(videoId: trimmed, profiles: profiles, index: 0, completion: completion)
    }

    private func tryResolveAudioProfile(
        videoId: String,
        profiles: [AudioClientProfile],
        index: Int,
        completion: @escaping (ResolvedAudioStream?) -> Void
    ) {
        guard index < profiles.count else {
            completion(nil)
            return
        }
        let prof = profiles[index]
        guard let url = URL(string: prof.endpoint) else {
            tryResolveAudioProfile(videoId: videoId, profiles: profiles, index: index + 1, completion: completion)
            return
        }

        var context: [String: Any] = ["client": prof.client]
        if let tp = prof.thirdParty {
            context["thirdParty"] = tp
        }
        let body: [String: Any] = [
            "context": context,
            "videoId": videoId,
            "contentCheckOk": true,
            "racyCheckOk": true
        ]
        guard let bodyData = try? JSONSerialization.data(withJSONObject: body) else {
            tryResolveAudioProfile(videoId: videoId, profiles: profiles, index: index + 1, completion: completion)
            return
        }

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 8
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(prof.userAgent, forHTTPHeaderField: "User-Agent")
        for (k, v) in prof.headers {
            req.setValue(v, forHTTPHeaderField: k)
        }
        req.httpBody = bodyData

        let task = session.dataTask(with: req) { [weak self] data, _, error in
            guard let self = self else { return }
            if error == nil,
               let data = data,
               let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
               let resolved = self.extractBestAudioStream(from: root, expectedVideoId: videoId, userAgent: prof.userAgent) {
                completion(resolved)
                return
            }
            self.tryResolveAudioProfile(videoId: videoId, profiles: profiles, index: index + 1, completion: completion)
        }
        task.resume()
    }

    private func extractBestAudioStream(
        from root: [String: Any],
        expectedVideoId: String,
        userAgent: String
    ) -> ResolvedAudioStream? {
        let playability = root["playabilityStatus"] as? [String: Any]
        let status = (playability?["status"] as? String) ?? ""
        guard status == "OK" else { return nil }

        if let details = root["videoDetails"] as? [String: Any],
           let returnedId = details["videoId"] as? String,
           !returnedId.isEmpty,
           returnedId != expectedVideoId {
            return nil
        }

        guard let streaming = root["streamingData"] as? [String: Any] else { return nil }

        // 1) Prefer HLS manifest (100% native iOS AVPlayer background audio)
        if let hlsStr = streaming["hlsManifestUrl"] as? String,
           hlsStr.hasPrefix("https://"),
           let hlsUrl = URL(string: hlsStr) {
            return ResolvedAudioStream(url: hlsUrl, userAgent: userAgent, isHLS: true)
        }

        // 2) Prefer audio/mp4 (AAC / m4a) adaptive format without UMP/SABR framing
        if let adaptive = streaming["adaptiveFormats"] as? [[String: Any]] {
            var bestUrl: String?
            var bestScore = -1
            for fmt in adaptive {
                guard let rawUrl = fmt["url"] as? String,
                      rawUrl.hasPrefix("https://"),
                      !rawUrl.contains("ump=1"),
                      !rawUrl.contains("sabr=1") else { continue }
                let mime = ((fmt["mimeType"] as? String) ?? "").lowercased()
                guard mime.hasPrefix("audio/mp4") else { continue }
                var score = 100
                if let track = fmt["audioTrack"] as? [String: Any] {
                    if (track["audioIsDefault"] as? Bool) == true {
                        score += 50
                    } else if let name = (track["displayName"] as? String)?.lowercased(), name.contains("original") {
                        score += 40
                    } else {
                        score -= 30
                    }
                } else {
                    score += 50
                }
                let itag = (fmt["itag"] as? NSNumber)?.intValue ?? 0
                if itag == 140 { score += 30 } // 128kbps AAC-LC (gold standard for AVPlayer)
                let br = (fmt["bitrate"] as? NSNumber)?.intValue ?? 0
                score += min(25, br / 8000)
                if score > bestScore {
                    bestScore = score
                    bestUrl = rawUrl
                }
            }
            if let chosen = bestUrl, let finalUrl = decorateStreamURLWithCPN(chosen) {
                return ResolvedAudioStream(url: finalUrl, userAgent: userAgent, isHLS: false)
            }
        }

        // 3) Fallback to progressive video/mp4 (e.g., itag 18) without UMP
        if let formats = streaming["formats"] as? [[String: Any]] {
            for fmt in formats {
                guard let rawUrl = fmt["url"] as? String,
                      rawUrl.hasPrefix("https://"),
                      !rawUrl.contains("ump=1"),
                      !rawUrl.contains("sabr=1") else { continue }
                let mime = ((fmt["mimeType"] as? String) ?? "").lowercased()
                if mime.hasPrefix("video/mp4"), let finalUrl = decorateStreamURLWithCPN(rawUrl) {
                    return ResolvedAudioStream(url: finalUrl, userAgent: userAgent, isHLS: false)
                }
            }
        }

        return nil
    }

    private func decorateStreamURLWithCPN(_ rawUrl: String) -> URL? {
        if rawUrl.contains("cpn=") {
            return URL(string: rawUrl)
        }
        let chars = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_")
        var cpn = ""
        for _ in 0..<16 {
            cpn.append(chars[Int.random(in: 0..<chars.count)])
        }
        let sep = rawUrl.contains("?") ? "&" : "?"
        return URL(string: rawUrl + sep + "cpn=" + cpn)
    }

    // MARK: - v41: HLS HD (720p/1080p) Master Resolver & Variant Filter for iPhone iOS 15-16 (No MSE)

    struct HLSVariantInfo {
        let qualityId: String
        let height: Int
        let bandwidth: Int
        let infLine: String
        let uriLine: String
    }

    struct ResolvedHLSManifest {
        let videoId: String
        let masterURL: URL
        let userAgent: String
        let headerLines: [String]
        let variants: [HLSVariantInfo]
        let availableQualityIds: [String]
        let maxHeight: Int
        let fetchedAt: Date
    }

    private let hlsCacheLock = NSLock()
    private var hlsManifestCache: [String: ResolvedHLSManifest] = [:]

    func cachedHLSManifest(videoId: String) -> ResolvedHLSManifest? {
        hlsCacheLock.lock()
        defer { hlsCacheLock.unlock() }
        guard let hit = hlsManifestCache[videoId],
              Date().timeIntervalSince(hit.fetchedAt) < 2 * 3600 else {
            return nil
        }
        return hit
    }

    private func storeHLSManifest(_ manifest: ResolvedHLSManifest) {
        hlsCacheLock.lock()
        if hlsManifestCache.count > 24 {
            let sorted = hlsManifestCache.sorted { $0.value.fetchedAt < $1.value.fetchedAt }
            for (k, _) in sorted.prefix(8) {
                hlsManifestCache.removeValue(forKey: k)
            }
        }
        hlsManifestCache[manifest.videoId] = manifest
        hlsCacheLock.unlock()

        // Also register the genuine HLS URL for instant lock-screen background audio pre-warm!
        BackgroundAudioManager.shared.recordCapturedStream(
            videoId: manifest.videoId,
            urlString: manifest.masterURL.absoluteString,
            kind: "hls",
            userAgent: manifest.userAgent,
            fromVideoElement: false
        )
    }

    func resolveHLSManifest(
        videoId: String,
        completion: @escaping (ResolvedHLSManifest?) -> Void
    ) {
        let trimmed = videoId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard isValidVideoId(trimmed) else {
            completion(nil)
            return
        }
        if let cached = cachedHLSManifest(videoId: trimmed) {
            completion(cached)
            return
        }

        // Step 1: Fast InnerTube HLS lookup (IOS / IOS_MUSIC / MWEB — ~300-600ms, zero WebView)
        resolveAudioStreamURL(videoId: trimmed) { [weak self] resolved in
            guard let self = self else { completion(nil); return }
            if let r = resolved, r.isHLS {
                self.fetchAndParseMasterM3U8(videoId: trimmed, masterURL: r.url, userAgent: r.userAgent) { parsed in
                    if let p = parsed {
                        self.storeHLSManifest(p)
                        completion(p)
                    } else {
                        self.resolveHLSManifestViaExtractor(videoId: trimmed, completion: completion)
                    }
                }
                return
            }
            // Step 2: Guaranteed fallback via isolated non-persistent MobileHLSStreamExtractor
            self.resolveHLSManifestViaExtractor(videoId: trimmed, completion: completion)
        }
    }

    private func resolveHLSManifestViaExtractor(
        videoId: String,
        completion: @escaping (ResolvedHLSManifest?) -> Void
    ) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { completion(nil); return }
            var finished = false
            let finishOnce: (ResolvedHLSManifest?) -> Void = { result in
                DispatchQueue.main.async {
                    guard !finished else { return }
                    finished = true
                    completion(result)
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 7.5) {
                finishOnce(nil)
            }
            MobileHLSStreamExtractor.shared.extractHLS(videoId: videoId) { [weak self] url, ua in
                guard let self = self else { finishOnce(nil); return }
                self.fetchAndParseMasterM3U8(videoId: videoId, masterURL: url, userAgent: ua) { parsed in
                    if let p = parsed {
                        self.storeHLSManifest(p)
                    }
                    finishOnce(parsed)
                }
            }
        }
    }

    private func fetchAndParseMasterM3U8(
        videoId: String,
        masterURL: URL,
        userAgent: String,
        completion: @escaping (ResolvedHLSManifest?) -> Void
    ) {
        var req = URLRequest(url: masterURL)
        req.httpMethod = "GET"
        req.timeoutInterval = 8
        if !userAgent.isEmpty {
            req.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        }
        let task = session.dataTask(with: req) { [weak self] data, resp, error in
            guard let self = self,
                  error == nil,
                  let data = data,
                  let http = resp as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode),
                  let text = String(data: data, encoding: .utf8),
                  text.contains("#EXTM3U") else {
                completion(nil)
                return
            }
            let manifest = self.parseMasterM3U8(text: text, videoId: videoId, masterURL: masterURL, userAgent: userAgent)
            completion(manifest)
        }
        task.resume()
    }

    private func resolveAbsoluteURI(_ raw: String, relativeTo base: URL) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("https://") || trimmed.hasPrefix("http://") {
            return trimmed
        }
        if let abs = URL(string: trimmed, relativeTo: base)?.absoluteURL {
            return abs.absoluteString
        }
        return trimmed
    }

    private func resolveMediaTagURIs(in line: String, relativeTo base: URL) -> String {
        guard let range = line.range(of: "URI=\"") else { return line }
        let after = range.upperBound
        guard let endQuote = line[after...].firstIndex(of: "\"") else { return line }
        let rawUri = String(line[after..<endQuote])
        let absUri = resolveAbsoluteURI(rawUri, relativeTo: base)
        return String(line[..<after]) + absUri + String(line[endQuote...])
    }

    private func heightToQualityId(_ height: Int) -> String {
        if height >= 2000 { return "hd2160" }
        if height >= 1300 { return "hd1440" }
        if height >= 950 { return "hd1080" }
        if height >= 650 { return "hd720" }
        if height >= 430 { return "large" }
        if height >= 310 { return "medium" }
        if height >= 200 { return "small" }
        return "tiny"
    }

    private func parseMasterM3U8(
        text: String,
        videoId: String,
        masterURL: URL,
        userAgent: String
    ) -> ResolvedHLSManifest? {
        let rawLines = text.components(separatedBy: .newlines)
        var headerLines: [String] = []
        var variants: [HLSVariantInfo] = []

        var i = 0
        while i < rawLines.count {
            let line = rawLines[i].trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty {
                i += 1
                continue
            }
            if line.hasPrefix("#EXT-X-STREAM-INF:") {
                var uriLine = ""
                var j = i + 1
                while j < rawLines.count {
                    let cand = rawLines[j].trimmingCharacters(in: .whitespacesAndNewlines)
                    if !cand.isEmpty && !cand.hasPrefix("#") {
                        uriLine = resolveAbsoluteURI(cand, relativeTo: masterURL)
                        break
                    }
                    j += 1
                }
                if !uriLine.isEmpty {
                    let height = extractResolutionHeight(from: line)
                    let bw = extractBandwidth(from: line)
                    if height > 0 {
                        variants.append(HLSVariantInfo(
                            qualityId: heightToQualityId(height),
                            height: height,
                            bandwidth: bw,
                            infLine: line,
                            uriLine: uriLine
                        ))
                    }
                }
                i = j + 1
                continue
            }
            if line.hasPrefix("#EXT-X-MEDIA:") {
                headerLines.append(resolveMediaTagURIs(in: line, relativeTo: masterURL))
            } else if line.hasPrefix("#") {
                headerLines.append(line)
            }
            i += 1
        }

        guard !variants.isEmpty else { return nil }
        if headerLines.first?.hasPrefix("#EXTM3U") != true {
            headerLines.insert("#EXTM3U", at: 0)
        }

        // Sort highest resolution & highest bandwidth FIRST so Apple AVPlayer Auto starts at top HD
        variants.sort {
            if $0.height != $1.height { return $0.height > $1.height }
            return $0.bandwidth > $1.bandwidth
        }

        let order = ["hd2160", "hd1440", "hd1080", "hd720", "large", "medium", "small"]
        var availIds: [String] = []
        for q in order {
            if variants.contains(where: { $0.qualityId == q }) {
                availIds.append(q)
            }
        }
        let maxH = variants.first?.height ?? 0

        return ResolvedHLSManifest(
            videoId: videoId,
            masterURL: masterURL,
            userAgent: userAgent,
            headerLines: headerLines,
            variants: variants,
            availableQualityIds: availIds,
            maxHeight: maxH,
            fetchedAt: Date()
        )
    }

    private func extractResolutionHeight(from infLine: String) -> Int {
        guard let r = infLine.range(of: #"RESOLUTION=\d+x(\d+)"#, options: .regularExpression) else { return 0 }
        let sub = String(infLine[r])
        let parts = sub.components(separatedBy: "x")
        return Int(parts.last ?? "") ?? 0
    }

    private func extractBandwidth(from infLine: String) -> Int {
        guard let r = infLine.range(of: #"BANDWIDTH=(\d+)"#, options: .regularExpression) else { return 0 }
        let sub = String(infLine[r]).replacingOccurrences(of: "BANDWIDTH=", with: "")
        return Int(sub) ?? 0
    }

    func buildFilteredM3U8(for manifest: ResolvedHLSManifest, quality: String) -> String {
        let q = quality.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        var lines = manifest.headerLines

        if q.isEmpty || q == "auto" {
            // Auto mode: include all variants ordered highest HD first so AVPlayer starts high and adapts smoothly
            for v in manifest.variants {
                lines.append(v.infLine)
                lines.append(v.uriLine)
            }
            return lines.joined(separator: "\n") + "\n"
        }

        // Manual resolution lock: pick exact match, or closest lower tier, or lowest available
        let order = ["hd2160", "hd1440", "hd1080", "hd720", "large", "medium", "small", "tiny"]
        var chosen: HLSVariantInfo? = manifest.variants.first(where: { $0.qualityId == q })
        if chosen == nil, let idx = order.firstIndex(of: q) {
            for d in (idx + 1)..<order.count {
                if let hit = manifest.variants.first(where: { $0.qualityId == order[d] }) {
                    chosen = hit
                    break
                }
            }
            if chosen == nil {
                for u in stride(from: idx - 1, through: 0, by: -1) {
                    if let hit = manifest.variants.first(where: { $0.qualityId == order[u] }) {
                        chosen = hit
                        break
                    }
                }
            }
        }
        let finalVariant = chosen ?? manifest.variants[0]
        lines.append(finalVariant.infLine)
        lines.append(finalVariant.uriLine)
        return lines.joined(separator: "\n") + "\n"
    }
}
