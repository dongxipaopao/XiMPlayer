import Foundation

/// What the player's info panel shows (Settings → Show Video Info, off by default): the picture, the sound and the
/// stream's rate, one line each, from what AVFoundation reports about the playing item; and the short tags over the
/// seek bar (`badges`), which show with the controls. Only the wording lives here; the app reads the values.
public struct PlaybackInfo: Equatable, Sendable {
    public static let key = "showsPlaybackInfo"

    /// The picture's display size in pixels.
    public var width = 0
    public var height = 0
    public var frameRate: Double?
    /// The video format's four-character code ('hvc1', 'avc1', …).
    public var videoCodec: UInt32?
    /// The video's transfer function (kCMFormatDescriptionExtension_TransferFunction), which tells HDR apart.
    public var transferFunction: String?
    public var audioCodec: UInt32?
    public var sampleRate: Double?
    public var channels: Int?
    /// Bits per colour component the picture declares (8, 10), when the format says.
    public var bitDepth: Int?
    /// What the stream plays at, in bits per second.
    public var bitrate: Double?
    /// What arrives over the network, in bytes per second.
    public var download: Double?
    /// The Dolby Vision profile the playing picture carries (its dvcC/dvvC box: 5, 8, …), else nil.
    public var dolbyVisionProfile: Int?
    /// The source's Dolby Vision profile when the repackager served its picture without it or as another profile:
    /// profile 7's two layers, which Apple devices don't decode, play as profile 8.1 (the base layer and Dolby's
    /// metadata), or as their HDR10 base when the picture is converted.
    public var droppedDolbyVisionProfile: Int?
    /// Dolby Vision 7's enhancement layer, "FEL" (full: a residual the base layer lacks) or "MEL" (minimal), as the
    /// source's first RPU says; nil for other profiles or when unknown.
    public var dolbyVisionLayer: String?
    /// Both of Dolby Vision 7's layers are composed into the picture while it is repackaged (`DolbyVisionFEL`), not
    /// just its base layer played. Only then may the tags say "DV P7 FEL" without an arrow.
    public var dolbyVisionComposed = false
    /// The composed picture is tone mapped to SDR (a screen that shows no HDR): "DV P7 FEL→SDR", not "DV P7 FEL".
    public var dolbyVisionComposedToSDR = false
    /// Whether this device decodes the video's format in hardware; nil when unknown.
    public var hardwareDecoding: Bool?

    public init() {}

    public var isEmpty: Bool { video == nil && audio == nil && network() == nil }

