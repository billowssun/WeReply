import Cocoa

struct Message: Equatable {
    enum Who { case me, them }
    var who: Who
    var name: String?
    var text: String
    var time: String? = nil // 这条上方显示的时间，已换算成具体日期
    static func == (a: Message, b: Message) -> Bool { a.who == b.who && a.name == b.name && a.text == b.text }
    /// 给人看的写法
    var shown: String { isMedia ? text.replacingOccurrences(of: ChatParser.placeholder, with: "[图片]").replacingOccurrences(of: "（图中文字：", with: " ").replacingOccurrences(of: "）", with: "") : text }
    var isMedia: Bool { text.hasPrefix(ChatParser.placeholder) }
}

extension Message {
    /// 两次识别到的是不是同一句。3：一字不差；2：屏幕边上只露出一半；1：差一两个字；0：不是。
    /// 同一句话在屏幕上换个位置，约一成会认得不一样，常见的是漏掉一个“的”
    static func near(_ x: [Character], _ y: [Character]) -> Int {
        if x == y { return 3 }
        let n = min(x.count, y.count)
        guard n >= 4 else { return 0 }
        let a = String(x), b = String(y)
        if a.contains(b) || b.contains(a) { return 2 }
        let slack = max(2, n / 5)
        guard n >= 5, abs(x.count - y.count) <= slack, x.filter(\.isNumber) == y.filter(\.isNumber) else { return 0 } // 数字不同就是两句话
        let head = zip(x, y).prefix { $0 == $1 }.count, tail = zip(x.reversed(), y.reversed()).prefix { $0 == $1 }.count
        guard (head + tail) * 5 >= n * 2 else { return 0 } // 明显不像的不用细比
        return y.difference(from: x).count <= slack ? 1 : 0
    }
}

struct Chat: Equatable {
    var title: String
    var isGroup: Bool
    var messages: [Message]
    var hide: [CGRect] = [] // 含手机号等号码的行，发图前涂掉
}

extension Chat {
    /// 把新看到的一屏接到之前看到的内容上。往上翻记录时，效果等于连续截了好几张图。
    /// 返回拼好的对话，以及这次是否补上了更早的消息；两屏接不上时返回 nil。
    static func stitch(_ old: [Message], _ new: [Message]) -> (all: [Message], grewUp: Bool)? {
        let ok = old.map { Array(Knowledge.key($0.text)) }, nk = new.map { Array(Knowledge.key($0.text)) } // 先算好，几百条时才不卡
        var best: (shift: Int, score: Int)?
        for shift in -(new.count - 1)..<max(old.count, 1) { // new[i] 对应 old[i + shift]
            let r = max(0, -shift)..<max(max(0, -shift), min(new.count, old.count - shift))
            guard !r.isEmpty else { continue }
            let marks = r.map { new[$0].who == old[$0 + shift].who ? Message.near(nk[$0], ok[$0 + shift]) : 0 }, hits = marks.filter { $0 > 0 }.count
            guard hits * 10 >= r.count * 7, hits >= 3 || marks.contains(where: { $0 > 1 }) else { continue } // 只有一两句“差不多”的，不敢认
            let score = marks.reduce(0) { $0 + ($1 == 0 ? -2 : $1) }
            let solid = r.count >= 2 || nk[r.lowerBound].count >= 5 || (shift == 0 && r.count == old.count) // 只靠一句“好的”对上不算，除非之前总共就这一句
            if solid, score > (best?.score ?? 0) { best = (shift, score) }
        }
        guard let s = best?.shift else { return nil }
        var all = old
        for i in new.indices where all.indices.contains(i + s) {
            let time = all[i + s].time ?? new[i].time
            if new[i].text.count > all[i + s].text.count { all[i + s] = new[i] }
            all[i + s].time = time
        }
        if new.count + s > old.count { all += new[max(0, old.count - s)...] }
        if s < 0 { all = Array(new[..<(-s)]) + all }
        return (Array(all.suffix(limit)), s < 0)
    }

    static let limit = 400 // 一个聊天最多拼这么多条

    /// 应酬话：不值得自动生成，也不值得记
    static func isTrivial(_ text: String) -> Bool {
        if text.hasPrefix(ChatParser.placeholder) { return false }
        return text.range(of: #"^(哈+|嘿+|呵+|6+|嗯+|哦+|噢+|好+|好的+|好滴|好嘞|行|行吧|可以|ok|okk|收到|谢谢|多谢|晚安|早|早安|拜拜|没事|不客气)[\s!！。~～.]*$"#,
                          options: [.regularExpression, .caseInsensitive]) != nil
    }
}

/// 把微信截图还原成对话。判断依据：绿色气泡 = 我；其他颜色气泡 = 对方；没有气泡 = 时间/系统提示/群昵称。
enum ChatParser {
    typealias RGB = (r: Int, g: Int, b: Int)
    static let placeholder = "[图片/表情/语音]"

