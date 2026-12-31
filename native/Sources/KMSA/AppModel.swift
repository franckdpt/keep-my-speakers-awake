import AppKit
import AVFAudio
import CoreGraphics
import KMSACore
import ServiceManagement

struct OutputChoice: Identifiable, Equatable {
    let uid: String
    let name: String
    let connected: Bool
    var id: String { uid }
}

@MainActor
final class AppModel: NSObject, ObservableObject, AVAudioPlayerDelegate {
    static let outputFilterDefaultsKey = "outputFilter"
    @Published var enabled: Bool {
        didSet {
            guard enabled != oldValue else { return }
            defaults.set(enabled, forKey: "enabled")
            log("settings_changed", ["setting": "enabled", "value": enabled])
            stop()
            nextDue = clock().addingTimeInterval(PlaybackPolicy.interval)
            refresh()
            if enabled && isOutputEligible { play(trigger: .automatic, source: "auto_enabled") }
        }
    }
    @Published var volume: Double {
        didSet { defaults.set(volume, forKey: "volume"); player?.volume = Float(volume)
            log("settings_changed", ["setting": "signalVolume", "value": volume]) }
    }
    let profileID = "sub2"
    @Published var smartMode: Bool {
        didSet { defaults.set(smartMode, forKey: "smartMode"); refresh()
            log("settings_changed", ["setting": "smartMode", "value": smartMode]) }
    }
    @Published private(set) var route = HAL.Route()
    @Published private(set) var outputFilter: OutputFilter
    @Published private(set) var availableOutputs: [HAL.Output] = []
    @Published private(set) var activity = HAL.Activity(known: false, microphoneBusy: false, outputBusy: false)
    @Published private(set) var macOutputVolume: Double?
    @Published private(set) var captureState: CaptureState = .unknown
    @Published private(set) var idleSeconds: TimeInterval?
    @Published private(set) var status = L10n.text(.paused)
    @Published private(set) var playing = false
    @Published private(set) var lastSignal: Date?
    @Published private(set) var nextDue = Date().addingTimeInterval(PlaybackPolicy.interval)
    @Published private(set) var now = Date()
    @Published private(set) var loginEnabled = false
    @Published private(set) var message: String?
    let profiles: [SignalProfile]

    private let diagnostics: DiagnosticLog
    private let clock: () -> Date
    private let readSessionAvailable: () -> Bool
    private let readSessionOnConsole: () -> Bool
    private var lastStateKey = ""
    private var lastHeartbeat = Date.distantPast
    private let defaults: UserDefaults
    private let readRoute: () -> HAL.Route
    private let readOutputs: () -> [HAL.Output]
    private let readAudio: (UInt32) -> HAL.Activity
    private let readOutputVolume: (UInt32) -> Double?
    private let readIdleSeconds: () -> TimeInterval?
    private let makePlayer: (URL) throws -> any SignalPlayer
    private var player: (any SignalPlayer)?
    private var observer: HardwareObserver?
    private var audioObserver: AudioActivityObserver?
    private var timer: Timer?
    private var notifications: [(NotificationCenter, NSObjectProtocol)] = []
    private enum SessionSuspension: Hashable { case systemSleep, inactiveSession }
    private var sessionSuspensions: Set<SessionSuspension> = []
    private var sessionSuspended: Bool { !sessionSuspensions.isEmpty }
    private var screensSleeping = false
    private var screenLocked = false
    private var timingActivity: NSObjectProtocol?
    static let playbackActivityOptions: ProcessInfo.ActivityOptions = .userInitiatedAllowingIdleSystemSleep
    var backgroundTimingActive: Bool { timingActivity != nil }
    private var presenceTracker = PresenceTracker()
    private var pendingPresenceReturn = false

