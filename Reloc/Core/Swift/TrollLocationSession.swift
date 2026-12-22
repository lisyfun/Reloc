import Foundation

/// Shared runtime interface implemented by both `AccessoryLocationSession` (CoreAccessories iAP2)
/// and `TrollLocationSession` (TrollStore native `CLSimulationManager`).
public protocol LocationInjectionSession: AnyObject {
    var id: UUID { get }
    var locationBox: LiveLocationBox { get }

    func currentComparisonLocation() -> TargetLocation
    func isTrajectoryWaitingForLock() -> Bool
    func markCoreLocationConfirmed(_ confirmed: Bool)
    func setTrajectoryPaused(_ paused: Bool)
    func setTrajectorySpeed(_ mps: Double)
    func setTrajectoryPreset(_ preset: RouteTransportPreset)
    func setTrajectoryLoopMode(_ mode: RouteLoopMode)
    func setTrajectoryRealisticMotion(_ enabled: Bool)
    func setTrajectoryBriefStops(_ enabled: Bool)
    func setJoystickVector(magnitude: Double, headingDegrees: Double?)
    func setJoystickSpeed(_ mps: Double)
    func setJoystickCruiseLocked(_ locked: Bool)
    func updateJoystickAltitude(_ altitude: Double)
    func setMicroJitterEnabled(_ enabled: Bool)
    func setFallbackRealLocation(_ location: TargetLocation?)
    func triggerFastBurst(seconds: TimeInterval)
    func notifyLocationUpdated(resetKalman: Bool, burstSeconds: TimeInterval)
    func requestLinkReconnect(reason: String)
    func wakeForImmediateReconnect()
    func stop()
}

extension AccessoryLocationSession: LocationInjectionSession {}

/// Native TrollStore location simulation session backed by iOS `CLSimulationManager`.
/// Provides instantaneous global coordinate switching, zero >15 km `CLNmeaScreener` snapback,
/// no MFi certificate requirement, and full support for fixed pins, trajectories, and 360° joystick.
public final class TrollLocationSession: LocationInjectionSession {
    public typealias EventCallback = @Sendable (ProtocolEvent) -> Void
    public typealias SnapshotCallback = @Sendable (SessionSnapshot) -> Void

    public let id: UUID
    public let locationBox: LiveLocationBox

    private let queue = DispatchQueue(label: "com.reloc.trollsim.session", qos: .userInitiated)
    private let stateLock = NSLock()
    private let wakeCondition = NSCondition()
    private var cancelled = false
    private var wakeRequested = false
    private var microJitterEnabled = false

    private let trajectoryDriver: TrajectoryDriver?
    private let joystickDriver: JoystickDriver?
    private let onEvent: EventCallback
    private let onSnapshot: SnapshotCallback
    private let onTrajectoryProgress: (@Sendable (TrajectoryProgress) -> Void)?
    private let onJoystickProgress: (@Sendable (JoystickProgress) -> Void)?
    private let onActivated: (@Sendable () -> Void)?

    public init(
        id: UUID = UUID(),
        initialLocation: TargetLocation,
        microJitterEnabled: Bool = false,
        trajectoryDriver: TrajectoryDriver? = nil,
        joystickDriver: JoystickDriver? = nil,
        onEvent: @escaping EventCallback,
        onSnapshot: @escaping SnapshotCallback,
        onTrajectoryProgress: (@Sendable (TrajectoryProgress) -> Void)? = nil,
        onJoystickProgress: (@Sendable (JoystickProgress) -> Void)? = nil,
        onActivated: (@Sendable () -> Void)? = nil
    ) {
        self.id = id
        self.locationBox = LiveLocationBox(initialLocation)
        self.microJitterEnabled = microJitterEnabled
        self.trajectoryDriver = trajectoryDriver
        self.joystickDriver = joystickDriver
        self.onEvent = onEvent
        self.onSnapshot = onSnapshot
        self.onTrajectoryProgress = onTrajectoryProgress
        self.onJoystickProgress = onJoystickProgress
        self.onActivated = onActivated
    }

    private static var monotonicNow: TimeInterval {
        ProcessInfo.processInfo.systemUptime
    }

    public func currentComparisonLocation() -> TargetLocation {
        trajectoryDriver?.currentTargetLocation()
            ?? joystickDriver?.currentTargetLocation()
            ?? locationBox.get()
    }

    public func isTrajectoryWaitingForLock() -> Bool {
        false
    }

    public func markCoreLocationConfirmed(_ confirmed: Bool) {
        _ = confirmed
    }

    public func setTrajectoryPaused(_ paused: Bool) {
        trajectoryDriver?.setPaused(paused)
        nudge()
    }

    public func setTrajectorySpeed(_ mps: Double) {
        trajectoryDriver?.setTargetSpeed(mps)
    }

    public func setTrajectoryPreset(_ preset: RouteTransportPreset) {
        trajectoryDriver?.setPreset(preset)
    }

    public func setTrajectoryLoopMode(_ mode: RouteLoopMode) {
        trajectoryDriver?.setLoopMode(mode)
    }

