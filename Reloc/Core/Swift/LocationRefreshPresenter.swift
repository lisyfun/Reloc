import AVFoundation
import AVKit
import CoreMedia
import CoreVideo
import Foundation
import UIKit

/// Floating live guidance while switching system Location Services off and on.
@MainActor
final class LocationRefreshPresenter: NSObject, ObservableObject {
    static let shared = LocationRefreshPresenter()

    @Published private(set) var isSupported: Bool = AVPictureInPictureController.isPictureInPictureSupported()
    @Published private(set) var isActive = false
    @Published private(set) var isPossible = false

    /// Called when the PiP guide closes, fails to start, or tears down so view-model refresh flags never stick.
    var onGuideClosed: (() -> Void)?

    /// Called when the user taps the PiP playback control after a refresh has already succeeded.
    var onFinishedTapAction: (() -> Void)?

    /// Called once per guide attempt when system PiP cannot be brought on screen (unsupported window,
    /// unavailable content source, or start failure). Lets the UI show manual instructions instead of
    /// failing silently.
    var onGuideUnavailable: (() -> Void)?

    private var hostView: SampleBufferHostView?
    private var pipController: AVPictureInPictureController?
    private var possibleObserver: NSKeyValueObservation?
    private var dismissTimer: Timer?
    private var heartbeatTimer: Timer?
    private var unavailableWatchdog: Timer?
    private var startAttemptTimeoutTimer: Timer?
    private var startRetryTimer: Timer?
    private var didReportUnavailable = false
    private var renderSynchronizer: AVSampleBufferRenderSynchronizer?
    /// `AVSampleBufferVideoRenderer.Receiver` (iOS 27+) stored as Any because stored properties
    /// cannot carry `@available`.
    private var renderReceiverStorage: Any?
    private var isStartingPiP = false
    private var isStoppingForRestore = false
    private var didReceiveWillStart = false
    private var startSessionToken: UInt64 = 0
    private var currentAttemptID: UInt64 = 0
    private var startAttemptCount = 0
    private let maxStartAttempts = 10
    private var isRecoveringRenderPipeline = false
    private var consecutiveRenderFailures = 0

    private struct RenderCacheKey: Equatable {
        let outcome: Outcome
        let stepIndex: Int
        let headline: String
        let subtitle: String
        let countdownSeconds: Int?
        let languageCode: String
    }

    private static let sharedColorSpace = CGColorSpaceCreateDeviceRGB()

    private var stepIndex: Int = 1
    private var headline: String = L10n.tr("pip.preparing.headline")
    private var subtitle: String = L10n.tr("pip.preparing.subtitle")
    private var countdownSeconds: Int?
    private var outcome: Outcome = .inProgress
    private var frameCounter: Int64 = 0
    private var wantsAutoStart = false
    private var pixelBufferPool: CVPixelBufferPool?
    private var cachedRenderKey: RenderCacheKey?
    private var cachedPixelBuffer: CVPixelBuffer?
    private var cachedFormatDescription: CMVideoFormatDescription?

    enum Outcome: Equatable {
        case inProgress
        case succeeded
        case failed
    }

    private override init() {
        super.init()
    }

