import Foundation

/// Bounded, on-device diagnostics. No network upload; exclude logs from backups.
enum LocalDiagnosticLog {
    private static let queue = DispatchQueue(label: "CarWithin.diagnostic-log", qos: .utility)
    private static let maximumBytes = 512 * 1024
    private static var directory: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("Diagnostics", isDirectory: true)
    }
    static func append(_ line: String) {
        queue.async {
            do {
                var folder = directory
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                var values = URLResourceValues(); values.isExcludedFromBackup = true
                try folder.setResourceValues(values)
                let file = folder.appendingPathComponent("current.log")
                if let size = (try? file.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size >= maximumBytes {
                    let previous = folder.appendingPathComponent("previous.log")
                    try? FileManager.default.removeItem(at: previous)
                    try FileManager.default.moveItem(at: file, to: previous)
                }
                // Defensive redaction for accidentally interpolated credentials in future logs.
                let clean = line.replacingOccurrences(of: #"(?i)(password|pwd|privateKey|pairingKey)\s*[=:]\s*[^\s,}]+"#, with: "$1=<redacted>", options: .regularExpression)
                let bytes = Data((clean.prefix(8192) + "\n").utf8)
                if !FileManager.default.fileExists(atPath: file.path) {
                    try bytes.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                } else {
                    let handle = try FileHandle(forWritingTo: file); defer { try? handle.close() }
                    try handle.seekToEnd(); try handle.write(contentsOf: bytes)
                }
            } catch { /* Diagnostics must not stop a projection session. */ }
        }
    }
    static func export(_ completion: @escaping (URL?) -> Void) {
        queue.async {
            let content = combined()
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("CarWithin-diagnostics.txt")
            do { try content.write(to: url, options: .atomic); DispatchQueue.main.async { completion(url) } }
            catch { DispatchQueue.main.async { completion(nil) } }
        }
    }

    /// 导出到用户通过 Files 选择的文件夹；失败返回 nil。
    static func exportToChosenFolder(_ completion: @escaping (URL?) -> Void) {
        queue.async {
            guard let folder = LogExportDestination.resolve() else {
                DispatchQueue.main.async { completion(nil) }
                return
            }
            let accessing = folder.startAccessingSecurityScopedResource()
            defer { if accessing { folder.stopAccessingSecurityScopedResource() } }
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.dateFormat = "yyyyMMdd-HHmmss"
            let url = folder.appendingPathComponent("CarWithin-diagnostics-\(formatter.string(from: Date())).txt")
            do {
                try combined().write(to: url, options: .atomic)
                DispatchQueue.main.async { completion(url) }
            } catch {
                DispatchQueue.main.async { completion(nil) }
            }
        }
    }

    private static func combined() -> Data {
        ["previous.log", "current.log"]
            .compactMap { try? Data(contentsOf: directory.appendingPathComponent($0)) }
            .reduce(Data(), +)
    }
}

/// 用户通过 Files 选择的默认日志导出文件夹（安全作用域书签）。
enum LogExportDestination {
    private static let bookmarkKey = "diagnosticLogExportFolderBookmark"

    static var folderName: String? {
        resolve()?.lastPathComponent
    }

    static func set(_ url: URL) throws {
        let data = try url.bookmarkData(options: .minimalBookmark,
                                        includingResourceValuesForKeys: nil,
                                        relativeTo: nil)
        UserDefaults.standard.set(data, forKey: bookmarkKey)
    }

    static func clear() {
        UserDefaults.standard.removeObject(forKey: bookmarkKey)
    }

    static func resolve() -> URL? {
        guard let data = UserDefaults.standard.data(forKey: bookmarkKey) else { return nil }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data, options: [],
                                 relativeTo: nil, bookmarkDataIsStale: &stale) else { return nil }
        if stale, let refreshed = try? url.bookmarkData(options: .minimalBookmark,
                                                        includingResourceValuesForKeys: nil,
                                                        relativeTo: nil) {
            UserDefaults.standard.set(refreshed, forKey: bookmarkKey)
        }
        return url
    }
}
