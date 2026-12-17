#if os(tvOS)
import SwiftUI
import TVCore

/// The player's Search Online on Apple TV: the video's title, season and episode (editable with the remote's keyboard
/// or a nearby iPhone's), each source's progress, and the results best first. Choosing one downloads it and shows it.
struct TVSubtitleSearchView: View {
    let subtitles: ExternalSubtitles
    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var season = ""
    @State private var episode = ""

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                Text(L10n.text("Search Subtitles")).font(.title2.weight(.bold))
                TextField(L10n.text("Title"), text: $title).onSubmit(search).autocorrectionDisabled()
                HStack(spacing: 20) {
                    TextField(L10n.text("Season"), text: $season)
                    TextField(L10n.text("Episode"), text: $episode)
                }
                Button(L10n.text("Search"), action: search)
                    .disabled(title.trimmingCharacters(in: .whitespaces).isEmpty)
                results
            }
            .padding(.horizontal, 90).padding(.vertical, 60)
        }
        .background(Color.black.opacity(0.88).ignoresSafeArea())
        .onAppear {
            let hint = subtitles.hint
            title = hint?.title ?? ""
            season = hint?.season.map(String.init) ?? ""
            episode = hint?.episode.map(String.init) ?? ""
            if subtitles.onlineState == .idle || subtitles.onlineState == .noSources { search() }
        }
    }

    @ViewBuilder private var results: some View {
        switch subtitles.onlineState {
        case .idle:
            EmptyView()
        case .noSources:
            VStack(alignment: .leading, spacing: 8) {
                Text(L10n.text("No subtitle sources are on.")).font(.headline)
                Text(SubtitleSourcesView.note).font(.callout).foregroundStyle(.secondary)
            }
        case .searching, .done:
            VStack(alignment: .leading, spacing: 10) {
                ForEach(subtitles.sourceNames, id: \.id) { source in
                    HStack {
                        Text(source.name)
                        Spacer()
                        status(subtitles.online.statuses[source.id])
                    }.font(.callout).foregroundStyle(.secondary)
                }
            }
            if subtitles.online.candidates.isEmpty {
                if subtitles.online.finished { Text(L10n.text("No subtitles found.")).foregroundStyle(.secondary) }
            } else {
                Text(L10n.text("Results")).font(.headline).padding(.top, 8)
                ForEach(subtitles.online.candidates.prefix(40)) { candidate in
                    Button { subtitles.download(candidate); dismiss() } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text(candidate.title).lineLimit(2)
                                Spacer(minLength: 12)
                                if subtitles.selected == candidate.id { Image(systemName: "checkmark") }
                            }
                            Text(([candidate.detail] + candidate.tags).joined(separator: " · ")).font(.callout).foregroundStyle(.secondary).lineLimit(2)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder private func status(_ status: SubtitleSearchProgress.Status?) -> some View {
        switch status {
        case .searching?, nil: ProgressView()
        case .found(let count)?: Text(count == 0 ? L10n.text("None") : L10n.text("%@ found", String(count)))
        case .failed(let error)?: Text(error.localizedDescription).foregroundStyle(.orange).lineLimit(2)
        }
    }

    private func search() {
        let trimmed = title.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        var hint = subtitles.hint ?? SubtitleHint(title: trimmed)
        if hint.title != trimmed { hint.fileName = nil; hint.tmdbID = nil; hint.imdbID = nil }
        hint.title = trimmed
        hint.episode = Int(episode)
        hint.season = Int(season) ?? (hint.episode == nil ? nil : 1)
        subtitles.search(hint)
    }
}
#endif