    func startLocationRefreshGuide(countdownSeconds: Int = 7, isDistant: Bool = false) {
        dismissTimer?.invalidate()
        dismissTimer = nil
        stopHeartbeat()
        cancelStartRetryTimers()
        unavailableWatchdog?.invalidate()
        unavailableWatchdog = nil

        let clampedSecs = max(5, min(30, countdownSeconds))
        self.stepIndex = 1
        self.headline = L10n.tr("pip.step1.headline")
        self.subtitle = isDistant
            ? L10n.format("pip.step1.distant_subtitle_seconds", clampedSecs)
            : L10n.format("pip.step1.subtitle_seconds", clampedSecs)
        self.countdownSeconds = nil
        self.outcome = .inProgress
        self.didReportUnavailable = false
        self.consecutiveRenderFailures = 0
        self.isRecoveringRenderPipeline = false

        // If PiP is already active on screen, reuse it seamlessly and just refresh the card.
        if let pip = pipController, pip.isPictureInPictureActive {
            NSLog("[Reloc] PiP guide already active; refreshing card content")
            isActive = true
            wantsAutoStart = false
            isStartingPiP = false
            didReceiveWillStart = false
            enqueueCurrentFrame()
            startHeartbeat()
            return
        }

        // Tear down any stale inactive controller before starting a fresh session.
        if pipController != nil {
            cleanupControllerResources(stopActivePiP: false)
        }

        startSessionToken &+= 1
        let sessionToken = startSessionToken
        currentAttemptID &+= 1
        startAttemptCount = 0
        isStartingPiP = false
        didReceiveWillStart = false
        wantsAutoStart = true

        guard AVPictureInPictureController.isPictureInPictureSupported() else {
            NSLog("[Reloc] PiP not supported on this device/runtime")
            isSupported = false
            wantsAutoStart = false
            reportGuideUnavailable()
            return
        }
        isSupported = true

        // Configure audio session and enqueue an initial frame BEFORE creating
        // AVPictureInPictureController so `.initial` KVO on `isPictureInPicturePossible`
        // never races ahead of audio/frame setup.
        configureAudioSession()
        guard ensureHostViewAttached() else {
            wantsAutoStart = false
            reportGuideUnavailable()
            return
        }
        enqueueCurrentFrame()
        guard ensurePiPControllerCreated() else {
            wantsAutoStart = false
            reportGuideUnavailable()
            return
        }
        startHeartbeat()

        // If PiP never actually appears (common in third-party runtimes/loaders), surface a fallback
        // instead of leaving the caller waiting silently. Give enough room for bounded retries
        // across Pegasus XPC warm-up (~3s) plus the system PiP start transition.
        let watchdog = Timer(timeInterval: 4.0, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self,
                      self.startSessionToken == sessionToken,
                      self.outcome == .inProgress,
                      self.wantsAutoStart else { return }
                guard !self.isActive, !self.didReceiveWillStart else { return }
                NSLog(
                    "[Reloc] PiP unavailable watchdog fired after 4.0s (attempts=%ld, possible=%@, active=%@)",
                    self.startAttemptCount,
                    self.isPossible ? "YES" : "NO",
                    self.isActive ? "YES" : "NO"
                )
                self.reportGuideUnavailable()
            }
        }
        RunLoop.main.add(watchdog, forMode: .common)
        unavailableWatchdog = watchdog

        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            guard let self, self.startSessionToken == sessionToken else { return }
            self.tryStartPiPIfDesired(reason: "initial_delay")
        }
    }

    private func reportGuideUnavailable() {
        guard !didReportUnavailable else { return }
        didReportUnavailable = true
        wantsAutoStart = false
        isStartingPiP = false
        isStoppingForRestore = false
        didReceiveWillStart = false
        unavailableWatchdog?.invalidate()
        unavailableWatchdog = nil
        cancelStartRetryTimers()
        onGuideUnavailable?()
    }

    private func cancelStartRetryTimers() {
        startAttemptTimeoutTimer?.invalidate()
        startAttemptTimeoutTimer = nil
        startRetryTimer?.invalidate()
        startRetryTimer = nil
    }

    private func startHeartbeat() {
        stopHeartbeat()
        // Periodic lightweight frame refresh keeps the PiP sample-buffer pipeline alive across
        // longer 18–30s distant cache flushes and Step 3 lock waits.
        let timer = Timer(timeInterval: 1.5, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.outcome == .inProgress, self.hostView != nil else { return }
                self.enqueueCurrentFrame()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        heartbeatTimer = timer
    }

    private func stopHeartbeat() {
        heartbeatTimer?.invalidate()
        heartbeatTimer = nil
    }

    func updateLocationRefresh(step: Int, headline: String, subtitle: String, countdown: Int? = nil) {
        if self.outcome == .inProgress,
           self.stepIndex == step,
           self.headline == headline,
           self.subtitle == subtitle,
           self.countdownSeconds == countdown {
            return
        }
        self.stepIndex = step
        self.headline = headline
        self.subtitle = subtitle
        self.countdownSeconds = countdown
        self.outcome = .inProgress
        enqueueCurrentFrame()
    }

    func finishLocationRefresh(succeeded: Bool, message: String, headline: String? = nil, dismissAfter: TimeInterval? = nil) {
        stopHeartbeat()
        self.outcome = succeeded ? .succeeded : .failed
        self.stepIndex = succeeded ? 3 : self.stepIndex
        self.headline = headline ?? (succeeded ? L10n.tr("pip.finish.succeeded.headline") : L10n.tr("pip.finish.cancelled.headline"))
        self.subtitle = message
        self.countdownSeconds = nil
        self.wantsAutoStart = false
        enqueueCurrentFrame()

        let delay = dismissAfter ?? (succeeded ? 3.5 : 2.5)
        dismissTimer?.invalidate()
        let dTimer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
            Task { @MainActor in
                self?.teardown()
            }
        }
        RunLoop.main.add(dTimer, forMode: .common)
        dismissTimer = dTimer
    }

    /// Immediately dismisses a finished PiP card once the user has returned to the app.
    func dismissIfFinished() {
        guard outcome != .inProgress, !isStoppingForRestore, pipController != nil else { return }
        teardown()
    }

    func togglePiP() {
        guard let pip = pipController else {
            startSessionToken &+= 1
            let sessionToken = startSessionToken
            currentAttemptID &+= 1
            startAttemptCount = 0
            isStartingPiP = false
            didReceiveWillStart = false
            wantsAutoStart = true
            configureAudioSession()
            guard ensureHostViewAttached() else {
                wantsAutoStart = false
                return
            }
            enqueueCurrentFrame()
            guard ensurePiPControllerCreated() else {
                wantsAutoStart = false
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                guard let self, self.startSessionToken == sessionToken else { return }
                self.tryStartPiPIfDesired(reason: "toggle_pip")
            }
            return
        }
        if pip.isPictureInPictureActive {
            wantsAutoStart = false
            cancelStartRetryTimers()
            pip.stopPictureInPicture()
        } else {
            startSessionToken &+= 1
            currentAttemptID &+= 1
            startAttemptCount = 0
            isStartingPiP = false
            didReceiveWillStart = false
            wantsAutoStart = true
            configureAudioSession()
            enqueueCurrentFrame()
            tryStartPiPIfDesired(reason: "toggle_pip")
        }
    }

    func teardown() {
        cleanupControllerResources(stopActivePiP: true)
    }

    private func cleanupControllerResources(stopActivePiP: Bool) {
        dismissTimer?.invalidate()
        dismissTimer = nil
        unavailableWatchdog?.invalidate()
        unavailableWatchdog = nil
        cancelStartRetryTimers()
        stopHeartbeat()
        startSessionToken &+= 1
        currentAttemptID &+= 1
        startAttemptCount = 0
        wantsAutoStart = false
        isStartingPiP = false
        isStoppingForRestore = false
        didReceiveWillStart = false
        didReportUnavailable = false
        isRecoveringRenderPipeline = false
        consecutiveRenderFailures = 0

        if let pip = pipController {
            pip.delegate = nil
            if stopActivePiP && pip.isPictureInPictureActive {
                pip.stopPictureInPicture()
            }
        }
        possibleObserver?.invalidate()
        possibleObserver = nil
        pipController = nil
        hostView?.removeFromSuperview()
        hostView = nil
        if #available(iOS 27.0, *) {
            renderReceiverStorage = nil
        }
        renderSynchronizer?.rate = 0.0
        renderSynchronizer = nil
        pixelBufferPool = nil
        cachedRenderKey = nil
        cachedPixelBuffer = nil
        cachedFormatDescription = nil
        isActive = false
        isPossible = false
        deactivateAudioSession()
    }

    // MARK: - Setup & Frame Rendering

    private func configureAudioSession() {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
        } catch {
            NSLog("[Reloc] PiP audio session setup failed: %@", String(describing: error))
        }
    }

    private func deactivateAudioSession() {
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    @discardableResult
    private func ensureHostViewAttached() -> Bool {
        guard let window = Self.activeKeyWindow() else {
            NSLog("[Reloc] PiP host attach failed: no active key window")
            return false
        }

        if hostView == nil {
            let view = SampleBufferHostView(frame: CGRect(x: 16, y: 120, width: 320, height: 112))
            view.backgroundColor = .clear
            view.isUserInteractionEnabled = false
            view.alpha = 0.02 // Must stay non-zero & attached in window hierarchy for PiP eligibility
            window.addSubview(view)
            hostView = view
        } else if hostView?.superview == nil {
            window.addSubview(hostView!)
        }

        guard let displayLayer = hostView?.displayLayer else { return false }
        displayLayer.videoGravity = .resizeAspect
        displayLayer.preventsDisplaySleepDuringVideoPlayback = true

        if #available(iOS 27.0, *) {
            if renderSynchronizer == nil {
                let synchronizer = AVSampleBufferRenderSynchronizer()
                synchronizer.rate = 1.0
                renderSynchronizer = synchronizer
                renderReceiverStorage = synchronizer.sampleBufferReceiver(adding: displayLayer.sampleBufferRenderer)
            }
        }
        return true
    }

    @discardableResult
    private func ensurePiPControllerCreated() -> Bool {
        guard let displayLayer = hostView?.displayLayer else { return false }

        if pipController == nil {
            let source = AVPictureInPictureController.ContentSource(
                sampleBufferDisplayLayer: displayLayer,
                playbackDelegate: self
            )
            let controller = AVPictureInPictureController(contentSource: source)
            controller.delegate = self
            controller.canStartPictureInPictureAutomaticallyFromInline = true
            controller.requiresLinearPlayback = true
            possibleObserver = controller.observe(\.isPictureInPicturePossible, options: [.initial, .new]) { [weak self] ctrl, _ in
                let possible = ctrl.isPictureInPicturePossible
                Task { @MainActor in
                    guard let self, self.pipController === ctrl else { return }
                    self.isPossible = possible
                    NSLog(
                        "[Reloc] PiP isPictureInPicturePossible -> %@ (wantsAutoStart=%@, isStarting=%@, willStart=%@, active=%@)",
                        possible ? "YES" : "NO",
                        self.wantsAutoStart ? "YES" : "NO",
                        self.isStartingPiP ? "YES" : "NO",
                        self.didReceiveWillStart ? "YES" : "NO",
                        self.isActive ? "YES" : "NO"
                    )
                    if possible && self.wantsAutoStart && !self.isActive && !self.didReceiveWillStart && !self.isStartingPiP {
                        self.tryStartPiPIfDesired(reason: "possible_kvo")
                    }
                }
            }
            pipController = controller
        }
        return true
    }

    private func tryStartPiPIfDesired(reason: String) {
        guard wantsAutoStart, let pip = pipController else { return }

        if pip.isPictureInPictureActive {
            NSLog("[Reloc] PiP already active during tryStart (reason=%@)", reason)
            isActive = true
            wantsAutoStart = false
            isStartingPiP = false
            didReceiveWillStart = false
            cancelStartRetryTimers()
            unavailableWatchdog?.invalidate()
            unavailableWatchdog = nil
            return
        }

        if didReceiveWillStart {
            return
        }

        if isStartingPiP {
            return
        }

        guard pip.isPictureInPicturePossible else {
            NSLog("[Reloc] PiP not yet possible (reason=%@); scheduling retry", reason)
            enqueueCurrentFrame()
            scheduleStartRetry(delay: 0.25, reason: "not_possible_yet")
            return
        }

        guard startAttemptCount < maxStartAttempts else {
            NSLog("[Reloc] PiP exhausted %ld start attempts; reporting unavailable", maxStartAttempts)
            reportGuideUnavailable()
            return
        }

        startRetryTimer?.invalidate()
        startRetryTimer = nil

        startAttemptCount += 1
        currentAttemptID &+= 1
        let attemptID = currentAttemptID
        let attemptNumber = startAttemptCount
        let sessionToken = startSessionToken

        isStartingPiP = true
        didReceiveWillStart = false

        NSLog(
            "[Reloc] PiP start attempt #%ld/%ld (reason=%@, possible=%@, active=%@)",
            attemptNumber,
            maxStartAttempts,
            reason,
            pip.isPictureInPicturePossible ? "YES" : "NO",
            pip.isPictureInPictureActive ? "YES" : "NO"
        )
        pip.startPictureInPicture()

        // AVKit silently ignores `startPictureInPicture()` when Pegasus XPC handshake hasn't
        // finished (`status = 0`): neither `willStart` nor `failedToStart` fires. Guard every
        // attempt with a short timeout so we clear `isStartingPiP` and retry cleanly.
        startAttemptTimeoutTimer?.invalidate()
        let timeoutTimer = Timer(timeInterval: 0.25, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self,
                      self.startSessionToken == sessionToken,
                      self.currentAttemptID == attemptID,
                      self.wantsAutoStart else { return }
                self.startAttemptTimeoutTimer = nil
                if self.didReceiveWillStart || self.isActive || self.pipController?.isPictureInPictureActive == true {
                    return
                }
                NSLog(
                    "[Reloc] PiP start attempt #%ld/%ld silent timeout (no willStart/error after 0.25s); retrying",
                    attemptNumber,
                    self.maxStartAttempts
                )
                self.isStartingPiP = false
                self.enqueueCurrentFrame()
                self.tryStartPiPIfDesired(reason: "silent_timeout_retry")
            }
        }
        RunLoop.main.add(timeoutTimer, forMode: .common)
        startAttemptTimeoutTimer = timeoutTimer
    }

    private func scheduleStartRetry(delay: TimeInterval, reason: String) {
        guard wantsAutoStart, !isActive, !didReceiveWillStart else { return }
        let sessionToken = startSessionToken
        startRetryTimer?.invalidate()
        let timer = Timer(timeInterval: delay, repeats: false) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.startSessionToken == sessionToken else { return }
                self.startRetryTimer = nil
                self.tryStartPiPIfDesired(reason: reason)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        startRetryTimer = timer
    }

    private func enqueueCurrentFrame(retry: Bool = false) {
        guard let displayLayer = hostView?.displayLayer else { return }
        if #available(iOS 27.0, *),
           let receiver = renderReceiverStorage as? AVSampleBufferVideoRenderer.Receiver {
            enqueueWithReceiver(receiver)
            return
        }
        if #available(iOS 17.0, *) {
            let renderer = displayLayer.sampleBufferRenderer
            if renderer.status == .failed || renderer.requiresFlushToResumeDecoding {
                renderer.flush()
            }
            guard renderer.isReadyForMoreMediaData else {
                scheduleFrameRetryIfNeeded(retry)
                return
            }
            guard let buffer = renderSampleBuffer() else { return }
            renderer.enqueue(buffer)
        } else {
            if displayLayer.status == .failed || displayLayer.requiresFlushToResumeDecoding {
                displayLayer.flush()
            }
            guard displayLayer.isReadyForMoreMediaData else {
                scheduleFrameRetryIfNeeded(retry)
                return
            }
            guard let buffer = renderSampleBuffer() else { return }
            displayLayer.enqueue(buffer)
        }
    }

    /// iOS 27+ enqueue path. The system interrupts decoding whenever the layer moves into the PiP
    /// window (and sometimes again while backgrounded); the renderer then reports
    /// `.cancelledDueToFlushRequiredToResume`. Ignoring that leaves the PiP window permanently
    /// blank, so always flush through the receiver and re-enqueue.
    @available(iOS 27.0, *)
    private func enqueueWithReceiver(_ receiver: AVSampleBufferVideoRenderer.Receiver) {
        guard let buffer = renderSampleBuffer(usingRenderSynchronizer: true) else { return }
        let ready = CMReadySampleBuffer<CMSampleBuffer.DynamicContent>(unsafeBuffer: buffer)
        switch receiver.enqueueImmediately(ready) {
        case .enqueued, .enqueuedWithDecodeFailures:
            consecutiveRenderFailures = 0
        case .cancelledDueToFlush:
            // A flush from our recovery task won the race; retry shortly.
            scheduleFrameRetryIfNeeded(false)
        case .cancelledDueToFlushRequiredToResume:
            consecutiveRenderFailures = 0
            recoverRenderPipeline(receiver)
        case .cancelledDueToError(let error):
            consecutiveRenderFailures += 1
            NSLog("[Reloc] PiP sample-buffer enqueue failed (%ld): %@", consecutiveRenderFailures, String(describing: error))
            if consecutiveRenderFailures < 5 {
                recoverRenderPipeline(receiver)
            } else {
                reportGuideUnavailable()
            }
        }
    }

    @available(iOS 27.0, *)
    private func recoverRenderPipeline(_ receiver: AVSampleBufferVideoRenderer.Receiver) {
        guard !isRecoveringRenderPipeline,
              let current = renderReceiverStorage as? AVSampleBufferVideoRenderer.Receiver,
              current === receiver else { return }
        isRecoveringRenderPipeline = true
        Task { @MainActor [weak self] in
            await receiver.flush(removingDisplayedImage: false)
            guard let self else { return }
            self.isRecoveringRenderPipeline = false
            guard let current = self.renderReceiverStorage as? AVSampleBufferVideoRenderer.Receiver,
                  current === receiver else { return }
            self.enqueueCurrentFrame()
        }
    }

    private func scheduleFrameRetryIfNeeded(_ retry: Bool) {
        guard !retry else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { [weak self] in
            self?.enqueueCurrentFrame(retry: true)
        }
    }

    private func ensurePixelBufferPool(width: Int, height: Int) -> CVPixelBufferPool? {
        if let pixelBufferPool {
            return pixelBufferPool
        }
        let poolAttrs: [CFString: Any] = [
            kCVPixelBufferPoolMinimumBufferCountKey: 3,
        ]
        let bufferAttrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true,
            kCVPixelBufferIOSurfacePropertiesKey: [:],
        ]
        var pool: CVPixelBufferPool?
        let status = CVPixelBufferPoolCreate(kCFAllocatorDefault, poolAttrs as CFDictionary, bufferAttrs as CFDictionary, &pool)
        guard status == kCVReturnSuccess else { return nil }
        pixelBufferPool = pool
        return pool
    }

    private func renderSampleBuffer(usingRenderSynchronizer: Bool = false) -> CMSampleBuffer? {
        let width = 640
        let height = 224

        let renderKey = RenderCacheKey(
            outcome: outcome,
            stepIndex: stepIndex,
            headline: headline,
            subtitle: subtitle,
            countdownSeconds: countdownSeconds,
            languageCode: L10n.resolvedLanguageCode
        )

        let pb: CVPixelBuffer
        let format: CMVideoFormatDescription

        if renderKey == cachedRenderKey,
           let existingPB = cachedPixelBuffer,
           let existingFormat = cachedFormatDescription {
            pb = existingPB
            format = existingFormat
        } else {
            var pixelBuffer: CVPixelBuffer?
            let status: CVReturn
            if let pool = ensurePixelBufferPool(width: width, height: height) {
                status = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pixelBuffer)
            } else {
                let attrs: [CFString: Any] = [
                    kCVPixelBufferCGImageCompatibilityKey: true,
                    kCVPixelBufferCGBitmapContextCompatibilityKey: true,
                    kCVPixelBufferIOSurfacePropertiesKey: [:],
                ]
                status = CVPixelBufferCreate(
                    kCFAllocatorDefault,
                    width,
                    height,
                    kCVPixelFormatType_32BGRA,
                    attrs as CFDictionary,
                    &pixelBuffer
                )
            }
            guard status == kCVReturnSuccess, let newPB = pixelBuffer else { return nil }

            CVPixelBufferLockBaseAddress(newPB, [])
            let drewSuccessfully: Bool = {
                defer { CVPixelBufferUnlockBaseAddress(newPB, []) }
                guard let base = CVPixelBufferGetBaseAddress(newPB) else { return false }
                let bytesPerRow = CVPixelBufferGetBytesPerRow(newPB)
                let bitmapInfo = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue

                guard let ctx = CGContext(
                    data: base,
                    width: width,
                    height: height,
                    bitsPerComponent: 8,
                    bytesPerRow: bytesPerRow,
                    space: Self.sharedColorSpace,
                    bitmapInfo: bitmapInfo
                ) else { return false }

                // Flip coordinates so UIKit/NSString drawing is upright
                ctx.translateBy(x: 0, y: CGFloat(height))
                ctx.scaleBy(x: 1.0, y: -1.0)

                UIGraphicsPushContext(ctx)
                drawCard(in: CGRect(x: 0, y: 0, width: width, height: height))
                UIGraphicsPopContext()
                return true
            }()
            guard drewSuccessfully else { return nil }

            var formatDesc: CMVideoFormatDescription?
            guard CMVideoFormatDescriptionCreateForImageBuffer(
                allocator: kCFAllocatorDefault,
                imageBuffer: newPB,
                formatDescriptionOut: &formatDesc
            ) == noErr, let newFormat = formatDesc else { return nil }

            cachedRenderKey = renderKey
            cachedPixelBuffer = newPB
            cachedFormatDescription = newFormat
            pb = newPB
            format = newFormat
        }

        frameCounter += 1
        let presentationTime: CMTime
        if usingRenderSynchronizer, let synchronizer = renderSynchronizer {
            // The synchronizer drives the media clock. A frame timestamped in the past (as a plain
            // frame counter would be after a few seconds) is scheduled behind the clock and may
            // never be displayed, leaving the PiP window blank. Keep frames slightly ahead of now.
            presentationTime = CMTimeAdd(synchronizer.currentTime(), CMTime(value: 1, timescale: 10))
        } else {
            presentationTime = CMTime(value: frameCounter, timescale: 30)
        }
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 30),
            presentationTimeStamp: presentationTime,
            decodeTimeStamp: .invalid
        )
        var sampleBuffer: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pb,
            formatDescription: format,
            sampleTiming: &timing,
            sampleBufferOut: &sampleBuffer
        ) == noErr, let sb = sampleBuffer else { return nil }

        // DisplayImmediately must not be combined with an AVSampleBufferRenderSynchronizer; the
        // synchronous timestamp above already schedules the frame for immediate display.
        if !usingRenderSynchronizer,
           let attachments = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: true) as? [NSMutableDictionary],
           let first = attachments.first {
            first[kCMSampleAttachmentKey_DisplayImmediately] = kCFBooleanTrue
        }
        return sb
    }

    private func drawCard(in rect: CGRect) {
        // Dark sleek surface gradient
        let bgColors: [CGColor]
        switch outcome {
        case .inProgress:
            bgColors = [
                UIColor(red: 0.08, green: 0.10, blue: 0.16, alpha: 1).cgColor,
                UIColor(red: 0.05, green: 0.06, blue: 0.11, alpha: 1).cgColor,
            ]
        case .succeeded:
            bgColors = [
                UIColor(red: 0.05, green: 0.22, blue: 0.16, alpha: 1).cgColor,
                UIColor(red: 0.04, green: 0.13, blue: 0.10, alpha: 1).cgColor,
            ]
        case .failed:
            bgColors = [
                UIColor(red: 0.24, green: 0.08, blue: 0.09, alpha: 1).cgColor,
                UIColor(red: 0.14, green: 0.05, blue: 0.06, alpha: 1).cgColor,
            ]
        }

        if let ctx = UIGraphicsGetCurrentContext(),
           let grad = CGGradient(colorsSpace: Self.sharedColorSpace, colors: bgColors as CFArray, locations: [0, 1]) {
            ctx.drawLinearGradient(grad, start: .zero, end: CGPoint(x: rect.maxX, y: rect.maxY), options: [])
        }

        // Top accent bar
        let accentColor: UIColor
        switch outcome {
        case .inProgress:
            accentColor = UIColor(red: 0.30, green: 0.56, blue: 1.0, alpha: 1)
        case .succeeded:
            accentColor = UIColor(red: 0.16, green: 0.82, blue: 0.54, alpha: 1)
        case .failed:
            accentColor = UIColor(red: 0.96, green: 0.34, blue: 0.34, alpha: 1)
        }
        accentColor.setFill()
        UIRectFill(CGRect(x: 0, y: 0, width: rect.width, height: 6))

        let isRTL = L10n.isRTL
        let writingDirection: NSWritingDirection = isRTL ? .rightToLeft : .leftToRight

        // Header badge
        let dotRect = CGRect(x: isRTL ? rect.width - 36 : 24, y: 26, width: 12, height: 12)
        UIBezierPath(ovalIn: dotRect).fill()

        let headerPara = NSMutableParagraphStyle()
        headerPara.alignment = isRTL ? .right : .left
        headerPara.baseWritingDirection = writingDirection
        headerPara.lineBreakMode = .byTruncatingTail

        let headerText = L10n.tr("pip.header") as NSString
        headerText.draw(
            in: CGRect(x: isRTL ? 24 : 46, y: 20, width: rect.width - 70, height: 32),
            withAttributes: [
                .font: UIFont.systemFont(ofSize: 21, weight: .semibold),
                .foregroundColor: UIColor.white.withAlphaComponent(0.88),
                .paragraphStyle: headerPara,
            ]
        )

        // Trailing countdown or step pill
        if outcome == .inProgress {
            let statusBadge = L10n.format("pip.step_badge", stepIndex) as NSString
            let badgePara = NSMutableParagraphStyle()
            badgePara.alignment = isRTL ? .left : .right
            badgePara.baseWritingDirection = writingDirection
            statusBadge.draw(
                in: CGRect(x: 24, y: 22, width: rect.width - 48, height: 30),
                withAttributes: [
                    .font: UIFont.monospacedDigitSystemFont(ofSize: 19, weight: .semibold),
                    .foregroundColor: accentColor,
                    .paragraphStyle: badgePara,
                ]
            )
        }

        // Subtle divider
        UIColor.white.withAlphaComponent(0.12).setFill()
        UIRectFill(CGRect(x: 24, y: 58, width: rect.width - 48, height: 1.5))

        if let secs = countdownSeconds {
            let text = (secs > 0 ? L10n.format("pip.countdown.seconds", secs) : L10n.tr("pip.countdown.now")) as NSString
            let bigPara = NSMutableParagraphStyle()
            bigPara.alignment = .center
            bigPara.baseWritingDirection = writingDirection
            let bigAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.monospacedDigitSystemFont(ofSize: secs > 0 ? 68 : 44, weight: .bold),
                .foregroundColor: secs > 0
                    ? UIColor(red: 1.0, green: 0.80, blue: 0.28, alpha: 1)
                    : UIColor(red: 0.16, green: 0.86, blue: 0.56, alpha: 1),
                .paragraphStyle: bigPara,
            ]
            text.draw(
                in: CGRect(x: 24, y: secs > 0 ? 70 : 84, width: rect.width - 48, height: secs > 0 ? 86 : 64),
                withAttributes: bigAttrs
            )

            let hint = subtitle as NSString
            let hintPara = NSMutableParagraphStyle()
            hintPara.alignment = .center
            hintPara.lineBreakMode = .byWordWrapping
            hintPara.baseWritingDirection = writingDirection
            let hintAttrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 20, weight: .medium),
                .foregroundColor: UIColor.white.withAlphaComponent(0.82),
                .paragraphStyle: hintPara,
            ]
            hint.draw(
                in: CGRect(x: 24, y: 158, width: rect.width - 48, height: 54),
                withAttributes: hintAttrs
            )
        } else {
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineBreakMode = .byTruncatingTail
            paragraph.alignment = isRTL ? .right : .left
            paragraph.baseWritingDirection = writingDirection

            (headline as NSString).draw(
                in: CGRect(x: 24, y: 74, width: rect.width - 48, height: 46),
                withAttributes: [
                    .font: UIFont.systemFont(ofSize: 30, weight: .bold),
                    .foregroundColor: UIColor.white,
                    .paragraphStyle: paragraph,
                ]
            )

            let subPara = NSMutableParagraphStyle()
            subPara.lineSpacing = 4
            subPara.alignment = isRTL ? .right : .left
            subPara.baseWritingDirection = writingDirection
            (subtitle as NSString).draw(
                in: CGRect(x: 24, y: 124, width: rect.width - 48, height: 84),
                withAttributes: [
                    .font: UIFont.systemFont(ofSize: 22, weight: .medium),
                    .foregroundColor: UIColor.white.withAlphaComponent(0.76),
                    .paragraphStyle: subPara,
                ]
            )
        }
    }

    private static func activeKeyWindow() -> UIWindow? {
        let sceneWindows = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
        if let key = sceneWindows.first(where: \.isKeyWindow) {
            return key
        }
        if let first = sceneWindows.first {
            return first
        }
        // Third-party runtimes/loaders (e.g. LiveContainer) may host the guest UI outside the
        // scene list that `connectedScenes` exposes to the guest bundle.
        let legacyWindows = UIApplication.shared.windows
        return legacyWindows.first(where: \.isKeyWindow) ?? legacyWindows.first
    }
}