    struct Layout { let bg: RGB; let left: Int; let top: Int; let bottom: Int; let isChat: Bool }

    static func differs(_ a: RGB, _ b: RGB) -> Bool { max(abs(a.r - b.r), abs(a.g - b.g), abs(a.b - b.b)) > 5 }
    static func isGreen(_ c: RGB) -> Bool { c.g > c.r + 30 && c.g > c.b + 20 }

    static func layout(_ p: Pixels, scale: CGFloat) -> Layout {
        let u = { (v: CGFloat) in Int(v * scale) } // 点 → 像素
        // 背景色：右侧区域出现最多的颜色
        var count: [Int: Int] = [:]
        for y in stride(from: u(10), to: p.h - u(10), by: 9) {
            for x in stride(from: p.w * 6 / 10, to: p.w - u(8), by: 9) {
                let c = p.at(x, y); count[c.r << 16 | c.g << 8 | c.b, default: 0] += 1
            }
        }
        let k = count.max { $0.value < $1.value }?.key ?? 0xFAFAFA
        let bg: RGB = (k >> 16, k >> 8 & 255, k & 255)

        // 聊天区左边界：从右往左，第一列“几乎整列都不是背景色”的位置
        let ys = Array(stride(from: u(60), to: p.h - u(20), by: 7))
        var left = 0
        for x in stride(from: p.w - u(40), to: 0, by: -1) {
            if ys.filter({ differs(p.at(x, $0), bg) }).count * 100 >= ys.count * 95 { left = x + 1; break }
        }
        // 横向分界线：标题栏下沿、输入框上沿
        let xs = Array(stride(from: left + u(24), to: p.w - u(24), by: 7))
        func isLine(_ y: Int) -> Bool { xs.filter { differs(p.at($0, y), bg) }.count * 100 >= xs.count * 90 }
        let top = (u(35)..<u(90)).first(where: isLine) ?? u(52)
        let bottom = (p.h * 4 / 10..<p.h - u(20)).first(where: isLine)
        return Layout(bg: bg, left: left, top: top, bottom: bottom ?? p.h - u(20), isChat: bottom != nil)
    }