    init(defaults: UserDefaults = .standard,
         diagnostics: DiagnosticLog = .disabled,
         clock: @escaping () -> Date = Date.init,
         readSessionAvailable: (() -> Bool)? = nil,
         readSessionOnConsole: (() -> Bool)? = nil,
         readRoute: @escaping () -> HAL.Route = HAL.route,
         readOutputs: @escaping () -> [HAL.Output] = HAL.externalOutputs,
         readAudio: @escaping (UInt32) -> HAL.Activity = { HAL.activity(output: $0) },
         readOutputVolume: @escaping (UInt32) -> Double? = HAL.outputVolume,
         readIdleSeconds: @escaping () -> TimeInterval? = AppModel.inputIdleSeconds,
         makePlayer: @escaping (URL) throws -> any SignalPlayer = { try AVAudioPlayer(contentsOf: $0) }) {
        self.diagnostics = diagnostics
        self.clock = clock
        self.readSessionAvailable = readSessionAvailable ?? AppModel.consoleSessionAvailable
        // Existing injected session readers remain a hard gate unless a test explicitly
        // models a locked, still-on-console listening session separately.
        self.readSessionOnConsole = readSessionOnConsole ?? readSessionAvailable ?? AppModel.consoleSessionOnConsole
        self.defaults = defaults
        self.readRoute = readRoute
        self.readOutputs = readOutputs
        self.readAudio = readAudio
        self.readOutputVolume = readOutputVolume
        self.readIdleSeconds = readIdleSeconds
        self.makePlayer = makePlayer
        let catalog = Self.resource("profiles", ext: "json")
        profiles = catalog.flatMap { try? Data(contentsOf: $0) }
            .flatMap { try? JSONDecoder().decode([SignalProfile].self, from: $0) }?
            .filter { $0.id == "sub2" && $0.file == "sub2.wav" } ?? []
        enabled = defaults.bool(forKey: "enabled") // Paused for the first launch, while the extension is still installed.
        let storedVolume = defaults.object(forKey: "volume") as? Double ?? 1
        volume = storedVolume.isFinite ? min(1, max(0.05, storedVolume)) : 1
        smartMode = defaults.object(forKey: "smartMode") as? Bool ?? true
        outputFilter = Self.loadOutputFilter(from: defaults)
        defaults.removeObject(forKey: "meetingPause") // Retire the former manual meeting lock.
        super.init()
        loginEnabled = SMAppService.mainApp.status == .enabled
        updateAvailableOutputs()
        log("app_started", ["bundlePath": Bundle.main.bundleURL.path])
        refresh()
        observer = HardwareObserver { [weak self] in
            Task { @MainActor in self?.hardwareChanged() }
        }
        audioObserver = AudioActivityObserver { [weak self] in self?.refresh() }
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        timer?.tolerance = 0.25
        observeWorkspace()
    }

    static func resource(_ name: String, ext: String) -> URL? {
        if Bundle.main.bundleURL.pathExtension == "app" {
            return Bundle.main.url(forResource: name, withExtension: ext, subdirectory: "Signals")
        }
        return Bundle.module.url(forResource: name, withExtension: ext, subdirectory: "Resources")
    }

    nonisolated static func inputIdleSeconds() -> TimeInterval? {
        // Query elapsed input time only; no event tap, keystrokes or mouse coordinates are collected.
        let seconds = CGEventSource.secondsSinceLastEventType(.combinedSessionState,
                                                              eventType: CGEventType(rawValue: UInt32.max)!)
        return seconds.isFinite && seconds >= 0 ? seconds : nil
    }

    var sessionAvailable: Bool {
        consoleSessionAvailable && !screensSleeping && !screenLocked && readSessionAvailable()
    }

    private var consoleSessionAvailable: Bool { !sessionSuspended && readSessionOnConsole() }

    nonisolated static func consoleSessionOnConsole() -> Bool {
        guard let session = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return session[kCGSessionOnConsoleKey as String] as? Bool == true &&
               session[kCGSessionLoginDoneKey as String] as? Bool == true
    }

    nonisolated static func consoleSessionAvailable() -> Bool {
        guard
              let session = CGSessionCopyCurrentDictionary() as? [String: Any],
              session[kCGSessionOnConsoleKey as String] as? Bool == true,
              session[kCGSessionLoginDoneKey as String] as? Bool == true else { return false }
        return session["CGSSessionScreenIsLocked"] as? Bool != true
    }

