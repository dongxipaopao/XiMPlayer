import Foundation
import VideoToolbox

/// A video's Dolby Vision as its file has it (`Remux.dolbyVisionSource`): the profile, and for profile 7 its
/// enhancement layer. Profile 7 (UHD Blu-ray) is an HDR10 base layer, an enhancement layer and an RPU per frame; a
/// full enhancement layer (FEL) adds a residual the base layer lacks, a minimal one (MEL) adds nothing.
public struct DolbyVisionSource: Equatable, Sendable {
    public var profile: Int
    /// "FEL" or "MEL" for profile 7; nil for other profiles, or when the RPU couldn't be read.
    public var layer: String?
    public var isFEL: Bool { layer == "FEL" }

    /// `enhancement` as `TVMStream.doviEnhancement` has it: 2 full, 1 minimal, 0 unknown.
    public init(profile: Int, enhancement: Int) {
        self.profile = profile
        layer = profile == 7 ? [1: "MEL", 2: "FEL"][enhancement] : nil
    }

    /// The profile a Dolby Vision configuration box (`dvcC`, `dvvC`, `dvwC`) declares: its third byte's top seven bits.
    public static func profile(record data: Data) -> Int? {
        guard data.count >= 4 else { return nil }
        return Int(data[data.startIndex + 2] >> 1)
    }
}

/// Settings › Playback › Full Dolby Vision (FEL): Dolby Vision 7 with a full enhancement layer is composed from both
/// layers while the file is repackaged — the base and enhancement layers are decoded, put together by each frame's
/// RPU, and re-encoded as 10-bit BT.2020 PQ (HDR10), or tone mapped to SDR on a screen that shows no HDR. AVPlayer
/// itself never decodes the enhancement layer, so this is the only way the whole picture plays here; it costs a
/// re-encode of the picture. Where the conditions below aren't met (the switch off, no hardware HEVC, a picture too
/// large or too fast to compose in real time), the file plays as it did: profile 8.1, its HDR10 base, or SDR. On
/// unless turned off.
public enum DolbyVisionFEL {
    public static let key = "player.dolbyVisionFEL"

    public static func isOn(_ defaults: UserDefaults = .standard) -> Bool { defaults.object(forKey: key) as? Bool ?? true }

    /// Under the switch in Settings.
    public static var note: String {
        L10n.text("Dolby Vision profile 7 with a full enhancement layer (FEL, the two-layer format of UHD Blu-ray discs) is composed from both layers while it plays, as it was graded, and re-encoded as HDR10 (or SDR on a screen without HDR). Off, or where this device can't compose it in real time, only its base layer plays, as Dolby Vision 8.1.")
    }

    /// Whether this device decodes and encodes HEVC in hardware, which composing both layers in real time needs.
    public static var decodesHEVCInHardware: Bool { VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC) }

    /// Whether a picture can be composed here: profile 7 with a full enhancement layer, the switch on, hardware HEVC,
    /// 10-bit 4:2:0, and no larger or faster than 4K at 30 fps (two decoders, the composer and an encoder at once).
    public static func canCompose(profile: Int, enhancement: Int, isOn: Bool, hardwareHEVC: Bool = decodesHEVCInHardware,
                                  width: Int, height: Int, frameRate: Double, bitDepth: Int, chroma: Int) -> Bool {
        isOn && hardwareHEVC && profile == 7 && enhancement == 2 && bitDepth == 10 && (chroma == 420 || chroma == 0)
            && width > 0 && width <= 3840 && height > 0 && height <= 2160 && (frameRate == 0 || frameRate <= 31)
    }
}
