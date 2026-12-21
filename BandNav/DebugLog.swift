import Foundation
import Combine

@MainActor
final class DebugLog: ObservableObject {
    static let shared = DebugLog()
    @Published private(set) var entries: [String]
    private let key = "bandnav.debugLog"
    private let limit = 2000

    private init() { entries = UserDefaults.standard.stringArray(forKey: key) ?? [] }

    func add(_ message: String) {
        let line = "\(DateFormatter.bandNav.string(from: Date()))  \(message)"
        entries.append(line)
        if entries.count > limit { entries.removeFirst(entries.count - limit) }
        UserDefaults.standard.set(entries, forKey: key)
    }

    var exportText: String { entries.joined(separator: "\n") }
}

private extension DateFormatter {
    static let bandNav: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_TW")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter
    }()
}
