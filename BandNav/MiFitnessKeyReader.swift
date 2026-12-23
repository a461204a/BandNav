import Foundation
import Security
import SQLite3

struct ExtractedBandKey: Identifiable, Hashable {
    let id = UUID()
    let name: String
    let authKeyHex: String
    let sourceHint: String
}

enum AuthKeyStore {
    private static let service = "com.dadi.bandnav.authkey"
    private static let account = "primary-miband-authkey"

    static func save(_ hexKey: String) -> Bool {
        guard let parsed = MiBandCrypto.parseAuthKey(hexKey) else { return false }
        let normalized = MiBandCrypto.hexString(parsed)
        let data = Data(normalized.utf8)

        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]

        let attributes: [String: Any] = [
            kSecValueData as String: data
        ]

        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess {
            return true
        }

        var addQuery = query
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        return SecItemAdd(addQuery as CFDictionary, nil) == errSecSuccess
    }

    static func loadHex() -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess,
              let data = result as? Data,
              let hex = String(data: data, encoding: .utf8)
        else {
            return nil
        }
        return hex
    }

    static func clear() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
    }
}

enum MiFitnessKeyReader {
    /// 從使用者在 iOS「檔案」挑選的 Mi Fitness 資料夾或 manifest.sqlite 檔案解析 32 位 hex AuthKey。
    static func extractKeys(from pickedURL: URL) -> [ExtractedBandKey] {
        let accessed = pickedURL.startAccessingSecurityScopedResource()
        defer {
            if accessed { pickedURL.stopAccessingSecurityScopedResource() }
        }

        var sqliteFiles: [URL] = []
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: pickedURL.path, isDirectory: &isDirectory) {
            if isDirectory.boolValue {
                if let enumerator = FileManager.default.enumerator(
                    at: pickedURL,
                    includingPropertiesForKeys: [.isRegularFileKey],
                    options: [.skipsHiddenFiles]
                ) {
                    for case let fileURL as URL in enumerator {
                        if fileURL.lastPathComponent == "manifest.sqlite" {
                            sqliteFiles.append(fileURL)
                        }
                    }
                }
            } else if pickedURL.pathExtension.lowercased() == "sqlite" || pickedURL.lastPathComponent == "manifest.sqlite" {
                sqliteFiles.append(pickedURL)
            }
        }

        // 優先掃描 VirtualDevice_registerList 路徑下的 manifest.sqlite
        sqliteFiles.sort { lhs, rhs in
            let lPri = lhs.path.contains("VirtualDevice_registerList") ? 0 : 1
            let rPri = rhs.path.contains("VirtualDevice_registerList") ? 0 : 1
            return lPri < rPri
        }

        var found: [ExtractedBandKey] = []
        var seenHex: Set<String> = []

