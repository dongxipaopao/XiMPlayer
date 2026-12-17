import SwiftUI
#if canImport(UIKit)
import UIKit
#endif
import AVKit
import CoreMedia
import CoreVideo
import Metal
import os
import TVCore

/// SDR to HDR (#3585, T270c): SDR frames become HLG HDR ones in a Metal pass, for a screen that shows
/// HDR. AVPlayer still decodes and keeps time. Frames come out of an AVPlayerItemVideoOutput, are
/// converted on a queue of their own, and are drawn by a sample-buffer layer above AVKit's picture,
/// on the item's own timebase so sound stays in sync. When there is nothing to do (an HDR source,
/// AirPlay, a hot device, no HDR screen, an older system) that layer steps aside and AVKit's own
/// picture shows. Hand-stripped from the upstream enhancement pipeline: no Sharper Picture, no
/// Smooth Motion (T270c, option B: SDR to HDR only).
enum VideoEnhancement {
    static let hdrKey = "videoSDRToHDR"

    static var hdrNote: String { L10n.text("Shows SDR video in HDR on an HDR screen, with brighter highlights. Uses more battery.") }
    static var hdrStrengthNote: String { L10n.text("HDR Strength sets how much brighter the highlights get; faces and other midtones stay as they are.") }
    /// Every note, for a settings group that explains its switches underneath.
    static var note: String { canConvertHDR ? hdrNote + " " + hdrStrengthNote : "" }
    /// Whether any picture switch is offered on this device.
    static var offered: Bool { canConvertHDR }
    /// Keep the surface and observer available when an HDR display is connected later.
    static var supported: Bool { supportsHDRConversion }

    /// SDR to HDR: OS 26 on a real device with a GPU and a screen that shows HDR (on a Mac or an Apple TV, one
    /// connected that does). The conversion is a Metal pass, not a machine-learning model, so it has no health record.
    /// Read each time: a Mac can move to another display and an Apple TV to another TV.
    static var canConvertHDR: Bool { supportsHDRConversion && AVPlayer.eligibleForHDRPlayback }
    static let supportsHDRConversion: Bool = {
        #if targetEnvironment(simulator)
        return false
        #else
        if #available(macOS 26, iOS 26, tvOS 26, *) { return MTLCreateSystemDefaultDevice() != nil }
        return false
        #endif
    }()
}

struct VideoEnhancementOptions: Equatable, Sendable {
    /// SDR frames converted to HLG HDR before they are drawn.
    var hdr = false
    /// How much the conversion lifts the highlights (#3882).
    var hdrStrength = HDRStrength.standard
}

/// A frame format handed from the pipeline's queue to the main actor; format descriptions are immutable.
struct VideoFormatBox: @unchecked Sendable { let format: CMFormatDescription }

struct VideoEnhancementStatus: Equatable, Sendable {
    /// The source's frames per second, to the hundredth; 0 until two frames have been seen.
    var sourceRate = 0.0
    /// The frames drawn are SDR made HDR.
    var converting = false
    var active: Bool { converting }
}

private protocol EnhancementEngine: AnyObject, Sendable {
    func setOutput(_ output: AVPlayerItemVideoOutput?)
    func setOptions(_ options: VideoEnhancementOptions)
    func setTimebaseReady(_ ready: Bool)
    func discontinuity()
}

/// One per playback session: follows the player's item and owns the layer the surfaces show.
@MainActor @Observable final class VideoEnhancer {
    /// What is on screen now: converted frames drawn over AVKit's picture.
    private(set) var status = VideoEnhancementStatus()
    /// A line for logs and QA: the frame counts and timing.
    private(set) var summary = "off"
    @ObservationIgnored let layer = AVSampleBufferDisplayLayer()
    @ObservationIgnored private weak var player: AVPlayer?
    @ObservationIgnored private weak var surface: EnhancedVideoSurface.SurfaceView?
    @ObservationIgnored private var engine: (any EnhancementEngine)?
    @ObservationIgnored private var item: AVPlayerItem?
    @ObservationIgnored private var output: AVPlayerItemVideoOutput?
    @ObservationIgnored private var inspectedItem: AVPlayerItem?
    @ObservationIgnored private var inspectingHDR: Task<Void, Never>?
    @ObservationIgnored private var sourceHDR: Bool?
    @ObservationIgnored private var itemObservation: NSKeyValueObservation?
    @ObservationIgnored private var jumpObserver: NSObjectProtocol?
    @ObservationIgnored private var options = VideoEnhancementOptions()
    /// The frames' format, for asking the TV for a display mode.
    @ObservationIgnored private var format: CMFormatDescription?
    @ObservationIgnored private var announced: String?
    /// Called when what the screen should do changes: converting starts or stops, or the first known format.
    @ObservationIgnored var onDisplayChange: (() -> Void)?
    /// True while Picture in Picture owns the video: the floating window shows AVPlayer's own layer, so the
    /// conversion surface steps aside instead of drawing a second picture off screen (#2318, #1847).
    @ObservationIgnored var suspended = false { didSet { if suspended != oldValue { refresh() } } }

    /// The rate converted frames ask the screen for, fixed once known: the measured rate wobbles in its last digits,
    /// and every change would switch the TV's mode again.
    @ObservationIgnored private var convertedRate: Double?

    /// Frames made HDR need an HDR mode at the video's own rate; nil when the screen should follow the video as usual.
    var displayRequest: (rate: Double, format: CMFormatDescription)? {
        guard let format, status.converting, let convertedRate, Self.isHLG(format) else { return nil }
        return (convertedRate, format)
    }

