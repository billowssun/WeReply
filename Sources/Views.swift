import SwiftUI

extension Color {
    /// 主色：深浅模式各取一档，保证文字对比度
    static let brand = Color(nsColor: NSColor(name: nil) { a in
        a.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(srgbRed: 0.36, green: 0.80, blue: 0.58, alpha: 1) : NSColor(srgbRed: 0.04, green: 0.48, blue: 0.30, alpha: 1)
    })
    static let brandFill = Color(red: 0.04, green: 0.48, blue: 0.30)
    private static func pair(_ light: CGFloat, _ dark: CGFloat) -> Color {
        Color(nsColor: NSColor(name: nil) { NSColor(white: $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light, alpha: 1) })
    }
    static let canvas = pair(0.955, 0.12) // 回复页的底
    static let pane = pair(1, 0.16)       // 对话页的底
    static let card = pair(1, 0.2)
    static let line = Color.primary.opacity(0.09)
}

/// 放在微信旁边的主窗口，是否置顶由设置决定。点它不会抢走微信的焦点，除非要打字。
final class FloatingPanel: NSPanel {
    override var canBecomeKey: Bool { true }

    convenience init(_ m: AppModel) {
        self.init(contentRect: NSRect(x: 0, y: 0, width: 380, height: 740),
                  styleMask: [.titled, .closable, .miniaturizable, .resizable, .nonactivatingPanel, .fullSizeContentView], backing: .buffered, defer: false)
        title = "WeReply"
        toolbar = NSToolbar() // 空工具栏让标题栏变高，红绿灯和标题对齐
        toolbarStyle = .unified
        titlebarSeparatorStyle = .none
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        hidesOnDeactivate = false
        becomesKeyOnlyIfNeeded = true
        isReleasedWhenClosed = false
        let v = NSHostingView(rootView: ContentView(m: m))
        v.safeAreaRegions = [] // 否则对话会滚到标题栏底下，还会挡住上面的按钮
        contentView = v
        m.onWindowSettings = { [weak self, weak m] in if let m { self?.apply(m) } }
        m.onHandOff = { [weak self] in // 不激活的面板会一直占着键盘，收起再放回来，⌘V 才会进微信
            guard let self, isKeyWindow else { return }
            orderOut(nil); orderFrontRegardless()
        }
        m.onTyping = { [weak self] in self?.makeKey() }
        onEscape = { [weak m] in m?.backToWeChat() }
        apply(m)
    }

    private var onEscape: () -> Void = {}
    /// 系统默认按 Esc 会把窗口关掉；改成回微信接着打字
    override func cancelOperation(_ sender: Any?) { onEscape() }

    private func apply(_ m: AppModel) {
        isFloatingPanel = m.pinned
        level = m.pinned ? .floating : .normal
        collectionBehavior = m.allSpaces ? [.canJoinAllSpaces, .fullScreenAuxiliary] : [.moveToActiveSpace, .fullScreenAuxiliary]
    }

    override func sendEvent(_ e: NSEvent) {
        if e.type == .leftMouseDown { orderFrontRegardless() } // 不置顶时，点一下就回到最前
        super.sendEvent(e)
    }
}

struct ContentView: View {
    @ObservedObject var m: AppModel
    @State private var sheet: Sheet?
    @State private var back = 0   // 往回看了几批推荐
    @State private var shown = 30 // 只画最近的，对话再长也不卡
    @State private var profileOpen = false
    @State private var short = false // 窗口矮，资料只留一行，把地方让给推荐
    @State private var seen: String? // 对话页看到哪一条了，之后的算新消息
    @FocusState private var typing: Bool
    @Environment(\.controlActiveState) private var window
    @Environment(\.accessibilityReduceMotion) private var still
    enum Sheet: String, Identifiable { case settings, presets, memory, engine; var id: String { rawValue } }

    var body: some View {
        ZStack {
            if m.page == .reply { replyPage.transition(.move(edge: .leading)) } else { chatPage.transition(.move(edge: .trailing)) }
        }
        .animation(still ? nil : .snappy(duration: 0.26), value: m.page).clipped()
        .frame(minWidth: 340, minHeight: 440)
        .background(m.page == .reply ? Color.canvas : .pane)
        .tint(.brand)
        .sheet(item: $sheet) { s in
            switch s {
            case .settings: SettingsView(m: m) { sheet = $0 }
            case .presets: PresetEditor(items: m.presets) { m.savePresets($0) }
            case .memory: MemoryView(m: m)
            case .engine: EngineView(m: m) { sheet = $0 }
            }
        }
        .onChange(of: m.showSettings) { if m.showSettings { sheet = .settings; m.showSettings = false } }
        .onAppear { seen = m.talk.last?.id }
        .onChange(of: m.page) { seen = m.talk.last?.id }
        .onChange(of: m.talk.last?.id) { if m.page == .chat { seen = m.talk.last?.id } }
        .onChange(of: "\(m.chat?.title ?? "")\(m.batches.last?.id ?? "")") { back = 0 }
    }

    // MARK: 回复页：资料卡片、推荐、翻页

