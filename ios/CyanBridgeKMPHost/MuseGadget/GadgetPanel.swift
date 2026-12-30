import CyanBridgeShared
import SwiftUI

/// Muse Gadget panel: pairing, SDK token, session connect, route toggle,
/// test actions, logs. Endpoint route stays the fallback.
struct MuseGadgetOverlay: View {
    @ObservedObject var pairing = PairingPeripheral.shared
    @ObservedObject var session = LinkSession.shared
    @ObservedObject var watch = WatchEngine.shared
    @State private var expanded = false
    @State private var sdkTokenField = ""
    @State private var chatField = ""
    @State private var watchField = ""
    @State private var endpointTokenField = ""

    var body: some View {
        VStack(alignment: .trailing, spacing: 8) {
            if expanded {
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Muse Gadget").font(.headline)
                        Text("\(GadgetStore.bleName) · \(GadgetStore.nodeId)")
                            .font(.caption.monospaced())
                        Text(pairing.paired ? "Paired" : "Not paired")
                            .font(.caption.bold())
                        Text(session.registered ? "Session registered"
                             : session.connected ? "Session connecting" : "Session off")
                            .font(.caption)

                        SecureField("SDK token (mgst_…)", text: $sdkTokenField)
                            .textFieldStyle(.roundedBorder)
                            .font(.caption)
                        HStack {
                            Button("Save token") {
                                GadgetStore.sdkToken = sdkTokenField.trimmingCharacters(in: .whitespaces)
                                sdkTokenField = ""
                                pairing.note("sdk token saved to Keychain")
                            }
                            Button(pairing.advertising ? "Stop pairing" : "Start pairing") {
                                pairing.advertising ? pairing.stop() : pairing.start()
                            }
                        }
                        .font(.caption)
                        .buttonStyle(.bordered)

                        HStack {
                            Button(session.connected ? "Disconnect" : "Connect session") {
                                session.connected ? session.disconnect() : session.connect()
                            }
                            Button("Unpair") {
                                GadgetStore.unpair()
                                pairing.paired = false
                                session.disconnect()
                                pairing.note("unpaired locally")
                            }
                        }
                        .font(.caption)
                        .buttonStyle(.bordered)

                        Toggle("Use SDK route (off = endpoint fallback)", isOn: $session.useSdkRoute)
                            .font(.caption)
                        Toggle("Background persistence (silent audio)", isOn: $session.backgroundPersistence)
                            .font(.caption)
                        Text(session.keepAliveActive ? "Keep-alive active: session survives pocket/lock"
                             : "Keep-alive off")
                            .font(.caption)
                        // Screenshot this block + log below if the session
                        // dies in the background; it names the killer.
                        Text(session.diagnostics)
                            .font(.caption2.monospaced())
                            .textSelection(.enabled)

                        HStack {
                            TextField("Ask Ember…", text: $chatField)
                                .textFieldStyle(.roundedBorder)
                                .font(.caption)
                            Button("Send") {
                                let text = chatField
                                chatField = ""
                                Task { await askAndSpeak(text: text, image: nil) }
                            }
                            .font(.caption)
                            .buttonStyle(.bordered)
                        }
                        HStack {
                            Button("Photo ask") {
                                Task { await photoAsk() }
                            }
                            Button("Speak test") {
                                IosMuseGadgetRegistry.shared.glasses?.speak(text: "Gadget speak test.")
                            }
                        }
                        .font(.caption)
                        .buttonStyle(.bordered)

                        Divider()
                        Text("Watch triggers + object memory").font(.caption.bold())
                        Text(watch.statusLine).font(.caption)
                        Picker("Check every", selection: $watch.intervalPreset) {
                            Text("5s").tag(5.0)
                            Text("10s").tag(10.0)
                            Text("15s").tag(15.0)
                            Text("30s").tag(30.0)
                            Text("60s").tag(60.0)
                        }
                        .pickerStyle(.segmented)
                        if watch.intervalPreset < 15 {
                            Text("Fast cadence: heavy battery + vision-call burn. Alerts still deduped (5 min server, 2 min client).")
                                .font(.caption2)
                        }
                        Toggle("Object memory (update last-seen on watch frames)",
                               isOn: $watch.objectMemory)
                            .font(.caption)
                        HStack {
                            TextField("Watch for… (e.g. a red car)", text: $watchField)
                                .textFieldStyle(.roundedBorder)
                                .font(.caption)
                            Button(watch.running ? "Stop watch" : "Start watch") {
                                if watch.running {
                                    watch.stop()
                                } else {
                                    let target = watchField
                                    watchField = ""
                                    Task {
                                        let summary = await watch.start(
                                            target: target.isEmpty ? nil : target,
                                            interval: nil, maxMinutes: nil,
                                            objectMemory: nil)
                                        session.note(summary)
                                        IosMuseGadgetRegistry.shared.glasses?.speak(text: summary)
                                    }
                                }
                            }
                        }
                        .font(.caption)
                        .buttonStyle(.bordered)
                        HStack {
                            SecureField("Endpoint token (ember-…)", text: $endpointTokenField)
                                .textFieldStyle(.roundedBorder)
                                .font(.caption)
                            Button("Save") {
                                GadgetStore.endpointToken =
                                    endpointTokenField.trimmingCharacters(in: .whitespaces)
                                endpointTokenField = ""
                                session.note("endpoint token saved to Keychain")
                            }
                        }
                        .font(.caption)
                        .buttonStyle(.bordered)
                        Text(GadgetStore.endpointToken == nil
                             ? "Endpoint token not saved yet (same key as remote model server)"
                             : "Endpoint token saved")
                            .font(.caption)

                        ForEach(Array((pairing.log + session.log).suffix(20).enumerated()), id: \.offset) { _, line in
                            Text(line).font(.caption2.monospaced()).lineLimit(2)
                        }
                    }
                    .padding(12)
                }
                .frame(maxWidth: 340, maxHeight: 520)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
            }
            Button(expanded ? "Hide gadget" : "Muse gadget") {
                expanded.toggle()
            }
            .font(.caption)
            .padding(8)
            .background(.ultraThinMaterial, in: Capsule())
        }
        .padding()
    }

    private func photoAsk() async {
        guard let glasses = IosMuseGadgetRegistry.shared.glasses else {
            session.note("glasses bridge unavailable")
            return
        }
        let jpeg: Data? = await withCheckedContinuation { continuation in
            var resumed = false
            glasses.capturePhotoFullRes { data in
                if !resumed {
                    resumed = true
                    continuation.resume(returning: data as Data?)
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 180) {
                if !resumed {
                    resumed = true
                    continuation.resume(returning: nil)
                }
            }
        }
        guard let jpeg else {
            session.note("photo capture failed")
            return
        }
        await askAndSpeak(text: "Describe what is in front of me briefly.", image: jpeg)
    }

    private func askAndSpeak(text: String, image: Data?) async {
        guard session.connected else {
            session.note("connect session first")
            return
        }
        var replyText = ""
        var done = false
        let streamId = session.subscribe { event in
            let payload = event["payload"] as? [String: Any] ?? [:]
            switch event["event"] as? String {
            case "delta.text_append":
                replyText += payload["text"] as? String ?? ""
            case "delta.message_done", "message.assistant":
                if let display = payload["display_text"] as? String, !display.isEmpty {
                    replyText = display
                } else if let content = payload["content"] as? String, !content.isEmpty {
                    replyText = content
                }
                done = true
            default:
                break
            }
        }
        _ = streamId
        let ack = await session.sendChat(message: text, imageJpeg: image)
        guard ack != nil else { return }
        for _ in 0..<120 where !done {
            try? await Task.sleep(nanoseconds: 500_000_000)
        }
        let spoken = replyText.trimmingCharacters(in: .whitespacesAndNewlines)
        session.note("reply: \(String(spoken.prefix(120)))")
        if !spoken.isEmpty {
            IosMuseGadgetRegistry.shared.glasses?.speak(text: spoken)
        }
    }
}
