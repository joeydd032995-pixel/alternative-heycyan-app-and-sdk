import CoreBluetooth
import SwiftUI

/// Spike 1: Muse Gadget Link-setup BLE advertising + get_device_info responder.
///
/// Goal is only to answer one question: does the Muse app (Android, Allow
/// community devices) discover this iPhone peripheral and send
/// get_device_info / pairing_client_hello? No pairing crypto yet, no tokens.
///
/// Protocol constants mirror meta/muse-gadget-sdk (protocols README +
/// linux ble_setup/pairing/identity/framing, read 2026-12-28):
/// service 7fdd3d1c…, RX 4d593029…, TX d75dc4ca…, chunk framing
/// [0xFE, index, total, payload…] ≤160B packets, device_info JSON with
/// model "hatch_link", pairing_protocol 5, pairing_auth "none",
/// pairing_policy "confirm_app", node_id "gadget-xxxxxx",
/// device_id "hatch-link:<mac>", BLE name "MuseGadgetXXXXXX".
/// iOS advertising carries only local name + service UUIDs (no manufacturer
/// data) — whether the app scan accepts that is exactly what this tests.
final class MuseGadgetSpike: NSObject, ObservableObject {
    static let shared = MuseGadgetSpike()

    @Published var advertising = false
    @Published var log: [String] = []

    private var manager: CBPeripheralManager?
    private var txCharacteristic: CBMutableCharacteristic?
    private var subscribedCentrals: [CBCentral] = []
    private var pendingPackets: [Data] = []

    // Chunk reassembly state (strictly in order, like the Linux assembler).
    private var rxBuffer = Data()
    private var rxTotal = 0
    private var rxNext = 0

    private let serviceUUID = CBUUID(string: "7fdd3d1c-38ea-46cf-8b46-314ecf5f240c")
    private let rxUUID = CBUUID(string: "4d593029-28a2-4a6e-a1f0-3c2d5e8f9b01")
    private let txUUID = CBUUID(string: "d75dc4ca-7b2b-4e9c-8f0a-1d2e3f4a5b6c")

    /// Stable locally-administered MAC-shaped identity, generated once.
    var mac: String {
        let key = "museGadgetSpikeMac"
        if let saved = UserDefaults.standard.string(forKey: key) { return saved }
        var octets = (0..<6).map { _ in UInt8.random(in: 0...255) }
        octets[0] = (octets[0] & 0xFC) | 0x02 // unicast, locally administered
        let value = octets.map { String(format: "%02x", $0) }.joined(separator: ":")
        UserDefaults.standard.set(value, forKey: key)
        return value
    }

    var suffix: String { String(mac.replacingOccurrences(of: ":", with: "").suffix(6)) }
    var nodeId: String { "gadget-" + suffix }
    var bleName: String { "MuseGadget" + suffix.uppercased() }

    func toggle() { advertising ? stop() : start() }

    func start() {
        if manager == nil {
            manager = CBPeripheralManager(delegate: self, queue: .main)
        } else if manager?.state == .poweredOn {
            beginAdvertising()
        }
        note("start requested, name \(bleName)")
    }

    func stop() {
        manager?.stopAdvertising()
        advertising = false
        note("advertising stopped")
    }

    private func beginAdvertising() {
        guard let manager, manager.state == .poweredOn else { return }
        let rx = CBMutableCharacteristic(
            type: rxUUID,
            properties: [.write, .writeWithoutResponse],
            value: nil,
            permissions: [.writeable]
        )
        let tx = CBMutableCharacteristic(
            type: txUUID,
            properties: [.notify],
            value: nil,
            permissions: [.readable]
        )
        txCharacteristic = tx
        let service = CBMutableService(type: serviceUUID, primary: true)
        service.characteristics = [rx, tx]
        manager.removeAllServices()
        manager.add(service)
        manager.startAdvertising([
            CBAdvertisementDataLocalNameKey: bleName,
            CBAdvertisementDataServiceUUIDsKey: [serviceUUID],
        ])
        advertising = true
        note("advertising \(bleName) service \(serviceUUID.uuidString)")
    }

