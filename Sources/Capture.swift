import Cocoa
import ScreenCaptureKit
import Vision

enum AppError: LocalizedError {
    case msg(String)
    case noPermission
    var errorDescription: String? {
        switch self {
        case .msg(let s): return s
        case .noPermission: return "需要录屏权限才能看到微信窗口。"
        }
    }
}

/// 截图的像素访问（原点在左上角）
struct Pixels {
    let w: Int, h: Int
    private let data: Data, row: Int, bgra: Bool

    init?(_ image: CGImage) {
        w = image.width; h = image.height
        // 系统截图本来就是 BGRA，直接读原始数据，不再重画一遍
        let order = image.bitmapInfo.rawValue & CGBitmapInfo.byteOrderMask.rawValue
        if image.bitsPerPixel == 32, order == CGBitmapInfo.byteOrder32Little.rawValue, let d = image.dataProvider?.data as Data?,
           d.count >= image.bytesPerRow * (h - 1) + w * 4 {
            data = d; row = image.bytesPerRow; bgra = true
            return
        }
        var buf = Data(count: w * h * 4)
        let (cw, ch) = (w, h)
        let ok = buf.withUnsafeMutableBytes { b -> Bool in
            guard let ctx = CGContext(data: b.baseAddress, width: cw, height: ch, bitsPerComponent: 8, bytesPerRow: cw * 4,
                                      space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            ctx.draw(image, in: CGRect(x: 0, y: 0, width: cw, height: ch))
            return true
        }
        guard ok else { return nil }
        data = buf; row = w * 4; bgra = false
    }
    /// 某个区域的指纹，用来判断画面有没有变
    func fingerprint(x0: Int, y0: Int, y1: Int) -> Int {
        var f = Hasher()
        data.withUnsafeBytes { b in
            for y in y0..<max(y0, min(y1, h)) { f.combine(bytes: UnsafeRawBufferPointer(rebasing: b[(y * row + x0 * 4)..<(y * row + w * 4)])) }
        }
        return f.finalize()
    }
    func at(_ x: Int, _ y: Int) -> (r: Int, g: Int, b: Int) {
        let i = min(max(y, 0), h - 1) * row + min(max(x, 0), w - 1) * 4
        return data.withUnsafeBytes { (b: UnsafeRawBufferPointer) -> (r: Int, g: Int, b: Int) in
            let c0 = Int(b[i]), c1 = Int(b[i + 1]), c2 = Int(b[i + 2])
            return bgra ? (c2, c1, c0) : (c0, c1, c2)
        }
    }
}

struct Shot { let image: CGImage; let scale: CGFloat; let frame: CGRect }

/// 盯着微信窗口。列出系统窗口很慢，所以记住窗口对象，只在换窗口或改大小时重新查。
actor WeChatWatcher {
    static let bundleID = "com.tencent.xinWeChat"
    enum Look { case unchanged, notChat, chat(Chat, frame: CGRect) }

    private var windows: [CGWindowID: (win: SCWindow, frame: CGRect)] = [:]
    private var marks: [CGWindowID: (mark: Int, isChat: Bool)] = [:]
    private var current: CGWindowID?
    private(set) var spot: (id: CGWindowID, frame: CGRect)? // 当前聊天所在的窗口
    private var lastChat: (image: CGImage, area: CGRect, hide: [CGRect])? // 只在内存里，发给模型时才编码

    func reset() { marks = [:]; current = nil; lastChat = nil }

    func picture() -> Data? { lastChat.flatMap { Self.render($0.image, area: $0.area, hide: $0.hide) } }

    /// 聊天区的小图（不含左侧列表和输入框）。缩到一半，模型仍能一字不差地看清，token 只有几百；号码先涂掉。
    static func render(_ image: CGImage, area: CGRect, hide: [CGRect]) -> Data? {
        guard let c = image.cropping(to: area) else { return nil }
        let k = min(0.5, 1000 / CGFloat(max(c.width, c.height))), w = Int(CGFloat(c.width) * k), h = Int(CGFloat(c.height) * k)
        guard w > 0, h > 0, let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        ctx.interpolationQuality = .high
        ctx.draw(c, in: CGRect(x: 0, y: 0, width: w, height: h))
        ctx.setFillColor(gray: 0.5, alpha: 1)
        for r in hide {
            let b = r.offsetBy(dx: -area.minX, dy: -area.minY).insetBy(dx: -6, dy: -4)
            ctx.fill(CGRect(x: b.minX * k, y: CGFloat(h) - b.maxY * k, width: b.width * k, height: b.height * k))
        }
        return ctx.makeImage().flatMap { NSBitmapImageRep(cgImage: $0).representation(using: .jpeg, properties: [.compressionFactor: 0.75]) }
    }

    /// 候选窗口：看得见的按从前到后排；都看不见时，用别的桌面上最大的那个
    private func candidates() -> [(id: CGWindowID, frame: CGRect)] {
        guard let pid = NSRunningApplication.runningApplications(withBundleIdentifier: Self.bundleID).first?.processIdentifier else { return [] }
        func list(_ o: CGWindowListOption) -> [(id: CGWindowID, frame: CGRect)] {
            ((CGWindowListCopyWindowInfo(o, kCGNullWindowID) as? [[String: Any]]) ?? []).compactMap { w in
                guard w[kCGWindowOwnerPID as String] as? pid_t == pid, w[kCGWindowLayer as String] as? Int == 0,
                      let n = w[kCGWindowNumber as String] as? CGWindowID, let b = w[kCGWindowBounds as String] as? NSDictionary,
                      let f = CGRect(dictionaryRepresentation: b), f.width > 380, f.height > 300 else { return nil }
                return (n, f)
            }
        }
        let front = list([.optionOnScreenOnly, .excludeDesktopElements])
        if !front.isEmpty { return Array(front.prefix(3)) }
        return Array(list(.optionAll).sorted { $0.frame.width * $0.frame.height > $1.frame.width * $1.frame.height }.prefix(1))
    }

    /// 微信最前面那个窗口的位置（左上角为原点），看不见时返回 nil
    static func frontFrame() -> CGRect? {
        guard let pid = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first?.processIdentifier,
              let all = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return nil }
        return all.lazy.filter { $0[kCGWindowOwnerPID as String] as? pid_t == pid && $0[kCGWindowLayer as String] as? Int == 0 }
            .compactMap { ($0[kCGWindowBounds as String] as? NSDictionary).flatMap { CGRect(dictionaryRepresentation: $0) } }.first { $0.width > 380 && $0.height > 300 }
    }
    static var inFront: Bool { NSWorkspace.shared.frontmostApplication?.bundleIdentifier == bundleID }
    static func activate() { NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first?.activate() }
    /// 打开微信；已经开着但窗口关了的，也会重新露出来。没装返回 false
    static func open() -> Bool {
        guard let u = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return false }
        NSWorkspace.shared.openApplication(at: u, configuration: .init()); return true
    }

    private func shot(_ id: CGWindowID, _ frame: CGRect) async throws -> Shot? {
        if windows[id]?.frame != frame {
            let c = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
            guard let w = c.windows.first(where: { $0.windowID == id }) else { return nil }
            windows[id] = (w, frame)
        }
        guard let win = windows[id]?.win else { return nil }
        let cfg = SCStreamConfiguration(), scale: CGFloat = 2
        cfg.width = Int(frame.width * scale); cfg.height = Int(frame.height * scale)
        cfg.showsCursor = false; cfg.ignoreShadowsSingleWindow = true
        cfg.colorSpaceName = CGColorSpace.sRGB
        do {
            return Shot(image: try await SCScreenshotManager.captureImage(contentFilter: SCContentFilter(desktopIndependentWindow: win), configuration: cfg),
                        scale: scale, frame: frame)
        } catch { windows[id] = nil; throw error } // 窗口可能已关闭，下次重新查
    }

    func look() async throws -> Look {
        guard CGPreflightScreenCaptureAccess() else { throw AppError.noPermission }
        let all = candidates()
        guard !all.isEmpty else { current = nil; return .notChat }
        for c in all { // 最前面的可能是图片、朋友圈等窗口，不是聊天就看下一个
            guard let s = try await shot(c.id, c.frame), let p = Pixels(s.image) else { continue }
            let L = ChatParser.layout(p, scale: s.scale)
            let mark = p.fingerprint(x0: L.left, y0: 0, y1: L.bottom)
            if let m = marks[c.id], m.mark == mark {
                if !m.isChat { continue }
                if current == c.id { spot = (c.id, c.frame); return .unchanged }
            }
            let chat = try autoreleasepool { try ChatParser.parse(s.image, scale: s.scale, pixels: p) }
            let ok = chat.map { !$0.title.isEmpty && !$0.messages.isEmpty } ?? false
            marks[c.id] = (mark, ok)
            if ok, let chat {
                lastChat = (s.image, CGRect(x: L.left, y: L.top, width: p.w - L.left, height: L.bottom - L.top), chat.hide)
                current = c.id; spot = (c.id, c.frame); return .chat(chat, frame: c.frame)
            }
        }
        current = nil
        return .notChat
    }
}