    private var replyPage: some View {
        VStack(spacing: 0) {
            HStack { Text("WeReply").font(.system(size: 13, weight: .semibold)); Spacer(); tools }.modifier(Bar())
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if !m.isSample, m.setupHint != nil || m.needsPermission { setup }
                    else if m.stage == .noChat { start }
                    else {
                        if let c = m.chat { profile(c).padding(.bottom, 6) }
                        quote
                        errorBox
                        switch m.stage {
                        case .collecting: collector
                        case .writing: writing
                        case .ready, .extended: results
                        case .myTurn: answer
                        case .waiting: waiting
                        case .noChat: EmptyView()
                        }
                    }
                    if m.chat == nil { errorBox }
                }
                .padding(.horizontal, 14).padding(.top, 2).padding(.bottom, 14).frame(maxWidth: 640, alignment: .leading).frame(maxWidth: .infinity)
            }.scrollBounceBehavior(.basedOnSize)
            pageButton
        }.background(Color.canvas).onGeometryChange(for: Bool.self) { $0.size.height < 580 } action: { short = $0 }
    }

    private struct Bar: ViewModifier { func body(content: Content) -> some View { content.padding(.leading, 91).padding(.trailing, 10).frame(height: 52) } }

    @ViewBuilder private var tools: some View {
        if m.isSample { Chip(text: "退出示例", quiet: true) { m.exitSample() }.fixedSize() }
        Button { sheet = .settings } label: { Image(systemName: "gearshape").font(.system(size: 14)).foregroundStyle(.secondary).frame(width: 28, height: 28).contentShape(Rectangle()) }
            .buttonStyle(Press()).help("设置（⌘,）").accessibilityLabel("设置")
    }

    /// 资料卡片：回之前先想起 TA 是谁。平时只露最有用的几句，展开看更多
    private func profile(_ c: Chat) -> some View {
        let p = m.k.find(c.title), tags = (p?.facts ?? []).filter { $0.count <= 14 && !$0.contains(c.title) }.prefix(3)
        let more = p.map { !$0.facts.isEmpty || !$0.history.isEmpty || $0.tips.count > 1 || $0.status.count > 44 } ?? false, open = profileOpen && more
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Text(String(c.title.prefix(1))).font(.system(size: 17, weight: .semibold)).foregroundStyle(Color.brand).frame(width: 40, height: 40)
                    .background(Color.brand.opacity(0.13), in: RoundedRectangle(cornerRadius: 10)).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(c.title).font(.system(size: 15, weight: .semibold)).lineLimit(1)
                    Text(status(c)).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
                menu(c)
            }
            if let p {
                if open {
                    part("基本信息", Array(p.facts.prefix(8)))
                    part("最近的事", Array(p.history.suffix(3).reversed()))
                    part("关系判断", p.status.isEmpty ? [] : [p.status])
                    part("聊天建议", Array(p.tips.prefix(5)))
                } else if !short {
                    if !tags.isEmpty { FlowLayout(spacing: 5) { ForEach(Array(tags.enumerated()), id: \.offset) { _, x in
                        Text(x).font(.system(size: 11)).foregroundStyle(.secondary).padding(.horizontal, 7).padding(.vertical, 3).background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 5))
                    } } }
                    if !p.status.isEmpty { Text(p.status).font(.system(size: 12)).lineSpacing(2).lineLimit(2).fixedSize(horizontal: false, vertical: true) }
                    if let tip = p.tips.first {
                        HStack(alignment: .firstTextBaseline, spacing: 5) { Image(systemName: "lightbulb").font(.system(size: 10)); Text(tip).lineLimit(1) }.font(.system(size: 12)).foregroundStyle(Color.brand)
                    }
                }
                if more {
                    HStack {
                        Button { profileOpen.toggle() } label: {
                            HStack(spacing: 4) { Text(open ? "收起" : "展开资料"); Image(systemName: open ? "chevron.up" : "chevron.down").font(.system(size: 8, weight: .bold)) }.contentShape(Rectangle())
                        }
                        Spacer()
                        if open { Button("完整档案") { sheet = .memory } }
                    }.buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(.secondary)
                }
            } else if let s = m.stranger { ask(s) }
        }
        .padding(12).frame(maxWidth: .infinity, alignment: .leading).background(Color.card, in: RoundedRectangle(cornerRadius: 14)).overlay(RoundedRectangle(cornerRadius: 14).stroke(Color.line))
    }

    @ViewBuilder private func part(_ title: String, _ items: [String]) -> some View {
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 11, weight: .semibold)).foregroundStyle(Color.brand)
                ForEach(Array(items.enumerated()), id: \.offset) { _, x in Text(x).font(.system(size: 12)).lineSpacing(2).textSelection(.enabled).fixedSize(horizontal: false, vertical: true) }
            }
        }
    }

    private func menu(_ c: Chat) -> some View {
        Menu {
            Button("完整档案…") { sheet = .memory }
            Button("补充聊天并分析…") { m.collect() }.disabled(m.isSample)
            Button("现在就归档") { m.archive() }.disabled(m.busy || m.tidying || m.isSample)
            Divider()
            Toggle("来消息自动推荐", isOn: autoOn).disabled(m.isSample)
            Menu("语气") { tones }
        } label: {
            Image(systemName: "ellipsis").font(.system(size: 13, weight: .semibold)).foregroundStyle(.secondary).frame(width: 28, height: 28).contentShape(Rectangle())
        }.menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize().accessibilityLabel("\(c.title) 的更多操作")
    }

    private func status(_ c: Chat) -> String {
        if m.tidying { return "正在归档…" }
        let r = m.k.find(c.title)?.relation ?? ""
        return r.isEmpty ? c.isGroup ? "群聊" : m.stranger == nil ? "没有资料" : "还不认识" : r
    }

    /// 最新的一句，顺便能看出有没有认错字
    private var quote: some View {
        HStack(spacing: 8) {
            if let l = m.latest {
                RoundedRectangle(cornerRadius: 1.5).fill(l.who == .me ? Color.secondary.opacity(0.35) : .brand.opacity(0.6)).frame(width: 3)
                Text("\(l.who == .me ? "我" : l.name ?? "TA")：\(l.shown)").font(.system(size: 13)).foregroundStyle(l.who == .me ? .secondary : .primary)
                    .lineLimit(m.page == .reply ? 2 : 1).padding(.vertical, 3).frame(maxWidth: .infinity, alignment: .leading)
            }
        }.fixedSize(horizontal: false, vertical: true)
    }

    /// 翻到对话页。那边有动静，这里看得到
    private var pageButton: some View {
        let last = m.talk.last, fresh = last.map { !$0.mine && $0.id != seen } ?? false
        return Button { m.turn(to: .chat) } label: {
            HStack(spacing: 10) {
                Image(systemName: "bubble.left.and.text.bubble.right").font(.system(size: 15)).foregroundStyle(Color.brand).frame(width: 22)
                VStack(alignment: .leading, spacing: 1) {
                    Text("给 AI 下指令").font(.system(size: 13, weight: .medium))
                    Text(m.busy(.chat) ? "正在回答…" : fresh ? (last?.changes.first == "来自微信聊天" ? "档案有更新" : "有新回答") : "想怎么回、问看法、补充资料").font(.system(size: 11)).foregroundStyle(fresh ? Color.brand : .secondary)
                }
                Spacer(minLength: 0)
                if m.busy(.chat) { ProgressView().controlSize(.mini) } else if fresh { Circle().fill(Color.brand).frame(width: 7, height: 7) }
                Text("⌘D").font(.system(size: 11)).foregroundStyle(.secondary.opacity(0.8))
                Image(systemName: "chevron.right").font(.system(size: 11, weight: .bold)).foregroundStyle(.secondary)
            }.padding(.horizontal, 16).frame(height: 52).frame(maxWidth: .infinity).background(Color.pane).overlay(alignment: .top) { Rectangle().fill(Color.line).frame(height: 1) }.contentShape(Rectangle())
        }.buttonStyle(Press()).keyboardShortcut("d").accessibilityLabel("给 AI 下指令")
    }

    // MARK: 对话页的顶部

    private var chatPage: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button { m.turn(to: .reply) } label: {
                    HStack(spacing: 4) { Image(systemName: "chevron.left").font(.system(size: 11, weight: .bold)); Text("回复") }.font(.system(size: 13, weight: .medium)).foregroundStyle(Color.brand).frame(height: 28).contentShape(Rectangle())
                }.buttonStyle(Press()).keyboardShortcut("d").help("翻回回复页（⌘D）")
                Spacer(minLength: 0)
                tools
            }.modifier(Bar()).overlay { Text("给 AI 下指令").font(.system(size: 13, weight: .semibold)) }
            if let c = m.chat {
                HStack(spacing: 8) { Text(c.title).font(.system(size: 13, weight: .semibold)).lineLimit(1).frame(maxWidth: 90, alignment: .leading).fixedSize(horizontal: true, vertical: false); quote; pill }
                    .padding(.horizontal, 14).padding(.bottom, 9).frame(maxWidth: 640)
            }
            Rectangle().fill(Color.line).frame(height: 1)
            talk
            errorBox.padding(.horizontal, 12).padding(.top, 8)
            composer
        }.background(Color.pane).onAppear { typing = true }
    }

    /// 在对话页也看得到推荐的进展，点一下翻回去
    @ViewBuilder private var pill: some View {
        switch m.stage {
        case .myTurn: small("帮我回", solid: true) { m.helpReply() }.disabled(m.busy(.reply))
        case .ready, .extended: small(m.batches.last.map { $0.replies.isEmpty ? "建议先不回" : "\($0.replies.count) 条推荐" } ?? "", solid: false) { m.turn(to: .reply) }
        case .writing: ProgressView().controlSize(.mini)
        case .waiting: Text("等 TA 回").font(.system(size: 11)).foregroundStyle(.secondary)
        default: EmptyView()
        }
    }
    private func small(_ s: String, solid: Bool, _ act: @escaping () -> Void) -> some View {
        Button(action: act) {
            Text(s).font(.system(size: 12, weight: .medium)).foregroundStyle(solid ? .white : Color.brand).padding(.horizontal, 10).padding(.vertical, 4)
                .background(solid ? Color.brandFill : .brand.opacity(0.13), in: Capsule()).contentShape(Capsule())
        }.buttonStyle(Press()).fixedSize()
    }

    /// 轮到我
    @ViewBuilder private var answer: some View {
        hint
        primary(m.busy(.reply) ? "还在写另一个聊天的…" : "帮我回这句") { m.helpReply() }.disabled(m.busy(.reply))
        HStack {
            tone
            Spacer(minLength: 0)
            auto("来消息自动推荐")
        }
    }

    private func primary(_ s: String, _ act: @escaping () -> Void) -> some View {
        Button(action: act) {
            HStack(spacing: 7) { Text(s).font(.system(size: 13, weight: .semibold)); Text("⌥⌘R").font(.system(size: 11)).opacity(0.7) }
                .foregroundStyle(.white).frame(maxWidth: .infinity).frame(height: 34)
                .background(Color.brandFill, in: RoundedRectangle(cornerRadius: 9)).contentShape(Rectangle())
        }.buttonStyle(Press()).help("在任何软件里按 ⌥⌘R 都行").accessibilityLabel(s)
    }

    @ViewBuilder private var writing: some View {
        let t = m.liveReply
        if let t { cards(t) }
        if let t, t.replies.isEmpty, !t.text.isEmpty { Text(t.text).fixedSize(horizontal: false, vertical: true) }
        else { VStack(spacing: 7) { ForEach(0..<max(3 - (t?.replies.count ?? 0), 0), id: \.self) { _ in skeleton } } }
        HStack(spacing: 6) {
            ProgressView().controlSize(.mini)
            Text("正在想怎么回…").font(.system(size: 12)).foregroundStyle(.secondary)
            Spacer(minLength: 0)
            Chip(text: "停止", quiet: true) { m.stop(m.live[.reply]?.id == t?.id ? .reply : .chat) }
        }
    }

    private var skeleton: some View {
        VStack(alignment: .leading, spacing: 7) {
            Capsule().fill(Color.primary.opacity(0.08)).frame(width: 210, height: 9)
            Capsule().fill(Color.primary.opacity(0.05)).frame(width: 60, height: 7)
        }.padding(.horizontal, 12).frame(maxWidth: .infinity, minHeight: 50, alignment: .leading).background(Color.card.opacity(0.6), in: RoundedRectangle(cornerRadius: 11)).accessibilityHidden(true)
    }

    /// 写好了
    @ViewBuilder private var results: some View {
        let all = m.batches, i = max(all.count - 1 - back, 0)
        if all.indices.contains(i) {
            let t = all[i], more = m.stage == .extended, none = t.replies.isEmpty
            if more {
                primary("TA 又说了，按新消息重写") { m.helpReply() }.disabled(m.busy(.reply))
                Text("刚才那句的推荐，还能用").font(.system(size: 11)).foregroundStyle(.secondary)
            }
            if none {
                VStack(alignment: .leading, spacing: 9) {
                    Text(t.text).textSelection(.enabled).lineSpacing(2).fixedSize(horizontal: false, vertical: true)
                    Chip(text: "还是想发一条") { m.steer("我还是想主动发一条，帮我想想") }
                }.padding(12).frame(maxWidth: .infinity, alignment: .leading).background(Color.card, in: RoundedRectangle(cornerRadius: 11))
            } else { cards(t) }
            if all.count > 1 || !none && !t.text.isEmpty {
                HStack(alignment: .top, spacing: 8) {
                    if !none, !t.text.isEmpty { Fold(text: t.text).id(t.id) }
                    Spacer(minLength: 0)
                    if all.count > 1 { pager(i, all.count).padding(.top, -3) }
                }
            }
            if !more, !none {
                FlowLayout(spacing: 6) {
                    ForEach(["换一批", "短一点", "热情点", "客气点"], id: \.self) { x in Chip(text: x, quiet: true) { m.steer(x) } }
                    tone
                }.disabled(m.busy(.reply))
            }
            if m.offerFill, !none, !m.isSample { offer }
            }
    }

    private var offer: some View {
        HStack(spacing: 10) {
            Text("嫌 ⌘V 麻烦？可以点一下就填进微信输入框").foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button("开启") { m.answerFill(true) }.foregroundStyle(Color.brand).fontWeight(.medium).help("需要“辅助功能”权限。只帮你粘贴，不会替你发送")
            Button("不用") { m.answerFill(false) }.foregroundStyle(.secondary)
        }.buttonStyle(.plain).font(.system(size: 12)).padding(.horizontal, 2)
    }

    private func cards(_ t: Turn) -> some View {
        VStack(spacing: 7) {
            ForEach(Array(t.replies.enumerated()), id: \.offset) { i, r in
                ReplyCard(number: i + 1, reply: r, tap: m.isSample ? .copy : m.tap, note: m.picked?.id == t.id + r.id ? m.picked?.note : nil) { m.pick(r, in: t.id) }
            }
        }
    }

    private func pager(_ i: Int, _ n: Int) -> some View {
        HStack(spacing: 2) {
            Button { back += 1 } label: { Image(systemName: "chevron.left").frame(width: 20, height: 22).contentShape(Rectangle()) }.disabled(i == 0).accessibilityLabel("上一批")
            Text("\(i + 1)/\(n)").monospacedDigit()
            Button { back -= 1 } label: { Image(systemName: "chevron.right").frame(width: 20, height: 22).contentShape(Rectangle()) }.disabled(back == 0).accessibilityLabel("下一批")
        }.font(.system(size: 11)).foregroundStyle(.secondary).buttonStyle(.plain)
    }

    /// 轮到对方：不催，也不留旧推荐
    @ViewBuilder private var waiting: some View {
        Text("轮到 TA 了，等回复就好。").foregroundStyle(.secondary)
        HStack {
            Chip(text: "想再发一条", quiet: true) { m.steer("我还是想主动发一条，帮我想想") }.disabled(m.busy(.reply))
            Chip(text: "分析聊天", quiet: true) { m.collect() }.disabled(m.isSample).help("往上翻一翻，看看你们聊得怎么样，顺便归档")
            Spacer(minLength: 0)
            auto("TA 回了自动推荐")
        }
    }

    /// 只在看到的内容有问题时才出现
    @ViewBuilder private var hint: some View {
        if m.astray { hint("微信停在旧消息那边，这里仍是最新那句", "以屏幕为准") { m.trustScreen() } }
        else if m.missed { hint("中间有一段我没看到", "往上翻补上") { m.collect() } }
        else if m.thin { hint("只看到 \(m.contextCount) 条，多看点会更准", "往上翻补上") { m.collect() } }
    }
    private func hint(_ s: String, _ link: String, _ act: @escaping () -> Void) -> some View {
        HStack(spacing: 6) {
            Text(s).foregroundStyle(.secondary)
            Button(link, action: act).buttonStyle(.plain).foregroundStyle(Color.brand).fontWeight(.medium)
        }.font(.system(size: 12))
    }

    private var autoOn: Binding<Bool> { Binding(get: { m.autoOn }, set: { m.setAuto($0) }) }
    private func auto(_ s: String) -> some View {
        Toggle(s, isOn: autoOn).toggleStyle(.switch).controlSize(.mini).font(.system(size: 12)).foregroundStyle(.secondary).disabled(m.isSample)
            .help("只对这个聊天生效。TA 来新消息时自动写好推荐，会多用一些额度")
    }
    @ViewBuilder private var tones: some View {
        ForEach([Preset.auto] + m.presets) { p in Toggle("\(p.icon) \(p.name)", isOn: Binding(get: { m.preset.id == p.id }, set: { _ in m.choose(p) })) }
        Divider()
        Button("编辑语气…") { sheet = .presets }
    }
    private var tone: some View {
        Menu { tones } label: {
            HStack(spacing: 4) {
                Text("语气：\(m.preset.name)").lineLimit(1)
                Image(systemName: "chevron.down").font(.system(size: 7, weight: .bold))
            }.font(.system(size: 12)).foregroundStyle(.secondary).padding(.horizontal, 9).padding(.vertical, 4)
                .background(Color.primary.opacity(0.055), in: Capsule()).contentShape(Capsule())
        }.menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden).fixedSize().help("默认按我记得的关系判断；换了会马上重写")
    }

    // MARK: 开始使用

    private var setup: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("还差一步就能用").font(.system(size: 15, weight: .semibold))
            step(m.setupHint == nil, "接上一个模型", m.setupHint.map { "\(m.engine.name)：\($0)" } ?? "\(m.engine.name) 已就绪") {
                small("选择模型…", solid: true) { sheet = .engine }
                Chip(text: "重新检查", quiet: true) { m.checkEngine() }
            }
            step(!m.needsPermission, "允许录屏", m.needsPermission ? "用来看懂微信窗口，截图不保存。在系统设置里打开 WeReply，再回来点“已允许”。" : "已允许") {
                small("打开系统设置", solid: true) { m.requestPermission() }
                Chip(text: "已允许，重新打开", quiet: true) { m.relaunch() }
            }
        }.padding(.top, 4)
    }
    private func step(_ done: Bool, _ title: String, _ note: String, @ViewBuilder _ actions: () -> some View) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: done ? "checkmark.circle.fill" : "circle").font(.system(size: 16)).foregroundStyle(done ? Color.brand : .secondary)
            VStack(alignment: .leading, spacing: 5) {
                Text(title).fontWeight(.medium)
                Text(note).font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                if !done { HStack(spacing: 8, content: actions).padding(.top, 2) }
            }
        }
    }

    private var start: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                if m.preparing { ProgressView().controlSize(.small) }
                Text(m.preparing ? "正在准备文字识别" : "在微信里点开一个聊天").font(.system(size: 15, weight: .semibold))
            }
            Text(m.preparing ? "新装或系统更新后第一次要等半分钟，以后打开就能用。" : "我会认出是谁，帮你想怎么回。").foregroundStyle(.secondary)
            HStack(spacing: 8) {
                if !m.preparing { small("打开微信", solid: true) { m.openWeChat() } }
                Chip(text: "先看个示例") { m.loadSample() }
            }.padding(.vertical, 4)
            Text("平时截图只在本机识别，不保存。你让我帮忙，或开了自动推荐、自动学习时，相关的消息、聊天画面和档案才会发给\(m.engine.isLocal ? "你电脑上的 \(m.engine.name)" : " \(m.engine.name)")，长号码会先隐去。").font(.system(size: 11)).foregroundStyle(.secondary)
        }.fixedSize(horizontal: false, vertical: true).padding(.top, 4)
    }

    /// 补充聊天的引导和进度
    private var collector: some View {
        let c = m.collected, full = c.all >= Chat.limit
        return VStack(alignment: .leading, spacing: 9) {
            Text(full ? "够多了，可以分析了" : "在微信里慢慢往上翻").fontWeight(.semibold)
            if m.lostTrack {
                Label("翻快了，中间接不上。往回翻一点就好。", systemImage: "exclamationmark.triangle").foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            } else {
                Text(c.new == 0 ? "每翻一屏停一秒，我会自动接起来，不用截图。" : c.new < 30 ? "接上了，继续翻。最好翻到你们上次聊得不错、或者变冷淡的那段。" : "已经能看出不少了。想看更长的变化就继续翻。")
                    .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Text("已读 \(c.all) 条" + (c.new > 0 ? "，新补 \(c.new) 条" : "") + (c.since.map { " · 最早到 \($0)" } ?? "")).monospacedDigit().foregroundStyle(Color.brand)
            HStack(spacing: 8) {
                small("分析并归档", solid: true) { m.analyze() }.disabled(m.busy(.chat)).help("把这些聊天发给 \(m.engine.name) 分析，并归档到 TA 名下")
                Chip(text: "只用来推荐", quiet: true) { m.endCollect(); m.helpReply() }
                Chip(text: "取消", quiet: true) { m.endCollect() }
            }
        }.font(.system(size: 12)).modifier(Notice())
    }

    private func ask(_ title: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text("TA 是你的：").foregroundStyle(.secondary)
                Spacer(minLength: 0)
                Button("不用记") { m.introduce(title, as: nil) }.buttonStyle(.plain).foregroundStyle(.secondary).help("这个聊天不归档，也不再问")
            }.font(.system(size: 12))
            FlowLayout(spacing: 6) { ForEach(["朋友", "同事", "领导", "客户", "家人", "对象"], id: \.self) { r in Chip(text: r) { m.introduce(title, as: r) } } }
        }
    }

    private struct Notice: ViewModifier {
        func body(content: Content) -> some View {
            content.padding(11).frame(maxWidth: .infinity, alignment: .leading).background(Color.brand.opacity(0.09), in: RoundedRectangle(cornerRadius: 11))
        }
    }

    // MARK: 对话页

    private var talk: some View {
        let turns = m.talk
        return ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if turns.isEmpty && !m.busy(.chat) { welcome }
                    if turns.count > shown {
                        Button("显示更早的对话") { shown += 40 }.buttonStyle(.plain).foregroundStyle(Color.brand).font(.system(size: 12)).frame(maxWidth: .infinity)
                    }
                    ForEach(turns.suffix(shown)) { t in TurnView(m: m, t: t) }
                    if !m.busy(.chat), let l = turns.last, !l.mine, let next = l.next, !next.isEmpty {
                        FlowLayout(spacing: 6) { ForEach(next, id: \.self) { x in Chip(text: x) { m.say(x) } } }
                    }
                    if let t = m.live[.chat] {
                        if !t.text.isEmpty { TurnView(m: m, t: t) }
                        if t.text.isEmpty || m.progress != nil { HStack(spacing: 7) { ProgressView().controlSize(.small); Text(m.progress ?? "正在想…") }.font(.system(size: 12)).foregroundStyle(.secondary) }
                    }
                    Color.clear.frame(height: 1).id("end")
                }
                .padding(14).frame(maxWidth: 640, alignment: .leading).frame(maxWidth: .infinity)
            }
            .onAppear { proxy.scrollTo("end", anchor: .bottom) }
            .onChange(of: "\(turns.last?.id ?? "")\(m.live[.chat]?.text.count ?? -1)") { proxy.scrollTo("end", anchor: .bottom) }
        }.frame(maxHeight: .infinity)
    }

    private var welcome: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(m.chat == nil ? "可以先介绍身边的人，或把整理好的资料整段粘贴进来，我会分人记住。" : "说想怎么回，我改好就翻回去给你看。也可以介绍身边的人、问我问题，或整段粘贴资料。").foregroundStyle(.secondary)
            FlowLayout(spacing: 6) { ForEach(m.chat == nil ? ["你记得哪些人？", "最近有什么要跟进的？"] : ["这个聊天你怎么看？", "你记得哪些人？"], id: \.self) { x in Chip(text: x) { m.say(x) } } }
        }.fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder private var errorBox: some View {
        if let e = m.error {
            HStack(alignment: .top, spacing: 8) {
                Label(e, systemImage: "exclamationmark.triangle").fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                Button { m.error = nil } label: { Image(systemName: "xmark").frame(width: 18, height: 18).contentShape(Rectangle()) }.buttonStyle(.plain).accessibilityLabel("关闭提示")
            }
            .font(.system(size: 12)).foregroundStyle(.red).padding(10).background(.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
        }
    }

    // MARK: 底部输入框：只用来跟助手说话

    private var composer: some View {
        let busy = m.busy(.chat), some = !m.input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, live = busy || some
        let box = RoundedRectangle(cornerRadius: 18, style: .circular) // 默认的连续圆角在这个高度下，底色会比边框宽出一点
        return HStack(alignment: .bottom, spacing: 8) {
            TextField("", text: $m.input, prompt: Text(m.chat == nil ? "介绍身边的人，或粘贴资料" : "告诉我想怎么回，或随便聊聊").foregroundColor(.secondary), axis: .vertical)
                .textFieldStyle(.plain).font(.system(size: 13)).lineLimit(1...6).focused($typing).onSubmit { if some { m.submit() } }.padding(.vertical, 6).accessibilityLabel("跟助手说")
            Button { busy ? m.stop(.chat) : m.submit() } label: {
                Image(systemName: busy ? "stop.fill" : "arrow.up").font(.system(size: busy ? 10 : 13, weight: .bold)).foregroundStyle(live ? .white : Color.secondary.opacity(0.7))
                    .frame(width: 27, height: 27).background(live ? Color.brandFill : .primary.opacity(0.07), in: Circle()).contentShape(Circle())
            }.buttonStyle(Press()).disabled(!live).help(busy ? "停止" : "发送（回车）").accessibilityLabel(busy ? "停止" : "发送")
        }
        .padding(.leading, 13).padding(.trailing, 5).padding(.vertical, 5)
        .background(Color.canvas, in: box)
        .overlay(box.strokeBorder(typing && window == .key ? Color.brand.opacity(0.6) : Color.line)) // 键盘在微信那边时不亮，免得以为在这里打字
        .contentShape(Rectangle()).onTapGesture { typing = true }
        .frame(maxWidth: 640).padding(.horizontal, 12).padding(.vertical, 10)
    }
}

