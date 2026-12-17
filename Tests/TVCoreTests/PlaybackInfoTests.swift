import Foundation
import Testing
@testable import TVCore

private func code(_ text: String) -> UInt32 { text.utf8.reduce(0) { $0 << 8 | UInt32($1) } }

@Test func videoInfoNamesTheFormatSizeRateAndRange() {
    var info = PlaybackInfo()
    #expect(info.video == nil && info.audio == nil && info.network(language: "en") == nil && info.isEmpty)
    info.videoCodec = code("hvc1"); info.width = 3840; info.height = 2160; info.frameRate = 23.976
    info.transferFunction = "SMPTE_ST_2084_PQ"
    #expect(info.video == "HEVC · 3840×2160 · 23.98 fps · HDR10")
    info.videoCodec = code("dvh1")
    #expect(info.video == "Dolby Vision (HEVC) · 3840×2160 · 23.98 fps")
    info.videoCodec = code("avc1"); info.width = 1920; info.height = 1080; info.frameRate = 25; info.transferFunction = "ITU_R_709_2"
    #expect(info.video == "H.264 · 1920×1080 · 25 fps")
    info.transferFunction = "ITU_R_2100_HLG"; info.frameRate = 0
    #expect(info.video == "H.264 · 1920×1080 · HLG")
    info.videoCodec = nil; info.transferFunction = nil; info.frameRate = .nan
    #expect(info.video == "1920×1080")
    #expect(PlaybackInfo.videoName(code("xyz ")) == "XYZ")
    #expect(PlaybackInfo.videoName(0x0000_0001) == "0x00000001")
}

@Test func audioInfoNamesTheCodecRateAndChannels() {
    var info = PlaybackInfo()
    info.audioCodec = code("aac "); info.sampleRate = 48_000; info.channels = 2
    #expect(info.audio == "AAC · 48 kHz · 2.0")
    info.audioCodec = code("ec-3"); info.sampleRate = 44_100; info.channels = 6
    #expect(info.audio == "Dolby Digital Plus · 44.1 kHz · 5.1")
    info.audioCodec = code(".mp3"); info.sampleRate = nil; info.channels = 3
    #expect(info.audio == "MP3 · 3 ch")
}

@Test func networkInfoShowsTheBitrateAndDownloadSpeed() {
    var info = PlaybackInfo()
    info.bitrate = 4_230_000; info.download = 1_310_000
    #expect(info.network(language: "en") == "Bitrate 4.2 Mb/s · Download 1.3 MB/s")
    #expect(info.network(language: "zh-Hans") == "码率 4.2 Mb/s · 下载 1.3 MB/s")
    info.bitrate = 850_000; info.download = 0
    #expect(info.network(language: "en") == "Bitrate 850 kb/s · Download 0 KB/s")
    info.bitrate = nil
    #expect(info.network(language: "en") == nil)
    info.download = 640_000
    #expect(info.network(language: "en") == "Download 640 KB/s")
    info.bitrate = 120_400_000; info.download = nil
    #expect(info.network(language: "en") == "Bitrate 120 Mb/s")
    for language in L10n.supportedLanguages where language != "en" {
        #expect(L10n.text("Show Video Info", language: language) != "Show Video Info")
        #expect(L10n.text("Bitrate %@", "x", language: language) != "Bitrate x")
        #expect(L10n.text("Download %@", "x", language: language) != "Download x")
    }
}

