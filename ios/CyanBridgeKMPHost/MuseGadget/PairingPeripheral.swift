import CoreBluetooth
import Foundation

/// Link-setup v5 pairing peripheral: advertising, get_device_info,
/// pairing_client_hello -> pairing_ready, encrypted records,
/// pairing_confirmed (+ sdk_token), wifi_scan, provision_v2 with
/// fetch_vms verification, auth_ok. Reimplemented from pairing-spec.md.
final class PairingPeripheral: NSObject, ObservableObject {
    static let shared = PairingPeripheral()

    @Published var advertising = false
    @Published var paired = GadgetStore.isPaired
    @Published var log: [String] = []

    private var manager: CBPeripheralManager?
    private var txCharacteristic: CBMutableCharacteristic?
    private var subscribedCentrals: [CBCentral] = []
    private var pendingPackets: [Data] = []
    private var wantAdvertising = false

    private var rxBuffer = Data()
    private var rxTotal = 0
    private var rxNext = 0

    private var session: PairingSession?
    private var plaintextBlocked = false
    private var provisioning = false

    private let serviceUUID = CBUUID(string: "7fdd3d1c-38ea-46cf-8b46-314ecf5f240c")
    private let rxUUID = CBUUID(string: "4d593029-28a2-4a6e-a1f0-3c2d5e8f9b01")
    private let txUUID = CBUUID(string: "d75dc4ca-7b2b-4e9c-8f0a-1d2e3f4a5b6c")

