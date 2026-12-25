import CoreGraphics
import CoreText
import Foundation
import ImageIO
import UniformTypeIdentifiers

struct NiuEmojiPetPackage {
    let configs: [NiuPetConfig]
    let assets: [UUID: NiuCustomSticker]
}

enum NiuEmojiPetError: LocalizedError {
    case renderFailed(String)

    var errorDescription: String? {
        switch self {
        case .renderFailed(let emoji):
            return CWL("无法渲染 Apple Emoji：{1}", [emoji])
        }
    }
}

/// 一键 Emoji 桌宠工厂：用系统 Apple Color Emoji 字体把随机小黄豆渲染成透明 PNG，
/// 复用 NiuStickerImporter 的透明裁边，生成 10 只桌宠 × 每只 6 个互不重复的状态素材。
enum NiuEmojiPetFactory {
    static let defaultPetCount = 10
    static let defaultStatesPerPet = 6
    static let defaultSizePercent = 15
    static let defaultInitialSpeed = 140
    static let defaultOrderMode: NiuPetOrderMode = .random
    /// 1-based：碰撞反应默认播放第 3 个状态（状态3）；不足 3 个状态时不设反应状态。
    static let defaultReactionStateNumber = 3

    /// 常见 Apple 小黄豆/表情脸（iOS 16 均可用）；每次一键生成会打乱后不放回抽取。
    static let emojiPool: [String] = [
        "😀", "😃", "😄", "😁", "😆", "😅", "🤣", "😂", "🙂", "🙃",
        "😉", "😊", "😇", "🥰", "😍", "🤩", "😘", "😗", "😚", "😙",
        "🥲", "😋", "😛", "😜", "🤪", "😝", "🤑", "🤗", "🤭", "🤫",
        "🤔", "🤐", "🤨", "😐", "😑", "😶", "😏", "😒", "🙄", "😬",
        "🤥", "😌", "😔", "😪", "🤤", "😴", "😷", "🤒", "🤕", "🤢",
        "🤮", "🤧", "🥵", "🥶", "🥴", "😵", "🤯", "🤠", "🥳", "🥸",
        "😎", "🤓", "🧐", "😕", "😟", "🙁", "☹️", "😮", "😯", "😲",
        "😳", "🥺", "😦", "😧", "😨", "😰", "😥", "😢", "😭", "😱",
        "😖", "😣", "😞", "😓", "😩", "😫", "🥱", "😤", "😡", "😠",
        "🤬", "🫠", "🫢", "🫣", "🫡", "🫥", "🫤"
    ]

    static func makePackage(petCount: Int = defaultPetCount,
                            statesPerPet: Int = defaultStatesPerPet,
                            sizePercent: Int = defaultSizePercent,
                            initialSpeed: Int = defaultInitialSpeed,
                            orderMode: NiuPetOrderMode = defaultOrderMode,
                            reactionStateNumber: Int = defaultReactionStateNumber) throws -> NiuEmojiPetPackage {
        let petCount = max(1, min(petCount, NiuDesktopPetStore.maximumPets))
        let statesPerPet = max(1, min(statesPerPet, NiuDesktopPetStore.maximumStatesPerPet))
        let needed = petCount * statesPerPet
        var pool = emojiPool.shuffled()
        if pool.count < needed {
            var extra: [String] = []
            while extra.count < needed {
                extra.append(contentsOf: emojiPool.shuffled())
            }
            pool.append(contentsOf: extra.prefix(needed - pool.count))
        }
        var configs: [NiuPetConfig] = []
        var assets: [UUID: NiuCustomSticker] = [:]
        configs.reserveCapacity(petCount)
        for _ in 0..<petCount {
            var states: [NiuPetStateRecord] = []
            states.reserveCapacity(statesPerPet)
            for _ in 0..<statesPerPet {
                let emoji = pool.removeFirst()
                let sticker = try makeSticker(emoji: emoji)
                guard let first = sticker.frames.first else { throw NiuEmojiPetError.renderFailed(emoji) }
                let stateID = UUID()
                let record = NiuPetStateRecord(id: stateID, isVideo: false,
                                               framesPerSecond: max(1, sticker.framesPerSecond),
                                               frameCount: sticker.frames.count,
                                               width: first.width, height: first.height,
                                               createdAt: sticker.createdAt, sourceName: emoji)
                assets[stateID] = sticker
                states.append(record)
            }
            let reactionStateID = reactionStateNumber > 0 && states.indices.contains(reactionStateNumber - 1)
                ? states[reactionStateNumber - 1].id : nil
            configs.append(NiuPetConfig(sizePercent: sizePercent, initialSpeed: initialSpeed,
                                        states: states, orderMode: orderMode, autoAdvance: false,
                                        reactionStateID: reactionStateID))
        }
        return NiuEmojiPetPackage(configs: configs, assets: assets)
    }

    private static func makeSticker(emoji: String) throws -> NiuCustomSticker {
        let side = 320
        let fontSize: CGFloat = 260
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
        guard let context = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8,
                                      bytesPerRow: side * 4, space: colorSpace, bitmapInfo: bitmapInfo) else {
            throw NiuEmojiPetError.renderFailed(emoji)
        }
        context.clear(CGRect(x: 0, y: 0, width: side, height: side))
        let font = CTFontCreateWithName("AppleColorEmoji" as CFString, fontSize, nil)
        let attributes: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: emoji, attributes: attributes))
        let bounds = CTLineGetBoundsWithOptions(line, [.useGlyphPathBounds])
        guard bounds.width > 0, bounds.height > 0 else { throw NiuEmojiPetError.renderFailed(emoji) }
        let x = (CGFloat(side) - bounds.width) / 2 - bounds.minX
        let y = (CGFloat(side) - bounds.height) / 2 - bounds.minY
        context.textPosition = CGPoint(x: x, y: y)
        CTLineDraw(line, context)
        guard let image = context.makeImage() else { throw NiuEmojiPetError.renderFailed(emoji) }
        let pngData = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(pngData, UTType.png.identifier as CFString, 1, nil) else {
            throw NiuEmojiPetError.renderFailed(emoji)
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw NiuEmojiPetError.renderFailed(emoji) }
        return try NiuStickerImporter.image(data: pngData as Data, name: emoji)
    }
}