extension View {
    /// 弹出的面板按 Esc 就关
    func closes(_ act: @escaping () -> Void) -> some View { background(Button("关闭", action: act).keyboardShortcut(.cancelAction).opacity(0).accessibilityHidden(true)) }
}

/// 按下去有反馈
struct Press: ButtonStyle {
    @Environment(\.isEnabled) private var on
    func makeBody(configuration c: Configuration) -> some View { c.label.opacity(!on ? 0.45 : c.isPressed ? 0.7 : 1) }
}

/// 推荐下面的一句理由。太长先收起
struct Fold: View {
    let text: String
    @State private var open = false
    var body: some View {
        let long = text.count > 56 || text.contains("\n")
        VStack(alignment: .leading, spacing: 3) {
            Text(text).lineLimit(open ? nil : 2).lineSpacing(2).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            if long { Button(open ? "收起" : "全文") { open.toggle() }.buttonStyle(.plain).foregroundStyle(Color.brand) }
        }.font(.system(size: 12)).foregroundStyle(.secondary).padding(.horizontal, 2)
    }
}

/// 对话里的一条。推荐回复本身在回复页，这里只留一句说明
struct TurnView: View {
    @ObservedObject var m: AppModel
    let t: Turn
    @State private var open = false
    private var long: Bool { t.text.count > 400 }
    private var background: Bool { t.changes.first == "来自微信聊天" } // 后台整理的，不是在跟用户说话

