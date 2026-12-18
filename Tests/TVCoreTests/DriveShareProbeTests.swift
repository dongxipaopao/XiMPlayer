import Foundation
import Testing
@testable import TVCore

/// Drive share dead-link precheck: expanded lines are alive, bare shares probe, and only a
/// definite refusal reads as dead — slow or ambiguous failures stay unknown.
struct DriveShareProbeTests {
    private func episode(_ flag: String, _ address: String) -> Episode {
        Episode(id: flag + address, name: "1", address: address, flag: flag)
    }

    @Test func expandedLinesAreAliveAndBareSharesProbe() {
        let (health, probes) = DriveShareProbe.initial(episodes: [
            episode("夸克", "https://pan.quark.cn/s/abc123?fid=f1"),
            episode("百度网盘", "https://pan.baidu.com/s/1abcDEF?pwd=9527"),
            episode("迅雷", "https://pan.xunlei.com/s/VP8abc?pwd=jnqn"),
            episode("UC", "https://drive.uc.cn/s/xyz789?fid=f2"),
            episode("Telegram", "https://t.me/channel/123"),
        ])
        #expect(health["夸克"] == .alive)
        #expect(health["UC"] == .alive)
        #expect(health["百度网盘"] == .checking)
        #expect(health["迅雷"] == .checking)
        #expect(health["Telegram"] == nil)
        #expect(probes["百度网盘"] == "https://pan.baidu.com/s/1abcDEF?pwd=9527")
        #expect(probes["夸克"] == nil)
    }

    @Test func xunleiPlaceholderDropsBesideRealEpisodesButStandsAlone() {
        let line = [
            episode("迅雷", "https://pan.xunlei.com/s/VP8abc?pwd=jnqn&fid=f1"),
            episode("迅雷", "https://pan.xunlei.com/s/VP8abc?pwd=jnqn"),
        ]
        #expect(DriveShareProbe.droppingXunleiPlaceholder(line).count == 1)
        #expect(DriveShareProbe.droppingXunleiPlaceholder([line[1]]).count == 1)
        // Every drive, not just Xunlei: 夸克 beside 1-2 / 2-2 drops, alone it stands.
        let quark = [
            episode("夸克", "https://pan.quark.cn/s/abc123?fid=f1"),
            episode("夸克", "https://pan.quark.cn/s/abc123?fid=f2"),
            episode("夸克", "https://pan.quark.cn/s/abc123"),
        ]
        #expect(DriveShareProbe.droppingPlaceholders(quark).count == 2)
        #expect(DriveShareProbe.droppingPlaceholders([quark[2]]).count == 1)
        let baidu = [
            episode("百度网盘", "https://pan.baidu.com/s/1abcDEF?pwd=9527&fid=f1"),
            episode("百度网盘", "https://pan.baidu.com/s/1abcDEF?pwd=9527"),
        ]
        #expect(DriveShareProbe.droppingPlaceholders(baidu).count == 1)
    }

    @Test func onlyDefiniteRefusalsReadAsDead() {
        #expect(DriveShareProbe.isDefiniteRefusal(TVError.unsupported("This Quark share is no longer available.")))
        #expect(DriveShareProbe.isDefiniteRefusal(TVError.unsupported("夸克说：分享已过期")))
        #expect(DriveShareProbe.isDefiniteRefusal(TVError.unsupported("Baidu Netdisk didn't accept this share's extraction code.")))
        #expect(!DriveShareProbe.isDefiniteRefusal(TVError.http(503)))
        #expect(!DriveShareProbe.isDefiniteRefusal(TVError.unsupported("Baidu Netdisk asks for a verification code for this share.")))
        #expect(!DriveShareProbe.isDefiniteRefusal(CloudFilesError.signInRequired("Quark")))
        #expect(!DriveShareProbe.isDefiniteRefusal(URLError(.timedOut)))
    }
}
