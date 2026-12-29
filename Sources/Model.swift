import Cocoa
import CryptoKit
import SwiftUI

@MainActor final class AppModel: ObservableObject {
    // 微信这边
    @Published private(set) var chat: Chat?
    @Published private(set) var needsPermission = false
    @Published private(set) var preparing = false // 系统正在加载文字识别，还看不懂画面
    @Published private(set) var setupHint: String? // 模型还缺什么，nil 表示可以用
    @Published private(set) var engine = Engine.current
    @Published private(set) var isSample = false
    @Published private(set) var autoOn = false
    @Published private(set) var preset = Preset.auto
    @Published private(set) var presets: [Preset]
    @Published private var ignored: Set<String>
    // 对话这边
    @Published private(set) var k: Knowledge
    @Published private(set) var live: [Page: Turn] = [:] // 推荐和对话各自正在生成的那一条，互不耽误
    @Published private(set) var page = Page.reply // 窗口翻到哪一页
    @Published private(set) var tidying = false
    @Published private(set) var progress: String? // 归档长文时写到谁了
    @Published private(set) var undoTurn: String?
    @Published private(set) var picked: (id: String, note: String)? // 刚点过的那条推荐
    @Published var input = ""
    @Published var pinned: Bool { didSet { store.pinned = pinned; onWindowSettings() } }
    @Published var allSpaces: Bool { didSet { store.allSpaces = allSpaces; onWindowSettings() } }
    @Published var follow: Bool { didSet { store.follow = follow } } // 切到微信时一起露出来
    @Published var tap: Tap { didSet { store.tap = tap; if tap == .fill, !canFill() { Filler.ask() } } }
    @Published var showSettings = false
    var onWindowSettings: () -> Void = {}
    var onHandOff: () -> Void = {} // 把键盘焦点还给微信
    var onTyping: () -> Void = {} // 翻到对话页，要打字了
    func turn(to p: Page) { page = p; if p == .chat { onTyping() } }
    var onWeChat: () -> Void = {} // 用户切到了微信
    var activate: () -> Void = WeChatWatcher.activate
    @Published var usePicture: Bool { didSet { store.usePicture = usePicture } } // 附上画面，纠正识别错字
    @Published var error: String? { didSet { if error == nil { errorOnTop = false } } }
    @Published private(set) var errorOnTop = false // 推荐出的错显示在上面，离刚点的地方近
    private func fail(_ s: String) { errorOnTop = true; error = s }
    @Published var learning: Bool {
        didSet { store.learning = learning; if !learning { heard = [] } }
    }

    var busy: Bool { !live.isEmpty }
    func busy(_ p: Page) -> Bool { live[p] != nil }
    /// 当前聊天对象还没有档案：界面主动问一句
    var stranger: String? {
        guard !isSample, let c = chat, !c.isGroup, k.find(c.title) == nil, !ignored.contains(c.title) else { return nil }
        return c.title
    }

