import Foundation

/// v44 (Hướng 1): Pure-Swift ISO BMFF `sidx` parser & HLS v7 fMP4 virtual playlist builder.
/// Generates lightweight in-memory `.m3u8` playlists (a few KB) served from LocalWebServer while every
/// `#EXT-X-MAP` and media segment points directly to `https://*.googlevideo.com/videoplayback?...&range=A-B`.
/// Zero video proxying, zero FFmpeg, 100% hardware-synced single-AVPlayer HD playback on iOS 15.0+.
enum VirtualHLSBuilder {
    struct AdaptiveTrack {
        let url: String
        let codec: String
        let width: Int
        let height: Int
        let fps: Double
        let bitrate: Int
        let avgBitrate: Int
        let initStart: Int64
        let initEnd: Int64
        let indexStart: Int64
        let indexEnd: Int64
    }

    struct SegmentRange {
        let start: Int64
        let end: Int64
        let duration: Double
    }

    /// Parses an ISO BMFF `sidx` (Segment Index Box) payload fetched from `[indexStart, indexEnd]`.
    static func parseSidx(data: Data, indexEnd: Int64) -> [SegmentRange] {
        let bytes = [UInt8](data)
        let n = bytes.count
        guard n >= 32 else { return [] }

        func u16(_ o: Int) -> UInt16 {
            (UInt16(bytes[o]) << 8) | UInt16(bytes[o + 1])
        }
        func u32(_ o: Int) -> UInt32 {
            (UInt32(bytes[o]) << 24) | (UInt32(bytes[o + 1]) << 16) | (UInt32(bytes[o + 2]) << 8) | UInt32(bytes[o + 3])
        }
        func u64(_ o: Int) -> UInt64 {
            (UInt64(u32(o)) << 32) | UInt64(u32(o + 4))
        }

        // Locate the `sidx` box (usually at offset 0)
        var boxStart = -1
        var cursor = 0
        while cursor + 8 <= n {
            let sz32 = Int(u32(cursor))
            if bytes[cursor + 4] == 0x73 && bytes[cursor + 5] == 0x69 &&
               bytes[cursor + 6] == 0x64 && bytes[cursor + 7] == 0x78 {
                boxStart = cursor
                break
            }
            if sz32 < 8 { break }
            cursor += sz32
        }
        guard boxStart >= 0 else { return [] }

        let sz32 = u32(boxStart)
        var pos = boxStart + 8
        if sz32 == 1 {
            guard pos + 8 <= n else { return [] }
            pos += 8
        }
        guard pos + 12 <= n else { return [] }

        let version = bytes[pos]
        pos += 4 // version (1) + flags (3)
        pos += 4 // reference_ID
        let timescale = u32(pos)
        pos += 4
        guard timescale > 0 else { return [] }

        let firstOffset: Int64
        if version == 0 {
            guard pos + 8 <= n else { return [] }
            pos += 4 // earliest_presentation_time
            firstOffset = Int64(u32(pos))
            pos += 4
        } else {
            guard pos + 16 <= n else { return [] }
            pos += 8 // earliest_presentation_time
            firstOffset = Int64(u64(pos))
            pos += 8
        }

        guard pos + 4 <= n else { return [] }
        pos += 2 // reserved
        let refCount = Int(u16(pos))
        pos += 2
        guard refCount > 0 else { return [] }

        var segments: [SegmentRange] = []
        segments.reserveCapacity(refCount)
        var byteCursor = indexEnd + 1 + firstOffset

        for _ in 0..<refCount {
            guard pos + 12 <= n else { break }
            let word0 = u32(pos)
            let subDur = u32(pos + 4)
            pos += 12 // word0 + subsegment_duration + SAP word

            let refType = (word0 >> 31) & 1
            let refSize = Int64(word0 & 0x7FFF_FFFF)
            guard refSize > 0 else { continue }
            if refType == 0 {
                let dur = Double(subDur) / Double(timescale)
                if dur > 0 {
                    segments.append(SegmentRange(start: byteCursor, end: byteCursor + refSize - 1, duration: dur))
                }
            }
            byteCursor += refSize
        }

        return segments
    }

    static func appendRangeParam(_ baseUrl: String, start: Int64, end: Int64) -> String {
        let sep = baseUrl.contains("?") ? "&" : "?"
        return "\(baseUrl)\(sep)range=\(start)-\(end)"
    }

    static func buildMediaPlaylist(track: AdaptiveTrack, segments: [SegmentRange]) -> String {
        let maxDur = max(1, Int(ceil(segments.map(\.duration).max() ?? 5.0)))
        var lines: [String] = [
            "#EXTM3U",
            "#EXT-X-VERSION:7",
            "#EXT-X-TARGETDURATION:\(maxDur)",
            "#EXT-X-MEDIA-SEQUENCE:0",
            "#EXT-X-PLAYLIST-TYPE:VOD",
            "#EXT-X-INDEPENDENT-SEGMENTS",
            "#EXT-X-MAP:URI=\"\(appendRangeParam(track.url, start: track.initStart, end: track.initEnd))\""
        ]
        lines.reserveCapacity(lines.count + segments.count * 2 + 1)
        for seg in segments {
            lines.append(String(format: "#EXTINF:%.3f,", seg.duration))
            lines.append(appendRangeParam(track.url, start: seg.start, end: seg.end))
        }
        lines.append("#EXT-X-ENDLIST")
        return lines.joined(separator: "\n") + "\n"
    }

