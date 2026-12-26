import SwiftUI
import ImageIO
import TVCore

/// R46: the full-screen picture viewer for image sources (500px and kin, and
/// any source whose play address is an image file). One episode is one photo:
/// iOS swipes Left/Right, tvOS presses Left/Right, the counter shows
/// 第几张/总数， Back/close leaves. Stepping goes through the store's normal
/// episode selection, so an episode that still needs `playerContent` to
/// resolve its image link works exactly like a direct link. Video playback,
/// 刷视频 and the transport bar never see an image channel: `PlaybackView`
/// hands it here before any of that starts.
struct ImageViewerView: View {
    let channel: Channel
    @Environment(Store.self) private var store
    @Environment(\.dismiss) private var dismiss
    @State private var image: CGImage?
    @State private var failed = false
    @State private var dragOffset: CGFloat = 0
    #if os(tvOS)
    @FocusState private var focused: Bool
    #endif

    /// The episodes of the line playing, in order; just this picture when the
    /// channel has no catalog behind it (a live/direct image link).
    private var episodes: [Episode] {
        guard let catalog = store.catalog(for: channel), let context = channel.historyContext else { return [] }
        let line = catalog.video.episodes.filter { $0.flag == context.episodeFlag }
        return line.isEmpty ? catalog.video.episodes : line
    }
    private var index: Int {
        guard let context = channel.historyContext,
              let place = episodes.firstIndex(where: { $0.id == context.episodeID }) else { return 0 }
        return place
    }
    private var total: Int { max(episodes.count, 1) }
    private var resolving: Bool { store.resolvingEpisode != nil }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let image {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .offset(x: dragOffset)
            } else if failed {
                VStack(spacing: 16) {
                    Image(systemName: "photo").font(.largeTitle)
                    Text(L10n.text("This picture couldn't load. Swipe or press Left/Right for another."))
                        .multilineTextAlignment(.center)
                }
                .foregroundStyle(.white)
                .padding(40)
            } else {
                ProgressView().controlSize(.large).tint(.white)
            }
            if resolving {
                ProgressView().controlSize(.large).tint(.white)
            }
            chrome
        }
        .accessibilityIdentifier("imageViewer")
        .task(id: channel.url) { await load() }
        #if os(iOS)
        .gesture(DragGesture(minimumDistance: 24)
            .onChanged { dragOffset = $0.translation.width }
            .onEnded { value in
                dragOffset = 0
                if value.translation.width < -50 { step(1) }
                else if value.translation.width > 50 { step(-1) }
            })
        #endif
        #if os(tvOS)
        .focusable()
        .focused($focused)
        .onMoveCommand { direction in
            switch direction {
            case .left: step(-1)
            case .right: step(1)
            default: break
            }
        }
        .onExitCommand { dismiss() }
        .task {
            try? await Task.sleep(for: .milliseconds(300))
            focused = true
        }
        #endif
    }

    private var chrome: some View {
        VStack {
            HStack(alignment: .center, spacing: 16) {
                Button { dismiss() } label: {
                    Image(systemName: "xmark")
                        .font(.headline.weight(.semibold))
                        .frame(width: 44, height: 44)
                        .background(.black.opacity(0.45), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L10n.text("Close"))
                .accessibilityIdentifier("imageViewer.close")
                Spacer()
                Text("\(index + 1) / \(total)")
                    .font(.headline.monospacedDigit())
                    .padding(.horizontal, 14).padding(.vertical, 7)
                    .background(.black.opacity(0.45), in: Capsule())
                    .accessibilityIdentifier("imageViewer.counter")
            }
            Spacer()
            HStack(alignment: .bottom, spacing: 16) {
                Text(channel.name)
                    .font(.headline)
                    .lineLimit(2)
                    .shadow(color: .black.opacity(0.8), radius: 4, y: 1)
                Spacer()
                #if !os(tvOS)
                stepButton("chevron.left", label: "Previous picture", delta: -1, enabled: true)
                stepButton("chevron.right", label: "Next picture", delta: 1, enabled: true)
                #endif
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 24)
        .padding(.vertical, 18)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func stepButton(_ symbol: String, label: String, delta: Int, enabled: Bool) -> some View {
        Button { step(delta) } label: {
            Image(systemName: symbol)
                .font(.headline.weight(.semibold))
                .frame(width: 44, height: 44)
                .background(.black.opacity(0.45), in: Circle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.35)
        .accessibilityLabel(L10n.text(label))
    }

    private func step(_ delta: Int) {
        // R55: photos of this detail first, then the neighbouring list item —
        // a single-photo detail (500px) swipes through the whole list.
        guard !resolving else { return }
        store.stepImage(delta, from: channel)
    }

    private func load() async {
        image = nil
        failed = false
        var request = URLRequest(url: channel.url)
        for (key, value) in channel.headers { request.setValue(value, forHTTPHeaderField: key) }
        request.timeoutInterval = 30
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                failed = true
                return
            }
            // Decode at display size, not poster size: a 2048px photo on a TV
            // must stay sharp (the poster cache thumbnails to 720px).
            let decoded = await Task.detached(priority: .userInitiated) { () -> CGImage? in
                guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
                return CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 2560,
                ] as CFDictionary)
            }.value
            guard !Task.isCancelled else { return }
            if let decoded { image = decoded } else { failed = true }
        } catch {
            if !Task.isCancelled { failed = true }
        }
    }
}
