import Foundation

struct Reply: Codable, Identifiable, Equatable {
    var id: String { style + text }
    let style: String
    let text: String
}

/// 今天的用量，只记次数和 token 数
enum Usage {
    struct Raw: Decodable { var input_tokens: Int?; var cache_creation_input_tokens: Int?; var cache_read_input_tokens: Int?; var output_tokens: Int?
        /// 各家接口的写法不同：OpenAI 系把缓存算在输入里，Anthropic 分开算
        mutating func read(_ any: Any?) {
            guard let u = any as? [String: Any] else { return }
            func n(_ k: String) -> Int? { (u[k] as? NSNumber)?.intValue }
            if let i = n("prompt_tokens") {
                let hit = ((u["prompt_tokens_details"] as? [String: Any])?["cached_tokens"] as? NSNumber)?.intValue ?? n("prompt_cache_hit_tokens") ?? 0
                input_tokens = i - hit; cache_read_input_tokens = hit; output_tokens = n("completion_tokens")
            } else {
                input_tokens = n("input_tokens") ?? input_tokens; output_tokens = n("output_tokens") ?? output_tokens
                cache_read_input_tokens = n("cache_read_input_tokens") ?? cache_read_input_tokens
                cache_creation_input_tokens = n("cache_creation_input_tokens") ?? cache_creation_input_tokens
            }
        }
    }
    private static var today: String { ISO8601DateFormatter.string(from: Date(), timeZone: .current, formatOptions: .withFullDate) }
    private static let lock = NSLock()

    static func add(_ r: Raw) {
        lock.lock(); defer { lock.unlock() }
        let d = UserDefaults.standard, old = d.string(forKey: "usageDay") == today ? d.array(forKey: "usage") as? [Int] ?? [] : []
        let o = old.count == 3 ? old : [0, 0, 0]
        d.set(today, forKey: "usageDay")
        d.set([o[0] + 1, o[1] + (r.input_tokens ?? 0) + (r.cache_creation_input_tokens ?? 0) + (r.output_tokens ?? 0), o[2] + (r.cache_read_input_tokens ?? 0)], forKey: "usage")
    }

    static var summary: String {
        let d = UserDefaults.standard
        guard d.string(forKey: "usageDay") == today, let u = d.array(forKey: "usage") as? [Int], u.count == 3 else { return "今天还没用过模型" }
        func n(_ x: Int) -> String { x >= 10000 ? String(format: "%.1f 万", Double(x) / 10000) : "\(x)" }
        return "今天调用 \(u[0]) 次，\(n(u[1])) token，另有 \(n(u[2])) 走缓存"
    }
}

/// 调用本机已登录的 Claude 命令行：禁用全部工具，不保存会话。
enum Generator {
    static let models = [(id: "claude-opus-5-6", name: "Opus（最懂分寸）"), (id: "claude-sonnet-5-6", name: "Sonnet（更省额度）"), (id: "claude-haiku-5-5", name: "Haiku（最省）")]
    static var model: String { Engine.saved("claude").model }
    /// 发出前隐去 7 位以上的连续号码（手机号、卡号、证件号）
    static func redact(_ s: String) -> String {
        // 开头的否定条件用来放过日期（1995-03-12、19950312），生日这类信息要能记住
        s.replacingOccurrences(of: #"(?<!\d)(?!(?:19|20)\d{2}[ -]?(?:1[0-2]|0?[1-9])[ -]?(?:3[01]|[12]\d|0?[1-9])(?!\d)(?![ -]\d{3}))\d(?:[ -]?\d){6,}[Xx]?"#, with: "[号码]", options: .regularExpression)
    }

    static var baseArguments: [String] { ["-p", "--model", model, "--effort", "low", "--safe-mode", "--tools", "", "--strict-mcp-config", "--no-session-persistence"] }
    static func environment(_ cli: String) -> [String: String] {
        // 代理和自备的接口设置要带上，其余环境变量不传
        let pass = ProcessInfo.processInfo.environment.filter { ["http_proxy", "https_proxy", "all_proxy", "no_proxy", "anthropic_api_key", "anthropic_base_url", "claude_config_dir"].contains($0.key.lowercased()) }
        return ["HOME": NSHomeDirectory(), "USER": NSUserName(), "LANG": "zh_CN.UTF-8",
         "PATH": "\((cli as NSString).deletingLastPathComponent):/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"].merging(pass) { a, _ in a }
    }

    private static let cliLock = NSLock()
    private static var cli: String?
    /// 先找常见位置；找不到再问一次用户的终端（nvm 等装法路径不固定）。可能要几秒，别在主线程调用
    static func cliPath() -> String? {
        cliLock.lock(); defer { cliLock.unlock() }
        let fm = FileManager.default, h = NSHomeDirectory()
        if let c = cli, fm.isExecutableFile(atPath: c) { return c }
        cli = ["\(h)/.local/bin/claude", "/opt/homebrew/bin/claude", "/usr/local/bin/claude", "\(h)/.claude/local/claude"].first { fm.isExecutableFile(atPath: $0) } ?? Shell.which("claude")
        return cli
    }

    /// 把命令行的报错换成能照着做的话
    static func explain(_ raw: String?) -> String {
        let s = raw ?? "", l = s.lowercased()
        if l.contains("login") || l.contains("authenticat") || l.contains("oauth") { return "Claude 登录失效了。打开终端运行 claude 重新登录，再回来试。" }
        if l.contains("limit") { return "Claude 额度暂时用完了：\(s.prefix(120))" }
        if l.contains("connect") || l.contains("network") || l.contains("fetch failed") { return "连不上 Claude，检查一下网络再试。" }
        return "生成失败：\(s.isEmpty ? "未知原因" : String(s.prefix(160)))"
    }

    private struct Out<T: Decodable>: Decodable { let is_error: Bool?; let result: String?; let structured_output: T?; let usage: Usage.Raw? }

    static func call<T: Decodable>(_ type: T.Type, schema: String, system: String, user: String) async throws -> T {
        guard let cli = cliPath() else { throw AppError.msg("没找到 Claude 命令行（claude）。请先安装并登录。") }
        let data = try await Task.detached { try run(cli, schema, system, user) }.value
        guard let out = try? JSONDecoder().decode(Out<T>.self, from: data) else {
            throw AppError.msg("Claude 没有返回可用结果，请重试。")
        }
        if let u = out.usage { Usage.add(u) }
        if let r = out.structured_output, out.is_error != true { return r }
        throw AppError.msg(explain(out.result))
    }

    private static func run(_ cli: String, _ schema: String, _ system: String, _ user: String) throws -> Data {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: cli)
        p.arguments = baseArguments + ["--output-format", "json", "--json-schema", schema, "--system-prompt", system]
        p.currentDirectoryURL = FileManager.default.temporaryDirectory
        p.environment = environment(cli)
        let input = Pipe(), output = Pipe()
        p.standardInput = input; p.standardOutput = output; p.standardError = FileHandle.nullDevice
        try p.run()
        let killer = DispatchWorkItem { if p.isRunning { p.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 120, execute: killer)
        try input.fileHandleForWriting.write(contentsOf: Data(user.utf8))
        try input.fileHandleForWriting.close()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit(); killer.cancel()
        if p.terminationReason == .uncaughtSignal { throw AppError.msg("生成超时，请重试。") }
        return data
    }
}