    /// 微信的时间行换算成具体日期：“21:30”“昨天 21:30”“星期二 10:00”“12月20日 18:33”。不是时间行返回 nil
    static func time(_ raw: String, now: Date = Date()) -> String? {
        let s = raw.replacingOccurrences(of: "：", with: ":").trimmingCharacters(in: .whitespaces)
        guard s.count <= 22, let r = s.range(of: #"(凌晨|早上|上午|中午|下午|晚上)?\s*\d{1,2}:\d{2}$"#, options: .regularExpression) else { return nil }
        let day = s[..<r.lowerBound].trimmingCharacters(in: .whitespaces), clock = s[r].trimmingCharacters(in: .whitespaces)
        var back = 0
        if day.isEmpty || day == "今天" { back = 0 } else if day == "昨天" { back = 1 } else if day == "前天" { back = 2 }
        else if let d = day.range(of: #"^(星期|周)[一二三四五六日天]$"#, options: .regularExpression), d.lowerBound == day.startIndex, let c = day.last {
            let want = c == "天" ? 1 : ("日一二三四五六".firstIndex(of: c).map { "日一二三四五六".distance(from: "日一二三四五六".startIndex, to: $0) } ?? 0) + 1
            back = (Calendar.current.component(.weekday, from: now) - want + 7) % 7
            if back == 0 { back = 7 }
        } else { return day.range(of: #"\d+月\d+日|\d+[-/]\d+"#, options: .regularExpression) != nil ? "\(day) \(clock)" : nil }
        let c = Calendar.current.dateComponents([.month, .day], from: Calendar.current.date(byAdding: .day, value: -back, to: now)!)
        return "\(c.month!)月\(c.day!)日 \(clock)"
    }

    /// 不是聊天界面（没有输入框，如通讯录、朋友圈）时返回 nil
    static func parse(_ image: CGImage, scale: CGFloat, pixels: Pixels? = nil) throws -> Chat? {
        guard let p = pixels ?? Pixels(image) else { throw AppError.msg("截图读取失败") }
        let L = layout(p, scale: scale)
        guard L.isChat else { return nil }
        let u = { (v: CGFloat) in Int(v * scale) }
        // 只识别聊天区，左侧列表和输入框不读
        let area = CGRect(x: L.left, y: 0, width: p.w - L.left, height: L.bottom)
        guard let crop = image.cropping(to: area) else { throw AppError.msg("截图裁剪失败") }
        let lines = try ocr(crop).map { OCRLine(text: $0.text, rect: $0.rect.offsetBy(dx: area.minX, dy: 0)) }
            .sorted { $0.rect.minY < $1.rect.minY }

        let header = lines.filter { Int($0.rect.midY) < L.top && Int($0.rect.minX) < L.left + (p.w - L.left) * 7 / 10 }
            .sorted { $0.rect.minX < $1.rect.minX }
        var title = header.first?.text.trimmingCharacters(in: .whitespaces) ?? ""
        var isGroup = false
        if let r = title.range(of: #"\s*[(（]\d+[)）]\s*$"#, options: .regularExpression) {
            title.removeSubrange(r); isGroup = true
        }

        struct Item { var msg: Message; var top: Int; var bottom: Int }
        var items: [Item] = []
        var pendingName: String?
        var times: [(y: Int, text: String)] = []
        let avatar = u(57)
        for l in lines {
            let r = l.rect, y = Int(r.midY)
            guard y > L.top, Int(r.maxY) < L.bottom else { continue }
            if Int(r.maxX) < L.left + avatar || Int(r.minX) > p.w - avatar { continue } // 头像里的字
            let edge = p.at(Int(r.minX) - u(4), y)
            if !differs(edge, L.bg) {
                // 无气泡：靠左的是群昵称，居中的是时间/系统提示
                if abs(Int(r.midX) - (L.left + p.w) / 2) < u(40), let t = time(l.text) { times.append((y, t)) } else if Int(r.minX) < L.left + u(85), Int(r.midX) < (L.left + p.w) / 2 - u(20) { pendingName = l.text }
                continue
            }
            let who: Message.Who = isGreen(edge) || Int(r.minX) - L.left > p.w - Int(r.maxX) + u(30) ? .me : .them
            // 气泡只有绿色和灰白色；底色是别的颜色，说明是带字的图片或表情包
            if !isGreen(edge), max(edge.r, edge.g, edge.b) - min(edge.r, edge.g, edge.b) > 14 {
                if var last = items.last, last.msg.who == who, last.msg.isMedia, pendingName == nil, Int(r.minY) - last.bottom < u(80) {
                    last.msg.text = last.msg.text.dropLast() + " " + l.text + "）"
                    last.bottom = max(last.bottom, Int(r.maxY)); items[items.count - 1] = last
                } else {
                    items.append(Item(msg: Message(who: who, name: who == .them ? pendingName : nil, text: "\(placeholder)（图中文字：\(l.text)）"),
                                      top: Int(r.minY), bottom: Int(r.maxY)))
                }
                pendingName = nil
                continue
            }
            if var last = items.last, last.msg.who == who, !last.msg.isMedia, pendingName == nil {
                let x = Int(r.minX) - u(4)
                let gap = last.bottom < Int(r.minY) ? Array(last.bottom...Int(r.minY)) : []
                if gap.allSatisfy({ differs(p.at(x, $0), L.bg) }) { // 同一个气泡里的下一行
                    let sameRow = Int(r.minY) < last.bottom - u(6)
                    last.msg.text += (sameRow ? " " : "") + l.text
                    last.bottom = max(last.bottom, Int(r.maxY))
                    items[items.count - 1] = last
                    continue
                }
            }
            items.append(Item(msg: Message(who: who, name: who == .them ? pendingName : nil, text: l.text),
                              top: Int(r.minY), bottom: Int(r.maxY)))
            pendingName = nil
        }

        // 有头像却没有文字的，是图片/表情/语音，用占位符补上
        for who in [Message.Who.them, .me] {
            let x0 = who == .them ? L.left + u(22) : p.w - u(52)
            var tops: [Int] = [], start: Int?
            for y in L.top + u(3)..<L.bottom {
                let filled = stride(from: x0, to: x0 + u(28), by: 3).contains { differs(p.at($0, y), L.bg) }
                if filled { if start == nil { start = y } }
                else if let s = start { if (u(28)...u(42)).contains(y - s) { tops.append(s) }; start = nil }
            }
            for (i, t) in tops.enumerated() {
                let end = min(i + 1 < tops.count ? tops[i + 1] : L.bottom,
                              items.filter { $0.msg.who != who && $0.top > t }.map(\.top).min() ?? L.bottom)
                if !items.contains(where: { $0.msg.who == who && $0.bottom > t && $0.top < end }) {
                    items.append(Item(msg: Message(who: who, name: nil, text: placeholder), top: t, bottom: t + u(36)))
                }
            }
        }
        items.sort { $0.top < $1.top }
        for t in times { if let i = items.firstIndex(where: { $0.bottom > t.y }) { items[i].msg.time = t.text } }
        return Chat(title: title, isGroup: isGroup, messages: items.map(\.msg),
                    hide: lines.filter { Generator.redact($0.text) != $0.text }.map(\.rect))
    }
}
