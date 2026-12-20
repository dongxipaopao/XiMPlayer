import SwiftUI
import TVCore
#if os(macOS)
import WebKit

struct CloudDriveView: View {
    @Environment(Store.self) private var store
    @State private var accounts = CloudDriveAccounts()
    @State private var login: CloudProvider?
    /// Baidu and Aliyun sign in with a code to scan, as on Apple TV.
    @State private var scan: CloudProvider?
    /// Xunlei signs in with a code texted to the phone.
    @State private var texting = false
    @State private var tvService: DriveTVService?
    @State private var notice: String?
    @State private var error: String?
    @State private var saving = false
    @State private var showsManual = false
    var body: some View {
        SettingsPage(title: L10n.text("Cloud Drive Accounts"), symbol: "externaldrive") {
            SettingsGroup(footer: store.extrasUnlocked ? L10n.text("Sign in to Quark and UC on their official page, and to Baidu and Aliyun by scanning a code with their phone app. Yingxia stores the login on this Mac and supplies it to the plugins you run.")
                            : L10n.text("Sign in to Quark and UC on their official page. Yingxia stores the login on this Mac.")) {
                ForEach(CloudProvider.shown(store)) { provider in
                    CloudProviderRow(provider: provider, signedIn: provider.isSignedIn(accounts),
                                     signIn: {
                                         if provider == .xunlei { texting = true } else if provider.signsInOnWeb { login = provider } else { scan = provider }
                                     },
                                     signOut: {
                                         provider.clear(&accounts)
                                         EmbeddedJarHost.forgetPluginSignIns(provider.pluginFiles)
                                         save()
                                     },
                                     tvSignIn: { tvService = provider == .uc ? .uc : .quark })
                }
            }
            DriveThreadsGroup()
            TransferCleanupGroup()
            if store.extrasUnlocked {
            SettingsGroup(title: L10n.text("Advanced"),
                          footer: L10n.text("You can also paste existing credentials. They are stored locally and supplied to the subscription plugins you run. Saving restarts plugin sessions.")) {
                DisclosureGroup(isExpanded: $showsManual) {
                    SecureField(L10n.text("Quark Cookie"), text: $accounts.quarkCookie)
                    SecureField(L10n.text("Quark Mobile Ticket (optional)"), text: Binding(get: { accounts.quarkServiceTicket ?? "" }, set: { accounts.quarkServiceTicket = $0.isEmpty ? nil : $0 }))
                    SecureField(L10n.text("UC Cookie"), text: $accounts.ucCookie)
                    SecureField(L10n.text("UC Token (optional)"), text: $accounts.ucToken)
                    SecureField(L10n.text("Aliyun Refresh Token"), text: $accounts.token)
                    SecureField(L10n.text("Baidu Cookie (BDUSS, STOKEN)"), text: Binding(get: { accounts.baiduCookie ?? "" }, set: { accounts.baiduCookie = $0.isEmpty ? nil : $0 }))
                    SecureField(L10n.text("115 Cookie (UID, CID, SEID)"), text: Binding(get: { accounts.pan115Cookie ?? "" }, set: { accounts.pan115Cookie = $0.isEmpty ? nil : $0 }))
                    HStack { Spacer(); Button(L10n.text("Save Accounts")) { save() }.settingsButton(prominent: true).disabled(saving) }
                } label: {
                    Text(L10n.text("Paste Credentials Manually"))
                }
            }
            }
            if let notice { Label(notice, systemImage: "checkmark.circle.fill").font(.callout).foregroundStyle(.green) }
            if let error { Label(error, systemImage: "exclamationmark.triangle.fill").font(.callout).foregroundStyle(Brand.rose) }
        }
        .task { do { accounts = try CloudDriveAccounts.load() } catch { self.error = error.localizedDescription } }
        .sheet(item: $login) { provider in
            CloudLoginView(provider: provider) { cookie, ticket in
                try await provider.saveLogin(cookie, ticket: ticket)
                accounts = (try? CloudDriveAccounts.load()) ?? accounts
                notice = L10n.text("Accounts saved. Retry the video source.")
                error = nil
            }
        }
        .sheet(item: $scan) { provider in
            CloudQRLoginView(drive: provider.qrDrive) {
                accounts = (try? CloudDriveAccounts.load()) ?? accounts
                save()
            }
        }
        .sheet(isPresented: $texting) {
            XunleiSignInView {
                accounts = (try? CloudDriveAccounts.load()) ?? accounts
                notice = L10n.text("Accounts saved. Retry the video source.")
                error = nil
            }
        }
        .sheet(item: $tvService) { service in
            UcTvTokenView(service: service) {
                accounts = (try? CloudDriveAccounts.load()) ?? accounts
                notice = L10n.text("TV sign-in saved. Original-quality playback is on.")
                error = nil
            }
        }
    }
    private func save() {
        saving = true; notice = nil; error = nil
        Task {
            defer { saving = false }
            do {
                try accounts.save()
                await LocalJarHost.shared.reloadCloudAccounts()
                await EmbeddedJarHost.shared.reloadCloudAccounts()
                notice = L10n.text("Accounts saved. Retry the video source.")
            } catch { self.error = error.localizedDescription }
        }
    }
}

