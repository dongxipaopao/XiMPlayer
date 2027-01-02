import Foundation
import Testing
@testable import TVCore

@Test func aTapTogglesTheControlsAndTwoOnASideSkip() {
    var taps = PictureTaps()
    #expect(taps.tap(at: 0, in: .forward) == .toggleControls)
    #expect(taps.tap(at: 0.2, in: .forward) == .skip(seconds: 10, total: 10, first: true))
    // Each further tap soon after skips 10 more.
    #expect(taps.tap(at: 0.8, in: .forward) == .skip(seconds: 10, total: 20, first: false))
    #expect(taps.tap(at: 1.4, in: .forward) == .skip(seconds: 10, total: 30, first: false))
    // Too late: a plain tap again.
    #expect(taps.tap(at: 2.2, in: .forward) == .toggleControls)
    #expect(taps.tap(at: 2.4, in: .back) == .toggleControls)
    #expect(taps.tap(at: 2.6, in: .back) == .skip(seconds: -10, total: 10, first: true))
    // The other side ends the run.
    #expect(taps.tap(at: 2.8, in: .forward) == .toggleControls)
    #expect(taps.tap(at: 3.5, in: .forward) == .toggleControls)
    #expect(taps.tap(at: 3.9, in: .forward) == .toggleControls)
}

@Test func twoTapsInTheMiddlePlayOrPauseOnce() {
    var taps = PictureTaps()
    #expect(taps.tap(at: 0, in: .middle) == .toggleControls)
    #expect(taps.tap(at: 0.25, in: .middle) == .togglePlayback)
    #expect(taps.tap(at: 0.4, in: .middle) == .toggleControls)
    #expect(taps.tap(at: 0.6, in: .middle) == .togglePlayback)
    // A side tap and then a middle one are two single taps.
    #expect(taps.tap(at: 5, in: .back) == .toggleControls)
    #expect(taps.tap(at: 5.1, in: .middle) == .toggleControls)
}

@Test func pictureZonesAreThirdsWhenThereIsATimeline() {
    #expect(PictureTaps.zone(x: 10, width: 900, seekable: true) == .back)
    #expect(PictureTaps.zone(x: 450, width: 900, seekable: true) == .middle)
    #expect(PictureTaps.zone(x: 890, width: 900, seekable: true) == .forward)
    #expect(PictureTaps.zone(x: 890, width: 900, seekable: false) == .middle)
    #expect(PictureTaps.zone(x: 10, width: 0, seekable: true) == .middle)
}

@Test func slidingAcrossThePictureMovesUpToThreeMinutes() {
    #expect(PictureSeek.target(from: 600, moved: 450, width: 900, duration: 2700) == 690)
    #expect(PictureSeek.target(from: 600, moved: -900, width: 900, duration: 2700) == 420)
    // A short video: the width is the whole video.
    #expect(PictureSeek.target(from: 30, moved: 450, width: 900, duration: 120) == 90)
    #expect(PictureSeek.target(from: 30, moved: -900, width: 900, duration: 120) == 0)
    #expect(PictureSeek.target(from: 100, moved: 900, width: 900, duration: 120) == 120)
    #expect(PictureSeek.target(from: 100, moved: .nan, width: 900, duration: 120) == 100)
    #expect(PictureSeek.target(from: 100, moved: 10, width: 0, duration: 120) == 100)
}

@Test func slidingUpOrDownSetsALevelAwayFromTheEdges() {
    #expect(PictureLevel.value(from: 0.5, moved: -300, height: 800) == 1)
    #expect(PictureLevel.value(from: 0.5, moved: 150, height: 800) == 0.25)
    #expect(PictureLevel.value(from: 0.2, moved: 600, height: 800) == 0)
    #expect(PictureLevel.value(from: 0.4, moved: .nan, height: 800) == 0.4)
    #expect(PictureLevel.value(from: 0.4, moved: 10, height: 0) == 0.4)
    #expect(!PictureLevel.slides(fromY: 20, height: 800))
    #expect(PictureLevel.slides(fromY: 400, height: 800))
    #expect(!PictureLevel.slides(fromY: 780, height: 800))
}

