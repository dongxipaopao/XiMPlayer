import Foundation

/// How long playback may sit at one position with no error before the episode opens again where it was (T490).
/// A Quark download that kept its bytes coming while the picture froze at 1 h 48 m never tripped the byte watch
/// (`SilentStall`): the player said it was retrying forever. 45 seconds unless changed in Settings.
public enum ProgressStallLimit {
    public static let key = "player.progressStallSeconds"
    public static let standard = 45.0
    public static let choices: [Double] = [15, 30, 45, 60, 90, 120]

    /// The chosen wait; a stored value that isn't one of the choices is the standard 45 seconds.
    public static func seconds(_ stored: Double) -> Double { choices.contains(stored) ? stored : standard }
}

/// A player stuck at one position while it says it is playing or waiting for data, with nothing failing to say
/// so (T490). Fed once a second, this fires when the position hasn't moved `progress` over `limit` seconds; the
/// player then opens the episode again where it was, counted with the dropped-connection reopenings, and tries
/// the next line or source once those are used up.
public struct ProgressStall: Sendable, Equatable {
    /// Movement that counts as playing on: half a second of the video.
    public static let progress: Double = 0.5

    private var since: TimeInterval?
    private var position = 0.0

    public init() {}

    /// Whether playback has sat at `position` for `limit` seconds while `active` (ready, not paused, not
    /// mid-resume, not loading). True once per stall: the count starts again after it, so a line that keeps
    /// freezing is reopened as often as the recovery chain allows, no more.
    public mutating func update(active: Bool, position: Double, limit: TimeInterval, now: TimeInterval) -> Bool {
        guard active, position.isFinite else { since = nil; return false }
        if let start = since, abs(position - self.position) < Self.progress {
            guard now - start >= limit else { return false }
            since = nil
            return true
        }
        since = now
        self.position = position
        return false
    }

    /// Forgets the wait (a new item, a reopening).
    public mutating func reset() { since = nil }
}
