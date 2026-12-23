import Foundation

// MARK: - V2 Framing (a5 a5 | type | seq | payload_len | crc16 | payload)

enum MiBandV2PacketType: UInt8 {
    case nack = 0
    case ack = 1
    case sessionConfig = 2
    case data = 3
}

enum MiBandV2Channel: UInt8 {
    case protobuf = 1
    case data = 2
    case activity = 5
}

enum MiBandV2DataOpcode: UInt8 {
    case plaintext = 1
    case encrypted = 2
}

struct MiBandV2Frame {
    let type: MiBandV2PacketType
    let seq: UInt8
    let payload: Data
    let channel: UInt8?
    let dataOpcode: UInt8?
    let dataBody: Data?
}

enum MiBandV2Framing {
    static let preamble = Data([0xA5, 0xA5])
    static let maxPayloadLength = 0xFC00

    static func encodeFrame(type: MiBandV2PacketType, seq: UInt8, payload: Data) -> Data {
        let crc = MiBandCrypto.crc16ARC(payload)
        var out = Data(capacity: 8 + payload.count)
        out.append(preamble)
        out.append(type.rawValue & 0x0F)
        out.append(seq)
        var lenLE = UInt16(payload.count).littleEndian
        var crcLE = crc.littleEndian
        withUnsafeBytes(of: &lenLE) { out.append(contentsOf: $0) }
        withUnsafeBytes(of: &crcLE) { out.append(contentsOf: $0) }
        out.append(payload)
        return out
    }

    static func encodeSessionConfigStart(seq: UInt8 = 0) -> Data {
        let payload = Data([
            0x01, // START_SESSION_REQUEST
            // KEY_VERSION = 01.00.00
            0x01, 0x03, 0x00, 0x01, 0x00, 0x00,
            // KEY_MAX_PACKET_SIZE = 0xFC00 (64512)
            0x02, 0x02, 0x00, 0x00, 0xFC,
            // KEY_TX_WIN = 0x0020 (32)
            0x03, 0x02, 0x00, 0x20, 0x00,
            // KEY_SEND_TIMEOUT = 0x2710 (10000 ms)
            0x04, 0x02, 0x00, 0x10, 0x27
        ])
        return encodeFrame(type: .sessionConfig, seq: seq, payload: payload)
    }

    static func encodeAck(seq: UInt8) -> Data {
        encodeFrame(type: .ack, seq: seq, payload: Data())
    }

    static func encodeDataFrame(
        seq: UInt8,
        channel: MiBandV2Channel,
        body: Data,
        keys: MiBandSessionKeys?,
        encrypted: Bool
    ) throws -> Data {
        let opcode: MiBandV2DataOpcode
        let wireBody: Data
        if encrypted {
            guard let keys else { throw MiBandCryptoError.invalidKeyLength }
            opcode = .encrypted
            wireBody = try MiBandCrypto.aes128CTRCrypt(
                key: keys.encryptionKey,
                iv: keys.encryptionKey,
                data: body
            )
        } else {
            opcode = .plaintext
            wireBody = body
        }

        var payload = Data(capacity: 2 + wireBody.count)
        payload.append(channel.rawValue & 0x0F)
        payload.append(opcode.rawValue)
        payload.append(wireBody)
        return encodeFrame(type: .data, seq: seq, payload: payload)
    }
}

final class MiBandV2StreamDecoder {
    private var buffer: [UInt8] = []

    func reset() {
        buffer.removeAll()
    }