/// 窗口摆在哪：像微信的侧栏一样贴着它。坐标都以左下角为原点
enum Dock {
    static let gap: CGFloat = 8
    /// 挡住了聊天内容。只盖着左边的聊天列表不算，那多半是故意这么摆的
    static func covers(_ p: CGRect, _ w: CGRect) -> Bool {
        let list = min(280, w.width * 0.35), o = p.intersection(CGRect(x: w.minX + list, y: w.minY, width: w.width - list, height: w.height))
        return !o.isNull && o.width * o.height >= p.width * p.height * 0.15
    }
    /// 贴到微信旁边，顶端对齐。先右后左，都放不下返回 nil
    static func beside(_ w: CGRect, size: CGSize, in s: CGRect) -> CGRect? {
        let h = min(size.height, s.height), y = min(max(w.maxY - h, s.minY), s.maxY - h)
        let right = w.maxX + gap, left = w.minX - gap - size.width
        guard let x = right + size.width <= s.maxX ? right : left >= s.minX ? left : nil else { return nil }
        return CGRect(x: x, y: y, width: size.width, height: h)
    }
    /// 微信挪了位置或改了大小：本来贴着的一起动，没贴着的不动
    static func follow(_ p: CGRect, from a: CGRect, to b: CGRect, in s: CGRect) -> CGRect? {
        let right = p.minX - a.maxX, left = a.minX - p.maxX
        guard a != b, p.maxY > a.minY, p.minY < a.maxY, (-4...24).contains(right) || (-4...24).contains(left) else { return nil }
        let h = min(abs(p.height - a.height) <= 2 ? max(b.height, 440) : p.height, s.height) // 本来和微信一样高的，继续一样高
        let x = (-4...24).contains(right) ? b.maxX + right : b.minX - left - p.width, y = min(max(b.maxY - (a.maxY - p.maxY) - h, s.minY), s.maxY - h)
        return x >= s.minX && x + p.width <= s.maxX ? CGRect(x: x, y: y, width: p.width, height: h) : nil
    }
}