    var body: some View {
        if t.mine {
            HStack {
                Spacer(minLength: 44)
                VStack(alignment: .leading, spacing: 6) {
                    Text(long && !open ? t.text.prefix(140) + "…" : t.text[...]).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    if long { Button(open ? "收起" : "展开全文（\(t.text.count) 字）") { open.toggle() }.buttonStyle(.plain).font(.system(size: 12)).foregroundStyle(Color.brand) }
                }
                .padding(.horizontal, 12).padding(.vertical, 8).background(Color.brand.opacity(0.15), in: RoundedRectangle(cornerRadius: 13))
            }
        } else {
            VStack(alignment: .leading, spacing: 6) {
                if t.page == .chat {
                    if !t.text.isEmpty { Text(t.text).font(background ? .system(size: 12) : .body).foregroundStyle(background ? .secondary : .primary).textSelection(.enabled).lineSpacing(3).fixedSize(horizontal: false, vertical: true) }
                    if !t.replies.isEmpty { Label("\(t.chat.map { "给「\($0)」" } ?? "")的推荐已更新", systemImage: "checkmark").font(.system(size: 12)).foregroundStyle(.secondary) }
                }
                if !t.changes.isEmpty { archived }
            }
        }
    }

    private var archived: some View {
        let list = t.changes.filter { $0 != "来自微信聊天" }, many = list.count > 1
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Button { open.toggle() } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "bookmark")
                        Text(many ? "档案有 \(list.count) 处变化" : list.first ?? "已归档").multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                        if many { Image(systemName: open ? "chevron.up" : "chevron.down").font(.system(size: 8, weight: .bold)) }
                    }.contentShape(Rectangle())
                }.buttonStyle(.plain).foregroundStyle(.secondary).allowsHitTesting(many)
                if m.undoTurn == t.id { Button("撤销") { m.undo() }.buttonStyle(.plain).foregroundStyle(Color.brand).disabled(m.busy) }
            }
            if many, open { Text(list.joined(separator: "\n")).foregroundStyle(.secondary).lineSpacing(2).fixedSize(horizontal: false, vertical: true).padding(.leading, 16) }
        }.font(.system(size: 12))
    }
}