    func feed(_ chunk: Data) -> [MiBandV2Frame] {
        buffer.append(contentsOf: chunk)
        var frames: [MiBandV2Frame] = []

        while true {
            if buffer.count < 2 { break }
            if buffer[0] != 0xA5 || buffer[1] != 0xA5 {
                if let nextStart = findPreamble(startingAt: 1) {
                    buffer.removeSubrange(0..<nextStart)
                    continue
                } else {
                    if buffer.last == 0xA5 {
                        buffer = [0xA5]
                    } else {
                        buffer.removeAll()
                    }
                    break
                }
            }

            if buffer.count < 8 { break }

            let rawType = buffer[2] & 0x0F
            guard let pktType = MiBandV2PacketType(rawValue: rawType) else {
                buffer.removeFirst()
                continue
            }

            let seq = buffer[3]
            let payloadLen = Int(UInt16(buffer[4]) | (UInt16(buffer[5]) << 8))
            let givenCRC = UInt16(buffer[6]) | (UInt16(buffer[7]) << 8)

            if payloadLen > MiBandV2Framing.maxPayloadLength {
                buffer.removeFirst()
                continue
            }

            let totalLen = 8 + payloadLen
            if buffer.count < totalLen { break }

            let payloadBytes = Array(buffer[8..<totalLen])
            let payload = Data(payloadBytes)
            let calcCRC = MiBandCrypto.crc16ARC(payload)
            if calcCRC != givenCRC {
                buffer.removeFirst()
                continue
            }

            buffer.removeSubrange(0..<totalLen)

            if pktType == .data && payloadBytes.count >= 2 {
                frames.append(
                    MiBandV2Frame(
                        type: pktType,
                        seq: seq,
                        payload: payload,
                        channel: payloadBytes[0] & 0x0F,
                        dataOpcode: payloadBytes[1],
                        dataBody: Data(payloadBytes[2...])
                    )
                )
            } else {
                frames.append(
                    MiBandV2Frame(
                        type: pktType,
                        seq: seq,
                        payload: payload,
                        channel: nil,
                        dataOpcode: nil,
                        dataBody: nil
                    )
                )
            }
        }

        return frames
    }

    private func findPreamble(startingAt start: Int) -> Int? {
        guard buffer.count >= start + 2 else { return nil }
        for idx in start..<(buffer.count - 1) {
            if buffer[idx] == 0xA5 && buffer[idx + 1] == 0xA5 {
                return idx
            }
        }
        return nil
    }
}

// MARK: - Protobuf2 Wire Primitives

struct PBField {
    enum Value {
        case varint(UInt64)
        case fixed64(Data)
        case bytes(Data)
        case fixed32(Data)
    }

    let number: Int
    let value: Value
}

enum PBWire {
    static func encodeVarint(_ value: UInt64) -> Data {
        var v = value
        var out = Data()
        while true {
            let byte = UInt8(v & 0x7F)
            v >>= 7
            if v != 0 {
                out.append(byte | 0x80)
            } else {
                out.append(byte)
                return out
            }
        }
    }

    static func varint(_ field: Int, _ value: UInt64) -> Data {
        var out = encodeVarint(UInt64((field << 3) | 0))
        out.append(encodeVarint(value))
        return out
    }

    static func float(_ field: Int, _ value: Float) -> Data {
        var out = encodeVarint(UInt64((field << 3) | 5))
        var bits = value.bitPattern.littleEndian
        withUnsafeBytes(of: &bits) { out.append(contentsOf: $0) }
        return out
    }

    static func bytes(_ field: Int, _ data: Data) -> Data {
        var out = encodeVarint(UInt64((field << 3) | 2))
        out.append(encodeVarint(UInt64(data.count)))
        out.append(data)
        return out
    }

    static func string(_ field: Int, _ text: String) -> Data {
        bytes(field, Data(text.utf8))
    }

