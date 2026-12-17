import Foundation

/// Full Dolby Vision (profile 7 FEL): the base layer, the enhancement layer's residual and the RPU are composed
/// into the 12-bit picture (`tvm_compose_fel`) and re-encoded as profile 8.1, instead of dropping the enhancement
/// layer as the plain profile 8.1 conversion does. Settings › Playback holds the switch; it starts on.
///
/// Only the decision lives here, so it can be tested without a device: which layer a profile 7 stream carries,
/// and which of the four routes a title takes on this device. The routes degrade in order and never to a black
/// picture: FEL composition, then profile 8.1 (the base layer with Dolby's metadata), then the HDR10 base layer
/// alone, then SDR tone mapping.
public enum DolbyVisionFELSetting {
    public static let key = "dolbyVisionFullEnhancementLayer"

    /// On unless turned off: a stored `false` is the only thing that turns it off.
    public static func isEnabled(defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: key) as? Bool ?? true
    }

    public static func setEnabled(_ enabled: Bool, defaults: UserDefaults = .standard) {
        defaults.set(enabled, forKey: key)
    }

    /// What Settings says under the switch.
    public static var note: String {
        L10n.text("Profile 7 titles with a full enhancement layer (FEL, as on UHD Blu-ray) are composed from both layers, keeping the detail the enhancement layer carries. Picture in Picture and AirPlay are unavailable while one plays. When this device cannot compose it, playback falls back to profile 8.1, then HDR10, then SDR.")
    }
}

/// The enhancement layer a profile 7 stream carries, as the probe of its first access units found it
/// (`tvm_dovi_unit_probe`): a minimal layer (MEL) carries no residual, so profile 8.1 loses nothing; a full
/// layer (FEL) carries the residual only composition keeps. Unknown is a stream whose first units showed no
/// enhancement-layer picture or no readable RPU: it plays as it did before, as profile 8.1.
public enum DolbyVisionLayer: Int, Sendable, Equatable {
    case unknown = 0, minimal = 1, full = 2

    /// From what one access unit showed. A full layer needs both halves: an RPU whose NLQ parameters carry a
    /// residual (not the minimal layer's all-zero ones) and an enhancement-layer picture (a slice inside a
    /// type 63 unit) to take it from. Either alone is not FEL: a dummy type 63 unit, or an FEL RPU whose
    /// enhancement layer never arrives, would compose nothing.
    public static func classify(profile: Int, elPresent: Bool, hasEnhancementSlice: Bool, rpuMinimal: Bool?) -> DolbyVisionLayer {
        guard profile == 7, elPresent else { return .unknown }
        guard let rpuMinimal else { return .unknown }
        if rpuMinimal { return .minimal }
        return hasEnhancementSlice ? .full : .unknown
    }
}

/// Which route a profile 7 title takes, for the player's tags and info panel. Nil for anything that is not a
/// full-enhancement-layer title with the switch on: a MEL title, or one with the switch off, is plain profile
/// 8.1 and says so the way it always has.
public enum DolbyVisionFELRoute: String, Sendable, Equatable {
    /// Both layers composed: the whole picture.
    case composed
    /// The enhancement layer dropped, Dolby's metadata kept.
    case profile81
    /// The HDR10 base layer alone.
    case hdr10
    /// Tone mapped to SDR.
    case sdr

    /// The tag over the seek bar, and the info panel's wording.
    public var label: String {
        switch self {
        case .composed: "DV P7 FEL"
        case .profile81: "FEL→P8.1"
        case .hdr10: "FEL→HDR10"
        case .sdr: "FEL→SDR"
        }
    }

    /// The route decision, in degradation order. `capable` is everything composition needs beyond the switch:
    /// HDR shown, HEVC hardware decode and encode, and the Metal composer. `refused` is composition (or the
    /// composed stream) having failed once this launch, after which titles open on the next route down instead
    /// of failing again. `dolbyVision` is whether profile 8.1 plays here at all (a display with HDR10 but no
    /// Dolby Vision, or one that refused it, goes straight to the HDR10 base).
    public static func decide(enabled: Bool, capable: Bool, refused: Bool, hdr: Bool, dolbyVision: Bool) -> DolbyVisionFELRoute? {
        guard enabled else { return nil }
        if capable, !refused, hdr { return .composed }
        if hdr, dolbyVision { return .profile81 }
        if hdr { return .hdr10 }
        return .sdr
    }
}
