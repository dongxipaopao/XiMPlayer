#if os(iOS)
import UIKit
import ObjectiveC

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
        }
    }

    // MARK: - Re-assertion

    /// Walks every controller UIKit might ask — root, children recursively,
    /// and the presented chain — installs the latch answer on each concrete
    /// class, forces captures false (a presenter must never answer for a
    /// cover: that was R36's hole), and re-asks the query.
    private static func reassert() {
        var seen = Set<ObjectIdentifier>()
        var stack: [UIViewController] = keyWindow?.rootViewController.map { [$0] } ?? []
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
                guard Store.shared.statusBarHidden else { return }
                reassert()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        watchdog = timer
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
