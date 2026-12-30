import AVFoundation
import CoreImage
import CyanBridgeShared
import Foundation
import Network
import UIKit

/// Steady-state Muse Gadget session: fetch_vms -> WSS -> Noise XX ->
/// control stream -> link.register -> invokes + chat/subscribe/TTS.
/// On-demand connect with backoff; endpoint route remains the fallback.
///
/// Background persistence (Joey, Dec 29): while the session is wanted, a
/// silent looping audio player holds the process under the declared
/// `audio` background mode, so the WSS session, ping timer, reconnect
/// loop, and invokes survive backgrounding / pocket / lock screen.
/// Connect intent persists across launches and auto-resumes; returning
/// to foreground after a long suspension forces a fresh socket instead
/// instead of trusting a half-open one. iOS can still kill the app under memory
/// pressure or if Joey force-quits it; nothing here can prevent that.
///
/// Dec 30 root cause: every glasses.speak ended with the Kotlin speech
/// path calling releaseAudioSession() -> setActive(false) + category
/// Ambient, which silently disqualifies the silent player from the
/// `audio` background mode. Nothing restarted it, so iOS suspended the
/// app minutes after each speak (locked speak 00:03 worked, offline by
/// 00:09; same 04:22 -> 04:26). A 5s watchdog now reasserts the
/// keep-alive whenever category/player/session drift, route-change /
/// interruption / media-reset observers reassert immediately, ping
/// pongs + inbound traffic feed a staleness check, NWPathMonitor
/// shortens reconnects after network/hotspot switches, and the log
/// tail persists across launches so a kill leaves evidence.
final class LinkSession: NSObject, ObservableObject {
    static let shared = LinkSession()