    /// The common frame rate nearest a measured one.
    static func displayRate(source: Double) -> Double {
        let rates = [24000 / 1001.0, 24, 25, 30000 / 1001.0, 30, 50, 60000 / 1001.0, 60]
        return rates.min { abs($0 - source) < abs($1 - source) } ?? 60
    }

    /// Inspect the source track as well as output pixels: an 8-bit video output may already be tone mapped.
    static func containsHDRVideo(_ asset: AVAsset) async throws -> Bool {
        let advertised = try await asset.loadTracks(withMediaCharacteristic: .containsHDRVideo)
        if !advertised.isEmpty { return true }
        // A source may carry PQ or HLG format tags without advertising the HDR track characteristic.
        let tracks = try await asset.loadTracks(withMediaType: .video)
        for track in tracks {
            for format in try await track.load(.formatDescriptions) {
                // Dolby Vision entries (dvh1, dvhe) are HDR whatever transfer they name: profile 5 has no HDR10 picture
                // at all, and its frames drawn as plain video come out green.
                if CMFormatDescriptionGetMediaSubType(format) == kCMVideoCodecType_DolbyVisionHEVC { return true }
                let transfer = CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String
                if transfer == kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ as String
                    || transfer == kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String { return true }
            }
        }
        return false
    }

    static func isHLG(_ format: CMFormatDescription) -> Bool {
        let transfer = CMFormatDescriptionGetExtension(format, extensionKey: kCMFormatDescriptionExtension_TransferFunction) as? String
        return transfer == kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String
    }

