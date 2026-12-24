#if os(iOS)
import UIKit
import ObjectiveC
import TVCore

/// Status-bar hiding for full-screen playback, answered by every view
/// controller in the app from one latch (`Store.statusBarHidden`).
///
/// Why this shape (R37, after R32–R36 all left the time and silent-mode bell
/// over full-screen video on device):
/// - The original XiPlayer has no status-bar code at all; it relied on iOS
///   hiding the bar by itself in a vertically compact (landscape iPhone)
///   environment, which is `UIViewController.prefersStatusBarHidden`'s
///   default. Any explicit `false` answer from whoever UIKit asks defeats
///   that, so the only reliable fix is that *whoever UIKit asks* answers
///   from the latch.
/// - R32/R33 SwiftUI preferences were swallowed by TabView/NavigationStack
///   containers. R34's deprecated `UIApplication.setStatusBarHidden` is a
///   no-op and turning VC-based appearance off killed the compact auto-hide.
/// - R35/R36 wrapped the window root in a container VC. That answer only
///   counts while the container is still the root — SwiftUI can restore its
///   own hosting controller as root — and R36 additionally set
///   `modalPresentationCapturesStatusBarAppearance = true` on the presenter
///   chain: for a fullScreenCover the presenter is the main hosting
///   controller (RootView, no preference, answers false), so the cover
///   inherited false and its own `.statusBarHidden(true)` was never
///   consulted, with the watchdog re-setting captures=true every tick.
///   R36's watchdog also only started from `RootView.onChange` of a computed
///   property, a trigger chain that can silently never fire.
///
/// R37 removes both failure modes instead of adding another patch:
/// - No root wrapping, nothing for SwiftUI to unwrap.
/// - Captures forced false, so a presented cover answers for itself.
/// - `prefersStatusBarHidden` / `childForStatusBarHidden` /
///   `preferredStatusBarStyle` implementations are installed on
///   `UIViewController` and on every concrete class actually encountered in
///   the window hierarchy (SwiftUI hosting controllers are generic
///   specializations that override the base answer; replacing the method on
///   each concrete class is what makes the latch the answer everywhere).
/// - An always-on watchdog started at install (not by an onChange trigger)
///   walks root + children + presented chain while the latch is on,
///   installs the answer on any new class, forces captures false, and
///   re-asks the query. It stops re-asking when the latch is off.
extension UIViewController {
    @objc func xim_prefersStatusBarHidden() -> Bool {
        MainActor.assumeIsolated { Store.shared.statusBarHidden }
            || traitCollection.verticalSizeClass == .compact
            // A landscape phone is compact-height by definition; if the trait
            // arrives stale (regular) after a rotation, bounds still tell.
            // iPad landscape is regular/regular and keeps its bar on lists.
            || (UIDevice.current.userInterfaceIdiom == .phone
                && (viewIfLoaded?.bounds.width ?? 0) > (viewIfLoaded?.bounds.height ?? 0))
    }

    @objc func xim_childForStatusBarHidden() -> UIViewController? { nil }

    @objc func xim_preferredStatusBarStyle() -> UIStatusBarStyle {
        StatusBarContainer.style
    }
}

@MainActor
enum StatusBarContainer {
    /// Follows the app theme, set from `RootView`.
    static var style: UIStatusBarStyle = .default

    private static var installed = false
    private static var watchdog: Timer?
    /// R38 proof instead of an eighth guess. The R37 screenshot is iPhone
    /// landscape (2.175:1), where compact height hides the bar by default,
    /// yet the time and bell showed: some link in latch -> walk -> answer
    /// -> re-query is broken on device and no version so far could see
    /// which. R38 adds (a) a settings-gated HUD in its own window above
    /// the status bar naming every link in one screenshot, and (b) a
    /// physical shield strip in a window above `UIWindow.Level.statusBar`
    /// while the latch is on in landscape, occluding the glyphs even if
    /// every preference answer is ignored.
    static let hudDefaultsKey = "statusBarDebugHUD"
    private static var watchdogTicks = 0
    private static var installFailures = 0
    private static var installedClasses = Set<ObjectIdentifier>()
    private static var lastLoggedLatch: Bool?
    private static var shieldWindow: UIWindow?
    private static var hudWindow: UIWindow?
    private static var hudLabel: UILabel?