    /// "HEVC · 3840×2160 · 23.98 fps · HDR10"
    public var video: String? {
        var parts: [String] = []
        var codec = videoCodec.map(Self.videoName)
        // Profile 8 rides on an hvc1 entry: its HDR10 base layer plus Dolby Vision's box. Profile 7 says what became
        // of its two layers: "Dolby Vision 7 FEL (HEVC)" composed, "Dolby Vision 7 FEL→8.1 (HEVC)", "…→HDR10 (HEVC)".
        if let vision = dolbyVision, let name = codec {
            let base = name.hasPrefix("Dolby Vision (") ? String(name.dropFirst("Dolby Vision (".count).dropLast()) : name
            codec = "Dolby Vision \(vision.long) (\(base))"
        }
        if let codec { parts.append(codec) }
        if width > 0, height > 0 { parts.append("\(width)×\(height)") }
        if let frameRate, frameRate.isFinite, frameRate > 0 { parts.append(Self.number(frameRate, digits: 2) + " fps") }
        // Dolby Vision names itself; its base layer's transfer function would only repeat it.
        if codec?.hasPrefix("Dolby Vision") != true, let range = transferFunction.flatMap(Self.dynamicRange) { parts.append(range) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// "AAC · 48 kHz · 2.0"
    public var audio: String? {
        var parts: [String] = []
        if let audioCodec { parts.append(Self.audioName(audioCodec)) }
        if let sampleRate, sampleRate.isFinite, sampleRate > 0 { parts.append(Self.number(sampleRate / 1000, digits: 1) + " kHz") }
        if let channels, channels > 0 { parts.append(Self.layout(channels)) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// "Bitrate 4.2 Mb/s · Download 1.3 MB/s"
    public func network(language: String? = nil) -> String? {
        var parts: [String] = []
        if let bitrate, bitrate.isFinite, bitrate > 0 { parts.append(L10n.text("Bitrate %@", Self.bits(bitrate), language: language)) }
        if let download, download.isFinite, download >= 0, bitrate != nil || download > 0 {
            parts.append(L10n.text("Download %@", Self.bytes(download), language: language))
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// The tags over the seek bar, in MiraPlay's order: the video's range, its format, its size, its frame
    /// rate and its bitrate. ["DV P8", "H265", "4K", "24FPS", "25Mbps"];
    /// profile 7 composed from both layers "DV P7 FEL", played as 8.1 "DV P7 FEL→P8.1", as its HDR10 base
    /// "DV P7 FEL→HDR10", converted to SDR "DV P7 FEL→SDR".
    public var badges: [String] { taggedBadges.map(\.text) }

    /// What a tag tells, for its colour (the groups of the badge style the user supplied: resolution, HDR / Dolby Vision,
    /// video codec, frame rate; the stream's bitrate and the measured speed have no group and stay neutral).
    public enum BadgeKind: String, Sendable { case range, codec, size, rate, bitrate, speed }

    public var taggedBadges: [(text: String, kind: BadgeKind)] {
        var tags: [(text: String, kind: BadgeKind)] = []
        let code = videoCodec.map(Self.fourCC)
        if let vision = dolbyVision { tags.append((vision.short, .range)) }
        else if let code, Self.dolbyVision.contains(code) { tags.append(("DV", .range)) }
        else if let range = transferFunction.flatMap(Self.dynamicRange) { tags.append((range, .range)) }
        if let code, let short = Self.shortVideoName(code) { tags.append((short, .codec)) }
        if let size = Self.sizeName(width: width, height: height) { tags.append((size, .size)) }
        if let frameRate, frameRate.isFinite, frameRate > 0 {
            tags.append(("\(Self.roundedRate(frameRate))FPS", .rate))
        }
        if let bitrate, bitrate.isFinite, bitrate > 0 { tags.append((Self.shortBits(bitrate), .bitrate)) }
        // Last: the measured network speed, in bytes (MB/s), with an arrow so it never reads as the stream's bitrate
        // (bits, Mbps). Only a measured, positive transfer shows; nothing otherwise.
        if let speed = speedBadge { tags.append((speed, .speed)) }
        return tags
    }

    /// What the tags (`short`) and the panel (`long`, after "Dolby Vision ") say of the picture's Dolby Vision: the
    /// profile it plays as, and for profile 7 its enhancement layer and what became of it. Both layers composed and
    /// shown in HDR: "DV P7 FEL"; composed and tone mapped for an SDR screen, or the base layer alone converted:
    /// "DV P7 FEL→SDR"; made 8.1 (the base layer and the converted RPU): "DV P7 FEL→P8.1"; the base layer alone in
    /// HDR: "DV P7 FEL→HDR10". The arrow is the truth of the path: no arrow only where both layers are in the
    /// picture as HDR. Nil without Dolby Vision, or with a Dolby Vision entry that names no profile ("DV").
    var dolbyVision: (short: String, long: String)? {
        let layer = dolbyVisionLayer.map { " " + $0 } ?? ""
        let range = transferFunction.flatMap(Self.dynamicRange)
        if dolbyVisionComposed, let source = droppedDolbyVisionProfile ?? dolbyVisionProfile {
            // Composed, then tone mapped to SDR: the layers are in the picture, the range is not Dolby Vision's.
            if dolbyVisionComposedToSDR { return ("DV P\(source)\(layer)→SDR", "\(source)\(layer)→SDR") }
            return ("DV P\(source)\(layer)", "\(source)\(layer)")
        }
        if let dolbyVisionProfile, let source = droppedDolbyVisionProfile, source != dolbyVisionProfile {
            return ("DV P\(source)\(layer)→P\(dolbyVisionProfile).1", "\(source)\(layer)→\(dolbyVisionProfile).1")
        }
        if let dolbyVisionProfile { return ("DV P\(dolbyVisionProfile)\(layer)", "\(dolbyVisionProfile)\(layer)") }
        if let source = droppedDolbyVisionProfile, let range {
            return ("DV P\(source)\(layer)→" + range, "\(source)\(layer)→" + range)
        }
        // Its base layer converted to SDR (a screen without HDR).
        if let source = droppedDolbyVisionProfile, videoCodec != nil {
            return ("DV P\(source)\(layer)→SDR", "\(source)\(layer)→SDR")
        }
        return nil
    }

    /// The id of the user's badge set (badges-mono.json) whose picture shows this tag, by the tag's name: 4K, HEVC,
    /// DV P8, HDR10, 60FPS … Nil for a tag the set has no badge for (24FPS, the bitrate, the speed): the player draws
    /// those as text in the same frame.
    public static func badgeImageID(_ tag: String) -> String? {
        let fixed: [String: String] = [
            "4K": "r4", "1080P": "r1", "720P": "r7", "8K": "res-8k", "2K": "res-1440",
            "DV P5": "custom_dolby-vision-p5", "DV P7": "custom_dolby-vision-p7", "DV P8": "custom_dolby-vision-p8",
            "DV": "custom_dolby-vision_8", "HDR10+": "custom_hdr10-plus_9", "HDR10": "custom_hdr10_10", "HDR": "custom_hdr_11",
            "SDR": "custom_sdr_12", "HLG": "video-hlg",
            "H265": "custom_hevc_15", "H264": "custom_avc_16", "AV1": "f9", "VP9": "codec-vp9", "MPEG2": "codec-mpeg2",
            "50FPS": "fps-50", "60FPS": "fps-60", "120FPS": "fps-120",
        ]
        if let id = fixed[tag] { return id }
        // "DV P7 FEL", "DV P7 FEL→P8.1" and the rest of profile 7's tags take its picture, as do profile 8's and 5's.
        if tag.hasPrefix("DV P7") { return fixed["DV P7"] }
        if tag.hasPrefix("DV P8") { return fixed["DV P8"] }
        if tag.hasPrefix("DV P5") { return fixed["DV P5"] }
        // 480P, 576P and the smaller sizes are the set's one SD badge.
        if tag.hasSuffix("P"), let lines = Int(tag.dropLast()), lines > 0, lines <= 576 { return "res-sd" }
        return nil
    }

    /// "↓2.4MB/s", "↓850KB/s": what arrives over the network now; nil when nothing was measured.
    public var speedBadge: String? {
        guard let download, download.isFinite, download > 0 else { return nil }
        if download < 1_000_000 { return "↓\(max(1, Int((download / 1000).rounded())))KB/s" }
        return "↓" + Self.number(download / 1_000_000, digits: download < 10_000_000 ? 1 : 0) + "MB/s"
    }

    /// 850Kbps, 2.5Mbps, 25Mbps.
    static func shortBits(_ perSecond: Double) -> String {
        if perSecond < 1_000_000 { return "\(Int((perSecond / 1000).rounded()))Kbps" }
        return number(perSecond / 1_000_000, digits: perSecond < 10_000_000 ? 1 : 0) + "Mbps"
    }

    /// The profile in a Dolby Vision configuration box's payload (dvcC, dvvC, dvwC): 7 bits after the version.
    public static func dolbyVisionProfile(config: Data) -> Int? {
        let bytes = [UInt8](config)
        guard bytes.count >= 4 else { return nil }
        return Int(bytes[2] >> 1)
    }

    static let dolbyVision: Set<String> = ["dvh1", "dvhe", "dva1", "dvav", "dav1"]

    /// The codec as players' tags write it: H264, H265, AV1. Dolby Vision is its base layer's codec, with a DV tag.
    static func shortVideoName(_ code: String) -> String? {
        switch code {
        case "avc1", "avc3", "dva1", "dvav": "H264"
        case "hvc1", "hev1", "dvh1", "dvhe": "H265"
        case "av01", "dav1": "AV1"
        case "vp08": "VP8"
        case "vp09": "VP9"
        case "mp4v": "MPEG4"
        case "mp2v", "mpg2": "MPEG2"
        case "apcn", "apch", "apcs", "apco", "ap4h", "ap4x": "ProRes"
        default: code.hasPrefix("0x") ? nil : code.trimmingCharacters(in: .whitespaces).uppercased()
        }
    }

    /// 4K, 2K, 1080P, 720P, else the height: by the longer side too, so a 3840×1600 film is 4K, not "1600P".
    static func sizeName(width: Int, height: Int) -> String? {
        guard width > 0, height > 0 else { return nil }
        let long = max(width, height), short = min(width, height)
        if long >= 3200 || short >= 2000 { return "4K" }
        if long >= 2300 || short >= 1300 { return "2K" }
        if long >= 1700 || short >= 1000 { return "1080P" }
        if long >= 1100 || short >= 700 { return "720P" }
        return "\(short)P"
    }

    /// 23.976 → 24, 29.97 → 30, 59.94 → 60.
    static func roundedRate(_ rate: Double) -> Int { Int(rate.rounded()) }

    // MARK: Names

    public static func videoName(_ code: UInt32) -> String {
        switch fourCC(code) {
        case "avc1", "avc3": "H.264"
        case "hvc1", "hev1": "HEVC"
        case "dvh1", "dvhe": "Dolby Vision (HEVC)"
        case "dva1", "dvav": "Dolby Vision (H.264)"
        case "dav1": "Dolby Vision (AV1)"
        case "av01": "AV1"
        case "vp08": "VP8"
        case "vp09": "VP9"
        case "mp4v": "MPEG-4"
        case "mp2v", "mpg2": "MPEG-2"
        case "jpeg", "mjpa", "mjpb": "Motion JPEG"
        case "apcn", "apch", "apcs", "apco", "ap4h", "ap4x": "ProRes"
        case let other: other.hasPrefix("0x") ? other : other.trimmingCharacters(in: .whitespaces).uppercased()
        }
    }

    public static func audioName(_ code: UInt32) -> String {
        switch fourCC(code) {
        case "aac ", "mp4a": "AAC"
        case "aach": "HE-AAC"
        case "aacp": "HE-AAC v2"
        case "aacl": "AAC-LD"
        case "aace": "AAC-ELD"
        case "ac-3": "Dolby Digital"
        case "ec-3": "Dolby Digital Plus"
        case "ac-4": "Dolby AC-4"
        case ".mp3": "MP3"
        case ".mp2": "MP2"
        case "alac": "ALAC"
        case "flac", "fLaC": "FLAC"
        case "opus": "Opus"
        case "lpcm": "PCM"
        case let other: other.hasPrefix("0x") ? other : other.trimmingCharacters(in: CharacterSet(charactersIn: " .")).uppercased()
        }
    }

    /// HDR10 for PQ, HLG; nothing for standard range.
    public static func dynamicRange(_ transferFunction: String) -> String? {
        switch transferFunction {
        case "SMPTE_ST_2084_PQ": "HDR10"
        case "ITU_R_2100_HLG": "HLG"
        default: nil
        }
    }

    static func layout(_ channels: Int) -> String {
        switch channels {
        case 1: "1.0"
        case 2: "2.0"
        case 6: "5.1"
        case 8: "7.1"
        default: "\(channels) ch"
        }
    }

    /// The short card that shows over the picture for a few seconds when playback starts: the size and range, the
    /// codec with its depth and the bitrate, and the sound. No frame rate. Nil until the picture's size is known.
    public struct StartBadge: Equatable, Sendable {
        public var resolution: String
        public var range: String
        public var rangeKind: String
        public var detail: String
        public var audio: String?
        public var channels: String?
    }

    public var startBadge: StartBadge? {
        guard let size = Self.sizeName(width: width, height: height) else { return nil }
        let code = videoCodec.map(Self.fourCC)
        let range: String, kind: String
        // Dolby Vision only where it is in the picture as such: composed from both layers, or a profile the picture
        // itself carries (8.1 included). A base layer alone shows as the HDR10 or SDR it is.
        if (dolbyVisionComposed && !dolbyVisionComposedToSDR) || dolbyVisionProfile != nil
            || (code.map { Self.dolbyVision.contains($0) } ?? false) { range = "Dolby Vision"; kind = "dv" }
        else if let hdr = transferFunction.flatMap(Self.dynamicRange) { range = hdr; kind = hdr == "HLG" ? "hlg" : "hdr" }
        else { range = "SDR"; kind = "sdr" }
        let resolution = size.hasSuffix("P") ? String(size.dropLast()) + "p" : size
        var codecText = code.flatMap(Self.baseVideoName)
        let depth = bitDepth ?? (kind == "sdr" ? nil : 10)
        if let depth, codecText != nil { codecText! += " \(depth)bit" }
        var parts: [String] = []
        if let codecText { parts.append(codecText) }
        if let bitrate, bitrate.isFinite, bitrate > 0 {
            parts.append(bitrate < 1_000_000 ? "\(Int((bitrate / 1000).rounded())) Kbps" : Self.number(bitrate / 1_000_000, digits: bitrate < 10_000_000 ? 1 : 0) + " Mbps")
        }
        let sound = audioCodec.map { Self.shortAudioName(Self.fourCC($0)) }
        return StartBadge(resolution: resolution, range: range, rangeKind: kind, detail: parts.joined(separator: " · "),
                          audio: sound, channels: channels.flatMap { $0 > 0 ? Self.layout($0) : nil })
    }

    static func baseVideoName(_ code: String) -> String? {
        switch code {
        case "avc1", "avc3", "dva1", "dvav": "H.264"
        case "hvc1", "hev1", "dvh1", "dvhe": "HEVC"
        case "av01", "dav1": "AV1"
        case "vp09": "VP9"
        case "mp4v": "MPEG-4"
        case "mp2v", "mpg2": "MPEG-2"
        case "apcn", "apch", "apcs", "apco", "ap4h", "ap4x": "ProRes"
        default: code.hasPrefix("0x") ? nil : code.trimmingCharacters(in: .whitespaces).uppercased()
        }
    }

    static func shortAudioName(_ code: String) -> String {
        switch code {
        case "ac-3": "DD"
        case "ec-3": "DD+"
        case "dtsc", "dtsh", "dtsl", "dtse": "DTS"
        case "aac ", "mp4a", "aach", "aacp": "AAC"
        default: audioName(fourCCValue(code))
        }
    }

    static func fourCCValue(_ text: String) -> UInt32 { text.utf8.prefix(4).reduce(0) { $0 << 8 | UInt32($1) } }

    /// 850 kb/s, 4.2 Mb/s, 120 Mb/s.
    static func bits(_ perSecond: Double) -> String {
        perSecond < 1_000_000 ? "\(Int((perSecond / 1000).rounded())) kb/s" : number(perSecond / 1_000_000, digits: perSecond < 100_000_000 ? 1 : 0) + " Mb/s"
    }

    /// 0 KB/s, 640 KB/s, 1.3 MB/s.
    static func bytes(_ perSecond: Double) -> String {
        perSecond < 1_000_000 ? "\(Int((perSecond / 1000).rounded())) KB/s" : number(perSecond / 1_000_000, digits: perSecond < 100_000_000 ? 1 : 0) + " MB/s"
    }

    /// At most `digits` decimals, trailing zeros dropped: 25, 23.98, 29.97, 44.1.
    static func number(_ value: Double, digits: Int) -> String {
        var text = String(format: "%.\(digits)f", locale: Locale(identifier: "en_US_POSIX"), value)
        if text.contains(".") {
            while text.hasSuffix("0") { text.removeLast() }
            if text.hasSuffix(".") { text.removeLast() }
        }
        return text
    }

    static func fourCC(_ code: UInt32) -> String {
        let bytes = [24, 16, 8, 0].map { UInt8((code >> UInt32($0)) & 0xFF) }
        guard bytes.allSatisfy({ (32..<127).contains($0) }) else { return String(format: "0x%08X", code) }
        return String(decoding: bytes, as: UTF8.self)
    }
}