@Test func badgesShowDecodingFormatRangeSizeAndRate() {
    var info = PlaybackInfo()
    #expect(info.badges.isEmpty)
    info.videoCodec = code("hvc1"); info.width = 1920; info.height = 1080; info.frameRate = 23.976; info.hardwareDecoding = true
    #expect(info.badges == ["H265", "1080P", "24FPS"])
    info.width = 3840; info.height = 1600; info.transferFunction = "SMPTE_ST_2084_PQ"
    #expect(info.badges == ["HDR10", "H265", "4K", "24FPS"])
    // Dolby Vision: a DV tag before its base layer's codec, never HDR10 beside it.
    info.videoCodec = code("dvh1")
    #expect(info.badges == ["DV", "H265", "4K", "24FPS"])
    // Profile 8 rides on hvc1 with Dolby Vision's box; MiraPlay's "HW DV P8 H265 4K 24FPS 25Mbps".
    info.videoCodec = code("hvc1"); info.dolbyVisionProfile = 8; info.bitrate = 25_200_000
    #expect(info.badges == ["DV P8", "H265", "4K", "24FPS", "25Mbps"])
    // Profile 7 served as 8.1.
    info.droppedDolbyVisionProfile = 7
    #expect(info.badges == ["DV P7→P8.1", "H265", "4K", "24FPS", "25Mbps"])
    info.droppedDolbyVisionProfile = nil
    #expect(info.video == "Dolby Vision 8 (HEVC) · 3840×1600 · 23.98 fps")
    // Profile 7 served as its HDR10 base.
    info.dolbyVisionProfile = nil; info.droppedDolbyVisionProfile = 7; info.bitrate = 2_460_000
    #expect(info.badges == ["DV P7→HDR10", "H265", "4K", "24FPS", "2.5Mbps"])
    info.droppedDolbyVisionProfile = nil; info.bitrate = 850_000
    #expect(info.badges.last == "850Kbps")
    info.bitrate = nil
    info.videoCodec = code("av01"); info.hardwareDecoding = false; info.transferFunction = "ITU_R_2100_HLG"
    info.width = 1280; info.height = 720; info.frameRate = 29.97
    // The decode badge went with #T75: range, format, size and rate remain.
    #expect(info.badges == ["HLG", "AV1", "720P", "30FPS"])
    info.frameRate = 60
    #expect(info.badges.last == "60FPS")
    info.videoCodec = code("avc1"); info.hardwareDecoding = nil; info.transferFunction = nil
    info.width = 2560; info.height = 1440; info.frameRate = nil
    #expect(info.badges == ["H264", "2K"])
    // The measured speed closes the row and is not the bitrate; unmeasured or zero shows nothing.
    info.bitrate = 4_000_000
    #expect(info.badges == ["H264", "2K", "4Mbps"])
    info.download = 2_400_000
    #expect(info.badges == ["H264", "2K", "4Mbps", "↓2.4MB/s"])
    info.download = 850_000
    #expect(info.badges.last == "↓850KB/s")
    info.download = 0
    #expect(info.badges == ["H264", "2K", "4Mbps"])
    info.download = nil
    #expect(info.badges.allSatisfy { $0 != "HW" && $0 != "SW" })
    info.bitrate = nil
    info.width = 854; info.height = 480
    #expect(info.badges == ["H264", "480P"])
    // No decoding tag without a video format to tell it from.
    info.videoCodec = nil; info.hardwareDecoding = true
    #expect(info.badges == ["480P"])
}

@Test func dolbyVisionProfileComesFromItsConfigBox() {
    // dvcC payload: version 1.0, then profile (7 bits) and level (6 bits): profile 8, level 6.
    #expect(PlaybackInfo.dolbyVisionProfile(config: Data([1, 0, 0x10, 0x35, 0x10])) == 8)
    #expect(PlaybackInfo.dolbyVisionProfile(config: Data([1, 0, 0x0A, 0x35, 0x10])) == 5)
    #expect(PlaybackInfo.dolbyVisionProfile(config: Data([1, 0, 0x0E, 0x35, 0x10])) == 7)
    #expect(PlaybackInfo.dolbyVisionProfile(config: Data([1, 0])) == nil)
}

@Test func badgeNamesMatchTheSuppliedBadgeSet() {
    #expect(PlaybackInfo.badgeImageID("4K") == "r4")
    #expect(PlaybackInfo.badgeImageID("1080P") == "r1")
    #expect(PlaybackInfo.badgeImageID("480P") == "res-sd")
    #expect(PlaybackInfo.badgeImageID("DV P8") == "custom_dolby-vision-p8")
    #expect(PlaybackInfo.badgeImageID("HDR10") == "custom_hdr10_10")
    #expect(PlaybackInfo.badgeImageID("H265") == "custom_hevc_15")
    #expect(PlaybackInfo.badgeImageID("60FPS") == "fps-60")
    // No picture for these: drawn as text in the same frame.
    #expect(PlaybackInfo.badgeImageID("24FPS") == nil)
    #expect(PlaybackInfo.badgeImageID("4Mbps") == nil)
    #expect(PlaybackInfo.badgeImageID("↓2.4MB/s") == nil)
    #expect(PlaybackInfo.badgeImageID("DV P7→HDR10") == nil)
}

@Test func startBadgeIsShortAndHasNoFrameRate() {
    var info = PlaybackInfo()
    #expect(info.startBadge == nil)
    info.videoCodec = code("hvc1"); info.width = 3840; info.height = 2160; info.frameRate = 23.976
    info.transferFunction = "ITU_R_709_2"; info.bitrate = 11_400_000
    info.audioCodec = code("ac-3"); info.channels = 6
    let sdr = info.startBadge
    #expect(sdr?.resolution == "4K" && sdr?.range == "SDR" && sdr?.audio == "DD" && sdr?.channels == "5.1")
    #expect(sdr?.detail == "HEVC · 11 Mbps")
    info.transferFunction = "SMPTE_ST_2084_PQ"; info.bitDepth = 10
    #expect(info.startBadge?.detail == "HEVC 10bit · 11 Mbps" && info.startBadge?.range == "HDR10")
    info.dolbyVisionProfile = 8
    #expect(info.startBadge?.range == "Dolby Vision")
    info.width = 1920; info.height = 1080; info.audioCodec = code("ec-3")
    #expect(info.startBadge?.resolution == "1080p" && info.startBadge?.audio == "DD+")
}