extension LocationRefreshPresenter: AVPictureInPictureControllerDelegate {
    nonisolated func pictureInPictureControllerWillStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        Task { @MainActor in
            guard pictureInPictureController === self.pipController else { return }
            self.didReceiveWillStart = true
            self.cancelStartRetryTimers()
            NSLog("[Reloc] PiP willStart (attempt #%ld)", self.startAttemptCount)
            self.enqueueCurrentFrame()
        }
    }

    nonisolated func pictureInPictureControllerDidStartPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        Task { @MainActor in
            guard pictureInPictureController === self.pipController else { return }
            self.isStartingPiP = false
            self.didReceiveWillStart = false
            self.wantsAutoStart = false
            self.cancelStartRetryTimers()
            self.unavailableWatchdog?.invalidate()
            self.unavailableWatchdog = nil
            self.isActive = true
            NSLog("[Reloc] PiP didStart (attempt #%ld)", self.startAttemptCount)
            // Moving the layer into the PiP window flushes the renderer; the enqueue path now
            // detects the flush requirement and recovers automatically, but push fresh frames
            // immediately and once more after the transition settles.
            self.enqueueCurrentFrame()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
                self?.enqueueCurrentFrame()
            }
        }
    }

    nonisolated func pictureInPictureControllerDidStopPictureInPicture(_ pictureInPictureController: AVPictureInPictureController) {
        Task { @MainActor in
            guard pictureInPictureController === self.pipController else { return }
            NSLog("[Reloc] PiP didStop")
            self.cleanupControllerResources(stopActivePiP: false)
            self.onGuideClosed?()
        }
    }

    nonisolated func pictureInPictureController(
        _ pictureInPictureController: AVPictureInPictureController,
        restoreUserInterfaceForPictureInPictureStopWithCompletionHandler completionHandler: @escaping (Bool) -> Void
    ) {
        Task { @MainActor in
            if pictureInPictureController === self.pipController {
                self.isStoppingForRestore = true
                self.dismissTimer?.invalidate()
                self.dismissTimer = nil
            }
            // Pass `false` so AVKit fades out the PiP overlay cleanly instead of zooming into
            // the hidden inline `SampleBufferHostView` (which causes a zoom + black flash).
            completionHandler(false)
        }
    }

    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, failedToStartPictureInPictureWithError error: Error) {
        Task { @MainActor in
            guard pictureInPictureController === self.pipController else { return }
            self.isStartingPiP = false
            self.didReceiveWillStart = false
            self.startAttemptTimeoutTimer?.invalidate()
            self.startAttemptTimeoutTimer = nil
            NSLog(
                "[Reloc] PiP failedToStart (attempt #%ld/%ld): %@",
                self.startAttemptCount,
                self.maxStartAttempts,
                String(describing: error)
            )
            if self.wantsAutoStart && !self.isActive {
                if self.startAttemptCount < self.maxStartAttempts {
                    let backoff = min(0.4, 0.2 + 0.05 * Double(max(0, self.startAttemptCount - 1)))
                    self.enqueueCurrentFrame()
                    self.scheduleStartRetry(delay: backoff, reason: "failed_to_start_retry")
                } else {
                    self.reportGuideUnavailable()
                }
            }
        }
    }
}

