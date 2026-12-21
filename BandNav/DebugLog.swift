import Combine
import Foundation

@MainActor
final class DebugLog: ObservableObject {
    static let shared = DebugLog()
    @Published private(set) var entries: [String] = []
    private let limit = 2000
    private let fileURL: URL

    private init() {
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        fileURL = dir.appendingPathComponent("BandNav-debug.log")
        loadExisting()
    }

    func add(_ message: String) {
        let line = "\(DateFormatter.bandNav.string(from: Date()))  \(message)"
        entries.append(line)
        if entries.count > limit {
            entries.removeFirst(entries.count - limit)
        }
        appendToFile(line)
    }

    func clear() {
        entries.removeAll()
        try? "".write(to: fileURL, atomically: true, encoding: .utf8)
    }

    var exportText: String {
        entries.joined(separator: "\n")
    }

    private func loadExisting() {
        guard let content = try? String(contentsOf: fileURL, encoding: .utf8), !content.isEmpty else {
            entries = []
            return
        }
        let lines = content.split(whereSeparator: \.isNewline).map(String.init)
        entries = lines.count > limit ? Array(lines.suffix(limit)) : lines
    }

    private func appendToFile(_ line: String) {
        guard let data = (line + "\n").data(using: .utf8) else { return }
        if FileManager.default.fileExists(atPath: fileURL.path) {
            if let handle = try? FileHandle(forWritingTo: fileURL) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
            }
        } else {
            try? data.write(to: fileURL, options: .atomic)
        }
    }
}

private extension DateFormatter {
    static let bandNav: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_TW")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter
    }()
}
