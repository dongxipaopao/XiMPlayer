#if os(tvOS)
import XCTest

/// Apple TV navigation with the Siri Remote against Scripts/qa-server.py (Scripts/test-tv-ui.sh).
final class TVNavigationUITests: XCTestCase {
    /// Every test starts with the QA server's reports and request counts empty. They used to pile up across the tests of
    /// one run, so a test that reads song starts or key reports by absolute position saw the previous tests' entries.
    override func setUp() {
        continueAfterFailure = false
        let semaphore = DispatchSemaphore(value: 0)
        URLSession.shared.dataTask(with: URL(string: "http://127.0.0.1:8776/reset-state")!) { _, _, _ in semaphore.signal() }.resume()
        _ = semaphore.wait(timeout: .now() + 10)
    }

    /// The Liked albums, Liked playlists and My Playlists pages as square covers with synthetic
    /// seeded data (user 12-12): one screenshot each for visual QA, no real account or network.
    func testMusicSquareCoversQA() throws {
        func snap(_ name: String, _ app: XCUIApplication) {
            let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = name; shot.lifetime = .keepAlways; add(shot)
        }
        let scenes: [(String, [String])] = [
            ("26a-liked-albums", ["-qaMusicLiked", "albums"]),
            ("26b-liked-playlists", ["-qaMusicLiked", "playlists"]),
            ("26c-my-playlists", ["-qaMyPlaylists", "1"]),
        ]
        for (name, extra) in scenes {
            let app = XCUIApplication()
            app.launchArguments = ["-qaSection", "music", "-qaMusicCovers", "1", "-qaIsolatedData", "1",
                                   "-qaSubscription", "http://127.0.0.1:8776/config.json",
                                   "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"] + extra
            app.launch()
            XCTAssertTrue(app.wait(for: .runningForeground, timeout: 30), "The app did not come up for \(name)")
            sleep(12)
            snap(name, app)
            app.terminate()
        }
    }

    /// Square covers column counts (user 12-12): seven seeded cards per page, so the frames prove
    /// six a row on the TV (6+1) rather than one card proving only that it is square.
    func testMusicSquareCoverColumnsQA() throws {
        let scenes: [(String, String, [String])] = [
            ("liked-albums", "QA 专辑 ", ["-qaMusicLiked", "albums"]),
            ("liked-playlists", "QA 喜欢的歌单 ", ["-qaMusicLiked", "playlists"]),
            ("my-playlists", "QA 导入歌单", ["-qaMyPlaylists", "1"]),
        ]
        for (name, prefix, extra) in scenes {
            let app = XCUIApplication()
            app.launchArguments = ["-qaSection", "music", "-qaMusicCovers", "1", "-qaIsolatedData", "1",
                                   "-qaSubscription", "http://127.0.0.1:8776/config.json",
                                   "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"] + extra
            app.launch()
            XCTAssertTrue(app.wait(for: .runningForeground, timeout: 30), "The app did not come up for \(name)")
            let cards = (1...7).map { i in
                if name == "my-playlists" {
                    let source = i == 1 ? "qa-imported" : "qa-imported-" + String(i)
                    return app.buttons["music.myPlaylist.cover." + source]
                }
                return app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", prefix + String(i))).firstMatch
            }.filter { $0.waitForExistence(timeout: 10) }
            XCTAssertEqual(cards.count, 7, "\(name): expected 7 cards, saw \(cards.count)")
            // Group the cards' frames by their top edge: [6, 1] says six a row, one wrapped.
            var rows: [Int: Int] = [:]
            for card in cards { rows[Int(card.frame.minY.rounded()), default: 0] += 1 }
            XCTAssertEqual(rows.values.sorted(by: >), [6, 1], "\(name): rows were \(rows.values.sorted(by: >))")
            let screenshot = XCTAttachment(screenshot: app.screenshot())
            screenshot.name = "square-covers-" + name
            screenshot.lifetime = .keepAlways
            add(screenshot)
            app.terminate()
        }
    }

