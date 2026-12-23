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
final class StatusBarContainerViewController: UIViewController {
    /// Follows the app theme, set from `RootView` (what the SwiftUI preference used
    /// to pick per page before R34).
    static var style: UIStatusBarStyle = .default

    private let content: UIViewController

    init(content: UIViewController) {
        self.content = content
        super.init(nibName: nil, bundle: nil)
        modalPresentationCapturesStatusBarAppearance = true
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
        install()
        var controller = keyWindow?.rootViewController
        while let current = controller {
            current.setNeedsStatusBarAppearanceUpdate()
            controller = current.presentedViewController
        }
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
