import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// 单只桌宠的素材状态排序方式。
enum NiuPetOrderMode: Int, Codable, CaseIterable, Sendable {
    case sequential = 0
    case random = 1

    var title: String {
        switch self {
        case .sequential: return CWL("顺序下一个")
        case .random: return CWL("随机下一个")
        }
    }
}

/// 一只桌宠的一个状态素材（单张 PNG 或 ≤5 秒绿幕视频抽出的 10 FPS 序列）。
struct NiuPetStateRecord: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    var isVideo: Bool
    var framesPerSecond: Double
    var frameCount: Int
    var width: Int
    var height: Int
    var createdAt: Date
    var sourceName: String

    static let imageHoldSeconds: TimeInterval = 2.0

    /// 自动切换/碰撞反应播放一遍时的时长：视频按实际时长（至少 0.5 秒），图片停留 2 秒。
    var playDuration: TimeInterval {
        if isVideo {
            return max(0.5, Double(max(1, frameCount)) / max(1, framesPerSecond))
        }
        return Self.imageHoldSeconds
    }

    /// 循环播放时的一轮时长。
    var cycleDuration: TimeInterval {
        if isVideo {
            return max(0.5, Double(max(1, frameCount)) / max(1, framesPerSecond))
        }
        return Self.imageHoldSeconds
    }

    var summary: String {
        if isVideo {
            return String(format: "视频 · %.1f 秒 · %d 帧", Double(frameCount) / max(1, framesPerSecond), frameCount)
        }
        return "图片 · \(width)×\(height)"
    }
}

/// 一只桌宠的独立配置。
struct NiuPetConfig: Codable, Equatable, Identifiable, Sendable {
    var id: UUID
    var sizePercent: Int
    var initialSpeed: Int
    var states: [NiuPetStateRecord]
    var orderMode: NiuPetOrderMode
    var autoAdvance: Bool
    var reactionStateID: UUID?

    init(id: UUID = UUID(), sizePercent: Int = 15, initialSpeed: Int = 140,
         states: [NiuPetStateRecord] = [], orderMode: NiuPetOrderMode = .random,
         autoAdvance: Bool = false, reactionStateID: UUID? = nil) {
        self.id = id
        self.sizePercent = sizePercent
        self.initialSpeed = initialSpeed
        self.states = states
        self.orderMode = orderMode
        self.autoAdvance = autoAdvance
        self.reactionStateID = reactionStateID
    }

    var reactionState: NiuPetStateRecord? {
        guard let reactionStateID else { return nil }
        return states.first { $0.id == reactionStateID }
    }
}

/// 全部桌宠配置（保存在本机 Application Support/NiuCustomPets/manifest.json）。
struct NiuDesktopPetFlock: Codable, Equatable, Sendable {
    var version: Int = 2
    /// 当前启用数量 1...maximumPets；减少数量时保留多余槽位素材以便恢复。
    var count: Int = 1
    var pets: [NiuPetConfig] = [NiuPetConfig()]

    var activePets: [NiuPetConfig] {
        Array(pets.prefix(max(1, min(count, NiuDesktopPetStore.maximumPets))))
    }

    /// 真正参与渲染的桌宠：当前启用且至少导入了一个状态。
    var renderablePets: [NiuPetConfig] {
        activePets.filter { !$0.states.isEmpty }
    }

    var configuredActiveCount: Int {
        activePets.filter { !$0.states.isEmpty }.count
    }

    var totalActiveStates: Int {
        activePets.reduce(0) { $0 + $1.states.count }
    }
}

enum NiuDesktopPetError: LocalizedError {
    case tooManyStates
    case petNotFound
    case stateNotFound

    var errorDescription: String? {
        switch self {
        case .tooManyStates:
            return CWL("每只桌宠最多支持 {1} 个状态素材。", [String(NiuDesktopPetStore.maximumStatesPerPet)])
        case .petNotFound:
            return CWL("找不到这只桌宠，请返回列表后重试。")
        case .stateNotFound:
            return CWL("找不到这个状态素材，请返回后重试。")
        }
    }
}

/// 多桌宠素材与配置存储。所有 manifest 读写都在主线程/启动线程调用；像素帧缓存单独加锁。
enum NiuDesktopPetStore {
    static let maximumPets = 10
    static let maximumStatesPerPet = 6
    static let defaultSizePercent = 15
    static let defaultSpeed = 140

    private static let lock = NSLock()