    let store: Store
    private let memoryURL: URL
    var onSpot: (CGWindowID, CGRect) -> Void = { _, _ in } // 微信窗口现在在哪
    var isVisible: () -> Bool = { true }
    var isFocused: () -> Bool = { false }
    /// 看屏幕和问模型都可以替换，方便测试
    private let look: () async throws -> WeChatWatcher.Look
    private let ask: (String, Data?) -> AsyncThrowingStream<String, Error>
    private let picture: () async -> Data?
    private let paste: () -> Bool
    let canFill: () -> Bool
    private let board: NSPasteboard
    private let organize: (Knowledge, [Heard], ArraySlice<Turn>) async throws -> Update
    private var history: [String: [Message]] = [:] // 每个聊天拼起来的记录，只在内存里
    private var corrected: [String: String] = [:] // 识别错的整条消息 → 对照画面改好的
    private var scrolledUp: [String: Date] = [:]
    static var secondsAway: () -> Double = { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!) }
    private let watcher = WeChatWatcher()
    private let claude = Backend()
    private var lastActive = Date()
    private var autoTimer: Task<Void, Never>?
    private var answered: [String: String] { didSet { if !isSample { store.answered = answered } } } // 每个聊天上次给过建议的那条消息，避免重复生成
    private var anchors: [String: [Message]] = [:] // 同上，但留着原话，好认出“同一句、识别差了一个字”。只在内存里
    private var given: [String: [String]] = [:] // 针对那一句给过的几批推荐
    private var tasks: [Page: Task<Void, Never>] = [:]
    private var polling = false
    private var realMemory: Knowledge?           // 示例模式期间暂存真实记忆
    private var before = Knowledge()

    init(store: Store = Store(), memoryURL: URL = Knowledge.fileURL, look: (() async throws -> WeChatWatcher.Look)? = nil,
         ask: ((String, Data?) -> AsyncThrowingStream<String, Error>)? = nil,
         picture: (() async -> Data?)? = nil, paste: @escaping () -> Bool = Filler.paste, canFill: @escaping () -> Bool = { Filler.allowed }, board: NSPasteboard = .general,
         organize: @escaping (Knowledge, [Heard], ArraySlice<Turn>) async throws -> Update = { try await Librarian.tidy($0, heard: $1, turns: $2) }) {
        self.organize = organize; self.paste = paste; self.canFill = canFill; self.board = board
        self.store = store; self.memoryURL = memoryURL; answered = store.answered
        presets = store.presets; ignored = store.ignoredChats; learning = store.learning; usePicture = store.usePicture
        offerFill = store.picks >= 2 && !store.fillAsked && store.tap == .back; pinned = store.pinned; allSpaces = store.allSpaces; follow = store.follow; tap = store.tap
        k = Knowledge.load(from: memoryURL)
        let w = watcher, c = claude
        self.look = look ?? { try await w.look() }
        self.ask = ask ?? { c.lines($0, image: $1) }
        self.picture = picture ?? { await w.picture() }
    }

    private var weChatInFront: Bool { WeChatWatcher.inFront }

    func checkEngine() { let e = engine; Task { let m = await Task.detached { Shell.forget(); return e.missing }.value; if e == engine { setupHint = m } } }
    func use(_ e: Engine) { e.save(use: true); engine = e; claude.release(); error = nil; checkEngine() }

    func start() {
        checkEngine()
        Task {
            let load = Task.detached(priority: .userInitiated) { warmUpOCR() }
            let slow = Task { try? await Task.sleep(for: .seconds(0.8)); if !Task.isCancelled { preparing = true } }
            await load.value; slow.cancel(); if preparing { preparing = false; await poll() }
        }
        // 切到微信时立刻看一眼，不等下一轮
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.weChatInFront else { return }
                self.onWeChat(); self.keepWarm()
                try? await Task.sleep(for: .milliseconds(150)) // 等窗口真正露出来，否则会当成看不见而跳过
                await self.poll()
            }
        }
        Task {
            while true {
                keepWarm(); await poll()
                // 正在用微信时每秒看一次；没在用时放慢，省电
                try? await Task.sleep(for: .seconds(weChatInFront ? (collecting ? 0.5 : 1) : autoOn ? 2 : 5))
            }
        }
    }

    /// 用着的时候让一个 Claude 待命，5 分钟没用就收掉
    private func keepWarm() {
        if weChatInFront || autoOn || busy || isFocused() { lastActive = Date() }
        let c = claude, on = Date().timeIntervalSince(lastActive) < 300
        Task.detached { on ? c.prepare() : c.release() }
    }

    // MARK: 看微信（全部在本机完成）

    func poll(force: Bool = false) async {
        if isSample || (!force && !isVisible() && !autoOn && !collecting) { return }
        while polling { // 手动触发时等正在进行的那次看完，保证用的是最新画面
            if !force { return }
            try? await Task.sleep(for: .milliseconds(30))
        }
        polling = true; defer { polling = false }
        do {
            let r = try await look()
            guard !isSample else { return }
            if needsPermission { needsPermission = false }
            switch r {
            case .unchanged: break
            case .notChat: if chat != nil { chat = nil; autoOn = false; preset = .auto }
            case .chat(let c, _): seeChat(c)
            }
            if chat != nil, let s = await watcher.spot { onSpot(s.id, s.frame) }
            lookedAt = Date()
        } catch AppError.noPermission {
            if !needsPermission { needsPermission = true }
        } catch { if force { fail("看不到微信窗口：\(error.localizedDescription)") } }
    }

    private func seeChat(_ seen: Chat) {
        var new = seen
        for i in new.messages.indices { if let t = corrected[new.messages[i].text] { new.messages[i].text = t } }
        let old = chat
        if new == old { return }
        chat = new
        let key = Knowledge.key(new.title), switched = old.map { Knowledge.key($0.title) != key } ?? true
        if switched { collecting = false; lostTrack = false; if errorOnTop { error = nil } } // 上一个聊天的报错不带过来
        remember(new, switched: switched)
        if switched {
            autoOn = store.autoChats.contains(key)
            let id = store.presetByChat[key]
            preset = presets.first { $0.id == id } ?? .auto
        }
        guard autoOn else { return }
        hear(new)
        guard let l = latest, l.who == .them, !Chat.isTrivial(l.text), !answeredNow else { return }
        // 只在真的“新增”消息时触发，往上翻历史记录不会触发
        if !switched, let o = old?.messages, let l = o.last, let n = new.messages.last {
            let moved = new.messages.lastIndex(of: l).map { $0 < new.messages.count - 1 } ?? false
            let overlap = new.messages.contains { o.contains($0) }
            guard moved || (overlap && !o.contains(n)) else { return }
        }
        scheduleAuto()
    }

    /// 把模型对照画面找出的错字改回来；以后再看到同一条也直接用改好的
    private func fix(_ fixes: [(from: String, to: String)], in title: String) {
        for f in fixes where f.from.count >= 2 && !f.to.isEmpty && abs(f.to.count - f.from.count) <= 6 {
            func mend(_ t: String) -> String {
                guard t.contains(f.from) else { return t }
                let n = t.replacingOccurrences(of: f.from, with: f.to); corrected[t] = n; return n
            }
            let key = Knowledge.key(title), current = chat?.title == title && answeredNow
            if let h = history[key] { history[key] = h.map { var x = $0; x.text = mend(x.text); return x } }
            if var c = chat, c.title == title { for i in c.messages.indices { c.messages[i].text = mend(c.messages[i].text) }; chat = c }
            if current, let c = context()?.chat { answered[key] = Self.tail(c) }
            anchors[key] = anchors[key]?.map { var x = $0; x.text = mend(x.text); return x }
            heard = heard.map { $0.chat == title ? Heard(chat: $0.chat, isGroup: $0.isGroup, speaker: $0.speaker, text: mend($0.text), old: $0.old, time: $0.time) : $0 }
        }
        if corrected.count > 500 { corrected = [:] }
    }

    /// 正在补充聊天：用户在微信里往上翻，这里边看边拼
    @Published private(set) var collecting = false
    @Published private(set) var lostTrack = false // 翻太快，和前面接不上了
    private var collectFrom = 0
    var collected: (all: Int, new: Int, since: String?) {
        let h = context()?.chat.messages ?? []
        return (h.count, max(h.count - collectFrom, 0), h.first { $0.time != nil }?.time)
    }
    func collect() {
        guard chat != nil, !isSample else { error = isSample ? "示例里不能补充聊天，先退出示例。" : "先在微信里点开一个聊天，再来补充。"; return }
        page = .reply; error = nil; lostTrack = false; collectFrom = context()?.chat.messages.count ?? 0; collecting = true
        activate()
    }
    func endCollect() {
        if collecting, collected.new == 0, let c = chat { nothingMore.insert(Knowledge.key(c.title)) }
        collecting = false; lostTrack = false
    }
    @Published private var nothingMore: Set<String> = [] // 翻过了，没有更早的，不再提示内容太少
    /// 看到的内容太少，值得提醒一句
    var thin: Bool { !isSample && contextCount < 5 && chat.map { !nothingMore.contains(Knowledge.key($0.title)) } ?? false }
    /// 补充完了：分析这段聊天，同时归档
    func analyze() {
        guard chat != nil, !isSample, !busy(.chat) else { return }
        endCollect(); turn(to: .chat); run(.analyze)
    }

    /// 上次看到之后又聊过、但没看到的聊天：记着上次的位置，往上翻到那里就算补齐了
    @Published private var gaps: [String: Set<String>] = [:]
    var missed: Bool { chat.map { gaps[Knowledge.key($0.title)] != nil } ?? false }
    private static func mark(_ m: Message) -> String {
        SHA256.hash(data: Data(((m.who == .me ? "我" : "TA") + Knowledge.key(m.text)).utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    private var lookedAt = Date.distantPast
    @Published private(set) var astray = false // 微信停在别的位置，和记着的接不上
    /// 用户说以屏幕上的为准
    func trustScreen() {
        guard astray, let c = chat else { return }
        history[Knowledge.key(c.title)] = c.messages; astray = false
    }

    private func remember(_ c: Chat, switched: Bool) {
        defer { track(c, switched: switched) }
        let key = Knowledge.key(c.title)
        if let old = history[key], let r = Chat.stitch(old, c.messages) {
            history[key] = r.all
            if r.grewUp { scrolledUp[key] = Date() }
            if lostTrack { lostTrack = false }
            astray = false
        } else if collecting, !switched { lostTrack = true // 先留着已经拼好的，翻回来就能接上
        } else if !switched, (history[key] ?? []).count >= 3, Date().timeIntervalSince(lookedAt) < 4 { astray = true // 一下翻过好几屏去看旧消息：最新那句仍然算数
        } else { history[key] = c.messages; scrolledUp[key] = nil; astray = false }
        if history.count > 30 { history = [key: history[key]!] }
    }

    private func track(_ c: Chat, switched: Bool) {
        let key = Knowledge.key(c.title), now = (history[key] ?? []).filter { !$0.isMedia }.map(Self.mark), before = store.lastSeen[key] ?? []
        if let g = gaps[key] { if !g.isDisjoint(with: now) { gaps[key] = nil } }
        else if switched, !before.isEmpty, !now.isEmpty, Set(before).isDisjoint(with: now) { gaps[key] = Set(before) }
        else if !switched, !before.isEmpty, Set(before).isDisjoint(with: now) { return } // 翻得太快没接上，保留原来的位置
        let last = Array(now.suffix(3))
        if !last.isEmpty, last != before { store.lastSeen[key] = last }
    }

    /// 发给模型的对话：平时最近 30 条；刚往上翻过记录，就把翻到的都带上
    private func context(auto: Bool = false) -> (chat: Chat, limit: Int)? {
        guard var c = chat else { return nil }
        let key = Knowledge.key(c.title)
        if !isSample, let h = history[key] { c.messages = h }
        let wide = !auto && scrolledUp[key].map { Date().timeIntervalSince($0) < 600 } == true
        return (c, auto ? 20 : wide ? 100 : 30)
    }
    var contextCount: Int { context().map { min($0.chat.messages.count, $0.limit) } ?? 0 }

    static func tail(_ c: Chat) -> String { c.messages.suffix(2).map { ($0.who == .me ? "我" : "TA") + Knowledge.key($0.text).replacingOccurrences(of: "的", with: "") }.joined(separator: "|").data(using: .utf8).map { SHA256.hash(data: $0).prefix(8).map { String(format: "%02x", $0) }.joined() } ?? "" }

    static var autoDelay: Double = 2.5 // 对方常常连发几条，等停下来再一起回
    private func scheduleAuto() {
        autoTimer?.cancel()
        autoTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.autoDelay))
            guard !Task.isCancelled, let self, autoOn, latest?.who == .them, !answeredNow else { return }
            // 人不在电脑前就先等着，回来时一次性给
            if busy(.reply) || Self.secondsAway() > 180 { scheduleAuto() } else { run(.auto) }
        }
    }

    func setAuto(_ on: Bool) {
        guard let t = chat.map({ Knowledge.key($0.title) }), !isSample else { return }
        autoOn = on
        if on { store.autoChats.insert(t) } else { store.autoChats.remove(t) }
        if on, !busy(.reply), stage == .myTurn || stage == .extended { run(.auto) }
    }

    /// 换语气。眼前已经有推荐时马上按新语气重写，不用再点一次
    func choose(_ p: Preset) {
        let same = p.id == preset.id
        preset = p
        if let t = chat.map({ Knowledge.key($0.title) }), !isSample { store.presetByChat[t] = p.id }
        if !same, stage == .ready || stage == .extended, batches.last?.replies.isEmpty == false { steer(p.id == Preset.auto.id ? "语气按你记得的关系来" : "换成“\(p.name)”的语气") }
    }

    // MARK: 现在轮到谁

    /// 上方推荐区此刻该显示什么。任何时候只有一种，也只有一个最该点的按钮
    enum Stage { case noChat, collecting, writing, ready, extended, myTurn, waiting }
    var stage: Stage {
        guard let c = context()?.chat else { return .noChat }
        if collecting { return .collecting }
        if liveReply != nil { return .writing }
        if let more = since(c), !batches.isEmpty {
            if more.isEmpty { return .ready }
            if c.messages[more.startIndex - 1].who == .them, more.allSatisfy({ $0.who == .them }) { return .extended } // TA 又补了几句。正在看的推荐先别撤走
        }
        return c.messages.last?.who == .me ? .waiting : .myTurn
    }
    /// 最新的一句。在微信里往上翻旧消息时，仍以最新的为准
    var latest: Message? { context()?.chat.messages.last }
    private var answeredNow: Bool { context().flatMap { since($0.chat) }?.isEmpty == true }

    private static func alike(_ a: Message, _ b: Message) -> Bool { a.who == b.who && Message.near(Array(Knowledge.key(a.text)), Array(Knowledge.key(b.text))) > 0 }

    /// 上次给推荐之后又多了哪几句；找不到当时那句时返回 nil
    private func since(_ c: Chat) -> ArraySlice<Message>? {
        let key = Knowledge.key(c.title), ms = c.messages
        if answered[key] == Self.tail(c) { return [] }
        guard let a = anchors[key], !a.isEmpty, ms.count >= a.count else { return nil }
        for end in stride(from: ms.count, through: max(a.count, ms.count - 60), by: -1) {
            let part = ms[(end - a.count)..<end]
            if a.count == 1 ? part.first == a[0] : zip(part, a).allSatisfy(Self.alike) { return ms[end...] }
        }
        return nil
    }

    /// 接下来这批推荐是针对哪一句的
    private func begin(_ c: Chat) {
        let key = Knowledge.key(c.title)
        if since(c)?.isEmpty != true { given[key] = [] }
        answered[key] = Self.tail(c); anchors[key] = Array(c.messages.suffix(2))
    }

    /// 针对眼前这句给过的几批推荐，新的在后
    var batches: [Turn] {
        guard let c = context()?.chat else { return [] }
        let key = Knowledge.key(c.title)
        if let ids = given[key] { return k.turns.filter { ids.contains($0.id) } }
        let t = Self.tail(c) // 刚重启，只能靠指纹认
        return k.turns.filter { !$0.mine && $0.mark == t && ($0.page == .reply || !$0.replies.isEmpty) && $0.chat.map(Knowledge.key) == key }
    }

    // MARK: 对话

    /// 正在为当前聊天写的推荐；在对话里说“短一点”时，也会从那边写过来
    var liveReply: Turn? {
        guard let key = chat.map({ Knowledge.key($0.title) }) else { return nil }
        return [live[.reply], live[.chat].flatMap { $0.replies.isEmpty ? nil : $0 }].compactMap { $0 }.first { $0.chat.map(Knowledge.key) == key }
    }
    /// 对话页：只放和助手说过的话，以及档案的变化。推荐和理由都在回复页
    var talk: [Turn] { k.turns.filter { $0.page == .chat || !$0.changes.isEmpty } }

    /// 输入框：说的话由助手判断是改推荐、聊天还是给资料。空着按回车等于按快捷键
    func submit() {
        let t = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.isEmpty { helpReply(ifNeeded: true); return }
        if Self.wantsArchive(t) { if !busy, !tidying { input = ""; archive() }; return }
        guard !busy(.chat) else { return }
        input = ""; run(.say(t))
    }
    func say(_ t: String) { if !busy(.chat) { run(.say(t)) } }
    func steer(_ t: String) { if !busy(.reply) { run(.steer(t)) } }
    static func wantsArchive(_ t: String) -> Bool { t.range(of: "^(帮我|请|把)*(这个|当前)?(聊天|会话|对话)?(都)?(归档|存档)(一下|下|吧|这个聊天|当前聊天|聊天|会话)*[。！!]?$", options: .regularExpression) != nil }

    /// 快捷键叫出来：翻到回复页，该回就直接写
    func summoned() { helpReply(ifNeeded: true) }

    /// ifNeeded：眼前这句已经有推荐，或者轮到对方了，就不再生成，免得白花额度
    func helpReply(ifNeeded: Bool = false) {
        page = .reply
        guard !busy(.reply) else { return }
        error = nil
        Task {
            await poll(force: true)
            guard !busy(.reply), !needsPermission, chat != nil else { return } // 没打开聊天时，上方本来就写着该做什么
            if !ifNeeded || stage == .myTurn || stage == .extended { run(.reply) }
        }
    }

    func stop(_ p: Page? = nil) { for (k, t) in tasks where p == nil || k == p { t.cancel() } }

    private func run(_ ask: Brain.Ask) {
        error = nil
        var said: Turn?, auto = false, page = Page.reply
        let title = chat?.title, now = context()?.chat
        var ctx: (chat: Chat, limit: Int)?
        let base = k
        switch ask {
        case .analyze:
            page = .chat; ctx = context().map { ($0.chat, Chat.limit) }; let n = ctx?.chat.messages.count ?? 0
            said = Turn(mine: true, text: "分析我和「\(title ?? "")」的聊天（\(n) 条）", onReplyPage: false); progress = "正在读这 \(n) 条聊天…"
        case .steer(let t): said = Turn(mine: true, text: t, chat: title, onReplyPage: true)
        case .say(let t): page = .chat; said = Turn(mine: true, text: t, onReplyPage: false); progress = t.count > 600 ? "正在归档长文，可能要一两分钟…" : nil
        case .auto: auto = true
        case .reply: break
        }
        if let said { k.turns.append(said) }
        if page == .reply, let now { begin(now) }
        if ctx == nil { ctx = context(auto: auto); if !isSample, let c = context() { hear(c.chat) } }
        var turn = Turn(mine: false, text: "", chat: title, auto: auto, onReplyPage: page == .reply, mark: now.map(Self.tail))
        live[page] = turn
        let sampling = isSample, preset = preset, seenChat = ctx
        var digest = false; if case .analyze = ask { digest = true }
        let gap = missed && !sampling
        let wantPicture = !isSample && chat != nil && !astray && usePicture && engine.vision && !(page == .chat && progress != nil)
        tasks[page] = Task {
            let ctx = seenChat
            let image = wantPicture ? await picture() : nil
            let prompt = Brain.prompt(ask, memory: base, chat: ctx?.chat, preset: preset, limit: ctx?.limit ?? 30, image: image != nil, gap: gap)
            var u = Update(), broken = false
            var fixes: [(from: String, to: String)] = []
            var failure: Error?
            do {
                for try await raw in self.ask(prompt, image) {
                    if raw.hasPrefix(Brain.partialMark) {
                        if sampling == isSample, let p = Brain.partialSay(String(raw.dropFirst())) {
                            var t = turn; t.text += (t.text.isEmpty ? "" : "\n") + p; live[page] = t
                        }
                        continue
                    }
                    guard let l = Brain.parse(raw) else { broken = true; continue }
                    switch l.t {
                    case "reply": if let t = l.text, !t.isEmpty { turn.replies.append(Reply(style: l.style ?? "", text: t)) }
                    case "say": if let t = l.text, !t.isEmpty { turn.text += (turn.text.isEmpty ? "" : "\n") + t }
                    case "person": if let p = l.person { u.upserts.append(p); if page == .chat, progress != nil { progress = "已整理 \(p.name)，继续…" } } else { broken = true }
                    case "forget": if let i = l.id { u.removeIDs.append(i) }
                    case "next": turn.next = l.items.map { Array($0.prefix(3)) }
                    case "summary": u.summary = l.text
                    case "guide": u.guideAdd = (u.guideAdd ?? []) + (l.add ?? []); u.guideDrop = (u.guideDrop ?? []) + (l.drop ?? [])
                    case "fix": if let a = l.from, let b = l.to { fixes.append((a, b)) }
                    default: break
                    }
                    if sampling == isSample {
                        if page == .chat, l.t == "reply", turn.replies.count == 1 { self.page = .reply } // 指令是改回复的，翻回去看结果
                        live[page] = turn
                    }
                }
            } catch { failure = error }
            if let t = ctx?.chat.title, !sampling, !isSample { fix(fixes, in: t) }
            guard sampling == isSample else { return } // 中途进出了示例，丢弃
            if digest, failure == nil, !Task.isCancelled, !broken, let c = ctx?.chat { // 已经归档过，后台不用再整理一遍
                for x in c.messages { seen[c.title, default: []].insert((x.who == .me ? "我" : x.name ?? "对方") + Knowledge.key(x.text)) }
                heard.removeAll { $0.chat == c.title }
            }
            if page == .chat, !turn.replies.isEmpty, let now { begin(now) }
            finish(turn, on: page, said: said, update: u, broken: broken, failure: failure)
        }
    }

    private func finish(_ t: Turn, on page: Page, said: Turn?, update: Update, broken: Bool, failure: Error?) {
        var turn = t
        live[page] = nil; if page == .chat { progress = nil }
        let stopped = tasks[page]?.isCancelled == true
        func say(_ s: String) { if page == .reply { fail(s) } else { error = s } }
        if let failure, !stopped { say(failure.localizedDescription) }
        if failure == nil, !stopped {
            let prev = k
            turn.changes = k.apply(update)
            if !turn.changes.isEmpty { before = prev; undoTurn = turn.id }
            if broken { turn.changes.append("有内容没存上，请再说一次") }
            if turn.text.isEmpty && turn.replies.isEmpty {
                if turn.changes.isEmpty { say("这次没有得到结果，请再试一次。") } else { turn.text = "记住了。" }
            }
        }
        if turn.text.isEmpty && turn.replies.isEmpty {
            // 什么都没拿到：把话还给输入框
            if let said {
                k.turns.removeAll { $0.id == said.id }
                if page == .chat, input.isEmpty { input = said.text }
            }
        } else {
            // 同一个聊天连续的自动建议只留最新一组
            if turn.auto, let l = k.turns.last, l.auto, l.chat == turn.chat { k.turns.removeLast() }
            // 两边可能同时在写，答复要跟在自己的问题后面
            let at = said.flatMap { s in k.turns.firstIndex { $0.id == s.id } }.map { $0 + 1 } ?? k.turns.count
            k.turns.insert(turn, at: at)
            if page == .reply || !turn.replies.isEmpty, let c = turn.chat { given[Knowledge.key(c), default: []].append(turn.id) }
        }
        if k.turns.count > 200 { // 只删已经压缩过的
            let n = min(k.turns.count - 200, k.digested); k.turns.removeFirst(n); k.digested -= n
        }
        commit(); schedule()
    }

    /// 点选关系：不用等模型，直接记下
    func introduce(_ title: String, as relation: String?) {
        guard let relation else { ignored.insert(title); if !isSample { store.ignoredChats = ignored }; return }
        before = k
        k.turns.append(Turn(mine: true, text: "「\(title)」是我的\(relation)"))
        let log = k.apply(Update(upserts: [Patch(name: title, relation: relation)]))
        let t = Turn(mine: false, text: "记住了。想到什么可以随时补充，比如怎么认识的、有什么忌讳、最近在忙什么，我回得会更准。", changes: log)
        k.turns.append(t); undoTurn = t.id; commit()
    }

    /// 点一条推荐：按设置复制、切回微信，或直接填进微信的输入框。从不按回车，发不发由用户决定
    func pick(_ r: Reply, in turn: String) {
        board.clearContents(); board.setString(r.text, forType: .string)
        let key = turn + r.id, title = chat?.title
        show(isSample || tap == .copy ? "已复制" : "已复制，⌘V 粘贴", on: key)
        guard !isSample, tap != .copy else { return }
        if tap == .back, !store.fillAsked { store.picks += 1; offerFill = store.picks >= 2 }
        backToWeChat()
        guard tap == .fill else { return }
        guard canFill() else { show("已复制，⌘V 粘贴。直接填还差一个权限，见设置", on: key); return }
        Task {
            await poll(force: true) // 粘之前再看一眼，确认微信里还是这个人
            guard chat?.title == title else { fail("微信已经切到别的聊天，没有自动填。"); return }
            for _ in 0..<15 where !weChatInFront { try? await Task.sleep(for: .milliseconds(30)) }
            if paste() { show("已填进微信，回车发送", on: key) }
        }
    }
    /// 用过两次还在手动粘贴，就问一次要不要省掉这一步
    @Published private(set) var offerFill = false
    func answerFill(_ yes: Bool) { store.fillAsked = true; offerFill = false; if yes { tap = .fill } }
    private func show(_ note: String, on key: String) {
        picked = (key, note)
        Task { try? await Task.sleep(for: .seconds(2.5)); if picked?.id == key, picked?.note == note { picked = nil } }
    }
    /// 键盘还给微信，接着打字或粘贴
    func backToWeChat() { onHandOff(); activate() }

    // MARK: 记忆

    private func commit() {
        guard !isSample else { return }
        do { try k.save(to: memoryURL) } catch { self.error = "记忆保存失败：\(error.localizedDescription)" }
    }

    func undo() {
        guard let id = undoTurn, let i = k.turns.firstIndex(where: { $0.id == id }) else { return }
        k.people = before.people; k.summary = before.summary; k.guide = before.guide; k.turns[i].changes = ["已撤销"]; undoTurn = nil; commit()
    }
    func clearTurns() { k.turns = []; k.digested = 0; undoTurn = nil; commit() }
    func forgetEverything() {
        k = Knowledge(); heard = []; undoTurn = nil; before = Knowledge()
        history = [:]; corrected = [:]; seen = [:]; gaps = [:]; scrolledUp = [:]; answered = [:]; anchors = [:]; given = [:]; store.lastSeen = [:]
        commit()
    }

    private var heard: [Heard] = []            // 待整理的微信消息，只在内存里
    private var seen: [String: Set<String>] = [:]
    private var timer: Task<Void, Never>?
    /// 攒一批再整理，省额度：有实际内容的消息攒够 12 条、停顿 30 秒才整理；不够就等 10 分钟
    private var tidyDelay: Double { heard.count >= 40 ? 1 : heard.count >= 12 ? 30 : 600 }

    /// 收下一个微信聊天里新出现的消息，稍后和其他聊天的一起整理
    func hear(_ c: Chat, asked: Bool = false) {
        guard asked || (learning && !ignored.contains(c.title)) else { return }
        let old = scrolledUp[Knowledge.key(c.title)] != nil ? Set(c.messages.dropLast(8).map(\.text)) : []
        var fresh: [Heard] = []
        var time: String?
        for x in c.messages {
            time = x.time ?? time
            guard !x.isMedia, !Chat.isTrivial(x.text) else { continue }
            let who = x.who == .me ? "我" : (x.name ?? "对方")
            let id = who + Knowledge.key(x.text), known = seen[c.title] ?? []
            if !known.contains(id), !known.contains(where: { Message.near(Array($0), Array(id)) == 1 }) { // 只是这次认得差一个字，不算新的
                seen[c.title, default: []].insert(id)
                fresh.append(Heard(chat: c.title, isGroup: c.isGroup, speaker: who, text: x.text, old: old.contains(x.text), time: time))
            }
        }
        guard !fresh.isEmpty else { return }
        heard = Array((heard + fresh).suffix(200))
        schedule()
    }

    private func schedule() {
        timer?.cancel()
        timer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(self?.tidyDelay ?? 0))
            if !Task.isCancelled { self?.tidy() }
        }
    }

    /// 用户主动要求：把当前聊天和攒着的消息马上归档，不等凑够一批
    func archive() {
        guard !busy, !tidying, !isSample else { return }
        error = nil
        Task {
            await poll(force: true)
            if let c = context()?.chat { hear(c, asked: true) }
            if heard.isEmpty { k.turns.append(Turn(mine: false, text: chat == nil ? "没看到聊天。先在微信里点开一个聊天，再让我归档。" : "这个聊天看得到的内容都归档过了。想补更早的，在微信里往上翻一翻再点。")); commit() } else { tidy(asked: true) }
        }
    }

    /// 退出前把攒着的消息整理完，最多等 20 秒
    var hasPending: Bool { heard.count >= 4 && !isSample }
    func flush() async {
        let end = Date().addingTimeInterval(20)
        stop(); while busy, Date() < end { try? await Task.sleep(for: .milliseconds(50)) }
        tidy()
        while tidying, Date() < end { try? await Task.sleep(for: .milliseconds(100)) }
    }

    private func tidy(asked: Bool = false) {
        guard !tidying, !isSample else { return } // 正在整理的那次结束后会再检查
        if busy { schedule(); return }
        let old = max(k.turns.count - Librarian.keepTurns, 0)
        let batch = heard, base = k
        let turns = old - k.digested >= 8 ? k.turns[k.digested..<old] : []
        guard !batch.isEmpty || !turns.isEmpty else { return }
        tidying = true
        Task {
            defer { tidying = false }
            let u: Update
            do { u = try await organize(base, batch, turns) } catch { if asked { self.error = "没归档成：\(error.localizedDescription)" }; return } // 失败就留到下次有新消息时
            guard asked || learning || batch.isEmpty else { return }
            // 整理期间记忆变了：放弃这次结果，按最新内容重来
            guard !busy, !isSample, k == base else { schedule(); return }
            let prev = k
            let log = k.apply(u, background: true)
            k.digested += turns.count
            heard.removeAll { batch.contains($0) }
            if log.isEmpty, asked { k.turns.append(Turn(mine: false, text: "看过了，没有需要新归档的内容。")) }
            if !log.isEmpty {
                before = prev
                let t = Turn(mine: false, text: u.reply.isEmpty ? "整理了一下记忆。" : u.reply, changes: (batch.isEmpty ? [] : ["来自微信聊天"]) + log)
                k.turns.append(t); undoTurn = t.id
            }
            commit()
            if !heard.isEmpty { schedule() }
        }
    }

    // MARK: 其他

    func savePresets(_ p: [Preset]) {
        presets = p; store.presets = p
        preset = p.first { $0.id == preset.id } ?? .auto
    }

    /// 示例用虚构对话和空白记忆，不会写进真实记忆
    func loadSample() {
        guard !isSample else { return }
        stop(); endCollect(); autoTimer?.cancel(); live = [:]; progress = nil; page = .reply; error = nil; undoTurn = nil
        realMemory = k; k = Knowledge(); isSample = true
        _ = k.apply(Update(upserts: [Patch(name: "小林", relation: "大学同学", facts: ["爱看展", "周末常有空", "性子急"], status: "很熟，常约着出门。这次 TA 已经问了两遍。", tips: ["先给准话，再开玩笑"])]))
        autoOn = false; preset = .auto; anchors = [:]; given = [:]
        chat = Chat(title: "小林", isGroup: false, messages: [
            .init(who: .them, text: "周六那个展你还去吗"),
            .init(who: .me, text: "想去！不过周六上午可能有点事"),
            .init(who: .them, text: "那下午呢，我票都看好了"),
            .init(who: .them, text: "你到底来不来呀，再不买就没了"),
        ])
    }

    func exitSample() {
        stop(); live = [:]; progress = nil; error = nil; undoTurn = nil
        k = realMemory ?? k; realMemory = nil; ignored = store.ignoredChats
        isSample = false; chat = nil; answered = store.answered; anchors = [:]; given = [:]
        if !heard.isEmpty { schedule() }
        Task { await watcher.reset(); await poll() }
    }

    func openWeChat() { if !WeChatWatcher.open() { fail("这台电脑上没找到微信 Mac 版。") } }

    /// 录屏权限要重新打开应用才生效
    func relaunch() {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "sleep 0.6; /usr/bin/open \"$0\"", Bundle.main.bundlePath]
        try? p.run()
        NSApp.terminate(nil)
    }

    func requestPermission() {
        CGRequestScreenCaptureAccess()
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!)
    }
}