struct ReplyCard: View {
    let number: Int, reply: Reply, tap: Tap, note: String?, action: () -> Void
    @State private var hover = false
    @Environment(\.controlActiveState) private var window
    var body: some View {
        let done = note != nil, keys = window == .key && number < 10 // 键盘在这个窗口里，⌘1 才有用
        Button(action: action) {
            HStack(alignment: .top, spacing: 10) {
                Group { if done { Image(systemName: "checkmark").font(.system(size: 10, weight: .bold)) } else { Text("\(number)").font(.system(size: 11, weight: .semibold)) } }
                    .foregroundStyle(done ? Color.white : .brand).frame(width: 20, height: 20).background(done ? Color.brandFill : .brand.opacity(0.13), in: Circle())
                VStack(alignment: .leading, spacing: 3) {
                    Text(reply.text).font(.system(size: 14)).lineSpacing(2).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                    Text(note ?? (hover ? (tap == .fill ? "点一下填进微信" : "点一下复制") : reply.style)).font(.system(size: 11)).foregroundStyle(done || hover ? Color.brand : .secondary)
                }
                Spacer(minLength: 0)
                Group { if keys { Text("⌘\(number)") } else { Image(systemName: tap == .fill ? "character.cursor.ibeam" : "doc.on.doc") } }
                    .font(.system(size: 12)).foregroundStyle(hover ? Color.brand : .secondary.opacity(0.7)).padding(.top, 3).opacity(done ? 0 : 1)
            }
            .padding(.horizontal, 11).padding(.vertical, 9).background(Color.card, in: RoundedRectangle(cornerRadius: 11))
            .overlay(RoundedRectangle(cornerRadius: 11).stroke(done || hover ? Color.brand.opacity(0.55) : Color.line))
            .contentShape(Rectangle())
        }
        .buttonStyle(Press()).onHover { hover = $0 }.accessibilityLabel("用第 \(number) 条：\(reply.text)")
        .keyboardShortcut(number < 10 ? KeyboardShortcut(KeyEquivalent(Character("\(number)")), modifiers: .command) : nil)
    }
}