    public func setTrajectoryRealisticMotion(_ enabled: Bool) {
        trajectoryDriver?.setRealisticMotionEnabled(enabled)
        joystickDriver?.setRealisticMotionEnabled(enabled)
    }

    public func setTrajectoryBriefStops(_ enabled: Bool) {
        trajectoryDriver?.setBriefStopsEnabled(enabled)
    }

    public func setJoystickVector(magnitude: Double, headingDegrees: Double?) {
        let shouldNudge = joystickDriver?.setInput(magnitude: magnitude, headingDegrees: headingDegrees) ?? false
        if shouldNudge {
            nudge()
        }
    }

    public func setJoystickSpeed(_ mps: Double) {
        joystickDriver?.setMaxSpeed(mps)
    }

    public func setJoystickCruiseLocked(_ locked: Bool) {
        joystickDriver?.setCruiseLocked(locked)
        nudge()
    }

    public func updateJoystickAltitude(_ altitude: Double) {
        joystickDriver?.updateAltitude(altitude)
        nudge()
    }

    public func setMicroJitterEnabled(_ enabled: Bool) {
        stateLock.lock()
        microJitterEnabled = enabled
        stateLock.unlock()
        nudge()
    }

    public func setFallbackRealLocation(_ location: TargetLocation?) {
        _ = location
    }

    public func triggerFastBurst(seconds: TimeInterval) {
        _ = seconds
        nudge()
    }

    public func notifyLocationUpdated(resetKalman: Bool, burstSeconds: TimeInterval) {
        _ = resetKalman
        _ = burstSeconds
        nudge()
    }

    public func requestLinkReconnect(reason: String) {
        emitEvent("trollstore_reapply_requested", details: ["reason": reason])
        nudge()
    }

    public func wakeForImmediateReconnect() {
        nudge()
    }

    public func start(configuration: SessionConfiguration) {
        stateLock.lock()
        cancelled = false
        stateLock.unlock()

        queue.async { [weak self] in
            self?.runLoop(configuration: configuration)
        }
    }

    public func stop() {
        stateLock.lock()
        cancelled = true
        stateLock.unlock()
        nudge()
    }

