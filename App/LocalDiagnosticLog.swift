import Foundation

/// Bounded, on-device diagnostics. No network upload; exclude logs from backups.
///
/// 1.5.476 仅保留通用日志保留增强：12 份主日志轮转（current + previous + previous-2…11），
/// 约 6 MB。
enum LocalDiagnosticLog {
    private static let queue = DispatchQueue(label: "CarWithin.diagnostic-log", qos: .utility)
    /// 每份主日志 512 KB；12 份约 6 MB。
    private static let maximumLogBytes = 512 * 1024
    private static let mainFileNames = ["current.log", "previous.log"] + (2..<12).map { "previous-\($0).log" }

    private static var directory: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("Diagnostics", isDirectory: true)
    }

    /// 追加一行（调用方已带时间戳），与旧版行为兼容。
    static func append(_ line: String) {
        queue.async {
            do {
                let folder = try prepareDirectory()
                let text = redacted(line).prefix(8192) + "\n"
                try appendText(String(text), fileNames: mainFileNames, maximumBytes: maximumLogBytes, folder: folder)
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

    /// 导出顺序：主日志由旧到新。
    private static func combined() -> Data {
        var data = Data()
        for name in mainFileNames.reversed() {
            if let part = try? Data(contentsOf: directory.appendingPathComponent(name)) {
                data.append(part)
            }
        }
        return data
    }

    private static func prepareDirectory() throws -> URL {
        var folder = directory
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var values = URLResourceValues(); values.isExcludedFromBackup = true
        try? folder.setResourceValues(values)
        return folder
    }

    private static func redacted(_ text: String) -> String {
        text.replacingOccurrences(of: #"(?i)(password|pwd|privateKey|pairingKey)\s*[=:]\s*[^\s,}]+"#,
                                  with: "$1=<redacted>", options: .regularExpression)
    }

    /// 写满后把当前文件后移一位（current → previous → previous-2 …），删除最旧一份。
    private static func appendText(_ text: String, fileNames: [String], maximumBytes: Int, folder: URL) throws {
        guard !fileNames.isEmpty else { return }
        let active = folder.appendingPathComponent(fileNames[0])
        if let size = (try? active.resourceValues(forKeys: [.fileSizeKey]))?.fileSize, size >= maximumBytes {
            let manager = FileManager.default
            try? manager.removeItem(at: folder.appendingPathComponent(fileNames[fileNames.count - 1]))
            if fileNames.count > 2 {
                for index in stride(from: fileNames.count - 2, through: 1, by: -1) {
                    let source = folder.appendingPathComponent(fileNames[index])
                    let destination = folder.appendingPathComponent(fileNames[index + 1])
                    guard manager.fileExists(atPath: source.path) else { continue }
                    try? manager.removeItem(at: destination)
                    try? manager.moveItem(at: source, to: destination)
                }
            }
            if manager.fileExists(atPath: active.path) {
                let previous = folder.appendingPathComponent(fileNames[1])
                try? manager.removeItem(at: previous)
                try? manager.moveItem(at: active, to: previous)
            }
        }
        let bytes = Data(text.utf8)
        if !FileManager.default.fileExists(atPath: active.path) {
            try bytes.write(to: active, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } else {
            let handle = try FileHandle(forWritingTo: active); defer { try? handle.close() }
            try handle.seekToEnd(); try handle.write(contentsOf: bytes)
        }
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
