import Foundation

public struct AvatarCategory: Sendable, Equatable, Identifiable {
    public let id: String
    public let label: String

    public init(id: String, label: String) {
        self.id = id
        self.label = label
    }
}

public struct PresetAvatarInfo: Sendable, Equatable, Identifiable {
    public let id: Int
    public let key: String
    public let label: String
    public let category: String
    public let bgHex: UInt32

    public init(id: Int, key: String, label: String, category: String, bgHex: UInt32) {
        self.id = id
        self.key = key
        self.label = label
        self.category = category
        self.bgHex = bgHex
    }
}

/// 36 套跨端共享多元预设头像目录（编号 0..35，与 shared/avatars/manifest.json 严格一致）。
public enum PresetAvatarCatalog {
    public static let categories: [AvatarCategory] = [
        AvatarCategory(id: "all", label: "全部"),
        AvatarCategory(id: "animals", label: "萌宠"),
        AvatarCategory(id: "personas", label: "人物"),
        AvatarCategory(id: "fantasy", label: "奇幻"),
        AvatarCategory(id: "food", label: "美食"),
        AvatarCategory(id: "vibes", label: "潮玩")
    ]

    public static let items: [PresetAvatarInfo] = [
        PresetAvatarInfo(id: 0, key: "orange_cat", label: "橘猫", category: "animals", bgHex: 0xFFEDD5),
        PresetAvatarInfo(id: 1, key: "shiba", label: "柴犬", category: "animals", bgHex: 0xFEF9C3),
        PresetAvatarInfo(id: 2, key: "cool_frog", label: "墨镜青蛙", category: "animals", bgHex: 0xDCFCE7),
        PresetAvatarInfo(id: 3, key: "gamer_bear", label: "耳机小熊", category: "animals", bgHex: 0xF3E8FF),
        PresetAvatarInfo(id: 4, key: "astronaut", label: "宇航员", category: "personas", bgHex: 0x1E1B4B),
        PresetAvatarInfo(id: 5, key: "penguin", label: "企鹅", category: "animals", bgHex: 0xE0F2FE),
        PresetAvatarInfo(id: 6, key: "ghost", label: "小幽灵", category: "fantasy", bgHex: 0x312E81),
        PresetAvatarInfo(id: 7, key: "fox", label: "樱花狐狸", category: "animals", bgHex: 0xFFE4E6),
        PresetAvatarInfo(id: 8, key: "cyber_punk", label: "赛博酷客", category: "personas", bgHex: 0x0F172A),
        PresetAvatarInfo(id: 9, key: "knight", label: "铁甲骑士", category: "personas", bgHex: 0x1E293B),
        PresetAvatarInfo(id: 10, key: "wizard", label: "星空法师", category: "personas", bgHex: 0x2E1065),
        PresetAvatarInfo(id: 11, key: "ninja", label: "暗影忍者", category: "personas", bgHex: 0x18181B),
        PresetAvatarInfo(id: 12, key: "pirate", label: "航海船长", category: "personas", bgHex: 0x0C4A6E),
        PresetAvatarInfo(id: 13, key: "chef", label: "甜点主厨", category: "personas", bgHex: 0xFFF1F2),
        PresetAvatarInfo(id: 14, key: "detective", label: "大侦探", category: "personas", bgHex: 0xFEF3C7),
        PresetAvatarInfo(id: 15, key: "lofi_girl", label: "耳机少女", category: "personas", bgHex: 0xFCE7F3),
        PresetAvatarInfo(id: 16, key: "retro_robot", label: "复古机器人", category: "fantasy", bgHex: 0x0F172A),
        PresetAvatarInfo(id: 17, key: "alien", label: "外星访客", category: "fantasy", bgHex: 0x064E3B),
        PresetAvatarInfo(id: 18, key: "slime", label: "蓝莓史莱姆", category: "fantasy", bgHex: 0xDBEAFE),
        PresetAvatarInfo(id: 19, key: "dragon", label: "翡翠小龙", category: "fantasy", bgHex: 0xECFCCB),
        PresetAvatarInfo(id: 20, key: "pumpkin", label: "万圣南瓜", category: "fantasy", bgHex: 0x3B0764),
        PresetAvatarInfo(id: 21, key: "neon_skull", label: "霓虹骷髅", category: "fantasy", bgHex: 0x111827),
        PresetAvatarInfo(id: 22, key: "ramen", label: "豚骨拉面", category: "food", bgHex: 0xFEF3C7),
        PresetAvatarInfo(id: 23, key: "boba_tea", label: "珍珠奶茶", category: "food", bgHex: 0xFFEDD5),
        PresetAvatarInfo(id: 24, key: "burger", label: "芝士汉堡", category: "food", bgHex: 0xFEF9C3),
        PresetAvatarInfo(id: 25, key: "sushi", label: "三文鱼寿司", category: "food", bgHex: 0xE0F2FE),
        PresetAvatarInfo(id: 26, key: "strawberry_cake", label: "草莓蛋糕", category: "food", bgHex: 0xFFE4E6),
        PresetAvatarInfo(id: 27, key: "avocado", label: "元气牛油果", category: "food", bgHex: 0xDCFCE7),
        PresetAvatarInfo(id: 28, key: "gamepad", label: "游戏手柄", category: "vibes", bgHex: 0x1E1B4B),
        PresetAvatarInfo(id: 29, key: "vinyl", label: "黑胶唱片", category: "vibes", bgHex: 0x18181B),
        PresetAvatarInfo(id: 30, key: "potion", label: "魔法药水", category: "vibes", bgHex: 0x1E1B4B),
        PresetAvatarInfo(id: 31, key: "camera", label: "复古相机", category: "vibes", bgHex: 0xF1F5F9),
        PresetAvatarInfo(id: 32, key: "sakura_moon", label: "樱月夜景", category: "vibes", bgHex: 0x172554),
        PresetAvatarInfo(id: 33, key: "sunset_wave", label: "落日山海", category: "vibes", bgHex: 0x4C1D95),
        PresetAvatarInfo(id: 34, key: "cactus", label: "墨镜仙人掌", category: "vibes", bgHex: 0xFEF9C3),
        PresetAvatarInfo(id: 35, key: "crown", label: "黄金王冠", category: "vibes", bgHex: 0x3B0764)
    ]