        for dbURL in sqliteFiles {
            let items = readYYKVDatabase(at: dbURL)
            for item in items {
                let normalized = item.authKeyHex.lowercased()
                if seenHex.insert(normalized).inserted {
                    found.append(
                        ExtractedBandKey(
                            name: item.name,
                            authKeyHex: normalized,
                            sourceHint: item.sourceHint
                        )
                    )
                }
            }
        }
        return found
    }

    private static func readYYKVDatabase(at dbURL: URL) -> [ExtractedBandKey] {
        // 先複製到暫存目錄再以唯讀方式開啟，避免 SQLite WAL / 權限鎖定問題
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("bandnav-key-\(UUID().uuidString)")
        let tempDB = tempDir.appendingPathComponent("manifest.sqlite")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        do {
            try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: dbURL, to: tempDB)
            for suffix in ["-wal", "-shm"] {
                let sidecar = URL(fileURLWithPath: dbURL.path + suffix)
                if FileManager.default.fileExists(atPath: sidecar.path) {
                    try? FileManager.default.copyItem(at: sidecar, to: URL(fileURLWithPath: tempDB.path + suffix))
                }
            }
        } catch {
            return []
        }

        var db: OpaquePointer?
        guard sqlite3_open_v2(tempDB.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let db else {
            return []
        }
        defer { sqlite3_close(db) }

        let sql = "SELECT key, filename, inline_data FROM manifest;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            return []
        }
        defer { sqlite3_finalize(stmt) }

        let dataFolder = dbURL.deletingLastPathComponent().appendingPathComponent("data")
        var results: [ExtractedBandKey] = []

        while sqlite3_step(stmt) == SQLITE_ROW {
            let keyName = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? ""
            let filename = sqlite3_column_text(stmt, 1).map { String(cString: $0) }

            var payloadData: Data?
            if let blobPtr = sqlite3_column_blob(stmt, 2) {
                let blobSize = Int(sqlite3_column_bytes(stmt, 2))
                if blobSize > 0 {
                    payloadData = Data(bytes: blobPtr, count: blobSize)
                }
            }
            if payloadData == nil, let filename, !filename.isEmpty {
                let externalURL = dataFolder.appendingPathComponent(filename)
                payloadData = try? Data(contentsOf: externalURL)
            }

            guard let data = payloadData else { continue }
            results.append(contentsOf: parseKeysFromBlob(data, sourceHint: keyName.isEmpty ? dbURL.lastPathComponent : keyName))
        }

        return results
    }

    private static func parseKeysFromBlob(_ data: Data, sourceHint: String) -> [ExtractedBandKey] {
        var extracted: [ExtractedBandKey] = []

        // 1. 嘗試解析為 Property List（binary plist / xml plist）
        if let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) {
            walkAny(plist, sourceHint: sourceHint, into: &extracted)
        }

        // 2. 嘗試解析為 JSON
        if extracted.isEmpty, let json = try? JSONSerialization.jsonObject(with: data, options: []) {
            walkAny(json, sourceHint: sourceHint, into: &extracted)
        }

        // 3. 保底：在二進位資料中搜尋 "encryptKey" 或 "authKey" 附近的 32 位 hex 字串
        if extracted.isEmpty {
            let ascii = String(decoding: data, as: UTF8.self)
            for marker in ["encryptKey", "authKey", "encrypt_key"] {
                var searchRange = ascii.startIndex..<ascii.endIndex
                while let range = ascii.range(of: marker, range: searchRange) {
                    let windowEnd = ascii.index(range.upperBound, offsetBy: 96, limitedBy: ascii.endIndex) ?? ascii.endIndex
                    let snippet = String(ascii[range.upperBound..<windowEnd])
                    if let keyData = MiBandCrypto.parseAuthKey(snippet) {
                        extracted.append(
                            ExtractedBandKey(
                                name: "偵測到的手環",
                                authKeyHex: MiBandCrypto.hexString(keyData),
                                sourceHint: "\(sourceHint) (\(marker))"
                            )
                        )
                    }
                    searchRange = range.upperBound..<ascii.endIndex
                }
            }
        }

        return extracted
    }

    private static func walkAny(_ value: Any, sourceHint: String, into results: inout [ExtractedBandKey]) {
        if let dict = value as? [String: Any] {
            let deviceName = (dict["name"] as? String)
                ?? (dict["deviceName"] as? String)
                ?? (dict["model"] as? String)
                ?? "小米穿戴裝置"

            for keyField in ["encryptKey", "authKey", "encrypt_key"] {
                if let rawStr = dict[keyField] as? String,
                   let keyData = MiBandCrypto.parseAuthKey(rawStr) {
                    results.append(
                        ExtractedBandKey(
                            name: deviceName,
                            authKeyHex: MiBandCrypto.hexString(keyData),
                            sourceHint: sourceHint
                        )
                    )
                }
            }

            for (_, child) in dict {
                walkAny(child, sourceHint: sourceHint, into: &results)
            }
        } else if let array = value as? [Any] {
            for element in array {
                walkAny(element, sourceHint: sourceHint, into: &results)
            }
        } else if let rawData = value as? Data, rawData.count > 16 {
            if let nestedPlist = try? PropertyListSerialization.propertyList(from: rawData, options: [], format: nil) {
                walkAny(nestedPlist, sourceHint: sourceHint, into: &results)
            }
        }
    }
}