struct Chip: View {
    let text: String; var quiet = false; let action: () -> Void
    @State private var hover = false
    var body: some View {
        Button(action: action) {
            Text(text).font(.system(size: 12)).foregroundStyle(quiet ? Color.secondary : .brand).padding(.horizontal, 9).padding(.vertical, 4)
                .background((quiet ? Color.primary : .brand).opacity((quiet ? 0.055 : 0.12) + (hover ? 0.06 : 0)), in: Capsule()).contentShape(Capsule())
        }.buttonStyle(Press()).onHover { hover = $0 }
    }
}

/// 放不下就换行的横向排列
struct FlowLayout: Layout {
    var spacing: CGFloat
    private func place(_ width: CGFloat, _ subviews: Subviews) -> (CGSize, [CGPoint]) {
        var x: CGFloat = 0, y: CGFloat = 0, row: CGFloat = 0, w: CGFloat = 0, pts: [CGPoint] = []
        for v in subviews {
            let s = v.sizeThatFits(.unspecified)
            if x > 0, x + s.width > width { x = 0; y += row + spacing; row = 0 }
            pts.append(CGPoint(x: x, y: y)); x += s.width + spacing; row = max(row, s.height); w = max(w, x - spacing)
        }
        return (CGSize(width: w, height: y + row), pts)
    }
    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize { place(proposal.width ?? .infinity, subviews).0 }
    func placeSubviews(in b: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (v, p) in zip(subviews, place(b.width, subviews).1) { v.place(at: CGPoint(x: b.minX + p.x, y: b.minY + p.y), proposal: .unspecified) }
    }
}