    static func parse(_ data: Data) -> [PBField] {
        var fields: [PBField] = []
        let bytes = Array(data)
        var pos = 0

        func readVarint() -> UInt64? {
            var result: UInt64 = 0
            var shift: UInt64 = 0
            while pos < bytes.count {
                let b = bytes[pos]
                pos += 1
                result |= UInt64(b & 0x7F) << shift
                if (b & 0x80) == 0 {
                    return result
                }
                shift += 7
                if shift >= 64 { return nil }
            }
            return nil
        }

        while pos < bytes.count {
            guard let tag = readVarint() else { break }
            let fieldNum = Int(tag >> 3)
            let wireType = Int(tag & 0x07)

            switch wireType {
            case 0:
                guard let v = readVarint() else { return fields }
                fields.append(PBField(number: fieldNum, value: .varint(v)))
            case 1:
                guard pos + 8 <= bytes.count else { return fields }
                let slice = Data(bytes[pos..<(pos + 8)])
                pos += 8
                fields.append(PBField(number: fieldNum, value: .fixed64(slice)))
            case 2:
                guard let len64 = readVarint() else { return fields }
                let len = Int(len64)
                guard len >= 0, pos + len <= bytes.count else { return fields }
                let slice = Data(bytes[pos..<(pos + len)])
                pos += len
                fields.append(PBField(number: fieldNum, value: .bytes(slice)))
            case 5:
                guard pos + 4 <= bytes.count else { return fields }
                let slice = Data(bytes[pos..<(pos + 4)])
                pos += 4
                fields.append(PBField(number: fieldNum, value: .fixed32(slice)))
            default:
                return fields
            }
        }
        return fields
    }

    static func lastVarint(_ fields: [PBField], number: Int) -> UInt64? {
        for f in fields.reversed() where f.number == number {
            if case .varint(let v) = f.value { return v }
        }
        return nil
    }

    static func lastBytes(_ fields: [PBField], number: Int) -> Data? {
        for f in fields.reversed() where f.number == number {
            if case .bytes(let d) = f.value { return d }
        }
        return nil
    }

    static func allBytes(_ fields: [PBField], number: Int) -> [Data] {
        fields.compactMap { f in
            guard f.number == number, case .bytes(let d) = f.value else { return nil }
            return d
        }
    }

    static func lastString(_ fields: [PBField], number: Int) -> String? {
        guard let d = lastBytes(fields, number: number) else { return nil }
        return String(data: d, encoding: .utf8)
    }
}

// MARK: - MiWear Commands (Auth / System / RPK)

enum MiBandDeviceIdentityMode: UInt64, CaseIterable, Identifiable {
    case ios = 1
    case androidSpoof = 0

    var id: UInt64 { rawValue }
    var label: String {
        switch self {
        case .ios: return "iOS (1)"
        case .androidSpoof: return "Android 偽裝 (0)"
        }
    }
}

struct MiBandCommand {
    let type: UInt64
    let subtype: UInt64?
    let status: UInt64?
    let fields: [PBField]

    var authBytes: Data? { PBWire.lastBytes(fields, number: 3) }
    var systemBytes: Data? { PBWire.lastBytes(fields, number: 4) }
    var rpkBytes: Data? { PBWire.lastBytes(fields, number: 22) }
}

struct MiBandDeviceInfo {
    let serialNumber: String
    let firmware: String
    let model: String
}

struct MiBandBatteryInfo {
    let level: Int?
    let state: Int?
}

struct MiBandRpkApp: Identifiable, Hashable {
    let packageName: String
    let fingerprint: Data
    let name: String

    var id: String { packageName }
    var shortFingerprint: String {
        let hex = MiBandCrypto.hexString(fingerprint)
        return hex.isEmpty ? "—" : String(hex.prefix(12))
    }
}

enum MiBandProtocol {
    static let cmdAuth: UInt64 = 1
    static let cmdSystem: UInt64 = 2
    static let cmdRpk: UInt64 = 20

    static let authSubtypeNonce: UInt64 = 26
    static let authSubtypeConfirm: UInt64 = 27

    static let sysSubtypeBattery: UInt64 = 1
    static let sysSubtypeDeviceInfo: UInt64 = 2

    static let rpkSubtypeList: UInt64 = 0
    static let rpkSubtypeLaunch: UInt64 = 4
    static let rpkSubtypeLaunched: UInt64 = 6
    static let rpkSubtypeSyncStatus: UInt64 = 7
    static let rpkSubtypeMessage: UInt64 = 8
    static let rpkSubtypeWearMessage: UInt64 = 9