    private struct LegacyManifest: Codable {
        let framesPerSecond: Double
        let frameCount: Int
        let width: Int
        let height: Int
        let isVideo: Bool
        let createdAt: Date
        let sourceName: String
    }

    private static var baseDirectory: URL? {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                                  in: .userDomainMask).first else { return nil }
        return base.appendingPathComponent("NiuCustomPets", isDirectory: true)
    }

    private static var legacyDirectory: URL? {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                                  in: .userDomainMask).first else { return nil }
        return base.appendingPathComponent("NiuCustomSticker", isDirectory: true)
    }

    private static var manifestURL: URL? {
        baseDirectory?.appendingPathComponent("manifest.json")
    }

    private static var petsDirectory: URL? {
        baseDirectory?.appendingPathComponent("pets", isDirectory: true)
    }

    static func petDirectory(_ petID: UUID) -> URL? {
        petsDirectory?.appendingPathComponent(petID.uuidString, isDirectory: true)
    }

    static func stateDirectory(petID: UUID, stateID: UUID) -> URL? {
        petDirectory(petID)?.appendingPathComponent(stateID.uuidString, isDirectory: true)
    }

    static func frameURL(petID: UUID, stateID: UUID, index: Int) -> URL? {
        stateDirectory(petID: petID, stateID: stateID)?
            .appendingPathComponent(String(format: "frame_%03d.png", index))
    }

    // MARK: - 读取与迁移

    static func load() -> NiuDesktopPetFlock {
        lock.lock()
        defer { lock.unlock() }
        return loadUnlocked()
    }

    private static func loadUnlocked() -> NiuDesktopPetFlock {
        let fileManager = FileManager.default
        if let manifestURL {
            try? fileManager.createDirectory(at: manifestURL.deletingLastPathComponent(),
                                             withIntermediateDirectories: true)
        }
        if let manifestURL, let data = try? Data(contentsOf: manifestURL),
           let decoded = try? JSONDecoder().decode(NiuDesktopPetFlock.self, from: data) {
            let normalized = normalize(decoded)
            if normalized != decoded { try? saveUnlocked(normalized) }
            return normalized
        }
        if let migrated = migrateLegacyUnlocked() {
            return migrated
        }
        let fallback = normalize(NiuDesktopPetFlock())
        try? saveUnlocked(fallback)
        return fallback
    }

    private static func normalize(_ input: NiuDesktopPetFlock) -> NiuDesktopPetFlock {
        var flock = input
        flock.version = 2
        if flock.pets.isEmpty { flock.pets = [NiuPetConfig()] }
        if flock.pets.count > maximumPets { flock.pets = Array(flock.pets.prefix(maximumPets)) }
        flock.count = max(1, min(maximumPets, flock.count))
        flock.pets = flock.pets.map { pet in
            var fixed = pet
            fixed.sizePercent = min(max(fixed.sizePercent, 10), 70)
            fixed.initialSpeed = min(max(fixed.initialSpeed, 40), 320)
            if fixed.states.count > maximumStatesPerPet {
                fixed.states = Array(fixed.states.prefix(maximumStatesPerPet))
            }
            if let reaction = fixed.reactionStateID, !fixed.states.contains(where: { $0.id == reaction }) {
                fixed.reactionStateID = nil
            }
            return fixed
        }
        while flock.pets.count < flock.count {
            flock.pets.append(NiuPetConfig())
        }
        return flock
    }

    /// 1.5.474 及以前的单图案目录自动迁移成「桌宠 1 · 状态 1」。
    private static func migrateLegacyUnlocked() -> NiuDesktopPetFlock? {
        let fileManager = FileManager.default
        guard let legacyDirectory,
              let data = try? Data(contentsOf: legacyDirectory.appendingPathComponent("manifest.json")),
              let legacy = try? JSONDecoder().decode(LegacyManifest.self, from: data),
              legacy.frameCount > 0,
              let petsDirectory else { return nil }
        let petID = UUID()
        let stateID = UUID()
        let destination = petsDirectory
            .appendingPathComponent(petID.uuidString, isDirectory: true)
            .appendingPathComponent(stateID.uuidString, isDirectory: true)
        do {
            try fileManager.createDirectory(at: destination, withIntermediateDirectories: true)
            let count = min(legacy.frameCount, 50)
            for index in 0..<count {
                let name = String(format: "frame_%03d.png", index)
                try fileManager.copyItem(at: legacyDirectory.appendingPathComponent(name),
                                         to: destination.appendingPathComponent(name))
            }
            let defaults = UserDefaults.standard
            let savedSize = defaults.object(forKey: "niuVideo.stickerSize") as? Int ?? defaultSizePercent
            let savedSpeed = defaults.object(forKey: "niuVideo.stickerSpeed") as? Int ?? defaultSpeed
            let state = NiuPetStateRecord(id: stateID, isVideo: legacy.isVideo,
                                          framesPerSecond: max(1, legacy.framesPerSecond),
                                          frameCount: count, width: legacy.width, height: legacy.height,
                                          createdAt: legacy.createdAt, sourceName: legacy.sourceName)
            let pet = NiuPetConfig(id: petID, sizePercent: savedSize, initialSpeed: savedSpeed,
                                   states: [state], orderMode: .sequential, autoAdvance: false,
                                   reactionStateID: nil)
            let flock = normalize(NiuDesktopPetFlock(version: 2, count: 1, pets: [pet]))
            try saveUnlocked(flock)
            // 迁移成功后移除旧版单图案目录，避免清空桌宠后再次被旧数据自动迁回。
            try? fileManager.removeItem(at: legacyDirectory)
            return flock
        } catch {
            try? fileManager.removeItem(at: destination)
            return nil
        }
    }

    private static func saveUnlocked(_ flock: NiuDesktopPetFlock) throws {
        guard let manifestURL else { throw CocoaError(.fileNoSuchFile) }
        let normalized = normalize(flock)
        let data = try JSONEncoder().encode(normalized)
        try FileManager.default.createDirectory(at: manifestURL.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try data.write(to: manifestURL, options: .atomic)
    }

    static func save(_ flock: NiuDesktopPetFlock) throws {
        lock.lock()
        defer { lock.unlock() }
        try saveUnlocked(flock)
    }

    // MARK: - 配置变更

    static func setCount(_ count: Int) throws {
        lock.lock()
        defer { lock.unlock() }
        var flock = loadUnlocked()
        flock.count = max(1, min(maximumPets, count))
        while flock.pets.count < flock.count {
            flock.pets.append(NiuPetConfig())
        }
        try saveUnlocked(flock)
    }

    static func updatePet(_ pet: NiuPetConfig) throws {
        lock.lock()
        defer { lock.unlock() }
        var flock = loadUnlocked()
        guard let index = flock.pets.firstIndex(where: { $0.id == pet.id }) else {
            throw NiuDesktopPetError.petNotFound
        }
        flock.pets[index] = pet
        try saveUnlocked(flock)
    }

    /// 保存一个状态素材。`replacingStateID` 非空时覆盖该状态并保留其 UUID（碰撞反应引用仍有效）。
    @discardableResult
    static func addState(petID: UUID, asset: NiuCustomSticker,
                         replacingStateID: UUID? = nil) throws -> NiuPetStateRecord {
        guard let first = asset.frames.first else { throw NiuStickerImportError.cannotCreateFrame }
        guard let stateParent = petDirectory(petID) else { throw NiuDesktopPetError.petNotFound }
        lock.lock()
        defer { lock.unlock() }
        var flock = loadUnlocked()
        guard let petIndex = flock.pets.firstIndex(where: { $0.id == petID }) else {
            throw NiuDesktopPetError.petNotFound
        }
        let stateID = replacingStateID ?? UUID()
        if replacingStateID == nil, flock.pets[petIndex].states.count >= maximumStatesPerPet {
            throw NiuDesktopPetError.tooManyStates
        }
        let fileManager = FileManager.default
        let stateDirectory = stateParent.appendingPathComponent(stateID.uuidString, isDirectory: true)
        let temporary = stateParent.appendingPathComponent(".\(stateID.uuidString).importing", isDirectory: true)
        do {
            try fileManager.createDirectory(at: stateParent, withIntermediateDirectories: true)
            try? fileManager.removeItem(at: temporary)
            try fileManager.createDirectory(at: temporary, withIntermediateDirectories: true)
            for (index, frame) in asset.frames.enumerated() {
                let url = temporary.appendingPathComponent(String(format: "frame_%03d.png", index))
                guard let destination = CGImageDestinationCreateWithURL(
                    url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
                    throw NiuStickerImportError.cannotCreateFrame
                }
                CGImageDestinationAddImage(destination, frame, nil)
                guard CGImageDestinationFinalize(destination) else {
                    throw NiuStickerImportError.cannotCreateFrame
                }
            }
            try? fileManager.removeItem(at: stateDirectory)
            try fileManager.moveItem(at: temporary, to: stateDirectory)
        } catch {
            try? fileManager.removeItem(at: temporary)
            throw error
        }
        let record = NiuPetStateRecord(id: stateID, isVideo: asset.isVideo,
                                       framesPerSecond: max(1, asset.framesPerSecond),
                                       frameCount: asset.frames.count,
                                       width: first.width, height: first.height,
                                       createdAt: asset.createdAt, sourceName: asset.sourceName)
        if let replacingStateID,
           let stateIndex = flock.pets[petIndex].states.firstIndex(where: { $0.id == replacingStateID }) {
            flock.pets[petIndex].states[stateIndex] = record
        } else {
            flock.pets[petIndex].states.append(record)
        }
        do {
            try saveUnlocked(flock)
        } catch {
            try? fileManager.removeItem(at: stateDirectory)
            throw error
        }
        NiuPetFrameCache.shared.invalidate(petID: petID, stateID: stateID)
        return record
    }

    static func deleteState(petID: UUID, stateID: UUID) throws {
        lock.lock()
        defer { lock.unlock() }
        var flock = loadUnlocked()
        guard let petIndex = flock.pets.firstIndex(where: { $0.id == petID }) else {
            throw NiuDesktopPetError.petNotFound
        }
        guard let stateIndex = flock.pets[petIndex].states.firstIndex(where: { $0.id == stateID }) else {
            throw NiuDesktopPetError.stateNotFound
        }
        flock.pets[petIndex].states.remove(at: stateIndex)
        if flock.pets[petIndex].reactionStateID == stateID {
            flock.pets[petIndex].reactionStateID = nil
        }
        try saveUnlocked(flock)
        if let directory = stateDirectory(petID: petID, stateID: stateID) {
            try? FileManager.default.removeItem(at: directory)
        }
        NiuPetFrameCache.shared.invalidate(petID: petID, stateID: stateID)
    }

    static func clearPetStates(petID: UUID) throws {
        lock.lock()
        defer { lock.unlock() }
        var flock = loadUnlocked()
        guard let petIndex = flock.pets.firstIndex(where: { $0.id == petID }) else {
            throw NiuDesktopPetError.petNotFound
        }
        flock.pets[petIndex].states = []
        flock.pets[petIndex].reactionStateID = nil
        try saveUnlocked(flock)
        if let directory = petDirectory(petID) {
            try? FileManager.default.removeItem(at: directory)
        }
        NiuPetFrameCache.shared.invalidate(petID: petID)
    }

    /// 一键 Emoji 填充：用临时目录写入全部桌宠/状态后原子替换现有桌宠存储。
    static func replaceAllPets(_ pets: [NiuPetConfig], assets: [UUID: NiuCustomSticker]) throws {
        lock.lock()
        defer { lock.unlock() }
        guard let baseDirectory else { throw CocoaError(.fileNoSuchFile) }
        let fileManager = FileManager.default
        let parent = baseDirectory.deletingLastPathComponent()
        let temporary = parent.appendingPathComponent("NiuCustomPets.importing-\(UUID().uuidString)", isDirectory: true)
        let backup = parent.appendingPathComponent("NiuCustomPets.backup-\(UUID().uuidString)", isDirectory: true)
        var oldMoved = false
        do {
            try fileManager.createDirectory(at: temporary.appendingPathComponent("pets", isDirectory: true),
                                            withIntermediateDirectories: true)
            let trimmedPets = Array(pets.prefix(maximumPets))
            for pet in trimmedPets {
                for state in pet.states {
                    guard let asset = assets[state.id], !asset.frames.isEmpty else {
                        throw NiuStickerImportError.cannotCreateFrame
                    }
                    let stateDirectory = temporary.appendingPathComponent("pets", isDirectory: true)
                        .appendingPathComponent(pet.id.uuidString, isDirectory: true)
                        .appendingPathComponent(state.id.uuidString, isDirectory: true)
                    try fileManager.createDirectory(at: stateDirectory, withIntermediateDirectories: true)
                    for (index, frame) in asset.frames.enumerated() {
                        let url = stateDirectory.appendingPathComponent(String(format: "frame_%03d.png", index))
                        guard let destination = CGImageDestinationCreateWithURL(
                            url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
                            throw NiuStickerImportError.cannotCreateFrame
                        }
                        CGImageDestinationAddImage(destination, frame, nil)
                        guard CGImageDestinationFinalize(destination) else {
                            throw NiuStickerImportError.cannotCreateFrame
                        }
                    }
                }
            }
            var flock = NiuDesktopPetFlock(version: 2, count: max(1, trimmedPets.count), pets: trimmedPets)
            flock = normalize(flock)
            let data = try JSONEncoder().encode(flock)
            try data.write(to: temporary.appendingPathComponent("manifest.json"), options: .atomic)
            if fileManager.fileExists(atPath: baseDirectory.path) {
                try fileManager.moveItem(at: baseDirectory, to: backup)
                oldMoved = true
            }
            do {
                try fileManager.moveItem(at: temporary, to: baseDirectory)
            } catch {
                if oldMoved { try? fileManager.moveItem(at: backup, to: baseDirectory) }
                throw error
            }
            if oldMoved { try? fileManager.removeItem(at: backup) }
            if let legacyDirectory { try? fileManager.removeItem(at: legacyDirectory) }
            NiuPetFrameCache.shared.invalidateAll()
        } catch {
            try? fileManager.removeItem(at: temporary)
            if oldMoved, !fileManager.fileExists(atPath: baseDirectory.path) {
                try? fileManager.moveItem(at: backup, to: baseDirectory)
            }
            throw error
        }
    }

    static func deleteAll() {
        lock.lock()
        defer { lock.unlock() }
        if let baseDirectory { try? FileManager.default.removeItem(at: baseDirectory) }
        if let legacyDirectory { try? FileManager.default.removeItem(at: legacyDirectory) }
        NiuPetFrameCache.shared.invalidateAll()
    }

    // MARK: - 查询与预览

    static var summary: String {
        let flock = load()
        let renderable = flock.renderablePets
        guard !renderable.isEmpty else { return CWL("未导入") }
        return CWL("已设置 {1} 只 · {2} 个状态", [String(renderable.count), String(flock.totalActiveStates)])
    }

    static var hasAnyMedia: Bool {
        !load().renderablePets.isEmpty
    }

    static func frame(petID: UUID, state: NiuPetStateRecord, index: Int = 0) -> CGImage? {
        NiuPetFrameCache.shared.image(petID: petID, state: state, index: index)
    }
}

