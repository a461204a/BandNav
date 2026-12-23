import CommonCrypto
import CryptoKit
import Foundation
import Security

struct MiBandSessionKeys {
    let decryptionKey: Data   // watch -> phone (16 bytes)
    let encryptionKey: Data   // phone -> watch (16 bytes)
    let decryptionNonce: Data // 4 bytes
    let encryptionNonce: Data // 4 bytes

    func ccmNonce(base4: Data, counter: UInt32 = 0) -> Data {
        var nonce = Data(capacity: 12)
        nonce.append(base4.prefix(4))
        var zero: UInt32 = 0
        var leCounter = counter.littleEndian
        withUnsafeBytes(of: &zero) { nonce.append(contentsOf: $0) }
        withUnsafeBytes(of: &leCounter) { nonce.append(contentsOf: $0) }
        return nonce
    }
}

enum MiBandCryptoError: LocalizedError {
    case invalidKeyLength
    case invalidNonceLength
    case randomGenerationFailed
    case aesFailed(CCCryptorStatus)

    var errorDescription: String? {
        switch self {
        case .invalidKeyLength: return "AuthKey 長度錯誤（需為 16 bytes / 32 位十六進位字元）"
        case .invalidNonceLength: return "Nonce 長度錯誤"
        case .randomGenerationFailed: return "無法產生隨機數"
        case .aesFailed(let status): return "AES 加密失敗（狀態碼 \(status)）"
        }
    }
}

enum MiBandCrypto {
    static func randomBytes(count: Int) throws -> Data {
        var bytes = [UInt8](repeating: 0, count: count)
        let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
        guard status == errSecSuccess else {
            throw MiBandCryptoError.randomGenerationFailed
        }
        return Data(bytes)
    }

