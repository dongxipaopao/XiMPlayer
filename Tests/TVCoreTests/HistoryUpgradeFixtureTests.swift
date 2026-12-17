import Foundation
import Testing
@testable import TVCore

// T466 follow-up, a one-time fixture for #1719's stray Picture in Picture writes: rows the floating
// player wrote into the main profile's history before the fix must still be there after the app
// updates. The fix (Store.openProfile ends the floating session) only stops new stray writes; no
// code path deletes or migrates old rows, so cleaning them is a manual, per-row decision.
@Suite(.serialized) struct HistoryUpgradeFixtureTests {
    @MainActor private func context(_ video: String, _ episode: String) -> PlaybackHistoryContext {
        PlaybackHistoryContext(origin: URL(string: "https://example.com/sub.json")!, sourceKey: "source",
                               sourceName: "Source", videoID: video, videoName: video,
                               episodeID: episode, episodeName: "第" + episode + "集", episodeFlag: "line")
    }

    @MainActor private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @MainActor @Test func upgradeKeepsStrayRowsWrittenBeforeTheFix() throws {
        let mainFile = try directory().appending(path: "playback-history-v1.json")
        let profileFile = try directory().appending(path: "playback-history-v1.json")
        defer {
            try? FileManager.default.removeItem(at: mainFile.deletingLastPathComponent())
            try? FileManager.default.removeItem(at: profileFile.deletingLastPathComponent())
        }
        // Before the fix: a floating session of the second profile's video, left afloat over the
        // switch, recorded it into the MAIN profile's history file alongside the main profile's own rows.
        let main = PlaybackHistory(file: mainFile)
        main.record(context("主用户的剧", "1"), position: 30, duration: 100)
        main.record(context("悬浮窗里的剧", "5"), position: 42, duration: 100)
        // The second profile's own file holds its normal copy of the same video: same name, both kept.
        let other = PlaybackHistory(file: profileFile)
        other.record(context("悬浮窗里的剧", "5"), position: 42, duration: 100)

        // Updating the app and opening both profiles' histories means loading both files again.
        let upgradedMain = PlaybackHistory(file: mainFile)
        let upgradedOther = PlaybackHistory(file: profileFile)
        #expect(upgradedMain.entries.count == 2)
        #expect(upgradedMain.entries.contains { $0.context.videoName == "悬浮窗里的剧" && $0.context.episodeID == "5" },
                "the stray row written before the fix survives the upgrade")
        #expect(upgradedMain.entries.contains { $0.context.videoName == "主用户的剧" })
        #expect(upgradedOther.entries.count == 1)

        // After the switch the active profile writes only to its own file; the main file stays
        // byte-identical, so no new stray row can appear in it anymore.
        let before = try Data(contentsOf: mainFile)
        upgradedOther.record(context("另一部剧", "2"), position: 10, duration: 100)
        #expect(try Data(contentsOf: mainFile) == before, "the other profile's writes never touch the main file")
        #expect(upgradedMain.entries.count == 2)
    }
}