struct CloudLoginView: View {
    let provider: CloudProvider
    /// Cookie text, and Quark's approved sign-in ticket when the page opened one.
    let save: (String, String?) async throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var webView: PageFittingWebView = {
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        return PageFittingWebView(frame: .zero, configuration: configuration)
    }()
    @State private var error: String?
    @State private var loading = true
    @State private var saving = false
    /// Quark's approved sign-in ticket. FTY's player needs the mobile ticket derived from it.
    @State private var ticket: String?
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: provider.symbol)
                    .font(.system(size: 13, weight: .semibold)).foregroundStyle(.white)
                    .frame(width: 28, height: 28)
                    .background(provider.tint.gradient, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                VStack(alignment: .leading, spacing: 1) {
                    Text(L10n.text(provider == .quark ? "Sign In to Quark" : "Sign In to UC")).font(.headline)
                    Text(provider.url.host ?? "").font(.caption).foregroundStyle(.secondary)
                }
                if loading {
                    ProgressView().appControlSize(.small).padding(.leading, 4)
                    ElapsedTime().font(.caption)
                }
                Spacer()
                Button { error = nil; loading = true; ticket = nil; webView.load(URLRequest(url: provider.url)) } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .settingsButton().help(L10n.text("Retry")).accessibilityLabel(L10n.text("Retry"))
                Button(L10n.text("Cancel")) { dismiss() }.settingsButton().keyboardShortcut(.cancelAction)
                Button(L10n.text("Save Login")) { Task { await commit() } }
                .settingsButton(prominent: true).keyboardShortcut(.defaultAction).disabled(saving)
            }
            .padding(.horizontal, 16).padding(.vertical, 12)
            if let error {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .font(.callout).foregroundStyle(Brand.amber)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16).padding(.bottom, 10)
            }
            Divider()
            CloudLoginBrowser(webView: webView, provider: provider, error: $error, loading: $loading, ticket: $ticket)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        // The drive's page is a desktop site: the sheet opens at 900 × 680 and can be made bigger (#498).
        .frame(minWidth: 640, idealWidth: 900, maxWidth: .infinity, minHeight: 480, idealHeight: 680, maxHeight: .infinity)
        .background { ResizableSheet(size: CGSize(width: 900, height: 680)) }
    }

    /// Saves once the page has a drive cookie. Quark also waits briefly for the sign-in ticket the page
    /// sends in the background. Without it the cookie still saves; only FTY asks to sign in again.
    private func commit() async {
        saving = true
        defer { saving = false }
        let cookies = await webView.configuration.websiteDataStore.httpCookieStore.allCookies()
        let now = Date()
        let selected = cookies.filter { cookie in
            let domain = cookie.domain.hasPrefix(".") ? String(cookie.domain.dropFirst()) : cookie.domain
            return (domain == provider.domain || domain.hasSuffix("." + provider.domain)) && (cookie.expiresDate == nil || cookie.expiresDate! > now)
        }
        guard selected.contains(where: { $0.name == "__pus" && !$0.value.isEmpty }) else {
            error = L10n.text("Finish signing in before saving the login.")
            return
        }
        var found = ticket
        if provider == .quark, found == nil {
            for _ in 0..<4 {
                try? await Task.sleep(for: .seconds(1))
                if let ticket { found = ticket; break }
            }
        }
        var fields: [String: String] = [:]
        for cookie in selected where !cookie.value.isEmpty { fields[cookie.name] = cookie.value }
        let cookie = fields.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: "; ")
        do {
            try await save(cookie, found)
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}
/// Lets the person resize the sheet it is in. SwiftUI's sheets on the Mac keep the size they open at, even when the content
/// could grow; this opens the window at `size` and gives it a resize edge. (SwiftUI keeps the window's minimum at zero, so
/// the content's own minimum frame is what stops it shrinking.)
private struct ResizableSheet: NSViewRepresentable {
    let size: CGSize
    func makeNSView(context: Context) -> NSView { WindowFinder(size: size) }
    func updateNSView(_ view: NSView, context: Context) {}
    private final class WindowFinder: NSView {
        let size: CGSize
        private var done = false
        init(size: CGSize) { self.size = size; super.init(frame: .zero) }
        required init?(coder: NSCoder) { nil }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard window != nil, !done else { return }
            done = true
            // After SwiftUI has set the sheet up: it sets the window's style and size as it presents it.
            DispatchQueue.main.async { [weak self] in
                guard let self, let window = self.window else { return }
                window.styleMask.insert(.resizable)
                window.setContentSize(self.size)
            }
        }
    }
}