    private func isCancelled() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return cancelled
    }

    private func isMicroJitterEnabled() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return microJitterEnabled
    }

    private func nudge() {
        wakeCondition.lock()
        wakeRequested = true
        wakeCondition.broadcast()
        wakeCondition.unlock()
    }

    private func waitCancellable(seconds: TimeInterval, wallDeadline: Date?) {
        var targetDate = Date().addingTimeInterval(max(0.05, seconds))
        if let wallDeadline, wallDeadline < targetDate {
            targetDate = wallDeadline
        }
        wakeCondition.lock()
        defer { wakeCondition.unlock() }
        while !isCancelled() && !wakeRequested {
            if Date() >= targetDate { break }
            _ = wakeCondition.wait(until: targetDate)
        }
        wakeRequested = false
    }

    private func emitEvent(_ name: String, details: [String: Any] = [:], isError: Bool = false) {
        var payload = details
        payload["event"] = name
        let detailText: String
        if let jsonData = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]),
           let str = String(data: jsonData, encoding: .utf8) {
            detailText = str
        } else {
            detailText = "{\"event\":\"\(name)\"}"
        }
        onEvent(ProtocolEvent(name: name, detail: detailText, isError: isError))
    }

    private func runLoop(configuration: SessionConfiguration) {
        let simulator = RLTrollLocationSimulator.shared()
        let wallDeadline = configuration.durationSeconds > 0
            ? Date().addingTimeInterval(configuration.durationSeconds)
            : nil

        var snapshot = SessionSnapshot()
        snapshot.isRunning = true
        snapshot.mode = configuration.mode
        onSnapshot(snapshot)

        // Release start locks immediately — CLSimulationManager needs no accessory handshake or GPS warmup.
        let now0 = Self.monotonicNow
        trajectoryDriver?.releaseStartLock(atMonotonicTime: now0)
        joystickDriver?.releaseStartLock(atMonotonicTime: now0)

        let initialTarget: TargetLocation
        if let driver = trajectoryDriver {
            let step = driver.advance(toMonotonicTime: now0, stationaryJitter: false)
            initialTarget = step.location
            locationBox.set(initialTarget)
            onTrajectoryProgress?(step.progress)
        } else if let joy = joystickDriver {
            let step = joy.advance(toMonotonicTime: now0, stationaryJitter: false)
            initialTarget = step.location
            locationBox.set(initialTarget)
            onJoystickProgress?(step.progress)
        } else {
            initialTarget = locationBox.get()
        }

        do {
            try simulator.startSimulation(
                withLatitude: initialTarget.latitude,
                longitude: initialTarget.longitude,
                altitude: initialTarget.altitude,
                horizontalAccuracy: 5.0,
                verticalAccuracy: 4.0,
                speedMps: initialTarget.speedKnots / RouteGeometry.mpsToKnots,
                courseDegrees: initialTarget.courseDegrees
            )
        } catch {
            let detail = error.localizedDescription
            emitEvent("trollstore_simulation_error", details: ["detail": detail], isError: true)
            snapshot.lastError = detail
            snapshot.isRunning = false
            onSnapshot(snapshot)
            return
        }

        snapshot.linkReady = true
        snapshot.identified = true
        snapshot.authenticated = true
        snapshot.activeSentences = [1, 2]
        snapshot.packetsAcknowledged = 1
        snapshot.lastError = nil
        onSnapshot(snapshot)
        emitEvent("trollstore_simulation_started", details: [
            "lat": String(format: "%.6f", initialTarget.latitude),
            "lon": String(format: "%.6f", initialTarget.longitude),
            "alt": String(format: "%.1f", initialTarget.altitude),
        ])
        onActivated?()

        var lastPushedLocation = initialTarget

        while !isCancelled() {
            if let wallDeadline, Date() >= wallDeadline {
                break
            }

            let tickInterval: TimeInterval
            if let joy = joystickDriver {
                tickInterval = joy.isActivelyMoving() ? 0.35 : min(configuration.intervalSeconds, 1.0)
            } else if trajectoryDriver != nil {
                tickInterval = min(configuration.intervalSeconds, 0.8)
            } else if isMicroJitterEnabled() {
                tickInterval = max(1.0, configuration.intervalSeconds)
            } else {
                // Static location without micro-jitter: CLSimulationManager persists in locationd;
                // wake only on hot coordinate update, duration deadline, or cancellation.
                tickInterval = 5.0
            }

            waitCancellable(seconds: tickInterval, wallDeadline: wallDeadline)
            if isCancelled() { break }
            if let wallDeadline, Date() >= wallDeadline { break }

            let tickNow = Self.monotonicNow
            let jitter = isMicroJitterEnabled()
            var nextTarget: TargetLocation
            var shouldPush = false

            if let driver = trajectoryDriver {
                let step = driver.advance(toMonotonicTime: tickNow, stationaryJitter: jitter)
                nextTarget = step.location
                locationBox.set(nextTarget)
                onTrajectoryProgress?(step.progress)
                shouldPush = true
            } else if let joy = joystickDriver {
                let step = joy.advance(toMonotonicTime: tickNow, stationaryJitter: jitter)
                nextTarget = step.location
                locationBox.set(nextTarget)
                onJoystickProgress?(step.progress)
                shouldPush = true
            } else {
                let base = locationBox.get()
                if jitter {
                    nextTarget = CoordinateTransform.applyMicroJitter(to: base)
                    shouldPush = true
                } else {
                    nextTarget = base
                    let moved = abs(nextTarget.latitude - lastPushedLocation.latitude) > 1e-8
                        || abs(nextTarget.longitude - lastPushedLocation.longitude) > 1e-8
                        || abs(nextTarget.altitude - lastPushedLocation.altitude) > 0.05
                    shouldPush = moved
                }
            }

            guard shouldPush else { continue }

            do {
                let hAcc = jitter ? Double.random(in: 3.5...7.5) : 5.0
                let vAcc = jitter ? Double.random(in: 3.0...6.0) : 4.0
                try simulator.updateSimulation(
                    withLatitude: nextTarget.latitude,
                    longitude: nextTarget.longitude,
                    altitude: nextTarget.altitude,
                    horizontalAccuracy: hAcc,
                    verticalAccuracy: vAcc,
                    speedMps: nextTarget.speedKnots / RouteGeometry.mpsToKnots,
                    courseDegrees: nextTarget.courseDegrees
                )
                lastPushedLocation = nextTarget
                snapshot.packetsAcknowledged += 1
                snapshot.lastError = nil
                if snapshot.packetsAcknowledged <= 3 || snapshot.packetsAcknowledged % 15 == 0 {
                    onSnapshot(snapshot)
                }
                if snapshot.packetsAcknowledged == 2 || snapshot.packetsAcknowledged % 60 == 0 {
                    emitEvent("trollstore_location_updated", details: [
                        "count": snapshot.packetsAcknowledged,
                        "lat": String(format: "%.6f", nextTarget.latitude),
                        "lon": String(format: "%.6f", nextTarget.longitude),
                        "alt": String(format: "%.1f", nextTarget.altitude),
                        "spd_mps": String(format: "%.2f", nextTarget.speedKnots / RouteGeometry.mpsToKnots),
                        "crs": String(format: "%.1f", nextTarget.courseDegrees),
                    ])
                }
            } catch {
                emitEvent("trollstore_simulation_error", details: ["detail": error.localizedDescription], isError: true)
            }
        }

        do {
            try simulator.stopSimulation()
            emitEvent("trollstore_simulation_stopped", details: [
                "updates_applied": snapshot.packetsAcknowledged,
            ])
        } catch {
            emitEvent("trollstore_stop_error", details: ["detail": error.localizedDescription], isError: true)
        }

        snapshot.isRunning = false
        snapshot.activeSentences = []
        onSnapshot(snapshot)
    }
}