    init(player: AVPlayer) {
        self.player = player
        layer.videoGravity = .resizeAspect
        layer.isHidden = true
        layer.backgroundColor = nil
        guard VideoEnhancement.supported else { return }
        #if !targetEnvironment(simulator)
        if #available(macOS 26, iOS 26, tvOS 26, *) {
            engine = HDRConversionPipeline(renderer: layer.sampleBufferRenderer) { [weak self] status, summary, note, format in
                Task { @MainActor [weak self] in self?.apply(status, summary: summary, note: note, format: format) }
            }
        }
        #endif
        itemObservation = player.observe(\.currentItem, options: [.initial, .new]) { [weak self] _, _ in
            Task { @MainActor [weak self] in self?.refresh() }
        }
        // Settings, the device's temperature and AirPlay change while playing; so does the item's timebase.
        // (No strong reference across the sleep, or the session would never be released.)
        Task { [weak self] in
            while !Task.isCancelled, self != nil {
                self?.refresh()
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    func setSurface(_ surface: EnhancedVideoSurface.SurfaceView) {
        self.surface = surface
        refresh()
    }

    /// The actual player window can be on an SDR screen even when another connected screen supports HDR.
    private var displaysHDR: Bool {
        #if os(macOS)
        return (surface?.window?.screen?.maximumPotentialExtendedDynamicRangeColorComponentValue ?? 1) > 1
        #elseif os(tvOS)
        // A TV in SDR mode must be allowed to request its HDR mode through display criteria.
        return surface?.window != nil && AVPlayer.eligibleForHDRPlayback
        #else
        guard let screen = surface?.window?.screen else { return false }
        if #available(iOS 16, *) { return screen.potentialEDRHeadroom > 1 }
        return false
        #endif
    }

    private func refresh() {
        guard let engine, let player else { return }
        if inspectedItem !== player.currentItem {
            inspectingHDR?.cancel()
            inspectedItem = player.currentItem
            sourceHDR = nil
            if let inspectedItem {
                inspectingHDR = Task { [weak self] in
                    var hdr = try? await Self.containsHDRVideo(inspectedItem.asset)
                    // A file played through the repackager: its plan says what the picture is, and an HLS asset often
                    // shows no format description yet. Dolby Vision (profiles 5, 7 as 8.1, 8) or any HDR plan is HDR.
                    if hdr != true, let url = (inspectedItem.asset as? AVURLAsset)?.url,
                       Remux.hdrPicture(url) != nil || Remux.isDolbyVision(url) || Remux.droppedDolbyVision(url) != nil {
                        hdr = true
                    }
                    guard !Task.isCancelled, let self, self.inspectedItem === inspectedItem else { return }
                    self.sourceHDR = hdr
                    self.refresh()
                }
            }
        }
        let defaults = UserDefaults.standard
        var next = VideoEnhancementOptions()
        // Read on every refresh: HDR only while the screen showing the picture takes it. The switch first: asking
        // AVPlayer whether the display takes HDR costs milliseconds on the main thread, four times a second.
        next.hdr = defaults.bool(forKey: VideoEnhancement.hdrKey) && sourceHDR == false && displaysHDR
            && VideoEnhancement.canConvertHDR
        if next.hdr { next.hdrStrength = HDRStrength.stored(defaults.string(forKey: HDRStrength.key)) }
        if !allowed(player) { next.hdr = false }
        let current = next.hdr ? player.currentItem : nil
        if current !== item || (current != nil && output == nil) {
            if let item, let output { item.remove(output) }
            if let jumpObserver { NotificationCenter.default.removeObserver(jumpObserver) }
            jumpObserver = nil
            item = current; output = nil
            layer.controlTimebase = nil
            engine.setTimebaseReady(false)
            if let current {
                let made = AVPlayerItemVideoOutput(pixelBufferAttributes: [
                    kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                    kCVPixelBufferIOSurfacePropertiesKey as String: [String: String](),
                    kCVPixelBufferMetalCompatibilityKey as String: true])
                current.add(made)
                output = made
                jumpObserver = NotificationCenter.default.addObserver(forName: AVPlayerItem.timeJumpedNotification, object: current, queue: .main) { [weak engine] _ in
                    engine?.discontinuity()
                }
            }
            engine.setOutput(output)
        }
        // Frames wait for their time on the item's own clock; until it exists they would show at once.
        if let item, layer.controlTimebase == nil, let timebase = item.timebase {
            layer.controlTimebase = timebase
            engine.setTimebaseReady(true)
        }
        if next != options {
            options = next
            engine.setOptions(next)
        }
        announceDisplay()
    }

    private func announceDisplay() {
        if !status.converting { convertedRate = nil }
        else if convertedRate == nil, status.sourceRate > 0 { convertedRate = Self.displayRate(source: status.sourceRate) }
        let key = displayRequest.map { "\($0.rate) \(Self.isHLG($0.format) ? "hlg" : "sdr")" }
        guard key != announced else { return }
        announced = key
        onDisplayChange?()
    }

    /// Not while AirPlay shows the video elsewhere, the device is hot, or it is saving power. A phone or iPad is held in
    /// the hand: the conversion stops as soon as it gets warm (`fair`), rather than once the system already slows it
    /// down (`serious`), which a hand feels as a hot phone (#1428, #1384).
    private func allowed(_ player: AVPlayer) -> Bool {
        if suspended || player.isExternalPlaybackActive { return false }
        #if os(iOS)
        let warm = ProcessInfo.ThermalState.fair
        #else
        let warm = ProcessInfo.ThermalState.serious
        #endif
        if ProcessInfo.processInfo.thermalState.rawValue >= warm.rawValue { return false }
        #if !os(tvOS)
        if ProcessInfo.processInfo.isLowPowerModeEnabled { return false }
        #endif
        return true
    }

    private func apply(_ status: VideoEnhancementStatus, summary: String, note: String?, format: VideoFormatBox?) {
        if let note { Diagnostics.shared.record(.info, "enhance", note) }
        self.format = format?.format
        defer { announceDisplay() }
        #if DEBUG
        let frame = layer.frame, host = layer.superlayer
        self.summary = summary + " · layer \(Int(frame.width))x\(Int(frame.height)) hidden \(layer.isHidden) hosted \(host != nil) timebase \(layer.controlTimebase != nil) · request \(displayRequest.map { "\($0.rate)" } ?? "none")"
        #else
        self.summary = summary
        #endif
        guard status != self.status else { return }
        self.status = status
        layer.isHidden = !status.active
    }
}

/// Where the converted picture is drawn: the session's layer, sized to the player's own picture.
struct EnhancedVideoSurface: View {
    let enhancer: VideoEnhancer
    var fills = false
    /// Stretched to the view's shape (the iPhone and iPad player's Stretch).
    var stretches = false
    /// Whether AVKit's picture runs under the safe areas, as it does on a screen of its own. At the top of an iPhone
    /// watch page it keeps to its frame, so the converted picture must too.
    var bleeds = true
    var body: some View {
        if VideoEnhancement.supported {
            // The same area as AVKit's own picture: inside the safe area the fitted picture came out smaller than
            // AVKit's, and under the status bar above a watch page's player it came out taller and higher; either
            // way AVKit's picture showed around its edges.
            Host(enhancer: enhancer, gravity: stretches ? .resize : fills ? .resizeAspectFill : .resizeAspect).ignoresSafeArea(edges: bleeds ? .all : []).allowsHitTesting(false).accessibilityHidden(true)
        }
    }

    #if os(macOS)
    private struct Host: NSViewRepresentable {
        let enhancer: VideoEnhancer
        let gravity: AVLayerVideoGravity
        func makeNSView(context: Context) -> SurfaceView { SurfaceView(enhancer: enhancer) }
        func updateNSView(_ view: SurfaceView, context: Context) {
            enhancer.layer.videoGravity = gravity
        }
    }

    final class SurfaceView: NSView {
        private let enhancer: VideoEnhancer
        init(enhancer: VideoEnhancer) {
            self.enhancer = enhancer
            super.init(frame: .zero)
            wantsLayer = true
            layer?.addSublayer(enhancer.layer)
            enhancer.setSurface(self)
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func layout() {
            super.layout()
            place()
        }
        override func viewDidChangeBackingProperties() {
            super.viewDidChangeBackingProperties()
            place()
        }
        private func place() {
            if enhancer.layer.superlayer !== layer { layer?.addSublayer(enhancer.layer) }
            CATransaction.begin(); CATransaction.setDisableActions(true)
            enhancer.layer.frame = bounds
            CATransaction.commit()
        }
    }
    #else
    private struct Host: UIViewRepresentable {
        let enhancer: VideoEnhancer
        let gravity: AVLayerVideoGravity
        func makeUIView(context: Context) -> SurfaceView { SurfaceView(enhancer: enhancer) }
        func updateUIView(_ view: SurfaceView, context: Context) {
            enhancer.layer.videoGravity = gravity
        }
    }

    final class SurfaceView: UIView {
        private let enhancer: VideoEnhancer
        init(enhancer: VideoEnhancer) {
            self.enhancer = enhancer
            super.init(frame: .zero)
            isUserInteractionEnabled = false
            backgroundColor = .clear
            layer.addSublayer(enhancer.layer)
            enhancer.setSurface(self)
        }
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        override func layoutSubviews() {
            super.layoutSubviews()
            if enhancer.layer.superlayer !== layer { layer.addSublayer(enhancer.layer) }
            CATransaction.begin(); CATransaction.setDisableActions(true)
            enhancer.layer.frame = bounds
            CATransaction.commit()
        }
    }
    #endif
}

#if !targetEnvironment(simulator)
/// The conversion pipeline. Everything below runs on `queue`; the converter's shader compiles on `setup` so
/// playback never waits for it. Stripped to SDR to HDR only: every frame is a real source frame (T270c).
@available(macOS 26, iOS 26, tvOS 26, *)
private final class HDRConversionPipeline: EnhancementEngine, @unchecked Sendable {
    /// How far ahead of the clock frames are pulled, so converting finishes before they are due.
    private static let lookahead = 0.08

    private struct Frame {
        let buffer: CVPixelBuffer
        let time: CMTime
    }

    private let queue = DispatchQueue(label: "com.tvbox.video-enhancement", qos: .userInteractive)
    private let setup = DispatchQueue(label: "com.tvbox.video-enhancement.setup", qos: .userInitiated)
    private let renderer: AVSampleBufferVideoRenderer
    private let report: @Sendable (VideoEnhancementStatus, String, String?, VideoFormatBox?) -> Void

    private var timer: DispatchSourceTimer?
    private var output: AVPlayerItemVideoOutput?
    private var options = VideoEnhancementOptions()
    private var timebaseReady = false
    private var status = VideoEnhancementStatus()
    private var previous: Frame?
    /// Seconds between source frames.
    private var interval: Double?
    /// The source itself is HDR: AVKit keeps the picture and the TV's HDR mode, nothing is converted.
    private var sourceIsHDR = false
    /// Makes SDR frames HLG HDR; nil until its shader is compiled, or where it can't be.
    private var converter: HDRConverter?
    /// Conversions that failed in a row, and whether this item gave up on converting (too slow or failing).
    private var convertFailures = 0
    private var convertRuledOut = false
    private var counts = (frames: 0, shown: 0, late: 0, failed: 0, busy: 0.0, lead: 0.0)
    private var lastReport = 0.0
    /// Frames drawn per second over the last report.
    private var shownAtReport = 0
    private var drawnRate = 0.0
    private var lastFormat: CMVideoFormatDescription?
    /// Frames wait here and are handed to the layer one at a time, as each falls due, marked to display at
    /// once: given them ahead of time with their timestamps, the layer showed only about 25 of 60 a second.
    private let presenter = DispatchQueue(label: "com.tvbox.video-enhancement.present", qos: .userInteractive)
    private let pendingLock = NSLock()
    private var pending: [CMSampleBuffer] = []
    private var presentTimer: DispatchSourceTimer?

    init(renderer: AVSampleBufferVideoRenderer, report: @escaping @Sendable (VideoEnhancementStatus, String, String?, VideoFormatBox?) -> Void) {
        self.renderer = renderer
        self.report = report
        // Compiling the shader takes a moment: off the frame queue.
        setup.async { [weak self] in
            let converter = HDRConverter()
            self?.queue.async { [weak self] in self?.converter = converter }
        }
    }

    deinit { timer?.cancel(); presentTimer?.cancel() }

    private func flush(removingImage: Bool = false) {
        pendingLock.lock(); pending.removeAll(); pendingLock.unlock()
        if removingImage { renderer.flush(removingDisplayedImage: true, completionHandler: nil) } else { renderer.flush() }
    }

    /// Every 2 ms: the newest frame whose time has come (a few ms early, for the next refresh) goes to the layer.
    private func present() {
        let due = CMTimebaseGetTime(renderer.timebase).seconds + 0.004
        pendingLock.lock()
        var ready: CMSampleBuffer?
        var skipped = 0
        while let first = pending.first, CMSampleBufferGetPresentationTimeStamp(first).seconds <= due {
            if ready != nil { skipped += 1 }
            ready = pending.removeFirst()
        }
        pendingLock.unlock()
        if skipped > 0 { queue.async { [self] in counts.late += skipped } }
        if let ready { renderer.enqueue(ready) }
    }

    func setOutput(_ output: AVPlayerItemVideoOutput?) {
        queue.async { [self] in
            self.output = output
            timebaseReady = false
            previous = nil; interval = nil; lastFormat = nil; sourceIsHDR = false
            convertFailures = 0; convertRuledOut = false
            counts = (0, 0, 0, 0, 0, 0)
            flush(removingImage: true)
            update(VideoEnhancementStatus())
            if output == nil { presentTimer?.cancel(); presentTimer = nil }
            else if presentTimer == nil {
                let timer = DispatchSource.makeTimerSource(queue: presenter)
                timer.schedule(deadline: .now(), repeating: .milliseconds(2), leeway: .microseconds(500))
                timer.setEventHandler { [weak self] in self?.present() }
                timer.resume()
                presentTimer = timer
            }
            if output == nil { timer?.cancel(); timer = nil }
            else if timer == nil {
                let timer = DispatchSource.makeTimerSource(queue: queue)
                timer.schedule(deadline: .now(), repeating: .milliseconds(4), leeway: .milliseconds(1))
                timer.setEventHandler { [weak self] in self?.tick() }
                timer.resume()
                self.timer = timer
            }
        }
    }

    func setOptions(_ options: VideoEnhancementOptions) {
        queue.async { [self] in self.options = options }
    }

    func setTimebaseReady(_ ready: Bool) {
        queue.async { [self] in timebaseReady = ready }
    }

    /// A seek: frames already queued belong to the old position.
    func discontinuity() {
        queue.async { [self] in
            previous = nil
            flush()
        }
    }

    // MARK: Frames

    private func tick() {
        guard let output else { return }
        if renderer.requiresFlushToResumeDecoding || renderer.status == .failed { flush() }
        let now = CACurrentMediaTime()
        let ahead = output.itemTime(forHostTime: now + Self.lookahead)
        guard ahead.isValid, output.hasNewPixelBuffer(forItemTime: ahead) else { return }
        let pulled = output.pixelBufferAndDisplayTime(forItemTime: ahead)
        guard let readOnly = pulled.pixelBuffer, pulled.itemTimeForDisplay.isValid else { return }
        // The converter takes a CVPixelBuffer; this one is only read, by it and by the layer.
        nonisolated(unsafe) var pixels: CVPixelBuffer?
        readOnly.withUnsafeBuffer { pixels = $0 }
        guard let buffer = pixels else { return }
        handle(Frame(buffer: buffer, time: pulled.itemTimeForDisplay), output: output)
    }

    private func handle(_ frame: Frame, output: AVPlayerItemVideoOutput) {
        guard options.hdr else { return update(VideoEnhancementStatus()) }
        if Self.isHDR(frame.buffer) {
            // Converting is 8-bit SDR only; HDR keeps AVKit's own picture and the TV's HDR mode.
            let entered = !sourceIsHDR
            sourceIsHDR = true
            previous = nil; interval = nil; lastFormat = nil
            update(VideoEnhancementStatus(), note: entered ? "hdr source, left to AVKit" : nil)
            return
        }
        if sourceIsHDR { sourceIsHDR = false; previous = nil; interval = nil; lastFormat = nil }
        counts.frames += 1
        let width = CVPixelBufferGetWidth(frame.buffer), height = CVPixelBufferGetHeight(frame.buffer)
        if let last = previous {
            let gap = frame.time.seconds - last.time.seconds
            if gap <= 0 || gap > 0.25 || CVPixelBufferGetWidth(last.buffer) != width || CVPixelBufferGetHeight(last.buffer) != height {
                previous = nil
                if gap <= 0 { flush() }
            } else if let known = interval, abs(gap - known) < known * 0.2 {
                interval = known * 0.9 + gap * 0.1
            } else {
                interval = gap
            }
        }

        let started = CACurrentMediaTime()
        var converting = false
        var drawn = frame
        if let converter, !convertRuledOut {
            if let made = converter.convert([frame.buffer], strength: options.hdrStrength), let first = made.first {
                drawn = Frame(buffer: first, time: frame.time)
                converting = true
                convertFailures = 0
            } else {
                convertFailures += 1
                if convertFailures >= 30 {
                    convertRuledOut = true
                    note("sdr to hdr failed \(convertFailures) frames in a row (\(Self.fourCC(frame.buffer))), dropped")
                }
            }
        }
        counts.busy += CACurrentMediaTime() - started
        previous = frame
        let next = VideoEnhancementStatus(sourceRate: interval.map { (100 / $0).rounded() / 100 } ?? 0, converting: converting)
        if next.active, timebaseReady {
            enqueue(drawn, now: output.itemTime(forHostTime: CACurrentMediaTime()).seconds)
        }
        // Report the format just queued, so HDR mode changes never use the previous SDR format.
        update(next)
    }

    private func enqueue(_ frame: Frame, now: Double) {
        // A frame already past its turn would only flash.
        if frame.time.seconds < now - 1 / 60.0 { counts.late += 1; return }
        // isReadyForMoreMediaData is advice for a source that could run ahead; frames here arrive at
        // playback speed, at most a few dozen milliseconds early, so the queue stays short.
        do {
            let format = try CMVideoFormatDescription(imageBuffer: frame.buffer)
            let timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: frame.time, decodeTimeStamp: .invalid)
            let sample = try CMSampleBuffer(imageBuffer: frame.buffer, formatDescription: format, sampleTiming: timing)
            if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) as? [NSMutableDictionary] {
                attachments.first?[kCMSampleAttachmentKey_DisplayImmediately] = true
            }
            pendingLock.lock(); pending.append(sample); pendingLock.unlock()
            lastFormat = format
            counts.shown += 1
            counts.lead += frame.time.seconds - now
        } catch { counts.failed += 1 }
    }

    private static func fourCC(_ buffer: CVPixelBuffer) -> String {
        let code = CVPixelBufferGetPixelFormatType(buffer)
        return String(bytes: [24, 16, 8, 0].map { UInt8((code >> $0) & 0xff) }, encoding: .ascii) ?? "\(code)"
    }

    private static func isHDR(_ buffer: CVPixelBuffer) -> Bool {
        let attachments = CVBufferCopyAttachments(buffer, .shouldPropagate) as? [String: Any]
        guard let transfer = attachments?[kCVImageBufferTransferFunctionKey as String] as? String else { return false }
        return transfer == kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String || transfer == kCVImageBufferTransferFunction_ITU_R_2100_HLG as String
    }

    // MARK: Reporting

    private func update(_ next: VideoEnhancementStatus, note: String? = nil) {
        let now = CACurrentMediaTime()
        guard next != status || note != nil || now - lastReport > 1 else { return }
        if next != status, !next.active { flush(removingImage: true) }
        if now - lastReport > 0.5 {
            drawnRate = lastReport > 0 ? Double(counts.shown - shownAtReport) / (now - lastReport) : 0
            shownAtReport = counts.shown
            lastReport = now
        }
        status = next
        report(next, summary, note, lastFormat.map(VideoFormatBox.init))
    }

    private func note(_ text: String) { update(status, note: text) }

    /// What the layer itself reports: its status, the frame it shows now, and its clock against the item's.
    private var rendererState: String {
        #if !DEBUG
        return ""
        #else
        var text = " · renderer \(renderer.status.rawValue)"
        if let error = renderer.error { text += " error \((error as NSError).code)" }
        if let shown = renderer.displayedPixelBuffer() { text += " showing \(CVPixelBufferGetWidth(shown))x\(CVPixelBufferGetHeight(shown))" }
        else { text += " showing nothing" }
        if let timebase = renderer.timebase as CMTimebase?, let output {
            let clock = CMTimebaseGetTime(timebase).seconds, item = output.itemTime(forHostTime: CACurrentMediaTime()).seconds
            text += String(format: " clock %.2f item %.2f rate %.1f", clock, item, CMTimebaseGetRate(timebase))
        }
        return text
        #endif
    }

    private var summary: String {
        let average = counts.frames > 0 ? counts.busy / Double(counts.frames) * 1000 : 0
        let parts = [status.converting ? "sdr to hdr" : nil, sourceIsHDR ? "hdr" : nil].compactMap { $0 }
        return (parts.isEmpty ? "idle" : parts.joined(separator: ", "))
            + String(format: " · %.1f → %.1f fps", interval.map { 1 / $0 } ?? 0, drawnRate)
            + rendererState
            + String(format: " · in %d shown %d late %d failed %d · %.1f ms, lead %.0f ms", counts.frames, counts.shown, counts.late,
                            counts.failed, average, counts.shown > 0 ? counts.lead / Double(counts.shown) * 1000 : 0)
    }
}
#endif

/// Makes SDR frames HLG HDR on the GPU (#3494). One Metal pass: BT.709 (or its own primaries)
/// to BT.2020 in linear light, the highlights lifted by the strength curve, HLG encoded 10-bit 4:2:0.
final class HDRConverter: @unchecked Sendable {
    private static let shader = """
    #include <metal_stdlib>
    using namespace metal;
    struct Params {
        float4 decode;      // luma offset, luma scale, chroma offset, chroma scale
        float4 matrix;      // Cr to R, Cb to G, Cr to G, Cb to B
        float4 row0, row1, row2;    // source primaries to BT.2020, in linear light
        float4 curve;       // knee, strength, reference white (of the HDR peak)
    };
    static float oetf(float e) {
        const float a = 0.17883277, b = 0.28466892, c = 0.55991073;
        return e <= 1.0 / 12.0 ? sqrt(3.0 * e) : a * log(12.0 * e - b) + c;
    }
    kernel void convert(texture2d<float, access::read> lumaIn [[texture(0)]], texture2d<float, access::read> chromaIn [[texture(1)]],
                        texture2d<float, access::write> lumaOut [[texture(2)]], texture2d<float, access::write> chromaOut [[texture(3)]],
                        constant Params &p [[buffer(0)]], uint2 gid [[thread_position_in_grid]]) {
        if (gid.x >= chromaOut.get_width() || gid.y >= chromaOut.get_height()) return;
        float2 c = (chromaIn.read(gid).rg - p.decode.z) * p.decode.w;
        uint2 size = uint2(lumaOut.get_width(), lumaOut.get_height());
        float2 sum = float2(0.0);
        float count = 0.0;
        for (uint dy = 0; dy < 2; dy++) for (uint dx = 0; dx < 2; dx++) {
            uint2 pos = gid * 2 + uint2(dx, dy);
            if (pos.x >= size.x || pos.y >= size.y) continue;
            float y = (lumaIn.read(pos).r - p.decode.x) * p.decode.y;
            float3 rgb = clamp(float3(y + p.matrix.x * c.y, y - p.matrix.y * c.x - p.matrix.z * c.y, y + p.matrix.w * c.x), float3(0.0), float3(1.0));
            float3 light = pow(rgb, float3(2.4));
            light = max(float3(dot(p.row0.xyz, light), dot(p.row1.xyz, light), dot(p.row2.xyz, light)), float3(0.0));
            float lum = dot(float3(0.2627, 0.6780, 0.0593), light);
            float lift = max(0.0, (lum - p.curve.x) / (1.0 - p.curve.x));
            float target = p.curve.z * lum + (1.0 - p.curve.z) * p.curve.y * lift * lift;
            // Display light of that luminance, back to HLG scene light: the display applies Ys^0.2 on top.
            float3 scene = lum > 1e-5 ? light * (target / lum) * pow(max(target, 1e-5), -0.2 / 1.2) : float3(0.0);
            float peak = max(scene.r, max(scene.g, scene.b));
            if (peak > 1.0) scene /= peak;
            float3 e = float3(oetf(scene.r), oetf(scene.g), oetf(scene.b));
            float luma = dot(float3(0.2627, 0.6780, 0.0593), e);
            sum += float2((e.b - luma) / 1.8814, (e.r - luma) / 1.4746);
            count += 1.0;
            // 10-bit narrow range codes in the top bits of 16.
            lumaOut.write(float4(round(clamp(64.0 + 876.0 * luma, 64.0, 940.0)) * 64.0 / 65535.0), pos);
        }
        float2 chroma = sum / max(count, 1.0);
        chromaOut.write(float4(round(clamp(512.0 + 896.0 * chroma, 64.0, 960.0)) * 64.0 / 65535.0, 0.0, 1.0), gid);
    }
    """
    private struct Params {
        var decode: SIMD4<Float>
        var matrix: SIMD4<Float>
        var row0: SIMD4<Float>
        var row1: SIMD4<Float>
        var row2: SIMD4<Float>
        var curve: SIMD4<Float>
    }
    private let queue: MTLCommandQueue
    private let pipeline: MTLComputePipelineState
    private let cache: CVMetalTextureCache
    private var pool: (width: Int, height: Int, pool: CVPixelBufferPool)?