/// A web view that zooms a page out until its width fits, and back in as the view grows. UC's sign-in page is 1,260
/// points wide with the sign-in box and its code at the right, so in the 900-point sheet the code was off screen (#498).
final class PageFittingWebView: WKWebView {
    /// The page's width in CSS pixels, once it turned out wider than the view; nil fits nothing.
    var pageWidth: CGFloat? { didSet { fit() } }
    override func layout() {
        super.layout()
        fit()
    }
    /// A new page lays out at full size and is measured again.
    func reset() {
        pageWidth = nil
        if pageZoom != 1 { pageZoom = 1 }
    }
    private func fit() {
        guard let pageWidth, pageWidth > 0, bounds.width > 0 else { return }
        let zoom = max(0.5, min(1, bounds.width / pageWidth))
        if abs(pageZoom - zoom) > 0.005 { pageZoom = zoom }
    }
}

private struct CloudLoginBrowser: NSViewRepresentable {
    let webView: PageFittingWebView
    let provider: CloudProvider
    @Binding var error: String?
    @Binding var loading: Bool
    @Binding var ticket: String?
    func makeCoordinator() -> Coordinator { Coordinator(provider: provider, error: $error, loading: $loading, ticket: $ticket) }
    func makeNSView(context: Context) -> WKWebView {
        webView.customUserAgent = provider.webSignIn.userAgent
        if provider == .quark {
            let content = webView.configuration.userContentController
            content.add(context.coordinator, name: Self.ticketMessage)
            content.addUserScript(WKUserScript(source: Self.catchTicket, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        }
        let content = webView.configuration.userContentController
        content.removeScriptMessageHandler(forName: Self.widthMessage)
        content.add(context.coordinator, name: Self.widthMessage)
        content.addUserScript(WKUserScript(source: Self.measureWidth, injectionTime: .atDocumentEnd, forMainFrameOnly: true))
        webView.navigationDelegate = context.coordinator
        webView.load(URLRequest(url: provider.url))
        return webView
    }
    func updateNSView(_ view: WKWebView, context: Context) {}

    static let ticketMessage = "signInTicket"
    static let widthMessage = "pageWidth"

    /// Reports how wide the page is and how wide its window is, in CSS pixels, once it has loaded and drawn.
    static let measureWidth = """
    (function () {
      var tries = 0;
      var timer = setInterval(function () {
        if (document.readyState !== 'complete' && ++tries < 80) return;
        clearInterval(timer);
        setTimeout(function () {
          window.webkit.messageHandlers.\(widthMessage).postMessage({ page: document.documentElement.scrollWidth, view: window.innerWidth });
        }, 600);
      }, 250);
    })();
    """

    /// Reports Quark's sign-in ticket from the sign-in frame, or from the page's request to /account/info?st=.
    static let catchTicket = """
    (function () {
      function report(st) { if (st) window.webkit.messageHandlers.\(ticketMessage).postMessage(String(st)); }
      function check(address) {
        try { var url = new URL(String(address), location.href); if (/\\/account\\/info$/.test(url.pathname)) report(url.searchParams.get('st')); } catch (e) {}
      }
      var open = XMLHttpRequest.prototype.open;
      XMLHttpRequest.prototype.open = function (method, address) { check(address); return open.apply(this, arguments); };
      if (window.fetch) {
        var fetch = window.fetch;
        window.fetch = function (input) { check(typeof input === 'string' ? input : input && input.url); return fetch.apply(this, arguments); };
      }
      window.addEventListener('message', function (event) {
        if (event.data && typeof event.data === 'object' && typeof event.data.st === 'string') report(event.data.st);
      });
    })();
    """

    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        let provider: CloudProvider
        @Binding var error: String?
        @Binding var loading: Bool
        @Binding var ticket: String?
        init(provider: CloudProvider, error: Binding<String?>, loading: Binding<Bool>, ticket: Binding<String?>) {
            self.provider = provider; _error = error; _loading = loading; _ticket = ticket
        }
        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            if let url = navigationAction.request.url, let found = WebSignIn.quark.serviceTicket(in: url) { ticket = found }
            decisionHandler(.allow)
        }
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            if message.name == CloudLoginBrowser.widthMessage {
                // Wider than its window: zoom out to the page's width (a page that fits stays as it is).
                guard let body = message.body as? [String: Any], let web = message.webView as? PageFittingWebView,
                      let page = (body["page"] as? NSNumber)?.doubleValue, let view = (body["view"] as? NSNumber)?.doubleValue,
                      page > view + 1 else { return }
                web.pageWidth = max(web.pageWidth ?? 0, page)
                return
            }
            guard message.name == CloudLoginBrowser.ticketMessage, let found = message.body as? String, !found.isEmpty, found != ticket else { return }
            ticket = found
            Diagnostics.shared.record(.info, "cloud.signin", "\(provider.rawValue) page passed its sign-in ticket")
        }
        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) { loading = true }
        func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) { (webView as? PageFittingWebView)?.reset() }
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { loading = false }
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError failure: Error) { loading = false; error = failure.localizedDescription }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError failure: Error) { loading = false; error = failure.localizedDescription }
        func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse, decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
            if let response = navigationResponse.response as? HTTPURLResponse, response.statusCode >= 400 {
                loading = false
                error = L10n.text("The source %@ returned HTTP %lld.", response.url?.host ?? "", response.statusCode)
            }
            decisionHandler(.allow)
        }
    }
}
#else
/// Cloud drive sign-ins on iPhone, iPad and Apple TV. Apple TV has no browser: it shows a code to
/// scan with the drive's phone app. iPhone and iPad can't scan their own screen, so they open the
/// drive's own sign-in page, with the code for another phone as the alternative. Plugins read the
/// saved sign-in on their next request.
struct CloudDriveView: View {
    @Environment(Store.self) private var store
    @State private var accounts = CloudDriveAccounts()
    @State private var login: CloudProvider?
    @State private var error: String?
    @State private var tvService: DriveTVService?
    var body: some View {
        SettingsPage(title: L10n.text("Cloud Drive Accounts"), symbol: "externaldrive") {
            SettingsGroup(footer: footer) {
                ForEach(CloudProvider.shown(store)) { provider in
                    CloudProviderRow(provider: provider, signedIn: provider.isSignedIn(accounts),
                                     signIn: { login = provider },
                                     signOut: { signOut(provider) },
                                     tvSignIn: { tvService = provider == .uc ? .uc : .quark })
                }
            }
            DriveThreadsGroup()
            TransferCleanupGroup()
            if let error { Label(error, systemImage: "exclamationmark.triangle.fill").font(.callout).foregroundStyle(Brand.rose) }
        }
        .task { reload() }
        #if os(iOS)
        .sheet(item: $tvService) { service in UcTvTokenView(service: service) { reload() } }
        .sheet(item: $login) { provider in
            if provider == .xunlei { XunleiSignInView(signedIn: reload) }
            else if [.pan115, .tianyi, .pan123, .guangya].contains(provider) {
                // 115, Tianyi Cloud, 123pan and Guangya have no sign-in page here, only the code to scan with their app on another phone.
                NavigationStack {
                    CloudQRLoginView(drive: provider.qrDrive) { reload() }
                        .navigationTitle(L10n.text("Sign In to %@", provider.name))
                        .navigationBarTitleDisplayMode(.inline)
                        .toolbar { ToolbarItem(placement: .cancellationAction) { Button(L10n.text("Cancel")) { login = nil } } }
                }
            } else {
                WebSignInView(service: provider.webSignIn, signedIn: reload) {
                    CloudQRLoginView(drive: provider.qrDrive) { reload() }
                }
            }
        }
        #else
        .fullScreenCover(item: $tvService) { service in UcTvTokenView(service: service) { reload() } }
        .fullScreenCover(item: $login) { provider in
            if provider == .xunlei { XunleiSignInView(signedIn: reload) }
            else { CloudQRLoginView(drive: provider.qrDrive) { reload() } }
        }
        #endif
    }
    private var footer: String {
        #if os(iOS)
        store.extrasUnlocked ? L10n.text("Sign in on the drive's own page, or scan a code with the drive's app on another phone. Yingxia keeps the sign-in on this device and supplies it to the plugins you run.")
            : L10n.text("Sign in on the drive's own page, or scan a code with the drive's app on another phone. Yingxia keeps the sign-in on this device.")
        #else
        store.extrasUnlocked ? L10n.text("Sign in by scanning a code with the drive's phone app. Yingxia keeps the sign-in on this device and supplies it to the plugins you run.")
            : L10n.text("Sign in by scanning a code with the drive's phone app. Yingxia keeps the sign-in on this device.")
        #endif
    }
    private func reload() {
        do { accounts = try CloudDriveAccounts.load(); error = nil } catch { self.error = error.localizedDescription }
    }
    private func signOut(_ provider: CloudProvider) {
        var updated = accounts
        provider.clear(&updated)
        // The plugin keeps its own copy of a Baidu or Aliyun sign-in; it goes too.
        EmbeddedJarHost.forgetPluginSignIns(provider.pluginFiles)
        do { try updated.save(); accounts = updated; error = nil } catch { self.error = error.localizedDescription }
    }
}
#endif