    static func encodeCommand(
        type: UInt64,
        subtype: UInt64? = nil,
        auth: Data? = nil,
        system: Data? = nil,
        rpk: Data? = nil
    ) -> Data {
        var out = PBWire.varint(1, type)
        if let subtype { out.append(PBWire.varint(2, subtype)) }
        if let auth { out.append(PBWire.bytes(3, auth)) }
        if let system { out.append(PBWire.bytes(4, system)) }
        if let rpk { out.append(PBWire.bytes(22, rpk)) }
        return out
    }

    static func decodeCommand(_ data: Data) -> MiBandCommand {
        let fields = PBWire.parse(data)
        return MiBandCommand(
            type: PBWire.lastVarint(fields, number: 1) ?? 0,
            subtype: PBWire.lastVarint(fields, number: 2),
            status: PBWire.lastVarint(fields, number: 100),
            fields: fields
        )
    }

    // Auth
    static func encodeAuthStep1(appNonce: Data) -> Data {
        let appVerify = PBWire.bytes(1, appNonce)
        let account = PBWire.bytes(30, appVerify)
        return encodeCommand(type: cmdAuth, subtype: authSubtypeNonce, auth: account)
    }

    static func decodeAuthDeviceVerify(_ authBytes: Data) -> (deviceNonce: Data, deviceHMAC: Data)? {
        let accFields = PBWire.parse(authBytes)
        guard let dvData = PBWire.lastBytes(accFields, number: 31) else { return nil }
        let dvFields = PBWire.parse(dvData)
        guard let nonce = PBWire.lastBytes(dvFields, number: 1),
              let mac = PBWire.lastBytes(dvFields, number: 2)
        else { return nil }
        return (nonce, mac)
    }

    static func encodeCompanionDevice(
        deviceType: MiBandDeviceIdentityMode,
        phoneName: String = "BandNav-iOS",
        apiLevel: Float = 34.0,
        region: String = "TW"
    ) -> Data {
        var out = PBWire.varint(1, deviceType.rawValue)
        out.append(PBWire.float(2, apiLevel))
        out.append(PBWire.string(3, phoneName))
        out.append(PBWire.varint(4, 224))
        out.append(PBWire.string(5, region))
        return out
    }

    static func encodeAuthStep2Confirm(encryptedNonces: Data, encryptedDeviceInfo: Data) -> Data {
        var confirm = PBWire.bytes(1, encryptedNonces)
        confirm.append(PBWire.bytes(2, encryptedDeviceInfo))
        let account = PBWire.bytes(32, confirm)
        return encodeCommand(type: cmdAuth, subtype: authSubtypeConfirm, auth: account)
    }

    // System
    static func encodeBatteryRequest() -> Data {
        encodeCommand(type: cmdSystem, subtype: sysSubtypeBattery)
    }

    static func encodeDeviceInfoRequest() -> Data {
        encodeCommand(type: cmdSystem, subtype: sysSubtypeDeviceInfo)
    }

    static func decodeBattery(_ systemBytes: Data) -> MiBandBatteryInfo? {
        let sysFields = PBWire.parse(systemBytes)
        guard let powerData = PBWire.lastBytes(sysFields, number: 2) else { return nil }
        let powerFields = PBWire.parse(powerData)
        guard let batData = PBWire.lastBytes(powerFields, number: 1) else { return nil }
        let batFields = PBWire.parse(batData)
        return MiBandBatteryInfo(
            level: PBWire.lastVarint(batFields, number: 1).map(Int.init),
            state: PBWire.lastVarint(batFields, number: 2).map(Int.init)
        )
    }

    static func decodeDeviceInfo(_ systemBytes: Data) -> MiBandDeviceInfo? {
        let sysFields = PBWire.parse(systemBytes)
        guard let infoData = PBWire.lastBytes(sysFields, number: 3) else { return nil }
        let infoFields = PBWire.parse(infoData)
        return MiBandDeviceInfo(
            serialNumber: PBWire.lastString(infoFields, number: 1) ?? "",
            firmware: PBWire.lastString(infoFields, number: 2) ?? "",
            model: PBWire.lastString(infoFields, number: 4) ?? ""
        )
    }

