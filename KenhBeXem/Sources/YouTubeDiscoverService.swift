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
}