/// Dolby Vision 7 says which enhancement layer it has (FEL or MEL) and what became of it: both layers composed,
/// made 8.1, its HDR10 base alone, or converted to SDR. No arrow only where both layers are in the picture as HDR.
@Test func dolbyVision7TellsItsLayerAndWhatPlays() {
    var info = PlaybackInfo()
    info.videoCodec = code("hvc1"); info.width = 3840; info.height = 2160; info.frameRate = 23.976
    info.transferFunction = "SMPTE_ST_2084_PQ"
    info.dolbyVisionLayer = "FEL"; info.droppedDolbyVisionProfile = 7
    // The base layer alone in HDR.
    #expect(info.badges == ["DV P7 FEL→HDR10", "H265", "4K", "24FPS"])
    #expect(info.video?.hasPrefix("Dolby Vision 7 FEL→HDR10 (HEVC) · 3840×2160") == true)
    // 8.1: the base layer and the converted RPU.
    info.dolbyVisionProfile = 8
    #expect(info.badges == ["DV P7 FEL→P8.1", "H265", "4K", "24FPS"])
    #expect(info.video == "Dolby Vision 7 FEL→8.1 (HEVC) · 3840×2160 · 23.98 fps")
    // Both layers composed, shown in HDR: no arrow, and no profile 8 picture behind it.
    info.dolbyVisionProfile = nil; info.dolbyVisionComposed = true
    #expect(info.badges == ["DV P7 FEL", "H265", "4K", "24FPS"])
    #expect(info.video == "Dolby Vision 7 FEL (HEVC) · 3840×2160 · 23.98 fps")
    #expect(PlaybackInfo.badgeImageID("DV P7 FEL") == PlaybackInfo.badgeImageID("DV P7"))
    // Composed, then tone mapped for an SDR screen.
    info.dolbyVisionComposedToSDR = true; info.transferFunction = "ITU_R_709_2"
    #expect(info.badges[0] == "DV P7 FEL→SDR")
    info.dolbyVisionComposed = false; info.dolbyVisionComposedToSDR = false
    // The base layer alone converted to SDR.
    #expect(info.badges[0] == "DV P7 FEL→SDR")
    info.transferFunction = "SMPTE_ST_2084_PQ"; info.dolbyVisionProfile = 8; info.dolbyVisionLayer = "MEL"
    #expect(info.badges[0] == "DV P7 MEL→P8.1")
    // A layer that isn't known yet says nothing of it.
    info.dolbyVisionLayer = nil
    #expect(info.badges[0] == "DV P7→P8.1")
}

/// Full Dolby Vision (FEL) is on unless turned off, and composes only profile 7 FEL within its real-time bounds.
@Test func fullDolbyVisionSettingAndConditions() {
    let defaults = UserDefaults(suiteName: "dolby-vision-fel-\(UUID().uuidString)")!
    #expect(DolbyVisionFEL.isOn(defaults))
    defaults.set(false, forKey: DolbyVisionFEL.key)
    #expect(!DolbyVisionFEL.isOn(defaults))
    func can(profile: Int = 7, enhancement: Int = 2, on: Bool = true, hardware: Bool = true,
             width: Int = 3840, height: Int = 2160, rate: Double = 23.976, depth: Int = 10, chroma: Int = 420) -> Bool {
        DolbyVisionFEL.canCompose(profile: profile, enhancement: enhancement, isOn: on, hardwareHEVC: hardware,
                                  width: width, height: height, frameRate: rate, bitDepth: depth, chroma: chroma)
    }
    #expect(can())
    #expect(!can(enhancement: 1) && !can(profile: 8) && !can(on: false) && !can(hardware: false))
    #expect(!can(width: 7680) && !can(rate: 59.94) && !can(depth: 8) && !can(chroma: 422))
    #expect(DolbyVisionSource(profile: 7, enhancement: 2).layer == "FEL")
    #expect(DolbyVisionSource(profile: 7, enhancement: 1).layer == "MEL")
    #expect(DolbyVisionSource(profile: 8, enhancement: 2).layer == nil)
    #expect(DolbyVisionSource.profile(record: Data([1, 0, 0x0E, 0x37, 0x60])) == 7)
}