    /// 支援純 32 位 hex 或帶 0x 前綴的字串，從整段文字中擷取第一組 32 位 hex AuthKey。
    static func parseAuthKey(_ text: String) -> Data? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let pattern = "(?:0[xX])?([0-9a-fA-F]{32})"
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)),
              let range = Range(match.range(at: 1), in: trimmed)
        else {
            return nil
        }
        return dataFromHex(String(trimmed[range]))
    }

    static func dataFromHex(_ hex: String) -> Data? {
        guard hex.count % 2 == 0 else { return nil }
        var data = Data(capacity: hex.count / 2)
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            data.append(byte)
            index = next
        }
        return data
    }

    static func hexString(_ data: Data) -> String {
        data.map { String(format: "%02x", $0) }.joined()
    }

    static func redactedKey(_ key: Data) -> String {
        let hex = hexString(key)
        guard hex.count >= 8 else { return "****" }
        return "0x\(hex.prefix(4))****\(hex.suffix(4))"
    }

    /// CRC-16/ARC (poly 0x8005 reflected -> 0xA001, init 0x0000, xorout 0x0000)
    static func crc16ARC(_ data: Data) -> UInt16 {
        var crc: UInt16 = 0
        for byte in data {
            crc ^= UInt16(byte)
            for _ in 0..<8 {
                if (crc & 1) != 0 {
                    crc = (crc >> 1) ^ 0xA001
                } else {
                    crc >>= 1
                }
            }
        }
        return crc
    }

    static func hmacSHA256(key: Data, message: Data) -> Data {
        let symKey = SymmetricKey(data: key)
        let mac = HMAC<SHA256>.authenticationCode(for: message, using: symKey)
        return Data(mac)
    }

    /// HKDF-SHA256 (RFC 5869): salt = appNonce || deviceNonce, IKM = authKey, info = "miwear-auth", L = 64
    static func deriveSessionKeys(authKey: Data, appNonce: Data, deviceNonce: Data) throws -> MiBandSessionKeys {
        guard authKey.count == 16 else { throw MiBandCryptoError.invalidKeyLength }
        var salt = Data(capacity: appNonce.count + deviceNonce.count)
        salt.append(appNonce)
        salt.append(deviceNonce)

        let prk = hmacSHA256(key: salt, message: authKey)
        let info = Data("miwear-auth".utf8)
        var okm = Data(capacity: 64)
        var previous = Data()
        var counter: UInt8 = 1

        while okm.count < 64 {
            var input = Data(capacity: previous.count + info.count + 1)
            input.append(previous)
            input.append(info)
            input.append(counter)
            previous = hmacSHA256(key: prk, message: input)
            okm.append(previous)
            counter &+= 1
        }

        return MiBandSessionKeys(
            decryptionKey: Data(okm[0..<16]),
            encryptionKey: Data(okm[16..<32]),
            decryptionNonce: Data(okm[32..<36]),
            encryptionNonce: Data(okm[36..<40])
        )
    }

    /// 單一 16-byte 區塊的 AES-128-ECB 加密（CommonCrypto）
    static func aes128ECBBlock(key: Data, block: [UInt8]) throws -> [UInt8] {
        guard key.count == kCCKeySizeAES128, block.count == kCCBlockSizeAES128 else {
            throw MiBandCryptoError.invalidKeyLength
        }
        var out = [UInt8](repeating: 0, count: kCCBlockSizeAES128)
        var outLen = 0
        let status: CCCryptorStatus = key.withUnsafeBytes { keyPtr in
            block.withUnsafeBytes { inPtr in
                out.withUnsafeMutableBytes { outPtr in
                    CCCrypt(
                        CCOperation(kCCEncrypt),
                        CCAlgorithm(kCCAlgorithmAES),
                        CCOptions(kCCOptionECBMode),
                        keyPtr.baseAddress,
                        kCCKeySizeAES128,
                        nil,
                        inPtr.baseAddress,
                        kCCBlockSizeAES128,
                        outPtr.baseAddress,
                        kCCBlockSizeAES128,
                        &outLen
                    )
                }
            }
        }
        guard status == kCCSuccess else {
            throw MiBandCryptoError.aesFailed(status)
        }
        return out
    }

    /// RFC 3610 AES-128-CCM 加密（AAD 為空、nonce = 12 bytes、tagLength = 4 bytes）
    static func aes128CCMEncrypt(key: Data, nonce12: Data, plaintext: Data, tagLength: Int = 4) throws -> Data {
        guard key.count == 16 else { throw MiBandCryptoError.invalidKeyLength }
        guard nonce12.count == 12 else { throw MiBandCryptoError.invalidNonceLength }

        let nonceBytes = Array(nonce12)
        let plainBytes = Array(plaintext)
        let lVal = 15 - nonceBytes.count // 3
        let lPrime = UInt8(lVal - 1)     // 2
        let mPrime = UInt8((tagLength - 2) / 2) // 1 (for tagLength = 4)

        // 1. CBC-MAC 計算認證標籤 T
        var b0 = [UInt8](repeating: 0, count: 16)
        b0[0] = (mPrime << 3) | lPrime
        for i in 0..<12 { b0[1 + i] = nonceBytes[i] }
        let msgLen = plainBytes.count
        b0[13] = UInt8((msgLen >> 16) & 0xFF)
        b0[14] = UInt8((msgLen >> 8) & 0xFF)
        b0[15] = UInt8(msgLen & 0xFF)

        var x = try aes128ECBBlock(key: key, block: b0)

        var offset = 0
        while offset < plainBytes.count {
            var block = [UInt8](repeating: 0, count: 16)
            let chunkLen = min(16, plainBytes.count - offset)
            for i in 0..<chunkLen {
                block[i] = plainBytes[offset + i]
            }
            for i in 0..<16 {
                block[i] ^= x[i]
            }
            x = try aes128ECBBlock(key: key, block: block)
            offset += 16
        }

        let rawTag = Array(x.prefix(tagLength))

        // 2. CTR 模式加密明文與標籤
        func counterBlock(_ counter: Int) -> [UInt8] {
            var a = [UInt8](repeating: 0, count: 16)
            a[0] = lPrime
            for i in 0..<12 { a[1 + i] = nonceBytes[i] }
            a[13] = UInt8((counter >> 16) & 0xFF)
            a[14] = UInt8((counter >> 8) & 0xFF)
            a[15] = UInt8(counter & 0xFF)
            return a
        }

        let s0 = try aes128ECBBlock(key: key, block: counterBlock(0))
        var encryptedTag = [UInt8](repeating: 0, count: tagLength)
        for i in 0..<tagLength {
            encryptedTag[i] = rawTag[i] ^ s0[i]
        }

        var output = [UInt8](repeating: 0, count: plainBytes.count + tagLength)
        var counter = 1
        offset = 0
        while offset < plainBytes.count {
            let si = try aes128ECBBlock(key: key, block: counterBlock(counter))
            let chunkLen = min(16, plainBytes.count - offset)
            for i in 0..<chunkLen {
                output[offset + i] = plainBytes[offset + i] ^ si[i]
            }
            counter += 1
            offset += 16
        }
        for i in 0..<tagLength {
            output[plainBytes.count + i] = encryptedTag[i]
        }

        return Data(output)
    }

    /// AES-128-CTR（NIST SP 800-38A Big-Endian 128-bit counter，加解密相同）
    static func aes128CTRCrypt(key: Data, iv: Data, data: Data) throws -> Data {
        guard key.count == 16, iv.count == 16 else { throw MiBandCryptoError.invalidKeyLength }
        if data.isEmpty { return Data() }

        var counter = Array(iv)
        let input = Array(data)
        var output = [UInt8](repeating: 0, count: input.count)
        var offset = 0

        while offset < input.count {
            let keystream = try aes128ECBBlock(key: key, block: counter)
            let chunkLen = min(16, input.count - offset)
            for i in 0..<chunkLen {
                output[offset + i] = input[offset + i] ^ keystream[i]
            }
            incrementBigEndianCounter(&counter)
            offset += 16
        }
        return Data(output)
    }

    private static func incrementBigEndianCounter(_ counter: inout [UInt8]) {
        for index in stride(from: counter.count - 1, through: 0, by: -1) {
            let (next, overflow) = counter[index].addingReportingOverflow(1)
            counter[index] = next
            if !overflow { break }
        }
    }
}