    static func loadOutputFilter(from defaults: UserDefaults) -> OutputFilter {
        guard let data = defaults.data(forKey: outputFilterDefaultsKey),
              let filter = try? JSONDecoder().decode(OutputFilter.self, from: data) else { return OutputFilter() }
        return filter
    }

    private func persistOutputFilter() {
        if let data = try? JSONEncoder().encode(outputFilter) {
            defaults.set(data, forKey: Self.outputFilterDefaultsKey)
        }
    }

    private func updateAvailableOutputs() {
        let outputs = readOutputs()
        if outputs != availableOutputs { availableOutputs = outputs }
        var updated = outputFilter.normalized()
        var changed = updated != outputFilter

        // Refresh saved names for outputs matched by stable base UID.
        var connectedByCanonical: [String: HAL.Output] = [:]
        for output in outputs {
            let key = OutputFilter.canonicalUID(output.uid)
            if connectedByCanonical[key] == nil { connectedByCanonical[key] = output }
        }
        for uid in updated.outputs.keys {
            guard let output = connectedByCanonical[uid], updated.outputs[uid] != output.name else { continue }
            updated.outputs[uid] = output.name
            changed = true
        }

        // Some devices also change session-specific UID segments on reconnect
        // (USB audio entries do). Re-key a saved selection only when its exact
        // name matches exactly one connected, not-yet-selected output.
        let connectedKeys = Set(connectedByCanonical.keys)
        let missing = updated.outputs
            .filter { !connectedKeys.contains($0.key) }
            .sorted { $0.key < $1.key }
        for (uid, name) in missing {
            guard !name.isEmpty,
                  outputs.filter({ $0.name == name }).count == 1,
                  let target = outputs.first(where: { $0.name == name && updated.outputs[OutputFilter.canonicalUID($0.uid)] == nil })
            else { continue }
            let targetKey = OutputFilter.canonicalUID(target.uid)
            guard !targetKey.isEmpty, updated.outputs[targetKey] == nil else { continue }
            updated.outputs.removeValue(forKey: uid)
            updated.outputs[targetKey] = target.name
            changed = true
        }

        if changed {
            outputFilter = updated
            persistOutputFilter()
        }
    }

    var unavailableOutputText: String {
        L10n.text(route.outputKind == .builtInSpeakers ? .builtInSpeakers : .noExternalOutput)
    }

    var inactiveOutputText: String {
        route.externalOutputUID != nil ? L10n.text(.outputNotActive) : unavailableOutputText
    }

    private func allows(_ candidate: HAL.Route) -> Bool {
        guard let uid = candidate.externalOutputUID else { return false }
        return outputFilter.allows(uid)
    }

    var isOutputEligible: Bool { allows(route) }

    var outputChoices: [OutputChoice] {
        var seen = Set<String>()
        var connected: [OutputChoice] = []
        for output in availableOutputs {
            let uid = OutputFilter.canonicalUID(output.uid)
            guard !uid.isEmpty, seen.insert(uid).inserted else { continue }
            connected.append(OutputChoice(uid: uid, name: output.name, connected: true))
        }
        let disconnected = outputFilter.outputs
            .filter { !seen.contains(OutputFilter.canonicalUID($0.key)) }
            .map { OutputChoice(uid: OutputFilter.canonicalUID($0.key), name: $0.value, connected: false) }
        return (connected + disconnected).sorted { lhs, rhs in
            if lhs.connected != rhs.connected { return lhs.connected }
            let order = lhs.name.localizedCaseInsensitiveCompare(rhs.name)
            return order == .orderedSame ? lhs.uid < rhs.uid : order == .orderedAscending
        }
    }

    func isCurrentOutput(_ output: OutputChoice) -> Bool {
        guard let uid = route.externalOutputUID else { return false }
        return OutputFilter.canonicalUID(uid) == OutputFilter.canonicalUID(output.uid)
    }

