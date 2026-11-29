import AppKit

/// Coordinates Apple Music process lifecycle, log monitoring, retry recovery, and Core Audio switching.
/// Automatic recovery retries up to 3 times with exponential backoff; manual restart attempts once and alerts on failure.
@MainActor
final class MusicController {
    private static let maxAutoRetries = 3

    private(set) var playback = MusicPlayback()
    private(set) var monitorFailed = false

    var onStateChanged: (() -> Void)?
    var onManualRestartFailed: ((String) -> Void)?

    var outputDeviceName: String? { output.deviceName }
    var outputDevices: [AudioOutputDevice] { output.devices }
    var outputDevicesError: String? { output.devicesError }

    /// Precedence: monitor failure > Bluetooth output warning > transient switch/lifecycle message.
    var displayMessage: String? {
        if monitorFailed { return message }
        if output.isBluetoothOutput { return String(localized: "BT unsupported") }
        return message
    }

    func selectOutputDevice(_ device: AudioOutputDevice) {
        do {
            try output.selectDevice(device.id)
        } catch {
            if !monitorFailed {
                message = error.localizedDescription
            }
            MusicDiagnostics.log("OUTPUT_SELECT_FAILED", "device=\(device.id); \(error)")
            notifyStateChanged()
        }
    }

    func restartLogMonitorManually() {
        updateMusicProcess()
        guard let pid = musicPID, !isManualRetry else { return }
        MusicDiagnostics.log("MONITOR_MANUAL_RESTART", "Manual single-attempt restart for Music pid=\(pid)")
        retryTask?.cancel()
        retryTask = nil
        stabilityTask?.cancel()
        stabilityTask = nil
        switchTask?.cancel()
        switchTask = nil
        monitor.stop()
        tracker.reset()
        playback = tracker.playback
        ready = false
        lastRequest = nil
        isManualRetry = true
        monitorFailed = false
        message = String(localized: "Loading…")
        notifyStateChanged()
        monitor.start(processID: pid)
    }

    private var tracker = MusicLogTracker()
    private let monitor = MusicLogMonitor()
    private let output = AudioOutput()
    private var message: String? = String(localized: "Loading…")
    private var ready = false
    private var switchTask: Task<Void, Never>?
    private var retryTask: Task<Void, Never>?
    private var stabilityTask: Task<Void, Never>?
    private var lastRequest: MusicPlayback?
    private var observers: [NSObjectProtocol] = []
    private var musicPID: Int32?
    private var autoRetryCount = 0
    private var isManualRetry = false

