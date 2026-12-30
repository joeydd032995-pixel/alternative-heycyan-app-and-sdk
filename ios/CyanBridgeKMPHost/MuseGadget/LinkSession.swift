import AVFoundation
import CyanBridgeShared
import Foundation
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
/// of trusting a half-open one. iOS can still kill the app under memory
/// pressure or if Joey force-quits it; nothing here can prevent that.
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

    func note(_ line: String) {
        DispatchQueue.main.async {
            let stamp = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .medium)
            self.log.append("\(stamp) \(line)")
            if self.log.count > 80 { self.log.removeFirst(self.log.count - 80) }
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
              AVAudioSession.InterruptionType(rawValue: raw) == .ended else { return }
        let options = (info[AVAudioSessionInterruptionOptionKey] as? UInt)
            .map { AVAudioSession.InterruptionOptions(rawValue: $0) } ?? []
        if options.contains(.shouldResume) {
            note("audio interruption ended; resuming keep-alive")
            startKeepAlive()
        }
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
                try? audio.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            }
            try? audio.setActive(true)
            if self.silentPlayer == nil {
                self.silentPlayer = try? AVAudioPlayer(data: Self.silentWav())
                self.silentPlayer?.numberOfLoops = -1
                self.silentPlayer?.volume = 0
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

    /// 1s of 8kHz mono 16-bit silence, generated so no asset is needed.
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
        wav.append(Data(count: dataBytes))
        return wav
    }

    // MARK: - Lifecycle

    func connect() {
        wantConnected = true
        UserDefaults.standard.set(true, forKey: "museGadgetWantConnected")
        failures = 0
        if backgroundPersistence { startKeepAlive() }
        guard !runLoopActive else { return }
        runLoopActive = true
        Task { await runLoop() }
    }

    func disconnect() {
        wantConnected = false
        UserDefaults.standard.set(false, forKey: "museGadgetWantConnected")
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
            var delay = min(2.0 * pow(2.0, Double(failures)), 60)
            if outcome == "auth" || outcome == "forbidden" { delay = max(delay, 15) }
            if let registeredAt, Date().timeIntervalSince(registeredAt) >= 30 {
                failures = 0
                if outcome == "closed" { delay = 1 }
            }
            failures += 1
            note("reconnect in \(Int(delay))s (\(outcome))")
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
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
                    }
                }
            }
        }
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
                "description": "Capture a still from the YO1PLUS glasses camera and deliver it into the main chat as a viewable image message (the invoke result itself is not rendered as an image). Returns payload {delivered_to_chat, message_id, bytes}; if chat delivery fails, falls back to {format:\"jpeg-base64\", data_base64}. Timeout 35s.",
                "required": [String: Any](),
                "optional": [String: Any](),
                "timeout_ms": 35000,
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
                    + "glasses.photo captures a still and posts it into the main chat as a viewable image message; read it there, the invoke result carries only delivery metadata (base64 fallback only if delivery fails). "
                    + "glasses.speak speaks text aloud. glasses.status reports connection/battery. "
                    + "Session persists in the background (silent-audio keep-alive) while connected in the app; invokes land with the phone pocketed or locked unless iOS killed the app or Joey force-quit it.",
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
                self.sendResult(id: id, ok: true, payload: ["spoken": true])
            case "glasses.status":
                let status = IosMuseGadgetRegistry.shared.glasses?.status() ?? "glasses bridge unavailable"
                self.sendResult(id: id, ok: true, payload: ["status": status])
            case "glasses.photo":
                guard let glasses = IosMuseGadgetRegistry.shared.glasses else {
                    self.sendResult(id: id, ok: false, error: "glasses bridge unavailable")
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
                    self.sendResult(id: id, ok: false, error: "photo capture failed or timed out")
                    return
                }
                let fitted = Self.fitJpeg(jpeg, maxBytes: 180 * 1024)
                // The jpeg-base64 result convention (ESP32 camera.capture)
                // is not rendered as a viewable image for the agent, so
                // deliver the frame through the chat image path instead:
                // it lands in the main chat as an image message. Keep the
                // base64 payload only as a fallback if delivery fails.
                if let messageId = await self.sendChat(
                    message: "Glasses photo (captured via glasses.photo).",
                    imageJpeg: fitted) {
                    self.sendResult(id: id, ok: true, payload: [
                        "delivered_to_chat": true,
                        "message_id": messageId,
                        "bytes": fitted.count,
                    ])
                } else {
                    self.sendResult(id: id, ok: true, payload: [
                        "delivered_to_chat": false,
                        "format": "jpeg-base64",
                        "data_base64": fitted.base64EncodedString(),
                    ])
                }
            default:
                self.sendResult(id: id, ok: false, error: "unsupported command: \(command)")
            }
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

    static func fitJpeg(_ data: Data, maxBytes: Int) -> Data {
        if data.count <= maxBytes { return data }
        guard let image = UIImage(data: data) else { return data }
        var quality: CGFloat = 0.7
        var scale: CGFloat = 1.0
        while quality > 0.2 {
            let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
            let renderer = UIGraphicsImageRenderer(size: size)
            let resized = renderer.image { _ in image.draw(in: CGRect(origin: .zero, size: size)) }
            if let jpeg = resized.jpegData(compressionQuality: quality), jpeg.count <= maxBytes {
                return jpeg
            }
            quality -= 0.15
            scale *= 0.75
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