/// One drive on the accounts page, the same on iPhone, iPad, Apple TV and Mac: the drive's name,
/// Browse right after it, then Clear Transfers, TV Sign-In (Quark and UC) and Log Out, with short
/// labels so they stay on one line. A phone too narrow for the whole line folds the actions onto
/// a second line instead of cutting any label short; on Apple TV the line always fits and every
/// button takes focus in order. Clear Transfers empties only the drive's `XiMPlayer转存` folder
/// (`CloudFiles.clearTransfers`); Tianyi Cloud and Guangya have no delete API here yet, so their
/// button is dimmed and says so instead of deleting anything.
private struct CloudProviderRow: View {
    let provider: CloudProvider
    let signedIn: Bool
    let signIn: () -> Void
    let signOut: () -> Void
    let tvSignIn: () -> Void
    @State private var confirmsClear = false
    @State private var clearing = false
    @State private var clearProgress: (done: Int, total: Int)?
    @State private var clearResult: String?

    var body: some View {
        Group {
            #if os(tvOS)
            HStack(spacing: 14) {
                nameBlock
                if signedIn {
                    browseButton
                    Spacer(minLength: 12)
                    clearButton
                    tvButton
                    logOutButton
                } else {
                    Spacer(minLength: 12)
                    signInButton
                }
            }
            .padding(.horizontal, 28).padding(.vertical, 12)
            .frame(maxWidth: .infinity, minHeight: 76, alignment: .leading)
            #else
            if signedIn {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) {
                        nameBlock
                        browseButton
                        Spacer(minLength: 4)
                        clearButton
                        tvButton
                        logOutButton
                    }
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) {
                            nameBlock
                            browseButton
                            Spacer(minLength: 4)
                        }
                        HStack(spacing: 8) {
                            clearButton
                            tvButton
                            logOutButton
                            Spacer(minLength: 4)
                        }
                    }
                }
            } else {
                HStack(spacing: 8) {
                    nameBlock
                    Spacer(minLength: 4)
                    signInButton
                }
            }
            #endif
        }
        .confirmationDialog(L10n.text("Clear “%@” Folder", QuarkShare.transferFolderName),
                            isPresented: $confirmsClear, titleVisibility: .visible) {
            Button(L10n.text("Delete All Files"), role: .destructive) { clearTransfers() }
            Button(L10n.text("Cancel"), role: .cancel) {}
        } message: {
            Text(L10n.text("Every file in the “%@” folder of your %@ drive will be deleted. The folder itself and everything outside it stay.",
                           QuarkShare.transferFolderName, provider.name))
        }
        .alert(L10n.text("Clear Transfers"),
               isPresented: Binding(get: { clearResult != nil }, set: { if !$0 { clearResult = nil } })) {
            Button(L10n.text("OK")) { clearResult = nil }
        } message: { Text(clearResult ?? "") }
    }

    /// Icon (not on Apple TV, as its Settings rows go without), name and the short sign-in state.
    private var nameBlock: some View {
        HStack(spacing: 10) {
            #if !os(tvOS)
            SettingsIcon(symbol: provider.symbol, tint: provider.tint)
            #endif
            VStack(alignment: .leading, spacing: 2) {
                #if os(tvOS)
                Text(provider.name).font(.system(size: 29, weight: .medium)).lineLimit(1).fixedSize(horizontal: true, vertical: false)
                Text(subtitle).font(.system(size: 23)).foregroundStyle(.secondary).lineLimit(1)
                #else
                Text(provider.name).lineLimit(1).fixedSize(horizontal: true, vertical: false)
                Text(subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                #endif
            }
        }
        .layoutPriority(1)
    }

    /// Short enough to leave the buttons their line: Quark and UC also say whether the TV
    /// sign-in original-quality playback needs is saved.
    private var subtitle: String {
        guard signedIn else {
            return provider == .uc ? L10n.text("Not signed in · Step 1: sign in to the account")
                                   : L10n.text("Not Signed In")
        }
        guard provider == .quark || provider == .uc else { return L10n.text("Signed In") }
        let tvSaved = DriveTV.isSignedIn(provider == .uc ? .uc : .quark)
        return L10n.text("Signed In") + " · " + L10n.text(tvSaved ? "TV signed in" : "TV sign-in missing")
    }

    @ViewBuilder private var browseButton: some View {
        if let drive = provider.filesDrive {
            RouteLink { CloudFolderView(drive: drive, folder: drive.root, name: drive.name) } label: {
                label(L10n.text("Browse"))
            }
            .compactSettingsButton()
            .accessibilityLabel(L10n.text("Browse Files"))
        }
    }

    private var canClear: Bool { provider.filesDrive?.canDelete == true }

    private var clearButton: some View {
        Button {
            if canClear { confirmsClear = true }
            else { clearResult = L10n.text("Deleting from %@ isn't supported here yet.", provider.name) }
        } label: {
            label(clearing ? clearProgress.map { L10n.text("Clearing %lld/%lld…", Int64($0.done), Int64($0.total)) }
                                 ?? L10n.text("Clearing…")
                           : L10n.text("Clear Transfers"))
        }
        .compactSettingsButton()
        .opacity(canClear ? 1 : 0.45)
        .disabled(clearing)
    }

    @ViewBuilder private var tvButton: some View {
        if provider == .uc || provider == .quark {
            let tv: DriveTVService = provider == .uc ? .uc : .quark
            Button { tvSignIn() } label: { label(L10n.text("TV Sign-In")) }
                .compactSettingsButton(prominent: !DriveTV.isSignedIn(tv))
                .accessibilityLabel(L10n.text(DriveTV.isSignedIn(tv)
                    ? (tv == .uc ? "Get UC TV Token Again" : "Get Quark TV Token Again")
                    : (tv == .uc ? "Get UC TV Token" : "Get Quark TV Token")))
        }
    }

    private var logOutButton: some View {
        Button { signOut() } label: { label(L10n.text("Log Out")) }
            .compactSettingsButton()
            .disabled(clearing)
            .accessibilityLabel(L10n.text("Sign Out"))
    }

    private var signInButton: some View {
        Button {
            signIn()
        } label: {
            #if os(tvOS)
            label(L10n.text(provider == .quark || provider == .uc ? "TV sign-in (scan the code)" : "Sign In"))
            #else
            label(L10n.text("Sign In"))
            #endif
        }
        .compactSettingsButton(prominent: true)
    }

    private func label(_ text: String) -> some View {
        Text(text).lineLimit(1).fixedSize(horizontal: true, vertical: false)
    }

    private func clearTransfers() {
        guard let drive = provider.filesDrive, canClear, !clearing else { return }
        clearing = true
        clearProgress = nil
        Task { @MainActor in
            defer { clearing = false; clearProgress = nil }
            do {
                let count = try await CloudFiles.clearTransfers(drive) { done, total in
                    clearProgress = (done, total)
                }
                clearResult = count == 0
                    ? L10n.text("Nothing to clear: no saved videos in the “%@” folder.", QuarkShare.transferFolderName)
                    : L10n.text("Cleared %lld items from the “%@” folder of your %@ drive.",
                                Int64(count), QuarkShare.transferFolderName, provider.name)
            } catch {
                clearResult = error.localizedDescription
            }
        }
    }
}