    init?() {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(),
              let library = try? device.makeLibrary(source: Self.shader, options: nil),
              let pipeline = library.makeFunction(name: "convert").flatMap({ try? device.makeComputePipelineState(function: $0) }) else { return nil }
        var cache: CVMetalTextureCache?
        guard CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache) == kCVReturnSuccess, let cache else { return nil }
        self.queue = queue; self.pipeline = pipeline; self.cache = cache
    }

    /// Every frame in one GPU submission; nil when any of it fails or a frame isn't 8-bit 4:2:0.
    func convert(_ buffers: [CVPixelBuffer], strength: HDRStrength = .standard) -> [CVPixelBuffer]? {
        guard let commands = queue.makeCommandBuffer(), let encoder = commands.makeComputeCommandEncoder() else { return nil }
        encoder.setComputePipelineState(pipeline)
        var textures: [CVMetalTexture] = []   // kept until the GPU is done
        var outputs: [CVPixelBuffer] = []
        for buffer in buffers {
            let format = CVPixelBufferGetPixelFormatType(buffer)
            let transfer = CVBufferCopyAttachment(buffer, kCVImageBufferTransferFunctionKey, nil) as? String
            guard transfer != kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String,
                  transfer != kCVImageBufferTransferFunction_ITU_R_2100_HLG as String,
                  CVPixelBufferGetPlaneCount(buffer) == 2,
                  format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange || format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                  let out = makeBuffer(width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer)),
                  let lumaIn = texture(buffer, 0, .r8Unorm, &textures), let chromaIn = texture(buffer, 1, .rg8Unorm, &textures),
                  let lumaOut = texture(out, 0, .r16Unorm, &textures), let chromaOut = texture(out, 1, .rg16Unorm, &textures)
            else { encoder.endEncoding(); return nil }
            var params = Self.params(for: buffer, fullRange: format == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, curve: strength.curve)
            for (index, item) in [lumaIn, chromaIn, lumaOut, chromaOut].enumerated() { encoder.setTexture(item, index: index) }
            encoder.setBytes(&params, length: MemoryLayout<Params>.stride, index: 0)
            encoder.dispatchThreads(MTLSize(width: chromaOut.width, height: chromaOut.height, depth: 1),
                                    threadsPerThreadgroup: MTLSize(width: 16, height: 16, depth: 1))
            CVBufferRemoveAllAttachments(out)
            CVBufferPropagateAttachments(buffer, out)
            CVBufferSetAttachment(out, kCVImageBufferColorPrimariesKey, kCVImageBufferColorPrimaries_ITU_R_2020, .shouldPropagate)
            CVBufferSetAttachment(out, kCVImageBufferTransferFunctionKey, kCVImageBufferTransferFunction_ITU_R_2100_HLG, .shouldPropagate)
            CVBufferSetAttachment(out, kCVImageBufferYCbCrMatrixKey, kCVImageBufferYCbCrMatrix_ITU_R_2020, .shouldPropagate)
            CVBufferRemoveAttachment(out, kCVImageBufferGammaLevelKey)
            CVBufferRemoveAttachment(out, kCVImageBufferICCProfileKey)
            outputs.append(out)
        }
        encoder.endEncoding()
        commands.commit()
        commands.waitUntilCompleted()
        withExtendedLifetime(textures) {}
        return commands.status == .completed ? outputs : nil
    }

    /// How to read this frame: its range, its matrix (BT.601 for SD video tagged so, BT.709 otherwise) and its primaries.
    /// `curve` is where the highlight lift starts, how far it takes SDR peak white and reference white (`HDRStrength`).
    private static func params(for buffer: CVPixelBuffer, fullRange: Bool, curve: SIMD4<Float>) -> Params {
        let attachments = CVBufferCopyAttachments(buffer, .shouldPropagate) as? [String: Any]
        let matrix = attachments?[kCVImageBufferYCbCrMatrixKey as String] as? String
        let primaries = attachments?[kCVImageBufferColorPrimariesKey as String] as? String
        let decode = fullRange ? SIMD4<Float>(0, 1, 128 / 255, 1) : SIMD4<Float>(16 / 255, 255 / 219, 128 / 255, 255 / 224)
        let coefficients: SIMD4<Float>
        if matrix == kCVImageBufferYCbCrMatrix_ITU_R_601_4 as String {
            coefficients = [1.402, 0.344136, 0.714136, 1.772]
        } else if matrix == kCVImageBufferYCbCrMatrix_ITU_R_2020 as String {
            coefficients = [1.4746, 0.164553, 0.571353, 1.8814]
        } else {
            coefficients = [1.5748, 0.187324, 0.468124, 1.8556]
        }
        if primaries == kCVImageBufferColorPrimaries_ITU_R_2020 as String {
            return Params(decode: decode, matrix: coefficients, row0: [1, 0, 0, 0], row1: [0, 1, 0, 0], row2: [0, 0, 1, 0], curve: curve)
        }
        return Params(decode: decode, matrix: coefficients, row0: [0.6274, 0.3293, 0.0433, 0], row1: [0.0691, 0.9195, 0.0114, 0],
                      row2: [0.0164, 0.0880, 0.8956, 0], curve: curve)
    }

    private func texture(_ buffer: CVPixelBuffer, _ plane: Int, _ format: MTLPixelFormat, _ keep: inout [CVMetalTexture]) -> MTLTexture? {
        var made: CVMetalTexture?
        CVMetalTextureCacheCreateTextureFromImage(kCFAllocatorDefault, cache, buffer, nil, format,
                                                  CVPixelBufferGetWidthOfPlane(buffer, plane), CVPixelBufferGetHeightOfPlane(buffer, plane), plane, &made)
        guard let made, let texture = CVMetalTextureGetTexture(made) else { return nil }
        keep.append(made)
        return texture
    }

    private func makeBuffer(width: Int, height: Int) -> CVPixelBuffer? {
        if pool?.width != width || pool?.height != height {
            var made: CVPixelBufferPool?
            let attributes: [String: Any] = [kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
                                             kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange,
                                             kCVPixelBufferIOSurfacePropertiesKey as String: [String: String](),
                                             kCVPixelBufferMetalCompatibilityKey as String: true]
            CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attributes as CFDictionary, &made)
            pool = made.map { (width, height, $0) }
        }
        guard let pool else { return nil }
        var buffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool.pool, &buffer)
        return buffer
    }
}