    public static func byId(_ avatarId: Int) -> PresetAvatarInfo {
        let clamped = min(max(avatarId, 0), AvatarSpec.maxAvatarId)
        return items[clamped]
    }

    public static func filterByCategory(_ categoryId: String) -> [PresetAvatarInfo] {
        if categoryId == "all" { return items }
        return items.filter { $0.category == categoryId }
    }
}

/// 68 套跨端共享动图表情目录（含 64 套常用小黄脸与 4 套经典编码，与 shared/emojis/manifest.json 一致）。
public enum CustomEmojis {
    public static let allCodes: [String] = [
        "grin", "joy", "rofl", "laugh", "grin_sweat", "blush", "wink", "chuckle", "party", "star_struck",
        "love", "heart_eyes", "kiss", "hug", "relieved", "halo",
        "cool", "smirk", "yum", "drool", "tongue", "zany", "nerd", "money",
        "salute", "nod", "shake_head", "thinking", "eyebrow", "monocle", "shush", "zipper", "peeking", "flushed",
        "melting", "upside_down", "grimace", "unamused", "eye_roll", "expressionless", "exhale", "yawn",
        "pleading", "holding_tears", "happy_cry", "cry", "sob", "anxious",
        "scream", "mind_blown", "shaking", "dizzy", "woozy", "angry", "rage", "cursing", "triumph",
        "hot", "cold", "sleep", "vomit", "clown", "devil", "skull",
        "heart", "fire", "doge", "gg"
    ]

    public static let knownSet: Set<String> = Set(allCodes)
}