private extension View {
    /// The accounts row's buttons: the TV's control style there, small bordered capsules
    /// elsewhere, so name, Browse, Clear Transfers, TV Sign-In and Log Out share one line.
    @ViewBuilder func compactSettingsButton(prominent: Bool = false) -> some View {
        #if os(tvOS)
        settingsButton(prominent: prominent)
        #else
        settingsButton(prominent: prominent).controlSize(.small).font(.subheadline)
        #endif
    }
}

enum CloudProvider: String, Identifiable, CaseIterable {
    case quark, uc, pan115, tianyi, pan123, guangya, baidu, aliyun, xunlei
    var id: String { rawValue }
    var name: String {
        switch self {
        case .quark: L10n.text("Quark")
        case .uc: L10n.text("UC Drive")
        case .pan115: L10n.text("115 Cloud")
        case .tianyi: L10n.text("Tianyi Cloud")
        case .pan123: L10n.text("123pan")
        case .guangya: L10n.text("Guangya Cloud")
        case .baidu: L10n.text("Baidu Netdisk")
        case .aliyun: L10n.text("Aliyun Drive")
        case .xunlei: L10n.text("Xunlei")
        }
    }
    var symbol: String {
        switch self {
        case .quark: "icloud.fill"
        case .uc: "externaldrive.fill"
        case .pan115: "archivebox.fill"
        case .tianyi: "cloud.sun.fill"
        case .pan123: "123.rectangle.fill"
        case .guangya: "sun.max.fill"
        case .baidu: "cloud.fill"
        case .aliyun: "shippingbox.fill"
        case .xunlei: "bolt.fill"
        }
    }
    var tint: Color {
        switch self {
        case .quark: .blue
        case .uc: .orange
        case .pan115: .mint
        case .tianyi: .red
        case .pan123: .green
        case .guangya: .yellow
        case .baidu: .indigo
        case .aliyun: .purple
        case .xunlei: .cyan
        }
    }
    /// Aliyun and Xunlei only serve plugins, so an App Store build lists them once a subscription is added;
    /// Quark, UC, 115, Baidu Netdisk, Tianyi Cloud, 123pan and Guangya are browsed in Cloud Files too.
    @MainActor static func shown(_ store: Store) -> [CloudProvider] { (store.extrasUnlocked ? allCases : [.quark, .uc, .pan115, .baidu, .tianyi, .pan123, .guangya]).filter { $0 != .xunlei } } // Xunlei hidden at the viewer's request