struct SettingsView: View {
    @ObservedObject var m: AppModel
    @State private var allowed = true
    let open: (ContentView.Sheet?) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("设置").font(.headline)
            group("模型和内容") {
                link(m.engine.name, m.setupHint ?? (m.engine.kind == .command ? "命令行 agent" : m.engine.model), "cpu", warn: m.setupHint != nil) { open(.engine) }
                link("语气", "朋友、同事、客户……各用什么口吻", "face.smiling") { open(.presets) }
                link("人物档案", "看看我记住了什么，也可以导出", "person.text.rectangle") { open(.memory) }
            }
            group("使用习惯") {
                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("点一条推荐后")
                        Text("都不会替你发送").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    Picker("点一条推荐后", selection: $m.tap) { ForEach(Tap.allCases, id: \.self) { Text($0.name).tag($0) } }.labelsHidden().fixedSize()
                }
                if m.tap == .fill, !allowed {
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text("还差“辅助功能”权限，允许前先按 ⌘V 粘贴。").foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 0)
                        Button("去允许") { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!) }
                    }.font(.caption)
                }
                row("跟着微信", "切到微信时一起露出来，挡住聊天就挪到旁边", $m.follow)
                row("始终置顶", "其他软件也挡不住它", $m.pinned)
                row("在所有桌面显示", "切换桌面或微信全屏时也能看到", $m.allSpaces)
            }
            group("识别和记忆") {
                row("附上聊天画面", "纠正识别错字、看懂图片；关掉会不太准", $m.usePicture)
                row("从微信聊天中学习", "聊天里有用的信息自动归档到各人名下", $m.learning)
            }
            HStack(alignment: .bottom) {
                Text(Usage.summary).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button("完成") { open(nil) }.keyboardShortcut(.defaultAction)
            }
        }.padding(16).frame(width: 350).tint(.brand).closes { open(nil) }
        .task { while !Task.isCancelled { allowed = m.canFill(); try? await Task.sleep(for: .seconds(1)) } } // 去系统设置里允许后，回来自动更新
    }

    private func group(_ title: String, @ViewBuilder _ rows: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 12, content: rows).padding(12).frame(maxWidth: .infinity, alignment: .leading).background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 10))
        }
    }

    private func link(_ title: String, _ note: String, _ icon: String, warn: Bool = false, _ act: @escaping () -> Void) -> some View {
        Button(action: act) {
            HStack(spacing: 10) {
                Image(systemName: icon).font(.system(size: 14)).foregroundStyle(Color.brand).frame(width: 20)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                    Text(note).font(.caption).foregroundStyle(warn ? Color.orange : .secondary).fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold)).foregroundStyle(.tertiary)
            }.contentShape(Rectangle())
        }.buttonStyle(.plain)
    }

    private func row(_ title: String, _ note: String, _ on: Binding<Bool>) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(note).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            Toggle(title, isOn: on).labelsHidden().toggleStyle(.switch).controlSize(.small)
        }
    }
}

struct MemoryView: View {
    @ObservedObject var m: AppModel
    @State private var confirm = false
    @State private var sel = ""
    @State private var copied = false
    @Environment(\.dismiss) private var dismiss

    private var tabs: [(id: String, name: String)] {
        m.k.ordered.map { ($0.id, $0.name) } + (m.k.summary.isEmpty ? [] : [("#now", "近况")]) + (m.k.guide.isEmpty ? [] : [("#guide", "回复要求")])
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("档案").font(.headline)
            if tabs.isEmpty { Text("还没有。跟我聊聊你身边的人，或者把整理好的资料粘贴给我。").foregroundStyle(.secondary) }
            ScrollView { FlowLayout(spacing: 6) { ForEach(tabs, id: \.id) { t in Chip(text: t.name, quiet: t.id != sel) { sel = t.id } } }.frame(maxWidth: .infinity, alignment: .leading) }
                .frame(maxHeight: 84).fixedSize(horizontal: false, vertical: true)
            ScrollView { content.textSelection(.enabled).lineSpacing(2).frame(maxWidth: .infinity, alignment: .leading) }.frame(height: 330).id(sel)
            Text("有不对的，直接在对话里告诉我就行。档案只存在这台电脑上，不保存微信原文。").font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Menu("更多") {
                    Button("导出为文件…") { export() }
                    Button("清空对话，保留档案") { m.clearTurns() }.disabled(m.busy || m.isSample)
                    Button("全部忘掉…", role: .destructive) { confirm = true }.disabled(m.busy || m.isSample)
                }.fixedSize()
                Button(copied ? "已复制" : "复制全部") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(m.k.markdown, forType: .string); copied = true }.disabled(tabs.isEmpty)
                Spacer()
                Button("好") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(16).frame(width: 340).tint(.brand).closes { dismiss() }
        .onAppear { sel = m.chat.flatMap { m.k.find($0.title)?.id } ?? tabs.first { $0.id != "me" }?.id ?? tabs.first?.id ?? "" }
        .confirmationDialog("忘掉所有人物、近况、回复要求和对话？无法恢复。", isPresented: $confirm) { Button("全部忘掉", role: .destructive) { m.forgetEverything() } }
    }

    @ViewBuilder private var content: some View {
        if let p = m.k.people.first(where: { $0.id == sel }) {
            VStack(alignment: .leading, spacing: 14) {
                ForEach(Knowledge.sections(p), id: \.title) { s in section(s.title, s.items, s.numbered) }
                if !p.updated.isEmpty { Text("更新于 \(p.updated)").font(.caption).foregroundStyle(.secondary) }
            }
        } else if sel == "#now" { Text(m.k.summary) } else if sel == "#guide" { section("你要求我这样回", m.k.guide, true) }
    }

    private func section(_ title: String, _ items: [String], _ numbered: Bool) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.caption.weight(.semibold)).foregroundStyle(Color.brand)
            ForEach(Array(items.enumerated()), id: \.offset) { i, x in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    if numbered { Text("\(i + 1)").font(.caption).monospacedDigit().foregroundStyle(.secondary).frame(minWidth: 16, alignment: .trailing) }
                    Text(x).fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private func export() {
        let p = NSSavePanel(); p.nameFieldStringValue = "人物关系档案 \(Librarian.day).md"
        guard p.runModal() == .OK, let u = p.url else { return }
        do { try Data(m.k.markdown.utf8).write(to: u) } catch { m.error = "导出失败：\(error.localizedDescription)" }
    }
}

/// 选模型、填 Key、试一下
struct EngineView: View {
    @ObservedObject var m: AppModel
    let open: (ContentView.Sheet?) -> Void
    @State private var e: Engine
    @State private var key: String
    @State private var names: [String] = []
    @State private var note: (text: String, ok: Bool)?
    @State private var working = false
    @State private var more = false

    init(m: AppModel, open: @escaping (ContentView.Sheet?) -> Void) {
        self.m = m; self.open = open
        _e = State(initialValue: m.engine); _key = State(initialValue: Secrets.get(m.engine.id) ?? "")
    }