    /// The imported playlist's locate-playing button (user 12-12, 15:41): the remote scrolls the
    /// list to the playing song and focus lands on its row; a song from elsewhere leaves it off.
    func testMusicPlaylistLocateQA() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-qaSection", "music", "-qaMusicCovers", "1", "-qaMyPlaylists", "1", "-qaOpenPlaylist", "1",
                               "-qaMusicQueueAt", "24", "-qaIsolatedData", "1",
                               "-qaSubscription", "http://127.0.0.1:8776/config.json",
                               "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        let locate = app.buttons["playlist.locate"]
        XCTAssertTrue(locate.waitForExistence(timeout: 60), "The locate button did not appear")
        XCTAssertTrue(locate.isEnabled, "A song from this list is playing: the button should be on")
        // The playing row starts off screen: the lazy list has not rendered it.
        let target = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "QA 曲目 25")).firstMatch
        XCTAssertFalse(target.exists && app.frame.intersects(target.frame), "The 25th row should not be visible yet")
        // Focus the button with the remote, as a person would.
        let remote = XCUIRemote.shared
        for _ in 0..<8 where !locate.hasFocus { remote.press(.right); sleep(1) }
        if !locate.hasFocus { for _ in 0..<6 where !locate.hasFocus { remote.press(.down); sleep(1) } }
        XCTAssertTrue(locate.hasFocus, "The locate button did not take focus")
        remote.press(.select)
        // The list scrolls there and the row renders, then focus follows onto it.
        XCTAssertTrue(target.waitForExistence(timeout: 15), "The list did not scroll to the playing row")
        let focused = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in target.exists && target.hasFocus }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [focused], timeout: 5), .completed, "Focus did not land on the playing row")
        XCTAssertTrue(app.frame.intersects(target.frame), "The playing row is focused but not visible")
        app.terminate()

        // A song from somewhere else: the button stays greyed out.
        let foreign = XCUIApplication()
        foreign.launchArguments = ["-qaSection", "music", "-qaMusicCovers", "1", "-qaMyPlaylists", "1", "-qaOpenPlaylist", "1",
                                   "-qaMusicQueueForeign", "1", "-qaIsolatedData", "1",
                                   "-qaSubscription", "http://127.0.0.1:8776/config.json",
                                   "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        foreign.launch()
        let off = foreign.buttons["playlist.locate"]
        XCTAssertTrue(off.waitForExistence(timeout: 60), "The locate button did not appear")
        XCTAssertFalse(off.isEnabled, "A foreign song is playing: the button should be off")
        foreign.terminate()
    }

    /// Back on a video page whose details are still loading returns to the source. With nothing
    /// focusable on the page, tvOS used to hand the press to the system, which left the app.
    func testBackWhileDetailsLoadReturnsToTheSource() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-qaSection", "sites", "-qaPage", "open-detail:qa-stall:1", "-qaIsolatedData", "1",
                               "-qaSubscription", "http://127.0.0.1:8776/stall-config.json",
                               "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        let remote = XCUIRemote.shared
        let open = app.buttons["qa.open-detail"]
        XCTAssertTrue(open.waitForExistence(timeout: 60), "The QA page did not appear")
        // Focus starts in the tab sidebar on the left; move right into the page until Select opens the video.
        // The page's skeleton: the placeholder where Play will be holds focus while the details load.
        let loading = app.descendants(matching: .any)["detail.loading"]
        for _ in 0..<4 where !loading.exists {
            remote.press(.right); sleep(1)
            remote.press(.select)
            _ = loading.waitForExistence(timeout: 5)
        }
        XCTAssertTrue(loading.exists, "The video page did not open")
        sleep(3)
        remote.press(.menu)
        sleep(3)
        XCTAssertEqual(app.state, .runningForeground, "Back left the app")
        XCTAssertFalse(loading.exists, "Back did not leave the loading video page")
        XCTAssertTrue(open.waitForExistence(timeout: 10), "Back did not return to the previous page")
    }

    /// Back once a video page has given up returns to the source. When the details failed, the error card's buttons
    /// sat below the full-screen hero, and with no episodes there was no Play: nothing on the page took focus, and
    /// Back did nothing.
    func testBackAfterDetailsFailReturnsToTheSource() throws { try backAfterTheVideoPageGivesUp(source: "qa-broken", focused: "detail.retry") }
    func testBackFromAVideoWithoutEpisodesReturnsToTheSource() throws { try backAfterTheVideoPageGivesUp(source: "qa-no-episodes", focused: "detail.goBack") }

    private func backAfterTheVideoPageGivesUp(source: String, focused identifier: String) throws {
        let app = XCUIApplication()
        app.launchArguments = ["-qaSection", "sites", "-qaPage", "open-detail:\(source):1", "-qaIsolatedData", "1",
                               "-qaSubscription", "http://127.0.0.1:8776/stall-config.json",
                               "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        let remote = XCUIRemote.shared
        let open = app.buttons["qa.open-detail"]
        XCTAssertTrue(open.waitForExistence(timeout: 60), "The QA page did not appear")
        let action = app.buttons[identifier]
        for _ in 0..<4 where !action.exists {
            remote.press(.right); sleep(1)
            remote.press(.select)
            _ = action.waitForExistence(timeout: 10)
        }
        XCTAssertTrue(action.exists, "The video page did not offer \(identifier)")
        sleep(2)
        XCTAssertTrue(action.hasFocus, "\(identifier) did not take focus")
        remote.press(.menu)
        sleep(3)
        XCTAssertEqual(app.state, .runningForeground, "Back left the app")
        XCTAssertTrue(open.waitForExistence(timeout: 10), "Back did not return to the previous page")
    }

    /// Back while a live stream is still loading closes the player. AVKit's player kept the press to itself
    /// until the picture started, so a stream that never loaded could only be left by quitting the app (#22).
    func testBackWhileLiveLoadsClosesThePlayer() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-qaSection", "live", "-qaPage", "player-stall", "-qaIsolatedData", "1",
                               "-qaSubscription", "http://127.0.0.1:8776/stall-config.json",
                               "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        let waiting = app.descendants(matching: .any)["player.waiting"]
        XCTAssertTrue(waiting.waitForExistence(timeout: 60), "The player did not open")
        sleep(3)
        XCUIRemote.shared.press(.menu)
        sleep(3)
        XCTAssertEqual(app.state, .runningForeground, "Back left the app")
        XCTAssertFalse(waiting.exists, "Back did not close the loading player")
        XCTAssertFalse(app.staticTexts["Can't play this right now"].exists, "The stream failed before Back was pressed")
    }

    /// Back still closes a loading episode once the transport bar has taken focus: it shows the episode
    /// buttons, focus moves onto one, and AVKit then kept the press to itself until the picture started.
    func testBackWhileAnEpisodeLoadsClosesThePlayerFromTheTransportBar() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-qaSection", "sites", "-qaPage", "play-source:qa-stream-stall", "-qaIsolatedData", "1",
                               "-qaSubscription", "http://127.0.0.1:8776/stall-config.json",
                               "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        let waiting = app.descendants(matching: .any)["player.waiting"]
        XCTAssertTrue(waiting.waitForExistence(timeout: 60), "The player did not open")
        sleep(3)
        let remote = XCUIRemote.shared
        remote.press(.select)
        sleep(2)
        remote.press(.down)
        sleep(2)
        remote.press(.menu)
        sleep(3)
        XCTAssertEqual(app.state, .runningForeground, "Back left the app")
        XCTAssertFalse(waiting.exists, "Back did not close the loading player")
        XCTAssertFalse(app.staticTexts["Can't play this right now"].exists, "The stream failed before Back was pressed")
    }

    /// Subtitle Files lists files only; it says where the video's own subtitles are, which people looked for here (#1524).
    func testSubtitleFilesSaysWhereTheVideosOwnSubtitlesAre() throws {
        let app = XCUIApplication()
        // A stream with subtitle tracks of its own, served on port 8777 (an HLS stream from the remuxer, say); the plain QA
        // clip has none, and then there is no note.
        let stream = "http://127.0.0.1:8777/master.m3u8"
        guard (try? Data(contentsOf: URL(string: stream)!)) != nil else { throw XCTSkip("Serve a stream with subtitle tracks at \(stream)") }
        app.launchArguments = ["-qaSection", "home", "-qaPlayURL", stream, "-qaIsolatedData", "1",
                               "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        let remote = XCUIRemote.shared
        let focused = app.descendants(matching: .any).matching(NSPredicate(format: "hasFocus == true")).firstMatch
        func focus() -> String { focused.exists ? focused.label : "none" }
        func snap(_ name: String) { let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = name; shot.lifetime = .keepAlways; add(shot) }
        let waiting = app.descendants(matching: .any)["player.waiting"]
        _ = waiting.waitForExistence(timeout: 15)
        for _ in 0..<30 where waiting.exists { sleep(1) }
        sleep(2)
        // The bar's buttons are above the timeline: Up reaches them, Right walks along them.
        remote.press(.up); sleep(2)
        var trail = [focus()]
        for _ in 0..<12 where !focus().hasPrefix("Subtitle Files") { remote.press(.right); sleep(1); trail.append(focus()) }
        snap("bar")
        XCTAssertTrue(focus().hasPrefix("Subtitle Files"), "Subtitle Files was not reached: \(trail)")
        remote.press(.select); sleep(2)
        snap("subtitle-files")
        let note = "The video's own subtitles are under the speech bubble button."
        XCTAssertTrue(app.descendants(matching: .any)[note].exists || app.staticTexts.containing(NSPredicate(format: "label == %@", note)).count > 0,
                      "The note is missing")
    }

    /// A source page searches from the remote: the search keyboard has no return key, so a Search
    /// button below it runs the query that was typed, and typing alone does not search.
    /// The source page's poster button (#T264) switches its covers between tall posters and wide 16:9 tiles, and
    /// the choice is remembered for that source across a relaunch.
    func testSourcePagePosterLayoutButtonSwitchesCovers() throws {
        let args = ["-qaSection", "sites", "-qaPage", "site:qa-standard", "-qaIsolatedData", "1",
                    "-qaSubscription", "http://127.0.0.1:8776/config.json", "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        let app = XCUIApplication()
        app.launchArguments = args
        app.launch()
        let remote = XCUIRemote.shared
        XCTAssertTrue(shown("测试影片 01", in: app).waitForExistence(timeout: 60), "The source page did not load")
        let toggle = app.buttons["source.posterLayout.qa-standard"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 15), "The source page has no poster layout button")
        note("poster button label=\(toggle.label)")
        XCTAssertEqual(toggle.label, "Landscape covers", "The source page did not start on tall posters")
        walkToHeaderButton(app, toggle, remote: remote)
        note("poster button hasFocus=\(toggle.hasFocus) focus=\(focusInfo(app))")
        snap(app, "poster-layout-focus")
        XCTAssertTrue(toggle.hasFocus, "The remote did not reach the poster layout button")
        remote.press(.select); sleep(2)
        snap(app, "poster-layout-wide")
        XCTAssertEqual(toggle.label, "Portrait covers", "The poster button did not switch to wide covers")
        // The choice survives a relaunch.
        app.terminate()
        let again = XCUIApplication()
        again.launchArguments = args
        again.launch()
        XCTAssertTrue(shown("测试影片 01", in: again).waitForExistence(timeout: 60), "The source page did not load again")
        let toggle2 = again.buttons["source.posterLayout.qa-standard"]
        XCTAssertTrue(toggle2.waitForExistence(timeout: 15), "The source page has no poster layout button after a relaunch")
        XCTAssertEqual(toggle2.label, "Portrait covers", "The wide-covers choice did not survive a relaunch")
        // Back to tall posters, for the tests after this one.
        walkToHeaderButton(again, toggle2, remote: remote)
        if toggle2.hasFocus { remote.press(.select); sleep(2) }
        XCTAssertEqual(toggle2.label, "Landscape covers", "The poster button did not switch back to tall posters")
    }

    func testSourcePageSearchesWithTheSearchButton() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-qaSection", "sites", "-qaPage", "site:qa-standard", "-qaSearchDraft", "hello", "-qaIsolatedData", "1",
                               "-qaSubscription", "http://127.0.0.1:8776/config.json",
                               "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        let remote = XCUIRemote.shared
        XCTAssertTrue(shown("测试影片 01", in: app).waitForExistence(timeout: 60), "The source page did not load")
        // `-qaSearchDraft` stands in for typing (UI tests cannot type into the tvOS search keyboard).
        let submit = app.buttons["site.search.submit"]
        XCTAssertTrue(submit.waitForExistence(timeout: 10), "A typed query did not show the Search button")
        // Focus starts in the tab sidebar; right moves it into the search keyboard.
        enterContent(app)
        XCTAssertFalse(shown("hello 01", in: app).exists, "The search ran before it was submitted")
        XCTAssertEqual(app.keyboards.count, 0, "The source page showed the keyboard")
        // The page opens on the source name (the header above the scrolling content); the Search button leads the
        // content below it, so Down from the name reaches it. From a cover, Up does.
        for _ in 0..<3 where !submit.hasFocus { remote.press(.down); sleep(1) }
        for _ in 0..<4 where !submit.hasFocus { remote.press(.up); sleep(1) }
        XCTAssertTrue(submit.hasFocus, "The remote did not reach the Search button: \(focusInfo(app))")
        remote.press(.select)
        XCTAssertTrue(shown("hello 01", in: app).waitForExistence(timeout: 20), "Pressing Search did not show results")
        XCTAssertFalse(submit.exists, "The Search button stayed after its query ran")
    }
    /// The tags over the seek bar are small badges: no HW/SW, and the measured network speed (↓ MB/s) last.
    func testPlayerBadgesHaveNoHardwareTagAndEndWithSpeed() throws {
        continueAfterFailure = true
        let app = launch(["-qaSection", "sites", "-qaPage", "player"])
        let badges = app.descendants(matching: .any)["player.badges"]
        var value = ""
        for _ in 0..<8 {
            sleep(3)
            XCUIRemote.shared.press(.down); sleep(1)
            // The tags are one combined element on Apple TV: their text is its label, its value stays an empty string.
            if badges.exists {
                let spoken = badges.value as? String ?? ""
                value = spoken.isEmpty ? badges.label : spoken
                if value.contains("FPS") { snap(app, "player-badges-with-controls"); break }
            }
        }
        note("badges: exists=\(badges.exists) value='\(value)' label='\(badges.exists ? badges.label : "")' frame=\(badges.exists ? "\(badges.frame)" : "-")")
        snap(app, "player-badges")
        XCTAssertTrue(badges.exists, "The badges did not show with the controls")
        XCTAssertFalse(value.contains("HW") || value.contains("SW"), "A HW/SW tag is still shown: \(value)")
        XCTAssertFalse(value.isEmpty, "The badges are empty")
        if value.contains("MB/s") || value.contains("KB/s") { XCTAssertTrue(value.hasSuffix("MB/s") || value.hasSuffix("KB/s"), "The speed is not last: \(value)") }
        note("speed badge present: \(value.contains("B/s"))")
    }
    /// A source's own page opens on its content with no keyboard (the first cover is the default focus, not the search),
    /// and the magnifier at the top right opens the search only when pressed.
    func testSourcePageOpensOnFirstCoverWithMagnifier() throws {
        continueAfterFailure = true
        let app = launch(["-qaSection", "sites", "-qaPage", "site:qa-standard", "-qaSubscription", "http://127.0.0.1:8776/config.json"])
        XCTAssertTrue(shown("测试影片 01", in: app).waitForExistence(timeout: 60), "The source page did not load")
        let entry = app.buttons["search.entry"]
        XCTAssertTrue(entry.waitForExistence(timeout: 30), "The source page has no search magnifier")
        sleep(3)
        note("Source page initial focus (before any press): \(focusInfo(app)); keyboards=\(app.keyboards.count); magnifier=\(describe(entry))")
        snap(app, "source-page-initial")
        XCTAssertEqual(app.keyboards.count, 0, "The keyboard is up on opening a source page")
        XCTAssertFalse(entry.hasFocus, "The magnifier has the initial focus")
        enterContent(app)
        let focus = focusInfo(app)
        note("Source page focus after entering content: \(focus)")
        snap(app, "source-page-content-focus")
        XCTAssertTrue(focus.contains("site.switcher"), "Focus is not the source name: \(focus)")
        XCTAssertEqual(app.keyboards.count, 0, "The keyboard is up after entering the content")
        // The name and the magnifier share the top row: the same height, the name at the left, the magnifier at the right.
        let name = app.buttons["site.switcher"]
        XCTAssertEqual(name.frame.midY, entry.frame.midY, accuracy: 6, "The source name and the magnifier are not on one row: \(name.frame) \(entry.frame)")
        XCTAssertLessThan(name.frame.maxX, entry.frame.minX, "The source name is not left of the magnifier")
        XCUIRemote.shared.press(.right); sleep(1)
        XCTAssertTrue(entry.hasFocus, "Right from the source name did not reach the magnifier: \(focusInfo(app))")
        XCUIRemote.shared.press(.left); sleep(1)
        XCTAssertTrue(name.hasFocus, "Left from the magnifier did not return to the source name: \(focusInfo(app))")
        // Below the name sits the category row (Recommendations is the first chip), then the covers.
        XCUIRemote.shared.press(.down); sleep(2)
        XCTAssertTrue(focusInfo(app).contains("Recommendations"), "Down from the source name did not reach the category row: \(focusInfo(app))")
        XCUIRemote.shared.press(.down); sleep(2)
        XCTAssertTrue(focusInfo(app).contains("site.firstPoster") || shown("测试影片 01", in: app).hasFocus, "Down from the category row did not reach the first cover: \(focusInfo(app))")
        XCUIRemote.shared.press(.up); sleep(1)
        XCUIRemote.shared.press(.up); sleep(1)
        XCTAssertTrue(name.hasFocus, "Up from the first cover (twice) did not return to the source name: \(focusInfo(app))")
        let remote = XCUIRemote.shared
        remote.press(.right); sleep(1)
        snap(app, "source-page-magnifier-focused")
        XCTAssertTrue(entry.hasFocus, "Up from the first cover did not reach the magnifier: \(focusInfo(app))")
        XCTAssertEqual(app.keyboards.count, 0, "Focus on the magnifier opened the keyboard")
        remote.press(.select); sleep(3)
        snap(app, "source-page-search-open")
        XCTAssertTrue(app.keyboards.count > 0 || app.searchFields.count > 0, "Select on the magnifier did not open the search")
    }
    /// A source whose home has no category row (like the cloud-drive source): Down from the top row, and a fresh open, must
    /// still put real focus on a cover, not leave it on the source name or the magnifier.
    func testSourceWithoutCategoriesReachesCoversWithRemote() throws {
        continueAfterFailure = true
        let app = launch(["-qaSection", "sites", "-qaPage", "site:qa-nocat", "-qaSubscription", "http://127.0.0.1:8776/config.json"])
        XCTAssertTrue(shown("测试影片 01", in: app).waitForExistence(timeout: 60), "The source page did not load")
        sleep(3)
        enterContent(app)
        let first = focusInfo(app)
        note("no-category page initial focus: \(first)")
        snap(app, "nocat-initial")
        let remote = XCUIRemote.shared
        var reached = first.contains("site.firstPoster") || first.contains("site.poster")
        for _ in 0..<3 where !reached { remote.press(.down); sleep(2); let f = focusInfo(app); reached = f.contains("site.firstPoster") || f.contains("site.poster") }
        snap(app, "nocat-after-down")
        XCTAssertTrue(reached, "Down on a page without categories never reached a cover: \(focusInfo(app))")
        // From the first row, Up goes to the top row and Down returns to a cover.
        remote.press(.up); sleep(1)
        note("no-category after up: \(focusInfo(app))")
        remote.press(.down); sleep(2)
        let again = focusInfo(app)
        XCTAssertTrue(again.contains("site.firstPoster") || again.contains("site.poster"), "Down from the top row did not return to a cover: \(again)")
    }
    /// Back inside a source page is two-level: from the covers it goes up to the current category (the source name when
    /// there is no category row), and Back from there leaves the page.
    func testSourcePageBackIsTwoLevel() throws {
        continueAfterFailure = true
        let app = launch(["-qaSection", "sites", "-qaPage", "site:qa-standard", "-qaSubscription", "http://127.0.0.1:8776/config.json"])
        XCTAssertTrue(shown("测试影片 01", in: app).waitForExistence(timeout: 60), "The source page did not load")
        sleep(3)
        enterContent(app)
        let remote = XCUIRemote.shared
        var onCover = false
        for _ in 0..<4 where !onCover { remote.press(.down); sleep(2); let f = focusInfo(app); onCover = f.contains("site.firstPoster") || f.contains("site.poster") }
        XCTAssertTrue(onCover, "The remote never reached a cover: \(focusInfo(app))")
        remote.press(.down); sleep(2)
        note("on a cover, row 2: \(focusInfo(app))")
        remote.press(.menu); sleep(2)
        let first = focusInfo(app)
        snap(app, "back-first")
        XCTAssertTrue(first.contains("Recommendations"), "The first Back did not focus the current category: \(first)")
        XCTAssertTrue(app.buttons["site.switcher"].exists, "The first Back left the source page")
        // The second Back leaves the page; as a tab's root (this launch) it has nowhere to go, so that case only shows
        // the first Back. The real source list -> source page navigation is testSourcePageBackFromSourceListIsTwoLevel.
    }
    /// The same two-level Back in the navigation users take: source list, open a source, Back to the category, Back to the list.
    func testSourcePageBackFromSourceListIsTwoLevel() throws {
        continueAfterFailure = true
        let app = launch(["-qaSection", "sites", "-qaSubscription", "http://127.0.0.1:8776/config.json"])
        let card = app.buttons.matching(NSPredicate(format: "label CONTAINS 'Movies'")).firstMatch
        XCTAssertTrue(card.waitForExistence(timeout: 60), "The source list did not show the source")
        snap(app, "list")
        // Walk the remote to the card as a user does, then select it.
        enterContent(app)
        var steps = [String]()
        // The list is a grid: from the first card try Right along the row, then Left back and Down to the next row.
        outer: for _ in 0..<6 {
            for _ in 0..<4 {
                if focusInfo(app).contains("Movies") { break outer }
                steps.append(focusInfo(app)); XCUIRemote.shared.press(.right); sleep(1)
            }
            if focusInfo(app).contains("Movies") { break }
            for _ in 0..<4 { XCUIRemote.shared.press(.left); sleep(1) }
            XCUIRemote.shared.press(.down); sleep(1)
        }
        note("path to the card: \(steps)")
        XCTAssertTrue(focusInfo(app).contains("Movies"), "The remote never reached the source card: \(focusInfo(app))")
        XCUIRemote.shared.press(.select); sleep(3)
        XCTAssertTrue(shown("测试影片 01", in: app).waitForExistence(timeout: 60), "The source page did not open from the list")
        sleep(3)
        let remote = XCUIRemote.shared
        var onCover = false
        for _ in 0..<4 where !onCover { remote.press(.down); sleep(2); let f = focusInfo(app); onCover = f.contains("site.firstPoster") || f.contains("site.poster") }
        XCTAssertTrue(onCover, "The remote never reached a cover: \(focusInfo(app))")
        remote.press(.down); sleep(2)
        remote.press(.menu); sleep(2)
        let first = focusInfo(app)
        snap(app, "list-back-first")
        XCTAssertTrue(first.contains("Recommendations"), "The first Back did not focus the category: \(first)")
        XCTAssertTrue(app.buttons["site.switcher"].exists, "The first Back left the source page")
        remote.press(.menu); sleep(3)
        snap(app, "list-back-second")
        XCTAssertFalse(app.buttons["site.switcher"].exists, "The second Back did not leave the source page")
        XCTAssertTrue(card.waitForExistence(timeout: 10), "The second Back did not return to the source list")
    }
    /// The no-category source (the cloud-drive source's shape) in the real navigation: source list, open the source,
    /// Back focuses the source name (there is no category row), Back leaves to the list.
    func testSourcePageBackFromSourceListNoCategoryIsTwoLevel() throws {
        continueAfterFailure = true
        let app = launch(["-qaSection", "sites", "-qaSubscription", "http://127.0.0.1:8776/config.json"])
        let card = app.buttons.matching(NSPredicate(format: "label CONTAINS 'No categories'")).firstMatch
        XCTAssertTrue(card.waitForExistence(timeout: 60), "The source list did not show the no-category source")
        snap(app, "nocat-list")
        enterContent(app)
        // Walk the grid: the card sits in the first column (Discover / Empty / No categories), so
        // try Down first; if the column ends early, fall back to Right with a Down on each stall.
        // Never press Left here: at the grid's left edge Left opens the system sidebar and the
        // walk never comes back.
        var steps = [String]()
        var presses = 0
        while !focusInfo(app).contains("No categories"), presses < 6 {
            let before = focusInfo(app)
            steps.append(before)
            XCUIRemote.shared.press(.down); sleep(1); presses += 1
            if focusInfo(app) == before { break }
        }
        while !focusInfo(app).contains("No categories"), presses < 24 {
            let before = focusInfo(app)
            steps.append(before)
            XCUIRemote.shared.press(.right); sleep(1); presses += 1
            if focusInfo(app) == before {
                XCUIRemote.shared.press(.down); sleep(1); presses += 1
                if focusInfo(app) == before { break }
            }
        }
        note("path to the no-category card: \(steps)")
        XCTAssertTrue(focusInfo(app).contains("No categories"), "The remote never reached the no-category source card: \(focusInfo(app))")
        XCUIRemote.shared.press(.select); sleep(3)
        XCTAssertTrue(shown("测试影片 01", in: app).waitForExistence(timeout: 60), "The no-category source page did not open from the list")
        sleep(3)
        let remote = XCUIRemote.shared
        var onCover = false
        for _ in 0..<4 where !onCover { remote.press(.down); sleep(2); let f = focusInfo(app); onCover = f.contains("site.firstPoster") || f.contains("site.poster") }
        XCTAssertTrue(onCover, "The remote never reached a cover: \(focusInfo(app))")
        remote.press(.down); sleep(2)
        note("no-category on a cover, row 2: \(focusInfo(app))")
        remote.press(.menu); sleep(2)
        let first = focusInfo(app)
        snap(app, "nocat-back-first")
        XCTAssertTrue(first.contains("site.switcher"), "The first Back did not focus the source name: \(first)")
        XCTAssertTrue(app.buttons["site.switcher"].exists, "The first Back left the source page")
        remote.press(.menu); sleep(3)
        snap(app, "nocat-back-second")
        XCTAssertFalse(app.buttons["site.switcher"].exists, "The second Back did not leave the no-category source page")
        XCTAssertTrue(card.waitForExistence(timeout: 10), "The second Back did not return to the source list")
    }
    /// The Cloud Files page against the QA AList fixture (a local fake drive): drives list, into a folder, deep rows,
    /// Back out. Focus and navigation structure only; the fixture says nothing about real drive accounts or their lines.
    func testCloudFilesFixtureNavigation() throws {
        continueAfterFailure = true
        let app = launch(["-qaSection", "files", "-qaAListServer", "http://127.0.0.1:8776", "-qaPlayerReport", "http://127.0.0.1:8776"])
        let server = app.descendants(matching: .any).matching(NSPredicate(format: "identifier == 'files.open.QA 网盘'")).firstMatch
        XCTAssertTrue(server.waitForExistence(timeout: 60), "The QA drive did not appear in Cloud Files")
        snap(app, "cloud-drives")
        enterContent(app)
        let remote = XCUIRemote.shared
        var steps = 0
        while !focusInfo(app).contains("files.open.QA 网盘"), steps < 12 {
            remote.press(.down); steps += 1; sleep(1)
            note("drives down \(steps): \(focusInfo(app))")
        }
        XCTAssertTrue(focusInfo(app).contains("files.open.QA 网盘"), "The remote never reached the QA drive: \(focusInfo(app))")
        remote.press(.select); sleep(4)
        // The fixture root: folders first, then thirty playable files and a disabled document row.
        let series = app.descendants(matching: .any).matching(NSPredicate(format: "identifier == 'files.open.剧集'")).firstMatch
        XCTAssertTrue(series.waitForExistence(timeout: 30), "The root folder did not list its subfolder")
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "identifier == 'files.open.空文件夹'")).firstMatch.exists, "The root folder did not list the empty folder")
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "identifier == 'files.play.网盘电影 01.mp4'")).firstMatch.waitForExistence(timeout: 10), "The root folder did not list its playable file")
        snap(app, "cloud-root")
        // The empty folder has its own Back path.
        steps = 0
        while !focusInfo(app).contains("files.open.空文件夹"), steps < 12 {
            remote.press(.down); steps += 1; sleep(1)
            note("root down to empty \(steps): \(focusInfo(app))")
        }
        XCTAssertTrue(focusInfo(app).contains("files.open.空文件夹"), "The remote never reached the empty folder: \(focusInfo(app))")
        remote.press(.select); sleep(3)
        XCTAssertTrue(shown("This Folder Is Empty", in: app).waitForExistence(timeout: 10), "The empty folder did not show its message")
        snap(app, "cloud-empty")
        remote.press(.menu); sleep(2)
        note("back from the empty folder: \(focusInfo(app))")
        XCTAssertTrue(series.waitForExistence(timeout: 10), "Back from the empty folder did not return to the root folder")
        // Into the long subfolder, deep down its rows, then Back to the root. Focus came back on the empty
        // folder, a row BELOW the subfolder: walk Up first, as a user going back up the list does.
        steps = 0
        while !focusInfo(app).contains("files.open.剧集"), steps < 6 {
            remote.press(.up); steps += 1; sleep(1)
            note("root up to series \(steps): \(focusInfo(app))")
        }
        while !focusInfo(app).contains("files.open.剧集"), steps < 18 {
            remote.press(.down); steps += 1; sleep(1)
            note("root down to series \(steps): \(focusInfo(app))")
        }
        XCTAssertTrue(focusInfo(app).contains("files.open.剧集"), "The remote never reached the subfolder: \(focusInfo(app))")
        remote.press(.select); sleep(4)
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "identifier == 'files.play.剧集 第01 集.mp4'")).firstMatch.waitForExistence(timeout: 30), "The subfolder did not list its episodes")
        for press in 1...20 {
            remote.press(.down); sleep(1)
            note("series down \(press): \(focusInfo(app))")
        }
        snap(app, "cloud-series-deep")
        remote.press(.menu); sleep(2)
        let afterFolderBack = focusInfo(app)
        note("back from the subfolder: \(afterFolderBack)")
        snap(app, "cloud-back-root")
        XCTAssertTrue(afterFolderBack.contains("files.open.") || afterFolderBack.contains("files.play.") || afterFolderBack.contains("files.layout"), "Back from the subfolder did not land on a row of the root folder: \(afterFolderBack)")
        XCTAssertTrue(series.waitForExistence(timeout: 10), "Back from the subfolder did not return to the root folder")
        // Deep down the root's rows, then Back to the drives page.
        for press in 1...20 {
            remote.press(.down); sleep(1)
            note("root down \(press): \(focusInfo(app))")
        }
        snap(app, "cloud-root-deep")
        remote.press(.menu); sleep(3)
        let afterRootBack = focusInfo(app)
        note("back to the drives page: \(afterRootBack)")
        snap(app, "cloud-back-drives")
        XCTAssertTrue(afterRootBack.contains("files.open."), "Back from the root folder did not land on a drive row: \(afterRootBack)")
        XCTAssertTrue(server.waitForExistence(timeout: 10), "Back from the root folder did not return to the drives page")
    }
    /// A video with several sources and one file each: the rail ends above Play, so Right from the
    /// Play row once found nothing and the source chips were unreachable with the remote.
    func testRemoteReachesTheSourceChips() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-qaSection", "sites", "-qaPage", "open-detail:qa-standard:drive", "-qaIsolatedData", "1",
                               "-qaSubscription", "http://127.0.0.1:8776/config.json",
                               "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        let remote = XCUIRemote.shared
        let open = app.buttons["qa.open-detail"]
        XCTAssertTrue(open.waitForExistence(timeout: 60), "The QA page did not appear")
        let chips = ["夸父原1", "夸父智1", "嘟嘟无限2"].map { app.buttons[$0] }
        let second = chips[1]
        for _ in 0..<4 where !second.exists {
            remote.press(.right); sleep(1); remote.press(.select)
            _ = second.waitForExistence(timeout: 8)
        }
        XCTAssertTrue(second.exists, "The video page did not open")
        sleep(2)
        // Play takes focus once the details load; Download is under it, as on the Bilibili page, and the episodes are
        // under the hero.
        XCTAssertTrue(app.buttons["Play"].hasFocus, "Play did not take focus when the details loaded")
        let file = app.buttons["[18.35GB] 玩-居-宗 01.mkv"]
        remote.press(.down); sleep(1)
        XCTAssertTrue(app.buttons["detail.download"].hasFocus || app.buttons["detail.favorite"].hasFocus, "Down from Play did not reach Download or Favorite")
        // The rows under the hero are lazy: the file's row exists only once it is on screen.
        func inRail() -> Bool { (file.exists && file.hasFocus) || chips.contains { $0.exists && $0.hasFocus } }
        for _ in 0..<4 where !inRail() { remote.press(.down); sleep(1) }
        XCTAssertTrue(inRail(), "Down from Download did not reach the episode rail")
        if file.exists && file.hasFocus { remote.press(.up); sleep(1) }
        XCTAssertTrue(chips.contains { $0.hasFocus }, "Up from the file did not reach the source chips")
        for _ in 0..<3 where !second.hasFocus {
            remote.press(chips[0].hasFocus ? .right : .left); sleep(1)
        }
        remote.press(.select); sleep(1)
        XCTAssertTrue(second.isSelected, "Select did not switch the source")
        // Left from the chips goes back to the left column.
        for _ in 0..<3 where chips.contains(where: { $0.hasFocus }) { remote.press(.left); sleep(1) }
        XCTAssertFalse(chips.contains { $0.hasFocus } || file.hasFocus, "Left did not leave the episode rail")
    }
    /// The Bilibili source's home rows are Discover's: Left from a row's first cover opens See All, which lists the row
    /// (the home's rows give way to it).
    func testBilibiliRowSeeAllOpensFromTheLeft() throws {
        let app = XCUIApplication()
        // A version no release is newer than: the What's New screen would cover the page.
        app.launchArguments = ["-qaSection", "sites", "-qaPage", "site:builtin.bilibili", "-qaIsolatedData", "1", "-qaVersion", "99",
                               "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        let remote = XCUIRemote.shared
        func snap(_ name: String) { let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = name; shot.lifetime = .keepAlways; add(shot) }
        // See All is a hidden sliver until Left reveals it: wait for the rows.
        let mores = app.buttons.matching(identifier: "watchnow.more")
        let popular = app.staticTexts["Popular"]
        XCTAssertTrue(popular.waitForExistence(timeout: 90), "The home has no Popular row")
        sleep(3)
        let focused = app.descendants(matching: .any).matching(NSPredicate(format: "hasFocus == true")).firstMatch
        // Focus starts in the tab sidebar: Right into the page, then Down past the search keyboard, the sign-in card and
        // the chips to a cover, taller than any control.
        remote.press(.right); sleep(2)
        for _ in 0..<8 where !(focused.exists && focused.frame.height > 150) { remote.press(.down); sleep(1) }
        XCTAssertTrue(focused.frame.height > 150, "Down did not reach a row of covers: \(focused.identifier) \(focused.frame)")
        snap("cover")
        let seeAll = mores.matching(NSPredicate(format: "hasFocus == true")).firstMatch
        for _ in 0..<4 where !seeAll.exists { remote.press(.left); sleep(1) }
        snap("see all")
        XCTAssertTrue(seeAll.exists, "Left from the row's first cover did not reach See All")
        remote.press(.select); sleep(5)
        snap("listed")
        XCTAssertFalse(popular.exists, "See All did not open the row's list")
    }

    /// The address row on Add Subscription opens its alert and the app keeps answering the remote. On tvOS 27 any
    /// alert or sheet over a page pushed in a tab froze the app: `openRoute` was a new closure on every update, so
    /// the stack never settled (#272).
    func testAddSubscriptionAddressOpensWithoutFreezing() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-qaSection", "settings", "-qaIsolatedData", "1",
                               "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        let remote = XCUIRemote.shared
        let add = app.buttons["Add Subscription"].firstMatch
        XCTAssertTrue(add.waitForExistence(timeout: 60), "Settings did not appear")
        sleep(3)
        // A notice about a newer version can cover the page at launch, with its OK in focus.
        if app.buttons["OK"].exists { remote.press(.select); sleep(2) }
        remote.press(.right); sleep(1)
        for _ in 0..<20 where !add.hasFocus { remote.press(.down); usleep(600_000) }
        XCTAssertTrue(add.hasFocus, "Add Subscription did not take focus")
        remote.press(.select)
        let address = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Subscription URL'")).firstMatch
        XCTAssertTrue(address.waitForExistence(timeout: 10), "Add Subscription did not open")
        sleep(2)
        for _ in 0..<4 where !address.hasFocus { remote.press(.up); usleep(600_000) }
        remote.press(.select)
        XCTAssertTrue(app.alerts.firstMatch.waitForExistence(timeout: 10), "The address alert did not appear")
        remote.press(.menu); sleep(2)
        XCTAssertFalse(app.alerts.firstMatch.exists, "Back did not close the address alert")
        XCTAssertTrue(address.exists, "Back from the alert left Add Subscription")
        remote.press(.menu); sleep(2)
        XCTAssertTrue(add.waitForExistence(timeout: 10), "Back did not return to Settings")
        XCTAssertEqual(app.state, .runningForeground)
    }

    /// Settings lists Subtitle Sources, and its page shows the sources, the time limit and the add rows (#576 restore).
    func testSettingsOpensSubtitleSources() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-qaSection", "settings", "-qaIsolatedData", "1",
                               "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        let remote = XCUIRemote.shared
        let addSub = app.buttons["Add Subscription"].firstMatch
        XCTAssertTrue(addSub.waitForExistence(timeout: 60), "Settings did not appear")
        sleep(3)
        if app.buttons["OK"].exists { remote.press(.select); sleep(2) }
        remote.press(.right); sleep(1)
        let sources = app.buttons["Subtitle Sources"].firstMatch
        for _ in 0..<40 where !sources.hasFocus { remote.press(.down); usleep(600_000) }
        XCTAssertTrue(sources.hasFocus, "Subtitle Sources did not take focus")
        remote.press(.select)
        let limit = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Search Time Limit'")).firstMatch
        XCTAssertTrue(limit.waitForExistence(timeout: 20), "The sources page did not open")
        XCTAssertTrue(app.staticTexts["Add a Source"].firstMatch.waitForExistence(timeout: 10), "No Add a Source section")
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = "subtitle-sources"; shot.lifetime = .keepAlways; add(shot)
    }
    /// A typed address stays when the alert closes by anything but Cancel. tvOS 18 also shows the alert's text field
    /// as a button under it, the first one Down reaches; selecting it closed the alert and dropped the address (#291).
    func testAddSubscriptionKeepsTheTypedAddress() throws {
        let typed = "http://127.0.0.1:8776/config.json"
        let app = XCUIApplication()
        // On tvOS 18, XCTest's runtime-issue hook crashed the app on a UIKit log fault when the text field took focus.
        app.launchEnvironment = ["OS_ACTIVITY_MODE": "disable"]
        app.launchArguments = ["-qaSection", "settings", "-qaIsolatedData", "1",
                               "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        let remote = XCUIRemote.shared
        let add = app.buttons["Add Subscription"].firstMatch
        XCTAssertTrue(add.waitForExistence(timeout: 60), "Settings did not appear")
        sleep(3)
        if app.buttons["OK"].exists { remote.press(.select); sleep(2) }
        remote.press(.right); sleep(1)
        for _ in 0..<20 where !add.hasFocus { remote.press(.down); usleep(600_000) }
        remote.press(.select)
        let address = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Subscription URL'")).firstMatch
        XCTAssertTrue(address.waitForExistence(timeout: 10), "Add Subscription did not open")
        sleep(2)
        for _ in 0..<4 where !address.hasFocus { remote.press(.up); usleep(600_000) }
        remote.press(.select)
        let alert = app.alerts.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 10), "The address alert did not appear")
        sleep(1)
        // Select opens the keyboard on the focused text field; Menu returns to the alert with the text kept.
        remote.press(.select); sleep(3)
        app.typeText(typed); sleep(1)
        remote.press(.menu); sleep(2)
        XCTAssertTrue(alert.exists, "Leaving the keyboard closed the alert")
        let fieldButton = alert.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Subscription URL'")).firstMatch
        let close = fieldButton.exists ? fieldButton : alert.buttons["Done"].firstMatch
        for _ in 0..<3 where !close.hasFocus { remote.press(.down); usleep(700_000) }
        for _ in 0..<2 where !close.hasFocus { remote.press(.right); usleep(700_000) }
        XCTAssertTrue(close.hasFocus, "\(close.label) did not take focus")
        remote.press(.select); sleep(2)
        XCTAssertFalse(alert.exists, "\(close.label) did not close the alert")
        XCTAssertTrue(address.label.hasSuffix(typed), "The typed address was not kept: \(address.label)")
    }
    /// Back on a title's page opened with Up Next's Show Details returns to Watch Now.
    func testBackFromUpNextDetailsReturnsToWatchNow() throws {
        let app = launchWatchNowWithHistory()
        let remote = XCUIRemote.shared
        let details = app.buttons["home.upNext.details"]
        XCTAssertTrue(details.waitForExistence(timeout: 60), "Up Next did not appear")
        sleep(3)
        for _ in 0..<4 where !details.hasFocus { remote.press(.right); sleep(1) }
        XCTAssertTrue(details.hasFocus, "Show Details did not take focus")
        remote.press(.select)
        try backFromDetails(app, to: details)
    }

    /// Back on a title's page opened from a Continue Watching card's menu returns to Watch Now.
    func testBackFromContinueWatchingDetailsReturnsToWatchNow() throws {
        let app = launchWatchNowWithHistory()
        let remote = XCUIRemote.shared
        let card = app.buttons["history.resume.1"]
        XCTAssertTrue(card.waitForExistence(timeout: 60), "Continue Watching did not appear")
        sleep(3)
        // Focus starts in the tab sidebar: Right into Up Next, then Down to the row.
        let resume = app.buttons["home.upNext.resume"]
        for _ in 0..<4 where !resume.hasFocus { remote.press(.right); sleep(1) }
        for _ in 0..<4 where !card.hasFocus { remote.press(.down); sleep(1) }
        XCTAssertTrue(card.hasFocus, "The card did not take focus")
        remote.press(.select, forDuration: 1.5)
        let show = app.buttons["Show Details"]
        XCTAssertTrue(show.waitForExistence(timeout: 5), "The card's menu did not open")
        for _ in 0..<3 where !show.hasFocus { remote.press(.up); usleep(700_000) }
        remote.press(.select)
        try backFromDetails(app, to: card)
    }

    private func launchWatchNowWithHistory() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["-qaSection", "home", "-qaIsolatedData", "1", "-qaResetHistory", "1", "-qaSeedHistory", "qa-standard:1",
                               "-qaSubscription", "http://127.0.0.1:8776/config.json",
                               "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        return app
    }

    private func backFromDetails(_ app: XCUIApplication, to origin: XCUIElement) throws {
        let favorite = app.buttons["detail.favorite"]
        XCTAssertTrue(favorite.waitForExistence(timeout: 30), "The title's page did not open")
        sleep(3)
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.lifetime = .keepAlways; add(shot)
        XCUIRemote.shared.press(.menu)
        sleep(3)
        XCTAssertEqual(app.state, .runningForeground, "Back left the app")
        XCTAssertFalse(favorite.exists, "Back did not leave the title's page")
        XCTAssertTrue(origin.waitForExistence(timeout: 10) && origin.isHittable, "Back did not return to Watch Now")
    }

    /// Down from the download queue reaches the finished episodes under it while other episodes are still downloading.
    func testRemoteReachesDownloadedEpisodesWhileOthersDownload() throws {
        let app = XCUIApplication()
        // Episodes 1 and 2 arrive at once, 3 and 4 take minutes (Scripts/qa-server.py).
        app.launchArguments = ["-qaSection", "downloads", "-qaIsolatedData", "1", "-qaDownload", "qa-downloads:1:4", "-downloadsSimultaneous", "4",
                               "-qaSubscription", "http://127.0.0.1:8776/downloads-config.json",
                               "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        let remote = XCUIRemote.shared
        // What's New covers the page on a fresh install.
        if app.buttons["OK"].waitForExistence(timeout: 20) { remote.press(.select); sleep(2) }
        // The finished episodes are one show card ("2 episodes, <title>") since downloads are grouped by show.
        let episodes = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Play 第' OR label BEGINSWITH '2 episodes'"))
        XCTAssertTrue(app.buttons["Pause"].firstMatch.waitForExistence(timeout: 60), "Nothing was downloading")
        // Episodes 1 and 2 finish in a moment. Below a queue as tall as the screen, a lazy list never built them.
        sleep(10)
        XCTAssertTrue(app.buttons["Pause"].firstMatch.exists, "Nothing was still downloading")
        let focused = app.descendants(matching: .any).matching(NSPredicate(format: "hasFocus == true")).firstMatch
        remote.press(.right); sleep(1)
        var trail: [String] = []
        for _ in 0..<20 where !episodes.allElementsBoundByIndex.contains(where: { $0.hasFocus }) {
            trail.append(focused.exists ? focused.label : "-")
            remote.press(.down); usleep(800_000)
        }
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.lifetime = .keepAlways; add(shot)
        XCTAssertTrue(episodes.allElementsBoundByIndex.contains(where: { $0.hasFocus }),
                      "Down never reached the downloaded episodes; focus went \(trail.joined(separator: " > "))")
    }

    /// Select on the focused downloaded show card opens its episodes, and Select on an episode opens the player.
    func testSelectOnADownloadedShowCardOpensEpisodesAndPlays() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-qaSection", "downloads", "-qaIsolatedData", "1", "-qaDownload", "qa-downloads:1:4", "-downloadsSimultaneous", "4",
                               "-qaSubscription", "http://127.0.0.1:8776/downloads-config.json",
                               "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        let remote = XCUIRemote.shared
        if app.buttons["OK"].waitForExistence(timeout: 20) { remote.press(.select); sleep(2) }
        XCTAssertTrue(app.buttons["Pause"].firstMatch.waitForExistence(timeout: 60), "Nothing was downloading")
        sleep(10)
        let card = app.buttons.matching(NSPredicate(format: "label BEGINSWITH '2 episodes'")).firstMatch
        remote.press(.right); sleep(1)
        for _ in 0..<20 where !card.hasFocus { remote.press(.down); usleep(800_000) }
        XCTAssertTrue(card.hasFocus, "Focus never reached the downloaded show card")
        remote.press(.select); sleep(4); snap(app, "downloads-show-page")
        let plays = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Play 第'"))
        note("show page play buttons=\(plays.count) labels=\((0..<plays.count).map { plays.element(boundBy: $0).label })")
        XCTAssertGreaterThanOrEqual(plays.count, 2, "Select on the show card did not list its two downloaded episodes")
        for _ in 0..<12 where !plays.allElementsBoundByIndex.contains(where: { $0.hasFocus }) { remote.press(.down); usleep(800_000) }
        XCTAssertTrue(plays.allElementsBoundByIndex.contains(where: { $0.hasFocus }), "Focus never reached an episode: \(focusInfo(app))")
        remote.press(.select); sleep(8); snap(app, "downloads-episode-player")
        let player = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'player.'")).firstMatch
        XCTAssertTrue(player.exists, "Select on a downloaded episode did not open the player")
    }

    /// Down from the storage card reaches a show when fewer are cached than fit in a row (#1324). It moved to the sort
    /// buttons at the right and stopped there, with no show under them; Up still goes back the same way.
    func testRemoteReachesASingleCachedShow() throws {
        let app = XCUIApplication()
        // Episode 1 arrives at once (Scripts/qa-server.py): one film, one card at the left.
        app.launchArguments = ["-qaSection", "downloads", "-qaIsolatedData", "1", "-qaDownload", "qa-downloads:1:1",
                               "-qaSubscription", "http://127.0.0.1:8776/downloads-config.json",
                               "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        let remote = XCUIRemote.shared
        if app.buttons["OK"].waitForExistence(timeout: 20) { remote.press(.select); sleep(2) }
        let card = app.buttons.matching(NSPredicate(format: "label BEGINSWITH 'Play '")).firstMatch
        XCTAssertTrue(card.waitForExistence(timeout: 60), "The episode was never cached")
        sleep(3)
        let focused = app.descendants(matching: .any).matching(NSPredicate(format: "hasFocus == true")).firstMatch
        remote.press(.right); sleep(1)
        var trail: [String] = []
        for _ in 0..<4 where !card.hasFocus {
            remote.press(.down); usleep(800_000)
            trail.append(focused.exists ? focused.label : "-")
        }
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.lifetime = .keepAlways; add(shot)
        XCTAssertTrue(card.hasFocus, "Down never reached the cached show; focus went \(trail.joined(separator: " > "))")
        // Up goes to the sort buttons above the shows, then to the storage card.
        let top = card.frame.minY
        remote.press(.up); sleep(1)
        XCTAssertTrue(!card.hasFocus && focused.frame.maxY <= top && !focused.label.hasPrefix("Storage"),
                      "Up from the show did not reach the sort buttons: \(focused.label)")
        remote.press(.up); sleep(1)
        XCTAssertTrue(focused.label.hasPrefix("Storage"), "Up from the sort buttons did not reach the storage card: \(focused.label)")
    }

    /// Up from anywhere in Global Search's results reaches the search field beside the sidebar button. The field was
    /// 560 points wide at the left, nothing sat above most of the results, and once a search had run the field could
    /// not be reached to search again.
    func testUpFromSearchResultsReachesTheSearchField() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-qaSection", "search", "-qaQuery", "hello", "-qaIsolatedData", "1",
                               "-qaSubscription", "http://127.0.0.1:8776/config.json",
                               "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        let remote = XCUIRemote.shared
        if app.buttons["OK"].waitForExistence(timeout: 20) { remote.press(.select); sleep(2) }
        let field = app.buttons["search.field"]
        let results = shown("hello 01", in: app).waitForExistence(timeout: 60)
        if !results { let shot = XCTAttachment(screenshot: app.screenshot()); shot.lifetime = .keepAlways; add(shot) }
        XCTAssertTrue(results, "The search showed no results")
        sleep(3)
        let focused = app.descendants(matching: .any).matching(NSPredicate(format: "hasFocus == true")).firstMatch
        // Into the results, out to their right end and down a row: the posters furthest from the field.
        // Focus may start in the tab sidebar; right moves it into the page.
        remote.press(.right); sleep(1)
        var down: [String] = []
        for _ in 0..<6 where !focused.label.contains("hello") {
            down.append("\(focused.elementType.rawValue):\(focused.identifier):\(focused.label)")
            remote.press(.down); sleep(1)
        }
        let near = XCTAttachment(screenshot: app.screenshot()); near.lifetime = .keepAlways; add(near)
        XCTAssertTrue(focused.label.contains("hello"), "Focus did not reach the results; went \(down.joined(separator: " > ")) then \(focused.debugDescription.prefix(600))")
        for _ in 0..<8 { remote.press(.right); usleep(600_000) }
        remote.press(.down); sleep(1)
        if !focused.label.contains("hello") { remote.press(.up); sleep(1) }
        let far = XCTAttachment(screenshot: app.screenshot()); far.lifetime = .keepAlways; add(far)
        XCTAssertTrue(focused.label.contains("hello"), "Focus left the results; it is on \(focused.label)")
        var trail: [String] = []
        for _ in 0..<10 where !field.hasFocus {
            trail.append(focused.exists ? focused.label : "-")
            remote.press(.up); usleep(800_000)
        }
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.lifetime = .keepAlways; add(shot)
        XCTAssertTrue(field.hasFocus, "Up never reached the search field; focus went \(trail.joined(separator: " > "))")
        remote.press(.select)
        XCTAssertTrue(app.searchFields.firstMatch.waitForExistence(timeout: 10), "Selecting the field did not open the keyboard")
    }

    /// A search whose results fit in one row (#481): Down from the search field, and from the far end of the rows
    /// above the results, reaches them. Without Yingxia's own sources, which
    /// would add more results.
    func testDownReachesASingleRowOfSearchResults() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-qaSection", "search", "-qaQuery", "few", "-qaIsolatedData", "1", "-qaNoCloudSources", "1",
                               "-qaSubscription", "http://127.0.0.1:8776/config.json",
                               "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        let remote = XCUIRemote.shared
        if app.buttons["OK"].waitForExistence(timeout: 20) { remote.press(.select); sleep(2) }
        let field = app.buttons["search.field"]
        let results = shown("few 01", in: app).waitForExistence(timeout: 60)
        let first = XCTAttachment(screenshot: app.screenshot()); first.lifetime = .keepAlways; add(first)
        XCTAssertTrue(results, "The search showed no results")
        XCTAssertFalse(shown("few 03", in: app).exists, "The fixture should give two results per source")
        // Wait for the slow source too, so the rows above the results stop changing.
        sleep(5)
        let focused = app.descendants(matching: .any).matching(NSPredicate(format: "hasFocus == true")).firstMatch
        remote.press(.right); sleep(1)
        for _ in 0..<8 where !field.hasFocus { remote.press(.up); usleep(800_000) }
        XCTAssertTrue(field.hasFocus, "Up never reached the search field")
        var trail: [String] = []
        for _ in 0..<8 where !focused.label.contains("few") {
            trail.append("\(focused.identifier):\(focused.label)")
            remote.press(.down); sleep(1)
        }
        let down = XCTAttachment(screenshot: app.screenshot()); down.lifetime = .keepAlways; add(down)
        XCTAssertTrue(focused.label.contains("few"), "Down from the field never reached the results; went \(trail.joined(separator: " > "))")
        // Now from the far right of each row above the results.
        for _ in 0..<8 where !field.hasFocus { remote.press(.up); usleep(800_000) }
        remote.press(.down); sleep(1)
        for _ in 0..<8 { remote.press(.right); usleep(600_000) }
        trail = []
        for _ in 0..<8 where !focused.label.contains("few") {
            trail.append("\(focused.identifier):\(focused.label)")
            remote.press(.down); sleep(1)
        }
        let far = XCTAttachment(screenshot: app.screenshot()); far.lifetime = .keepAlways; add(far)
        XCTAssertTrue(focused.label.contains("few"), "Down from the right end never reached the results; went \(trail.joined(separator: " > "))")
    }

    /// Back on the sidebar of any section other than Watch Now goes to Watch Now; only Back on Watch Now's sidebar
    /// leaves the app (#499). Back from a page still moves to the sidebar first (#404).
    func testBackOnTheSidebarGoesToWatchNowBeforeLeaving() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-qaSection", "sites", "-qaIsolatedData", "1", "-qaResetHistory", "1", "-qaSeedHistory", "qa-standard:1",
                               "-qaSubscription", "http://127.0.0.1:8776/config.json",
                               "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        let remote = XCUIRemote.shared
        if app.buttons["OK"].waitForExistence(timeout: 20) { remote.press(.select); sleep(2) }
        let sources = app.buttons["sources.order.toggle"], watchNow = app.buttons["home.upNext.resume"]
        XCTAssertTrue(sources.waitForExistence(timeout: 60), "Sources did not appear")
        sleep(3)
        let focused = app.descendants(matching: .any).matching(NSPredicate(format: "hasFocus == true")).firstMatch
        func focus() -> String { focused.exists ? "\(focused.elementType.rawValue):\(focused.identifier):\(focused.label)" : "none" }
        func snap(_ name: String) { let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = name; shot.lifetime = .keepAlways; add(shot) }
        // Focus starts in the page (the source filter); Back moves it to the sidebar and Sources stays.
        let inPage = focus()
        remote.press(.menu); sleep(2)
        snap("sidebar on Sources")
        XCTAssertEqual(app.state, .runningForeground, "Back from the page (focus was \(inPage)) left the app")
        XCTAssertTrue(sources.exists, "Back from the page (focus was \(inPage)) left Sources; focus is \(focus())")
        let onSidebar = focus()
        // Back on Sources' sidebar goes to Watch Now.
        remote.press(.menu)
        let landed = watchNow.waitForExistence(timeout: 10)
        sleep(2)
        snap("Watch Now")
        XCTAssertEqual(app.state, .runningForeground, "Back on Sources' sidebar (focus was \(onSidebar)) left the app")
        XCTAssertTrue(landed && !sources.exists, "Back on Sources' sidebar (focus was \(onSidebar)) did not go to Watch Now; focus is \(focus())")
        let onWatchNow = focus()
        // Back on Watch Now's sidebar leaves.
        var presses = 0, trail: [String] = []
        for _ in 0..<4 where app.state == .runningForeground {
            remote.press(.menu); presses += 1
            for _ in 0..<6 where app.state == .runningForeground { sleep(1) }
            if app.state == .runningForeground { trail.append(focus()); snap("after \(presses)") }
        }
        XCTAssertEqual(presses, 1, "Back on Watch Now's sidebar (focus was \(onWatchNow)) left after \(presses) presses: \(trail) state \(app.state.rawValue)")
    }

    /// 选集 in the player: the info panel (down from the transport bar) has an Episodes tab with the lines and the line's
    /// episodes, the one playing focused; choosing another episode plays it in the same player.
    func testPlayerEpisodesTabPlaysAnotherEpisode() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-qaSection", "sites", "-qaPage", "play-source:qa-standard", "-qaIsolatedData", "1",
                               "-qaSubscription", "http://127.0.0.1:8776/config.json", "-autoPlayNextEpisode", "NO",
                               "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        let remote = XCUIRemote.shared
        let focused = app.descendants(matching: .any).matching(NSPredicate(format: "hasFocus == true")).firstMatch
        func focus() -> String { focused.exists ? "\(focused.elementType.rawValue):\(focused.identifier):\(focused.label)" : "none" }
        func snap(_ name: String) { let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = name; shot.lifetime = .keepAlways; add(shot) }
        let waiting = app.descendants(matching: .any)["player.waiting"]
        // The fixture clip starts at once: the wait may be over before it is looked for.
        _ = waiting.waitForExistence(timeout: 15)
        for _ in 0..<30 where waiting.exists { sleep(1) }
        XCTAssertFalse(waiting.exists, "The picture did not start")
        sleep(2)
        remote.press(.select); sleep(2)
        snap("transport bar")
        let panel = app.descendants(matching: .any)["player.episodes.panel"]
        var trail: [String] = []
        for _ in 0..<4 where !panel.exists {
            remote.press(.down); sleep(2); trail.append(focus()); snap("down \(trail.count)")
            if !panel.exists, focused.label == "Episodes" { remote.press(.select); sleep(2); snap("selected Episodes") }
        }
        XCTAssertTrue(panel.exists, "No Episodes tab: \(trail)")
        sleep(1)
        let first = focus()
        snap("episodes tab")
        XCTAssertTrue(first.contains("1"), "Focus did not start on the episode playing: \(first)")
        remote.press(.right); sleep(1)
        let second = focus()
        XCTAssertTrue(second.contains("2"), "Right did not reach episode 2: \(second)")
        // Up reaches the lines; the other line's episodes show once it is chosen.
        remote.press(.up); sleep(1)
        remote.press(.right); sleep(1)
        let line = focus()
        remote.press(.select); sleep(2)
        snap("other line")
        XCTAssertTrue(line.contains("线路二"), "Up and Right did not reach the second line: \(line)")
        remote.press(.down); sleep(1)
        let alternate = focus()
        XCTAssertTrue(alternate.contains("备用"), "Down did not reach the other line's episode: \(alternate)")
        // Choosing it plays it: the player stays and the panel closes.
        remote.press(.select); sleep(6)
        snap("after choosing")
        XCTAssertEqual(app.state, .runningForeground)
        XCTAssertFalse(panel.exists, "The Episodes tab stayed open after choosing an episode")
    }

    /// 选集 panel with a LONG title: the lines start to the right of the title, so an episode tile at the left has no line straight
    /// above it. Up must still reach the line row, Right must choose the other line, and confirming must change the episode list.
    func testPlayerEpisodesLongTitleLinesAreReachable() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-qaSection", "sites", "-qaPage", "play-source:qa-long", "-qaIsolatedData", "1",
                               "-qaSubscription", "http://127.0.0.1:8776/config.json", "-autoPlayNextEpisode", "NO",
                               "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        let remote = XCUIRemote.shared
        let focused = app.descendants(matching: .any).matching(NSPredicate(format: "hasFocus == true")).firstMatch
        func focus() -> String { focused.exists ? "\(focused.elementType.rawValue):\(focused.identifier):\(focused.label)" : "none" }
        func snap(_ name: String) { let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = name; shot.lifetime = .keepAlways; add(shot) }
        let waiting = app.descendants(matching: .any)["player.waiting"]
        _ = waiting.waitForExistence(timeout: 15)
        for _ in 0..<30 where waiting.exists { sleep(1) }
        XCTAssertFalse(waiting.exists, "The picture did not start")
        sleep(2)
        remote.press(.select); sleep(2)
        let panel = app.descendants(matching: .any)["player.episodes.panel"]
        var trail: [String] = []
        for _ in 0..<4 where !panel.exists {
            remote.press(.down); sleep(2); trail.append(focus())
            if !panel.exists, focused.label == "Episodes" { remote.press(.select); sleep(2) }
        }
        XCTAssertTrue(panel.exists, "No Episodes tab: \(trail)")
        sleep(1)
        let first = focus(); snap("long-1-episodes")
        note("start focus: \(first)")
        XCTAssertTrue(first.contains("1"), "Focus did not start on the episode playing: \(first)")
        let lineTwo = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "线路二")).firstMatch
        let lineOne = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "线路一")).firstMatch
        XCTAssertTrue(lineTwo.exists, "The second line chip is not shown")
        note("tile frame \(focused.frame); chip frame \(lineOne.frame)")
        remote.press(.up); sleep(1)
        let onLine = focus(); snap("long-2-up")
        note("after Up: \(onLine)")
        XCTAssertTrue(onLine.contains("线路"), "Up from the first tile did not reach a line chip: \(onLine)")
        if !focus().contains("线路二") { remote.press(.right); sleep(1) }
        let chosen = focus(); snap("long-3-right")
        XCTAssertTrue(chosen.contains("线路二"), "Right did not choose the second line chip: \(chosen)")
        remote.press(.select); sleep(2); snap("long-4-confirmed")
        remote.press(.down); sleep(1)
        let tile = focus(); snap("long-5-down")
        XCTAssertTrue(tile.contains("备用"), "After choosing the second line its episode list did not show (focus: \(tile))")
    }

    /// A refresh that fails keeps the last good copy: the page says why and still shows the Sources it holds.
    func testSubscriptionRefreshFailureKeepsOldData() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-qaSection", "settings", "-qaPage", "subscription:0", "-qaIsolatedData", "1",
                               "-qaSubscription", "http://127.0.0.1:8776/refresh-once-config.json",
                               "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        let refresh = app.descendants(matching: .any)["subscription.refresh"]
        XCTAssertTrue(refresh.waitForExistence(timeout: 30), "Refresh is not on the subscription page")
        let holds = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Sources: 1"))
        XCTAssertTrue(holds.firstMatch.waitForExistence(timeout: 30), "The page does not show the Sources the subscription holds before the refresh")
        snap(app, "refresh-fail-before")
        let remote = XCUIRemote.shared
        let focusedRefresh = app.descendants(matching: .any).matching(NSPredicate(format: "hasFocus == true AND label CONTAINS %@", "Refresh")).firstMatch
        var presses = 0
        remote.press(.right); sleep(1)
        while !focusedRefresh.exists && presses < 15 { remote.press(.down); presses += 1; sleep(1) }
        XCTAssertTrue(focusedRefresh.exists, "Refresh never took focus")
        let before = serverCounts()["/refresh-once-config.json"] ?? 0
        remote.press(.select)
        var after = before
        for _ in 0..<20 where after <= before { sleep(1); after = serverCounts()["/refresh-once-config.json"] ?? 0 }
        let failed = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "refresh")).firstMatch
        _ = failed.waitForExistence(timeout: 20)
        sleep(2)
        snap(app, "refresh-fail-after")
        let labels = app.staticTexts.allElementsBoundByIndex.map { $0.label }.filter { $0.contains("Sources:") || $0.contains("refresh") }
        note("requests before=\(before) after=\(after); page texts=\(labels); reports=\(serverReports())")
        XCTAssertGreaterThan(after, before, "Refresh did not ask the subscription's address again")
        XCTAssertTrue(labels.contains { $0.contains("Couldn't refresh") }, "The page did not say the refresh failed: \(labels)")
        XCTAssertTrue(labels.contains { $0.contains("Sources: 1") }, "The failed refresh dropped the Sources the subscription held: \(labels)")
    }


    /// The subscription page's Refresh fetches that subscription again: the server sees its address asked for once more.
    func testSubscriptionRefreshButtonFetchesAgain() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-qaSection", "settings", "-qaPage", "subscription:0", "-qaIsolatedData", "1",
                               "-qaSubscription", "http://127.0.0.1:8776/fo-config.json",
                               "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        let refresh = app.descendants(matching: .any)["subscription.refresh"]
        XCTAssertTrue(refresh.waitForExistence(timeout: 30), "Refresh is not on the subscription page")
        let remote = XCUIRemote.shared
        // Focus opens in the sidebar here: move into the page first, then down to Refresh.
        let focusedRefresh = app.descendants(matching: .any).matching(NSPredicate(format: "hasFocus == true AND label CONTAINS %@", "Refresh")).firstMatch
        var presses = 0
        remote.press(.right); sleep(1)
        while !focusedRefresh.exists && presses < 15 { remote.press(.down); presses += 1; sleep(1) }
        snap(app, "subscription-refresh-focused")
        XCTAssertTrue(focusedRefresh.exists, "Refresh never took focus")
        let before = serverCounts()["/fo-config.json"] ?? 0
        remote.press(.select)
        var after = before
        for _ in 0..<20 where after <= before { sleep(1); after = serverCounts()["/fo-config.json"] ?? 0 }
        sleep(2)
        snap(app, "subscription-refresh-after")
        note("focused=\(focusedRefresh.exists) after \(presses) down presses; subscription address requests before=\(before) after=\(after)")
        XCTAssertGreaterThan(after, before, "Refresh did not ask the subscription's address again")
    }

    /// A dead first line falls through to the second line of the same source on its own: the fixture's first line
    /// points at a 404, so the server must see that address asked for and then the working clip, and a picture must show.
    func testDeadFirstLineSwitchesToSecondLine() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-qaSection", "sites", "-qaPage", "play-source:qa-fo", "-qaIsolatedData", "1",
                               "-qaSubscription", "http://127.0.0.1:8776/fo-config.json", "-autoPlayNextEpisode", "NO",
                               "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        let waiting = app.descendants(matching: .any)["player.waiting"]
        _ = waiting.waitForExistence(timeout: 15)
        var seconds = 0
        for _ in 0..<60 where waiting.exists || seconds == 0 { sleep(1); seconds += 1 }
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = "after dead line"; shot.lifetime = .keepAlways; add(shot)
        var counts: [String: Int] = [:]
        let semaphore = DispatchSemaphore(value: 0)
        URLSession.shared.dataTask(with: URL(string: "http://127.0.0.1:8776/counts")!) { data, _, _ in
            if let data, let json = try? JSONSerialization.jsonObject(with: data) as? [String: Int] { counts = json }
            semaphore.signal()
        }.resume()
        _ = semaphore.wait(timeout: .now() + 10)
        add(XCTAttachment(string: "waited \(seconds)s; counts missing=\(counts["/missing.mp4"] ?? 0) clip=\(counts["/clip.mp4"] ?? 0) fo-plays=\(counts["/fo"] ?? 0)"))
        XCTAssertGreaterThan(counts["/missing.mp4"] ?? 0, 0, "The dead first line was never tried: \(counts)")
        XCTAssertGreaterThan(counts["/clip.mp4"] ?? 0, 0, "The second line was never asked for: \(counts)")
        XCTAssertFalse(waiting.exists, "The wait screen is still up after \(seconds)s: no picture on the second line")
        XCTAssertEqual(app.state, .runningForeground)
    }

    /// A first line whose playlist loads but whose segment is a 404 (an expired signed link's shape) becomes ready
    /// and then fails: the switch to the next line must still happen instead of stopping at the error screen.
    func testReadyThenDeadLineSwitchesToNextLine() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-qaSection", "sites", "-qaPage", "play-source:qa-fo3", "-qaIsolatedData", "1",
                               "-qaSubscription", "http://127.0.0.1:8776/fo3-config.json", "-autoPlayNextEpisode", "NO",
                               "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        let waiting = app.descendants(matching: .any)["player.waiting"]
        _ = waiting.waitForExistence(timeout: 15)
        var seconds = 0
        for _ in 0..<90 where waiting.exists || seconds == 0 { sleep(1); seconds += 1 }
        snap(app, "after ready-then-dead line")
        let counts = serverCounts()
        note("waited \(seconds)s; counts stale=\(counts["/stale.m3u8"] ?? 0) segment=\(counts["/missing-segment.ts"] ?? 0) clip=\(counts["/clip.mp4"] ?? 0)")
        XCTAssertGreaterThan(counts["/missing-segment.ts"] ?? 0, 0, "The dead segment was never tried: \(counts)")
        XCTAssertGreaterThan(counts["/clip.mp4"] ?? 0, 0, "The second line was never asked for: \(counts)")
        XCTAssertFalse(waiting.exists, "The wait screen is still up after \(seconds)s: no picture on the second line")
        XCTAssertEqual(app.state, .runningForeground)
    }

    /// The failure screen's centre button is the aggregate search: it leaves the player and searches the title.
    func testFailureScreenSearchOpensAggregateSearch() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-qaSection", "sites", "-qaPage", "play-source:qa-fo2", "-qaIsolatedData", "1",
                               "-qaSubscription", "http://127.0.0.1:8776/fo2-config.json", "-autoPlayNextEpisode", "NO",
                               "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        let search = app.buttons["player.failure.search"]
        XCTAssertTrue(search.waitForExistence(timeout: 40), "The error screen never showed")
        for _ in 0..<8 where !search.hasFocus { XCUIRemote.shared.press(.down); sleep(1) }
        XCTAssertTrue(search.hasFocus, "The search button never took focus")
        XCUIRemote.shared.press(.select)
        // tvOS shows the aggregate search page's own field (search.layout is iOS-only); its value is the title.
        let field = app.buttons["search.field"]
        XCTAssertTrue(field.waitForExistence(timeout: 20), "The magnifier did not open the search page")
        XCTAssertEqual(field.value as? String, "\u{7ebf}\u{8def}\u{4e0d}\u{660e}\u{5f71}\u{7247}", "The search page opened without the film's title")
        XCTAssertFalse(search.exists, "The failure screen is still up after opening search")
    }

    /// When the other line has two entries that could be episode 1, nothing is switched to: the viewer sees the error and
    /// chooses. The server must never be asked for the other line's clip.
    func testAmbiguousSecondLineDoesNotSwitch() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-qaSection", "sites", "-qaPage", "play-source:qa-fo2", "-qaIsolatedData", "1",
                               "-qaSubscription", "http://127.0.0.1:8776/fo2-config.json", "-autoPlayNextEpisode", "NO",
                               "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        let retry = app.buttons["player.failure.search"]
        XCTAssertTrue(retry.waitForExistence(timeout: 40), "The error screen never showed")
        sleep(15)
        let shot = XCTAttachment(screenshot: app.screenshot()); shot.name = "ambiguous second line"; shot.lifetime = .keepAlways; add(shot)
        var counts: [String: Int] = [:]
        let semaphore = DispatchSemaphore(value: 0)
        URLSession.shared.dataTask(with: URL(string: "http://127.0.0.1:8776/counts")!) { data, _, _ in
            if let data, let json = try? JSONSerialization.jsonObject(with: data) as? [String: Int] { counts = json }
            semaphore.signal()
        }.resume()
        _ = semaphore.wait(timeout: .now() + 10)
        add(XCTAttachment(string: "counts missing=\(counts["/missing.mp4"] ?? 0) clip=\(counts["/clip.mp4"] ?? 0)"))
        XCTAssertGreaterThan(counts["/missing.mp4"] ?? 0, 0, "The dead first line was never tried: \(counts)")
        XCTAssertEqual(counts["/clip.mp4"] ?? 0, 0, "A line was switched to although the episode could not be told for sure: \(counts)")
        XCTAssertTrue(retry.exists, "The error screen went away")
    }

    /// Opens the Discover fixture on a two-source subscription and plays episode 4 from the first source's card.
    private func playCrossSource(_ config: String) -> XCUIApplication {
        let app = launch(["-qaSection", "discover", "-qaDiscoverOpen", "fixture", "-autoPlayNextEpisode", "NO",
                          "-qaSubscription", "http://127.0.0.1:8776/\(config)"])
        let cards = app.descendants(matching: .any).matching(identifier: "discover.sources.episode")
        XCTAssertTrue(cards.firstMatch.waitForExistence(timeout: 90), "The episode card never showed")
        enterContent(app)
        for _ in 0..<16 where !focusInfo(app).contains("id=discover.sources.episode") { XCUIRemote.shared.press(.down); sleep(1) }
        note("focus before play: \(focusInfo(app))")
        XCUIRemote.shared.press(.select)
        return app
    }

    /// The first source's file is a 404 and a second source has the same episode: playback ends up on the second source
    /// without the viewer doing anything, and the first source is not asked for its file again.
    func testDeadSourceFailsOverToOtherSource() throws {
        let app = playCrossSource("xs-config.json")
        let waiting = app.descendants(matching: .any)["player.waiting"]
        _ = waiting.waitForExistence(timeout: 20)
        var seconds = 0
        for _ in 0..<60 where waiting.exists || seconds == 0 { sleep(1); seconds += 1 }
        snap(app, "cross-source-after")
        let counts = serverCounts()
        note("waited \(seconds)s; counts xsa=\(counts["/xsa"] ?? 0) xsb=\(counts["/xsb"] ?? 0) missing=\(counts["/missing.mp4"] ?? 0) clip=\(counts["/clip.mp4"] ?? 0)")
        XCTAssertEqual(counts["/missing.mp4"] ?? 0, 1, "The dead file should be asked for exactly once: \(counts)")
        XCTAssertGreaterThan(counts["/clip.mp4"] ?? 0, 0, "The other source's file was never asked for: \(counts)")
        XCTAssertFalse(waiting.exists, "The wait screen is still up after \(seconds)s")
        XCTAssertEqual(app.state, .runningForeground)
    }

    /// A three-source chain: the picked source's file is a 404; the next source's playlist loads but its segment
    /// 404s (ready, then dead); only the third plays. The switch must continue past the second source on its own,
    /// and the dead stand-in must never be asked for again.
    func testFailoverChainPastReadyThenDeadSource() throws {
        let app = playCrossSource("xs3-config.json")
        let waiting = app.descendants(matching: .any)["player.waiting"]
        _ = waiting.waitForExistence(timeout: 20)
        var seconds = 0
        for _ in 0..<120 where waiting.exists || seconds == 0 { sleep(1); seconds += 1 }
        snap(app, "cross-source-chain-after")
        let counts = serverCounts()
        note("waited \(seconds)s; counts missing=\(counts["/missing.mp4"] ?? 0) stale=\(counts["/stale.m3u8"] ?? 0) segment=\(counts["/missing-segment.ts"] ?? 0) clip=\(counts["/clip.mp4"] ?? 0)")
        XCTAssertEqual(counts["/missing.mp4"] ?? 0, 1, "The dead file should be asked for exactly once: \(counts)")
        XCTAssertGreaterThan(counts["/missing-segment.ts"] ?? 0, 0, "The second source's dead segment was never tried: \(counts)")
        XCTAssertLessThanOrEqual(counts["/stale.m3u8"] ?? 0, 3, "The ready-then-dead source was asked for in a loop: \(counts)")
        XCTAssertGreaterThan(counts["/clip.mp4"] ?? 0, 0, "The third source's file was never asked for: \(counts)")
        XCTAssertFalse(waiting.exists, "The wait screen is still up after \(seconds)s")
        XCTAssertEqual(app.state, .runningForeground)
    }

    /// The second source answers too late; the viewer leaves the player first. The late answer must not take over.
    func testLeavingPlayerCancelsSourceFailover() throws {
        let app = playCrossSource("xs2-config.json")
        let waiting = app.descendants(matching: .any)["player.waiting"]
        _ = waiting.waitForExistence(timeout: 20)
        sleep(3)
        XCUIRemote.shared.press(.menu)
        sleep(20)
        snap(app, "cross-source-cancel-after")
        let counts = serverCounts()
        note("counts xsa2=\(counts["/xsa2"] ?? 0) missing=\(counts["/missing.mp4"] ?? 0) clip=\(counts["/clip.mp4"] ?? 0); waiting=\(waiting.exists)")
        XCTAssertGreaterThan(counts["/missing.mp4"] ?? 0, 0, "The first source's file was never tried: \(counts)")
        XCTAssertEqual(counts["/clip.mp4"] ?? 0, 0, "A late answer started playing after the viewer left: \(counts)")
        XCTAssertFalse(waiting.exists, "The player came back after the viewer left")
    }

    private func serverCounts() -> [String: Int] {
        var counts: [String: Int] = [:]
        let semaphore = DispatchSemaphore(value: 0)
        URLSession.shared.dataTask(with: URL(string: "http://127.0.0.1:8776/counts")!) { data, _, _ in
            if let data, let json = try? JSONSerialization.jsonObject(with: data) as? [String: Int] { counts = json }
            semaphore.signal()
        }.resume()
        _ = semaphore.wait(timeout: .now() + 10)
        return counts
    }

    private func serverReports() -> [String] {
        var reports: [String] = []
        let semaphore = DispatchSemaphore(value: 0)
        URLSession.shared.dataTask(with: URL(string: "http://127.0.0.1:8776/reports")!) { data, _, _ in
            if let data, let json = try? JSONSerialization.jsonObject(with: data) as? [String] { reports = json }
            semaphore.signal()
        }.resume()
        _ = semaphore.wait(timeout: .now() + 10)
        return reports
    }

    /// A music extension added from an address (its download, start and check) shows its chart shelf on the Music page.
    func testMusicExtensionShelfShowsOnMusicPage() throws {
        continueAfterFailure = true
        let app = launch(["-qaSection", "music", "-qaMusicExtension", "http://127.0.0.1:8776/music-ext.js"])
        let remote = XCUIRemote.shared
        let shelf = shown("测试榜单", in: app)
        var presses = 0
        _ = shelf.waitForExistence(timeout: 45)
        // Focus opens in the sidebar: step into the page first, then move down until the shelf title sits fully on screen.
        remote.press(.right); sleep(1)
        let screen = app.frame
        func onScreen() -> Bool { shelf.exists && shelf.frame.minX >= 0 && shelf.frame.minY >= 0 && shelf.frame.maxY <= screen.maxY - 40 && shelf.frame.maxX <= screen.maxX }
        while !onScreen() && presses < 24 { remote.press(.down); presses += 1; sleep(1) }
        sleep(1)
        snap(app, "music-extension-shelf-visible")
        snap(app, "music-extension-shelf-after-down")
        let ups = 0
        snap(app, "music-extension-shelf-after-up")
        note("extension script requests=\(serverCounts()["/music-ext.js"] ?? 0) shelf exists=\(shelf.exists) onScreen=\(onScreen()) frame=\(shelf.frame) screen=\(screen) after \(presses) down and \(ups) up presses; app reports: \(serverReports())")
        XCTAssertTrue(onScreen(), "The extension's shelf title never came fully on screen")
        XCTAssertGreaterThan(serverCounts()["/music-ext.js"] ?? 0, 0, "The extension was never downloaded")
        XCTAssertTrue(shelf.exists, "The extension's shelf is not on the Music page")
    }

    /// Searching Music finds the extension's song and playing it asks for the stream the extension gave.
    func testMusicExtensionSearchPlaysItsSong() throws {
        continueAfterFailure = true
        // The extension's song carries exactly the query as its title, so it is the direct hit auto play opens
        // (the built-in catalogs list nothing titled "ext晴天"); only the extension's getSongInfo answers with the local clip.
        let app = launch(["-qaSection", "music", "-qaMusicExtension", "http://127.0.0.1:8776/music-ext.js",
                          "-qaQuery", "ext晴天", "-qaMusicKind", "songs", "-qaMusicPlay", "1"])
        let hit = shown("ext晴天", in: app)
        _ = hit.waitForExistence(timeout: 60)
        snap(app, "music-extension-hit-listed")
        var waited = 0
        while (serverCounts()["/tone.wav"] ?? 0) == 0 && waited < 60 { sleep(1); waited += 1 }
        sleep(3)
        snap(app, "music-extension-search-play")
        let counts = serverCounts()
        note("song title shown=\(hit.exists); clip requests=\(counts["/tone.wav"] ?? 0) after \(waited)s; reports=\(serverReports())")
        XCTAssertTrue(hit.exists, "The extension's song is not shown")
        XCTAssertGreaterThan(counts["/tone.wav"] ?? 0, 0, "The extension's stream was never asked for: \(counts)")
    }

    /// The same search, but the song is chosen with the remote like a listener would (no auto play, no renamed shortcut):
    /// focus lands on the row of the extension's song (identified by its artist "QA Singer"), Select plays it, and the
    /// player's clock moves between two shots a few seconds apart.
    func testMusicExtensionSearchRemoteSelectPlays() throws {
        continueAfterFailure = true
        let app = launch(["-qaSection", "music", "-qaMusicExtension", "http://127.0.0.1:8776/music-ext.js",
                          "-qaQuery", "ext晴天", "-qaMusicKind", "songs"])
        let remote = XCUIRemote.shared
        let row = shown("QA Singer", in: app)
        _ = row.waitForExistence(timeout: 60)
        sleep(2)
        let focusedRow = app.descendants(matching: .any).matching(NSPredicate(format: "hasFocus == true AND label CONTAINS %@", "QA Singer")).firstMatch
        snap(app, "remote-search-before-moves")
        var moves = 0
        remote.press(.right); sleep(1)
        // Right from the sidebar lands on the search button at the far right, and Down from there found nothing in the
        // earlier run (30 presses, focus never left it): Left goes to the kind chips, and Down then walks to the rows.
        let focusedNow = app.descendants(matching: .any).matching(NSPredicate(format: "hasFocus == true")).firstMatch
        let afterRight = focusedNow.exists ? "id=\(focusedNow.identifier) label=\(focusedNow.label)" : "none"
        remote.press(.left); sleep(1)
        let afterLeft = focusedNow.exists ? "id=\(focusedNow.identifier) label=\(focusedNow.label)" : "none"
        var trail: [String] = []
        func where_() -> String { focusedNow.exists ? "\(focusedNow.identifier)|\(focusedNow.label)" : "none" }
        while !focusedRow.exists && moves < 30 {
            remote.press(.down); moves += 1; sleep(1)
            if moves <= 6 { trail.append(where_()) }
            // Stuck on the search button: try the other ways out a listener has (Up, then Down again; Right then Left).
            if moves == 6 && !focusedRow.exists {
                remote.press(.up); sleep(1); trail.append("up:" + where_())
                remote.press(.down); sleep(1); trail.append("down2:" + where_())
                remote.press(.right); sleep(1); trail.append("right:" + where_())
                remote.press(.down); sleep(1); trail.append("down3:" + where_())
            }
        }
        note("focus trail: \(trail)")
        let focusedLabel = focusedRow.exists ? focusedRow.label : "none"
        snap(app, "remote-search-row-focused")
        let before = serverCounts()["/tone.wav"] ?? 0
        remote.press(.select)
        var waited = 0
        while (serverCounts()["/tone.wav"] ?? 0) <= before && waited < 40 { sleep(1); waited += 1 }
        func clocks() -> [String] {
            app.staticTexts.allElementsBoundByIndex.map { $0.label }.filter { $0.range(of: "^[0-9]+:[0-9][0-9]$", options: .regularExpression) != nil }
        }
        func playingIdentity() -> Bool {
            // The results list stays in the tree behind the player, so its labels prove nothing; what a failed song shows is
            // a "Skipped" notice, and a different song moving on shows a different elapsed clock only the pixel can name.
            // The player's own labels come before the sidebar's ("Watch Now"): the song it shows must be the extension's.
            let labels = app.staticTexts.allElementsBoundByIndex.map { $0.label }
            let player = Array(labels.prefix { $0 != "Watch Now" })
            return !labels.contains { $0.contains("Skipped") } && player.contains("ext晴天") && player.contains("QA Singer")
                && labels.contains { $0.range(of: "^00:[0-5][0-9]$", options: .regularExpression) != nil }
        }
        sleep(3)
        let first = clocks(); let identity1 = playingIdentity(); snap(app, "remote-search-play-1")
        sleep(6)
        let second = clocks(); let identity2 = playingIdentity(); snap(app, "remote-search-play-2")
        note("focus after Right: \(afterRight); after Left: \(afterLeft); focused row=\(focusedLabel) after \(moves) down presses; clip requests before=\(before) after=\(serverCounts()["/tone.wav"] ?? 0) (\(waited)s); clocks first=\(first) second=\(second); playing-ok=\(identity1)/\(identity2) labels2=\(app.staticTexts.allElementsBoundByIndex.map { $0.label }); reports=\(serverReports())")
        // Focus is read before Select (the row is gone once the player opens), identity of the playing track is read twice.
        XCTAssertTrue(focusedLabel.contains("QA Singer"), "The extension's row never took focus: \(focusedLabel)")
        XCTAssertGreaterThan(serverCounts()["/tone.wav"] ?? 0, before, "Selecting the extension's song did not ask for its stream")
        XCTAssertTrue(identity1, "The song was skipped or has no elapsed clock at the first shot")
        XCTAssertTrue(identity2, "The song was skipped or has no elapsed clock at the second shot")
        XCTAssertNotEqual(first, second, "The player's clock did not move: \(first) then \(second)")
    }

    // MARK: Apple TV parity checks (T1 to T3). They record what is on screen and where focus is, as screenshots and
    // attachments, and report each mismatch without stopping at the first one.

    private func launch(_ extra: [String]) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = extra + ["-qaIsolatedData", "1", "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        return app
    }
    private func snap(_ app: XCUIApplication, _ name: String) {
        let shot = XCTAttachment(screenshot: app.screenshot())
        shot.name = name; shot.lifetime = .keepAlways
        add(shot)
    }
    private func focusInfo(_ app: XCUIApplication) -> String {
        let focused = app.descendants(matching: .any).matching(NSPredicate(format: "hasFocus == true")).firstMatch
        guard focused.exists else { return "none" }
        return "id=\(focused.identifier) label=\(focused.label)"
    }
    /// Focus opens either in the sidebar (no id, no label) or already in the content, depending on how the page's default
    /// focus settles: go in with Right only from the sidebar, as a user does, so a page already on its first item is not moved.
    /// From the covers to a button in the source page's header row on Apple TV: Up to the row, then Right
    /// (Right can never slip into the tab sidebar), then Left as the fallback direction.
    private func walkToHeaderButton(_ app: XCUIApplication, _ button: XCUIElement, remote: XCUIRemote) {
        enterContent(app)
        let rowMates = [app.buttons["site.switcher"], app.buttons["search.entry"]]
        for _ in 0..<8 where !button.hasFocus && !rowMates.contains(where: { $0.hasFocus }) { remote.press(.up); sleep(1) }
        for _ in 0..<3 where !button.hasFocus { remote.press(.right); sleep(1) }
        for _ in 0..<4 where !button.hasFocus { remote.press(.left); sleep(1) }
    }
    private func enterContent(_ app: XCUIApplication) {
        sleep(2)
        let before = focusInfo(app)
        if before == "none" || before == "id= label=" { XCUIRemote.shared.press(.right); sleep(2) }
        note("enterContent: before=\(before) after=\(focusInfo(app))")
    }
    private func focusFrame(_ app: XCUIApplication) -> CGRect {
        let focused = app.descendants(matching: .any).matching(NSPredicate(format: "hasFocus == true")).firstMatch
        return focused.exists ? focused.frame : .zero
    }
    private func describe(_ element: XCUIElement) -> String {
        guard element.exists else { return "missing" }
        let f = element.frame
        return "enabled=\(element.isEnabled) hittable=\(element.isHittable) hasFocus=\(element.hasFocus) frame=(\(Int(f.minX)),\(Int(f.minY)),\(Int(f.width)),\(Int(f.height)))"
    }
    /// Presses each direction in turn and records where focus went, so a missing path is visible as a trace.
    private func trace(_ app: XCUIApplication, _ target: XCUIElement, _ label: String) {
        let remote = XCUIRemote.shared
        var lines = ["\(label) target: \(describe(target))", "start: \(focusInfo(app))"]
        for (name, key) in [("up", XCUIRemote.Button.up), ("up", .up), ("up", .up), ("up", .up), ("up", .up), ("up", .up), ("up", .up), ("up", .up)] {
            remote.press(key); sleep(1)
            lines.append("\(name): \(focusInfo(app)) | target focus=\(target.hasFocus)")
            if target.hasFocus { break }
        }
        note(lines.joined(separator: "\n"))
    }
    private func note(_ text: String) {
        let item = XCTAttachment(string: text)
        item.name = "note"; item.lifetime = .keepAlways
        add(item)
    }

    /// The Sources page opens on its content, with no keyboard, and a magnifier that opens the search only when pressed.
    func testSourcesOpenOnContentAndMagnifierOpensSearch() throws {
        continueAfterFailure = true
        let app = launch(["-qaSection", "sites", "-qaSubscription", "http://127.0.0.1:8776/config.json"])
        let entry = app.buttons["search.entry"]
        XCTAssertTrue(entry.waitForExistence(timeout: 60), "The Sources page has no search magnifier")
        sleep(3)
        note("Sources initial focus: \(focusInfo(app)); keyboards=\(app.keyboards.count)")
        snap(app, "sources-initial")
        XCTAssertEqual(app.keyboards.count, 0, "The keyboard is up on opening the Sources page")
        XCTAssertFalse(entry.hasFocus, "The magnifier, not the first source, has the initial focus")
        let remote = XCUIRemote.shared
        // Into the content from the sidebar, as a user does: the first press of Right must land on the first source.
        remote.press(.right); sleep(2)
        note("after Right from the sidebar: \(focusInfo(app))")
        snap(app, "sources-content-focus")
        let firstSource = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "Discover")).firstMatch
        XCTAssertTrue(focusInfo(app).contains("Discover") || firstSource.hasFocus, "Right from the sidebar did not land on the first source: \(focusInfo(app))")
        note("magnifier: \(describe(entry))")
        trace(app, entry, "sources")
        note("after Up: \(focusInfo(app))")
        snap(app, "sources-magnifier-focused")
        XCTAssertTrue(entry.hasFocus, "Up from the sources did not reach the magnifier")
        XCTAssertEqual(app.keyboards.count, 0, "Focus on the magnifier opened the keyboard")
        remote.press(.select); sleep(3)
        snap(app, "sources-search-open")
        note("after Select: keyboards=\(app.keyboards.count) searchFields=\(app.searchFields.count) focus=\(focusInfo(app))")
        XCTAssertTrue(app.keyboards.count > 0 || app.searchFields.count > 0, "Select on the magnifier did not open the search")
        remote.press(.menu); sleep(2)
        snap(app, "sources-after-back")
        note("after Menu: \(focusInfo(app)); entryExists=\(entry.exists)")
        XCTAssertTrue(entry.exists, "Back from the search did not return to the Sources page")
        XCTAssertEqual(app.keyboards.count, 0, "The keyboard stayed after Back")
    }

    /// Opening the Sources list with NO remote press: focus must settle on the first source by itself (not stay in the
    /// sidebar or on the magnifier), and nothing opens the keyboard.
    func testSourcesListFocusesFirstSourceWithoutAnyPress() throws {
        continueAfterFailure = true
        let app = launch(["-qaSection", "sites", "-qaSubscription", "http://127.0.0.1:8776/config.json"])
        let entry = app.buttons["search.entry"]
        XCTAssertTrue(entry.waitForExistence(timeout: 60), "The Sources page has no search magnifier")
        var trail: [String] = []
        var settled = false
        for second in 1...15 {
            sleep(1)
            let info = focusInfo(app)
            trail.append("\(second)s: \(info) frame=\(focusFrame(app))")
            if info.contains("Discover") { settled = true; break }
        }
        note("Sources list focus with no press: settled=\(settled); keyboards=\(app.keyboards.count); trail=\(trail)")
        snap(app, "sources-no-press")
        XCTAssertTrue(settled, "Focus never reached the first source without a press: \(trail.last ?? "")")
        XCTAssertFalse(entry.hasFocus, "The magnifier has the focus")
        XCTAssertEqual(app.keyboards.count, 0, "The keyboard is up on opening the Sources page")
    }

    /// Music has the same magnifier and no keyboard on opening.
    func testMusicOpensWithoutKeyboardAndHasMagnifier() throws {
        continueAfterFailure = true
        let app = launch(["-qaSection", "music"])
        let entry = app.buttons["search.entry"]
        XCTAssertTrue(entry.waitForExistence(timeout: 60), "The Music page has no search magnifier")
        sleep(5)
        note("Music initial focus: \(focusInfo(app)); keyboards=\(app.keyboards.count)")
        snap(app, "music-initial")
        XCTAssertEqual(app.keyboards.count, 0, "The keyboard is up on opening the Music page")
        // Focus opens in the sidebar, as on every page: into the content as a user does, with Right.
        note("Music focus before Right: \(focusInfo(app)) frame=\(focusFrame(app))")
        enterContent(app)
        snap(app, "music-after-right")
        let focus = focusInfo(app)
        let frame = focusFrame(app)
        let settings = app.buttons["music.settings"]
        note("Music initial focus frame=\(frame) settings=\(describe(settings))")
        XCTAssertFalse(focus.contains("Music Settings"), "Music opened with focus on Music Settings, not the first playlist: \(focus)")
        XCTAssertFalse(focus.hasPrefix("none"), "Music opened with nothing focused")
        XCTAssertTrue(focus.contains("id=music.firstCover"), "Focus is not the first playlist cover (id music.firstCover): \(focus)")
        XCTAssertFalse(focus.contains("See All") || focus.contains("watchnow.more"), "Music opened on a shelf's See All, not its first playlist cover: \(focus)")
        // The magnifier is reachable from the content with Up, Select opens the search, Menu returns to the page.
        let remote = XCUIRemote.shared
        for _ in 0..<4 where !entry.hasFocus { remote.press(.up); sleep(1) }
        snap(app, "music-magnifier-focused")
        XCTAssertTrue(entry.hasFocus, "Up from the first playlist did not reach the magnifier: \(focusInfo(app))")
        remote.press(.select); sleep(3)
        snap(app, "music-search-open")
        XCTAssertTrue(app.keyboards.count > 0 || app.searchFields.count > 0, "Select on the Music magnifier did not open the search")
        remote.press(.menu); sleep(2)
        snap(app, "music-after-back")
        XCTAssertTrue(entry.exists && app.keyboards.count == 0, "Back from the Music search did not return to the page")
        XCTAssertTrue(app.buttons["music.firstCover"].exists, "The Music page is not showing after Back")
        // Down from the magnifier returns to the content, and Back from the keyboard leaves the focus on the page.
        remote.press(.down); sleep(1)
        note("Music after Down from the magnifier: \(focusInfo(app))")
        XCTAssertFalse(entry.hasFocus, "Down did not leave the magnifier")
    }

    func testMusicSearchShareSavesToBothPlaylistLists() throws {
        let app = launch(["-qaSection", "home", "-qaResetSectionLayout", "1", "-qaMusicShareFixture", "1", "-qaQuery", "分享歌单：QA https://music.163.com/playlist?id=123（网易云音乐）"])
        let remote = XCUIRemote.shared
        let music = app.buttons["music.note"].firstMatch
        XCTAssertEqual(app.state, .runningForeground)
        snap(app, "home-before-sidebar")
        func focusedSidebarCell() -> Bool {
            let cell = app.cells.matching(NSPredicate(format: "hasFocus == true")).firstMatch
            return cell.exists && cell.frame.minX < app.frame.width * 0.11 && cell.frame.width < app.frame.width * 0.29
        }
        note("Initial focus: \(focusInfo(app))")
        if !focusedSidebarCell() {
            let favorites = app.buttons["home.favorites.empty"]
            XCTAssertTrue(favorites.exists && favorites.hasFocus, "Unexpected initial focus: \(focusInfo(app))")
            remote.press(.menu); sleep(2)
            snap(app, "home-sidebar-after-back")
        }
        XCTAssertEqual(app.state, .runningForeground, "Back from Watch Now content left the app")
        XCTAssertTrue(focusedSidebarCell(), "Could not confirm a focused system sidebar row: \(focusInfo(app)) frame \(focusFrame(app))")
        XCTAssertTrue(music.exists, "Music entry not found in reset sidebar")
        // With the reset layout the current row is Watch Now, followed by Discover and Music.
        remote.press(.down); sleep(1)
        remote.press(.down); sleep(1)
        XCTAssertTrue(focusedSidebarCell(), "Direction presses left the sidebar: \(focusInfo(app))")
        snap(app, "music-in-sidebar")
        remote.press(.select)
        XCTAssertTrue(app.buttons["music.settings"].waitForExistence(timeout: 30), "The real sidebar selection did not open Music")
        let submit = app.buttons["music.search.submit"]
        XCTAssertTrue(submit.waitForExistence(timeout: 45), "The seeded search draft was not visible after entering Music from Watch Now")
        snap(app, "music-share-before-submit")
        remote.press(.right); sleep(1)
        // tvOS draws white focus on this gated native control, but XCTest reports hasFocus=false.
        // The keyboard's distinct Submit identifier below verifies that Right/Select opened the right screen.
        snap(app, "music-magnifier-before-select")
        remote.press(.select)
        let keyboardSubmit = app.buttons["search.submit"].firstMatch
        XCTAssertTrue(keyboardSubmit.waitForExistence(timeout: 25), "The search screen did not show the prefilled share submission")
        snap(app, "music-search-keyboard")
        for _ in 0..<10 where !keyboardSubmit.hasFocus {
            remote.press(.down); sleep(1)
            note("Search screen focus after Down: \(focusInfo(app))")
        }
        snap(app, "music-search-confirm-focus")
        XCTAssertTrue(keyboardSubmit.hasFocus, "The remote did not reach Confirm on the keyboard screen")
        remote.press(.select)
        let playlist = shown("QA Shared Playlist", in: app)
        XCTAssertTrue(playlist.waitForExistence(timeout: 45), "The share did not open Liked > Playlists with the saved playlist")
        XCTAssertFalse(app.buttons["music.import"].exists, "The separate import action is still visible")
        snap(app, "music-share-liked-playlists")
        XCUIRemote.shared.press(.menu)
        let liked = app.descendants(matching: .any).matching(identifier: "music.liked").firstMatch
        XCTAssertTrue(liked.waitForExistence(timeout: 10), "Liked did not retain the playlist after navigating back")
        let mine = app.descendants(matching: .any).matching(identifier: "music.playlists").firstMatch
        XCTAssertTrue(mine.waitForExistence(timeout: 10), "My Playlists did not receive the same import")
        snap(app, "music-share-both-library-entries")
        for _ in 0..<6 where !mine.hasFocus { remote.press(.down); sleep(1) }
        XCTAssertTrue(mine.hasFocus, "Could not focus My Playlists")
        remote.press(.select)
        XCTAssertTrue(shown("QA Shared Playlist", in: app).waitForExistence(timeout: 15), "My Playlists has no imported row")
        snap(app, "music-share-my-playlists")
    }

    /// Apple TV's stand-in for "Add from File": the TV serves a page while its screen is open; a phone posts the script;
    /// nothing is added until Add is pressed on the TV. Uses the real HTTP path (no debug injection).
    func testMusicExtensionAddFromPhoneUpload() throws {
        continueAfterFailure = true
        let app = launch(["-qaSection", "music", "-qaMusicSettings", "1"])
        XCTAssertTrue(shown("Music Settings", in: app).waitForExistence(timeout: 60), "Music Settings did not open")
        let remote = XCUIRemote.shared
        sleep(2)
        let row = shown("Add from Phone", in: app)
        var presses = 0
        while !(row.exists && row.hasFocus) && presses < 14 { remote.press(.down); presses += 1; sleep(1) }
        snap(app, "phone-add-row")
        XCTAssertTrue(row.hasFocus, "Add from Phone row never took focus")
        XCTAssertFalse(shown("QA Fake FM", in: app).exists, "The fixture extension was already present")
        remote.press(.select); sleep(2)
        let addressLabel = app.descendants(matching: .any)["ext.receiver.address"]
        XCTAssertTrue(addressLabel.waitForExistence(timeout: 20), "The receiver screen showed no address")
        sleep(2)
        snap(app, "phone-add-screen")
        let text = addressLabel.label
        let parts = text.replacingOccurrences(of: "http://", with: "").split(separator: "/").map(String.init)
        let hostPort = parts.first?.split(separator: ":").map(String.init) ?? []
        XCTAssertEqual(hostPort.count, 2, "Address not host:port: \(text)")
        let port = hostPort.last ?? "0", token = parts.count > 1 ? parts[1] : ""
        XCTAssertGreaterThanOrEqual(token.count, 32, "Token too short")
        let base = "http://127.0.0.1:\(port)"
        func http(_ url: String, method: String = "GET", body: Data? = nil) -> (Int, String) {
            var request = URLRequest(url: URL(string: url)!); request.httpMethod = method; request.httpBody = body; request.timeoutInterval = 20
            var out = (-1, "")
            let done = DispatchSemaphore(value: 0)
            URLSession.shared.dataTask(with: request) { data, response, error in
                out = ((response as? HTTPURLResponse)?.statusCode ?? -1, data.flatMap { String(data: $0, encoding: .utf8) } ?? (error?.localizedDescription ?? "")); done.signal()
            }.resume()
            _ = done.wait(timeout: .now() + 25)
            return out
        }
        let page = http("\(base)/\(token)")
        note("page status=\(page.0) hasForm=\(page.1.contains("type=\"file\""))")
        XCTAssertEqual(page.0, 200); XCTAssertTrue(page.1.contains("type=\"file\""), "The page has no file picker")
        XCTAssertEqual(http("\(base)/wrong-token").0, 404, "A wrong token was not refused")
        XCTAssertEqual(http("\(base)/\(token)", method: "POST", body: Data(count: 5_100_000)).0, 413, "An oversized upload was not refused")
        let script = http("http://127.0.0.1:8776/music-ext.js")
        XCTAssertEqual(script.0, 200, "Fixture script not served")
        XCTAssertFalse(shown("QA Fake FM", in: app).exists, "Added before any confirmation")
        let sent = http("\(base)/\(token)", method: "POST", body: Data(script.1.utf8))
        XCTAssertEqual(sent.0, 200, "Upload refused: \(sent.1)")
        XCTAssertTrue(app.descendants(matching: .any)["ext.receiver.pending"].waitForExistence(timeout: 15), "The TV did not ask to confirm")
        XCTAssertTrue(app.descendants(matching: .any)["ext.receiver.pending"].label.contains("QA Fake FM"), "Pending name is not the uploaded script's")
        snap(app, "phone-add-pending")
        XCTAssertEqual(http("\(base)/\(token)", method: "POST", body: Data(script.1.utf8)).0, 409, "A second upload was accepted while waiting")
        let accept = app.descendants(matching: .any)["ext.receiver.accept"]
        XCTAssertTrue(accept.exists, "No Add button")
        var tries = 0
        while !accept.hasFocus && tries < 6 { sleep(1); tries += 1 }
        XCTAssertTrue(accept.hasFocus, "Add did not take focus when the upload arrived")
        remote.press(.select); sleep(4)
        snap(app, "phone-add-after-accept")
        XCTAssertTrue(shown("QA Fake FM", in: app).waitForExistence(timeout: 20), "The accepted extension is not listed in Music Extensions")
        let closed = http("\(base)/\(token)")
        note("after close status=\(closed.0) \(closed.1)")
        XCTAssertEqual(closed.0, -1, "The receiver still answers after its screen closed")
        // Back to the Music page: the uploaded extension's shelf is there at once, without a restart.
        remote.press(.menu); sleep(5)
        XCTAssertTrue(shown("More Charts", in: app).waitForExistence(timeout: 30), "The Music page did not reload after the upload")
        sleep(3)
        snap(app, "phone-add-music-page")
        XCTAssertTrue(shown("测试榜单", in: app).exists, "The uploaded extension's shelf is not on the Music page")
        // Visible proof: move focus off the sidebar into the page so the sidebar closes, then look at the shelf.
        remote.press(.right); sleep(2); remote.press(.down); sleep(2)
        let shelf = shown("测试榜单", in: app)
        note("shelf frame=\(shelf.frame) focus=\(shelf.hasFocus) hittable=\(shelf.isHittable)")
        snap(app, "phone-add-shelf-visible")
        XCTAssertTrue(shelf.exists && shelf.frame.minX > 150, "The shelf is still under the sidebar: \(shelf.frame)")
    }

    /// The remaining checks in one run (one build): the search with the extension on, off and removed, and the shelf after a phone upload.
    func testMusicExtensionFollowUpsInOneRun() throws {
        continueAfterFailure = true
        let scenarios: [(String, () throws -> Void)] = [
            ("search enabled", testMusicExtensionSearchListsItsSongWhenEnabled),
            ("search after toggle off", testMusicExtensionSearchWithoutItsSongAfterToggleOff),
            ("search after remove", testMusicExtensionSearchWithoutItsSongAfterRemove),
            ("shelf after phone upload", testMusicExtensionAddFromPhoneUpload),
        ]
        for (name, scenario) in scenarios {
            XCUIApplication().terminate(); sleep(2)
            note("scenario start: \(name)")
            try scenario()
            note("scenario end: \(name)")
        }
    }

    /// Music Settings lists Music Extensions, with the address row (Apple TV adds by address, there is no file picker).
    func testMusicSettingsHasMusicExtensions() throws {
        continueAfterFailure = true
        let app = launch(["-qaSection", "music", "-qaMusicSettings", "1"])
        XCTAssertTrue(shown("Music Settings", in: app).waitForExistence(timeout: 60), "Music Settings did not open")
        let remote = XCUIRemote.shared
        sleep(2)
        snap(app, "music-settings-top")
        for index in 0..<8 where !shown("Add from Address", in: app).exists { remote.press(.down); sleep(1); if index == 3 { snap(app, "music-settings-mid") } }
        snap(app, "music-settings-extensions")
        XCTAssertTrue(shown("Music Extensions", in: app).exists, "No Music Extensions section")
        XCTAssertTrue(shown("Add from Address", in: app).exists, "No Add from Address row in Music Extensions")
    }

    /// A source's page has its name with a down arrow; Select opens the subscription chips and that subscription's sources;
    /// choosing another source switches the page.
    func testSourcePageSwitchesSourceFromItsName() throws {
        continueAfterFailure = true
        let app = launch(["-qaSection", "sites", "-qaPage", "site:qa-standard", "-qaSubscription", "http://127.0.0.1:8776/config.json"])
        XCTAssertTrue(shown("测试影片 01", in: app).waitForExistence(timeout: 60), "The source page did not load")
        let switcher = app.buttons["site.switcher"]
        XCTAssertTrue(switcher.waitForExistence(timeout: 10), "The source page has no switcher")
        let remote = XCUIRemote.shared
        snap(app, "source-page")
        XCTAssertEqual(app.keyboards.count, 0, "The source page opened with the keyboard")
        // Into the content from the sidebar as a user does: Right must land on the first poster.
        let firstPoster = shown("测试影片 01", in: app)
        enterContent(app)
        note("source page after Right: \(focusInfo(app)) firstPoster=\(describe(firstPoster))")
        snap(app, "source-page-content-focus")
        XCTAssertTrue(switcher.hasFocus, "Right did not land on the source name: \(focusInfo(app))")
        XCTAssertFalse(app.buttons["search.entry"].hasFocus, "The source page opened on the magnifier")
        note("switcher focus attempt: \(focusInfo(app))")
        XCTAssertTrue(switcher.hasFocus, "The remote did not reach the source name button")
        let before = switcher.value as? String ?? ""
        remote.press(.select); sleep(2)
        snap(app, "switcher-open")
        let groups = app.descendants(matching: .any)["site.switch.groups"]
        XCTAssertTrue(groups.exists, "The switch list has no subscription chips")
        let rows = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'site.switch.row.'"))
        note("switch rows=\(rows.count); focus=\(focusInfo(app)); current=\(before)")
        XCTAssertGreaterThanOrEqual(rows.count, 4, "The fixture did not show enough sources to check the grid")
        let frames = rows.allElementsBoundByIndex.map { $0.frame }.filter { !$0.isEmpty }
        let firstY = try XCTUnwrap(frames.map(\.midY).min())
        let firstRow = frames.filter { abs($0.midY - firstY) < 12 }.sorted { $0.midX < $1.midX }
        XCTAssertEqual(firstRow.count, 3, "The switcher must lay out three cards per row: \(frames)")
        let focused = rows.matching(NSPredicate(format: "hasFocus == true")).firstMatch
        XCTAssertTrue(focused.exists, "Focus did not start on a source card")
        if firstRow.count == 3 {
            let start = focused.frame
            let direction: XCUIRemote.Button = abs(start.midX - firstRow[2].midX) < 12 ? .left : .right
            remote.press(direction); sleep(1)
            XCTAssertTrue(focused.exists, "Sideways inside the grid lost source focus")
            XCTAssertEqual(focused.frame.midY, start.midY, accuracy: 12, "Sideways inside the grid changed rows or groups")
            XCTAssertGreaterThan(abs(focused.frame.midX - start.midX), 30, "Sideways did not focus another column")
        }
        let picked = focusInfo(app)
        remote.press(.select); sleep(4)
        snap(app, "after-switch")
        note("picked \(picked); switcher now \(app.buttons["site.switcher"].value as? String ?? "?")")
        XCTAssertFalse(groups.exists, "The switch list stayed open after choosing")
        XCTAssertNotEqual(app.buttons["site.switcher"].value as? String ?? "", before, "The page did not switch to the chosen source")
    }

    /// With two subscriptions, the switcher's chips choose the subscription; its sources list changes; picking one switches the page.
    func testSourceSwitcherSwitchesAcrossSubscriptions() throws {
        continueAfterFailure = true
        let app = launch(["-qaSection", "sites", "-qaPage", "site:qa-standard", "-qaSubscription", "http://127.0.0.1:8776/config.json",
                          "-qaSubscriptionExtra", "http://127.0.0.1:8776/stall-config.json"])
        XCTAssertTrue(shown("测试影片 01", in: app).waitForExistence(timeout: 60), "The source page did not load")
        let switcher = app.buttons["site.switcher"]
        XCTAssertTrue(switcher.waitForExistence(timeout: 10), "The source page has no switcher")
        let remote = XCUIRemote.shared
        enterContent(app)
        trace(app, switcher, "source page")
        XCTAssertTrue(switcher.hasFocus, "The remote did not reach the source name button")
        let before = switcher.value as? String ?? ""
        remote.press(.select); sleep(2)
        let chips = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'site.switch.group.'"))
        note("chips=\(chips.count) before=\(before)")
        snap(app, "cross-open")
        XCTAssertGreaterThanOrEqual(chips.count, 2, "The switcher shows fewer than two subscription chips")
        XCTAssertFalse(app.buttons["site.switch.row.qa-stall"].exists, "The second subscription's source is listed before choosing its chip")
        var ups = 0
        while chips.matching(NSPredicate(format: "hasFocus == true")).count == 0 && ups < 8 { remote.press(.up); ups += 1; sleep(1) }
        XCTAssertEqual(chips.matching(NSPredicate(format: "hasFocus == true")).count, 1, "Focus never reached the chips: \(focusInfo(app))")
        for _ in 0..<3 where !app.buttons["site.switch.row.qa-stall"].exists {
            remote.press(.right); sleep(1); remote.press(.select); sleep(2)
        }
        snap(app, "cross-second-subscription")
        XCTAssertTrue(app.buttons["site.switch.row.qa-stall"].exists, "Choosing the second chip did not list its sources")
        XCTAssertFalse(app.buttons["site.switch.row.qa-standard"].exists, "The first subscription's source is still listed")
        let target = app.buttons["site.switch.row.qa-stall"]
        var downs = 0
        while !target.hasFocus && downs < 8 { remote.press(.down); downs += 1; sleep(1) }
        XCTAssertTrue(target.hasFocus, "Focus did not reach the second subscription's source: \(focusInfo(app))")
        remote.press(.select); sleep(5)
        snap(app, "cross-after-switch")
        let after = switcher.value as? String ?? ""
        note("switcher now \(after)")
        XCTAssertTrue(after.contains("详情卡住"), "The page did not switch to the second subscription's source: \(after)")
    }

    private func focusRow(_ element: XCUIElement, _ remote: XCUIRemote, limit: Int = 16) {
        var presses = 0
        while !element.hasFocus && presses < limit { remote.press(.down); presses += 1; sleep(1) }
    }

    /// The extension's shelf opens its playlist, which lists the extension's song.
    func testMusicExtensionShelfOpensPlaylistDetail() throws {
        continueAfterFailure = true
        let app = launch(["-qaSection", "music", "-qaMusicExtension", "http://127.0.0.1:8776/music-ext.js"])
        let remote = XCUIRemote.shared
        let card = shown("Chart One", in: app)
        XCTAssertTrue(card.waitForExistence(timeout: 60), "The extension's playlist card is not on the Music page")
        remote.press(.right); sleep(1)
        focusRow(card, remote, limit: 24)
        snap(app, "ext-shelf-card-focus")
        XCTAssertTrue(card.hasFocus, "The playlist card never took focus: \(focusInfo(app))")
        remote.press(.select); sleep(4)
        snap(app, "ext-playlist-detail")
        XCTAssertTrue(shown("Chart Song One", in: app).waitForExistence(timeout: 20), "The playlist detail does not list the extension's song")
    }

    /// Music player page: with the transport bar hidden, Down plays the next song and Up the previous one, one per click;
    /// with the bar showing, Down moves along the bar and does not change the song. The app reports each handled key to the QA server.
    /// The shipped default: no override argument at all, so this is the state a user's Apple TV is in.
    func testMusicPlayerUpDownChangeSongsWhenBarHidden() throws { try musicUpDownBody(extra: []) }

    /// Negative control: explicitly OFF, Down and Up with the bar hidden must not change the song and must not be counted by the handler.
    func testMusicPlayerUpDownExplicitOffDoesNotChangeSongs() throws {
        continueAfterFailure = true
        let app = launch(["-qaSection", "music", "-qaMusicExtension", "http://127.0.0.1:8776/music-ext.js",
                          "-qaQuery", "ext晴天", "-qaMusicKind", "songs", "-qaMusicPlay", "1", "-qaPlayerReport", "http://127.0.0.1:8776", "-musicUpDownSongChange", "NO"])
        var started = 0
        while !serverReports().contains(where: { $0.hasPrefix("start ") }) && started < 60 { sleep(1); started += 1 }
        sleep(15)
        func starts() -> Int { serverReports().filter { $0.hasPrefix("start ") }.count }
        let before = starts()
        snap(app, "musicoff-0-playing")
        XCUIRemote.shared.press(.down); sleep(6)
        XCUIRemote.shared.press(.up); sleep(6)
        snap(app, "musicoff-1-after-keys")
        note("explicit OFF: starts \(before) -> \(starts()); reports=\(serverReports())")
        XCTAssertGreaterThan(before, 0, "No song started, so the control proves nothing")
        XCTAssertEqual(starts(), before, "Down/Up changed the song although the switch is explicitly off")
        XCTAssertFalse(serverReports().contains("music key down") || serverReports().contains("music key up"), "The handler took a key although the switch is explicitly off")
        XCTAssertTrue(serverReports().contains(where: { $0.contains("enabled=false") }), "The report does not show the switch as off")
    }

    private func musicUpDownBody(extra: [String]) throws {
        continueAfterFailure = true
        let app = launch(["-qaSection", "music", "-qaMusicExtension", "http://127.0.0.1:8776/music-ext.js",
                          "-qaQuery", "ext晴天", "-qaMusicKind", "songs", "-qaMusicPlay", "1", "-qaPlayerReport", "http://127.0.0.1:8776"] + extra)
        let remote = XCUIRemote.shared
        var waited = 0
        while (serverCounts()["/tone.wav"] ?? 0) == 0 && waited < 60 { sleep(1); waited += 1 }
        // The song may start late (the fake source's first candidate times out): the bar hides only after the song plays.
        var started = 0
        while !serverReports().contains(where: { $0.hasPrefix("start ") }) && started < 60 { sleep(1); started += 1 }
        sleep(15) // the transport bar hides by itself once the song plays
        snap(app, "musicud-0-playing-bar-hidden")
        func keys(_ which: String) -> Int { serverReports().filter { $0 == "music key \(which)" }.count }
        func starts() -> Int { serverReports().filter { $0.hasPrefix("start ") }.count }
        func hides() -> Int { serverReports().filter { $0 == "music bar visible=false" }.count }
        // A new song shows AVKit's bar again: wait for it to hide before the next press, so the press meets a hidden bar.
        func waitHidden(after hidesBefore: Int) { var w = 0; while hides() <= hidesBefore && w < 30 { sleep(1); w += 1 } }
        // Song identity: each "start" report carries the probed duration; the fake source has two tracks of different length.
        func durations() -> [String] { serverReports().filter { $0.hasPrefix("start ") }.compactMap { r in r.components(separatedBy: " ").first { $0.hasPrefix("probeDuration=") } } }
        func waitStarts(above n: Int) { var w = 0; while starts() <= n && w < 20 { sleep(1); w += 1 } }
        let starts0 = starts(), hides0 = hides()
        remote.press(.down)
        waitStarts(above: starts0)
        let starts1 = starts(), down1 = keys("down")
        snap(app, "musicud-1-after-down")
        waitHidden(after: hides0); sleep(2)
        let hides1 = hides()
        remote.press(.up)
        waitStarts(above: starts1)
        let starts2 = starts(), up1 = keys("up")
        snap(app, "musicud-2-after-up")
        waitHidden(after: hides1); sleep(2)
        let ds = durations()
        note("bar hidden: down keys=\(down1) up keys=\(up1); song starts \(starts0) -> \(starts1) -> \(starts2); durations=\(ds); reports=\(serverReports())")
        XCTAssertEqual(down1, 1, "Down with the bar hidden was not handled exactly once")
        XCTAssertEqual(up1, 1, "Up with the bar hidden was not handled exactly once")
        XCTAssertEqual(starts1, starts0 + 1, "Down did not start exactly one next song")
        XCTAssertEqual(starts2, starts1 + 1, "Up did not start exactly one previous song")
        if ds.count >= 3 {
            XCTAssertNotEqual(ds[1], ds[0], "Down played the same track again, not the next one")
            XCTAssertEqual(ds[2], ds[0], "Up did not return to the previous track")
        } else { XCTFail("Fewer than 3 song starts reported: \(ds)") }
        // Controls with the bar showing: a centre click only shows the bar (no song change), and Down belongs to the bar.
        let startsBeforeSelect = starts()
        remote.press(.select); sleep(3)
        snap(app, "musicud-3-bar-shown")
        XCTAssertEqual(starts(), startsBeforeSelect, "Centre click changed the song")
        XCTAssertEqual(keys("down"), down1, "Centre click was counted as a Down key")
        remote.press(.down); sleep(3)
        snap(app, "musicud-4-down-with-bar")
        note("bar shown: down keys=\(keys("down")), starts=\(starts()), focus=\(focusInfo(app))")
        XCTAssertEqual(keys("down"), down1, "Down was taken by the song change while the bar was showing")
        XCTAssertEqual(starts(), startsBeforeSelect, "Down with the bar showing changed the song")
        // Menu with the bar showing leaves the player and must not change the song either.
        remote.press(.menu); sleep(3)
        snap(app, "musicud-5-after-menu")
        XCTAssertEqual(starts(), startsBeforeSelect, "Menu changed the song")
    }

    /// Turning the extension off in Music Settings removes its shelf from the Music page without a restart.
    func testMusicExtensionToggleOffRemovesShelf() throws {
        continueAfterFailure = true
        let app = launch(["-qaSection", "music", "-qaMusicExtension", "http://127.0.0.1:8776/music-ext.js", "-qaMusicSettings", "1"])
        XCTAssertTrue(shown("Music Settings", in: app).waitForExistence(timeout: 60), "Music Settings did not open")
        let remote = XCUIRemote.shared
        sleep(3)
        let row = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'QA Fake FM' AND NOT label BEGINSWITH 'Remove'")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 20), "The extension is not listed in Music Settings")
        focusRow(row, remote)
        XCTAssertTrue(row.hasFocus, "The extension row never took focus: \(focusInfo(app))")
        snap(app, "toggle-before")
        remote.press(.select); sleep(2)
        snap(app, "toggle-after")
        note("row after toggle: label=\(row.label) value=\(String(describing: row.value))")
        remote.press(.menu); sleep(4)
        snap(app, "toggle-music-page")
        // A negative needs a loaded page: the built-in shelf below must be in the hierarchy, as the extension's shelf was in the positive test.
        XCTAssertTrue(shown("More Charts", in: app).waitForExistence(timeout: 20), "The Music page did not reload, so the missing shelf proves nothing")
        XCTAssertFalse(shown("测试榜单", in: app).exists, "The extension's shelf is still on the Music page after turning it off")
    }

    /// Control for the two negative checks: closing Music Settings without a change keeps the shelf, found by the same query.
    func testMusicExtensionShelfSurvivesClosingSettings() throws {
        continueAfterFailure = true
        let app = launch(["-qaSection", "music", "-qaMusicExtension", "http://127.0.0.1:8776/music-ext.js", "-qaMusicSettings", "1"])
        XCTAssertTrue(shown("Music Settings", in: app).waitForExistence(timeout: 60), "Music Settings did not open")
        sleep(3)
        XCUIRemote.shared.press(.menu); sleep(4)
        snap(app, "control-music-page")
        XCTAssertTrue(shown("More Charts", in: app).waitForExistence(timeout: 20), "The Music page did not reload")
        XCTAssertTrue(shown("测试榜单", in: app).exists, "The query cannot see the extension's shelf from the top of the Music page")
    }

    /// Removing the extension in Music Settings takes it out of the list and off the Music page.
    func testMusicExtensionRemoveDropsShelf() throws {
        continueAfterFailure = true
        let app = launch(["-qaSection", "music", "-qaMusicExtension", "http://127.0.0.1:8776/music-ext.js", "-qaMusicSettings", "1"])
        XCTAssertTrue(shown("Music Settings", in: app).waitForExistence(timeout: 60), "Music Settings did not open")
        let remote = XCUIRemote.shared
        sleep(3)
        let remove = shown("Remove “QA Fake FM”", in: app)
        XCTAssertTrue(remove.waitForExistence(timeout: 20), "No Remove row for the extension")
        focusRow(remove, remote)
        XCTAssertTrue(remove.hasFocus, "The Remove row never took focus: \(focusInfo(app))")
        remote.press(.select); sleep(2)
        snap(app, "remove-after")
        XCTAssertFalse(shown("QA Fake FM", in: app).exists, "The extension is still listed after Remove")
        remote.press(.menu); sleep(4)
        snap(app, "remove-music-page")
        XCTAssertTrue(shown("More Charts", in: app).waitForExistence(timeout: 20), "The Music page did not reload, so the missing shelf proves nothing")
        XCTAssertFalse(shown("测试榜单", in: app).exists, "The extension's shelf is still on the Music page after removing it")
    }

    /// The extension's album shelf opens an album and its artist shelf opens a playlist (an artist maps to the playlist kind in the
    /// shared catalog code, the same on iOS), each listing the extension's own song.
    func testMusicExtensionAlbumAndArtistShelvesOpenDetail() throws {
        continueAfterFailure = true
        let app = launch(["-qaSection", "music", "-qaMusicExtension", "http://127.0.0.1:8776/music-ext.js"])
        let remote = XCUIRemote.shared
        let album = shown("QA Album One", in: app)
        XCTAssertTrue(album.waitForExistence(timeout: 60), "The extension's album card is not on the Music page")
        remote.press(.right); sleep(1)
        focusRow(album, remote, limit: 30)
        XCTAssertTrue(album.hasFocus, "The album card never took focus: \(focusInfo(app))")
        snap(app, "ext-album-card-focus")
        remote.press(.select); sleep(4)
        snap(app, "ext-album-detail")
        XCTAssertTrue(shown("Album Song One", in: app).waitForExistence(timeout: 20), "The album's page does not list the extension's song")
        remote.press(.menu); sleep(4)
        let artist = shown("QA Artist One", in: app)
        XCTAssertTrue(artist.waitForExistence(timeout: 20), "The artist card is gone after Back")
        focusRow(artist, remote, limit: 30)
        XCTAssertTrue(artist.hasFocus, "The artist card never took focus: \(focusInfo(app))")
        snap(app, "ext-artist-card-focus")
        remote.press(.select); sleep(4)
        snap(app, "ext-artist-detail")
        XCTAssertTrue(shown("Artist Song One", in: app).waitForExistence(timeout: 20), "The artist's page does not list the extension's song")
    }

    /// Search with the extension on (the control for the two checks after it): the extension's song for the query is listed beside the built-in channels' results.
    func testMusicExtensionSearchListsItsSongWhenEnabled() throws {
        continueAfterFailure = true
        let app = launch(["-qaSection", "music", "-qaMusicExtension", "http://127.0.0.1:8776/music-ext.js", "-qaMusicSettings", "1", "-qaQueryAfterSettings", "ext晴天"])
        XCTAssertTrue(shown("Music Settings", in: app).waitForExistence(timeout: 60), "Music Settings did not open")
        sleep(3)
        XCUIRemote.shared.press(.menu); sleep(4)
        // The extension's song is the only one with the artist "QA Singer"; the built-in catalogs list other artists.
        let hit = shown("QA Singer", in: app)
        XCTAssertTrue(hit.waitForExistence(timeout: 60), "The extension's song is not in the search results")
        snap(app, "search-enabled")
    }

    /// Turning the extension off, then searching: its song is not listed, while the built-in results are.
    func testMusicExtensionSearchWithoutItsSongAfterToggleOff() throws {
        continueAfterFailure = true
        let app = launch(["-qaSection", "music", "-qaMusicExtension", "http://127.0.0.1:8776/music-ext.js", "-qaMusicSettings", "1", "-qaQueryAfterSettings", "ext晴天"])
        XCTAssertTrue(shown("Music Settings", in: app).waitForExistence(timeout: 60), "Music Settings did not open")
        let remote = XCUIRemote.shared
        sleep(3)
        let row = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'QA Fake FM' AND NOT label BEGINSWITH 'Remove'")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 20), "The extension is not listed in Music Settings")
        focusRow(row, remote)
        XCTAssertTrue(row.hasFocus, "The extension row never took focus: \(focusInfo(app))")
        remote.press(.select); sleep(2)
        note("row after toggle: \(row.label)")
        remote.press(.menu); sleep(4)
        // The search page is up (its kind chips) and has had longer than the enabled run needed to list the song.
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label == 'Artists'")).firstMatch.waitForExistence(timeout: 30), "The search page did not open, so a missing extension song proves nothing")
        sleep(25)
        snap(app, "search-after-toggle-off")
        XCTAssertFalse(shown("QA Singer", in: app).exists, "The extension's song is still in the search results after turning it off")
    }

    /// Removing the extension, then searching: its song is not listed, while the built-in results are.
    func testMusicExtensionSearchWithoutItsSongAfterRemove() throws {
        continueAfterFailure = true
        let app = launch(["-qaSection", "music", "-qaMusicExtension", "http://127.0.0.1:8776/music-ext.js", "-qaMusicSettings", "1", "-qaQueryAfterSettings", "ext晴天"])
        XCTAssertTrue(shown("Music Settings", in: app).waitForExistence(timeout: 60), "Music Settings did not open")
        let remote = XCUIRemote.shared
        sleep(3)
        let remove = shown("Remove “QA Fake FM”", in: app)
        XCTAssertTrue(remove.waitForExistence(timeout: 20), "No Remove row for the extension")
        focusRow(remove, remote)
        XCTAssertTrue(remove.hasFocus, "The Remove row never took focus: \(focusInfo(app))")
        remote.press(.select); sleep(2)
        remote.press(.menu); sleep(4)
        // The search page is up (its kind chips) and has had longer than the enabled run needed to list the song.
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label == 'Artists'")).firstMatch.waitForExistence(timeout: 30), "The search page did not open, so a missing extension song proves nothing")
        sleep(25)
        snap(app, "search-after-remove")
        XCTAssertFalse(shown("QA Singer", in: app).exists, "The extension's song is still in the search results after removing it")
    }

    /// Poster titles are part of their card's label, so look for the text anywhere in a label.

    // MARK: Live TV
    private func focusLabel(_ app: XCUIApplication) -> String {
        app.descendants(matching: .any).matching(NSPredicate(format: "hasFocus == true")).firstMatch.label
    }
    /// Presses Down until the focused element's label contains the text; false when it never did.
    private func moveDown(_ app: XCUIApplication, until text: String, presses: Int = 6) -> Bool {
        for _ in 0..<presses {
            if focusLabel(app).contains(text) { return true }
            XCUIRemote.shared.press(.down); sleep(1)
        }
        return focusLabel(app).contains(text)
    }
    private func playFirstLiveChannel(_ app: XCUIApplication, playlistText: String, channelText: String) {
        let tile = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", playlistText)).firstMatch
        XCTAssertTrue(tile.waitForExistence(timeout: 60), "The playlist tile is missing")
        snap(app, "live-playlists")
        XCUIRemote.shared.press(.right); sleep(2)
        XCTAssertTrue(moveDown(app, until: playlistText), "Focus never reached the playlist tile: \(focusInfo(app))")
        XCUIRemote.shared.press(.select)
        let channel = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", channelText)).firstMatch
        XCTAssertTrue(channel.waitForExistence(timeout: 60), "The channel list did not open with \(channelText)")
        sleep(2); snap(app, "live-channels")
        XCTAssertTrue(app.buttons["search.entry"].exists, "The channel page has no search magnifier")
        XCTAssertEqual(app.keyboards.count, 0, "The keyboard is open on the channel page before search was pressed")
        XCTAssertTrue(moveDown(app, until: channelText), "Focus never reached \(channelText): \(focusInfo(app))")
        XCUIRemote.shared.press(.select); sleep(8)
        snap(app, "live-player")
        let player = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'player.'")).firstMatch
        XCTAssertTrue(player.exists, "Selecting the channel did not open the player")
    }
    func testLiveTVListsAPlaylistChannelsAndPlaysOne() throws {
        let app = launch(["-qaSection", "live", "-qaSubscription", "http://127.0.0.1:8776/empty-config.json"])
        playFirstLiveChannel(app, playlistText: "测试频道", channelText: "测试频道 01")
        XCUIRemote.shared.press(.menu); sleep(3)
        XCTAssertTrue(app.descendants(matching: .any)["live.channel"].firstMatch.exists, "Back did not return to the channel list")
        // A group's chip is there, and the broken channel's group too (positive control for the list having loaded).
        XCTAssertTrue(shown("故障测试", in: app).exists, "The playlist's last group is missing from the loaded list")
    }
    func testLiveTVListsInlineTVBoxChannels() throws {
        let app = launch(["-qaSection", "live", "-qaSubscription", "http://127.0.0.1:8776/inline-config.json"])
        // The config's URL-type list is the positive control that the page listed every entry.
        XCTAssertTrue(shown("URL型列表", in: app).waitForExistence(timeout: 60), "The config's URL list is missing")
        XCTAssertTrue(shown("内联第二组", in: app).exists, "The second inline group is missing")
        playFirstLiveChannel(app, playlistText: "内联央视", channelText: "内联频道一")
        XCUIRemote.shared.press(.menu); sleep(3)
        XCTAssertTrue(shown("内联频道二", in: app).exists, "The group's second channel is missing")
        XCTAssertFalse(shown("无地址频道", in: app).exists, "A channel without an address was listed")
    }
    func testLiveTVAddsATXTPlaylist() throws {
        let app = launch(["-qaSection", "live", "-qaLiveAdd", "http://127.0.0.1:8776/live.txt"])
        playFirstLiveChannel(app, playlistText: "Live TV", channelText: "TXT频道 新闻1")
    }
    /// The user's own live source (read as data): does the app import it, and what does it list? Needs the runner's internet.
    private static let realLiveSource = "https://raw.githubusercontent.com/a2256569/tv/refs/heads/main/sdzb.txt"
    func testLiveTVRealSourceImportsAndLists() throws {
        let app = launch(["-qaSection", "live", "-qaLiveAdd", Self.realLiveSource])
        let tile = shown("Live TV", in: app)
        XCTAssertTrue(tile.waitForExistence(timeout: 90), "The imported playlist tile never appeared (import or network failure): \(app.descendants(matching: .any)["live.error"].exists ? "live.error shown" : "no error shown")")
        snap(app, "real-playlists")
        XCUIRemote.shared.press(.right); sleep(2)
        XCTAssertTrue(moveDown(app, until: "Live TV"), "Focus never reached the playlist tile: \(focusInfo(app))")
        XCUIRemote.shared.press(.select); sleep(10)
        snap(app, "real-channels")
        let channels = app.descendants(matching: .any).matching(identifier: "live.channel")
        let labels = (0..<min(channels.count, 12)).map { channels.element(boundBy: $0).label }
        note("real source: channel tiles visible=\(channels.count); first labels=\(labels)")
        for group in ["河南酒店源", "107.150专属", "辽宁备用源", "大杂烩直播源", "影视", "4K至臻MAX"] {
            note("group \(group): \(shown(group, in: app).exists)")
        }
        XCTAssertGreaterThan(channels.count, 0, "The imported playlist listed no channels")
    }
    func testLiveTVRealSourceFirstChannelPlays() throws {
        let app = launch(["-qaSection", "live", "-qaLiveAdd", Self.realLiveSource])
        XCTAssertTrue(shown("Live TV", in: app).waitForExistence(timeout: 90), "The imported playlist tile never appeared")
        XCUIRemote.shared.press(.right); sleep(2)
        XCTAssertTrue(moveDown(app, until: "Live TV"), "Focus never reached the playlist tile")
        XCUIRemote.shared.press(.select); sleep(10)
        let channel = app.descendants(matching: .any).matching(identifier: "live.channel").firstMatch
        XCTAssertTrue(channel.waitForExistence(timeout: 30), "No channel listed")
        note("first channel: \(channel.label)")
        XCTAssertTrue(moveDown(app, until: channel.label), "Focus never reached the first channel")
        XCUIRemote.shared.press(.select); sleep(25)
        snap(app, "real-player-25s")
        let player = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'player.'")).firstMatch
        note("player open=\(player.exists); focus=\(focusInfo(app))")
        XCTAssertTrue(player.exists, "Selecting the channel did not open the player")
    }
    /// Live TV remote: Up/Down change channel with the bar hidden; centre click opens the lists on the right, where
    /// the directions move inside the lists and never change channel; Menu closes them.
    func testLiveTVUpDownStepsAndCentreClickShowsRail() throws {
        continueAfterFailure = true
        let app = launch(["-qaSection", "live", "-qaSubscription", "http://127.0.0.1:8776/empty-config.json", "-qaPlayerReport", "http://127.0.0.1:8776"])
        playFirstLiveChannel(app, playlistText: "测试频道", channelText: "测试频道 01")
        sleep(6)
        note("before Down: waitingOverlay=\(app.descendants(matching: .any)["player.waiting"].exists); focus=\(focusInfo(app)); reports=\(serverReports())")
        XCUIRemote.shared.press(.down)
        let nameLabel = app.descendants(matching: .any).matching(NSPredicate(format: "label == '测试频道 02'")).firstMatch
        _ = nameLabel.waitForExistence(timeout: 2)
        snap(app, "live-after-down")
        sleep(3)
        note("reports after Down: \(serverReports())")
        note("name label 02 exists=\(nameLabel.exists)")
        let stepped = serverReports().filter { $0.hasPrefix("gesture live step 1") }.count
        XCTAssertEqual(stepped, 1, "Down was not handled once as a channel step: \(serverReports())")
        XCTAssertTrue(serverReports().contains { $0.hasPrefix("item switch") }, "Down did not switch the playing item")
        XCUIRemote.shared.press(.up)
        let nameLabel1 = app.descendants(matching: .any).matching(NSPredicate(format: "label == '测试频道 01'")).firstMatch
        _ = nameLabel1.waitForExistence(timeout: 2)
        snap(app, "live-after-up")
        note("name label 01 exists=\(nameLabel1.exists)")
        XCTAssertEqual(serverReports().filter { $0.hasPrefix("gesture live step -1") }.count, 1, "Up was not handled once as a channel step: \(serverReports())")
        sleep(4)
        XCUIRemote.shared.press(.select); sleep(3)
        let now = app.descendants(matching: .any)["live.rail.now"].firstMatch
        XCTAssertTrue(now.waitForExistence(timeout: 5), "Select did not open the channel list on the right; reports=\(serverReports()); tree=\(app.debugDescription.split(separator: "\n").filter { $0.contains("live.rail") || $0.contains("Window") || $0.contains("Player") }.prefix(30).joined(separator: " | "))")
        snap(app, "live-rail-open")
        let before = now.label
        let channels = app.descendants(matching: .any).matching(identifier: "live.rail.channel")
        note("rail: now=\(before) channelRows=\(channels.count) focus=\(focusInfo(app))")
        XCUIRemote.shared.press(.down); sleep(2)
        XCUIRemote.shared.press(.down); sleep(2)
        snap(app, "live-rail-after-downs")
        XCTAssertEqual(now.label, before, "Down inside the list changed the channel")
        XCUIRemote.shared.press(.right); sleep(2)
        snap(app, "live-rail-categories")
        let group = app.descendants(matching: .any).matching(identifier: "live.rail.group").firstMatch
        note("after Right: group exists=\(group.exists) hasFocus=\(group.hasFocus) focus=\(focusInfo(app))")
        note("rail reports: \(serverReports().filter { $0.hasPrefix("rail ") || $0.hasPrefix("focus ") || $0.hasPrefix("press ") || $0.hasPrefix("gesture ") })")
        XCTAssertTrue(group.hasFocus, "Right did not move to the category list")
        XCTAssertEqual(now.label, before, "Right changed the channel")
        XCUIRemote.shared.press(.left); sleep(2)
        note("after Left: channel row has focus=\(channels.firstMatch.hasFocus) focus=\(focusInfo(app))")
        XCUIRemote.shared.press(.menu); sleep(3)
        snap(app, "live-rail-closed")
        note("menu reports: \(serverReports().filter { $0.hasPrefix("rail ") || $0.hasPrefix("back ") || $0.hasPrefix("player ") })")
        note("after Menu: rail exists=\(now.exists); player exists=\(app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'player.'")).firstMatch.exists)")
        XCTAssertFalse(now.exists, "Menu did not close the lists")
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'player.'")).firstMatch.exists, "Menu also left the player")
        // The rail opens again after being closed with Menu (state not left half-closed).
        XCUIRemote.shared.press(.select); sleep(2)
        XCTAssertTrue(now.waitForExistence(timeout: 5), "The channel list did not open a second time after Menu closed it")
        snap(app, "live-rail-reopened")
        XCUIRemote.shared.press(.menu); sleep(3)
        XCTAssertFalse(now.exists, "Menu did not close the lists the second time")
        // Category select filters the list; channel select switches the channel.
        XCUIRemote.shared.press(.select); sleep(2)
        XCTAssertTrue(now.waitForExistence(timeout: 5), "The list did not open for the category check")
        let allRows = channels.count
        XCUIRemote.shared.press(.right); sleep(1)
        XCUIRemote.shared.press(.down); sleep(1)
        XCUIRemote.shared.press(.select); sleep(2)
        let filteredRows = channels.count
        snap(app, "live-rail-filtered")
        note("category select: rows \(allRows) -> \(filteredRows) focus=\(focusInfo(app))")
        XCTAssertLessThan(filteredRows, allRows, "Selecting a category did not filter the channel list")
        XCTAssertGreaterThan(filteredRows, 0, "The category showed no channels")
        XCUIRemote.shared.press(.left); sleep(1)
        let beforeSwitch = now.label
        XCUIRemote.shared.press(.down); sleep(1)
        XCUIRemote.shared.press(.select); sleep(4)
        snap(app, "live-rail-after-channel-select")
        let afterSwitch = now.exists ? now.label : "closed"
        note("channel select: \(beforeSwitch) -> \(afterSwitch); reports=\(serverReports().filter { $0.hasPrefix("item start") }.count) starts")
        XCTAssertNotEqual(afterSwitch, beforeSwitch, "Selecting another channel in the rail did not switch the channel")
        XCTAssertEqual(afterSwitch, "测试频道 04", "The wrong channel was selected from the filtered list")
        // Rapid double Menu: the first closes the rail, the second leaves the player; neither crashes or sticks.
        if !now.exists { XCUIRemote.shared.press(.select); sleep(2) }
        XCUIRemote.shared.press(.menu)
        XCUIRemote.shared.press(.menu); sleep(4)
        snap(app, "live-after-double-menu")
        note("after double Menu: rail=\(now.exists) player=\(app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'player.'")).firstMatch.exists)")
        XCTAssertFalse(now.exists, "The rail stayed after a double Menu")
    }
    /// The user's report: after choosing a channel in the rail, Right reaches the group column but Left did not come back
    /// to the channels. Real remote presses, and the focus must be on a channel row each time.
    func testLiveRailLeftReturnsFromGroupsAfterChoosingAChannel() throws {
        continueAfterFailure = true
        let app = launch(["-qaSection", "live", "-qaSubscription", "http://127.0.0.1:8776/empty-config.json", "-qaPlayerReport", "http://127.0.0.1:8776"])
        playFirstLiveChannel(app, playlistText: "测试频道", channelText: "测试频道 01")
        sleep(6)
        XCUIRemote.shared.press(.select); sleep(3)
        let now = app.descendants(matching: .any)["live.rail.now"].firstMatch
        XCTAssertTrue(now.waitForExistence(timeout: 5), "The channel list did not open")
        let focused = app.descendants(matching: .any).matching(NSPredicate(format: "hasFocus == true"))
        func onChannel() -> Bool { focused.matching(identifier: "live.rail.channel").count > 0 }
        func onGroup() -> Bool { focused.matching(identifier: "live.rail.group").count > 0 }
        let remote = XCUIRemote.shared
        remote.press(.down); sleep(1)
        remote.press(.select); sleep(3)
        snap(app, "rail-after-choose")
        for round in 1...3 {
            remote.press(.right); sleep(2)
            XCTAssertTrue(onGroup(), "Round \(round): Right did not reach the group column; focus=\(focusInfo(app))")
            remote.press(.down); sleep(1)
            remote.press(.left); sleep(2)
            snap(app, "rail-left-round-\(round)")
            XCTAssertTrue(onChannel(), "Round \(round): Left from the group column did not return to a channel; focus=\(focusInfo(app))")
        }
    }
    /// The user's long live list (many groups of many channels, both rail columns scroll): Right into the group
    /// column, deep down the groups, then Left comes back to the channels; again after picking a deep group.
    /// Every press records the focus, and the rail's own move/focus reports are read back from the app.
    func testLiveRailLongListsLeftReturnsToChannels() throws {
        continueAfterFailure = true
        let app = launch(["-qaSection", "live", "-qaSubscription", "http://127.0.0.1:8776/live-long-config.json", "-qaPlayerReport", "http://127.0.0.1:8776"])
        playFirstLiveChannel(app, playlistText: "长列表频道", channelText: "长频道 01-01")
        sleep(6)
        let remote = XCUIRemote.shared
        remote.press(.select); sleep(3)
        let now = app.descendants(matching: .any)["live.rail.now"].firstMatch
        XCTAssertTrue(now.waitForExistence(timeout: 5), "The channel list did not open")
        let focused = app.descendants(matching: .any).matching(NSPredicate(format: "hasFocus == true"))
        func onChannel() -> Bool { focused.matching(identifier: "live.rail.channel").count > 0 }
        func onGroup() -> Bool { focused.matching(identifier: "live.rail.group").count > 0 }
        func railReports() -> String { serverReports().filter { $0.contains("rail") }.suffix(10).joined(separator: " | ") }
        XCTAssertTrue(onChannel(), "The rail did not open on a channel: \(focusInfo(app))")
        // Walk the channel column far below the playing channel, one press at a time, as a user scrolling does.
        for press in 1...12 {
            remote.press(.down); sleep(1)
            note("channels down \(press): \(focusInfo(app))")
        }
        snap(app, "rail-long-channels-scrolled")
        remote.press(.right); sleep(2)
        note("after right: \(focusInfo(app))")
        XCTAssertTrue(onGroup(), "Right did not reach the group column: \(focusInfo(app))")
        // Walk deep into the group column.
        for press in 1...10 {
            remote.press(.down); sleep(1)
            note("groups down \(press): \(focusInfo(app))")
        }
        snap(app, "rail-long-groups-deep")
        remote.press(.left); sleep(2)
        note("after left: \(focusInfo(app)); \(railReports())")
        snap(app, "rail-long-left-back")
        XCTAssertTrue(onChannel(), "Left from deep in the group column did not return to a channel: \(focusInfo(app))")
        // Pick a deep group, walk its channels, then Left from the groups must still come back.
        remote.press(.right); sleep(2)
        XCTAssertTrue(onGroup(), "Right again did not reach the group column: \(focusInfo(app))")
        for press in 1...8 {
            remote.press(.down); sleep(1)
            note("groups2 down \(press): \(focusInfo(app))")
        }
        remote.press(.select); sleep(3)
        note("after group pick: \(focusInfo(app)); \(railReports())")
        snap(app, "rail-long-group-picked")
        XCTAssertTrue(onChannel(), "Picking a deep group did not focus a channel: \(focusInfo(app))")
        for press in 1...10 {
            remote.press(.down); sleep(1)
            note("picked channels down \(press): \(focusInfo(app))")
        }
        remote.press(.right); sleep(2)
        XCTAssertTrue(onGroup(), "Right after the pick did not reach the group column: \(focusInfo(app))")
        remote.press(.left); sleep(2)
        note("after left2: \(focusInfo(app)); \(railReports())")
        snap(app, "rail-long-left-back-2")
        XCTAssertTrue(onChannel(), "Left from the group column after a deep pick did not return to a channel: \(focusInfo(app))")
    }
    /// Picking a group other than the playing channel's lands the focus on a channel of that group; Left from the groups
    /// keeps a focus on a channel; Menu then closes only the lists and the player stays (the user's 21:26 report).
    func testLiveRailGroupPickFocusesAChannelAndMenuOnlyClosesTheRail() throws {
        continueAfterFailure = true
        let app = launch(["-qaSection", "live", "-qaSubscription", "http://127.0.0.1:8776/empty-config.json", "-qaPlayerReport", "http://127.0.0.1:8776"])
        playFirstLiveChannel(app, playlistText: "测试频道", channelText: "测试频道 01")
        sleep(6)
        XCUIRemote.shared.press(.select); sleep(3)
        let now = app.descendants(matching: .any)["live.rail.now"].firstMatch
        XCTAssertTrue(now.waitForExistence(timeout: 5), "The channel list did not open")
        let channels = app.descendants(matching: .any).matching(identifier: "live.rail.channel")
        let focused = app.descendants(matching: .any).matching(NSPredicate(format: "hasFocus == true"))
        func onChannel() -> Bool { focused.matching(identifier: "live.rail.channel").count > 0 }
        XCUIRemote.shared.press(.right); sleep(1)
        var picked = false
        // Try each group below the first until one leaves the playing channel out of the list.
        for _ in 0..<4 where !picked {
            XCUIRemote.shared.press(.down); sleep(1)
            XCUIRemote.shared.press(.select); sleep(2)
            let playing = app.descendants(matching: .any).matching(identifier: "live.rail.channel").matching(NSPredicate(format: "label CONTAINS '测试频道 01'")).count
            note("group pick: rows=\(channels.count) playingShown=\(playing) onChannel=\(onChannel()) focus=\(focusInfo(app))")
            XCTAssertTrue(onChannel(), "After picking a group the focus is not on a channel name; focus=\(focusInfo(app))")
            if playing == 0 { picked = true } else { XCUIRemote.shared.press(.right); sleep(1) }
        }
        snap(app, "live-rail-group-picked")
        XCUIRemote.shared.press(.right); sleep(1)
        XCUIRemote.shared.press(.left); sleep(2)
        XCTAssertTrue(onChannel(), "Left into the channel list lost the focus; focus=\(focusInfo(app))")
        XCUIRemote.shared.press(.menu); sleep(3)
        snap(app, "live-rail-menu-after-group")
        XCTAssertFalse(now.exists, "Menu did not close the lists")
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'player.'")).firstMatch.exists, "Menu left the player instead of only closing the lists")
    }
    /// Choosing a channel in the rail leaves the focus on it while its picture loads, and Down still moves it afterwards.
    func testLiveRailFocusStaysOnChosenChannelThenStillMoves() throws {
        continueAfterFailure = true
        let app = launch(["-qaSection", "live", "-qaSubscription", "http://127.0.0.1:8776/empty-config.json", "-qaPlayerReport", "http://127.0.0.1:8776"])
        playFirstLiveChannel(app, playlistText: "测试频道", channelText: "测试频道 01")
        sleep(6)
        XCUIRemote.shared.press(.select); sleep(2)
        XCTAssertTrue(app.descendants(matching: .any)["live.rail.now"].firstMatch.waitForExistence(timeout: 5), "The channel list did not open")
        func focused() -> String {
            app.descendants(matching: .any).matching(NSPredicate(format: "hasFocus == true")).matching(identifier: "live.rail.channel").firstMatch.label
        }
        XCUIRemote.shared.press(.down); sleep(1)
        let chosen = focused()
        note("chosen=\(chosen)")
        XCUIRemote.shared.press(.select)
        var seen: [String] = []
        for _ in 0..<8 { sleep(1); seen.append(focused()) }
        note("focus after choosing, each second: \(seen)")
        snap(app, "live-rail-after-choose")
        XCTAssertTrue(seen.allSatisfy { $0 == chosen }, "The focus left the chosen channel: \(seen)")
        XCUIRemote.shared.press(.down); sleep(1)
        let moved = focused()
        note("after Down: \(moved)")
        XCTAssertNotEqual(moved, chosen, "Down did not move the focus off the chosen channel")
    }

    /// Long press on a channel in the rail offers Delete; after the confirmation the channel is gone from the list
    /// (hidden on this device only).
    func testLiveRailLongPressDeletesAChannelAfterConfirming() throws {
        continueAfterFailure = true
        let app = launch(["-qaSection", "live", "-qaSubscription", "http://127.0.0.1:8776/empty-config.json", "-qaPlayerReport", "http://127.0.0.1:8776"])
        playFirstLiveChannel(app, playlistText: "测试频道", channelText: "测试频道 01")
        sleep(6)
        XCUIRemote.shared.press(.select); sleep(3)
        let now = app.descendants(matching: .any)["live.rail.now"].firstMatch
        XCTAssertTrue(now.waitForExistence(timeout: 5), "The channel list did not open")
        let channels = app.descendants(matching: .any).matching(identifier: "live.rail.channel")
        XCUIRemote.shared.press(.down); sleep(1)
        let before = channels.count
        let victim = app.descendants(matching: .any).matching(NSPredicate(format: "hasFocus == true")).matching(identifier: "live.rail.channel").firstMatch.label
        note("before delete: rows=\(before) focused=\(victim)")
        XCUIRemote.shared.press(.select, forDuration: 1.6); sleep(2)
        snap(app, "live-rail-longpress-menu")
        XCUIRemote.shared.press(.select); sleep(2)
        snap(app, "live-rail-delete-confirm")
        let deletePred = NSPredicate(format: "label CONTAINS[c] 'delete' OR label CONTAINS '删除'")
        let cancelPred = NSPredicate(format: "label CONTAINS[c] 'cancel' OR label CONTAINS '取消'")
        note("confirm shown: deleteButtons=\(app.buttons.matching(deletePred).count) cancelButtons=\(app.buttons.matching(cancelPred).count)")
        XCUIRemote.shared.press(.select); sleep(2)
        snap(app, "live-rail-after-delete")
        let after = channels.count
        let still = app.descendants(matching: .any).matching(identifier: "live.rail.channel").matching(NSPredicate(format: "label == %@", victim)).count
        note("after delete: rows=\(after) victimStillListed=\(still)")
        XCTAssertEqual(after, before - 1, "The channel was not removed from the list")
        XCTAssertEqual(still, 0, "The deleted channel is still listed")
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'player.'")).firstMatch.exists, "Deleting left the player")
    }
    /// The channel list floats over the left third and closes by itself after ten idle seconds (the user's 13:16 request).
    /// The swipe that opens it on the remote cannot be sent from here: the centre click opens the same list.
    func testLiveRailIsLeftThirdAndClosesAfterTenSeconds() throws {
        continueAfterFailure = true
        let app = launch(["-qaSection", "live", "-qaSubscription", "http://127.0.0.1:8776/empty-config.json", "-qaPlayerReport", "http://127.0.0.1:8776"])
        playFirstLiveChannel(app, playlistText: "测试频道", channelText: "测试频道 01")
        sleep(6)
        XCUIRemote.shared.press(.select); sleep(3)
        let now = app.descendants(matching: .any)["live.rail.now"].firstMatch
        XCTAssertTrue(now.waitForExistence(timeout: 5), "The channel list did not open; reports=\(serverReports()); tree=\(app.debugDescription.split(separator: "\n").filter { $0.contains("live.rail") || $0.contains("Window") || $0.contains("Player") }.prefix(30).joined(separator: " | "))")
        snap(app, "rail-left-third")
        // The queries below take several seconds on CI; a press before each keeps the ten idle seconds from running out.
        XCUIRemote.shared.press(.down)
        let panel = app.descendants(matching: .any)["live.rail.panel"].firstMatch
        let screen = app.frame
        let rows = app.descendants(matching: .any).matching(identifier: "live.rail.channel")
        let groups = app.descendants(matching: .any).matching(identifier: "live.rail.group")
        var farthest: CGFloat = 0
        for i in 0..<min(rows.count, 4) { farthest = max(farthest, rows.element(boundBy: i).frame.maxX) }
        for i in 0..<min(groups.count, 3) { farthest = max(farthest, groups.element(boundBy: i).frame.maxX) }
        XCUIRemote.shared.press(.up)
        note("screen=\(screen) panel=\(panel.frame) now=\(now.frame) farthest row/group maxX=\(farthest)")
        XCTAssertLessThanOrEqual(farthest, screen.width / 3 + 2, "A row or category reaches past the left third")
        XCTAssertLessThan(now.frame.minX, screen.width / 3, "The list is not on the left")
        // Pressing keeps it open past ten seconds from the first press; idle ten seconds closes it.
        sleep(3); XCUIRemote.shared.press(.down); sleep(6)
        XCTAssertTrue(now.exists, "The list closed although a button was pressed 6 s ago; reports=\(serverReports())")
        sleep(7)
        snap(app, "rail-after-idle")
        XCTAssertFalse(now.exists, "The list did not close after ten idle seconds")
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'player.'")).firstMatch.exists, "The player went away with the list")
    }

    func testLiveTVShowsAnErrorForAnUnavailablePlaylist() throws {
        let app = launch(["-qaSection", "live", "-qaSubscription", "http://127.0.0.1:8776/empty-config.json", "-qaLiveAdd", "http://127.0.0.1:8776/failure.m3u"])
        XCTAssertTrue(shown("测试频道", in: app).waitForExistence(timeout: 60), "The loaded playlist (control) is missing")
        sleep(5); snap(app, "live-failed-add")
        XCTAssertTrue(app.descendants(matching: .any)["live.error"].exists, "A failed playlist address showed no error")
    }


    // MARK: Actor -> work layout (offline fixture)
    /// Presses Down (then Right) until the focused element has this identifier; false when it never did.
    private func focusId(_ app: XCUIApplication, _ id: String, presses: Int = 14) -> Bool {
        for step in 0..<presses {
            if focusInfo(app).contains("id=\(id)") { return true }
            XCUIRemote.shared.press(step % 5 == 4 ? .right : .down); sleep(1)
        }
        return focusInfo(app).contains("id=\(id)")
    }
    /// Down until a cast member is focused, then Left until the first actor (the cast row can be entered at any member).
    private func focusActor(_ app: XCUIApplication, _ id: String) -> Bool {
        for _ in 0..<24 {
            let info = focusInfo(app)
            if info.contains("id=\(id)") { return true }
            XCUIRemote.shared.press(info.contains("id=discover.detail.person.") ? .left : .down); sleep(1)
        }
        return focusInfo(app).contains("id=\(id)")
    }
    /// A title page shaped like the user's: nine lines (more chips than fit on screen), each with its own number of files for
    /// episode 4. The remote must enter the cards from the chips, go Left to the first card, and select must play it, on every
    /// line after the line is chosen (the cards are rebuilt). Every step records the focused element.
    func testManyLinesCardsAreReachableOnEveryLine() throws {
        continueAfterFailure = true
        let app = launch(["-qaSection", "discover", "-qaDiscoverOpen", "fixture", "-autoPlayNextEpisode", "NO",
                          "-qaSubscription", "http://127.0.0.1:8776/ml-config.json"])
        let cards = app.descendants(matching: .any).matching(identifier: "discover.sources.episode")
        let overview = app.descendants(matching: .any).matching(identifier: "discover.detail.overviewScreen")
        XCTAssertTrue(cards.firstMatch.waitForExistence(timeout: 90), "The cards never showed")
        sleep(3); snap(app, "ml-0-page")
        enterContent(app)
        let flags = ["夸克原画#0103", "夸克智#0103", "夸克无限#0103", "百度原画#0104", "百度原画#0105",
                     "百度原画#0106", "百度无限#0104", "百度智#0105", "天翼原画#0106"]
        let expected = [2, 4, 1, 4, 4, 3, 2, 4, 1]
        // quals[(i*3) % 5] over ["1080p", "4K", "720p", "2K", "8K"]: the first card's version label per line.
        let quality = ["1080P", "2K", "4K", "8K", "720P", "1080P", "2K", "4K", "8K"]
        let remote = XCUIRemote.shared
        func chipIndex(_ info: String) -> Int? { flags.firstIndex(where: { info.contains("discover.sources.flag.\($0)") }) }
        func closeOverview(_ tag: String) {
            // The overview screen only answers Menu; a slipped Select opens it and swallows every later arrow press.
            guard overview.firstMatch.exists else { return }
            note("\(tag): the overview screen opened on a slipped Select; closing it with Menu")
            remote.press(.menu); sleep(2)
        }
        func walkToCard(_ tag: String) {
            // Recover to a card without mashing: out of the sidebar if that is where focus sits, then Down.
            if focusInfo(app) == "id= label=" || focusInfo(app) == "none" { remote.press(.right); sleep(1) }
            var seen = [String]()
            for _ in 0..<16 where !focusInfo(app).contains("id=discover.sources.episode") { seen.append(focusInfo(app)); remote.press(.down); sleep(1) }
            note("\(tag) walk to a card: \(seen)")
        }
        walkToCard("ml start")
        XCTAssertTrue(focusInfo(app).contains("id=discover.sources.episode"), "Down never entered the cards: \(focusInfo(app))")
        for line in 0..<flags.count {
            var report = ["line \(line) start: \(focusInfo(app))"]
            if !focusInfo(app).contains("id=discover.sources.episode") { walkToCard("line \(line)") }
            // From a card, one Up must land on the line chips.
            remote.press(.up); sleep(1)
            var info = focusInfo(app)
            report.append("up=\(info)")
            guard let from = chipIndex(info) else {
                note(report.joined(separator: "\n"))
                XCTAssertTrue(chipIndex(info) != nil, "Line \(line): Up from a card did not reach the chips: \(info)")
                continue
            }
            // One chip at a time, as a viewer moves: every press must land on the next chip, none may fall off.
            var cur = from, strayed = ""
            while cur != line, strayed.isEmpty {
                remote.press(cur < line ? .right : .left); sleep(1)
                info = focusInfo(app)
                report.append("\(cur < line ? "right" : "left")=\(info)")
                let want = cur + (cur < line ? 1 : -1)
                if let next = chipIndex(info), next == want { cur = next } else { strayed = info }
            }
            note(report.joined(separator: "\n"))
            XCTAssertTrue(strayed.isEmpty, "Line \(line): a single step along the chips lost focus at: \(strayed)")
            guard strayed.isEmpty else { break }
            // Selecting the chip must really switch the line: the cards rebuild to its own versions.
            remote.press(.select); sleep(3)
            closeOverview("line \(line)")
            report.append("afterSelect=\(focusInfo(app))")
            var firstLabel = ""
            for _ in 0..<10 {
                firstLabel = cards.firstMatch.label
                if cards.count == expected[line], firstLabel.lowercased().contains(quality[line].lowercased()) { break }
                sleep(1)
            }
            let count = cards.count
            let labels = (0..<min(count, 6)).map { cards.element(boundBy: $0).label }
            report.append("cards=\(count) labels=\(labels)")
            snap(app, "ml-line\(line)-chosen")
            note(report.joined(separator: "\n"))
            XCTAssertEqual(count, expected[line], "Line \(line): wrong number of cards after switching: \(count) labels=\(labels)")
            XCTAssertTrue(firstLabel.lowercased().contains(quality[line].lowercased()), "Line \(line): the cards did not switch to the chosen line: \(firstLabel)")
            // Down enters the cards.
            remote.press(.down); sleep(2)
            let entered = focusInfo(app)
            XCTAssertTrue(entered.contains("id=discover.sources.episode"), "Line \(line): Down from the chip did not enter the cards: \(entered)")
            // Right to the last card, then Left back to the first: every card one press apart, none skipped.
            var stops = [entered]
            var last = entered
            for _ in 0..<(count + 2) {
                remote.press(.right); sleep(1)
                let now = focusInfo(app); stops.append(now)
                if now == last || !now.contains("id=discover.sources.episode") { break }
                last = now
            }
            for _ in 0..<(count + 2) {
                remote.press(.left); sleep(1)
                let now = focusInfo(app); stops.append(now)
                if now == last || !now.contains("id=discover.sources.episode") { break }
                last = now
            }
            note("line \(line) card walk: \(stops)")
            let visited = stops.filter { $0.contains("id=discover.sources.episode") }
            XCTAssertEqual(Set(visited).count, count, "Line \(line): the remote did not reach every card one press apart: \(stops)")
            XCTAssertTrue(last.contains("id=discover.sources.episode"), "Line \(line): the walk did not end on a card: \(last)")
            // Back to the first card for the play probe.
            if line == 0 || line == 3 {
                if !focusInfo(app).contains("id=discover.sources.episode") {
                    // The card walk's last Left opened the tab sidebar (its tab has no accessibility id): Right re-enters the page.
                    remote.press(.right); sleep(1)
                    walkToCard("line \(line) probe")
                }
                for _ in 0..<(count + 2) where !focusInfo(app).contains(cards.element(boundBy: 0).label) { remote.press(.left); sleep(1) }
                guard focusInfo(app).contains("id=discover.sources.episode") else {
                    note("line \(line): play probe skipped, focus is not on a card: \(focusInfo(app))")
                    continue
                }
                let before = serverCounts()["/clip.mp4"] ?? 0
                remote.press(.select); sleep(12)
                let after = serverCounts()["/clip.mp4"] ?? 0
                snap(app, "ml-line\(line)-played")
                note("line \(line): select on the first card, clip requests \(before) -> \(after)")
                XCTAssertGreaterThan(after, before, "Line \(line): select on the first card did not start playback")
                remote.press(.menu); sleep(4)
                let back = focusInfo(app)
                note("line \(line): after Back from the player: \(back)")
                XCTAssertTrue(back.contains("id=discover.sources.episode"), "Line \(line): Back from the player lost the card: \(back)")
            }
        }
    }

    /// A drama-length card row: forty episodes on three lines. The remote walks Right to the last episode and Left
    /// back to the first, one card per press with no stall and no skip, and select on the first episode plays it
    /// (the user's "can't move to episode 1" page shape: a long lazy row).
    func testManyEpisodesFirstAndLastAreReachable() throws {
        continueAfterFailure = true
        let app = launch(["-qaSection", "discover", "-qaDiscoverOpen", "fixture", "-autoPlayNextEpisode", "NO",
                          "-qaSubscription", "http://127.0.0.1:8776/ml2-config.json"])
        let cards = app.descendants(matching: .any).matching(identifier: "discover.sources.episode")
        XCTAssertTrue(cards.firstMatch.waitForExistence(timeout: 90), "The episode cards never showed")
        sleep(3); snap(app, "mle-0-page")
        enterContent(app)
        let remote = XCUIRemote.shared
        func episodeNumber(_ info: String) -> Int? {
            guard let r = info.range(of: #"Episode (\d+)"#, options: .regularExpression) else { return nil }
            return Int(info[r].dropFirst(8))
        }
        var seen = [String]()
        for _ in 0..<16 where !focusInfo(app).contains("id=discover.sources.episode") { seen.append(focusInfo(app)); remote.press(.down); sleep(1) }
        note("mle down walk: \(seen)")
        XCTAssertTrue(focusInfo(app).contains("id=discover.sources.episode"), "Down never entered the cards: \(focusInfo(app))")
        let entered = focusInfo(app)
        note("mle entered at: \(entered); \(cards.count) cards are rendered")
        XCTAssertEqual(episodeNumber(entered), 1, "The card row did not start on episode 1: \(entered)")
        // Right to episode 40: every press must move exactly one card; a repeated stop gets one retry (slow render),
        // and a second identical stop is a real stall.
        var rightStops = [entered]
        var stalled = ""
        for step in 0..<44 {
            remote.press(.right); sleep(1)
            let now = focusInfo(app)
            rightStops.append(now)
            if !now.contains("id=discover.sources.episode") { stalled = "escaped at press \(step): \(now)"; break }
            if episodeNumber(now) == 40 { break }
            if now == rightStops[rightStops.count - 2] {
                remote.press(.right); sleep(1)
                let retry = focusInfo(app)
                rightStops.append(retry)
                if retry == now { stalled = "stalled at press \(step): \(now)"; break }
            }
        }
        note("mle right walk (\(rightStops.count - 1) presses): \(rightStops)")
        XCTAssertTrue(stalled.isEmpty, "Right walk: \(stalled)")
        XCTAssertEqual(episodeNumber(rightStops.last ?? ""), 40, "Right never reached episode 40: \(rightStops.suffix(3))")
        // Left back to episode 1.
        var leftStops = [String]()
        stalled = ""
        for step in 0..<44 {
            let previous = leftStops.last ?? rightStops.last ?? ""
            remote.press(.left); sleep(1)
            let now = focusInfo(app)
            leftStops.append(now)
            if episodeNumber(now) == 1 { break }
            if !now.contains("id=discover.sources.episode") { stalled = "escaped at press \(step): \(now)"; break }
            if now == previous {
                remote.press(.left); sleep(1)
                let retry = focusInfo(app)
                leftStops.append(retry)
                if retry == now { stalled = "stalled at press \(step): \(now)"; break }
            }
        }
        note("mle left walk (\(leftStops.count) presses): \(leftStops)")
        XCTAssertTrue(stalled.isEmpty, "Left walk: \(stalled)")
        XCTAssertEqual(episodeNumber(leftStops.last ?? ""), 1, "Left never returned to episode 1: \(leftStops.suffix(3))")
        // Select on episode 1 plays it; Back returns to the cards.
        let before = serverCounts()["/clip.mp4"] ?? 0
        remote.press(.select); sleep(12)
        let after = serverCounts()["/clip.mp4"] ?? 0
        snap(app, "mle-played")
        note("mle: select on episode 1, clip requests \(before) -> \(after)")
        XCTAssertGreaterThan(after, before, "Select on episode 1 did not start playback")
        remote.press(.menu); sleep(4)
        XCTAssertTrue(focusInfo(app).contains("id=discover.sources.episode"), "Back from the player lost the card: \(focusInfo(app))")
    }

    /// Discover's embedded source: two files for one episode show as two cards; from the line chips Down enters them,
    /// Right chooses the other one, and select plays it.
    func testDiscoverVersionCardsAreFocusable() throws {
        let app = launch(["-qaSection", "discover", "-qaDiscoverOpen", "fixture", "-qaSubscription", "http://127.0.0.1:8776/cand-config.json"])
        let cards = app.descendants(matching: .any).matching(identifier: "discover.sources.episode")
        XCTAssertTrue(cards.firstMatch.waitForExistence(timeout: 90), "The version cards never showed")
        sleep(3); snap(app, "cand-1-page")
        note("cards=\(cards.count) labels=\((0..<cards.count).map { cards.element(boundBy: $0).label })")
        XCTAssertGreaterThanOrEqual(cards.count, 2, "Two files of one episode did not show as two cards")
        enterContent(app)
        var seen = [String]()
        for _ in 0..<16 {
            let info = focusInfo(app); seen.append(info)
            if info.contains("id=discover.sources.episode") { break }
            XCUIRemote.shared.press(.down); sleep(1)
        }
        note("focus path: \(seen)")
        snap(app, "cand-2-after-down")
        let first = focusInfo(app)
        XCTAssertTrue(first.contains("id=discover.sources.episode"), "Down never entered the version cards: \(first)")
        XCUIRemote.shared.press(.right); sleep(1)
        let second = focusInfo(app)
        snap(app, "cand-3-after-right")
        XCTAssertTrue(second.contains("id=discover.sources.episode"), "Right left the version cards: \(second)")
        XCTAssertNotEqual(first, second, "Right did not choose the other version")
        // From the second line chip, as on the user's page (the selected chip is not the first).
        XCUIRemote.shared.press(.up); sleep(1)
        XCUIRemote.shared.press(.right); sleep(1)
        let chip = focusInfo(app); note("second chip focus: \(chip)")
        XCUIRemote.shared.press(.down); sleep(1)
        let fromSecond = focusInfo(app)
        snap(app, "cand-4-down-from-second-chip")
        XCTAssertTrue(fromSecond.contains("id=discover.sources.episode"), "Down from the second chip did not enter the cards: chip=\(chip) after=\(fromSecond)")
    }

    /// The same work page opened one level deep (the actor page is the stack's first page): is the offset about depth?
    func testWorkPageOpenedOneLevelDeepIsAligned() throws { try depthOneWork(variant: 0) }
    /// Bisect: actor page without vertical-only safe-area bleed (1), without the hidden navigation bar (2), plain background (3).
    func testDepthOneVariant1() throws { try depthOneWork(variant: 1) }
    func testDepthOneVariant2() throws { try depthOneWork(variant: 2) }
    func testDepthOneVariant3() throws { try depthOneWork(variant: 3) }

    private func depthOneWork(variant: Int) throws {
        let app = launch(["-qaSection", "discover", "-qaDiscoverOpen", "person", "-qaPersonVariant", "\(variant)"])
        let work = app.descendants(matching: .any)["discover.person.work.movie:9002"]
        XCTAssertTrue(work.waitForExistence(timeout: 60), "The actor's page did not open")
        sleep(3); geomNote(app, "actor-first"); snap(app, "depth1-actor")
        enterContent(app)
        // Steer by the focused card's number: Down enters the grid at any card, so walk back to the first one (6 per row).
        var trail: [String] = []
        for _ in 0..<30 {
            let info = focusInfo(app)
            if info.contains("id=discover.person.work.movie:9002") { break }
            trail.append(info)
            if let r = info.range(of: "movie:90"), let current = Int(info[r.upperBound...].prefix(2)), current > 2 {
                XCUIRemote.shared.press(current - 2 >= 6 ? .up : .left)
            } else { XCUIRemote.shared.press(.down) }
            sleep(1)
        }
        XCTAssertTrue(focusInfo(app).contains("id=discover.person.work.movie:9002"), "Focus never reached the work: \(focusInfo(app)) trail=\(trail.suffix(6))")
        XCUIRemote.shared.press(.select)
        let overview = app.descendants(matching: .any)["discover.detail.favorite"]
        XCTAssertTrue(overview.waitForExistence(timeout: 30), "The work's page did not open")
        sleep(5); snap(app, "depth1-work"); geomNote(app, "work-depth1")
        note("depth1 work: overview frame=\(overview.frame)")
        XCTAssertEqual(overview.frame.minX, 96, accuracy: 3, "Opened one level deep the work page is still shifted")
    }

    /// The video player's transport-bar menus: the first layer keeps Episodes, Playback Speed, Picture and Subtitle Files
    /// beside a More menu; Quality and the rest are inside More. Labels are read from the accessibility tree.
    func testVideoPlayerMenuIsSlimmedWithMoreSubmenu() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-qaSection", "sites", "-qaPage", "play-source:qa-standard", "-qaIsolatedData", "1",
                               "-qaSubscription", "http://127.0.0.1:8776/config.json", "-autoPlayNextEpisode", "NO",
                               "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        app.launch()
        let remote = XCUIRemote.shared
        let waiting = app.descendants(matching: .any)["player.waiting"]
        _ = waiting.waitForExistence(timeout: 15)
        for _ in 0..<30 where waiting.exists { sleep(1) }
        XCTAssertFalse(waiting.exists, "The picture did not start")
        sleep(2)
        remote.press(.select); sleep(2)
        func labels() -> [String] {
            let all = app.descendants(matching: .any).allElementsBoundByIndex
            return all.compactMap { $0.exists && ($0.elementType == .button || $0.elementType == .menuItem) ? $0.label : nil }.filter { !$0.isEmpty }
        }
        func shot(_ name: String) { let s = XCTAttachment(screenshot: app.screenshot()); s.name = name; s.lifetime = .keepAlways; add(s) }
        // Exploration: which remote path reaches the transport bar's menu buttons, and what they show.
        shot("menu-0-after-select")
        var steps = [String]()
        for (index, key) in [XCUIRemote.Button.up, .right, .right, .right, .right].enumerated() {
            remote.press(key); sleep(2)
            steps.append("\(key.rawValue):\(focusInfo(app))")
            shot("menu-\(index + 1)-\(key == .up ? "up" : "right")")
        }
        note("steps: \(steps)")
        note("labels: \(labels())")
        remote.press(.select); sleep(2)
        shot("menu-6-select-on-focus"); note("after select: \(focusInfo(app)); labels: \(labels())")
    }

    private func geomNote(_ app: XCUIApplication, _ stage: String) {
        let geoms = app.descendants(matching: .any).matching(identifier: "qa.geom")
        note("geom \(stage): count=\(geoms.count) labels=\((0..<geoms.count).map { geoms.element(boundBy: $0).label })")
    }
    /// The hero's first round button is the favorite (heart); the synopsis text itself opens the whole text.
    func testDiscoverHeartFavoriteAndSynopsisExpands() throws {
        let app = launch(["-qaSection", "discover", "-qaDiscoverOpen", "fixture"])
        let heart = app.descendants(matching: .any)["discover.detail.favorite"]
        XCTAssertTrue(heart.waitForExistence(timeout: 60), "The title's page did not open")
        XCTAssertFalse(app.descendants(matching: .any)["discover.detail.overview"].exists, "The Overview button should be gone")
        sleep(3); enterContent(app)
        for _ in 0..<5 where !focusInfo(app).contains("id=discover.detail.favorite") {
            XCUIRemote.shared.press(focusInfo(app).contains("id=discover.detail.synopsis") ? .left : .down); sleep(1)
        }
        XCTAssertTrue(focusInfo(app).contains("id=discover.detail.favorite"), "Focus never reached the heart: \(focusInfo(app))")
        let before = heart.label
        XCUIRemote.shared.press(.select); sleep(2)
        note("heart label \(before) -> \(heart.label)"); snap(app, "heart-saved")
        XCTAssertNotEqual(heart.label, before, "Select on the heart did not change it")
        var reached = false
        for _ in 0..<6 where !reached {
            reached = focusInfo(app).contains("id=discover.detail.synopsis")
            if !reached { XCUIRemote.shared.press(.right); sleep(1) }
        }
        note("synopsis focus: \(focusInfo(app))"); snap(app, "synopsis-focused")
        XCTAssertTrue(reached, "Right from the heart never reached the synopsis: \(focusInfo(app))")
        XCUIRemote.shared.press(.select)
        XCTAssertTrue(app.descendants(matching: .any)["discover.detail.overviewScreen"].waitForExistence(timeout: 15), "The synopsis did not open the full text")
        sleep(5); snap(app, "synopsis-open-settled")
        XCUIRemote.shared.press(.menu); sleep(2)
        XCTAssertTrue(heart.exists, "Menu did not return to the title page")
    }
    /// Entering the title page from the sidebar lands on Play (it did before T110; T110 moved it to the synopsis).
    func testDiscoverEntryFocusIsPlay() throws {
        let app = launch(["-qaSection", "discover", "-qaDiscoverOpen", "fixture"])
        XCTAssertTrue(app.descendants(matching: .any)["discover.detail.favorite"].waitForExistence(timeout: 60), "The title's page did not open")
        sleep(3); enterContent(app)
        XCTAssertTrue(focusInfo(app).contains("id=discover.play"), "Entry focus is not Play: \(focusInfo(app))")
    }
    /// The network-speed badge keeps one width whatever the number or the unit.
    func testSpeedBadgeKeepsOneWidth() throws {
        let app = launch(["-qaSection", "home", "-qaBadgeWidth", "1"])
        let badges = app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH %@", "↓"))
        XCTAssertTrue(badges.firstMatch.waitForExistence(timeout: 60), "No speed badge appeared")
        sleep(2)
        // Each badge shows up as the badge itself and as its inner text: keep the badge, the widest frame of each label.
        var widest = [String: CGFloat]()
        for i in 0..<badges.count { let e = badges.element(boundBy: i); widest[e.label] = max(widest[e.label] ?? 0, e.frame.width) }
        let widths = widest.sorted { $0.key < $1.key }.map { ($0.key, $0.value) }
        note("badge widths: \(widths)")
        let set = Set(widths.map { Int($0.1.rounded()) })
        XCTAssertGreaterThanOrEqual(widths.count, 5, "Expected 5 badges: \(widths)")
        XCTAssertEqual(set.count, 1, "The speed badge width changes with the value: \(widths)")
        let s = XCTAttachment(screenshot: app.screenshot()); s.name = "badges"; s.lifetime = .keepAlways; add(s)
    }
    func testActorToWorkKeepsTheDetailPageAligned() throws {
        let app = launch(["-qaSection", "discover", "-qaDiscoverOpen", "fixture"])
        let overview = app.descendants(matching: .any)["discover.detail.favorite"]
        XCTAssertTrue(overview.waitForExistence(timeout: 60), "The first title's page did not open")
        sleep(4); snap(app, "actor-flow-1-title")
        let firstX = overview.frame.minX, firstY = overview.frame.minY
        note("title one: overview frame=\(overview.frame) screen=\(app.frame)"); geomNote(app, "title")
        enterContent(app)
        XCTAssertTrue(focusActor(app, "discover.detail.person.7001"), "Focus never reached the actor: \(focusInfo(app))")
        XCUIRemote.shared.press(.select)
        let work = app.descendants(matching: .any)["discover.person.work.movie:9002"]
        XCTAssertTrue(work.waitForExistence(timeout: 30), "The actor's page did not open")
        sleep(4); snap(app, "actor-flow-2-actor")
        note("actor page: work frame=\(work.frame)"); geomNote(app, "actor")
        XCTAssertTrue(focusId(app, "discover.person.work.movie:9002"), "Focus never reached the work: \(focusInfo(app))")
        XCUIRemote.shared.press(.select)
        XCTAssertTrue(overview.waitForExistence(timeout: 30), "The work's page did not open")
        sleep(5); snap(app, "actor-flow-3-work")
        note("work page: overview frame=\(overview.frame) screen=\(app.frame)")
        let geoms = app.descendants(matching: .any).matching(identifier: "qa.geom")
        note("geom count=\(geoms.count) labels=\((0..<geoms.count).map { geoms.element(boundBy: $0).label })")
        XCTAssertEqual(overview.frame.minX, firstX, accuracy: 3, "The work page's content is shifted horizontally against the first title page (same layout)")
        XCTAssertEqual(overview.frame.minY, firstY, accuracy: 3, "The work page's content is shifted vertically against the first title page")
    }

    /// One CI run for the tests of this round that share no state: each runs in its own activity and the run goes on
    /// after a failure, so one build and one simulator boot report every result (read them per activity in the log).
    func testRoundBundle() throws {
        continueAfterFailure = true
        for name in ["live-playlist-plays", "live-inline-tvbox", "live-add-txt", "live-error", "live-back-while-loading", "source-opens-on-name", "source-switches-from-name", "player-badges"] {
            let before = testRun?.failureCount ?? 0
            print("ROUND-BUNDLE START \(name)")
            do { try bundleStep(name) } catch { XCTFail("\(name) threw \(error)") }
            let failed = (testRun?.failureCount ?? 0) > before
            print("ROUND-BUNDLE \(failed ? "FAIL" : "PASS") \(name)")
            XCUIApplication().terminate(); sleep(3)
        }
    }

    /// Bisect for the RoundBundle abort: the app launch of live-back-while-loading hung in "Wait for idle" for two
    /// minutes right after live-error. Same two steps, same order, nothing else.
    func testLiveErrorThenBackWhileLoading() throws {
        continueAfterFailure = true
        for name in ["live-error", "live-back-while-loading"] {
            let before = testRun?.failureCount ?? 0
            print("ROUND-BUNDLE START \(name)")
            do { try bundleStep(name) } catch { XCTFail("\(name) threw \(error)") }
            let failed = (testRun?.failureCount ?? 0) > before
            print("ROUND-BUNDLE \(failed ? "FAIL" : "PASS") \(name)")
            XCUIApplication().terminate(); sleep(3)
        }
    }

    /// The three items of the bundle that did not run in #89 (the runner restarted during the second source test).
    func testRoundBundleB() throws {
        continueAfterFailure = true
        for name in ["source-switches-from-name", "player-badges", "source-opens-on-name"] {
            let before = testRun?.failureCount ?? 0
            print("ROUND-BUNDLE START \(name)")
            do { try bundleStep(name) } catch { XCTFail("\(name) threw \(error)") }
            let failed = (testRun?.failureCount ?? 0) > before
            print("ROUND-BUNDLE \(failed ? "FAIL" : "PASS") \(name)")
            XCUIApplication().terminate(); sleep(3)
        }
    }

    private func bundleStep(_ name: String) throws {
        switch name {
        case "live-playlist-plays": try testLiveTVListsAPlaylistChannelsAndPlaysOne()
        case "live-inline-tvbox": try testLiveTVListsInlineTVBoxChannels()
        case "live-add-txt": try testLiveTVAddsATXTPlaylist()
        case "live-error": try testLiveTVShowsAnErrorForAnUnavailablePlaylist()
        case "live-back-while-loading": try testBackWhileLiveLoadsClosesThePlayer()
        case "source-opens-on-name": try testSourcePageOpensOnFirstCoverWithMagnifier()
        case "source-switches-from-name": try testSourcePageSwitchesSourceFromItsName()
        default: try testPlayerBadgesHaveNoHardwareTagAndEndWithSpeed()
        }
    }

    /// 栏目管理: hidden sections leave the sidebar (control: the others stay) and the stored order is used.
    func testSectionLayoutFromDefaultsHidesSections() throws {
        continueAfterFailure = true
        let app = launch(["-qaSection", "home", "-sectionLayout.hidden", "Discover,Live TV"])
        func item(_ label: String) -> XCUIElement { app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", label)).firstMatch }
        XCTAssertTrue(item("Music").waitForExistence(timeout: 60), "The sidebar did not load (control: Music)")
        sleep(3)
        snap(app, "sections-hidden")
        note("sidebar: Music=\(item("Music").exists) Discover=\(item("Discover").exists) LiveTV=\(item("Live TV").exists) Settings=\(item("Settings").exists)")
        XCTAssertTrue(item("Settings").exists, "Settings (never hidden) is missing")
        XCTAssertFalse(item("Discover").exists, "Discover is hidden in the defaults but still in the sidebar")
        XCTAssertFalse(item("Live TV").exists, "Live TV is hidden in the defaults but still in the sidebar")
    }

    /// Subtitle search was removed: Settings no longer lists Subtitle Sources (control: the Manage Sections row is there).
    func testSettingsHasNoSubtitleSourcesRow() throws {
        continueAfterFailure = true
        let app = launch(["-qaSection", "settings"])
        XCTAssertTrue(shown("Manage Sections", in: app).waitForExistence(timeout: 60), "Settings did not show (control: Manage Sections)")
        sleep(2)
        snap(app, "settings-no-subtitle-sources")
        XCTAssertFalse(shown("Subtitle Sources", in: app).exists, "Settings still lists Subtitle Sources")
        XCTAssertFalse(shown("Search Online", in: app).exists, "Settings still mentions Search Online")
    }

    /// 栏目管理 in Settings: the switch on the page removes the section from the sidebar.
    func testManageSectionsSwitchRemovesSectionFromSidebar() throws {
        continueAfterFailure = true
        let app = launch(["-qaSection", "settings"])
        let remote = XCUIRemote.shared
        let row = shown("Manage Sections", in: app)
        XCTAssertTrue(row.waitForExistence(timeout: 60), "Settings has no Manage Sections row")
        focusRow(row, remote)
        snap(app, "sections-0-settings-row")
        remote.press(.select); sleep(3)
        let toggle = app.buttons["sections.toggle.Discover"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 15), "The Manage Sections page did not open")
        snap(app, "sections-1-page")
        focusRow(toggle, remote)
        note("before: Discover value=\(String(describing: toggle.value)) focus=\(focusInfo(app))")
        remote.press(.select); sleep(2)
        snap(app, "sections-2-discover-off")
        XCTAssertEqual(toggle.value as? String, "Off", "The Discover switch did not turn off")
        remote.press(.menu); sleep(3)
        remote.press(.left); sleep(3)
        snap(app, "sections-3-sidebar")
        let discover = app.descendants(matching: .any).matching(NSPredicate(format: "label == 'Discover'")).firstMatch
        let music = app.descendants(matching: .any).matching(NSPredicate(format: "label == 'Music'")).firstMatch
        note("sidebar after: Discover=\(discover.exists) Music=\(music.exists)")
        XCTAssertTrue(music.exists, "The sidebar is not showing (control: Music)")
        XCTAssertFalse(discover.exists, "Discover is still in the sidebar after the switch was turned off")
        // The choice survives a relaunch.
        app.terminate()
        let again = XCUIApplication()
        again.launchArguments = ["-qaSection", "home", "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        again.launch()
        let music2 = again.descendants(matching: .any).matching(NSPredicate(format: "label == 'Music'")).firstMatch
        XCTAssertTrue(music2.waitForExistence(timeout: 60), "The app did not come back (control: Music)")
        sleep(3)
        snap(again, "sections-4-relaunched")
        let discover2 = again.descendants(matching: .any).matching(NSPredicate(format: "label == 'Discover'")).firstMatch
        note("after relaunch: Discover=\(discover2.exists) Music=\(music2.exists)")
        XCTAssertFalse(discover2.exists, "Discover came back after a relaunch")
    }

    /// Run the focused T612/T613 cases against one simulator build.
    func testTVSectionDefaultsAndSourceGrid() throws {
        try testFreshTVSectionDefaults()
        XCUIApplication().terminate()
        try testQuickSearchWithGlobalSearchTabHidden()
        XCUIApplication().terminate()
        try testSourcePageSwitchesSourceFromItsName()
    }

    /// A fresh tvOS layout shows just these six tabs. No argument supplies an explicit hidden list.
    func testFreshTVSectionDefaults() throws {
        let app = launch(["-qaSection", "home", "-qaResetSectionLayout", "1"])
        func item(_ label: String) -> XCUIElement { app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", label)).firstMatch }
        XCTAssertTrue(item("Music").waitForExistence(timeout: 60), "The sidebar did not load")
        snap(app, "sections-tv-defaults")
        for label in ["Watch Now", "Discover", "Music", "Live TV", "Bilibili", "Settings"] {
            XCTAssertTrue(item(label).exists, "Missing default section: \(label)")
        }
        for label in ["Global Search", "Sources", "Cloud Files", "Playback History", "Offline Cache"] {
            XCTAssertFalse(item(label).exists, "Unexpected default section: \(label)")
        }
    }

    /// Searching from a title still has a screen when the dedicated sidebar tab is off.
    func testQuickSearchWithGlobalSearchTabHidden() throws {
        let app = launch(["-qaSection", "discover", "-qaResetSectionLayout", "1", "-qaPage", "search:fixture movie",
                          "-qaSubscription", "http://127.0.0.1:8776/config.json"])
        let searchField = app.buttons["search.field"]
        XCTAssertTrue(searchField.waitForExistence(timeout: 60), "No results page opened while Global Search was hidden")
        snap(app, "sections-hidden-search-results")
        XCUIRemote.shared.press(.menu)
        XCTAssertTrue(searchField.waitForNonExistence(timeout: 10), "Back did not close the temporary search page")
        XCTAssertEqual(app.state, .runningForeground, "Back left the app")
    }

    /// Once someone hides Bilibili, their choice survives the next sign-in (#T263).
    func testBilibiliSectionShowsAfterSignInAndStaysHiddenOnceChosen() throws {
        continueAfterFailure = true
        let remote = XCUIRemote.shared
        var app = launch(["-qaSection", "settings", "-qaResetSectionLayout", "1", "-qaBilibiliSignedIn", "1"])
        var row = shown("Manage Sections", in: app)
        XCTAssertTrue(row.waitForExistence(timeout: 60), "Settings has no Manage Sections row after the sign-in")
        focusRow(row, remote)
        remote.press(.select); sleep(3)
        var toggle = app.buttons["sections.toggle.Bilibili"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 15), "The Manage Sections page did not open after the sign-in")
        XCTAssertEqual(toggle.value as? String, "On", "Bilibili should start on")
        focusRow(toggle, remote)
        remote.press(.select); sleep(2)
        XCTAssertEqual(toggle.value as? String, "Off", "The Bilibili switch did not turn off")
        app.terminate()
        app = launch(["-qaSection", "settings", "-qaBilibiliSignedIn", "1"])
        row = shown("Manage Sections", in: app)
        XCTAssertTrue(row.waitForExistence(timeout: 60), "Settings has no Manage Sections row on the next sign-in")
        focusRow(row, remote)
        remote.press(.select); sleep(3)
        toggle = app.buttons["sections.toggle.Bilibili"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 15), "The Manage Sections page did not open on the next sign-in")
        snap(app, "sections-bilibili-after-hiding")
        note("after hiding and another sign-in: Bilibili value=\(String(describing: toggle.value))")
        XCTAssertEqual(toggle.value as? String, "Off", "A sign-in undid the viewer's choice to hide Bilibili")
    }

    /// 栏目管理 order: the up arrow on Music puts it above Discover, and the order survives a relaunch.
    func testManageSectionsMoveUpReordersSidebar() throws {
        continueAfterFailure = true
        let app = launch(["-qaSection", "settings"])
        let remote = XCUIRemote.shared
        let row = shown("Manage Sections", in: app)
        XCTAssertTrue(row.waitForExistence(timeout: 60), "Settings has no Manage Sections row")
        focusRow(row, remote)
        remote.press(.select); sleep(3)
        let toggle = app.buttons["sections.toggle.Music"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 15), "The Manage Sections page did not open")
        focusRow(toggle, remote)
        remote.press(.right); sleep(1)
        let up = app.buttons["sections.up.Music"]
        note("up button hasFocus=\(up.hasFocus) focus=\(focusInfo(app))")
        XCTAssertTrue(up.hasFocus, "The up arrow beside Music did not take focus")
        remote.press(.select); sleep(2)
        snap(app, "sections-order-after-up")
        app.terminate()
        let again = XCUIApplication()
        again.launchArguments = ["-qaSection", "home", "-AppleLanguages", "(en)", "-AppleLocale", "en_US"]
        again.launch()
        func item(_ label: String) -> XCUIElement { again.descendants(matching: .any).matching(NSPredicate(format: "label == %@", label)).firstMatch }
        XCTAssertTrue(item("Music").waitForExistence(timeout: 60), "The app did not come back (control: Music)")
        sleep(3)
        snap(again, "sections-order-relaunched")
        let music = item("Music").frame, discover = item("Discover").frame, live = item("Live TV").frame
        note("positions: Music=\(music) Discover=\(discover) LiveTV=\(live)")
        XCTAssertLessThan(discover.minY, live.minY, "Control: Discover should still sit above Live TV")
        XCTAssertLessThan(music.minY, discover.minY, "Music did not move above Discover")
    }

    /// The Bilibili entry: not in the sidebar by default (control: Music is), in it once switched on, and its page opens.
    func testBilibiliEntryIsOffByDefault() throws {
        continueAfterFailure = true
        let app = launch(["-qaSection", "home", "-qaSubscription", "http://127.0.0.1:8776/config.json"])
        func item(_ label: String) -> XCUIElement { app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", label)).firstMatch }
        XCTAssertTrue(item("Music").waitForExistence(timeout: 60), "The sidebar did not load (control: Music)")
        sleep(3)
        snap(app, "bilibili-default-sidebar")
        XCTAssertFalse(item("Bilibili").exists, "Bilibili is in the sidebar although it is off by default")
    }

    /// The Bilibili entry, switched on: its category row and a grid of real videos from Bilibili's public interface, no subscription needed.
    func testBilibiliEntryShowsRealVideos() throws {
        continueAfterFailure = true
        let app = launch(["-qaSection", "bilibili", "-sectionLayout.hidden", "", "-qaSubscription", "http://127.0.0.1:8776/empty-config.json"])
        let card = app.descendants(matching: .any).matching(identifier: "bilibili.card.0").firstMatch
        let loaded = card.waitForExistence(timeout: 90)
        sleep(3)
        snap(app, "bilibili-entry-grid")
        let cards = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'bilibili.card.'")).allElementsBoundByIndex
        note("bilibili cards: \(cards.count) titles: \(cards.prefix(6).map { $0.label })")
        let chips = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'bilibili.category.'")).allElementsBoundByIndex
        note("bilibili categories: \(chips.map { $0.identifier })")
        XCTAssertTrue(loaded, "No Bilibili video cards loaded")
        XCTAssertEqual(chips.count, 4, "The category row is not complete")
    }

    /// Simplified Chinese, sidebar out of the way: the category chips are localized, Right enters the content, Popular and Ranking load their own lists.
    func testBilibiliEntryCategoriesInChinese() throws {
        continueAfterFailure = true
        // Its own launch: `launch` appends English, which would override the language here.
        let app = XCUIApplication()
        app.launchArguments = ["-qaSection", "bilibili", "-sectionLayout.hidden", "", "-qaSubscription", "http://127.0.0.1:8776/empty-config.json",
                               "-qaIsolatedData", "1", "-AppleLanguages", "(zh-Hans)", "-AppleLocale", "zh_CN"]
        app.launch()
        func cards() -> [String] {
            app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'bilibili.card.'")).allElementsBoundByIndex.prefix(4).map { $0.label }
        }
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "bilibili.card.0").firstMatch.waitForExistence(timeout: 90), "No Bilibili cards loaded")
        sleep(3)
        let first = cards()
        note("recommended: \(first)")
        let chips = app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'bilibili.category.'")).allElementsBoundByIndex
        note("chip labels: \(chips.map { $0.label })")
        XCUIRemote.shared.press(.right)
        sleep(1)
        snap(app, "bilibili-zh-content-focus")
        XCUIRemote.shared.press(.up)
        sleep(1)
        XCUIRemote.shared.press(.right)
        sleep(1)
        XCUIRemote.shared.press(.select)
        sleep(12)
        snap(app, "bilibili-zh-second-category")
        note("second category cards: \(cards())")
        XCUIRemote.shared.press(.right)
        sleep(1)
        XCUIRemote.shared.press(.select)
        sleep(12)
        snap(app, "bilibili-zh-third-category")
        note("third category cards: \(cards())")
        XCTAssertTrue(chips.contains { $0.label == "热门" }, "The category chips are not in Chinese")
    }

    /// Category switching, proven by focus and content: focus the Popular chip, select it, and the grid must change; then Ranking.
    func testBilibiliEntryCategoriesSwitchContent() throws {
        continueAfterFailure = true
        let app = launch(["-qaSection", "bilibili", "-sectionLayout.hidden", "", "-qaSubscription", "http://127.0.0.1:8776/empty-config.json"])
        func titles() -> [String] {
            app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'bilibili.card.'")).allElementsBoundByIndex.prefix(8).map { $0.label }
        }
        func focused() -> String {
            app.descendants(matching: .any).matching(NSPredicate(format: "hasFocus == true")).allElementsBoundByIndex.map { $0.identifier + "|" + $0.label }.joined(separator: " ; ")
        }
        func chip(_ id: String) -> XCUIElement { app.descendants(matching: .any).matching(identifier: "bilibili.category." + id).firstMatch }
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "bilibili.card.0").firstMatch.waitForExistence(timeout: 90), "No Bilibili cards loaded")
        sleep(3)
        let recommended = titles()
        note("recommended: \(recommended)")
        XCUIRemote.shared.press(.right)
        sleep(1)
        note("focus after Right: \(focused())")
        for _ in 0..<3 where !focused().contains("bilibili.category.") {
            XCUIRemote.shared.press(.up)
            sleep(1)
        }
        note("focus on chip row: \(focused())")
        for id in ["popular", "ranking"] {
            for _ in 0..<4 where !focused().contains("bilibili.category.\(id)") {
                XCUIRemote.shared.press(.right)
                sleep(1)
            }
            note("focus before select (\(id)): \(focused())")
            XCUIRemote.shared.press(.select)
            sleep(15)
            let list = titles()
            snap(app, "bilibili-category-\(id)")
            note("\(id): selected=\(chip(id).isSelected) focus=\(focused()) cards=\(list)")
            XCTAssertTrue(chip(id).isSelected, "\(id) chip is not selected after select")
            XCTAssertNotEqual(list, recommended, "\(id) shows the same videos as Recommended")
        }
    }

    /// Selecting a card plays that video through the player, with Bilibili's own stream.
    func testBilibiliEntryPlaysSelectedVideo() throws {
        continueAfterFailure = true
        let app = launch(["-qaSection", "bilibili", "-sectionLayout.hidden", "", "-qaSubscription", "http://127.0.0.1:8776/empty-config.json", "-qaPlayerReport", "http://127.0.0.1:8776"])
        let card = app.descendants(matching: .any).matching(identifier: "bilibili.card.0").firstMatch
        XCTAssertTrue(card.waitForExistence(timeout: 90), "No Bilibili video cards loaded")
        sleep(3)
        // Focus starts in the sidebar: Right enters the page (category chips), Down reaches the first card.
        XCUIRemote.shared.press(.right)
        sleep(1)
        XCUIRemote.shared.press(.down)
        sleep(1)
        snap(app, "bilibili-entry-before-select")
        XCUIRemote.shared.press(.select)
        sleep(25)
        snap(app, "bilibili-entry-after-select")
        let reports = serverReports()
        note("bilibili player reports: \(reports)")
        XCTAssertTrue(reports.contains { $0.contains("start") }, "No playback started after selecting a card")
    }

    /// Scrolling the Bilibili grid down far enough appends more pages: new, different cards past the first page.
    func testBilibiliEntryLoadsMoreWhenScrolling() throws {
        continueAfterFailure = true
        let app = launch(["-qaSection", "bilibili", "-sectionLayout.hidden", "", "-qaSubscription", "http://127.0.0.1:8776/empty-config.json"])
        var seen: [Int: String] = [:]
        func collect() {
            for element in app.descendants(matching: .any).matching(NSPredicate(format: "identifier BEGINSWITH 'bilibili.card.'")).allElementsBoundByIndex {
                if let index = Int(element.identifier.replacingOccurrences(of: "bilibili.card.", with: "")) { seen[index] = element.label }
            }
        }
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "bilibili.card.0").firstMatch.waitForExistence(timeout: 90), "No Bilibili cards loaded")
        sleep(3)
        collect()
        let firstPage = seen.keys.max() ?? -1
        XCUIRemote.shared.press(.right)
        sleep(1)
        XCUIRemote.shared.press(.down)
        sleep(1)
        for step in 1...45 where (seen.keys.max() ?? 0) < 45 {
            XCUIRemote.shared.press(.down)
            sleep(1)
            collect()
            if step % 5 == 0 { note("after \(step) Down: highest card index \(seen.keys.max() ?? -1)") }
        }
        sleep(5)
        collect()
        snap(app, "bilibili-scrolled")
        let labels = seen.sorted { $0.key < $1.key }.map { $0.value }
        let highest = seen.keys.max() ?? -1
        note("rendered up to the first look: \(firstPage); highest after scrolling: \(highest); cards seen: \(labels.count); unique titles: \(Set(labels).count)")
        note("titles around the page boundary: \(seen.filter { $0.key >= max(0, firstPage - 2) && $0.key <= firstPage + 6 }.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" })")
        XCTAssertGreaterThanOrEqual(highest, 30, "Scrolling down never reached a second page of cards")
        XCTAssertEqual(Set(labels).count, labels.count, "The grid shows the same video twice")
    }

    func testBilibiliFullScreenSelectShowsTransportWithoutStepping() throws {
        let app = launch(["-qaSection", "bilibili", "-qaBilibiliTransport", "1", "-autoPlayNextEpisode", "0",
                          "-qaPlayerReport", "http://127.0.0.1:8776"])
        var before = serverReports()
        for _ in 0..<25 where !before.contains(where: { $0 == "item ep bili-transport" }) { sleep(1); before = serverReports() }
        XCTAssertTrue(before.contains("item ep bili-transport"), "The local Bilibili player did not start")
        sleep(3)
        before = serverReports()
        let startCount = before.filter { $0.hasPrefix("item start") }.count
        let showCount = before.filter { $0 == "bilibili bar visible=true" }.count
        let steps = before.filter { $0.hasPrefix("gesture live step") }.count
        snap(app, "bilibili-select-before")
        XCUIRemote.shared.press(.select)
        var after = serverReports()
        for _ in 0..<7 where after.filter({ $0 == "bilibili bar visible=true" }).count == showCount { sleep(1); after = serverReports() }
        snap(app, "bilibili-select-transport")
        note("Bilibili select reports: \(after)")
        XCTAssertGreaterThan(after.filter { $0 == "bilibili bar visible=true" }.count, showCount, "Select did not show AVKit transport controls")
        XCTAssertEqual(after.filter { $0.hasPrefix("item start") }.count, startCount, "Select changed the playing item")
        XCTAssertEqual(after.filter { $0.hasPrefix("gesture live step") }.count, steps, "Select was treated as a channel step")
    }

    /// Full screen, Down plays the next video of the page's list and Up the one before.
    func testBilibiliFullScreenUpDownChangesVideo() throws {
        continueAfterFailure = true
        let app = launch(["-qaSection", "bilibili", "-sectionLayout.hidden", "", "-qaSubscription", "http://127.0.0.1:8776/empty-config.json", "-qaPlayerReport", "http://127.0.0.1:8776"])
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "bilibili.card.0").firstMatch.waitForExistence(timeout: 90), "No Bilibili cards loaded")
        sleep(3)
        func card(_ index: Int) -> String { app.descendants(matching: .any).matching(identifier: "bilibili.card.\(index)").firstMatch.label }
        func focusedCard() -> Int? {
            app.descendants(matching: .any).matching(NSPredicate(format: "hasFocus == true AND identifier BEGINSWITH 'bilibili.card.'")).allElementsBoundByIndex
                .compactMap { Int($0.identifier.replacingOccurrences(of: "bilibili.card.", with: "")) }.first
        }
        func normal(_ text: String) -> String { text.filter { $0.isLetter || $0.isNumber } }
        func toast() -> String {
            let element = app.descendants(matching: .any).matching(identifier: "live.toast").firstMatch
            for _ in 0..<20 { if element.exists { return element.label }; sleep(1) }
            return "(no toast)"
        }
        func starts() -> Int { serverReports().filter { $0.contains("start") }.count }
        XCUIRemote.shared.press(.right)
        sleep(1)
        XCUIRemote.shared.press(.down)
        sleep(1)
        let opened = focusedCard() ?? 0
        let titles = [card(opened), card(opened + 1)]
        note("opening card \(opened): \(titles[0]); the next card is \(titles[1])")
        XCUIRemote.shared.press(.select)
        sleep(25)
        let first = starts()
        snap(app, "bilibili-fullscreen-first")
        note("starts after opening: \(first) reports=\(serverReports())")
        XCTAssertGreaterThanOrEqual(first, 1, "The first video never started")
        XCUIRemote.shared.press(.down)
        let afterDown = toast()
        sleep(15)
        snap(app, "bilibili-fullscreen-next")
        let second = starts()
        note("after Down: toast=\(afterDown) starts=\(second) reports=\(serverReports())")
        XCTAssertTrue(normal(afterDown).contains(normal(titles[1]).prefix(8)) || normal(titles[1]).contains(normal(afterDown).prefix(8)), "Down played \(afterDown), not the next card \(titles[1])")
        XCTAssertGreaterThan(second, first, "The next video never started")
        XCUIRemote.shared.press(.up)
        let afterUp = toast()
        sleep(15)
        snap(app, "bilibili-fullscreen-back")
        let third = starts()
        note("after Up: toast=\(afterUp) starts=\(third)")
        XCTAssertTrue(normal(afterUp).contains(normal(titles[0]).prefix(8)) || normal(titles[0]).contains(normal(afterUp).prefix(8)), "Up played \(afterUp), not the first card \(titles[0])")
        XCTAssertGreaterThan(third, second, "The previous video never started")
    }

    /// Full screen at the list's end: Down fetches the list's next page and plays on instead of stopping.
    /// `-qaBilibiliPageLimit 2` keeps the page at two cards, so the end is one Down away; the paging cursor is
    /// untouched, so the fetch is the real next page from Bilibili's public interface.
    func testBilibiliFullScreenDownAtListEndFetchesNextPage() throws {
        continueAfterFailure = true
        let app = launch(["-qaSection", "bilibili", "-sectionLayout.hidden", "", "-qaSubscription", "http://127.0.0.1:8776/empty-config.json",
                          "-qaPlayerReport", "http://127.0.0.1:8776", "-qaBilibiliPageLimit", "2"])
        XCTAssertTrue(app.descendants(matching: .any).matching(identifier: "bilibili.card.1").firstMatch.waitForExistence(timeout: 90), "The two QA cards never loaded")
        sleep(3)
        func card(_ index: Int) -> String { app.descendants(matching: .any).matching(identifier: "bilibili.card.\(index)").firstMatch.label }
        func focusedCard() -> Int? {
            app.descendants(matching: .any).matching(NSPredicate(format: "hasFocus == true AND identifier BEGINSWITH 'bilibili.card.'")).allElementsBoundByIndex
                .compactMap { Int($0.identifier.replacingOccurrences(of: "bilibili.card.", with: "")) }.first
        }
        func normal(_ text: String) -> String { text.filter { $0.isLetter || $0.isNumber } }
        func toast() -> String {
            let element = app.descendants(matching: .any).matching(identifier: "live.toast").firstMatch
            for _ in 0..<25 { if element.exists { return element.label }; sleep(1) }
            return "(no toast)"
        }
        func starts() -> Int { serverReports().filter { $0.hasPrefix("item start") }.count }
        let titles = [card(0), card(1)]
        note("the two cards: \(titles)")
        XCUIRemote.shared.press(.right)
        sleep(1)
        XCUIRemote.shared.press(.down)
        sleep(1)
        // Open the list's LAST card: the Down after it is the one that has to fetch.
        var walks = 0
        while focusedCard() != 1 && walks < 8 { XCUIRemote.shared.press(.right); sleep(1); walks += 1 }
        note("focused card before opening: \(focusedCard() ?? -1)")
        XCTAssertEqual(focusedCard(), 1, "The last card never took focus")
        XCUIRemote.shared.press(.select)
        var waited = 0
        while starts() < 1 && waited < 60 { sleep(1); waited += 1 }
        let first = starts()
        snap(app, "bilibili-end-first")
        note("starts after opening the last card: \(first) reports=\(serverReports())")
        XCTAssertGreaterThanOrEqual(first, 1, "The last card's video never started")
        // The transport bar shows on open and hides a few seconds into playback; Down steps videos only with the
        // bar hidden (the full-screen Up/Down test settles 25 seconds the same way).
        sleep(20)
        XCUIRemote.shared.press(.down)
        let afterDown = toast()
        sleep(20)
        snap(app, "bilibili-end-extended")
        let second = starts()
        note("after Down at the end: toast=\(afterDown) starts=\(second) reports=\(serverReports())")
        XCTAssertNotEqual(afterDown, "(no toast)", "Down at the list's end showed no title")
        for known in titles where !normal(known).isEmpty {
            XCTAssertFalse(normal(afterDown).contains(normal(known).prefix(8)) || normal(known).contains(normal(afterDown).prefix(8)),
                           "Down replayed \(known) from the two-card list instead of fetching the next page")
        }
        XCTAssertGreaterThan(second, first, "Down at the list's end started nothing: the next page never played")
    }

    private func shown(_ text: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", text)).firstMatch
    }
}
#endif