/// 按状态懒加载 PNG 帧的 LRU 缓存；避免 10 只桌宠 × 6 个状态一次性全部解压进内存。
final class NiuPetFrameCache: @unchecked Sendable {
    static let shared = NiuPetFrameCache()

    private struct Entry {
        var images: [CGImage?]
        var lastAccess: UInt64
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private var clock: UInt64 = 0
    private let maximumEntries = 24

    private init() {}

    private func key(petID: UUID, stateID: UUID) -> String {
        petID.uuidString + "/" + stateID.uuidString
    }

    func image(petID: UUID, state: NiuPetStateRecord, index: Int) -> CGImage? {
        guard state.frameCount > 0 else { return nil }
        let resolvedIndex = min(max(0, index), state.frameCount - 1)
        let cacheKey = key(petID: petID, stateID: state.id)
        lock.lock()
        defer { lock.unlock() }
        clock &+= 1
        var entry = entries[cacheKey] ?? Entry(images: Array(repeating: nil, count: state.frameCount),
                                               lastAccess: clock)
        entry.lastAccess = clock
        if let existing = entry.images[resolvedIndex] {
            entries[cacheKey] = entry
            return existing
        }
        guard let url = NiuDesktopPetStore.frameURL(petID: petID, stateID: state.id, index: resolvedIndex),
              let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            entries[cacheKey] = entry
            return nil
        }
        entry.images[resolvedIndex] = image
        entries[cacheKey] = entry
        if entries.count > maximumEntries {
            if let oldest = entries.min(by: { $0.value.lastAccess < $1.value.lastAccess })?.key {
                entries.removeValue(forKey: oldest)
            }
        }
        return image
    }

    func invalidate(petID: UUID, stateID: UUID) {
        lock.lock()
        entries.removeValue(forKey: key(petID: petID, stateID: stateID))
        lock.unlock()
    }

    func invalidate(petID: UUID) {
        let prefix = petID.uuidString + "/"
        lock.lock()
        entries = entries.filter { !$0.key.hasPrefix(prefix) }
        lock.unlock()
    }

    func invalidateAll() {
        lock.lock()
        entries.removeAll()
        lock.unlock()
    }
}
