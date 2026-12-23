#if !os(macOS)
import SwiftUI
import TVCore

enum StartBadgeSetting { static let key = "playback.startBadge" }

/// A light frosted card at the top left for a few seconds when a video starts: the size with its range tag, the codec
/// with its depth and the bitrate, and the sound. It takes no focus and no touches, and it fades on its own.
struct PlaybackStartBadge: View {
    let session: PlaybackSession
    let channel: Channel
    @State private var sampler = PlaybackInfoSampler()
    @State private var badge: PlaybackInfo.StartBadge?
    @State private var shown = false
    /// Settings > Show Info Badge at Start (T479): on, it comes at the start of every video; off, never. Its own switch,
    /// apart from Show Video Info, which rules the panel with the controls.
    @AppStorage(StartBadgeSetting.key) private var showsPlaybackInfo = true
    #if os(iOS)
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    /// iPhone landscape (T487): the card sits the same distance from the left and top edges, outside the side safe area.
    private var landscape: Bool { verticalSizeClass == .compact }
    #else
    private var landscape: Bool { false }
    #endif

    var body: some View {
        // A zero-size clear view keeps the stack from being empty: modifiers on a Group with no child (the badge is nil until
        // the picture's size is known) are dropped by SwiftUI, so the task below never began (T482; no log held one
        // "start badge watching" line).
        ZStack(alignment: .topLeading) {
            Color.clear.frame(width: 0, height: 0)
            if showsPlaybackInfo, let badge { card(badge).opacity(shown ? 1 : 0).transition(.opacity) }
        }
        .allowsHitTesting(false)
        #if os(iOS)
        .ignoresSafeArea(.container, edges: landscape ? [.leading, .top] : [])
        #endif
        // Keyed on the video's identity, not the whole channel: the channel value also carries subtitles, skips and the
        // resume position, which change while a video starts, and every change cancelled this task and began it again
        // (T479; the logs of 195 plays held no "shown" line).
        .task(id: channel.id) { await run() }
    }

    /// Reads the playing item until its size, bitrate and sound are known (or a few seconds pass once the size is), shows
    /// the card for three seconds, then fades it. Once per video.
    private func run() async {
        badge = nil; shown = false
        Diagnostics.shared.record(.info, "player", "start badge watching picture=\(session.showsPicture) setting=\(showsPlaybackInfo)")
        var firstSeen: Date?
        var latest: PlaybackInfo.StartBadge?
        let began = Date()
        while !Task.isCancelled, Date().timeIntervalSince(began) < 40 {
            if session.showsPicture, session.error == nil, let info = await sampler.sample(session), let found = info.startBadge {
                latest = found
                firstSeen = firstSeen ?? Date()
                if (info.audioCodec != nil && info.bitrate != nil) || Date().timeIntervalSince(firstSeen ?? Date()) >= 3 { break }
            }
            try? await Task.sleep(for: .milliseconds(500))
        }
        guard !Task.isCancelled, let latest else {
            if Task.isCancelled { Diagnostics.shared.record(.info, "player", "start badge cancelled picture=\(session.showsPicture)") }
            if !Task.isCancelled {
                Diagnostics.shared.record(.info, "player", "start badge not shown: picture=\(session.showsPicture) error=\(session.error != nil)")
            }
            return
        }
        Diagnostics.shared.record(.info, "player", "start badge shown \(latest.resolution) \(latest.range)")
        badge = latest
        withAnimation(.easeOut(duration: 0.4)) { shown = true }
        try? await Task.sleep(for: .seconds(3))
        guard !Task.isCancelled else { return }
        withAnimation(.easeIn(duration: 0.6)) { shown = false }
    }

    private func card(_ badge: PlaybackInfo.StartBadge) -> some View {
        HStack(spacing: Metrics.gap) {
            VStack(alignment: .leading, spacing: Metrics.line) {
                HStack(spacing: Metrics.chipGap) {
                    Text(badge.resolution).font(.system(size: Metrics.big, weight: .bold))
                    Text(badge.range).font(.system(size: Metrics.chip, weight: .bold))
                        .padding(.horizontal, Metrics.chipPad).padding(.vertical, Metrics.chipPad / 3)
                        .background(Capsule().fill(color(badge.rangeKind)))
                }
                if !badge.detail.isEmpty {
                    Text(badge.detail).font(.system(size: Metrics.small, weight: .medium)).opacity(0.9)
                }
            }
            if let audio = badge.audio {
                Rectangle().fill(.white.opacity(0.45)).frame(width: 1, height: Metrics.big * 1.5)
                VStack(alignment: .leading, spacing: Metrics.line) {
                    Text(audio).font(.system(size: Metrics.big * 0.85, weight: .bold))
                    if let channels = badge.channels { Text(channels).font(.system(size: Metrics.small, weight: .medium)).opacity(0.9) }
                }
            }
        }
        .lineLimit(1).fixedSize()
        .foregroundStyle(.white)
        .shadow(color: .black.opacity(0.35), radius: 2, y: 1)
        .padding(.horizontal, Metrics.padX).padding(.vertical, Metrics.padY)
        // A light dark tint under the clear glass keeps the white text readable on a bright picture.
        .background(Color.black.opacity(0.22), in: RoundedRectangle(cornerRadius: Metrics.corner, style: .continuous))
        .modifier(ClearGlass(shape: RoundedRectangle(cornerRadius: Metrics.corner, style: .continuous)))
        .shadow(color: .black.opacity(0.2), radius: 8, y: 2)
        .padding(.leading, landscape ? 20 : Metrics.outerX).padding(.top, landscape ? 20 : Metrics.outerY)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel([badge.resolution, badge.range, badge.detail, badge.audio, badge.channels].compactMap { $0 }.joined(separator: " "))
        .accessibilityIdentifier("player.startBadge")
    }

    private func color(_ kind: String) -> Color {
        switch kind {
        case "dv": Color(red: 0.55, green: 0.30, blue: 0.85)
        case "hdr": Color(red: 0.86, green: 0.55, blue: 0.10)
        case "hlg": Color(red: 0.12, green: 0.62, blue: 0.62)
        default: Color.white.opacity(0.28)
        }
    }

    private enum Metrics {
        #if os(tvOS)
        static let big: CGFloat = 28, chip: CGFloat = 15, small: CGFloat = 16, gap: CGFloat = 16, line: CGFloat = 2, chipGap: CGFloat = 8, chipPad: CGFloat = 9
        static let padX: CGFloat = 20, padY: CGFloat = 10, corner: CGFloat = 22, outerX: CGFloat = 44, outerY: CGFloat = 26
        #else
        static let big: CGFloat = 15, chip: CGFloat = 9, small: CGFloat = 10, gap: CGFloat = 9, line: CGFloat = 1, chipGap: CGFloat = 5, chipPad: CGFloat = 5
        static let padX: CGFloat = 11, padY: CGFloat = 6, corner: CGFloat = 12, outerX: CGFloat = 12, outerY: CGFloat = 8
        #endif
    }
}

/// The clear Liquid Glass variant where the system draws it; elsewhere a light material, thinner than before.
struct ClearGlass: ViewModifier {
    let shape: RoundedRectangle
    func body(content: Content) -> some View {
        if #available(iOS 26, tvOS 26, *), LiquidGlassSupport.current {
            content.glassEffect(.clear, in: shape)
        } else {
            content.background(.ultraThinMaterial.opacity(0.55), in: shape)
        }
    }
}
#endif