enum PlayerHDR {
    /// The strength in use; nil while SDR to HDR is off.
    static var current: HDRStrength? {
        let defaults = UserDefaults.standard
        return defaults.bool(forKey: VideoEnhancement.hdrKey) ? HDRStrength.stored(defaults.string(forKey: HDRStrength.key)) : nil
    }

    static func choose(_ strength: HDRStrength?) {
        if let strength { UserDefaults.standard.set(strength.rawValue, forKey: HDRStrength.key) }
        UserDefaults.standard.set(strength != nil, forKey: VideoEnhancement.hdrKey)
    }

    #if canImport(UIKit)
    /// The UIKit players' Picture menu item (Apple TV): a submenu of Off and the strengths.
    @MainActor static func menuElement() -> UIMenuElement {
        let chosen = current
        let off = UIAction(title: L10n.text("Off"), state: chosen == nil ? .on : .off) { _ in choose(nil) }
        let choices = HDRStrength.allCases.map { strength in
            UIAction(title: strength.title, state: chosen == strength ? .on : .off) { _ in choose(strength) }
        }
        return UIMenu(title: L10n.text("SDR to HDR"), subtitle: chosen?.title ?? L10n.text("Off"), image: UIImage(systemName: "sun.max"),
                      options: .singleSelection, children: [off] + choices)
    }
    #endif
}

