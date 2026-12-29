import Foundation

struct Preset: Codable, Identifiable, Equatable {
    var id: String
    var icon: String
    var name: String
    var prompt: String

    /// 默认：让 AI 根据记忆自己判断语气
    static let auto = Preset(id: "auto", icon: "✨", name: "按关系", prompt: "")

    static let defaults: [Preset] = [
        .init(id: "friend", icon: "🙂", name: "朋友", prompt: "对方是熟悉的朋友。语气随意自然，可以开玩笑、用口头语和少量表情，不要客套。三条分别偏：直接回应、幽默调侃、把话题聊下去。"),
        .init(id: "love", icon: "💗", name: "恋爱", prompt: "对方是用户喜欢的人或伴侣。先接住对方的情绪再说内容，真诚、有温度、带点俏皮，不油腻、不说教、不套路。对方不想聊时不要纠缠。三条分别偏：温柔、俏皮、主动推进（如邀约或关心细节）。"),
        .init(id: "work", icon: "💼", name: "同事", prompt: "对方是平级同事。清楚、友好、高效，说清谁在什么时候做什么；信息不足就问关键的一点。三条分别偏：配合推进、确认细节、礼貌划清边界。"),
        .init(id: "boss", icon: "👔", name: "领导", prompt: "对方是用户的上级。先给结论，稳重简洁、有担当但不谄媚，不用网络用语和表情。没有把握的事不要替用户承诺，用“我确认后回复您”之类的说法。三条分别偏：简短确认、带行动计划、说明困难并给方案。"),
        .init(id: "client", icon: "🤝", name: "客户", prompt: "对方是客户。专业、耐心、有亲和力，先回应对方关心的问题，再推动一个明确的下一步。绝不编造价格、折扣、库存、交期或效果。三条分别偏：解答疑虑、了解需求、推进成交。"),
        .init(id: "family", icon: "🏠", name: "家人", prompt: "对方是家人或长辈。亲切、耐心、报平安，用词简单好懂，不顶撞。三条分别偏：让对方安心、关心对方、温和表达不同意见。"),
    ]
}

/// 点一条推荐之后做什么。都不会替用户按回车
enum Tap: String, CaseIterable {
    case copy, back, fill
    var name: String { switch self { case .copy: return "只复制"; case .back: return "复制并切回微信"; case .fill: return "填进微信输入框" } }
}

/// 本机保存：预设内容、每个联系人用哪个预设、哪些聊天开了自动。微信聊天原文从不落盘。
final class Store {
    private let d: UserDefaults
    init(_ d: UserDefaults = .standard) { self.d = d }
    private func flag(_ k: String, _ v: Bool) -> Bool { d.object(forKey: k) as? Bool ?? v }
    var pinned: Bool { get { flag("pinned", false) } set { d.set(newValue, forKey: "pinned") } }
    var allSpaces: Bool { get { flag("allSpaces", false) } set { d.set(newValue, forKey: "allSpaces") } }
    var follow: Bool { get { flag("follow", true) } set { d.set(newValue, forKey: "follow") } }
    var tap: Tap { // 旧版只有“复制后切回微信”一个开关
        get { d.string(forKey: "tap").flatMap(Tap.init) ?? (flag("backToWeChat", true) ? .back : .copy) }
        set { d.set(newValue.rawValue, forKey: "tap") }
    }
    /// 点过几次推荐。用熟了才提一句“可以直接填进微信”，回答过就不再提
    var picks: Int { get { d.integer(forKey: "picks") } set { d.set(newValue, forKey: "picks") } }
    var fillAsked: Bool { get { flag("fillAsked", false) } set { d.set(newValue, forKey: "fillAsked") } }
    var usePicture: Bool {
        get { d.object(forKey: "usePicture") as? Bool ?? true }
        set { d.set(newValue, forKey: "usePicture") }
    }
    var learning: Bool {
        get { d.object(forKey: "learning") as? Bool ?? true }
        set { d.set(newValue, forKey: "learning") }
    }
    var presets: [Preset] {
        get { d.data(forKey: "presets").flatMap { try? JSONDecoder().decode([Preset].self, from: $0) } ?? Preset.defaults }
        set { d.set(try? JSONEncoder().encode(newValue), forKey: "presets") }
    }
    var presetByChat: [String: String] {
        get { Dictionary((d.dictionary(forKey: "presetByChat") as? [String: String] ?? [:]).map { (Knowledge.key($0.key), $0.value) }) { $1 } }
        set { d.set(newValue, forKey: "presetByChat") }
    }
    var ignoredChats: Set<String> { // 选了“不用记”的聊天
        get { Set(d.stringArray(forKey: "ignoredChats") ?? []) }
        set { d.set(Array(newValue), forKey: "ignoredChats") }
    }
    var lastSeen: [String: [String]] { // 每个聊天最后看到的几条消息的指纹（不是原文），用来发现中间漏看了
        get { d.dictionary(forKey: "lastSeen") as? [String: [String]] ?? [:] }
        set { d.set(newValue, forKey: "lastSeen") }
    }
    var answered: [String: String] { // 每个聊天上次给过建议的位置，也只存指纹；重启后不会重复生成
        get { d.dictionary(forKey: "answered") as? [String: String] ?? [:] }
        set { d.set(newValue, forKey: "answered") }
    }
    var autoChats: Set<String> {
        get { Set((d.stringArray(forKey: "autoChats") ?? []).map(Knowledge.key)) }
        set { d.set(Array(newValue), forKey: "autoChats") }
    }
}