    func start() {
        MusicDiagnostics.log("APP_START", "Menu-bar controller starting")
        monitor.onEntry = { [weak self] entry, historical in
            guard let self, entry.processID == self.musicPID else { return }
            self.tracker.consume(entry, historical: historical)
            if self.ready { self.refresh() }
        }
        monitor.onReady = { [weak self] entries in
            guard let self else { return }
            self.tracker.restoreStartupState(from: entries)
            MusicDiagnostics.log("READY", "15m history complete; state=\(self.tracker.playback.state) item=\(self.tracker.playback.item ?? "nil") format=\(MusicDiagnostics.describe(self.tracker.playback.format))")
            self.ready = true
            self.monitorFailed = false
            self.message = nil
            self.scheduleStabilityReset()
            self.refresh()
        }
        monitor.onError = { [weak self] error in
            self?.handleMonitorError(error)
        }
        output.onStateChanged = { [weak self] defaultDeviceChanged in
            guard let self else { return }
            if defaultDeviceChanged {
                MusicDiagnostics.log("OUTPUT_CHANGED", "Default output device changed; cancel/re-evaluate current request")
                self.lastRequest = nil
                if !self.ready, self.musicPID == nil, !self.monitorFailed {
                    self.message = String(localized: "Not running")
                }
                self.refresh()
            } else {
                self.notifyStateChanged()
            }
        }
        output.start()
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor [weak self] in self?.updateMusicProcess() }
            })
        }
        observers.append(center.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor [weak self] in self?.handleSystemWake() }
        })
        updateMusicProcess()
    }

    func stop() {
        MusicDiagnostics.log("APP_STOP", "Stopping log monitor and pending device operation")
        retryTask?.cancel()
        retryTask = nil
        stabilityTask?.cancel()
        stabilityTask = nil
        switchTask?.cancel()
        switchTask = nil
        monitor.stop()
        output.stop()
        for observer in observers { NSWorkspace.shared.notificationCenter.removeObserver(observer) }
        observers.removeAll()
    }

    private func currentMusicPID() -> Int32? {
        NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Music")
            .first(where: { !$0.isTerminated })?.processIdentifier
    }

    /// Refreshes devices and restarts log monitoring after sleep so a wedged `log stream` cannot hang silently.
    private func handleSystemWake() {
        MusicDiagnostics.log("SYSTEM_WAKE", "System woke; refreshing audio devices and Music log monitor")
        output.refreshDevices()
        updateMusicProcess()
        guard let pid = musicPID, !monitorFailed, retryTask == nil, !isManualRetry else {
            notifyStateChanged()
            return
        }
        stabilityTask?.cancel()
        stabilityTask = nil
        switchTask?.cancel()
        switchTask = nil
        monitor.stop()
        tracker.reset()
        playback = tracker.playback
        ready = false
        lastRequest = nil
        autoRetryCount = 0
        message = String(localized: "Loading…")
        notifyStateChanged()
        monitor.start(processID: pid)
    }

    private func handleMonitorError(_ error: String) {
        MusicDiagnostics.log("ERROR", error)
        // If Music just exited, let normal process termination handling take over without retrying.
        if currentMusicPID() != musicPID {
            updateMusicProcess()
            return
        }
        switchTask?.cancel()
        switchTask = nil
        retryTask?.cancel()
        retryTask = nil
        stabilityTask?.cancel()
        stabilityTask = nil
        monitor.stop()
        ready = false
        tracker.reset()
        playback = MusicPlayback()
        lastRequest = nil

        if isManualRetry {
            isManualRetry = false
            monitorFailed = true
            message = error
            notifyStateChanged()
            onManualRestartFailed?(error)
            return
        }

        if autoRetryCount < Self.maxAutoRetries, let pid = musicPID {
            autoRetryCount += 1
            let attempt = autoRetryCount
            let delaySeconds = 1 << (attempt - 1)
            monitorFailed = false
            message = String(localized: "Loading…")
            MusicDiagnostics.log("MONITOR_RETRY", "Scheduling auto-retry \(attempt)/\(Self.maxAutoRetries) in \(delaySeconds)s for pid=\(pid)")
            notifyStateChanged()
            retryTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(delaySeconds))
                guard !Task.isCancelled, let self else { return }
                self.retryTask = nil
                guard self.musicPID == pid, self.currentMusicPID() == pid else {
                    self.updateMusicProcess()
                    return
                }
                MusicDiagnostics.log("MONITOR_RETRY_START", "Executing auto-retry \(attempt)/\(Self.maxAutoRetries) for pid=\(pid)")
                self.monitor.start(processID: pid)
            }
            return
        }

        monitorFailed = true
        message = error
        MusicDiagnostics.log("MONITOR_EXHAUSTED", "Auto-retries exhausted (\(Self.maxAutoRetries)); awaiting manual restart")
        notifyStateChanged()
    }

    private func updateMusicProcess() {
        let pid = currentMusicPID()
        guard pid != musicPID || (pid == nil && playback.state != .stopped) else { return }
        MusicDiagnostics.log("MUSIC_PROCESS", "pid=\(musicPID.map(String.init) ?? "none") → \(pid.map(String.init) ?? "none")")
        musicPID = pid
        retryTask?.cancel()
        retryTask = nil
        stabilityTask?.cancel()
        stabilityTask = nil
        switchTask?.cancel()
        switchTask = nil
        monitor.stop()
        tracker.reset()
        playback = tracker.playback
        ready = false
        lastRequest = nil
        autoRetryCount = 0
        isManualRetry = false
        monitorFailed = false
        guard let pid else {
            playback.state = .stopped
            message = String(localized: "Not running")
            notifyStateChanged()
            return
        }
        message = String(localized: "Loading…")
        notifyStateChanged()
        monitor.start(processID: pid)
    }

    private func refresh() {
        playback = tracker.playback
        guard ready else {
            notifyStateChanged()
            return
        }
        if output.isBluetoothOutput {
            switchTask?.cancel()
            switchTask = nil
            lastRequest = nil
            message = nil
            notifyStateChanged()
            return
        }
        guard playback.isPlaying, let format = playback.format else {
            switchTask?.cancel()
            switchTask = nil
            lastRequest = nil
            message = nil
            notifyStateChanged()
            return
        }
        guard playback != lastRequest else {
            notifyStateChanged()
            return
        }
        switchTask?.cancel()
        let request = playback
        lastRequest = request
        MusicDiagnostics.log("SWITCH_REQUEST", "item=\(request.item ?? "nil") revision=\(request.revision) target=\(MusicDiagnostics.describe(format))")
        message = String(localized: "Switching…")
        notifyStateChanged()
        switchTask = Task { [weak self] in
            guard let self else { return }
            do {
                let applied = try await self.output.apply(format)
                try Task.checkCancellation()
                guard self.playback == request else { return }
                MusicDiagnostics.log("SWITCH_VERIFIED", "item=\(request.item ?? "nil") revision=\(request.revision) actual=\(MusicDiagnostics.describe(applied))")
                self.message = nil
                self.notifyStateChanged()
            } catch is CancellationError {
                MusicDiagnostics.log("SWITCH_CANCELLED", "item=\(request.item ?? "nil") revision=\(request.revision)")
                // A new item, pause, or output device now owns the pending work.
            } catch {
                guard !Task.isCancelled, self.playback == request else { return }
                MusicDiagnostics.log("SWITCH_FAILED", "item=\(request.item ?? "nil") revision=\(request.revision) error=\(error)")
                self.message = error.localizedDescription
                self.notifyStateChanged()
            }
        }
    }

    /// Resets retry counters only after the live stream stays healthy, preventing infinite retry loops
    /// when `log show` succeeds immediately before `log stream` crashes.
    private func scheduleStabilityReset() {
        stabilityTask?.cancel()
        stabilityTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled, let self, self.ready, !self.monitorFailed else { return }
            self.stabilityTask = nil
            self.autoRetryCount = 0
            self.isManualRetry = false
        }
    }

    private func notifyStateChanged() {
        onStateChanged?()
    }
}