    /// Quark and UC sign in on their web page on a Mac; Xunlei with a texted code; every other sign-in is a code to scan.
    var signsInOnWeb: Bool { self == .quark || self == .uc }
    var domain: String { self == .quark ? "quark.cn" : "uc.cn" }
    var qrDrive: CloudDriveQRLogin.Drive { CloudDriveQRLogin.Drive(rawValue: rawValue)! }
    /// The drive as Cloud Files browses it, for the account row's Browse Files button.
    var filesDrive: CloudFilesDrive? {
        switch self {
        case .quark: .quark
        case .uc: .uc
        case .pan115: .pan115
        case .tianyi: .tianyi
        case .pan123: .pan123
        case .guangya: .guangya
        case .baidu: .baidu
        case .aliyun: .aliyun
        case .xunlei: .xunlei
        }
    }
    var webSignIn: WebSignIn { WebSignIn(rawValue: rawValue)! }
    var url: URL { URL(string: self == .quark ? "https://pan.quark.cn/" : "https://drive.uc.cn/")! }
    /// Where FTY plugins keep their own copy of the sign-in.
    var pluginFiles: [String] {
        switch self {
        case .baidu: ["mybd_cookie"]
        case .aliyun: ["ali_user", "ali_oauth", "ali_info"]
        case .quark, .uc, .pan115, .tianyi, .pan123, .guangya, .xunlei: []
        }
    }
    func isSignedIn(_ accounts: CloudDriveAccounts) -> Bool {
        let value: String
        switch self {
        case .quark: value = accounts.quarkCookie
        case .uc: value = accounts.ucCookie
        case .baidu: value = accounts.baiduCookie ?? ""
        case .pan115: value = accounts.pan115Cookie ?? ""
        case .tianyi: value = accounts.tianyiToken ?? ""
        case .pan123: value = accounts.pan123Token ?? ""
        case .guangya: value = accounts.guangya?.refreshToken ?? ""
        case .aliyun: value = accounts.token
        case .xunlei: value = accounts.xunlei?.refreshToken ?? ""
        }
        return !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
    func set(_ cookie: String, in accounts: inout CloudDriveAccounts) {
        switch self {
        case .quark:
            if accounts.quarkCookie != cookie { accounts.quarkServiceTicket = nil }
            accounts.quarkCookie = cookie
        case .uc: accounts.ucCookie = cookie
        case .baidu: accounts.baiduCookie = cookie.isEmpty ? nil : cookie
        case .pan115: accounts.pan115Cookie = cookie.isEmpty ? nil : cookie
        case .tianyi: accounts.tianyiToken = cookie.isEmpty ? nil : cookie
        case .pan123: accounts.pan123Token = cookie.isEmpty ? nil : cookie
        case .aliyun: accounts.token = cookie
        // Guangya's is made only by its code, and Xunlei's only by XunleiSignInView; this only clears them.
        case .guangya: if cookie.isEmpty { accounts.guangya = nil }
        case .xunlei: if cookie.isEmpty { accounts.xunlei = nil }
        }
    }
    func clear(_ accounts: inout CloudDriveAccounts) {
        set("", in: &accounts)
        if self == .uc { accounts.ucToken = ""; accounts.ucTv = nil }
        if self == .quark { accounts.quarkTv = nil }
    }
    /// "Signed In · Quark" style summary for the Settings row.
    static func summary() -> String {
        let accounts = (try? CloudDriveAccounts.load()) ?? CloudDriveAccounts()
        let names = allCases.filter { $0 != .xunlei && $0.isSignedIn(accounts) }.map(\.name)
        return names.isEmpty ? L10n.text("Not Signed In") : L10n.text("Signed In") + " · " + names.joined(separator: ", ")
    }
}

#if os(macOS)
extension CloudProvider {
    /// Saves a login captured outside the accounts page and restarts plugin sessions.
    /// `ticket` is Quark's approved sign-in ticket. FTY's player needs the mobile ticket exchanged from it.
    func saveLogin(_ cookie: String, ticket: String? = nil) async throws {
        var accounts = (try? CloudDriveAccounts.load()) ?? CloudDriveAccounts()
        set(cookie, in: &accounts)
        if self == .quark {
            // The cookie is the login every other plugin uses, so a missing or failed ticket does not stop the save.
            if let ticket, !ticket.isEmpty {
                do { accounts.quarkServiceTicket = try await CloudDriveQRLogin.quarkMobileTicket(ticket, cookie: cookie) } catch {}
            }
            Diagnostics.shared.record(.info, "cloud.signin", "quark login saved mobileTicket=\(accounts.quarkServiceTicket != nil)")
        }
        try accounts.save()
        await LocalJarHost.shared.reloadCloudAccounts()
        await EmbeddedJarHost.shared.reloadCloudAccounts()
    }
}
#endif

/// Per-drive download threads: parallel range connections prefetching playback. Capped at 16 —
/// far more only trips a drive's risk control without going faster.
struct DriveThreadsGroup: View {
    @State private var counts: [DriveThreads: Int] = [:]
    var body: some View {
        SettingsGroup(title: L10n.text("Download Threads"),
                      footer: L10n.text("Threads each drive may use to prefetch playback in parallel. More is not always faster: past the cap a drive throttles or flags the account, so the limit is %lld.", Int64(DriveThreads.limit))) {
            ForEach(DriveThreads.allCases.filter { $0 != .xunlei }, id: \.rawValue) { drive in
                SettingsRow(symbol: "arrow.down.circle", tint: Brand.cyan, title: drive.title,
                            subtitle: L10n.text("%lld threads", Int64(counts[drive] ?? drive.count))) {
                    #if os(tvOS)
                    HStack(spacing: 12) {
                        Button("-") { set(drive, (counts[drive] ?? drive.count) - 1) }.settingsButton()
                        Button("+") { set(drive, (counts[drive] ?? drive.count) + 1) }.settingsButton()
                    }
                    #else
                    Stepper("", value: Binding(get: { counts[drive] ?? drive.count },
                                               set: { counts[drive] = $0; drive.save($0) }), in: 1...DriveThreads.limit)
                        .labelsHidden()
                    #endif
                }
            }
        }
        .onAppear { counts = Dictionary(uniqueKeysWithValues: DriveThreads.allCases.map { ($0, $0.count) }) }
    }
    private func set(_ drive: DriveThreads, _ value: Int) {
        let clamped = min(DriveThreads.limit, max(1, value))
        counts[drive] = clamped; drive.save(clamped)
    }
}

/// The transfer folders' two-day auto-clear: its switch, when it last ran, and clearing now.
struct TransferCleanupGroup: View {
    @State private var enabled = TransferCleanup.isEnabled
    @State private var last = TransferCleanup.lastCleared
    @State private var clearing = false
    @State private var result: String?