    // RPK (Type 20)
    static func encodeRpkListRequest() -> Data {
        encodeCommand(type: cmdRpk, subtype: rpkSubtypeList)
    }

    static func decodeRpkList(_ rpkBytes: Data) -> [MiBandRpkApp] {
        let rpkFields = PBWire.parse(rpkBytes)
        guard let listData = PBWire.lastBytes(rpkFields, number: 1) else { return [] }
        let listFields = PBWire.parse(listData)
        return PBWire.allBytes(listFields, number: 1).compactMap { itemData in
            let itemFields = PBWire.parse(itemData)
            guard let pkg = PBWire.lastString(itemFields, number: 1), !pkg.isEmpty else { return nil }
            let sha = PBWire.lastBytes(itemFields, number: 2) ?? Data()
            let name = PBWire.lastString(itemFields, number: 5) ?? pkg
            return MiBandRpkApp(packageName: pkg, fingerprint: sha, name: name)
        }
    }

    private static func encodeRpkRef(_ app: MiBandRpkApp) -> Data {
        var out = PBWire.string(1, app.packageName)
        if !app.fingerprint.isEmpty {
            out.append(PBWire.bytes(2, app.fingerprint))
        }
        return out
    }

    static func encodeRpkLaunch(_ app: MiBandRpkApp, uri: String? = nil) -> Data {
        var launch = PBWire.bytes(1, encodeRpkRef(app))
        launch.append(PBWire.string(2, uri ?? app.packageName))
        let rpk = PBWire.bytes(6, launch)
        return encodeCommand(type: cmdRpk, subtype: rpkSubtypeLaunch, rpk: rpk)
    }

    static func encodeRpkSyncStatus(_ app: MiBandRpkApp, connected: Bool = true) -> Data {
        var status = PBWire.bytes(1, encodeRpkRef(app))
        status.append(PBWire.varint(2, connected ? 1 : 2))
        let rpk = PBWire.bytes(8, status)
        return encodeCommand(type: cmdRpk, subtype: rpkSubtypeSyncStatus, rpk: rpk)
    }

    static func encodeRpkMessage(_ app: MiBandRpkApp, payload: Data) -> Data {
        var msg = PBWire.bytes(1, encodeRpkRef(app))
        msg.append(PBWire.bytes(2, payload))
        let rpk = PBWire.bytes(9, msg)
        return encodeCommand(type: cmdRpk, subtype: rpkSubtypeMessage, rpk: rpk)
    }

    static func decodeRpkLaunched(_ rpkBytes: Data) -> MiBandRpkApp? {
        let rpkFields = PBWire.parse(rpkBytes)
        guard let refData = PBWire.lastBytes(rpkFields, number: 5) else { return nil }
        let refFields = PBWire.parse(refData)
        guard let pkg = PBWire.lastString(refFields, number: 1), !pkg.isEmpty else { return nil }
        return MiBandRpkApp(
            packageName: pkg,
            fingerprint: PBWire.lastBytes(refFields, number: 2) ?? Data(),
            name: pkg
        )
    }

    static func decodeRpkMessage(_ rpkBytes: Data) -> (app: MiBandRpkApp?, payload: Data) {
        let rpkFields = PBWire.parse(rpkBytes)
        guard let msgData = PBWire.lastBytes(rpkFields, number: 9) else { return (nil, Data()) }
        let msgFields = PBWire.parse(msgData)
        var app: MiBandRpkApp?
        if let refData = PBWire.lastBytes(msgFields, number: 1) {
            let refFields = PBWire.parse(refData)
            if let pkg = PBWire.lastString(refFields, number: 1), !pkg.isEmpty {
                app = MiBandRpkApp(
                    packageName: pkg,
                    fingerprint: PBWire.lastBytes(refFields, number: 2) ?? Data(),
                    name: pkg
                )
            }
        }
        let payload = PBWire.lastBytes(msgFields, number: 2) ?? Data()
        return (app, payload)
    }
}