@Test func levelSlidesLiveInTheOuterQuartersOnly() {
    // Left quarter brightness, right quarter volume, middle half never a level (R102).
    #expect(PictureLevel.zone(x: 0, width: 800, steps: false) == .brightness)
    #expect(PictureLevel.zone(x: 199, width: 800, steps: false) == .brightness)
    #expect(PictureLevel.zone(x: 200, width: 800, steps: false) == .none)
    #expect(PictureLevel.zone(x: 400, width: 800, steps: false) == .none)
    #expect(PictureLevel.zone(x: 599, width: 800, steps: false) == .none)
    #expect(PictureLevel.zone(x: 600, width: 800, steps: false) == .volume)
    #expect(PictureLevel.zone(x: 799, width: 800, steps: false) == .volume)
    // 刷视频/频道模式：中间一半切集/切台，两侧 1/4 仍是亮度/音量，不误触。
    #expect(PictureLevel.zone(x: 100, width: 800, steps: true) == .brightness)
    #expect(PictureLevel.zone(x: 400, width: 800, steps: true) == .step)
    #expect(PictureLevel.zone(x: 700, width: 800, steps: true) == .volume)
    #expect(PictureLevel.zone(x: 100, width: 0, steps: false) == .none)
    // R105 portrait phone width: the outer quarters are reachable on screen.
    #expect(PictureLevel.zone(x: 50, width: 393, steps: false) == .brightness)
    #expect(PictureLevel.zone(x: 196, width: 393, steps: false) == .none)
    #expect(PictureLevel.zone(x: 350, width: 393, steps: false) == .volume)
}

@Test func slowLevelSlidesAreJudgedByDistanceNotVelocity() {
    // R104: a slow vertical slide with a little sideways drift is still a level slide.
    #expect(PictureLevel.isVertical(movedX: 3, movedY: -12))
    #expect(PictureLevel.isVertical(movedX: -4, movedY: 12))
    #expect(!PictureLevel.isVertical(movedX: 30, movedY: 8))
    #expect(!PictureLevel.isVertical(movedX: .nan, movedY: 8))
}

@Test func standardLevelSlidesAreRestoredOnce() throws {
    let suite = "PictureLevelTests-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(false, forKey: PictureLevel.key)
    #expect(PictureLevel.restoreStandardSlides(defaults: defaults))
    #expect(defaults.bool(forKey: PictureLevel.key))
    // A later deliberate off in Settings survives the one-time restore.
    defaults.set(false, forKey: PictureLevel.key)
    #expect(!PictureLevel.restoreStandardSlides(defaults: defaults))
    #expect(!defaults.bool(forKey: PictureLevel.key))
}

@Test func doubleTapsSkipTheChosenInterval() {
    var taps = PictureTaps()
    #expect(taps.tap(at: 0, in: .back, step: 30) == .toggleControls)
    #expect(taps.tap(at: 0.2, in: .back, step: 30) == .skip(seconds: -30, total: 30, first: true))
    #expect(taps.tap(at: 0.7, in: .back, step: 30) == .skip(seconds: -30, total: 60, first: false))
    // The skip buttons' symbols exist for each choice; anything else stored skips 10 seconds.
    #expect(SkipInterval.seconds(45) == 45)
    #expect(SkipInterval.seconds(7) == 10)
    #expect(SkipInterval.symbol(forward: true, seconds: 5) == "goforward.5")
    #expect(SkipInterval.symbol(forward: false, seconds: 0) == "gobackward.10")
}

@Test func aDoubleTapPlaysOrPausesUnlessSkippingIsTurnedOn() {
    // Off as it starts (#1745): with no side to skip on, two taps anywhere are two in the middle.
    #expect(!PictureDoubleTap.standard)
    var taps = PictureTaps()
    let side = PictureTaps.zone(x: 10, width: 300, seekable: PictureDoubleTap.standard)
    #expect(taps.tap(at: 0, in: side) == .toggleControls)
    #expect(taps.tap(at: 0.2, in: side) == .togglePlayback)
}

@Test func thePlayerOptionsReadTheirStoredChoices() {
    #expect(LockButtonSide.side("right") == .right)
    #expect(LockButtonSide.side("") == .left)
    #expect(LockButtonSide.side("middle") == .left)
    // The battery as iOS reports it, in steps of 5%.
    #expect(BatteryPercentage.percent(0.6) == 60)
    #expect(BatteryPercentage.percent(0.05) == 5)
    #expect(BatteryPercentage.percent(1.2) == 100)
    #expect(BatteryPercentage.percent(-1) == 0)
    #expect(BatteryPercentage.percent(.nan) == 0)
    // Picture in Picture is on until turned off.
    let name = "player-options-\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: name)!
    defer { defaults.removePersistentDomain(forName: name) }
    #expect(PictureInPicturePreference.isOn(defaults))
    defaults.set(false, forKey: PictureInPicturePreference.key)
    #expect(!PictureInPicturePreference.isOn(defaults))
}