    /// Installs the latch answer and starts the watchdog. Idempotent and
    /// window-independent: the base-class answer and the timer need no
    /// window, so launch-time retries cannot miss their moment.
    static func install() {
        if !installed {
            installed = true
            installAnswer(on: UIViewController.self)
            startWatchdog()
        }
        reassert()
    }

    /// Theme/owner changes from RootView: re-ask immediately instead of
    /// waiting for the next watchdog tick.
    static func refresh(style: UIStatusBarStyle) {
        Self.style = style
        install()
    }

    // MARK: - Answer installation

    private static let answerSelectors: [(Selector, Selector)] = [
        (#selector(getter: UIViewController.prefersStatusBarHidden),
         #selector(UIViewController.xim_prefersStatusBarHidden)),
        (#selector(getter: UIViewController.childForStatusBarHidden),
         #selector(UIViewController.xim_childForStatusBarHidden)),
        (#selector(getter: UIViewController.preferredStatusBarStyle),
         #selector(UIViewController.xim_preferredStatusBarStyle)),
    ]

    /// Replaces the status-bar answers on one concrete class with the latch
    /// implementations. `class_replaceMethod` adds the override to this
    /// class when it only inherits one, so generic SwiftUI hosting
    /// specializations each get the answer without touching their superclass.
    private static func installAnswer(on cls: AnyClass) {
        installedClasses.insert(ObjectIdentifier(cls))
        for (selector, ours) in answerSelectors {
            guard let ourMethod = class_getInstanceMethod(UIViewController.self, ours) else { continue }
            let ourIMP = method_getImplementation(ourMethod)
            if let existing = class_getInstanceMethod(cls, selector),
               method_getImplementation(existing) == ourIMP {
                continue
            }
            let encoding = class_getInstanceMethod(cls, selector)
                .flatMap { method_getTypeEncoding($0) }
            class_replaceMethod(cls, selector, ourIMP, encoding)
            // R38: verify the replacement actually took; a silent failure
            // here is exactly the kind of link seven versions guessed at.
            if let after = class_getInstanceMethod(cls, selector),
               method_getImplementation(after) != ourIMP {
                installFailures += 1
            }
        }
    }

    // MARK: - Re-assertion

    /// Walks every controller UIKit might ask — root, children recursively,
    /// and the presented chain — installs the latch answer on each concrete
    /// class, forces captures false (a presenter must never answer for a
    /// cover: that was R36's hole), and re-asks the query.
    /// Every app window except our own shield/HUD. R37 walked only the key
    /// (or first) window; a cover presented from another window's hierarchy
    /// would never get the answer installed on its concrete class.
    private static var allWindows: [UIWindow] {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .filter { $0 !== shieldWindow && $0 !== hudWindow }
    }

    private static func reassert() {
        var seen = Set<ObjectIdentifier>()
        var stack: [UIViewController] = allWindows.compactMap(\.rootViewController)
        while let controller = stack.popLast() {
            guard seen.insert(ObjectIdentifier(controller)).inserted else { continue }
            installAnswer(on: type(of: controller))
            controller.modalPresentationCapturesStatusBarAppearance = false
            controller.setNeedsStatusBarAppearanceUpdate()
            stack.append(contentsOf: controller.children)
            if let presented = controller.presentedViewController {
                stack.append(presented)
            }
        }
    }

    /// Always running from install; only re-asks while full-screen playback
    /// wants the bar hidden, so a new cover/sheet class or a stale query is
    /// repaired within a tick and list pages pay one Bool check per tick.
    private static func startWatchdog() {
        guard watchdog == nil else { return }
        let timer = Timer(timeInterval: 0.5, repeats: true) { _ in
            MainActor.assumeIsolated {
                watchdogTicks += 1
                if Store.shared.statusBarHidden { reassert() }
                updateShieldAndHUD()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        watchdog = timer
    }

    // MARK: - R38 shield + diagnostic HUD

    private static var mainWindow: UIWindow? {
        allWindows.first { $0.isKeyWindow } ?? allWindows.first
    }

    /// Drives the shield strip and the HUD from the latch every watchdog
    /// tick, so neither depends on a SwiftUI change notification firing.
    private static func updateShieldAndHUD() {
        guard let scene = mainWindow?.windowScene else { return }
        let bounds = mainWindow?.bounds ?? scene.screen.bounds
        let isLandscape = bounds.width > bounds.height
        let latch = Store.shared.statusBarHidden

        // Shield: an opaque black strip over the glyph zone in a window
        // above the status bar. Landscape only: there the strip merges
        // with the letterbox/Dynamic Island; in portrait it would cover
        // picture, so portrait keeps relying on the latch answer.
        if latch && isLandscape {
            let shield = shieldWindow ?? makeOverlayWindow(scene: scene, level: .statusBar + 1)
            shieldWindow = shield
            shield.frame = CGRect(x: 0, y: 0, width: bounds.width, height: 30)
            shield.rootViewController?.view.backgroundColor = .black
            shield.isHidden = false
        } else {
            shieldWindow?.isHidden = true
        }

        // HUD: default off, enabled in Settings › Player Settings. Its own
        // window above the shield so one screenshot shows it over video.
        if UserDefaults.standard.bool(forKey: hudDefaultsKey) {
            let hud = hudWindow ?? makeOverlayWindow(scene: scene, level: .statusBar + 2)
            hudWindow = hud
            hud.frame = bounds
            hud.isHidden = false
            hudLabel?.text = debugText(bounds: bounds, isLandscape: isLandscape)
            hudLabel?.sizeToFit()
            if let label = hudLabel {
                label.frame.origin = CGPoint(x: 8, y: bounds.height - label.frame.height - 8)
            }
        } else {
            hudWindow?.isHidden = true
        }

        // Evidence in the diagnostics export too (the R37 export had zero
        // status-bar lines): on every latch change, and every ~10 s while
        // latched, record the same snapshot the HUD shows.
        if latch != lastLoggedLatch || (latch && watchdogTicks % 20 == 0) {
            lastLoggedLatch = latch
            let snapshot = debugText(bounds: bounds, isLandscape: isLandscape)
                .replacingOccurrences(of: "\n", with: " | ")
            Diagnostics.shared.record(.info, "statusbar", snapshot)
        }
    }

    private static func makeOverlayWindow(scene: UIWindowScene, level: UIWindow.Level) -> UIWindow {
        let window = UIWindow(windowScene: scene)
        window.windowLevel = level
        window.isUserInteractionEnabled = false
        window.backgroundColor = .clear
        let root = UIViewController()
        root.view.backgroundColor = .clear
        root.view.isUserInteractionEnabled = false
        window.rootViewController = root
        if level > .statusBar + 1 {
            let label = UILabel()
            label.numberOfLines = 0
            label.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
            label.textColor = .green
            label.backgroundColor = UIColor.black.withAlphaComponent(0.65)
            label.isUserInteractionEnabled = false
            root.view.addSubview(label)
            hudLabel = label
        }
        return window
    }

    /// One screenshot names the broken link: latch inputs, who UIKit would
    /// ask (top of the presented chain) and what it answers, captures,
    /// size class, bounds, idiom, watchdog/install counters, shield state.
    private static func debugText(bounds: CGRect, isLandscape: Bool) -> String {
        let store = Store.shared
        var top = mainWindow?.rootViewController
        while let presented = top?.presentedViewController { top = presented }
        let topName = top.map { String(describing: type(of: $0)) } ?? "nil"
        let childName = top?.childForStatusBarHidden.map { String(describing: type(of: $0)) } ?? "nil"
        let idiom = UIDevice.current.userInterfaceIdiom == .phone ? "phone" : "pad/other"
        return """
        SB-HUD latch=\(store.statusBarHidden) owners=\(store.statusBarOwnerCount) watchFS=\(store.watchFullScreen) playing=\(store.playing != nil)
        top=\(topName) prefers=\(top?.prefersStatusBarHidden ?? false) child=\(childName) captures=\(top?.modalPresentationCapturesStatusBarAppearance ?? false)
        vSize=\(String(describing: top?.traitCollection.verticalSizeClass)) bounds=\(Int(bounds.width))x\(Int(bounds.height)) land=\(isLandscape) idiom=\(idiom)
        ticks=\(watchdogTicks) classes=\(installedClasses.count) installFail=\(installFailures) shield=\(!(shieldWindow?.isHidden ?? true))
        """
    }

    private static var keyWindow: UIWindow? {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first { $0.isKeyWindow }
            ?? UIApplication.shared.connectedScenes
                .compactMap { $0 as? UIWindowScene }
                .flatMap(\.windows)
                .first
    }
}
#endif