extension LocationRefreshPresenter: AVPictureInPictureSampleBufferPlaybackDelegate {
    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, setPlaying playing: Bool) {
        Task { @MainActor in
            guard pictureInPictureController === self.pipController, self.outcome == .succeeded else { return }
            self.onFinishedTapAction?()
        }
    }

    nonisolated func pictureInPictureControllerTimeRangeForPlayback(_ pictureInPictureController: AVPictureInPictureController) -> CMTimeRange {
        CMTimeRange(start: .zero, duration: .positiveInfinity)
    }

    nonisolated func pictureInPictureControllerIsPlaybackPaused(_ pictureInPictureController: AVPictureInPictureController) -> Bool {
        false
    }

    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, didTransitionToRenderSize newRenderSize: CMVideoDimensions) {
        Task { @MainActor in
            guard pictureInPictureController === self.pipController else { return }
            self.enqueueCurrentFrame()
        }
    }

    nonisolated func pictureInPictureController(_ pictureInPictureController: AVPictureInPictureController, skipByInterval skipInterval: CMTime, completion completionHandler: @escaping () -> Void) {
        completionHandler()
    }
}

private final class SampleBufferHostView: UIView {
    override class var layerClass: AnyClass {
        AVSampleBufferDisplayLayer.self
    }

    var displayLayer: AVSampleBufferDisplayLayer {
        layer as! AVSampleBufferDisplayLayer
    }
}