    private func note(_ line: String) {
        let stamp = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .medium)
        log.append("\(stamp) \(line)")
        if log.count > 40 { log.removeFirst(log.count - 40) }
        NSLog("MuseGadgetSpike %@", line)
    }

    // MARK: - Message handling

    private func feed(packet: Data) -> Data? {
        guard packet.first == 0xFE, packet.count >= 3 else { return packet }
        let index = Int(packet[1])
        let total = Int(packet[2])
        let fragment = packet.dropFirst(3)
        if total == 0 { resetRx(); return nil }
        if index == 0 || total != rxTotal { resetRx(); rxTotal = total }
        guard index == rxNext, index < rxTotal, rxBuffer.count + fragment.count <= 8192 else {
            resetRx(); return nil
        }
        rxBuffer.append(fragment)
        rxNext = index + 1
        guard rxNext >= rxTotal else { return nil }
        let message = rxBuffer
        resetRx()
        return message
    }

    private func resetRx() { rxBuffer = Data(); rxTotal = 0; rxNext = 0 }

    private func handle(message: Data) {
        let text = String(decoding: message, as: UTF8.self)
        let action = (try? JSONSerialization.jsonObject(with: message) as? [String: Any])?["action"] as? String
        note("RX action: \(action ?? "?") (\(message.count)B)")
        switch action {
        case "get_device_info":
            send(json: deviceInfo())
            note("TX device_info")
        case "pairing_client_hello":
            // Spike success marker: discovery + hello work. Full pairing is phase 2.
            note("HELLO RECEIVED — spike success, pairing not implemented yet")
        default:
            note("unhandled: \(String(text.prefix(120)))")
        }
    }

    private func deviceInfo() -> [String: Any] {
        [
            "type": "device_info",
            "node_id": nodeId,
            "version": "0.1.0-spike1",
            "device_id": "hatch-link:" + mac,
            "mac": mac,
            "model": "hatch_link",
            "pairing_protocol": 5,
            "pairing_auth": "none",
            "pairing_auth_epoch": 0,
            "pairing_policy": "confirm_app",
            "build_sha": "",
            "network_ready": true,
            "wifi": "optional",
        ]
    }

    private func send(json: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: json, options: [.sortedKeys]) else { return }
        // Chunk like the Linux encoder: ≤160B packets, 0xFE/index/total header.
        let usable = 160 - 3
        var fragments: [Data] = []
        var offset = 0
        while offset < data.count {
            fragments.append(data.subdata(in: offset..<min(offset + usable, data.count)))
            offset += usable
        }
        if fragments.isEmpty { fragments = [Data()] }
        for (index, fragment) in fragments.enumerated() {
            var packet = Data([0xFE, UInt8(index), UInt8(fragments.count)])
            packet.append(fragment)
            pendingPackets.append(packet)
        }
        drainPackets()
    }

    private func drainPackets() {
        guard let manager, let tx = txCharacteristic else { return }
        while let packet = pendingPackets.first {
            let centrals = subscribedCentrals.isEmpty ? nil : subscribedCentrals
            if manager.updateValue(packet, for: tx, onSubscribedCentrals: centrals) {
                pendingPackets.removeFirst()
                // 50ms stagger between frames, matching the Linux transport.
                if !pendingPackets.isEmpty {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in self?.drainPackets() }
                    return
                }
            } else {
                return // peripheralManagerIsReady will resume draining
            }
        }
    }
}

extension MuseGadgetSpike: CBPeripheralManagerDelegate {
    func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        note("bluetooth state: \(peripheral.state.rawValue)")
        if peripheral.state == .poweredOn, !advertising {
            beginAdvertising()
        }
    }

    func peripheralManagerDidStartAdvertising(_ peripheral: CBPeripheralManager, error: Error?) {
        if let error {
            advertising = false
            note("advertising error: \(error.localizedDescription)")
        } else {
            note("advertising started")
        }
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral, didSubscribeTo characteristic: CBCharacteristic) {
        subscribedCentrals.append(central)
        note("central subscribed (MTU \(central.maximumUpdateValueLength))")
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral, didUnsubscribeFrom characteristic: CBCharacteristic) {
        subscribedCentrals.removeAll { $0.identifier == central.identifier }
        note("central unsubscribed")
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, didReceiveWrite requests: [CBATTRequest]) {
        for request in requests {
            if let value = request.value, let message = feed(packet: value) {
                handle(message: message)
            }
            peripheral.respond(to: request, withResult: .success)
        }
    }

    func peripheralManagerIsReady(toUpdateSubscribers peripheral: CBPeripheralManager) {
        drainPackets()
    }
}

/// Floating toggle + status overlay so Joey can start advertising and
/// screenshot the log without digging through settings.
struct MuseGadgetSpikeOverlay: View {
    @ObservedObject var spike = MuseGadgetSpike.shared
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .trailing, spacing: 8) {
            if expanded {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Muse Gadget Spike 1").font(.headline)
                    Text(spike.bleName).font(.caption.monospaced())
                    ForEach(Array(spike.log.suffix(12).enumerated()), id: \.offset) { _, line in
                        Text(line).font(.caption2.monospaced()).lineLimit(2)
                    }
                    Button(spike.advertising ? "Stop advertising" : "Start advertising") {
                        spike.toggle()
                    }
                    .buttonStyle(.borderedProminent)
                }
                .padding(12)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
                .frame(maxWidth: 320)
            }
            Button(expanded ? "Hide gadget spike" : "Gadget spike") {
                expanded.toggle()
            }
            .font(.caption)
            .padding(8)
            .background(.ultraThinMaterial, in: Capsule())
        }
        .padding()
    }
}
