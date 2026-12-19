import ImageIO
import SwiftUI
import TVCore
#if os(iOS)
import Photos
#endif

/// A drive's TV sign-in (`DriveTV`, Yingxia's Quark/UC original-quality route): the account
/// cookie alone plays a large video's original only for members; signed in as the drive's TV
/// app, approved in its phone app, it plays for any signed-in account. Shown from Cloud
/// Drive Accounts once the account is signed in.
struct UcTvTokenView: View {
    var service: DriveTVService = .uc
    let signedIn: () -> Void
    private var driveName: String { service == .uc ? "UC" : L10n.text("Quark") }
    private var appName: String { service == .uc ? L10n.text("UC Browser") : L10n.text("Quark") }
    private var title: String { service == .uc ? L10n.text("UC TV Token") : L10n.text("Quark TV Token") }
    @Environment(\.dismiss) private var dismiss
    @State private var session: DriveTV.Session?
    @State private var expired = false
    @State private var error: String?
    @State private var attempt = 0
    #if os(iOS)
    @State private var saved = false
    @State private var saveError: String?
    #endif

    var body: some View {
        #if os(tvOS)
        HStack(alignment: .center, spacing: 80) { code; details }
            .padding(80)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .screenBackdrop()
            .task(id: attempt) { await run() }
        #else
        NavigationStack {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .center, spacing: 32) { code; details }
                ScrollView { VStack(alignment: .leading, spacing: 32) { code; details } }
            }
            .padding(32)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            #if os(iOS)
            .screenBackdrop()
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(L10n.text("Cancel")) { dismiss() } }
            }
        }
        #if os(macOS)
        .frame(minWidth: 640, minHeight: 380)
        #endif
        .task(id: attempt) { await run() }
        #endif
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 28) {
            VStack(alignment: .leading, spacing: 10) {
                #if !os(iOS)
                Text(title).font(.title2.weight(.bold))
                #endif
                Text(instructions)
                    .font(.body).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            status
            VStack(alignment: .leading, spacing: 14) {
                #if os(iOS)
                if let session, !expired, error == nil {
                    // This phone can't scan its own screen: UC Browser opens the authorize page
                    // here and approval lands back in the poll below. No UC Browser, the button
                    // says so and the code can still be saved or scanned by another phone.
                    if let target = OpenDriveAppButton.target(drive: service == .uc ? "ucToken" : "quark", page: session.link), target.opensPage {
                        OpenDriveAppButton(target: target)
                    }
                    Button { Task { await saveCode() } } label: {
                        Label(L10n.text(saved ? "Saved to Photos" : "Save Code to Photos"),
                              systemImage: saved ? "checkmark" : "square.and.arrow.down")
                    }
                    .settingsButton()
                    .disabled(saved)
                    if saved {
                        Text(L10n.text("In the %@ app, tap Scan, then choose this photo.", driveName))
                            .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                    if let saveError {
                        Label(saveError, systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote).foregroundStyle(Brand.amber).fixedSize(horizontal: false, vertical: true)
                    }
                }
                #endif
                if expired || error != nil {
                    Button(L10n.text("Get New Code")) { attempt += 1 }.settingsButton(prominent: true)
                }
                #if os(tvOS)
                Button(L10n.text("Cancel")) { dismiss() }.settingsButton()
                #endif
            }
        }
        .frame(maxWidth: 620, alignment: .leading)
    }

    private var instructions: String {
        #if os(iOS)
        L10n.text("Step 2 of %@ sign-in: approve it in the %@ app, signed in to the same account — open it here, save the code to Photos and scan it there, or scan with %@ on another phone. With the TV sign-in, %@ plays the original without a membership.", driveName, appName, appName, driveName)
        #else
        L10n.text("Step 2 of %@ sign-in: scan this code with the %@ app, signed in to the same account, and approve it. With the TV sign-in, %@ plays the original without a membership.", driveName, appName, driveName)
        #endif
    }

    @ViewBuilder private var code: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 28, style: .continuous).fill(.white)
            if let picture {
                Image(picture, scale: 1, label: Text(L10n.text("Sign-in code"))).interpolation(.none).resizable().scaledToFit()
                    .padding(28).opacity(expired ? 0.15 : 1)
            } else if error == nil {
                ProgressView().tint(.black)
            }
            if expired {
                Image(systemName: "arrow.clockwise").font(.system(size: 64, weight: .semibold)).foregroundStyle(.black.opacity(0.6))
            }
        }
        .frame(width: codeSize, height: codeSize)
    }
    private var codeSize: CGFloat {
        #if os(tvOS)
        440
        #else
        240
        #endif
    }
    private var picture: CGImage? {
        guard let session, let source = CGImageSourceCreateWithData(session.image as CFData, nil) else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }
    @ViewBuilder private var status: some View {
        if let error {
            Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(Brand.amber)
        } else if expired {
            Label(L10n.text("This code has expired."), systemImage: "clock.badge.exclamationmark").foregroundStyle(.secondary)
        } else if session != nil {
            HStack(spacing: 12) {
                ProgressView()
                Text(L10n.text("Waiting for %@ to approve…", appName)).foregroundStyle(.secondary)
            }
        }
    }

    private func run() async {
        session = nil; expired = false; error = nil
        #if os(iOS)
        saved = false; saveError = nil
        #endif
        do {
            let started = try await DriveTV.shared(service).start()
            session = started
            while true {
                try await Task.sleep(for: .seconds(2))
                switch try await DriveTV.shared(service).poll(started) {
                case .waiting: continue
                case .expired: expired = true; return
                case .done:
                    dismiss()
                    signedIn()
                    return
                }
            }
        } catch is CancellationError {
        } catch {
            self.error = error.localizedDescription
        }
    }

    #if os(iOS)
    private func saveCode() async {
        saveError = nil
        guard let session, let picture = UIImage(data: session.image) else {
            saveError = L10n.text("Couldn't get a sign-in code. Try again.")
            return
        }
        let access = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard access == .authorized || access == .limited else {
            saveError = L10n.text("Allow Yingxia to add photos in Settings, then try again.")
            return
        }
        do {
            try await Self.addToPhotos(picture)
            saved = true
        } catch {
            saveError = error.localizedDescription
        }
    }

    /// Photos runs the change on its own queue: the closure must not belong to the main actor.
    nonisolated private static func addToPhotos(_ picture: UIImage) async throws {
        try await PHPhotoLibrary.shared().performChanges { PHAssetChangeRequest.creationRequestForAsset(from: picture) }
    }
    #endif
}
