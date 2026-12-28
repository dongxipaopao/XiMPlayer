import Foundation

/// How long an HLS stream that plays sound with no drawn frame is left alone before it is repackaged, in half-second
/// checks. A 4K HEVC stream can start its sound seconds before its first frame (the picture is often there a moment
/// later), so the wait matches the six seconds `PictureWaitBudget` gives a listed HEVC picture. Pure state, so tests
/// drive it without a player.
public struct SegmentedPictureWatch {
    public enum Outcome: Equatable, Sendable {
        /// Nothing decided: keep watching.
        case waiting
        /// Frames are drawn, or the picture is one that plays as it is: stop watching.
        case accepted
        /// Sound has played the whole wait with no drawn frame.
        case repackage
    }

    /// 12 x 500ms = 6s of playback with no drawn frame.
    public static let playChecks = 12

    /// 8 x 500ms = 4s when the listed picture is known to be HEVC (R76):
    /// HEVC in MPEG-TS never draws in AVPlayer, so the full six seconds
    /// were sound alone before the repackage even started; a picture
    /// whose codec is not known yet keeps the full wait, as a slow 4K
    /// first frame can still land inside it.
    public static let hevcPlayChecks = 8

    public private(set) var played = 0

    /// R93: whether a frame is really being drawn. The layer reporting
    /// ready-for-display is not proof for a picture known to be HEVC:
    /// HEVC in MPEG-TS (the alb4k F1 UHD channel, 2026-12-28) lists,
    /// downloads at full bitrate and readies the layer with a black
    /// frame, so counting the layer accepted a black screen for good
    /// and the repackager never ran. Only the frame rate counts then;
    /// for any other (or not yet known) codec the layer still counts,
    /// as a covered/PiP layer reports no frame rate for a real picture.
    public static func frameDrawn(frameRate: Double, layerReady: Bool, listedHEVC: Bool?) -> Bool {
        frameRate > 0 || (layerReady && listedHEVC != true)
    }

    public init() {}

    /// One check. `playing` follows the player's time control; a pause or a stall starts the count again.
    /// `frameDrawn` is the frame-rate signal. `playsAsListed` is a listed picture that isn't HEVC (it plays, as before #585).
    public mutating func check(playing: Bool, frameDrawn: Bool, playsAsListed: Bool,
                               limit: Int = SegmentedPictureWatch.playChecks) -> Outcome {
        if frameDrawn || playsAsListed { return .accepted }
        guard playing else { played = 0; return .waiting }
        played += 1
        return played >= limit ? .repackage : .waiting
    }
}
