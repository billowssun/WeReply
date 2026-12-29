import Cocoa
import Security

/// 用哪个模型。三类：本机的 Claude Code（有专门的快速通道）、HTTP 接口、其他能从标准输入读提示词的命令行 agent。
struct Engine: Codable, Identifiable, Equatable {
    enum Kind: String, Codable { case claude, openai, anthropic, command }
    var id: String
    var name: String
    var kind: Kind
    var url = ""
    var model = ""
    var vision = false     // 能不能看图；能看才附聊天画面
    var extra = ""         // 附加到请求里的 JSON，比如关掉思考
    var command = ""       // 命令行 agent：提示词走标准输入，回答走标准输出
    var help = ""          // 在哪里拿 Key、怎么装

    var isLocal: Bool { ["localhost", "127.0.0.1", "::1"].contains(URL(string: url)?.host ?? "") }
    var needsKey: Bool { (kind == .openai || kind == .anthropic) && !isLocal }

    static let templates: [Engine] = [
        .init(id: "claude", name: "Claude Code", kind: .claude, model: "claude-opus-5-6", vision: true, help: "https://code.claude.com/docs/en/setup"),
        .init(id: "codex", name: "Codex CLI", kind: .command, command: "codex exec --ephemeral --skip-git-repo-check --sandbox read-only -", help: "https://developers.openai.com/codex/cli"),
        .init(id: "gemini-cli", name: "Gemini CLI", kind: .command, command: "gemini --approval-mode plan --skip-trust -o text -p '请按上面的要求输出'", help: "https://github.com/google-gemini/gemini-cli"),
        .init(id: "command", name: "其他命令行 agent", kind: .command),
        .init(id: "ollama", name: "Ollama", kind: .openai, url: "http://localhost:11434/v1", help: "https://ollama.com/download"),
        .init(id: "lmstudio", name: "LM Studio", kind: .openai, url: "http://localhost:1234/v1", help: "https://lmstudio.ai"),
        .init(id: "deepseek", name: "DeepSeek", kind: .openai, url: "https://api.deepseek.com", model: "deepseek-flash", vision: true, extra: #"{"thinking":{"type":"disabled"}}"#, help: "https://platform.deepseek.com/api_keys"),
        .init(id: "qwen", name: "通义千问（百炼）", kind: .openai, url: "https://你的WorkspaceId.cn-beijing.maas.aliyuncs.com/compatible-mode/v1", help: "https://bailian.console.aliyun.com"),
        .init(id: "kimi", name: "Kimi", kind: .openai, url: "https://api.moonshot.cn/v1", vision: true, help: "https://platform.moonshot.cn/console/api-keys"),
        .init(id: "glm", name: "智谱 GLM", kind: .openai, url: "https://open.bigmodel.cn/api/paas/v4", extra: #"{"thinking":{"type":"disabled"}}"#, help: "https://open.bigmodel.cn/usercenter/apikeys"),
        .init(id: "openai", name: "OpenAI", kind: .openai, url: "https://api.openai.com/v1", vision: true, help: "https://platform.openai.com/api-keys"),
        .init(id: "anthropic", name: "Anthropic API", kind: .anthropic, url: "https://api.anthropic.com", model: "claude-opus-5-6", vision: true, extra: #"{"output_config":{"effort":"low"}}"#, help: "https://platform.claude.com/settings/keys"),
        .init(id: "gemini", name: "Gemini API", kind: .openai, url: "https://generativelanguage.googleapis.com/v1beta/openai", vision: true, extra: #"{"reasoning_effort":"low"}"#, help: "https://aistudio.google.com/apikey"),
        .init(id: "openrouter", name: "OpenRouter", kind: .openai, url: "https://openrouter.ai/api/v1", vision: true, help: "https://openrouter.ai/keys"),
        .init(id: "custom", name: "其他兼容 OpenAI 的接口", kind: .openai),
    ]

    // MARK: 保存。Key 只放钥匙串，其余放本机设置

    static var defaults = UserDefaults.standard
    static func saved(_ id: String) -> Engine {
        let t = templates.first { $0.id == id } ?? templates[0]
        guard let d = defaults.data(forKey: "engine.\(t.id)"), var e = try? JSONDecoder().decode(Engine.self, from: d) else { return t }
        e.name = t.name; e.kind = t.kind; e.help = t.help
        return e
    }
    static var current: Engine { saved(defaults.string(forKey: "engineID") ?? "claude") }
    func save(use: Bool) {
        Self.defaults.set(try? JSONEncoder().encode(self), forKey: "engine.\(id)")
        if use { Self.defaults.set(id, forKey: "engineID") }
    }

    /// 还缺什么；nil 表示可以用。会查找命令行，别在主线程调用
    var missing: String? {
        switch kind {
        case .claude: return Generator.cliPath() == nil ? "没找到 Claude Code。装好后在终端运行 claude 登录一次；也可以换成别的模型。" : nil
        case .command:
            guard let c = command.split(separator: " ").first else { return "还没填命令。" }
            return Shell.which(String(c)) == nil ? "没找到命令 \(c)。先装好并登录，再回来检查。" : nil
        case .openai, .anthropic:
            guard let u = URL(string: url), let h = u.host, u.scheme == "https" || (u.scheme == "http" && isLocal) else { return "接口地址不对。除了本机，必须是 https 开头。" }
            if h.contains("你的") || url.contains("你的") { return "把接口地址里的 WorkspaceId 换成你自己的。" }
            if needsKey, (Secrets.get(id) ?? "").isEmpty { return "还没填 API Key。" }
            return model.isEmpty ? "还没选模型。" : nil
        }
    }
}

/// API Key 存在系统钥匙串
enum Secrets {
    static var memory: [String: String]? // 测试时用，不碰真实钥匙串
    private static func query(_ id: String) -> [CFString: Any] { [kSecClass: kSecClassGenericPassword, kSecAttrService: "WeReply", kSecAttrAccount: id] }
    static func get(_ id: String) -> String? {
        if let memory { return memory[id] }
        var q = query(id), out: AnyObject?
        q[kSecReturnData] = true
        return SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess ? (out as? Data).map { String(decoding: $0, as: UTF8.self) } : nil
    }
    @discardableResult static func set(_ v: String, _ id: String) -> Bool {
        if memory != nil { memory![id] = v; return true }
        SecItemDelete(query(id) as CFDictionary)
        if v.isEmpty { return true }
        var q = query(id); q[kSecValueData] = Data(v.utf8)
        return SecItemAdd(q as CFDictionary, nil) == errSecSuccess
    }
}

/// 从用户的终端配置里取环境变量。双击打开的应用拿不到 PATH、代理和各家 agent 的 Key。
enum Shell {
    private static let lock = NSLock()
    private static var cached: [String: String]?
    static var environment: [String: String] {
        lock.lock(); defer { lock.unlock() }
        if let cached { return cached }
        var env = ProcessInfo.processInfo.environment
        let p = Process(), o = Pipe()
        p.executableURL = URL(fileURLWithPath: env["SHELL"] ?? "/bin/zsh")
        p.arguments = ["-lic", "printf 'WEREPLY-ENV\\0'; /usr/bin/env -0"]
        p.standardInput = FileHandle.nullDevice; p.standardOutput = o; p.standardError = FileHandle.nullDevice
        if (try? p.run()) != nil {
            DispatchQueue.global().asyncAfter(deadline: .now() + 6) { if p.isRunning { p.terminate() } }
            let all = o.fileHandleForReading.readDataToEndOfFile().split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
            if let i = all.firstIndex(where: { $0.hasSuffix("WEREPLY-ENV") }) {
                for kv in all[(i + 1)...] { if let e = kv.firstIndex(of: "=") { env[String(kv[..<e])] = String(kv[kv.index(after: e)...]) } }
            }
        }
        cached = env
        return env
    }
    static func forget() { lock.lock(); cached = nil; lock.unlock() }
    static func which(_ c: String) -> String? {
        let fm = FileManager.default
        if c.contains("/") { let p = (c as NSString).expandingTildeInPath; return fm.isExecutableFile(atPath: p) ? p : nil }
        return ((environment["PATH"] ?? "") + ":/opt/homebrew/bin:/usr/local/bin").split(separator: ":").map { "\($0)/\(c)" }.first { fm.isExecutableFile(atPath: $0) }
    }
}

/// 把流式文字切成一条条 JSON。有的模型会换行排版、一行写好几个、加代码块或先写一段思考，都能处理。
struct Splitter {
    private(set) var partial = "" // 还没写完的那一段
    private var depth = 0, quoted = false, escaped = false, thinking = false

    mutating func feed(_ s: String) -> [String] {
        var out: [String] = []
        for c in s {
            if thinking { partial.append(c); if partial.hasSuffix("</think>") { partial = ""; thinking = false }; continue }
            if depth == 0 {
                if c == "{" { let t = partial.trimmingCharacters(in: .whitespaces); if t.count > 1 { out.append(t) }; partial = "{"; depth = 1; continue }
                if c == "\n" || c == "\r\n" { flushText(&out); continue }
                partial.append(c)
                if partial.trimmingCharacters(in: .whitespaces) == "<think>" { thinking = true }
                continue
            }
            if quoted {
                if c == "\n" || c == "\r\n" { partial += "\\n"; escaped = false; continue } // 字符串里直接换行不合规，替它转义
                partial.append(c)
                if escaped { escaped = false } else if c == "\\" { escaped = true } else if c == "\"" { quoted = false }
                continue
            }
            partial.append(c == "\n" || c == "\r\n" ? " " : c)
            if c == "\"" { quoted = true } else if c == "{" { depth += 1 } else if c == "}" { depth -= 1; if depth == 0 { out.append(partial); partial = "" } }
        }
        return out
    }
    mutating func end() -> [String] { var out: [String] = []; if !thinking { flushText(&out) }; return out }
    private mutating func flushText(_ out: inout [String]) {
        let t = partial.trimmingCharacters(in: .whitespacesAndNewlines); partial = ""
        if !t.isEmpty, !["[", "]", ",", "],"].contains(t) { out.append(t) }
    }
}

/// 除 Claude Code 以外的引擎
enum Remote {
    /// 逐条返回模型输出；取消任务会停止请求
    static func lines(_ e: Engine, system: String, user: String, image: Data? = nil) -> AsyncThrowingStream<String, Error> {
        AsyncThrowingStream { c in
            let t = Task.detached {
                do {
                    if let m = e.missing { throw AppError.msg("\(e.name)：\(m)") }
                    var sp = Splitter()
                    func push(_ s: String) {
                        sp.feed(s).forEach { c.yield($0) }
                        if Brain.partialSay(sp.partial) != nil { c.yield(Brain.partialMark + sp.partial) }
                    }
                    if e.kind == .command {
                        let out = try await run(e, system + "\n\n以上是你的工作说明。不要使用任何工具，不要读写文件，直接输出结果。\n\n" + user)
                        var all = sp.feed(out) + sp.end()
                        if all.contains(where: { $0.hasPrefix("{") }) { all.removeAll { !$0.hasPrefix("{") } } // 去掉命令行自己的提示文字
                        all.forEach { c.yield($0) }
                    } else {
                        try await http(e, system, user, e.vision ? image : nil, push)
                        sp.end().forEach { c.yield($0) }
                    }
                    c.finish()
                } catch { c.finish(throwing: friendly(error, e)) }
            }
            c.onTermination = { if case .cancelled = $0 { t.cancel() } }
        }
    }

    // MARK: 命令行

    private static func run(_ e: Engine, _ prompt: String) async throws -> String {
        let p = Process(), i = Pipe(), o = Pipe(), err = Pipe()
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("wereply-agent") // 空文件夹，不让它看到别的文件
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        p.executableURL = URL(fileURLWithPath: "/bin/sh"); p.arguments = ["-c", "exec " + e.command]
        p.currentDirectoryURL = dir
        var env = Shell.environment; env["PATH"] = (env["PATH"] ?? "/usr/bin:/bin") + ":/opt/homebrew/bin:/usr/local/bin"; p.environment = env
        p.standardInput = i; p.standardOutput = o; p.standardError = err
        return try await withTaskCancellationHandler {
            try p.run()
            let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
            DispatchQueue.global().asyncAfter(deadline: .now() + 180, execute: killer)
            defer { killer.cancel() }
            async let bad = Task.detached { err.fileHandleForReading.readDataToEndOfFile() }.value
            async let good = Task.detached { o.fileHandleForReading.readDataToEndOfFile() }.value
            Task.detached { try? i.fileHandleForWriting.write(contentsOf: Data(prompt.utf8)); try? i.fileHandleForWriting.close() }
            let (out, why) = await (good, bad)
            p.waitUntilExit()
            try Task.checkCancellation()
            if p.terminationReason == .uncaughtSignal { throw AppError.msg("\(e.name) 超过 3 分钟没答完，已停止。") }
            guard p.terminationStatus == 0 else { throw AppError.msg("\(e.name) 出错：\(String(decoding: why, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines).suffix(200))") }
            return String(decoding: out, as: UTF8.self)
        } onCancel: { if p.isRunning { p.terminate() } }
    }

    // MARK: HTTP

    /// 不跟随跳转，免得 Key 被带到别的网站
    private final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ s: URLSession, task: URLSessionTask, willPerformHTTPRedirection r: HTTPURLResponse, newRequest: URLRequest) async -> URLRequest? { nil }
    }
    private static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral; c.timeoutIntervalForRequest = 90; c.timeoutIntervalForResource = 600; return URLSession(configuration: c)
    }()

    static func request(_ e: Engine, _ path: String) -> URLRequest? {
        let base = e.url.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        guard let u = URL(string: base + (e.kind == .anthropic ? "/v1/" : "/") + path) else { return nil }
        var r = URLRequest(url: u); let key = Secrets.get(e.id) ?? ""
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if e.kind == .anthropic { r.setValue(key, forHTTPHeaderField: "x-api-key"); r.setValue("2026-10-21", forHTTPHeaderField: "anthropic-version") }
        else if !key.isEmpty { r.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization") }
        return r
    }

    static func body(_ e: Engine, _ system: String, _ user: String, _ image: Data?) throws -> [String: Any] {
        var b: [String: Any] = ["model": e.model, "stream": true]
        let pic = image?.base64EncodedString()
        if e.kind == .anthropic {
            var c: [[String: Any]] = [["type": "text", "text": user]]
            if let pic { c.append(["type": "image", "source": ["type": "base64", "media_type": "image/jpeg", "data": pic]]) }
            b["max_tokens"] = 16000
            b["system"] = [["type": "text", "text": system, "cache_control": ["type": "ephemeral"]]]
            b["messages"] = [["role": "user", "content": c]]
        } else {
            let c: Any = pic.map { [["type": "text", "text": user], ["type": "image_url", "image_url": ["url": "data:image/jpeg;base64,\($0)"]]] as [[String: Any]] } ?? user
            b["stream_options"] = ["include_usage": true]
            b["messages"] = [["role": "system", "content": system], ["role": "user", "content": c]] as [[String: Any]]
        }
        if !e.extra.trimmingCharacters(in: .whitespaces).isEmpty {
            guard let x = try? JSONSerialization.jsonObject(with: Data(e.extra.utf8)) as? [String: Any] else { throw AppError.msg("附加参数不是正确的 JSON。") }
            b.merge(x) { $1 }
        }
        return b
    }

    private static func http(_ e: Engine, _ system: String, _ user: String, _ image: Data?, _ push: (String) -> Void) async throws {
        guard var r = request(e, e.kind == .anthropic ? "messages" : "chat/completions") else { throw AppError.msg("接口地址不对。") }
        r.httpMethod = "POST"; r.httpBody = try JSONSerialization.data(withJSONObject: body(e, system, user, image))
        let (bytes, resp) = try await session.bytes(for: r, delegate: NoRedirect())
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else {
            var d = Data(); for try await x in bytes { d.append(x); if d.count > 4000 { break } }
            throw AppError.msg(explain(code, String(decoding: d, as: UTF8.self), e, image != nil))
        }
        var used = Usage.Raw(), got = false
        for try await line in bytes.lines where line.hasPrefix("data:") {
            let s = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
            if s == "[DONE]" { break }
            guard let j = try? JSONSerialization.jsonObject(with: Data(s.utf8)) as? [String: Any] else { continue }
            if let x = j["error"] as? [String: Any] { throw AppError.msg("\(e.name) 出错：\(String(describing: x["message"] ?? "").prefix(200))") }
            if let d = j["delta"] as? [String: Any], let t = d["text"] as? String { got = true; push(t) }
            if let ch = (j["choices"] as? [[String: Any]])?.first, let d = ch["delta"] as? [String: Any], let t = d["content"] as? String, !t.isEmpty { got = true; push(t) }
            used.read((j["message"] as? [String: Any])?["usage"] ?? j["usage"])
        }
        Usage.add(used)
        if !got { throw AppError.msg("\(e.name) 没有返回内容，换个模型或稍后再试。") }
    }

    /// 接口提供的模型名单，省得手打
    static func models(_ e: Engine) async throws -> [String] {
        guard let r = request(e, "models") else { throw AppError.msg("接口地址不对。") }
        do {
            let (d, resp) = try await session.data(for: r, delegate: NoRedirect())
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard code == 200 else { throw AppError.msg(explain(code, String(decoding: d, as: UTF8.self), e, false)) }
            let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any]
            return ((j?["data"] as? [[String: Any]]) ?? []).compactMap { ($0["id"] as? String)?.replacingOccurrences(of: "models/", with: "") }.sorted()
        } catch { throw friendly(error, e) }
    }

    static func explain(_ code: Int, _ raw: String, _ e: Engine, _ image: Bool) -> String {
        let j = (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [String: Any]
        let why = String((((j?["error"] as? [String: Any])?["message"] as? String) ?? raw).prefix(200))
        switch code {
        case 401, 403: return "\(e.name) 不认这个 API Key，检查一下有没有填错或过期。"
        case 402: return "\(e.name) 账户余额不足。"
        case 404: return "\(e.name) 找不到这个地址或模型：\(e.model)。"
        case 429: return "\(e.name) 太频繁或额度用完了，稍后再试。\(why)"
        case 300..<400: return "接口地址会跳转到别处，请填最终地址。"
        case 400 where image, 422 where image: return "\(e.name) 没接受这次请求。如果这个模型不能看图，到模型设置里关掉“能看图”。\(why)"
        case 500...: return "\(e.name) 服务器出问题了（\(code)），稍后再试。"
        default: return "\(e.name) 返回 \(code)：\(why)"
        }
    }

    static func friendly(_ error: Error, _ e: Engine) -> Error {
        guard let u = error as? URLError else { return error }
        if u.code == .cancelled { return CancellationError() }
        if u.code == .cannotConnectToHost, e.isLocal { return AppError.msg("连不上 \(e.name)，先把它打开。") }
        return AppError.msg(u.code == .timedOut ? "\(e.name) 太久没回应，请重试。" : "连不上 \(e.name)，检查一下网络和接口地址。")
    }

    /// 要一个完整的 JSON 对象（后台归档用）
    static func object<T: Decodable>(_ type: T.Type, _ e: Engine, schema: String, system: String, user: String) async throws -> T {
        for try await l in lines(e, system: system + "\n\n只输出一个 JSON 对象，不要代码块和其他文字。它必须符合这个 JSON Schema：\n" + schema, user: user) where l.hasPrefix("{") {
            if let r = try? JSONDecoder().decode(T.self, from: Data(l.utf8)) { return r }
        }
        throw AppError.msg("\(e.name) 没有按要求的格式返回，可以换个能力更强的模型。")
    }
}

/// 统一入口：按当前选的引擎分发
final class Backend: @unchecked Sendable {
    private let claude = WarmClaude(system: Brain.system)
    func prepare() { Engine.current.kind == .claude ? claude.prepare() : claude.release() }
    func release() { claude.release() }
    func lines(_ user: String, image: Data?) -> AsyncThrowingStream<String, Error> {
        let e = Engine.current
        return e.kind == .claude ? claude.lines(user, image: image) : Remote.lines(e, system: Brain.system, user: user, image: image)
    }
    static func object<T: Decodable>(_ type: T.Type, schema: String, system: String, user: String) async throws -> T {
        let e = Engine.current
        return e.kind == .claude ? try await Generator.call(type, schema: schema, system: system, user: user) : try await Remote.object(type, e, schema: schema, system: system, user: user)
    }

    /// 试一次：连得上吗、按不按格式来、多久
    static func test(_ e: Engine) async throws -> String {
        let t0 = Date(); var ok = false, reply = false
        let chat = Chat(title: "小林", isGroup: false, messages: [Message(who: .them, text: "周末有空吗，一起去看展")])
        let prompt = Brain.prompt(.reply, memory: Knowledge(), chat: chat, preset: .auto), pic = e.vision ? sample : nil
        let s = e.kind == .claude ? WarmClaude(system: Brain.system).lines(prompt) : Remote.lines(e, system: Brain.system, user: prompt, image: pic)
        for try await l in s where !l.hasPrefix(Brain.partialMark) { if let x = Brain.parse(l) { ok = true; if x.t == "reply", x.text?.isEmpty == false { reply = true } } }
        guard ok, reply else { throw AppError.msg("连上了，但没按要求的格式回答。这个模型可能太小，换个更强的。") }
        return String(format: "可以用，这次用了 %.1f 秒", Date().timeIntervalSince(t0))
    }
    private static var sample: Data? {
        guard let c = CGContext(data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        c.setFillColor(CGColor(gray: 0.95, alpha: 1)); c.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
        return c.makeImage().flatMap { WeChatWatcher.render($0, area: CGRect(x: 0, y: 0, width: 64, height: 64), hide: []) }
    }
}
