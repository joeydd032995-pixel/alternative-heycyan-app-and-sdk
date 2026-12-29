import Foundation

/// Hand-rolled proto3 subset (varint + length-delimited) for
/// NoiseTransportFrame and the service envelopes (session-spec.md §2.3/§3).
enum Proto {
    static func varint(_ value: UInt64) -> Data {
        var out = Data()
        var v = value
        repeat {
            var byte = UInt8(v & 0x7F)
            v >>= 7
            if v != 0 { byte |= 0x80 }
            out.append(byte)
        } while v != 0
        return out
    }

    static func tag(_ field: Int, _ wire: Int) -> Data {
        varint(UInt64(field << 3 | wire))
    }

    static func int64Field(_ field: Int, _ value: Int64) -> Data {
        if value == 0 { return Data() }
        return tag(field, 0) + varint(UInt64(bitPattern: value))
    }

    static func uint32Field(_ field: Int, _ value: UInt32) -> Data {
        if value == 0 { return Data() }
        return tag(field, 0) + varint(UInt64(value))
    }

    static func boolField(_ field: Int, _ value: Bool) -> Data {
        if !value { return Data() }
        return tag(field, 0) + Data([1])
    }

    static func bytesField(_ field: Int, _ value: Data) -> Data {
        if value.isEmpty { return Data() }
        return tag(field, 2) + varint(UInt64(value.count)) + value
    }

    static func stringField(_ field: Int, _ value: String) -> Data {
        bytesField(field, Data(value.utf8))
    }

    struct Reader {
        var data: Data
        var offset = 0
        var remaining: Int { data.count - offset }

        mutating func readVarint() -> UInt64? {
            var result: UInt64 = 0
            var shift = 0
            while offset < data.count, shift < 70 {
                let byte = data[offset]
                offset += 1
                result |= UInt64(byte & 0x7F) << shift
                if byte & 0x80 == 0 { return result }
                shift += 7
            }
            return nil
        }

        mutating func readBytes() -> Data? {
            guard let length = readVarint(), length <= UInt64(remaining) else { return nil }
            let slice = data.subdata(in: offset..<(offset + Int(length)))
            offset += Int(length)
            return slice
        }

        mutating func skip(wire: Int) -> Bool {
            switch wire {
            case 0: return readVarint() != nil
            case 2: return readBytes() != nil
            case 1:
                guard remaining >= 8 else { return false }
                offset += 8
                return true
            case 5:
                guard remaining >= 4 else { return false }
                offset += 4
                return true
            default:
                return false
            }
        }
    }

    struct Field {
        var number: Int
        var wire: Int
        var varintValue: UInt64 = 0
        var bytesValue = Data()
    }

    static func parse(_ data: Data) -> [Field]? {
        var reader = Reader(data: data)
        var fields: [Field] = []
        while reader.remaining > 0 {
            guard let key = reader.readVarint() else { return nil }
            let number = Int(key >> 3)
            let wire = Int(key & 7)
            guard number > 0 else { return nil }
            var field = Field(number: number, wire: wire)
            switch wire {
            case 0:
                guard let value = reader.readVarint() else { return nil }
                field.varintValue = value
            case 2:
                guard let bytes = reader.readBytes() else { return nil }
                field.bytesValue = bytes
            case 1, 5:
                let count = wire == 1 ? 8 : 4
                guard reader.remaining >= count else { return nil }
                field.bytesValue = reader.data.subdata(in: reader.offset..<(reader.offset + count))
                reader.offset += count
            default:
                return nil
            }
            fields.append(field)
        }
        return fields
    }
}

/// NoiseTransportFrame chunking/reassembly.
enum TransportFrame {
    static let maxPayload = 65489

    static func encodeChunks(_ message: Data) -> [Data] {
        let total = max(1, (message.count + maxPayload - 1) / maxPayload)
        let chunkId = Int64.random(in: Int64.min...Int64.max)
        var frames: [Data] = []
        for index in 0..<total {
            let start = index * maxPayload
            let end = min(start + maxPayload, message.count)
            let payload = message.isEmpty ? Data() : message.subdata(in: start..<end)
            var frame = Data()
            frame.append(Proto.int64Field(1, chunkId))
            frame.append(Proto.uint32Field(2, UInt32(index)))
            frame.append(Proto.uint32Field(3, UInt32(total)))
            frame.append(Proto.bytesField(4, payload))
            frames.append(frame)
        }
        return frames
    }

    final class Assembler {
        private struct Pending {
            var total: Int
            var parts: [Int: Data] = [:]
            var bytes = 0
            var started = Date()
        }
        private var pending: [Int64: Pending] = [:]
        private(set) var poisoned = false

        /// Returns assembled message, nil if incomplete; poisoned on violation.
        func feed(_ frameData: Data) -> Data? {
            guard !poisoned, let fields = Proto.parse(frameData) else {
                poisoned = true
                return nil
            }
            var chunkId: Int64 = 0
            var index = 0
            var total = 1
            var payload = Data()
            for field in fields {
                switch (field.number, field.wire) {
                case (1, 0): chunkId = Int64(bitPattern: field.varintValue)
                case (2, 0): index = Int(field.varintValue)
                case (3, 0): total = Int(field.varintValue)
                case (4, 2): payload = field.bytesValue
                default: break
                }
            }
            guard total >= 1, total <= 256, index >= 0, index < total,
                  payload.count <= TransportFrame.maxPayload else {
                poisoned = true
                return nil
            }
            if total == 1 { return payload }
            let now = Date()
            pending = pending.filter { now.timeIntervalSince($0.value.started) < 60 }
            var entry = pending[chunkId] ?? Pending(total: total)
            guard entry.total == total, entry.parts[index] == nil else {
                poisoned = true
                return nil
            }
            entry.parts[index] = payload
            entry.bytes += payload.count
            guard entry.bytes <= 16 * 1024 * 1024, pending.count <= 16 else {
                poisoned = true
                return nil
            }
            if entry.parts.count == total {
                pending.removeValue(forKey: chunkId)
                var out = Data()
                for i in 0..<total { out.append(entry.parts[i] ?? Data()) }
                return out
            }
            pending[chunkId] = entry
            return nil
        }
    }
}