    var outputFilterSummary: String {
        let base = L10n.text(outputFilter.mode.text)
        if outputFilter.mode == .only, outputFilter.outputs.isEmpty { return L10n.text(.noOutputsSelected) }
        guard outputFilter.mode != .all, !outputFilter.outputs.isEmpty else { return base }
        return "\(base) (\(outputFilter.outputs.count))"
    }

    func setOutputFilterMode(_ mode: OutputFilterMode) {
        guard mode != outputFilter.mode else { return }
        let wasEligible = isOutputEligible
        var updated = outputFilter
        updated.mode = mode
        outputFilter = updated
        outputFilterChanged(wasEligible: wasEligible, setting: "outputFilterMode", value: mode.rawValue)
    }

    func setOutputSelected(_ output: OutputChoice, _ selected: Bool) {
        let key = OutputFilter.canonicalUID(output.uid)
        guard !key.isEmpty, (outputFilter.outputs[key] != nil) != selected else { return }
        let wasEligible = isOutputEligible
        var updated = outputFilter.normalized()
        if selected { updated.outputs[key] = output.name }
        else { updated.outputs.removeValue(forKey: key) }
        outputFilter = updated
        outputFilterChanged(wasEligible: wasEligible, setting: "selectedOutputs", value: updated.outputs.keys.sorted())
    }

    private func outputFilterChanged(wasEligible: Bool, setting: String, value: Any) {
        persistOutputFilter()
        log("settings_changed", ["setting": setting, "value": value])
        message = nil
        refresh()
        if !wasEligible && isOutputEligible && enabled { nextDue = clock() }
    }

    var block: PlaybackBlock? { block(trigger: .automatic) }
    var canTest: Bool { block(trigger: .manualTest) == nil && !profiles.isEmpty }
    var selectedProfile: SignalProfile? { profiles.first { $0.id == profileID } }
    var isTesting: Bool { playing && currentTrigger == .manualTest }
    var testSecondsRemaining: Int? {
        guard isTesting, let player, player.duration.isFinite, player.currentTime.isFinite,
              player.duration >= 0, player.currentTime >= 0 else { return nil }
        let remaining = ceil(max(0, player.duration - player.currentTime))
        guard remaining.isFinite, remaining < Double(Int.max) else { return nil }
        return Int(remaining)
    }
    var wakeTestTitle: String {
        guard isTesting else { return L10n.text(.testWake) }
        guard let remaining = testSecondsRemaining else { return L10n.text(.stopTest) }
        return "\(L10n.text(.stopTest)) (\(remaining) s)"
    }

    private func block(trigger: PlaybackTrigger) -> PlaybackBlock? {
        PlaybackPolicy.block(enabled: enabled, trigger: trigger,
                             sessionAvailable: consoleSessionAvailable, screenAvailable: sessionAvailable,
                             externalOutputUID: route.externalOutputUID,
                             outputFilter: outputFilter,
                             smartMode: smartMode,
                             activityKnown: activity.known, audioBusy: activity.outputBusy,
                             captureState: captureState,
                             idleSeconds: idleSeconds)
    }

    func hardwareChanged() {
        log("hardware_notification")
        // A notification can concern another device. Refresh stops playback if the selected route or policy changes.
        updateAvailableOutputs()
        refresh()
    }