    func note(_ line: String) {
        DispatchQueue.main.async {
            let stamp = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .medium)
            self.log.append("\(stamp) \(line)")
            if self.log.count > 60 { self.log.removeFirst(self.log.count - 60) }
            NSLog("MuseGadget %@", line)
        }
    }

    func start() {
        wantAdvertising = true
        if manager == nil {
            manager = CBPeripheralManager(delegate: self, queue: .main)
        } else if manager?.state == .poweredOn {
            beginAdvertising()
        }
        note("pairing start requested, name \(GadgetStore.bleName)")
    }

    func stop() {
        wantAdvertising = false
        manager?.stopAdvertising()
        advertising = false
        resetSession()
        note("advertising stopped")
    }

    private func beginAdvertising() {
        guard let manager, manager.state == .poweredOn else { return }
        let rx = CBMutableCharacteristic(
            type: rxUUID, properties: [.write, .writeWithoutResponse],
            value: nil, permissions: [.writeable])
        let tx = CBMutableCharacteristic(
            type: txUUID, properties: [.read, .notify],
            value: nil, permissions: [.readable])
        txCharacteristic = tx
        let service = CBMutableService(type: serviceUUID, primary: true)
        service.characteristics = [rx, tx]
        manager.removeAllServices()
        manager.add(service)
        manager.startAdvertising([
            CBAdvertisementDataLocalNameKey: GadgetStore.bleName,
            CBAdvertisementDataServiceUUIDsKey: [serviceUUID],
        ])
        advertising = true
        note("advertising \(GadgetStore.bleName)")
    }

    private func resetSession() {
        session = nil
        plaintextBlocked = false
        provisioning = false
        rxBuffer = Data()
        rxTotal = 0
        rxNext = 0
    }

    // MARK: - Framing

    private func feed(packet: Data) -> Data? {
        guard packet.first == 0xFE, packet.count >= 3 else { return packet }
        let index = Int(packet[1])
        let total = Int(packet[2])
        let fragment = packet.dropFirst(3)
        if total == 0 { resetRx(); return nil }
        if index == 0 || total != rxTotal { resetRx(); rxTotal = total }
        guard index == rxNext, index < rxTotal, rxBuffer.count + fragment.count <= 8192 else {
            resetRx()
            return nil
        }
        rxBuffer.append(fragment)
        rxNext = index + 1
        guard rxNext >= rxTotal else { return nil }
        let message = rxBuffer
        resetRx()
        return message
    }

    private func resetRx() { rxBuffer = Data(); rxTotal = 0; rxNext = 0 }

    private func sendRaw(_ data: Data) {
        let cap = min(subscribedCentrals.first?.maximumUpdateValueLength ?? 160, 160)
        let usable = max(20, cap - 3)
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

    private func sendBare(_ status: String) {
        // Pre-hello plaintext errors: bare ASCII, single packet, no chunk header.
        pendingPackets.append(Data(status.utf8))
        drainPackets()
    }

    private func drainPackets() {
        guard let manager, let tx = txCharacteristic else { return }
        while let packet = pendingPackets.first {
            let centrals = subscribedCentrals.isEmpty ? nil : subscribedCentrals
            if manager.updateValue(packet, for: tx, onSubscribedCentrals: centrals) {
                pendingPackets.removeFirst()
                if !pendingPackets.isEmpty {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                        self?.drainPackets()
                    }
                    return
                }
            } else {
                return
            }
        }
    }

    private func sendStatus(_ status: String, sdkToken: String? = nil) {
        if let session, let envelope = session.sealStatus(status, sdkToken: sdkToken) {
            sendRaw(Data(envelope.utf8))
            note("TX status \(status)")
        } else if !plaintextBlocked,
                  ["error_encryption_required", "error_pairing_invalid_hello",
                   "error_pairing_unavailable", "error_pairing_decrypt"].contains(status) {
            sendBare(status)
            note("TX bare \(status)")
        } else {
            note("status \(status) suppressed (no session)")
        }
    }

    // MARK: - Dispatch

    private func handle(message: Data) {
        guard let obj = (try? JSONSerialization.jsonObject(with: message)) as? [String: Any],
              let action = obj["action"] as? String else {
            note("RX invalid command (\(message.count)B)")
            sendStatus("error_invalid_command")
            return
        }
        note("RX \(action) (\(message.count)B)")
        switch action {
        case "get_device_info":
            sendRaw(Data(deviceInfo().utf8))
            note("TX device_info")
        case "pairing_client_hello":
            handleHello(obj)
        case "pairing_encrypted":
            handleEncrypted(obj)
        default:
            if plaintextBlocked {
                note("plaintext \(action) ignored post-hello")
            } else if ["provision", "provision_v2", "wifi_scan", "ota", "device.ota",
                       "unpair", "set_wifi", "set_auth"].contains(action) {
                sendStatus("error_encryption_required")
            } else {
                sendStatus("error_unknown_action")
            }
        }
    }

    private func deviceInfo() -> String {
        "{\"type\":\"device_info\",\"node_id\":\"\(GadgetStore.nodeId)\","
            + "\"version\":\"\(GadgetStore.firmwareVersion)\","
            + "\"device_id\":\"\(GadgetStore.deviceId)\",\"mac\":\"\(GadgetStore.mac)\","
            + "\"model\":\"hatch_link\",\"pairing_protocol\":5,\"pairing_auth\":\"none\","
            + "\"pairing_auth_epoch\":0,\"pairing_policy\":\"confirm_app\",\"build_sha\":\"\","
            + "\"network_ready\":true,\"wifi\":\"optional\"}"
    }

    private func handleHello(_ obj: [String: Any]) {
        resetSession()
        guard let (newSession, ready) = PairingSession.start(hello: obj) else {
            note("hello invalid")
            sendStatus("error_pairing_invalid_hello")
            return
        }
        session = newSession
        plaintextBlocked = true
        sendRaw(Data(ready.utf8))
        note("TX pairing_ready, awaiting client_finished")
    }

    private func handleEncrypted(_ obj: [String: Any]) {
        guard let session, let plain = session.open(envelope: obj) else {
            note("decrypt failed; session reset")
            let wasBlocked = plaintextBlocked
            resetSession()
            if !wasBlocked { sendBare("error_pairing_decrypt") }
            return
        }
        guard let inner = (try? JSONSerialization.jsonObject(with: plain)) as? [String: Any],
              let action = inner["action"] as? String else {
            sendStatus("error_invalid_command")
            return
        }
        note("RX decrypted \(action)")
        switch action {
        case "pairing_client_finished":
            guard session.state == .waitFinished, session.rxCount == 1,
                  inner.count == 1 else {
                note("bad client_finished; session reset")
                resetSession()
                return
            }
            session.markReady()
            sendStatus("pairing_confirmed", sdkToken: GadgetStore.sdkToken)
            note("pairing confirmed")
        case "get_device_info":
            sendRaw(Data(deviceInfo().utf8))
        case "wifi_scan":
            guard session.state != .waitFinished else {
                sendStatus("error_pairing_confirm_required")
                return
            }
            let result = "{\"type\":\"wifi_scan_result\",\"networks\":"
                + "[{\"ssid\":\"Use current connection\",\"rssi\":-40,\"secure\":false}]}"
            if let envelope = session.seal(plaintext: result) {
                sendRaw(Data(envelope.utf8))
                note("TX wifi_scan_result")
            }
        case "provision_v2":
            handleProvision(inner, session: session)
        default:
            if session.state == .waitFinished {
                sendStatus("error_pairing_confirm_required")
            } else {
                sendStatus("error_unknown_action")
            }
        }
    }

    private func handleProvision(_ obj: [String: Any], session: PairingSession) {
        func text(_ key: String) -> String { obj[key] as? String ?? "" }
        guard obj["ssid"] is String, obj["password"] is String,
              !text("access_token").isEmpty, !text("refresh_token").isEmpty,
              text("token_type") == "device" else {
            sendStatus("error_missing_credentials")
            return
        }
        for key in ["api_url", "api_url_v2"] {
            let value = text(key)
            if !value.isEmpty, !MuseApi.allowedBases.contains(value) {
                sendStatus("error_invalid_host")
                return
            }
        }
        let noiseHost = text("noise_host")
        if !noiseHost.isEmpty, noiseHost != MuseApi.allowedNoiseHost {
            sendStatus("error_invalid_host")
            return
        }
        if provisioning {
            sendStatus("error_operation_in_progress")
            return
        }
        guard session.state == .ready || session.state == .provisioning else {
            sendStatus("error_pairing_confirm_required")
            return
        }
        provisioning = true
        session.markProvisioning()

        var preferred = text("preferred_vm_id")
        if preferred.isEmpty || preferred.count > 64
            || !preferred.allSatisfy({ $0.isASCII && $0 > " " && $0 <= "~" }) {
            preferred = ""
        }
        let pairing = GadgetStore.Pairing(
            accessToken: text("access_token"),
            refreshToken: text("refresh_token"),
            savedAt: Date().timeIntervalSince1970,
            nodeId: GadgetStore.nodeId,
            username: text("username"),
            apiUrlV2: text("api_url_v2"),
            noiseHost: noiseHost,
            preferredVmId: preferred)

        sendStatus("wifi_connecting")
        sendStatus("wifi_connected")
        note("provision_v2 received; verifying via fetch_vms")
        Task { [weak self] in
            guard let self else { return }
            let base = MuseApi.allowedBases.contains(pairing.apiUrlV2)
                ? pairing.apiUrlV2 : MuseApi.defaultBase
            let (status, vms) = await MuseApi.fetchVms(base: base, accessToken: pairing.accessToken)
            await MainActor.run {
                self.provisioning = false
                guard status == 200, !vms.isEmpty else {
                    self.note("fetch_vms verify failed status \(status)")
                    self.sendStatus("auth_failed")
                    return
                }
                GadgetStore.pairing = pairing
                self.paired = true
                self.sendStatus("auth_ok")
                self.note("PAIRED auth_ok, \(vms.count) VM(s)")
                LinkSession.shared.note("pairing stored; session can connect")
            }
        }
    }
}

extension PairingPeripheral: CBPeripheralManagerDelegate {
    func peripheralManagerDidUpdateState(_ peripheral: CBPeripheralManager) {
        note("bluetooth state \(peripheral.state.rawValue)")
        if peripheral.state == .poweredOn, wantAdvertising, !advertising {
            beginAdvertising()
        }
    }

    func peripheralManagerDidStartAdvertising(_ peripheral: CBPeripheralManager, error: Error?) {
        if let error {
            advertising = false
            note("advertising error \(error.localizedDescription)")
        } else {
            note("advertising started")
        }
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral,
                           didSubscribeTo characteristic: CBCharacteristic) {
        subscribedCentrals.append(central)
        note("central subscribed MTU \(central.maximumUpdateValueLength)")
    }

    func peripheralManager(_ peripheral: CBPeripheralManager, central: CBCentral,
                           didUnsubscribeFrom characteristic: CBCharacteristic) {
        subscribedCentrals.removeAll { $0.identifier == central.identifier }
        note("central unsubscribed; session reset")
        resetSession()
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