#if os(tvOS)
/// Apple TV Settings › Picture, under SDR to HDR while it is on: each press moves to the next strength.
struct TVHDRStrengthRow: View {
    @AppStorage(HDRStrength.key) private var stored = HDRStrength.standard.rawValue

    var body: some View {
        let current = HDRStrength.stored(stored)
        TVSettingsAction(title: L10n.text("HDR Strength"), value: current.title) {
            let all = HDRStrength.allCases
            stored = all[((all.firstIndex(of: current) ?? 0) + 1) % all.count].rawValue
        }
    }
}
#else
/// The SwiftUI players' SDR to HDR item (iPhone and iPad menu, Mac options menu): Off and the strengths.
struct PlayerHDRMenu: View {
    @AppStorage(VideoEnhancement.hdrKey) private var converts = false
    @AppStorage(HDRStrength.key) private var stored = HDRStrength.standard.rawValue

    var body: some View {
        let chosen: HDRStrength? = converts ? HDRStrength.stored(stored) : nil
        Menu {
            Picker(L10n.text("SDR to HDR"), selection: Binding(get: { chosen }, set: { PlayerHDR.choose($0) })) {
                Text(L10n.text("Off")).tag(HDRStrength?.none)
                ForEach(HDRStrength.allCases) { Text($0.title).tag(Optional($0)) }
            }
            .pickerStyle(.inline)
        } label: {
            Label {
                Text(L10n.text("SDR to HDR"))
                Text(chosen?.title ?? L10n.text("Off"))
            } icon: { Image(systemName: "sun.max") }
        }
        .accessibilityIdentifier("player.sdrToHDR")
    }
}

/// Settings › Picture, under SDR to HDR while it is on: how much the highlights are lifted.
struct HDRStrengthPicker: View {
    @AppStorage(HDRStrength.key) private var stored = HDRStrength.standard.rawValue
    /// The row's own note, where the form has no footer for it (Mac).
    var note: String? = nil

    var body: some View {
        Picker(selection: Binding(get: { HDRStrength.stored(stored) }, set: { stored = $0.rawValue })) {
            ForEach(HDRStrength.allCases) { Text($0.title).tag($0) }
        } label: {
            FormLabel(symbol: "dial.medium", tint: .orange, title: L10n.text("HDR Strength"), subtitle: note)
        }
        .accessibilityIdentifier("settings.hdrStrength")
    }
}
#endif