    func refresh() {
        now = clock()
        let current = readRoute()
        if current != route {
            updateAvailableOutputs()
            log("route_changed", ["device": current.device,
                                  "externalOutputEligible": current.externalOutputUID != nil,
                                  "outputAllowed": current.externalOutputUID.map { outputFilter.allows($0) } ?? false,
                                  "alive": current.alive, "routeError": current.error ?? "none"])
            stop(reason: "route_changed")
            route = current
            message = nil
            // A newly eligible output becomes active on the next tick without a user answer.
            if isOutputEligible { nextDue = now }
        }
        activity = readAudio(route.device)
        macOutputVolume = readOutputVolume(route.device)
        idleSeconds = readIdleSeconds()
        if sessionAvailable {
            if presenceTracker.update(idleSeconds: idleSeconds, at: now) {
                pendingPresenceReturn = true
                log("presence_return_detected")
            }
        } else {
            presenceTracker.suspend(at: now)
            pendingPresenceReturn = false
        }
        captureState = CaptureState.detect(audioKnown: activity.known, microphoneBusy: activity.microphoneBusy)
        if !consoleSessionAvailable || route.externalOutputUID == nil {
            stop(reason: "session_or_route_unavailable")
        } else if !isOutputEligible {
            stop(reason: PlaybackBlock.outputNotActive.rawValue)
        } else if captureState != .clear {
            stop(reason: "microphone_protection") // Active or unknown microphone state also interrupts an explicit test.
        } else if playing && block(trigger: currentTrigger) != nil {
            stop(reason: block(trigger: currentTrigger)?.rawValue ?? "policy_changed")
        }
        if playing { status = L10n.text(.wakePlaying) }
        else if !isOutputEligible { status = inactiveOutputText }
        else if let block { status = Self.label(block) }
        else { status = L10n.text(.ready) }
        if profiles.isEmpty { status = L10n.text(.audioFilesUnavailable) }
        updatePlaybackActivity()
        recordState()
    }

    private var currentTrigger: PlaybackTrigger = .automatic

    func tick() {
        let previous = now
        refresh()
        let returned = pendingPresenceReturn
        pendingPresenceReturn = false
        if returned {
            if smartMode && enabled && isOutputEligible && !playing {
                play(trigger: .automatic, source: "presence_return")
                return
            }
            let reason: String
            if !enabled { reason = "auto_off" }
            else if !smartMode { reason = "smart_off" }
            else if playing { reason = "already_playing" }
            else if route.externalOutputUID == nil { reason = "no_external_output" }
            else { reason = "output_not_active" }
            log("presence_return_skipped", ["reason": reason])
        }
        // Discard stale timers after sleep or a long scheduling stall, never catch up with a sound.
        if now.timeIntervalSince(previous) > 60 {
            nextDue = now.addingTimeInterval(PlaybackPolicy.interval)
            log("timer_gap", ["gapSeconds": now.timeIntervalSince(previous)])
            return
        }
        guard enabled, now >= nextDue, !playing, block == nil else { return }
        nextDue = now.addingTimeInterval(PlaybackPolicy.interval)
        play(trigger: .automatic, source: "scheduled")
    }

    func testSignal() { play(trigger: .manualTest, source: "manual_test") }

    private func play(trigger: PlaybackTrigger, source: String) {
        refresh()
        log("signal_requested", ["source": source])
        if let reason = block(trigger: trigger) {
            log("signal_blocked", ["source": source, "reason": reason.rawValue])
            message = "\(L10n.text(.wakeBlocked)): \(reason == .wrongOutput ? unavailableOutputText : Self.label(reason))"
            return
        }
        guard let profile = selectedProfile,
              let url = Self.resource(profile.file.replacingOccurrences(of: ".wav", with: ""), ext: "wav") else {
            log("signal_failed", ["source": source, "reason": "missing_file"])
            message = L10n.text(.wakeFileMissing)
            return
        }
        stop()
        do {
            let candidate = try makePlayer(url)
            candidate.currentDevice = route.uid // Explicit device binding; never intentionally play on the system fallback.
            candidate.volume = Float(volume)
            candidate.numberOfLoops = 0
            candidate.delegate = self
            guard candidate.prepareToPlay(), candidate.currentDevice == route.uid else {
                log("signal_failed", ["source": source, "reason": "device_binding_or_prepare"])
                message = L10n.text(.outputUnavailable)
                return
            }
            // The output can change while a file is loading. Recheck immediately before starting.
            let fresh = readRoute()
            guard fresh == route, allows(fresh), consoleSessionAvailable else {
                hardwareChanged()
                log("signal_failed", ["source": source, "reason": "route_changed_before_play"])
                message = L10n.text(.routeChanged)
                return
            }
            refresh()
            if let reason = block(trigger: trigger) {
                log("signal_blocked", ["source": source, "reason": reason.rawValue])
                message = "\(L10n.text(.wakeBlocked)): \(reason == .wrongOutput ? unavailableOutputText : Self.label(reason))"
                return
            }
            currentTrigger = trigger
            player = candidate
            guard candidate.play() else {
                log("signal_failed", ["source": source, "reason": "play_returned_false"])
                stop()
                message = L10n.text(.playbackFailed)
                return
            }
            playing = true
            pendingPresenceReturn = false
            lastSignal = clock()
            nextDue = clock().addingTimeInterval(PlaybackPolicy.interval)
            message = nil
            status = L10n.text(.wakePlaying)
            log("signal_started", ["source": source, "profile": profileID])
        } catch {
            let failure = error as NSError
            log("signal_failed", ["source": source, "reason": "player_error",
                                  "errorDomain": failure.domain, "errorCode": failure.code])
            stop()
            message = L10n.text(.playbackFailed)
        }
    }