/// Service envelopes.
enum Envelope {
    static let serviceDaemon = 0
    static let serviceGadget = 6

    static func request(service: Int, streamId: Int64, verb: String, path: String,
                        headers: [(String, String)], body: Data, endBody: Bool) -> Data {
        var appReq = Data()
        appReq.append(Proto.stringField(1, verb))
        appReq.append(Proto.stringField(2, path))
        for (key, value) in headers {
            var header = Data()
            header.append(Proto.stringField(1, key))
            header.append(Proto.stringField(2, value))
            appReq.append(Proto.bytesField(3, header))
        }
        appReq.append(Proto.bytesField(4, body))
        appReq.append(Proto.boolField(5, endBody))

        var frame = Data()
        frame.append(Proto.int64Field(1, streamId))
        frame.append(Proto.bytesField(2, appReq))

        var outer = Data()
        if service != 0 { outer.append(Proto.uint32Field(1, UInt32(service))) }
        outer.append(Proto.bytesField(2, frame))
        return outer
    }

    static func bodyChunk(service: Int, streamId: Int64, data: Data, endBody: Bool) -> Data {
        var chunk = Data()
        chunk.append(Proto.bytesField(1, data))
        chunk.append(Proto.boolField(2, endBody))
        var frame = Data()
        frame.append(Proto.int64Field(1, streamId))
        frame.append(Proto.bytesField(4, chunk))
        var outer = Data()
        if service != 0 { outer.append(Proto.uint32Field(1, UInt32(service))) }
        outer.append(Proto.bytesField(2, frame))
        return outer
    }

    static func reset(service: Int, streamId: Int64, code: Int, reason: String) -> Data {
        var reset = Data()
        reset.append(Proto.uint32Field(1, UInt32(code)))
        reset.append(Proto.stringField(2, reason))
        var frame = Data()
        frame.append(Proto.int64Field(1, streamId))
        frame.append(Proto.bytesField(5, reset))
        var outer = Data()
        if service != 0 { outer.append(Proto.uint32Field(1, UInt32(service))) }
        outer.append(Proto.bytesField(2, frame))
        return outer
    }

    struct Inbound {
        var streamId: Int64 = 0
        var kind: String = "" // response | body_chunk | reset | request
        var status: Int = 0
        var headers: [(String, String)] = []
        var body = Data()
        var endBody = false
        var resetCode = 0
        var resetReason = ""
    }

    static func parseResponse(_ message: Data) -> Inbound? {
        guard let outer = Proto.parse(message) else { return nil }
        var payload: Data?
        for field in outer where field.number == 1 && field.wire == 2 {
            payload = field.bytesValue
        }
        guard let payload, !payload.isEmpty, let frameFields = Proto.parse(payload) else { return nil }
        var inbound = Inbound()
        for field in frameFields {
            switch (field.number, field.wire) {
            case (1, 0):
                inbound.streamId = Int64(bitPattern: field.varintValue)
            case (2, 2):
                inbound.kind = "request"
            case (3, 2):
                inbound.kind = "response"
                guard let appFields = Proto.parse(field.bytesValue) else { return nil }
                for app in appFields {
                    switch (app.number, app.wire) {
                    case (1, 0): inbound.status = Int(Int32(bitPattern: UInt32(truncatingIfNeeded: app.varintValue)))
                    case (2, 2):
                        if let headerFields = Proto.parse(app.bytesValue) {
                            var key = ""
                            var value = ""
                            for hf in headerFields where hf.wire == 2 {
                                if hf.number == 1 { key = String(decoding: hf.bytesValue, as: UTF8.self) }
                                if hf.number == 2 { value = String(decoding: hf.bytesValue, as: UTF8.self) }
                            }
                            inbound.headers.append((key, value))
                        }
                    case (3, 2): inbound.body = app.bytesValue
                    case (4, 0): inbound.endBody = app.varintValue != 0
                    default: break
                    }
                }
            case (4, 2):
                inbound.kind = "body_chunk"
                guard let chunkFields = Proto.parse(field.bytesValue) else { return nil }
                for chunk in chunkFields {
                    switch (chunk.number, chunk.wire) {
                    case (1, 2): inbound.body = chunk.bytesValue
                    case (2, 0): inbound.endBody = chunk.varintValue != 0
                    default: break
                    }
                }
            case (5, 2):
                inbound.kind = "reset"
                if let resetFields = Proto.parse(field.bytesValue) {
                    for reset in resetFields {
                        switch (reset.number, reset.wire) {
                        case (1, 0): inbound.resetCode = Int(reset.varintValue)
                        case (2, 2): inbound.resetReason = String(decoding: reset.bytesValue, as: UTF8.self)
                        default: break
                        }
                    }
                }
            default:
                break
            }
        }
        return inbound
    }
}