    /// Builds a Master HLS v7 playlist with video variants ordered HIGHEST resolution first so AVPlayer
    /// starts immediately in HD/Full HD while retaining lower rungs for smooth Wi-Fi adaptation.
    static func buildMasterPlaylist(
        baseURL: String,
        sessionId: String,
        videoTracks: [(fileName: String, track: AdaptiveTrack)],
        audioTrack: AdaptiveTrack
    ) -> String {
        let prefix = "\(baseURL)/hls/\(sessionId)"
        var lines: [String] = [
            "#EXTM3U",
            "#EXT-X-VERSION:7",
            "#EXT-X-INDEPENDENT-SEGMENTS",
            "#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID=\"audio\",NAME=\"Default\",DEFAULT=YES,AUTOSELECT=YES,URI=\"\(prefix)/audio.m3u8\""
        ]

        for entry in videoTracks {
            let t = entry.track
            let bw = max(128_000, t.bitrate + audioTrack.bitrate)
            let avgBw = max(128_000, (t.avgBitrate > 0 ? t.avgBitrate : t.bitrate) + (audioTrack.avgBitrate > 0 ? audioTrack.avgBitrate : audioTrack.bitrate))
            let fpsStr = t.fps > 0 ? String(format: "%.3f", t.fps) : "30.000"
            let codecs: String
            if !t.codec.isEmpty && !audioTrack.codec.isEmpty {
                codecs = ",CODECS=\"\(t.codec),\(audioTrack.codec)\""
            } else {
                codecs = ""
            }
            lines.append("#EXT-X-STREAM-INF:BANDWIDTH=\(bw),AVERAGE-BANDWIDTH=\(avgBw),RESOLUTION=\(t.width)x\(t.height),FRAME-RATE=\(fpsStr)\(codecs),AUDIO=\"audio\"")
            lines.append("\(prefix)/\(entry.fileName)")
        }

        return lines.joined(separator: "\n") + "\n"
    }

    /// Reorders a YouTube HLS master playlist so the highest resolution <= `maxHeight` appears FIRST,
    /// while preserving all audio/subtitle `#EXT-X-MEDIA` tags and resolving relative URIs against `sourceURL`.
    static func reorderMasterHLSPlaylist(_ rawM3U8: String, sourceURL: URL, maxHeight: Int) -> (m3u8: String, maxFoundHeight: Int)? {
        let lines = rawM3U8.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        guard lines.first?.trimmingCharacters(in: .whitespaces).hasPrefix("#EXTM3U") == true else {
            return nil
        }

        var headerLines: [String] = []
        var variants: [(height: Int, bandwidth: Int, infLine: String, uriLine: String)] = []
        var i = 0
        while i < lines.count {
            let line = lines[i].trimmingCharacters(in: .whitespaces)
            if line.isEmpty {
                i += 1
                continue
            }
            if line.hasPrefix("#EXT-X-STREAM-INF:") {
                if i + 1 < lines.count {
                    let rawUri = lines[i + 1].trimmingCharacters(in: .whitespaces)
                    let absUri = URL(string: rawUri, relativeTo: sourceURL)?.absoluteString ?? rawUri
                    let h = parseResolutionHeight(from: line)
                    let bw = parseBandwidth(from: line)
                    variants.append((height: h, bandwidth: bw, infLine: line, uriLine: absUri))
                    i += 2
                    continue
                }
            } else if line.hasPrefix("#EXT-X-MEDIA:") {
                headerLines.append(absolutizeMediaURI(in: line, baseURL: sourceURL))
            } else {
                headerLines.append(line)
            }
            i += 1
        }

        guard !variants.isEmpty else { return nil }
        let filtered = variants.filter { $0.height == 0 || $0.height <= maxHeight }
        let chosen = filtered.isEmpty ? variants : filtered
        let sorted = chosen.sorted {
            if $0.height != $1.height { return $0.height > $1.height }
            return $0.bandwidth > $1.bandwidth
        }
        let topH = sorted.map(\.height).max() ?? 0
        var out = headerLines
        for v in sorted {
            out.append(v.infLine)
            out.append(v.uriLine)
        }
        return (out.joined(separator: "\n") + "\n", topH)
    }

    private static func parseResolutionHeight(from inf: String) -> Int {
        guard let r = inf.range(of: "RESOLUTION=") else { return 0 }
        let tail = inf[r.upperBound...]
        let token = tail.prefix { $0 != "," && $0 != " " }
        let parts = token.split(separator: "x")
        if parts.count == 2, let h = Int(parts[1]) {
            return h
        }
        return 0
    }

    private static func parseBandwidth(from inf: String) -> Int {
        guard let r = inf.range(of: "BANDWIDTH=") else { return 0 }
        let tail = inf[r.upperBound...]
        let token = tail.prefix { $0.isNumber }
        return Int(token) ?? 0
    }

    private static func absolutizeMediaURI(in line: String, baseURL: URL) -> String {
        guard let r = line.range(of: "URI=\"") else { return line }
        let after = r.upperBound
        guard let endQ = line[after...].firstIndex(of: "\"") else { return line }
        let raw = String(line[after..<endQ])
        guard let abs = URL(string: raw, relativeTo: baseURL)?.absoluteString else { return line }
        return String(line[..<after]) + abs + String(line[endQ...])
    }
}