    func stop(reason: String = "requested") {
        if playing { log("signal_stopped", ["reason": reason, "manualTest": isTesting]) }
        player?.stop()
        player = nil
        playing = false
        currentTrigger = .automatic
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        Task { @MainActor [weak self] in
            guard let self, self.player === player else { return }
            self.log("signal_finished", ["success": flag])
            self.stop(reason: flag ? "completed" : "interrupted")
            if !flag { self.message = L10n.text(.playbackInterrupted) }
            self.refresh()
        }
    }

    func setLoginEnabled(_ value: Bool) {
        do {
            if value { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
            loginEnabled = SMAppService.mainApp.status == .enabled
            if value && !loginEnabled { message = L10n.text(.loginApproval) }
        } catch { message = L10n.text(.loginFailed) }
    }

    private func observeWorkspace() {
        let center = NSWorkspace.shared.notificationCenter
        observe(center, NSWorkspace.willSleepNotification) { [weak self] in self?.suspend(reason: "system_sleep") }
        observe(center, NSWorkspace.didWakeNotification) { [weak self] in self?.resume(reason: "system_wake") }
        observe(center, NSWorkspace.sessionDidResignActiveNotification) { [weak self] in self?.setSessionActive(false) }
        observe(center, NSWorkspace.sessionDidBecomeActiveNotification) { [weak self] in self?.setSessionActive(true) }
        observe(center, NSWorkspace.screensDidSleepNotification) { [weak self] in self?.setScreensSleeping(true) }
        observe(center, NSWorkspace.screensDidWakeNotification) { [weak self] in self?.setScreensSleeping(false) }
        observe(NotificationCenter.default, NSApplication.willTerminateNotification) { [weak self] in
            self?.log("app_terminating")
            self?.diagnostics.flush()
        }
        let distributed = DistributedNotificationCenter.default()
        observe(distributed, Notification.Name("com.apple.screenIsLocked")) { [weak self] in self?.setScreenLocked(true) }
        observe(distributed, Notification.Name("com.apple.screenIsUnlocked")) { [weak self] in self?.setScreenLocked(false) }
    }

    private func observe(_ center: NotificationCenter, _ name: Notification.Name, _ action: @escaping @MainActor () -> Void) {
        let token = center.addObserver(forName: name, object: nil, queue: .main) { _ in
            Task { @MainActor in action() }
        }
        notifications.append((center, token))
    }

    func suspend(reason: String = "session_suspended") {
        presenceTracker.suspend(at: clock())
        sessionSuspensions.insert(.systemSleep)
        log("session_suspended", ["notification": reason])
        stop(reason: reason)
        refresh()
    }

    func resume(reason: String = "session_resumed") {
        sessionSuspensions.remove(.systemSleep)
        log("session_resumed", ["notification": reason])
        nextDue = clock().addingTimeInterval(PlaybackPolicy.interval)
        refresh()
    }

    func setSessionActive(_ active: Bool) {
        if active {
            guard sessionSuspensions.remove(.inactiveSession) != nil else { return }
        } else {
            guard sessionSuspensions.insert(.inactiveSession).inserted else { return }
            presenceTracker.suspend(at: clock())
        }
        nextDue = clock().addingTimeInterval(PlaybackPolicy.interval)
        refresh()
        log(active ? "session_activated" : "session_deactivated")
    }

    func setScreensSleeping(_ sleeping: Bool) {
        guard screensSleeping != sleeping else { return }
        screensSleeping = sleeping
        if sleeping { presenceTracker.suspend(at: clock()) }
        refresh() // Preserve the existing schedule and a signal already accompanying music.
        log(sleeping ? "screens_sleeping" : "screens_awake")
    }

    func setScreenLocked(_ locked: Bool) {
        guard screenLocked != locked else { return }
        screenLocked = locked
        if locked { presenceTracker.suspend(at: clock()) }
        refresh()
        log(locked ? "screen_locked" : "screen_unlocked")
    }

    private func updatePlaybackActivity() {
        // Keep our timer responsive during a listening session, even with no visible
        // window. This does not prevent display sleep or real system sleep.
        let needed = enabled && smartMode && consoleSessionAvailable && isOutputEligible &&
                     activity.known && activity.outputBusy
        if needed && timingActivity == nil {
            timingActivity = ProcessInfo.processInfo.beginActivity(options: Self.playbackActivityOptions,
                                                                  reason: "Maintain speaker wake-up timing during audio playback")
        } else if !needed, let token = timingActivity {
            ProcessInfo.processInfo.endActivity(token)
            timingActivity = nil
        }
    }

    deinit {
        if let token = timingActivity { ProcessInfo.processInfo.endActivity(token) }
    }

    private func log(_ event: String, _ extra: [String: Any] = [:]) {
        var fields: [String: Any] = [
            "enabled": enabled, "smartMode": smartMode, "playing": playing,
            "sessionAvailable": sessionAvailable, "sessionSuspended": sessionSuspended,
            "sessionOnConsole": readSessionOnConsole(), "screensSleeping": screensSleeping,
            "screenLocked": screenLocked, "backgroundTimingActive": backgroundTimingActive,
            "externalOutputEligible": route.externalOutputUID != nil,
            "outputAllowed": isOutputEligible, "outputFilterMode": outputFilter.mode.rawValue,
            "selectedOutputCount": outputFilter.outputs.count, "device": route.device,
            "activityKnown": activity.known, "microphoneBusy": activity.microphoneBusy,
            "outputBusy": activity.outputBusy, "signalVolume": volume,
            "macOutputVolume": macOutputVolume as Any? ?? NSNull(),
            "idleSeconds": idleSeconds as Any? ?? NSNull(),
            "block": block?.rawValue ?? "none",
            "secondsUntilDue": nextDue.timeIntervalSince(now),
            "lastSignal": lastSignal.map { ISO8601DateFormatter().string(from: $0) } as Any? ?? NSNull(),
        ]
        fields.merge(extra) { _, new in new }
        diagnostics.record(event, fields: fields)
    }

    private func recordState() {
        let key = "\(enabled)|\(smartMode)|\(sessionAvailable)|\(route.device)|\(route.externalOutputUID != nil)|\(outputFilter.mode.rawValue)|\(isOutputEligible)|\(activity.known)|\(activity.microphoneBusy)|\(activity.outputBusy)|\(macOutputVolume.map { Int(($0 * 1000).rounded()) } ?? -1)|\(block?.rawValue ?? "none")|\(playing)"
        if key != lastStateKey {
            lastStateKey = key
            log("state_changed")
        }
        if now.timeIntervalSince(lastHeartbeat) >= 60 {
            lastHeartbeat = now
            log("heartbeat")
        }
    }

    static func label(_ reason: PlaybackBlock) -> String {
        switch reason {
        case .paused: return L10n.text(.autoPaused)
        case .unavailableSession: return L10n.text(.sessionUnavailable)
        case .wrongOutput: return L10n.text(.noExternalOutput)
        case .outputNotActive: return L10n.text(.outputNotActive)
        case .unknownActivity: return L10n.text(.unknownAudio)
        case .microphoneInUse: return L10n.text(.microphoneInUse)
        case .unknownCapture: return L10n.text(.unknownMicrophone)
        case .inactive: return L10n.text(.inactive)
        }
    }
}