    @Published var connected = false
    @Published var registered = false
    @Published var log: [String] = []
    @Published var useSdkRoute = UserDefaults.standard.bool(forKey: "museGadgetUseSdk") {
        didSet { UserDefaults.standard.set(useSdkRoute, forKey: "museGadgetUseSdk") }
    }
    /// Silent-audio keep-alive while connected. Default on; Joey can
    /// turn it off in the panel to trade background reach for battery.
    @Published var backgroundPersistence: Bool =
        UserDefaults.standard.object(forKey: "museGadgetBackgroundPersistence") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(backgroundPersistence, forKey: "museGadgetBackgroundPersistence")
            if backgroundPersistence {
                if wantConnected { startKeepAlive() }
            } else {
                stopKeepAlive()
            }
        }
    }
    @Published var keepAliveActive = false
    /// Screenshot-able one-block health summary, refreshed by watchdog.
    @Published var diagnostics = "diagnostics pending"

    private var task: URLSessionWebSocketTask?
    private var noise: NoiseXX?
    private var assembler = TransportFrame.Assembler()
    private var nextStreamId: Int64 = 1
    private var controlStreamId: Int64 = 0
    private var registerId = ""
    private var controlBuffer = Data()
    private var wantConnected = false
    private var runLoopActive = false
    private var failures = 0
    private var silentPlayer: AVAudioPlayer?
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private var backgroundedAt: Date?
    private var registeredAt: Date?
    private var pingTimer: Timer?
    private var watchdogTimer: Timer?
    private var pathMonitor: NWPathMonitor?
    private var lastPathSignature = ""
    private var wakeReconnect = false
    private var lastInboundAt: Date?
    private var lastPongAt: Date?
    private var lastOutcome = "none"
    private var reconnectCount = 0
    private var keepAliveRestarts = 0
    private var lastKeepAliveRepair: Date?
    private let sendLock = NSLock()

    private struct StreamWaiter {
        var status = 0
        var body = Data()
        var headSeen = false
        var onChunk: ((Data, Bool) -> Void)?
        var continuation: CheckedContinuation<(Int, Data), Never>?
        var cap: Int
    }
    private var streams: [Int64: StreamWaiter] = [:]
    private var invokeSlots = 0
    private var photoInFlight = false
    private var lastPhotoOutcome = "none"

    func note(_ line: String) {
        DispatchQueue.main.async {
            let stamp = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .medium)
            self.log.append("\(stamp) \(line)")
            if self.log.count > 80 { self.log.removeFirst(self.log.count - 80) }
            // Persist tail so an iOS kill / force-quit leaves evidence
            // Joey can screenshot after relaunch.
            UserDefaults.standard.set(Array(self.log.suffix(40)),
                                      forKey: "museGadgetLogTail")
            NSLog("MuseGadgetSession %@", line)
        }
    }

    private override init() {
        super.init()
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(appDidEnterBackground),
                           name: UIApplication.didEnterBackgroundNotification, object: nil)
        center.addObserver(self, selector: #selector(appWillEnterForeground),
                           name: UIApplication.willEnterForegroundNotification, object: nil)
        center.addObserver(self, selector: #selector(audioInterrupted(_:)),
                           name: AVAudioSession.interruptionNotification, object: nil)
        center.addObserver(self, selector: #selector(audioRouteChanged(_:)),
                           name: AVAudioSession.routeChangeNotification, object: nil)
        center.addObserver(self, selector: #selector(mediaServicesReset),
                           name: AVAudioSession.mediaServicesWereResetNotification, object: nil)
        center.addObserver(self, selector: #selector(powerStateChanged),
                           name: .NSProcessInfoPowerStateDidChange, object: nil)
        UIDevice.current.isBatteryMonitoringEnabled = true
        if let tail = UserDefaults.standard.stringArray(forKey: "museGadgetLogTail"),
           !tail.isEmpty {
            log = ["--- previous run tail ---"] + tail
        }
    }

    /// Called from the app delegate at every launch (including BLE /
    /// background relaunches): if Joey left the session connected and
    /// pairing still exists, bring it back without a panel visit.
    func restoreIfNeeded() {
        guard UserDefaults.standard.bool(forKey: "museGadgetWantConnected"),
              GadgetStore.pairing != nil, !runLoopActive else { return }
        note("restoring session from last launch")
        connect()
    }

    @objc private func appDidEnterBackground() {
        backgroundedAt = Date()
        guard wantConnected else { return }
        // Bridge assertion while the silent player takes over; the
        // audio background mode is what actually holds the process.
        if backgroundTask == .invalid {
            backgroundTask = UIApplication.shared.beginBackgroundTask(
                withName: "muse-gadget-session") { [weak self] in
                self?.endBackgroundTask()
            }
        }
        if backgroundPersistence { startKeepAlive() }
        note("backgrounded; session persistence \(backgroundPersistence ? "on" : "off")")
    }

    @objc private func appWillEnterForeground() {
        endBackgroundTask()
        let away = backgroundedAt.map { Date().timeIntervalSince($0) } ?? 0
        backgroundedAt = nil
        guard wantConnected else { return }
        if !runLoopActive {
            note("foreground: restarting session loop")
            connect()
        } else if away > 45, task != nil {
            // A socket that sat suspended this long is often half-open:
            // receive never errors, pings never land. Force a fresh one.
            note("foreground after \(Int(away))s away; forcing reconnect")
            failures = 0
            task?.cancel(with: .goingAway, reason: nil)
        }
    }

    @objc private func audioInterrupted(_ notification: Notification) {
        guard wantConnected, backgroundPersistence,
              let info = notification.userInfo,
              let raw = info[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
        switch type {
        case .began:
            note("audio interruption began (call/Siri/other app)")
        case .ended:
            // Resume unconditionally: shouldResume is advice for media
            // apps; our session must come back or iOS suspends us.
            note("audio interruption ended; resuming keep-alive")
            startKeepAlive()
        @unknown default:
            break
        }
    }

    @objc private func audioRouteChanged(_ notification: Notification) {
        guard wantConnected, backgroundPersistence else { return }
        // Glasses/AirPods connect-disconnect can pause the player or
        // flip the category; reassert (watchdog is the backstop).
        note("audio route changed; reasserting keep-alive")
        startKeepAlive()
    }

    @objc private func mediaServicesReset() {
        guard wantConnected, backgroundPersistence else { return }
        note("media services reset; rebuilding keep-alive player")
        DispatchQueue.main.async { [weak self] in
            self?.silentPlayer = nil
            self?.startKeepAlive()
        }
    }

    @objc private func powerStateChanged() {
        note("low power mode \(ProcessInfo.processInfo.isLowPowerModeEnabled ? "ON" : "off")")
        refreshDiagnostics()
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    // MARK: - Silent-audio keep-alive

    private func startKeepAlive() {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.wantConnected, self.backgroundPersistence else { return }
            let audio = AVAudioSession.sharedInstance()
            // Don't stomp a live playAndRecord session (Live mic path);
            // that category already qualifies for background audio.
            if audio.category != .playAndRecord {
                do {
                    try audio.setCategory(.playback, mode: .default,
                                          options: [.mixWithOthers])
                } catch {
                    self.note("keep-alive setCategory failed: \(error.localizedDescription)")
                }
            }
            do {
                try audio.setActive(true)
            } catch {
                self.note("keep-alive setActive failed: \(error.localizedDescription)")
            }
            if self.silentPlayer == nil {
                self.silentPlayer = try? AVAudioPlayer(data: Self.silentWav())
                self.silentPlayer?.numberOfLoops = -1
                self.silentPlayer?.volume = 0.05
                self.silentPlayer?.prepareToPlay()
            }
            if self.silentPlayer?.isPlaying != true {
                self.silentPlayer?.play()
            }
            let active = self.silentPlayer?.isPlaying == true
            if active != self.keepAliveActive {
                self.keepAliveActive = active
                self.note("background keep-alive \(active ? "active" : "FAILED to start")")
            }
        }
    }

    private func stopKeepAlive() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.silentPlayer?.stop()
            self.silentPlayer = nil
            if self.keepAliveActive {
                self.keepAliveActive = false
                self.note("background keep-alive stopped")
            }
        }
    }

    /// 1s of 8kHz mono 16-bit near-silence (20Hz at -50dB: real samples
    /// rendering, inaudible on phone/glasses speakers), generated so no
    /// asset is needed. All-zero samples + volume 0 risk iOS treating
    /// the player as not actually playing audio.
    private static func silentWav() -> Data {
        let sampleRate = 8000
        let dataBytes = sampleRate * 2
        var wav = Data()
        func append(_ string: String) { wav.append(Data(string.utf8)) }
        func append32(_ value: UInt32) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { wav.append(contentsOf: $0) }
        }
        func append16(_ value: UInt16) {
            var le = value.littleEndian
            withUnsafeBytes(of: &le) { wav.append(contentsOf: $0) }
        }
        append("RIFF"); append32(UInt32(36 + dataBytes)); append("WAVE")
        append("fmt "); append32(16); append16(1); append16(1)
        append32(UInt32(sampleRate)); append32(UInt32(sampleRate * 2))
        append16(2); append16(16)
        append("data"); append32(UInt32(dataBytes))
        for i in 0..<sampleRate {
            let sample = Int16(100.0 * sin(2.0 * Double.pi * 20.0
                                           * Double(i) / Double(sampleRate)))
            append16(UInt16(bitPattern: sample))
        }
        return wav
    }

    // MARK: - Lifecycle

    func connect() {
        wantConnected = true
        UserDefaults.standard.set(true, forKey: "museGadgetWantConnected")
        failures = 0
        if backgroundPersistence { startKeepAlive() }
        startWatchdog()
        startPathMonitor()
        guard !runLoopActive else { return }
        runLoopActive = true
        Task { await runLoop() }
    }

    func disconnect() {
        wantConnected = false
        UserDefaults.standard.set(false, forKey: "museGadgetWantConnected")
        stopWatchdog()
        pathMonitor?.cancel()
        pathMonitor = nil
        stopKeepAlive()
        endBackgroundTask()
        teardown(reason: "user disconnect")
    }

    private func runLoop() async {
        defer {
            runLoopActive = false
            // Disconnect->connect race: if intent flipped back on while
            // this loop was exiting, start a fresh loop instead of
            // leaving the session wanted-but-dead.
            if wantConnected { connect() }
        }
        while wantConnected {
            let outcome = await connectOnce()
            teardown(reason: outcome)
            guard wantConnected else { break }
            if outcome == "unpaired" {
                wantConnected = false
                UserDefaults.standard.set(false, forKey: "museGadgetWantConnected")
                stopKeepAlive()
                note("unpaired by Muse; pairing deleted")
                break
            }
            var delay = min(2.0 * pow(2.0, Double(failures)), 30)
            if outcome == "auth" || outcome == "forbidden" { delay = max(delay, 15) }
            if let registeredAt, Date().timeIntervalSince(registeredAt) >= 30 {
                failures = 0
                if outcome == "closed" { delay = 1 }
            }
            failures += 1
            reconnectCount += 1
            lastOutcome = outcome
            note("reconnect in \(Int(delay))s (\(outcome))")
            // Interruptible: NWPathMonitor sets wakeReconnect when the
            // network comes back (e.g. leaving the glasses hotspot), so
            // we don't sit out the full backoff on a dead path.
            wakeReconnect = false
            var waited = 0.0
            while waited < delay, wantConnected, !wakeReconnect {
                try? await Task.sleep(nanoseconds: 500_000_000)
                waited += 0.5
            }
        }
    }

    private func teardown(reason: String) {
        pingTimer?.invalidate()
        pingTimer = nil
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        noise = nil
        assembler = TransportFrame.Assembler()
        nextStreamId = 1
        controlStreamId = 0
        controlBuffer = Data()
        for (_, waiter) in streams {
            waiter.continuation?.resume(returning: (0, Data()))
        }
        streams.removeAll()
        DispatchQueue.main.async {
            self.connected = false
            self.registered = false
        }
        note("session down: \(reason)")
    }

    /// Returns outcome: closed | auth | forbidden | unreachable | unpaired
    private func connectOnce() async -> String {
        guard GadgetStore.pairing != nil else {
            note("not paired")
            return "closed"
        }
        let refresh = await MuseApi.refreshIfNeeded(force: false) { [weak self] in self?.note($0) }
        if refresh == .revoked { return "unpaired" }
        guard let pairing = GadgetStore.pairing else { return "unpaired" }

        var (status, vms) = await MuseApi.fetchVms(
            base: MuseApi.base(pairing), accessToken: pairing.accessToken)
        if status == 401 {
            note("fetch_vms 401; forcing refresh")
            let forced = await MuseApi.refreshIfNeeded(force: true) { [weak self] in self?.note($0) }
            if forced == .revoked { return "unpaired" }
            if forced == .mayHaveRotated {
                try? await Task.sleep(nanoseconds: 300_000_000_000)
                return "closed"
            }
            guard let fresh = GadgetStore.pairing else { return "unpaired" }
            (status, vms) = await MuseApi.fetchVms(
                base: MuseApi.base(fresh), accessToken: fresh.accessToken)
            if status == 401 { return "auth" }
        }
        guard status == 200, let vm = MuseApi.selectVm(vms, preferred: pairing.preferredVmId) else {
            note("fetch_vms status \(status), \(vms.count) VM(s)")
            return "closed"
        }
        note("VM \(vm.id) selected")

        let encodedId = vm.id.addingPercentEncoding(
            withAllowedCharacters: CharacterSet(charactersIn:
                "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.!~*'()")) ?? vm.id
        let urlString = "wss://\(MuseApi.noiseHost(pairing))/v1/noise?vm_id=\(encodedId)"
        guard let url = URL(string: urlString) else { return "closed" }
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.setValue("Bearer \(vm.authToken)", forHTTPHeaderField: "Authorization")
        request.setValue(MuseApi.userAgent, forHTTPHeaderField: "User-Agent")

        let config = URLSessionConfiguration.ephemeral
        let session = URLSession(configuration: config, delegate: MuseApi.RedirectGuard(), delegateQueue: nil)
        let ws = session.webSocketTask(with: request)
        task = ws
        ws.resume()

        let noise = NoiseXX()
        self.noise = noise
        guard let msg1 = noise.writeMessage1() else { return "closed" }
        do {
            try await ws.send(.data(msg1))
            let msg2 = try await withTimeout(seconds: 20) { try await ws.receive() }
            guard case .data(let msg2Data) = msg2,
                  let msg3 = noise.readMessage2WriteMessage3(msg2Data) else {
                note("noise handshake failed")
                return "closed"
            }
            try await ws.send(.data(msg3))
        } catch {
            let code = (error as? URLError)?.code
            note("WSS/handshake error \(error.localizedDescription)")
            if code == .userAuthenticationRequired { return "auth" }
            Task { await MuseApi.wake(vmId: vm.id) { [weak self] in self?.note($0) } }
            return "unreachable"
        }
        note("noise established")
        DispatchQueue.main.async { self.connected = true }
        startPing()

        // Control stream + register.
        controlStreamId = allocateStream()
        let controlReq = Envelope.request(
            service: Envelope.serviceGadget, streamId: controlStreamId,
            verb: "POST", path: "/api/gadget/control",
            headers: [], body: Data(), endBody: false)
        guard sendEnvelope(controlReq) else { return "closed" }
        registerId = UUID().uuidString.lowercased()
        guard sendControl(registerMessage(id: registerId)) else { return "closed" }
        note("link.register sent")

        // Receive loop.
        while wantConnected {
            do {
                let message = try await ws.receive()
                switch message {
                case .data(let data):
                    lastInboundAt = Date()
                    guard let plain = noise.decryptTransport(data) else {
                        note("transport decrypt failed")
                        return "closed"
                    }
                    guard let assembled = assembler.feed(plain) else {
                        if assembler.poisoned {
                            note("framing poisoned")
                            return "closed"
                        }
                        continue
                    }
                    if let outcome = handleInbound(assembled) { return outcome }
                case .string:
                    note("inbound text frame ignored")
                @unknown default:
                    break
                }
            } catch {
                note("receive error \(error.localizedDescription)")
                return "closed"
            }
        }
        return "closed"
    }

    private func withTimeout<T>(seconds: Double, _ work: @escaping () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await work() }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                throw URLError(.timedOut)
            }
            let result = try await group.next()!
            group.cancelAll()
            return result
        }
    }

    private func startPing() {
        DispatchQueue.main.async {
            self.pingTimer?.invalidate()
            self.pingTimer = Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { [weak self] _ in
                self?.task?.sendPing { error in
                    if let error {
                        self?.note("ping failed \(error.localizedDescription)")
                        self?.task?.cancel(with: .goingAway, reason: nil)
                    } else {
                        self?.lastPongAt = Date()
                    }
                }
            }
        }
    }

    // MARK: - Watchdog / self-heal / diagnostics

    private func startWatchdog() {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.watchdogTimer == nil else { return }
            let timer = Timer.scheduledTimer(withTimeInterval: 5,
                                             repeats: true) { [weak self] _ in
                self?.watchdogTick()
            }
            timer.tolerance = 1
            self.watchdogTimer = timer
        }
    }

    private func stopWatchdog() {
        DispatchQueue.main.async { [weak self] in
            self?.watchdogTimer?.invalidate()
            self?.watchdogTimer = nil
        }
    }

    /// Runs only while the process lives; its job is to catch drift
    /// (Ambient category after TTS, paused player, stale socket)
    /// before iOS suspends us, not to resurrect a killed app.
    private func watchdogTick() {
        guard wantConnected else { return }
        if backgroundPersistence {
            let audio = AVAudioSession.sharedInstance()
            let categoryOK = audio.category == .playback
                || audio.category == .playAndRecord
            let playing = silentPlayer?.isPlaying == true
            if !categoryOK || !playing {
                keepAliveRestarts += 1
                lastKeepAliveRepair = Date()
                note("keep-alive drift (category=\(audio.category.rawValue) "
                     + "playing=\(playing)); repairing #\(keepAliveRestarts)")
                startKeepAlive()
            }
        }
        // Half-open socket: registered but no pong/inbound for 75s.
        if registered, task != nil {
            let lastHeard = [lastPongAt, lastInboundAt, registeredAt]
                .compactMap { $0 }.max()
            if let lastHeard, Date().timeIntervalSince(lastHeard) > 75 {
                note("socket stale \(Int(Date().timeIntervalSince(lastHeard)))s; forcing reconnect")
                failures = 0
                task?.cancel(with: .goingAway, reason: nil)
            }
        }
        refreshDiagnostics()
    }

    func scheduleKeepAliveReassert() {
        for delay in [2.0, 5.0, 10.0, 20.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, self.wantConnected,
                      self.backgroundPersistence else { return }
                self.startKeepAlive()
            }
        }
    }

    private func startPathMonitor() {
        guard pathMonitor == nil else { return }
        let monitor = NWPathMonitor()
        pathMonitor = monitor
        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let interfaces = path.availableInterfaces
                .map { "\($0.type)" }.joined(separator: ",")
            let signature = "\(path.status)|\(interfaces)"
            guard signature != self.lastPathSignature else { return }
            let first = self.lastPathSignature.isEmpty
            self.lastPathSignature = signature
            guard !first, self.wantConnected else { return }
            self.note("network path changed: \(signature)")
            if path.status == .satisfied {
                self.wakeReconnect = true
                if self.backgroundPersistence { self.startKeepAlive() }
                // Probe the socket now instead of waiting for ping timer.
                self.task?.sendPing { [weak self] error in
                    if error != nil {
                        self?.note("ping after path change failed; reconnecting")
                        self?.task?.cancel(with: .goingAway, reason: nil)
                    } else {
                        self?.lastPongAt = Date()
                    }
                }
            }
        }
        monitor.start(queue: DispatchQueue(label: "muse-gadget-path"))
    }

    private func refreshDiagnostics() {
        let audio = AVAudioSession.sharedInstance()
        func ago(_ date: Date?) -> String {
            guard let date else { return "never" }
            return "\(Int(Date().timeIntervalSince(date)))s ago"
        }
        let battery = UIDevice.current.batteryLevel
        let thermal: String
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: thermal = "nominal"
        case .fair: thermal = "fair"
        case .serious: thermal = "serious"
        case .critical: thermal = "critical"
        @unknown default: thermal = "?"
        }
        let state: String
        switch UIApplication.shared.applicationState {
        case .active: state = "active"
        case .inactive: state = "inactive"
        case .background: state = "background"
        @unknown default: state = "?"
        }
        diagnostics =
            "session=\(registered ? "registered" : connected ? "connecting" : "off")"
            + " app=\(state)"
            + " keepAlive=\(keepAliveActive ? "on" : "OFF")"
            + " category=\(audio.category.rawValue)"
            + " playing=\(silentPlayer?.isPlaying == true)"
            + " repairs=\(keepAliveRestarts) (last \(ago(lastKeepAliveRepair)))"
            + " pong=\(ago(lastPongAt)) inbound=\(ago(lastInboundAt))"
            + " reconnects=\(reconnectCount) lastOutcome=\(lastOutcome)"
            + " photo=\(photoInFlight ? "in-flight" : lastPhotoOutcome)"
            + " lowPower=\(ProcessInfo.processInfo.isLowPowerModeEnabled)"
            + " thermal=\(thermal)"
            + " battery=\(battery < 0 ? "?" : "\(Int(battery * 100))%")"
    }

    private func allocateStream() -> Int64 {
        let id = nextStreamId
        nextStreamId += 1
        return id
    }

    @discardableResult
    private func sendEnvelope(_ envelope: Data) -> Bool {
        sendLock.lock()
        defer { sendLock.unlock() }
        guard let noise, let task else { return false }
        for frame in TransportFrame.encodeChunks(envelope) {
            guard let sealed = noise.encryptTransport(frame) else { return false }
            task.send(.data(sealed)) { [weak self] error in
                if let error {
                    self?.note("send failed \(error.localizedDescription)")
                    self?.task?.cancel(with: .goingAway, reason: nil)
                }
            }
        }
        return true
    }

    // MARK: - Control stream

    private func registerMessage(id: String) -> [String: Any] {
        let commands: [String: Any] = [
            "glasses.photo": [
                "description": "Capture a full-resolution photo from the YO1PLUS glasses camera (saved-photo shutter + download of the original over the glasses Wi-Fi hotspot; iOS may need the join approved with CyanBridge foregrounded). ASYNC: returns {accepted:true, async:true} immediately (the runtime invoke cap is ~125s, a hotspot transfer can exceed it); the photo then lands in the main chat as an image message captioned with dimensions+source (full-res-wifi, or sharp-ble-fallback 320x180 if Wi-Fi fails after a retry). Wait for that chat message; do not re-invoke while one is in flight (re-invokes return already_running). A failure also posts a chat message.",
                "required": [String: Any](),
                "optional": [String: Any](),
                "timeout_ms": 30000,
            ],
            "glasses.speak": [
                "description": "Speak text aloud through the glasses/phone TTS. Param text (string, required). Returns {spoken:true}.",
                "required": ["text": ["type": "string", "description": "Text to speak."]],
                "optional": [String: Any](),
                "timeout_ms": 15000,
            ],
            "glasses.status": [
                "description": "Glasses connection and battery status. Returns {status:string}.",
                "required": [String: Any](),
                "optional": [String: Any](),
            ],
            "glasses.watch_start": [
                "description": "Start watch triggers: periodic glasses frames checked against Joey's saved triggers; spoken alert on match, repeat alerts deduped. Optional params target (string, registers 'watch for target'), interval_seconds (5-300, presets 5/10/15/30/60, default 30; 5-10s drains battery and spends vision calls fast), max_minutes (default 120, auto-stop), object_memory (bool, default on: frames also update tracked-object last-seen). Only runs while session connected. Returns {summary, status}.",
                "required": [String: Any](),
                "optional": [
                    "target": ["type": "string", "description": "What to watch for."],
                    "interval_seconds": ["type": "number", "description": "Frame cadence seconds, 5-300."],
                    "max_minutes": ["type": "number", "description": "Auto-stop limit."],
                    "object_memory": ["type": "boolean", "description": "Update object last-seen."],
                ],
                "timeout_ms": 30000,
            ],
            "glasses.watch_stop": [
                "description": "Stop the watch loop. Returns {status}.",
                "required": [String: Any](),
                "optional": [String: Any](),
            ],
            "glasses.watch_status": [
                "description": "Watch loop state plus saved triggers and tracked objects with last-seen. Returns {status, triggers, objects}.",
                "required": [String: Any](),
                "optional": [String: Any](),
                "timeout_ms": 30000,
            ],
            "device.guide": [
                "description": "Guide to this device: YO1PLUS glasses via CyanBridge fork on iPhone.",
                "required": [String: Any](),
                "optional": [String: Any](),
            ],
        ]
        return [
            "type": "req",
            "id": id,
            "method": "link.register",
            "params": [
                "node_id": GadgetStore.nodeId,
                "display_name": "Joey's glasses",
                "platform": "ios",
                "version": GadgetStore.firmwareVersion,
                "device_family": "gadget",
                "model_id": "yo1plus-glasses",
                "metadata": ["model_name": "YO1PLUS glasses"],
                "is_wakeup_supported": false,
                "commands_v2": commands,
            ],
        ]
    }

    @discardableResult
    private func sendControl(_ object: [String: Any]) -> Bool {
        guard let json = try? JSONSerialization.data(withJSONObject: object) else { return false }
        guard json.count + 4 <= 256 * 1024 else {
            note("control message too large (\(json.count)B)")
            return false
        }
        var framed = Data()
        var length = UInt32(json.count).littleEndian
        withUnsafeBytes(of: &length) { framed.append(contentsOf: $0) }
        framed.append(json)
        return sendEnvelope(Envelope.bodyChunk(
            service: Envelope.serviceGadget, streamId: controlStreamId,
            data: framed, endBody: false))
    }

    private func handleInbound(_ message: Data) -> String? {
        guard let inbound = Envelope.parseResponse(message) else {
            note("envelope parse failed")
            return "closed"
        }
        if inbound.kind == "request" {
            note("server request frame = protocol error")
            return "closed"
        }
        if inbound.streamId == controlStreamId {
            switch inbound.kind {
            case "response":
                if inbound.status == 403 { return "forbidden" }
                if !(200...299).contains(inbound.status) { return "closed" }
                if !inbound.body.isEmpty { return feedControl(inbound.body) }
                if inbound.endBody { return "closed" }
            case "body_chunk":
                let outcome = feedControl(inbound.body)
                if inbound.endBody { return outcome ?? "closed" }
                return outcome
            case "reset":
                note("control reset \(inbound.resetCode) \(inbound.resetReason)")
                return "closed"
            default:
                break
            }
            return nil
        }
        // Regular stream.
        guard var waiter = streams[inbound.streamId] else { return nil }
        switch inbound.kind {
        case "response":
            guard (100...599).contains(inbound.status), !waiter.headSeen else {
                finishStream(inbound.streamId, status: 0, body: Data())
                return nil
            }
            waiter.headSeen = true
            waiter.status = inbound.status
            waiter.body.append(inbound.body)
            streams[inbound.streamId] = waiter
            waiter.onChunk?(inbound.body, inbound.endBody)
            if inbound.endBody { finishStream(inbound.streamId, status: waiter.status, body: waiter.body) }
        case "body_chunk":
            waiter.body.append(inbound.body)
            if waiter.body.count > waiter.cap {
                sendEnvelope(Envelope.reset(
                    service: Envelope.serviceDaemon, streamId: inbound.streamId,
                    code: 1, reason: "consumer closed"))
                finishStream(inbound.streamId, status: waiter.status, body: waiter.body)
                return nil
            }
            streams[inbound.streamId] = waiter
            waiter.onChunk?(inbound.body, inbound.endBody)
            if inbound.endBody { finishStream(inbound.streamId, status: waiter.status, body: waiter.body) }
        case "reset":
            note("stream \(inbound.streamId) reset \(inbound.resetReason)")
            finishStream(inbound.streamId, status: 0, body: Data())
        default:
            break
        }
        return nil
    }

    private func finishStream(_ id: Int64, status: Int, body: Data) {
        guard let waiter = streams.removeValue(forKey: id) else { return }
        waiter.continuation?.resume(returning: (status, body))
    }

    private func feedControl(_ data: Data) -> String? {
        controlBuffer.append(data)
        while controlBuffer.count >= 4 {
            let length = controlBuffer.prefix(4).withUnsafeBytes {
                UInt32(littleEndian: $0.load(as: UInt32.self))
            }
            if length == 0 {
                // Data.removeFirst advances startIndex; rebase so later
                // 0-based subdata ranges stay valid (crash on 2nd message).
                controlBuffer = Data(controlBuffer.dropFirst(4))
                continue
            }
            if length > 4 * 1024 * 1024 {
                note("control message over cap")
                return "closed"
            }
            guard controlBuffer.count >= 4 + Int(length) else { break }
            let jsonData = Data(controlBuffer.dropFirst(4).prefix(Int(length)))
            controlBuffer = Data(controlBuffer.dropFirst(4 + Int(length)))
            if let outcome = handleControlMessage(jsonData) { return outcome }
        }
        return nil
    }

    private func handleControlMessage(_ data: Data) -> String? {
        guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            note("control non-object JSON dropped")
            return nil
        }
        if let event = obj["event"] as? String,
           event == "link.unpaired" || event == "node.unpaired" {
            GadgetStore.unpair()
            DispatchQueue.main.async { PairingPeripheral.shared.paired = false }
            return "unpaired"
        }
        if let method = obj["method"] as? String {
            if method == "link.invoke" { handleInvoke(obj) }
            return nil
        }
        if let id = obj["id"] as? String, id == registerId {
            if (obj["error"] != nil && !(obj["error"] is NSNull))
                || (obj["ok"] as? Bool) == false {
                note("link.register rejected: \(obj["error"] ?? "?")")
                return "forbidden"
            }
            registeredAt = Date()
            DispatchQueue.main.async { self.registered = true }
            note("REGISTERED as \(GadgetStore.nodeId)")
        }
        return nil
    }

    // MARK: - Invokes

    private func handleInvoke(_ obj: [String: Any]) {
        guard let id = obj["id"] as? String, !id.isEmpty else { return }
        guard let command = obj["command"] as? String else {
            sendResult(id: id, ok: false, error: "command must be a string")
            return
        }
        let params = obj["params"] as? [String: Any] ?? [:]
        note("invoke \(command) id=\(id)")
        if command == "device.guide" {
            sendResult(id: id, ok: true, payload: [
                "format": "markdown",
                "guide": "# YO1PLUS glasses (CyanBridge fork)\n\nJoey's smart glasses bridged through an iPhone. "
                    + "glasses.photo captures a full-resolution photo (saved shutter + hotspot download of the original; may take tens of seconds and surface an iOS Wi-Fi join prompt Joey must approve) and posts it into the main chat as a viewable image message; read it there, payload source/dimensions say if it fell back to the 320x180 BLE still. "
                    + "glasses.speak speaks text aloud. glasses.status reports connection/battery. "
                    + "Session persists in the background (silent-audio keep-alive) while connected in the app; invokes land with the phone pocketed or locked unless iOS killed the app or Joey force-quit it. "
                    + "glasses.watch_start/stop/status run watch triggers + object memory: periodic frames checked server-side against Joey's triggers, spoken alert on match, frames discarded, auto-stop at max_minutes. Object locations live server-side; glasses.watch_status returns triggers and last-seen objects.",
            ])
            return
        }
        Task { [weak self] in
            guard let self else { return }
            while self.invokeSlots >= 4 {
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
            self.invokeSlots += 1
            defer { self.invokeSlots -= 1 }
            switch command {
            case "glasses.speak":
                guard let text = params["text"] as? String, !text.isEmpty else {
                    self.sendResult(id: id, ok: false, error: "text is required")
                    return
                }
                IosMuseGadgetRegistry.shared.glasses?.speak(text: text)
                // Speech path releases the audio session to Ambient when
                // done; reassert keep-alive after it (watchdog backstop).
                self.scheduleKeepAliveReassert()
                self.sendResult(id: id, ok: true, payload: ["spoken": true])
            case "glasses.status":
                let status = IosMuseGadgetRegistry.shared.glasses?.status() ?? "glasses bridge unavailable"
                self.sendResult(id: id, ok: true, payload: [
                    "status": status + " | " + self.diagnostics])
            case "glasses.photo":
                // ASYNC + single-flight. The runtime caps invokes at ~125s
                // no matter what timeout_ms registers, and a hotspot
                // transfer (join prompt + reach + download, plus a retry)
                // can exceed that: the old synchronous path timed out at
                // the cap while the Kotlin capture kept running and held
                // the hotspot claim/lease, so Joey's next invoke failed
                // instantly on wifi.inUse and fell back to 320x180.
                // Return accepted at once; deliver to chat when ready.
                if self.photoInFlight {
                    self.sendResult(id: id, ok: true, payload: [
                        "accepted": true, "async": true, "already_running": true,
                        "delivery": "chat",
                    ])
                    return
                }
                guard IosMuseGadgetRegistry.shared.glasses != nil else {
                    self.sendResult(id: id, ok: false, error: "glasses bridge unavailable")
                    return
                }
                self.photoInFlight = true
                self.sendResult(id: id, ok: true, payload: [
                    "accepted": true, "async": true, "delivery": "chat",
                ])
                Task { [weak self] in
                    guard let self else { return }
                    defer { self.photoInFlight = false }
                    await self.runPhotoCapture()
                }
            case "glasses.watch_start":
                let summary = await WatchEngine.shared.start(
                    target: params["target"] as? String,
                    interval: (params["interval_seconds"] as? NSNumber)?.doubleValue,
                    maxMinutes: (params["max_minutes"] as? NSNumber)?.doubleValue,
                    objectMemory: params["object_memory"] as? Bool)
                self.sendResult(id: id, ok: true, payload: [
                    "summary": summary,
                    "status": WatchEngine.shared.status(),
                ])
            case "glasses.watch_stop":
                WatchEngine.shared.stop()
                self.sendResult(id: id, ok: true, payload: [
                    "status": WatchEngine.shared.status(),
                ])
            case "glasses.watch_status":
                var payload: [String: Any] = ["status": WatchEngine.shared.status()]
                if let state = await WatchEngine.shared.endpointState() {
                    payload["triggers"] = state["triggers"] ?? []
                    payload["objects"] = state["objects"] ?? []
                } else {
                    payload["triggers"] = []
                    payload["objects"] = []
                    payload["endpoint"] = "unreachable or token not saved"
                }
                self.sendResult(id: id, ok: true, payload: payload)
            default:
                self.sendResult(id: id, ok: false, error: "unsupported command: \(command)")
            }
        }
    }

    /// Background full-res capture: up to two hotspot attempts (the
    /// second after a cleanup pause so the glasses leave Wi-Fi mode and
    /// the claim/lease from attempt one is fully released), then the
    /// sharp BLE fallback. Always posts to chat: photo or honest failure.
    private func runPhotoCapture() async {
        guard let glasses = IosMuseGadgetRegistry.shared.glasses else { return }
        func capture(_ fullRes: Bool, timeout: Double) async -> Data? {
            await withCheckedContinuation { continuation in
                var resumed = false
                let done: (Data?) -> Void = { data in
                    if !resumed {
                        resumed = true
                        continuation.resume(returning: data)
                    }
                }
                if fullRes {
                    glasses.capturePhotoFullRes { done($0 as Data?) }
                } else {
                    glasses.capturePhotoSharp { done($0 as Data?) }
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { done(nil) }
            }
        }
        let started = Date()
        var source = "full-res-wifi"
        var jpeg: Data?
        for attempt in 1...2 {
            jpeg = await capture(true, timeout: 150)
            if jpeg != nil { break }
            self.note("full-res attempt \(attempt) failed after \(Int(Date().timeIntervalSince(started)))s")
            if attempt == 1 {
                // Let hotspot teardown finish before re-claiming.
                try? await Task.sleep(nanoseconds: 4_000_000_000)
            }
        }
        if jpeg == nil {
            source = "sharp-ble-fallback"
            self.note("full-res failed twice; sharp BLE fallback")
            jpeg = await capture(false, timeout: 75)
        }
        let elapsed = Int(Date().timeIntervalSince(started))
        guard let jpeg else {
            self.lastPhotoOutcome = "failed \(elapsed)s"
            _ = await self.sendChat(message:
                "Glasses photo failed: full-res Wi-Fi and BLE fallback both came back empty after \(elapsed)s. "
                + "Keep CyanBridge foregrounded, glasses on, and approve the iOS Wi-Fi join if it appears, then retry.")
            return
        }
        let enhanced = Self.enhanceForReading(jpeg)
        let fitted = Self.fitJpeg(enhanced, maxBytes: 1536 * 1024)
        let dims = UIImage(data: fitted).map {
            "\(Int($0.size.width * $0.scale))x\(Int($0.size.height * $0.scale))"
        } ?? "unknown"
        self.lastPhotoOutcome = "\(source) \(dims) \(elapsed)s"
        self.note("photo delivered \(self.lastPhotoOutcome)")
        if await self.sendChat(
            message: "Glasses photo (captured via glasses.photo, \(dims), \(source)).",
            imageJpeg: fitted) == nil {
            _ = await self.sendChat(message:
                "Glasses photo captured (\(dims), \(source)) but chat image delivery failed.")
        }
    }

    private func sendResult(id: String, ok: Bool, payload: [String: Any]? = nil, error: String? = nil) {
        var obj: [String: Any] = ["method": "link.result", "id": id, "ok": ok]
        if let payload { obj["payload"] = payload }
        if let error { obj["error"] = error }
        if sendControl(obj) {
            note("result \(id) ok=\(ok)")
        }
    }

    /// Tone-map for reading bright screens/text: pull highlights down,
    /// add contrast and mild sharpening, re-encode at high quality.
    /// Clipped-white pixels cannot be recovered, but near-white detail
    /// (cards/text on a bright phone screen) becomes legible. Falls
    /// back to the original bytes on any failure.
    static func enhanceForReading(_ data: Data) -> Data {
        guard let image = UIImage(data: data),
              let cg = image.cgImage else { return data }
        let ci = CIImage(cgImage: cg)
        let context = CIContext()
        var out = ci
        if let f = CIFilter(name: "CIExposureAdjust") {
            f.setValue(out, forKey: kCIInputImageKey)
            f.setValue(-0.45, forKey: kCIInputEVKey)
            out = f.outputImage ?? out
        }
        if let f = CIFilter(name: "CIColorControls") {
            f.setValue(out, forKey: kCIInputImageKey)
            f.setValue(1.12, forKey: kCIInputContrastKey)
            f.setValue(1.05, forKey: kCIInputSaturationKey)
            f.setValue(0.0, forKey: kCIInputBrightnessKey)
            out = f.outputImage ?? out
        }
        if let f = CIFilter(name: "CISharpenLuminance") {
            f.setValue(out, forKey: kCIInputImageKey)
            f.setValue(0.5, forKey: kCIInputSharpnessKey)
            out = f.outputImage ?? out
        }
        guard let rendered = context.createCGImage(out, from: out.extent) else {
            return data
        }
        let ui = UIImage(cgImage: rendered, scale: image.scale,
                         orientation: image.imageOrientation)
        return ui.jpegData(compressionQuality: 0.92) ?? data
    }

    static func fitJpeg(_ data: Data, maxBytes: Int) -> Data {
        if data.count <= maxBytes { return data }
        guard let image = UIImage(data: data) else { return data }
        // Full-res originals: spend quality before pixels, so dimensions
        // (and readable text) survive the byte cap as long as possible.
        for scale: CGFloat in [1.0, 0.85, 0.7, 0.55, 0.4] {
            var quality: CGFloat = 0.9
            while quality > 0.25 {
                let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
                let renderer = UIGraphicsImageRenderer(size: size)
                let resized = renderer.image { _ in image.draw(in: CGRect(origin: .zero, size: size)) }
                if let jpeg = resized.jpegData(compressionQuality: quality), jpeg.count <= maxBytes {
                    return jpeg
                }
                quality -= 0.15
            }
        }
        return image.jpegData(compressionQuality: 0.2) ?? data
    }

    // MARK: - Chat / subscribe / TTS

    private func bufferedRequest(service: Int, verb: String, path: String,
                                 headers: [(String, String)], body: Data,
                                 cap: Int = 1024 * 1024) async -> (Int, Data) {
        let streamId = allocateStream()
        let allHeaders = headers + [
            ("x-request-id", UUID().uuidString.lowercased()),
            ("x-app-id", "musegadget"),
        ]
        return await withCheckedContinuation { continuation in
            streams[streamId] = StreamWaiter(
                onChunk: nil, continuation: continuation, cap: cap)
            if body.count <= 64 * 1024 {
                if !sendEnvelope(Envelope.request(
                    service: service, streamId: streamId, verb: verb, path: path,
                    headers: allHeaders, body: body, endBody: true)) {
                    finishStream(streamId, status: 0, body: Data())
                }
            } else {
                guard sendEnvelope(Envelope.request(
                    service: service, streamId: streamId, verb: verb, path: path,
                    headers: allHeaders, body: Data(), endBody: false)) else {
                    finishStream(streamId, status: 0, body: Data())
                    return
                }
                var offset = 0
                while offset < body.count {
                    let end = min(offset + 16 * 1024, body.count)
                    let chunk = body.subdata(in: offset..<end)
                    if !sendEnvelope(Envelope.bodyChunk(
                        service: service, streamId: streamId,
                        data: chunk, endBody: end == body.count)) {
                        finishStream(streamId, status: 0, body: Data())
                        return
                    }
                    offset = end
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 60) { [weak self] in
                guard let self, self.streams[streamId] != nil else { return }
                self.sendEnvelope(Envelope.reset(
                    service: service, streamId: streamId, code: 1, reason: "request ended"))
                self.finishStream(streamId, status: 0, body: Data())
            }
        }
    }

    private func jsonBody(_ object: [String: Any]) -> Data {
        (try? JSONSerialization.data(withJSONObject: object)) ?? Data()
    }

    /// Send chat/image/voice; returns ack message_id or nil.
    func sendChat(message: String, imageJpeg: Data? = nil, voiceWav: Data? = nil,
                  voiceReply: Bool = false) async -> String? {
        var body: [String: Any] = [
            "message": message,
            "device_id": GadgetStore.nodeId,
        ]
        if let imageJpeg {
            body["output_modality"] = "text"
            var items: [[String: Any]] = []
            if !message.trimmingCharacters(in: .whitespaces).isEmpty {
                items.append(["type": "text", "text": message])
            }
            items.append([
                "type": "image", "mime_type": "image/jpeg",
                "data_base64": imageJpeg.base64EncodedString(),
                "filename": "glasses.jpg",
            ])
            body["items"] = items
        } else if let voiceWav {
            var items: [[String: Any]] = []
            if !message.trimmingCharacters(in: .whitespaces).isEmpty {
                items.append(["type": "text", "text": message])
            }
            items.append([
                "type": "file", "mime_type": "audio/wav",
                "filename": "voice_note.wav",
                "data_base64": voiceWav.base64EncodedString(),
            ])
            body["items"] = items
            body["output_modality"] = "voice"
            body["device"] = "mcu-wearable"
        } else {
            body["output_modality"] = voiceReply ? "voice" : "text"
            body["device"] = "mcu-wearable"
        }
        let (status, data) = await bufferedRequest(
            service: Envelope.serviceDaemon, verb: "POST", path: "/chat/stream",
            headers: [("Content-Type", "application/json")], body: jsonBody(body))
        guard (200...299).contains(status),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else {
            note("send_chat failed status \(status)")
            return nil
        }
        let result = (obj["result"] as? [String: Any]) ?? obj
        let messageId = (result["message_id"] as? String)
            ?? (result["reply_to_message_id"] as? String)
        note("send_chat ack \(messageId ?? "none")")
        return messageId
    }

    /// Subscribe NDJSON; handler receives each event object. Returns stream id.
    func subscribe(onEvent: @escaping ([String: Any]) -> Void) -> Int64 {
        let streamId = allocateStream()
        var buffer = Data()
        streams[streamId] = StreamWaiter(onChunk: { chunk, _ in
            buffer.append(chunk)
            while let newline = buffer.firstIndex(of: 0x0A) {
                // newline is an absolute Data index; after removeFirst the
                // startIndex is no longer 0 and subdata(0..<newline) traps
                // on the second NDJSON line (crash on every chat send).
                let line = Data(buffer[buffer.startIndex..<newline])
                buffer = Data(buffer.dropFirst(newline - buffer.startIndex + 1))
                guard line.count <= 256 * 1024,
                      let obj = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any],
                      obj["type"] as? String == "event" else { continue }
                onEvent(obj)
            }
        }, continuation: nil, cap: 16 * 1024 * 1024)
        let headers = [
            ("Content-Type", "application/json"),
            ("Accept", "application/x-ndjson"),
            ("x-request-id", UUID().uuidString.lowercased()),
            ("x-app-id", "musegadget"),
        ]
        _ = sendEnvelope(Envelope.request(
            service: Envelope.serviceDaemon, streamId: streamId,
            verb: "POST", path: "/chat/subscribe",
            headers: headers, body: jsonBody([:]), endBody: true))
        note("subscribed stream \(streamId)")
        return streamId
    }

    func fetchTts(messageId: String) async -> Data? {
        let encoded = messageId.addingPercentEncoding(
            withAllowedCharacters: CharacterSet(charactersIn:
                "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.!~*'()")) ?? messageId
        var (status, data) = await bufferedRequest(
            service: Envelope.serviceDaemon, verb: "GET",
            path: "/api/voice/tts-stream?message_id=\(encoded)",
            headers: [("Accept", "audio/mpeg")], body: Data(), cap: 8 * 1024 * 1024)
        if status == 404 {
            (status, data) = await bufferedRequest(
                service: Envelope.serviceDaemon, verb: "GET",
                path: "/voice/tts-stream?message_id=\(encoded)",
                headers: [("Accept", "audio/mpeg")], body: Data(), cap: 8 * 1024 * 1024)
        }
        guard status == 200, !data.isEmpty else {
            note("tts failed status \(status)")
            return nil
        }
        return data
    }
}

// MARK: - Watch triggers + object memory (Joey, Dec 29)
//
// Periodic glasses frames while Joey has a watch running: each frame is
// POSTed to the Ember endpoint /watch/check, which checks Joey's saved
// triggers (and, when object memory is on, updates tracked-object
// last-seen) and returns a JSON verdict. Frames are checked and
// discarded server-side; nothing records continuously. The loop only
// runs while started here (panel or glasses.watch_start invoke), only
// while the gadget session is connected, and auto-stops at maxMinutes.
// Alerts are spoken through the glasses and noted into the main chat;
// the endpoint dedupes repeat alerts for 5 minutes.
final class WatchEngine: ObservableObject {
    static let shared = WatchEngine()

    @Published var running = false
    @Published var statusLine = "Watch off"
    @Published var checks = 0
    @Published var alerts = 0
    @Published var intervalPreset: Double =
        UserDefaults.standard.object(forKey: "museGadgetWatchInterval") as? Double ?? 30 {
        didSet {
            UserDefaults.standard.set(intervalPreset, forKey: "museGadgetWatchInterval")
            if running { intervalSeconds = min(max(intervalPreset, 5), 300) }
        }
    }
    @Published var objectMemory: Bool =
        UserDefaults.standard.object(forKey: "museGadgetObjectMemory") as? Bool ?? true {
        didSet { UserDefaults.standard.set(objectMemory, forKey: "museGadgetObjectMemory") }
    }

    private var loop: Task<Void, Never>?
    private var startedAt: Date?
    private var intervalSeconds: Double = 30
    private var maxMinutes: Double = 120
    private var lastAlertAt: Date?
    private var consecutiveFailures = 0

    private init() {}

    private func setStatus(_ line: String) {
        DispatchQueue.main.async { self.statusLine = line }
        LinkSession.shared.note("watch: \(line)")
    }

    /// Start watching. With a target, first registers it as a trigger on
    /// the endpoint ("watch for X"); without one, checks existing
    /// triggers / object sightings only. Returns a spoken-style summary.
    func start(target: String?, interval: Double?, maxMinutes: Double?,
               objectMemory: Bool?) async -> String {
        if let objectMemory { self.objectMemory = objectMemory }
        intervalSeconds = min(max(interval ?? intervalPreset, 5), 300)
        self.maxMinutes = min(max(maxMinutes ?? 120, 1), 720)
        guard GadgetStore.endpointToken != nil else {
            return "Watch needs the endpoint token saved in the gadget panel first."
        }
        var summary = "Watch on. Checking every \(Int(intervalSeconds)) seconds"
        if let target, !target.trimmingCharacters(in: .whitespaces).isEmpty {
            if let reply = await endpointChat("watch for \(target)") {
                summary = reply
            } else {
                return "Could not reach the Ember endpoint to set that watch."
            }
        }
        if loop != nil { return summary + " (already running)" }
        startedAt = Date()
        checks = 0
        alerts = 0
        consecutiveFailures = 0
        DispatchQueue.main.async { self.running = true }
        setStatus("on, every \(Int(intervalSeconds))s, max \(Int(self.maxMinutes)) min")
        loop = Task { [weak self] in
            guard let self else { return }
            while !Task.isCancelled {
                if let started = self.startedAt,
                   Date().timeIntervalSince(started) > self.maxMinutes * 60 {
                    self.stop(reason: "time limit reached")
                    IosMuseGadgetRegistry.shared.glasses?.speak(
                        text: "Watch stopped, time limit reached.")
                    return
                }
                let cycleStart = Date()
                if LinkSession.shared.connected {
                    await self.checkOnce()
                } else {
                    self.setStatus("paused, session disconnected")
                }
                // Sleep only the remainder so 5s means ~5s cadence,
                // not 5s plus vision-check time.
                let elapsed = Date().timeIntervalSince(cycleStart)
                let remain = max(0, self.intervalSeconds - elapsed)
                try? await Task.sleep(
                    nanoseconds: UInt64(remain * 1_000_000_000))
            }
        }
        return summary
    }

    func stop(reason: String = "stopped") {
        loop?.cancel()
        loop = nil
        startedAt = nil
        DispatchQueue.main.async { self.running = false }
        setStatus("off (\(reason))")
    }

    func status() -> String {
        if loop == nil { return "Watch off. \(statusLine)" }
        let mins = startedAt.map { Int(Date().timeIntervalSince($0) / 60) } ?? 0
        return "Watch on for \(mins) min, every \(Int(intervalSeconds))s, "
            + "\(checks) checks, \(alerts) alerts, object memory "
            + (objectMemory ? "on." : "off.")
    }

    private func checkOnce() async {
        guard let glasses = IosMuseGadgetRegistry.shared.glasses else {
            setStatus("glasses bridge unavailable")
            return
        }
        let jpeg: Data? = await withCheckedContinuation { continuation in
            var resumed = false
            glasses.capturePhoto { data in
                if !resumed {
                    resumed = true
                    continuation.resume(returning: data as Data?)
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 30) {
                if !resumed {
                    resumed = true
                    continuation.resume(returning: nil)
                }
            }
        }
        guard let jpeg else {
            setStatus("frame capture failed")
            return
        }
        // Watch frames stay small/fast; only glasses.photo goes sharp.
        let fitted = LinkSession.fitJpeg(jpeg, maxBytes: 120 * 1024)
        guard let verdict = await endpointPost(
            path: "/watch/check", body: fitted, contentType: "image/jpeg",
            extraHeaders: ["X-Ember-Object-Memory": objectMemory ? "1" : "0"])
        else {
            consecutiveFailures += 1
            setStatus("endpoint unreachable (\(consecutiveFailures) in a row)")
            if consecutiveFailures >= 10 {
                stop(reason: "endpoint unreachable")
                glasses.speak(text: "Watch stopped. I could not reach Ember.")
            }
            return
        }
        consecutiveFailures = 0
        DispatchQueue.main.async { self.checks += 1 }
        if verdict["idle"] as? Bool == true {
            setStatus("idle: no triggers set and no tracked objects")
            return
        }
        let sightings = (verdict["sightings"] as? [String]) ?? []
        if !sightings.isEmpty {
            setStatus("sighting saved: \(sightings.joined(separator: ", "))")
        }
        guard verdict["alert"] as? Bool == true,
              let text = verdict["text"] as? String, !text.isEmpty else {
            if sightings.isEmpty { setStatus("checked, no match") }
            return
        }
        // Client-side cooldown on top of the endpoint's dedupe.
        if let last = lastAlertAt, Date().timeIntervalSince(last) < 120 { return }
        lastAlertAt = Date()
        DispatchQueue.main.async { self.alerts += 1 }
        setStatus("ALERT: \(text)")
        glasses.speak(text: "Alert. \(text)")
        _ = await LinkSession.shared.sendChat(
            message: "Watch alert from glasses: \(text)")
    }

    // Endpoint helpers (stable proxy URL + bearer token from panel).
    private func endpointRequest(path: String, method: String,
                                 body: Data?, contentType: String?,
                                 extraHeaders: [String: String] = [:]) async -> Data? {
        guard let token = GadgetStore.endpointToken,
              let url = URL(string: GadgetStore.endpointUrl + path) else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 45)
        req.httpMethod = method
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let contentType { req.setValue(contentType, forHTTPHeaderField: "Content-Type") }
        for (k, v) in extraHeaders { req.setValue(v, forHTTPHeaderField: k) }
        req.httpBody = body
        do {
            let (data, response) = try await URLSession.shared.data(for: req)
            guard let http = response as? HTTPURLResponse,
                  (200...299).contains(http.statusCode) else { return nil }
            return data
        } catch {
            return nil
        }
    }

    private func endpointPost(path: String, body: Data, contentType: String,
                              extraHeaders: [String: String] = [:]) async -> [String: Any]? {
        guard let data = await endpointRequest(
            path: path, method: "POST", body: body,
            contentType: contentType, extraHeaders: extraHeaders)
        else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    /// Management phrases ("watch for X", "where are my keys") go through
    /// the endpoint's deterministic command handling.
    func endpointChat(_ text: String) async -> String? {
        let payload: [String: Any] = [
            "model": "ember",
            "messages": [["role": "user", "content": text]],
        ]
        guard let body = try? JSONSerialization.data(withJSONObject: payload),
              let obj = await endpointPost(
                path: "/v1/chat/completions", body: body,
                contentType: "application/json"),
              let choices = obj["choices"] as? [[String: Any]],
              let message = choices.first?["message"] as? [String: Any],
              let content = message["content"] as? String
        else { return nil }
        return content
    }

    func endpointState() async -> [String: Any]? {
        guard let data = await endpointRequest(
            path: "/watch/state", method: "GET", body: nil, contentType: nil)
        else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }
}
