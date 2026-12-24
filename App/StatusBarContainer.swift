#if os(iOS)
import UIKit

/// The window's root, wrapped once at launch so the status bar answers to the app.
///
/// Why this exists (R35, after R32–R34 all left the time and silent-mode bell over
/// full-screen video on device):
/// - The original XiPlayer has no status-bar code at all; it relied on iOS hiding the
///   bar by itself in a vertically compact (landscape iPhone) environment, which is
///   `UIViewController.prefersStatusBarHidden`'s default.
/// - R32/R33 put SwiftUI's `statusBarHidden` on the player, the watch page and the
///   scene root. The preference only reaches the hosting view controller of the view
///   carrying it; the watch page sits inside TabView/NavigationStack containers whose
///   selected/top view controller answers instead, so it was never consulted.
/// - R34 turned `UIViewControllerBasedStatusBarAppearance` off and drove the
///   deprecated `UIApplication.setStatusBarHidden`. That also switched off the
///   compact-landscape auto-hide, and the deprecated setter is a no-op on current
///   iOS (its companion getters already return stale values), so the bar stayed.
///
/// R35 goes back to view-controller-based appearance and answers at the one place
/// every in-window path shares: the window root. This container wraps SwiftUI's
/// hosting controller, defers to nobody (`childForStatusBarHidden/Style` are nil),
/// and reports hidden while a full-screen player owns it (`Store.statusBarHidden`)
/// or the height is compact, exactly the system's own landscape rule. A presented
/// full-screen cover is a separate view controller, so `PlaybackView` also carries
/// SwiftUI's `statusBarHidden` for its own hosting controller; the two agree.
///
/// R36: on device R35's bar "occasionally disappears, then stays" over landscape
/// full-screen video. Hidden depended on two things that can silently lapse
/// mid-video and never re-assert: the owner registration (a sheet over the
/// player fires the player's `onDisappear`) and this container still being the
/// window root (SwiftUI can restore its own hosting controller as root; R35
/// only reinstalled when the owner Bool changed, which it never does during
/// one full-screen session, so once unwrapped the TabView/NavigationStack
/// answered `false` for the rest of the video). R36 makes hidden an invariant
/// instead: `Store.statusBarHidden` is latched by playback state itself, a
/// watchdog re-asserts the container and the query while hidden, the presenter
/// captures status-bar appearance so a cover inherits this answer, and a
/// landscape phone hides by bounds even if traits arrive stale.
final class StatusBarContainerViewController: UIViewController {
    /// Follows the app theme, set from `RootView` (what the SwiftUI preference used
    /// to pick per page before R34).
    static var style: UIStatusBarStyle = .default

    private let content: UIViewController

    init(content: UIViewController) {
        self.content = content
        super.init(nibName: nil, bundle: nil)
        modalPresentationCapturesStatusBarAppearance = true
        // Covers are presented from the hosting controller inside, not from
        // this container: it must capture too, or the cover's own hosting
        // controller answers and SwiftUI's preference is the only defence.
        content.modalPresentationCapturesStatusBarAppearance = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        addChild(content)
        content.view.frame = view.bounds
        content.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(content.view)
        content.didMove(toParent: self)
    }

    override var prefersStatusBarHidden: Bool {
        MainActor.assumeIsolated { Store.shared.statusBarHidden }
            || traitCollection.verticalSizeClass == .compact
            // A landscape phone is compact-height by definition; if the trait
            // arrives stale (regular) after a rotation, bounds still tell.
            // iPad landscape is regular/regular and keeps its bar on lists.
            || (UIDevice.current.userInterfaceIdiom == .phone
                && view.bounds.width > view.bounds.height)
    }

    // Rotation and size-class changes re-ask with fresh traits/bounds instead
    // of leaving the pre-rotation answer standing.
    override func viewWillTransition(to size: CGSize,
                                     with coordinator: UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        coordinator.animate(alongsideTransition: nil) { [weak self] _ in
            self?.setNeedsStatusBarAppearanceUpdate()
        }
        setNeedsStatusBarAppearanceUpdate()
    }

    override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
        super.traitCollectionDidChange(previousTraitCollection)
        if traitCollection.verticalSizeClass != previousTraitCollection?.verticalSizeClass {
            setNeedsStatusBarAppearanceUpdate()
        }
    }

    override var preferredStatusBarStyle: UIStatusBarStyle { Self.style }
    override var preferredStatusBarUpdateAnimation: UIStatusBarAnimation { .fade }
    override var childForStatusBarHidden: UIViewController? { nil }
    override var childForStatusBarStyle: UIViewController? { nil }

    // Rotation stays the content's (and the app delegate's mask, PlayerOrientation).
    override var supportedInterfaceOrientations: UIInterfaceOrientationMask {
        content.supportedInterfaceOrientations
    }
    override var preferredInterfaceOrientationForPresentation: UIInterfaceOrientation {
        content.preferredInterfaceOrientationForPresentation
    }
    override var shouldAutorotate: Bool { content.shouldAutorotate }
}

@MainActor
enum StatusBarContainer {
    /// Wraps the key window's root in the container, once. Safe to call repeatedly:
    /// at launch (the window may not exist yet), from RootView, and on becoming
    /// active. Returns whether the container is in place.
    @discardableResult
    static func install() -> Bool {
        guard let window = keyWindow, let root = window.rootViewController else { return false }
        if root is StatusBarContainerViewController { return true }
        window.rootViewController = StatusBarContainerViewController(content: root)
        return true
    }

    /// Asks the root and everything presented over it to re-answer the status-bar
    /// query, after the store's owners or the theme changed.
    static func refresh(style: UIStatusBarStyle) {
        StatusBarContainerViewController.style = style
        reassert()
        if Store.shared.statusBarHidden { startWatchdog() } else { stopWatchdog() }
    }

    /// One re-assertion: container back on the root if SwiftUI unwrapped it,
    /// then every controller in the presented chain re-answers. Re-wrapping
    /// while something is presented can tear the presentation down, so while a
    /// cover or sheet is up only the query is re-asked (the cover inherits the
    /// presenter's captured answer and carries its own preference); the
    /// watchdog re-wraps on a later tick once nothing is presented.
    private static func reassert() {
        if let window = keyWindow, let root = window.rootViewController,
           !(root is StatusBarContainerViewController),
           root.presentedViewController == nil {
            install()
        }
        var controller = keyWindow?.rootViewController
        while let current = controller {
            current.modalPresentationCapturesStatusBarAppearance = true
            current.setNeedsStatusBarAppearanceUpdate()
            controller = current.presentedViewController
        }
    }

    // While full-screen playback wants the bar hidden, keep re-asserting it:
    // whatever lapses mid-video (container unwrapped, stale query after a
    // sheet, rotation, channel switch, scene-phase change) is repaired within
    // a tick instead of staying for the rest of the video. Stops by itself
    // when playback no longer wants it hidden.
    private static var watchdog: Timer?
    private static func startWatchdog() {
        guard watchdog == nil else { return }
        let timer = Timer(timeInterval: 0.5, repeats: true) { _ in
            MainActor.assumeIsolated {
                guard Store.shared.statusBarHidden else { stopWatchdog(); return }
                reassert()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        watchdog = timer
    }
    private static func stopWatchdog() {
        watchdog?.invalidate()
        watchdog = nil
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