/// 把剪贴板里的文字粘进微信输入框，相当于替用户按一次 ⌘V。不按回车。需要“辅助功能”权限
enum Filler {
    static var allowed: Bool { AXIsProcessTrusted() }
    static func ask() { _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary) }
    /// 微信不在最前面时什么也不做，免得粘到别的软件里
    static func paste() -> Bool {
        guard allowed, WeChatWatcher.inFront else { return false }
        let src = CGEventSource(stateID: .combinedSessionState)
        for down in [true, false] {
            guard let e = CGEvent(keyboardEventSource: src, virtualKey: 9, keyDown: down) else { return false } // 9 = V
            e.flags = .maskCommand; e.post(tap: .cgSessionEventTap)
        }
        return true
    }
}

/// 系统识别对“餐”字特别弱，常认成生僻字或“督”。这里只修不会误伤的情况，其余交给模型对照画面改。
func repair(_ s: String) -> String {
    s.replacingOccurrences(of: #"[䬸飺]|(?<=[早午晚快聚套用])督|督(?=[厅馆饮具])"#, with: "餐", options: .regularExpression)
}

struct OCRLine { let text: String; let rect: CGRect } // 像素坐标，左上原点

private let ocrGate = NSLock() // 第一次加载很慢，别让两处同时各加载一遍
/// 新装或系统升级后，第一次识别要等系统编译模型，约半分钟；之后不到 0.3 秒。打开软件时就先做掉
func warmUpOCR() {
    guard let c = CGContext(data: nil, width: 200, height: 60, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0) else { return }
    c.setFillColor(gray: 1, alpha: 1); c.fill(CGRect(x: 0, y: 0, width: 200, height: 60))
    c.textPosition = CGPoint(x: 20, y: 20)
    CTLineDraw(CTLineCreateWithAttributedString(NSAttributedString(string: "准备好了", attributes: [.font: NSFont.systemFont(ofSize: 26)])), c)
    if let i = c.makeImage() { _ = try? ocr(i) }
}

func ocr(_ image: CGImage) throws -> [OCRLine] {
    ocrGate.lock(); defer { ocrGate.unlock() }
    let req = VNRecognizeTextRequest()
    req.recognitionLevel = .accurate
    req.recognitionLanguages = ["zh-Hans", "en-US"]
    req.usesLanguageCorrection = true
    try VNImageRequestHandler(cgImage: image).perform([req])
    let W = CGFloat(image.width), H = CGFloat(image.height)
    return (req.results ?? []).compactMap { o in
        guard let t = o.topCandidates(1).first?.string else { return nil }
        let b = o.boundingBox
        return OCRLine(text: repair(t), rect: CGRect(x: b.minX * W, y: (1 - b.maxY) * H, width: b.width * W, height: b.height * H))
    }
}