    private func items(_ f: (Engine) -> Bool) -> some View {
        ForEach(Engine.templates.filter(f)) { t in Button(t.name) { e = Engine.saved(t.id); key = Secrets.get(t.id) ?? ""; names = []; note = nil } }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("模型").font(.headline)
            Menu(e.name) {
                Section("本机") { items { $0.kind == .claude || $0.kind == .command || $0.isLocal } }
                Section("在线接口（填自己的 API Key）") { items { ($0.kind == .openai || $0.kind == .anthropic) && !$0.isLocal } }
            }
            switch e.kind {
            case .claude:
                Picker("型号", selection: $e.model) { ForEach(Generator.models, id: \.id) { Text($0.name).tag($0.id) } }.fixedSize()
                tip("用你电脑上已登录的 Claude Code，能看聊天画面，出第一条最快。")
            case .command:
                field("命令") { TextField("例如 my-agent --print", text: $e.command, axis: .vertical).lineLimit(1...4) }
                tip("提示词从标准输入传入，回答从标准输出读取。不能看图，每次要等它启动，会慢一些。")
                Label("聊天内容来自别人，可能藏着指令。只用关掉了工具或只读的 agent。", systemImage: "exclamationmark.shield").font(.caption).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            case .openai, .anthropic:
                if e.id == "custom" || e.id == "qwen" || more { field("接口地址") { TextField("https://…/v1", text: $e.url) } }
                if e.needsKey || e.id == "custom" { field("API Key") { SecureField("只存在系统钥匙串里", text: $key) } }
                field("模型") {
                    HStack {
                        TextField("模型名", text: $e.model)
                        Menu("名单") { if names.isEmpty { Text("先点“获取名单”") }; ForEach(names, id: \.self) { n in Button(n) { e.model = n } } }.fixedSize().disabled(names.isEmpty)
                        Button("获取名单") { load() }.disabled(working)
                    }
                }
                Toggle("能看图（附上聊天画面，识别更准）", isOn: $e.vision).font(.callout)
                Button(more ? "收起高级选项" : "高级选项") { more.toggle() }.buttonStyle(.plain).font(.caption).foregroundStyle(Color.brand)
                if more { field("附加参数（JSON）") { TextField("{}", text: $e.extra, axis: .vertical).lineLimit(1...4) } }
                tip(e.isLocal ? "聊天只发到你电脑上的服务，不出本机。" : "聊天和档案会直接发给这家服务商，按它的价格从你的账户扣费。")
            }
            if let note { Label(note.text, systemImage: note.ok ? "checkmark.circle" : "exclamationmark.triangle").font(.callout).foregroundStyle(note.ok ? Color.brand : .red).fixedSize(horizontal: false, vertical: true) }
            HStack {
                if let u = URL(string: e.help), !e.help.isEmpty { Button(e.needsKey ? "去拿 Key" : "怎么装") { NSWorkspace.shared.open(u) } }
                Button(working ? "正在试…" : "试一下") { test() }.disabled(working)
                Spacer()
                Button("取消") { open(nil) }.keyboardShortcut(.cancelAction)
                Button("使用") { store(); m.use(e); open(nil) }.keyboardShortcut(.defaultAction).disabled(working)
            }
        }
        .textFieldStyle(.roundedBorder).padding(16).frame(width: 360).tint(.brand)
    }

    private func tip(_ s: String) -> some View { Text(s).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true) }
    private func field(_ t: String, @ViewBuilder _ v: () -> some View) -> some View { VStack(alignment: .leading, spacing: 4) { Text(t).font(.caption).foregroundStyle(.secondary); v() } }

    private func store() {
        e.url = e.url.trimmingCharacters(in: .whitespaces); e.model = e.model.trimmingCharacters(in: .whitespaces)
        let k = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if k != Secrets.get(e.id) ?? "", !Secrets.set(k, e.id) { note = ("Key 没能存进钥匙串。", false) }
        e.save(use: false)
    }
    private func work(_ f: @escaping (Engine) async throws -> String) {
        store(); working = true; note = nil; let now = e
        Task {
            do { let s = try await f(now); if e.id == now.id { note = (s, true) } } catch { if e.id == now.id { note = (error.localizedDescription, false) } }
            working = false
        }
    }
    private func test() { work { e in if let x = await Task.detached(operation: { Shell.forget(); return e.missing }).value { throw AppError.msg(x) }; return try await Backend.test(e) } }
    private func load() { work { e in let n = try await Remote.models(e); names = n; return n.isEmpty ? "名单是空的，请手动填模型名。" : "找到 \(n.count) 个模型，点“名单”选一个。" } }
}

struct PresetEditor: View {
    @State var items: [Preset]
    let save: ([Preset]) -> Void
    @State private var sel: String?
    @Environment(\.dismiss) private var dismiss

    init(items: [Preset], save: @escaping ([Preset]) -> Void) {
        _items = State(initialValue: items); _sel = State(initialValue: items.first?.id); self.save = save
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("语气").font(.headline)
            FlowLayout(spacing: 6) {
                ForEach(items) { p in Chip(text: "\(p.icon) \(p.name)", quiet: p.id != sel) { sel = p.id } }
                Chip(text: "＋ 新增", quiet: true) {
                    let p = Preset(id: UUID().uuidString, icon: "✨", name: "新语气", prompt: "对方是……。语气……。三条分别偏：……")
                    items.append(p); sel = p.id
                }
            }
            if let i = items.firstIndex(where: { $0.id == sel }) {
                HStack(spacing: 8) {
                    TextField("图标", text: $items[i].icon).multilineTextAlignment(.center).frame(width: 44)
                    TextField("名称", text: $items[i].name)
                    Button("删除", role: .destructive) { items.removeAll { $0.id == sel }; sel = items.first?.id }.disabled(items.count < 2)
                }.textFieldStyle(.roundedBorder).padding(.top, 4)
                Text("告诉它对方是谁、用什么语气、三条怎么区分").font(.caption).foregroundStyle(.secondary)
                TextEditor(text: $items[i].prompt).font(.system(size: 13)).lineSpacing(3).scrollContentBackground(.hidden).padding(8).frame(height: 150)
                    .background(Color.card, in: RoundedRectangle(cornerRadius: 8)).overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.primary.opacity(0.14)))
            }
            HStack {
                Button("恢复默认") { items = Preset.defaults; sel = items.first?.id }
                Spacer()
                Button("取消") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("保存") { save(items); dismiss() }.keyboardShortcut(.defaultAction)
            }
        }.padding(16).frame(width: 350).tint(.brand)
    }
}