    var body: some View {
        SettingsGroup(title: L10n.text("Transfer Folder Cleanup"),
                      footer: L10n.text("Every two days the “%@” folders in your Quark and UC drives are emptied on their own, so saved copies never fill the drive. Only those folders' contents are deleted; a drive that isn't signed in, or a cleanup that fails, is skipped and retried next launch.", QuarkShare.transferFolderName)) {
            SettingsRow(symbol: "trash", tint: .red, title: L10n.text("Clear Transfer Folders Every 2 Days"),
                        subtitle: last.map { L10n.text("Last cleared %@", $0.formatted(date: .abbreviated, time: .shortened)) }
                            ?? L10n.text("Not cleared yet")) {
                Toggle("", isOn: $enabled)
                    .labelsHidden()
                    #if os(iOS)
                    .tint(.green)
                    #endif
                    .onChange(of: enabled) { _, on in TransferCleanup.isEnabled = on }
                    .accessibilityIdentifier("cloud.transferCleanup")
            }
            SettingsRow(symbol: "arrow.clockwise", tint: .orange, title: L10n.text("Clear Transfer Folders Now"),
                        subtitle: result) {
                Button(clearing ? L10n.text("Clearing…") : L10n.text("Clear Now")) { clearNow() }
                    .settingsButton()
                    .disabled(clearing)
            }
        }
        .onAppear { enabled = TransferCleanup.isEnabled; last = TransferCleanup.lastCleared }
    }

    private func clearNow() {
        clearing = true; result = nil
        Task {
            let count = await TransferCleanup.clear()
            clearing = false
            last = TransferCleanup.lastCleared
            result = count == 0
                ? L10n.text("Nothing to clear in the transfer folders.")
                : L10n.text("Cleared %lld items from the transfer folders.", Int64(count))
        }
    }
}

extension DriveTVService: Identifiable { public var id: String { rawValue } }
