import Cocoa
import JavaScriptCore
import WebKit
import CoreLocation
import Network
import EventKit
import Security


final class BridgeServer {
    private let queue = DispatchQueue(label: "aster.bridge.http")
    private var listener: NWListener?
    private var pending: [(command: [String: Any], at: Date)] = []
    private let maxRequest = 4 * 1_048_576
    var onState: (([String: Any]) -> Void)?

    func start(port: UInt16) {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else { return }
        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: nwPort)
            let listener = try NWListener(using: params)
            listener.stateUpdateHandler = { state in
                if case .failed(let error) = state { NSLog("Aster bridge failed: \(error)") }
            }
            listener.newConnectionHandler = { [weak self] connection in
                self?.accept(connection)
            }
            listener.start(queue: queue)
            self.listener = listener
        } catch {
            NSLog("Aster bridge could not start: \(error)")
        }
    }

    /// 对方不在线时指令只保留两分钟，免得过了很久才突然执行
    func enqueue(_ command: [String: Any]) {
        queue.async {
            self.dropExpired()
            self.pending.append((command, Date()))
            if self.pending.count > 40 { self.pending.removeFirst(self.pending.count - 40) }
        }
    }

    private func dropExpired() {
        pending.removeAll { Date().timeIntervalSince($0.at) > 120 }
    }

    private func accept(_ connection: NWConnection) {
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 15) { connection.cancel() }
        receive(connection, buffer: Data())
    }

    private func receive(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] chunk, _, complete, error in
            guard let self else { connection.cancel(); return }
            var data = buffer
            if let chunk, !chunk.isEmpty { data.append(chunk) }
            switch self.parse(data) {
            case .ready(let request): self.process(request, connection: connection)
            case .invalid: connection.cancel()
            case .partial:
                if error != nil || complete || data.count > self.maxRequest { connection.cancel() } else { self.receive(connection, buffer: data) }
            }
        }
    }

    private struct Request {
        let method: String
        let path: String
        let headers: [String: String]
        let body: Data
    }

    private enum Parsed { case partial, invalid, ready(Request) }

    private func parse(_ data: Data) -> Parsed {
        guard let range = data.range(of: Data([13, 10, 13, 10])) else { return .partial }
        guard let headerText = String(data: data.subdata(in: data.startIndex..<range.lowerBound), encoding: .utf8) else { return .invalid }
        let lines = headerText.components(separatedBy: "\r\n")
        let parts = (lines.first ?? "").split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 2 else { return .invalid }
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            let pieces = line.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            if pieces.count == 2 {
                headers[pieces[0].trimmingCharacters(in: .whitespaces).lowercased()] = pieces[1].trimmingCharacters(in: .whitespaces)
            }
        }
        let length = Int(headers["content-length"] ?? "0") ?? -1
        guard length >= 0, length <= maxRequest else { return .invalid }
        guard data.endIndex - range.upperBound >= length else { return .partial }
        return .ready(Request(method: String(parts[0]).uppercased(), path: String(parts[1]), headers: headers,
                              body: data.subdata(in: range.upperBound..<(range.upperBound + length))))
    }

    /// 只接受本机应用的请求。普通网页也能访问 127.0.0.1，必须挡在外面，
    /// 否则别的网站能读到你发给 DSH 的内容。
    private func allowed(_ headers: [String: String]) -> Bool {
        guard let origin = headers["origin"], !origin.isEmpty else { return true }
        if origin == "null" { return (headers["user-agent"] ?? "").contains("Electron/") }
        guard let url = URL(string: origin), let scheme = url.scheme?.lowercased() else { return false }
        guard scheme == "http" || scheme == "https" else { return true }
        let host = (url.host ?? "").lowercased()
        return ["localhost", "127.0.0.1", "::1", "deepseek.com"].contains(host)
            || host.hasSuffix(".localhost") || host.hasSuffix(".deepseek.com")
    }

    private func process(_ request: Request, connection: NWConnection) {
        guard allowed(request.headers) else {
            respond(connection, status: "403 Forbidden", origin: nil, body: Data("{}".utf8))
            return
        }
        let origin = request.headers["origin"]
        if request.method == "OPTIONS" {
            respond(connection, status: "204 No Content", origin: origin, body: Data())
            return
        }
        guard request.method == "POST", request.path == "/sync" else {
            respond(connection, status: "404 Not Found", origin: origin, body: Data("{}".utf8))
            return
        }
        guard let object = try? JSONSerialization.jsonObject(with: request.body) as? [String: Any] else {
            respond(connection, status: "400 Bad Request", origin: origin, body: Data("{}".utf8))
            return
        }
        dropExpired()
        let commands = pending.map { $0.command }
        pending.removeAll()
        DispatchQueue.main.async { self.onState?(object) }
        let payload: [String: Any] = ["ok": true, "commands": commands]
        let body = SafeJSON.data(payload) ?? Data("{\"ok\":true,\"commands\":[]}".utf8)
        respond(connection, status: "200 OK", origin: origin, body: body)
    }

    private func respond(_ connection: NWConnection, status: String, origin: String?, body: Data) {
        var head = "HTTP/1.1 \(status)\r\n"
        if let origin, !origin.contains("\n"), !origin.contains("\r") {
            head += "Access-Control-Allow-Origin: \(origin)\r\nVary: Origin\r\n"
            head += "Access-Control-Allow-Methods: POST, OPTIONS\r\nAccess-Control-Allow-Headers: Content-Type\r\n"
        }
        head += "Content-Type: application/json; charset=utf-8\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        var response = Data(head.utf8)
        response.append(body)
        connection.send(content: response, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }
}

// MARK: - 接上 Claude Code、Codex 和 DeepSeek Harness

/// 设置里的几个开关。只增删 Aster 自己的那几行，改之前先备份，看不懂的文件一律不碰
enum Links {
    static let home = NSHomeDirectory()
    static let claudeFolder = home + "/.claude"
    static let codexFolder = home + "/.codex"
    static let dshFolder = home + "/.dsh"
    static let support = home + "/Library/Application Support/Aster"
    static let row = "aster-dsh-bridge"
    static let files = FileManager.default

    struct Failure: Error { let text: String; init(_ text: String) { self.text = text } }

    /// 改文本的部分用脚本写：能保住原来的先后顺序
    private static func call(_ name: String, _ arguments: [Any]) -> [String: Any] {
        guard let context = JSContext() else { return ["error": true] }
        context.evaluateScript(script)
        return context.objectForKeyedSubscript(name)?.call(withArguments: arguments)?.toDictionary() as? [String: Any] ?? ["error": true]
    }

    /// 应用还在安装包里或下载文件夹里时，位置随时会变，不能写进别人的设置
    static var program: String? {
        guard let path = Bundle.main.executablePath, path.hasPrefix("/Applications/") || path.hasPrefix(home + "/Applications/") else { return nil }
        return path
    }

    /// Aster 被删掉后，这条命令什么也不做，不会让 Claude Code 或 Codex 报错
    private static func command(_ path: String, _ flag: String) -> String {
        let quoted = "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
        return "[ -x \(quoted) ] && \(quoted) \(flag) || true"
    }

    private static func read(_ path: String) throws -> String {
        guard files.fileExists(atPath: path) else { return "" }
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { throw Failure("读不了它的设置文件，没有改动") }
        return text
    }

    private static func write(_ text: String, to path: String) throws {
        let target = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        let mode = (try? files.attributesOfItem(atPath: target))?[.posixPermissions]
        do {
            if files.fileExists(atPath: target) {
                let stamp = DateFormatter()
                stamp.locale = Locale(identifier: "en_US_POSIX")
                stamp.dateFormat = "yyyyMMdd-HHmmss-SSS"
                try files.copyItem(atPath: target, toPath: target + ".aster-" + stamp.string(from: Date()))
            }
            try text.write(toFile: target, atomically: true, encoding: .utf8)
            if let mode { try files.setAttributes([.posixPermissions: mode], ofItemAtPath: target) }
        } catch { throw Failure("写不进它的设置文件，没有改动") }
    }

    // MARK: Claude Code

    static func claude() -> [String: Any] {
        guard files.fileExists(atPath: claudeFolder) else { return ["found": false, "on": false] }
        let text = (try? read(claudeFolder + "/settings.json")) ?? ""
        let state = call("claudeState", [text, command(program ?? "", "--claude-hook")])
        return ["found": true, "on": state["on"] as? Bool ?? false, "current": state["current"] as? Bool ?? false, "disabled": state["disabled"] as? Bool ?? false]
    }

    static func setClaude(_ on: Bool) throws -> String {
        guard files.fileExists(atPath: claudeFolder) else { throw Failure("这台 Mac 上还没用过 Claude Code") }
        guard let program = program ?? (on ? nil : "") else { throw Failure("先把 Aster 拖进「应用程序」，从那里打开") }
        let path = claudeFolder + "/settings.json"
        let result = call("editClaude", [try read(path), on, command(program, "--claude-hook"), command(program, "--claude-statusline")])
        guard result["error"] as? Bool == false, let text = result["text"] as? String else { throw Failure("Claude Code 的设置文件看不懂，没有改动") }
        try write(text, to: path)
        if !on { return "已断开。完全退出 Claude 再打开后生效" }
        if result["disabled"] as? Bool == true { return "已接上，但你的 Claude Code 关掉了所有 hooks，灯不会亮" }
        if result["ownBar"] as? Bool == true { return "已接上，重开 Claude 后生效。你自己的状态栏没动，所以看不到额度" }
        return "已接上。完全退出 Claude 再打开后生效"
    }

    // MARK: Codex

    static let codexLog = support + "/codex-activity.jsonl"

    /// Codex 不运行没被信任过的命令，又查不到信没信任，所以看有没有收到过信号（seen）
    static func codex() -> [String: Any] {
        let found = files.fileExists(atPath: codexFolder) || NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.openai.codex") != nil
        guard files.fileExists(atPath: codexFolder) else { return ["found": found, "on": false] }
        let text = (try? read(codexFolder + "/hooks.json")) ?? "", config = (try? read(codexFolder + "/config.toml")) ?? ""
        let state = call("codexState", [text, config, command(program ?? "", "--codex-hook")])
        let size = (try? files.attributesOfItem(atPath: codexLog))?[.size] as? Int ?? 0
        return ["found": true, "on": state["on"] as? Bool ?? false, "current": state["current"] as? Bool ?? false,
                "disabled": state["disabled"] as? Bool ?? false, "seen": size > 0]
    }

    static func setCodex(_ on: Bool) throws -> String {
        guard files.fileExists(atPath: codexFolder) else { throw Failure("先打开一次 Codex，再回来接") }
        guard let program = program ?? (on ? nil : "") else { throw Failure("先把 Aster 拖进「应用程序」，从那里打开") }
        let path = codexFolder + "/hooks.json"
        let result = call("editCodex", [try read(path), on, command(program, "--codex-hook")])
        guard result["error"] as? Bool == false, let text = result["text"] as? String else { throw Failure("Codex 的设置文件看不懂，没有改动") }
        try write(text, to: path)
        // 清空旧记录：断开后灯马上灭；重新接上后，要再收到信号才算通了
        if files.fileExists(atPath: codexLog) { try? Data().write(to: URL(fileURLWithPath: codexLog)) }
        if !on { return "已断开。完全退出 Codex 再打开后生效" }
        if codex()["disabled"] as? Bool == true { return "已接上，但你的 Codex 关掉了 hooks，灯不会亮" }
        return "还差一步：完全退出 Codex 再打开，输入 /hooks，信任 Aster 的那几条"
    }

    // MARK: DeepSeek Harness

    private static var profiles: [String] {
        ["desktop", "web"].map { dshFolder + "/profiles/" + $0 }.filter { files.fileExists(atPath: $0) }
    }
    private static var plugin: String { support + "/dsh/" + row }
    private static func link(_ profile: String) -> String { profile + "/node_modules/@local/" + row }

    static func dsh() -> [String: Any] {
        let found = files.fileExists(atPath: dshFolder) || NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.deepseek.dsh") != nil
        // 以前在 Harness 里装的，登记在它自己的 package.json 里，由它管
        let old = profiles.contains { ((try? read($0 + "/package.json")) ?? "").contains(row) }
        let on = profiles.contains { hasRow($0) && (try? files.destinationOfSymbolicLink(atPath: link($0))) != nil }
        return ["found": found, "on": on || old, "old": old]
    }

    private static func hasRow(_ profile: String) -> Bool {
        ((try? read(profile + "/cordis.patch.yml")) ?? "").split(separator: "\n").contains { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("#") && $0.contains(row) }
    }

    /// 插件放在 Aster 自己的文件夹里，Harness 那边只有一个指过来的链接
    private static func copyPlugin() throws {
        guard let source = Bundle.main.resourceURL?.appendingPathComponent("集成/" + row).path, files.fileExists(atPath: source) else { throw Failure("Aster 里缺少插件文件，重新安装一次") }
        do {
            try files.createDirectory(atPath: support + "/dsh", withIntermediateDirectories: true)
            if files.fileExists(atPath: plugin) { try files.removeItem(atPath: plugin) }
            try files.copyItem(atPath: source, toPath: plugin)
        } catch { throw Failure("插件放不进去，没有改动") }
    }

    static func setDSH(_ on: Bool) throws -> String {
        if dsh()["old"] as? Bool == true { throw Failure("这个插件是以前在 Harness 里装的，请到它的插件页移除") }
        let targets = profiles
        guard !targets.isEmpty else { throw Failure("先打开一次 DeepSeek Harness，再回来接") }
        // 全部看得懂才动手，不留下改到一半的样子
        var edits: [(path: String, text: String)] = []
        for profile in targets {
            let path = profile + "/cordis.patch.yml", before = try read(path)
            let result = call(on ? "addDsh" : "removeDsh", [before])
            guard result["error"] as? Bool == false, let text = result["text"] as? String else { throw Failure("Harness 的设置文件看不懂，没有改动") }
            if on || hasRow(profile) { edits.append((path, text)) }
        }
        if on {
            try copyPlugin()
            for profile in targets {
                let place = link(profile)
                if (try? files.destinationOfSymbolicLink(atPath: place)) != nil { try? files.removeItem(atPath: place) }
                do {
                    try files.createDirectory(atPath: (place as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
                    try files.createSymbolicLink(atPath: place, withDestinationPath: plugin)
                } catch { throw Failure("插件链接不上，没有改动它的设置") }
            }
        }
        for edit in edits { try write(edit.text, to: edit.path) }
        if !on {
            for profile in targets where (try? files.destinationOfSymbolicLink(atPath: link(profile))) != nil { try? files.removeItem(atPath: link(profile)) }
            try? files.removeItem(atPath: plugin)
        }
        return (on ? "已接上。" : "已断开。") + "完全退出 DeepSeek Harness 再打开后生效"
    }

    /// Aster 换了位置或更新后，让已经接上的跟着更新；没接的不动
    static func refresh() {
        guard program != nil else { return }
        let state = claude()
        if state["on"] as? Bool == true, state["current"] as? Bool == false { _ = try? setClaude(true) }
        let gpt = codex()
        if gpt["on"] as? Bool == true, gpt["current"] as? Bool == false { _ = try? setCodex(true) }
        let harness = dsh()
        if harness["on"] as? Bool == true, harness["old"] as? Bool == false { try? copyPlugin() }
    }

    // MARK: 被 Claude Code 或 Codex 叫起来时

    /// 它们每一步会叫一次：记下时间和状态就退出，不记对话内容，也不打开界面
    static func runAsHelper(_ flag: String) {
        let input = isatty(0) == 0 ? (try? FileHandle.standardInput.readToEnd()) ?? Data() : Data()
        let data = (try? JSONSerialization.jsonObject(with: input)) as? [String: Any] ?? [:]
        try? files.createDirectory(atPath: support, withIntermediateDirectories: true)
        let model = data["model"] as? String ?? (data["model"] as? [String: Any]).flatMap { $0["display_name"] as? String ?? $0["id"] as? String } ?? ""
        if flag == "--claude-statusline" {
            if !data.isEmpty { try? input.write(to: URL(fileURLWithPath: support + "/claude-rate-limits.json"), options: .atomic) }
            let limits = data["rate_limits"] as? [String: Any] ?? [:]
            let used = [("five_hour", "5h"), ("seven_day", "周")].compactMap { key, name in
                ((limits[key] as? [String: Any])?["used_percentage"] as? NSNumber).map { String(format: "%@ %.0f%%", name, $0.doubleValue) }
            }
            print(([model] + used).filter { !$0.isEmpty }.joined(separator: " · "))
            return
        }
        // 这里不能往外打印任何东西：Codex 会把输出当成给它的指令
        let name = data["hook_event_name"] as? String ?? ""
        guard !name.isEmpty else { return }
        let record: [String: Any] = ["at": Int(Date().timeIntervalSince1970 * 1000), "event": ["PreToolUse", "PostToolUse"].contains(name) ? "UserPromptSubmit" : name,
                                     "session": data["session_id"] as? String ?? "", "model": model, "notification": data["notification_type"] as? String ?? ""]
        guard var line = SafeJSON.data(record) else { return }
        line.append(10)
        let path = flag == "--codex-hook" ? codexLog : support + "/claude-activity.jsonl"
        if let size = (try? files.attributesOfItem(atPath: path))?[.size] as? Int, size > 1_000_000, let old = files.contents(atPath: path) {   // 只留最近的一段
            let recent = old.suffix(200_000), start = recent.firstIndex(of: 10).map { recent.index(after: $0) } ?? recent.startIndex
            try? Data(recent[start...]).write(to: URL(fileURLWithPath: path), options: .atomic)
        }
        let file = open(path, O_WRONLY | O_APPEND | O_CREAT, 0o600)
        guard file >= 0 else { return }
        _ = line.withUnsafeBytes { Darwin.write(file, $0.baseAddress, $0.count) }
        close(file)
    }

    private static let script = #"""
// 改别的软件的设置：只动 Aster 自己那几行，其余原样留着
var EVENTS = ['UserPromptSubmit', 'PreToolUse', 'PostToolUse', 'PermissionRequest', 'PostToolUseFailure', 'Notification', 'Stop', 'SessionEnd'];
function isOurs(h) { return !!h && /claude-activity\.py|--claude-hook\b/.test(String(h.command || '')); }
function isOurBar(b) { return !!b && /claude-statusline\.py|--claude-statusline\b/.test(String(b.command || '')); }
function isMap(v) { return !!v && typeof v === 'object' && !Array.isArray(v); }
function readClaude(text) {
  text = String(text || '').replace(/^\uFEFF/, '');
  var c = text.trim() ? JSON.parse(text) : {};
  if (!isMap(c) || (c.hooks !== undefined && !isMap(c.hooks))) throw new Error('format');
  return c;
}
function pretty(c, text) { return JSON.stringify(c, null, (/\n([ \t]+)"/.exec(String(text || '')) || [])[1] || '  ') + '\n'; }
function strip(hooks, ours) {
  Object.keys(hooks).forEach(function (event) {
    if (!Array.isArray(hooks[event])) return;
    var touched = false, groups = [];
    hooks[event].forEach(function (g) {
      if (!g || !Array.isArray(g.hooks) || !g.hooks.some(ours)) { groups.push(g); return; }
      touched = true; g.hooks = g.hooks.filter(function (h) { return !ours(h); });
      if (g.hooks.length) groups.push(g);
    });
    if (touched) { if (groups.length) hooks[event] = groups; else delete hooks[event]; }
  });
}
function finder(c) { return function (event, test) { return (Array.isArray((c.hooks || {})[event]) ? c.hooks[event] : []).some(function (g) { return g && Array.isArray(g.hooks) && g.hooks.some(test); }); }; }
function claudeState(text, hook) {
  var c; try { c = readClaude(text); } catch (e) { return { on: false, current: false, error: true }; }
  var has = finder(c);
  return { on: has('UserPromptSubmit', isOurs) && has('Stop', isOurs), disabled: c.disableAllHooks === true, error: false,
    current: EVENTS.every(function (e) { return has(e, function (h) { return h && h.command === hook; }); }) };
}
function editClaude(text, on, hook, bar) {
  var c; try { c = readClaude(text); } catch (e) { return { error: true }; }
  var hooks = c.hooks || {};
  strip(hooks, isOurs);
  if (isOurBar(c.statusLine)) delete c.statusLine;
  if (on) {
    c.hooks = hooks;
    EVENTS.forEach(function (event) { hooks[event] = (Array.isArray(hooks[event]) ? hooks[event] : []).concat([{ matcher: '', hooks: [{ type: 'command', command: hook }] }]); });
    if (!c.statusLine) c.statusLine = { type: 'command', command: bar };
  } else if (c.hooks && !Object.keys(hooks).length) delete c.hooks;
  return { error: false, text: pretty(c, text), ownBar: on && !isOurBar(c.statusLine), disabled: c.disableAllHooks === true };
}

// Codex 的 hooks.json：写法和 Claude Code 一样，事件少几个。Codex 自己的开关在 config.toml 里，只看不改
var CODEX_EVENTS = ['UserPromptSubmit', 'PreToolUse', 'PostToolUse', 'PermissionRequest', 'Stop', 'Interrupt', 'SessionEnd'];
function isCodexOurs(h) { return !!h && /--codex-hook\b/.test(String(h.command || '')); }
function codexOff(config) {
  var table = '', off = false;
  String(config || '').split('\n').forEach(function (line) {
    var t = /^\s*\[\s*([^\[\]]+?)\s*\]\s*(#.*)?$/.exec(line); if (t) { table = t[1]; return; }
    if (/^\s*\[\[/.test(line)) { table = '[['; return; }
    var m = /^\s*(features\s*\.\s*)?(?:codex_)?hooks\s*=\s*(true|false)\b/.exec(line);
    if (m && (m[1] ? table === '' : table === 'features')) off = m[2] === 'false';
  });
  return off;
}
function codexState(text, config, hook) {
  var c; try { c = readClaude(text); } catch (e) { return { on: false, current: false, error: true }; }
  var has = finder(c);
  return { on: has('UserPromptSubmit', isCodexOurs) && has('Stop', isCodexOurs), disabled: codexOff(config), error: false,
    current: CODEX_EVENTS.every(function (e) { return has(e, function (h) { return h && h.command === hook; }); }) };
}
function editCodex(text, on, hook) {
  var c; try { c = readClaude(text); } catch (e) { return { error: true }; }
  c.hooks = c.hooks || {};
  strip(c.hooks, isCodexOurs);
  // Codex 会等命令跑完才继续，最多让它等 3 秒
  if (on) CODEX_EVENTS.forEach(function (event) { c.hooks[event] = (Array.isArray(c.hooks[event]) ? c.hooks[event] : []).concat([{ hooks: [{ type: 'command', command: hook, timeout: 3 }] }]); });
  return { error: false, text: pretty(c, text) };
}

// DeepSeek Harness 的 cordis.patch.yml：最外层是一个列表，每项插入几行插件
var ROW = 'aster-dsh-bridge';
function real(line) { return line.trim() !== '' && !/^\s*#/.test(line); }
function dents(line) { return /^\s*/.exec(line)[0].length; }
function rowLine(lines) { for (var i = 0; i < lines.length; i++) if (real(lines[i]) && lines[i].indexOf(ROW) >= 0) return i; return -1; }
function hasDsh(text) { return rowLine(String(text || '').split('\n')) >= 0; }
function addDsh(text) {
  text = String(text || '').replace(/^\uFEFF/, '').replace(/\r\n/g, '\n');
  if (hasDsh(text)) return { error: false, text: text };
  var lines = text.split('\n'), body = lines.filter(function (l) { return real(l) && l.trim() !== '---'; }), pad = '';
  if (body.length === 1 && /^\s*\[\s*\]\s*(#.*)?$/.test(body[0])) lines.splice(lines.indexOf(body[0]), 1);
  else if (body.length) {
    var first = /^(\s*)-(\s|$)/.exec(body[0]);
    if (!first || body.some(function (l) { return dents(l) < first[1].length || l.trim() === '...'; })) return { error: true };
    pad = first[1];
  }
  var head = lines.join('\n').replace(/\s+$/, '');
  var block = ['# Aster 亮灯（在 Aster 的「设置 › 亮灯与通知」里可以断开）', '- insert:', '    - id: ' + ROW, "      name: '@local/" + ROW + "'"].map(function (l) { return pad + l; }).join('\n');
  return { error: false, text: (head ? head + '\n' : '') + block + '\n' };
}
function removeDsh(text) {
  var lines = String(text || '').replace(/\r\n/g, '\n').split('\n'), guard = 0, at;
  while ((at = rowLine(lines)) >= 0 && guard++ < 9) {
    var key = /^(\s*(?:-\s+)*)(?:id|name)\s*:/.exec(lines[at]); if (!key) return { error: true };
    var col = key[1].length, start = at, m;
    while (start >= 0) { m = /^(\s*(?:-\s+)*)-(\s+)\S/.exec(lines[start]); if (real(lines[start]) && m && m[0].length - 1 === col) break; start--; }
    if (start < 0) return { error: true };
    if (/^\s*-\s+-/.test(lines[start]) || /insert/.test(lines[start])) return { error: true };
    var dash = m[1].length, end = start + 1, last = start + 1;
    while (end < lines.length && (!real(lines[end]) || dents(lines[end]) > dash)) { end++; if (real(lines[end - 1])) last = end; }
    lines.splice(start, last - start);
    var up = start - 1; while (up >= 0 && !real(lines[up])) up--;
    var parent = up >= 0 && /^(\s*)-\s+insert\s*:\s*(#.*)?$/.exec(lines[up]);
    if (parent) {
      var next = up + 1; while (next < lines.length && !real(lines[next])) next++;
      if (next >= lines.length || dents(lines[next]) <= parent[1].length) lines.splice(up, 1);
    }
  }
  if (rowLine(lines) >= 0) return { error: true };
  lines = lines.filter(function (l) { return !/^\s*# Aster 亮灯/.test(l); });
  text = lines.join('\n').replace(/\s+$/, '');
  if (!lines.some(function (l) { return real(l) && l.trim() !== '---'; })) text += (text ? '\n' : '') + '[]';
  return { error: false, text: text + '\n' };
}
"""#
}

/// 转成 JSON。系统的转换遇到不认识的内容（单独一段文字、NaN、日期对象）会直接抛异常，
/// try? 拦不住，整个 Aster 会退出。所以先验一遍，转不了就返回 nil
enum SafeJSON {
    static func data(_ value: Any) -> Data? {
        guard JSONSerialization.isValidJSONObject([value]) else { return nil }
        return try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed])
    }

    static func text(_ value: Any) -> String? {
        data(value).flatMap { String(data: $0, encoding: .utf8) }
    }
}

final class IslandWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

/// 第一下点击就生效（不用先点一下激活窗口）；右键菜单只留编辑相关的几项
final class IslandWebView: WKWebView {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
        super.willOpenMenu(menu, with: event)
        let hidden = ["Reload", "GoBack", "GoForward", "InspectElement", "Download", "OpenLinkInNewWindow", "OpenFrame", "OpenImage", "ShareMenu"]
        menu.items = menu.items.filter { item in
            let id = item.identifier?.rawValue ?? ""
            return !hidden.contains { id.contains($0) }
        }
        while let first = menu.items.first, first.isSeparatorItem { menu.removeItem(first) }
        while let last = menu.items.last, last.isSeparatorItem { menu.removeItem(last) }
    }
}

final class CompactShapeView: NSView {
    var isOpen = false
    var compactLeftW: CGFloat = 0
    var compactRightW: CGFloat = 0
    var notchWidth: CGFloat = 179
    var notchHeight: CGFloat = 32
    private var displayLeftW: CGFloat = 0
    private var displayRightW: CGFloat = 0
    private var targetLeftW: CGFloat = 0
    private var targetRightW: CGFloat = 0
    private var widthTimer: Timer?
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func setWingWidths(left: CGFloat, right: CGFloat) {
        targetLeftW = left
        targetRightW = right
        needsDisplay = true
        if displayLeftW == targetLeftW && displayRightW == targetRightW {
            widthTimer?.invalidate()
            widthTimer = nil
            return
        }
        guard widthTimer == nil else { return }
        let timer = Timer(timeInterval: 1.0 / 60.0, target: self, selector: #selector(tickWidths), userInfo: nil, repeats: true)
        widthTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    @objc private func tickWidths() {
        let shrinking = targetLeftW < displayLeftW || targetRightW < displayRightW
        let k: CGFloat = shrinking ? 0.30 : 0.34
        displayLeftW += (targetLeftW - displayLeftW) * k
        displayRightW += (targetRightW - displayRightW) * k
        if abs(targetLeftW - displayLeftW) < 0.35 { displayLeftW = targetLeftW }
        if abs(targetRightW - displayRightW) < 0.35 { displayRightW = targetRightW }
        needsDisplay = true
        if displayLeftW == targetLeftW && displayRightW == targetRightW {
            widthTimer?.invalidate()
            widthTimer = nil
        }
    }

    deinit { widthTimer?.invalidate() }

    private let black = NSColor.black
    private let radius: CGFloat = 10.5
    private lazy var leftShoulderImage: NSImage? = Bundle.main.url(forResource: "shoulder-left", withExtension: "png").flatMap { NSImage(contentsOf: $0) }
    private lazy var rightShoulderImage: NSImage? = Bundle.main.url(forResource: "shoulder-right", withExtension: "png").flatMap { NSImage(contentsOf: $0) }

    override func draw(_ dirtyRect: NSRect) {
        guard !isOpen else { return }
        let top = bounds.maxY
        let baseLeft = ((bounds.width - notchWidth)).rounded() / 2
        let baseRight = baseLeft + notchWidth
        let density = window?.backingScaleFactor ?? 2
        func snap(_ value: CGFloat) -> CGFloat { (value * density).rounded() / density }   // 对齐到像素
        black.setFill()

        // 镜头那一块本来就是黑的，只画两侧
        // left wing, outside the camera
        if displayLeftW > 1 {
            let join = baseLeft + radius
            let extra = displayLeftW > 1 ? 14 * min(1, displayLeftW / 40) : 0
            let wingLeft = snap(join - displayLeftW - extra)
            let wing = NSBezierPath()
            wing.move(to: NSPoint(x: wingLeft, y: top))
            wing.line(to: NSPoint(x: join, y: top))
            wing.line(to: NSPoint(x: join, y: top - notchHeight))
            wing.line(to: NSPoint(x: wingLeft + radius, y: top - notchHeight))
            wing.curve(to: NSPoint(x: wingLeft, y: top - notchHeight + radius),
                       controlPoint1: NSPoint(x: wingLeft + 3, y: top - notchHeight),
                       controlPoint2: NSPoint(x: wingLeft, y: top - notchHeight + 3))
            wing.line(to: NSPoint(x: wingLeft, y: top))
            wing.close()
            wing.fill()
            if let img = leftShoulderImage {
                NSGraphicsContext.current?.imageInterpolation = .high
                img.draw(in: NSRect(x: wingLeft - 10, y: top - 10, width: 10, height: 10),
                         from: .zero, operation: .sourceOver, fraction: 1)
            }
        }

        // right wing
        if displayRightW > 1 {
            let join = baseRight - radius
            let extra = displayRightW > 1 ? 14 * min(1, displayRightW / 40) : 0
            let wingRight = snap(join + displayRightW + extra)
            let wing = NSBezierPath()
            wing.move(to: NSPoint(x: wingRight, y: top))
            wing.line(to: NSPoint(x: join, y: top))
            wing.line(to: NSPoint(x: join, y: top - notchHeight))
            wing.line(to: NSPoint(x: wingRight - radius, y: top - notchHeight))
            wing.curve(to: NSPoint(x: wingRight, y: top - notchHeight + radius),
                       controlPoint1: NSPoint(x: wingRight - 3, y: top - notchHeight),
                       controlPoint2: NSPoint(x: wingRight, y: top - notchHeight + 3))
            wing.line(to: NSPoint(x: wingRight, y: top))
            wing.close()
            wing.fill()
            if let img = rightShoulderImage {
                NSGraphicsContext.current?.imageInterpolation = .high
                img.draw(in: NSRect(x: wingRight, y: top - 10, width: 10, height: 10),
                         from: .zero, operation: .sourceOver, fraction: 1)
            }
        }
    }
}

fileprivate struct VaultDocument {
    let id: String
    let relPath: String
    let title: String
    let folder: String
    let content: String
    let tags: [String]
    let updatedAt: Date
}

final class CompactSpinnerView: NSView {
    private let track = CAShapeLayer()
    private let arc = CAShapeLayer()
    private var spinning = false
    private var lastSize = NSSize.zero

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.masksToBounds = false
        track.fillColor = nil
        track.strokeColor = NSColor(calibratedRed: 0.77, green: 0.71, blue: 0.99, alpha: 0.18).cgColor
        track.lineWidth = 1.8
        arc.fillColor = nil
        arc.strokeColor = NSColor(calibratedRed: 0.96, green: 0.94, blue: 1.0, alpha: 1.0).cgColor
        arc.lineWidth = 1.8
        arc.lineCap = .round
        arc.strokeStart = 0
        arc.strokeEnd = 0.28
        layer?.actions = ["position": NSNull(), "bounds": NSNull(), "contents": NSNull(), "sublayers": NSNull()]
        layer?.addSublayer(track)
        layer?.addSublayer(arc)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func setDark(_ dark: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        track.strokeColor = NSColor(calibratedWhite: dark ? 0 : 1, alpha: 0.2).cgColor
        arc.strokeColor = NSColor(calibratedWhite: dark ? 0 : 1, alpha: dark ? 0.78 : 0.95).cgColor
        CATransaction.commit()
    }

    /// Place without touching layer geometry unless the pixel rect actually changed.
    func place(_ rect: NSRect) {
        let snapped = NSRect(x: rect.minX.rounded(),
                             y: rect.minY.rounded(),
                             width: max(1, rect.width.rounded()),
                             height: max(1, rect.height.rounded()))
        // A 1pt subpixel wiggle from text layout must not move the spinning layer.
        guard abs(snapped.minX - frame.minX) >= 1.5 || abs(snapped.minY - frame.minY) >= 1.5
            || abs(snapped.width - frame.width) >= 1.5 || abs(snapped.height - frame.height) >= 1.5 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        frame = snapped
        CATransaction.commit()
        needsLayout = true
    }

    override func layout() {
        super.layout()
        let b = bounds
        guard b.width > 0, b.height > 0 else { return }
        guard b.size != lastSize else { return }
        lastSize = b.size
        let rect = b.insetBy(dx: 2.0, dy: 2.0)
        let path = CGPath(ellipseIn: rect, transform: nil)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        track.bounds = b
        arc.bounds = b
        track.position = CGPoint(x: b.midX, y: b.midY)
        arc.position = CGPoint(x: b.midX, y: b.midY)
        track.path = path
        arc.path = path
        CATransaction.commit()
    }

    func setSpinning(_ on: Bool) {
        guard spinning != on else { return }
        spinning = on
        if on {
            let animation = CABasicAnimation(keyPath: "transform.rotation.z")
            animation.fromValue = 0
            animation.toValue = -Double.pi * 2
            animation.duration = 0.9
            animation.repeatCount = .infinity
            animation.timingFunction = CAMediaTimingFunction(name: .linear)
            animation.isRemovedOnCompletion = false
            arc.add(animation, forKey: "spin")
        } else {
            arc.removeAnimation(forKey: "spin")
        }
    }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate, WKScriptMessageHandler, WKNavigationDelegate, WKUIDelegate, CLLocationManagerDelegate {
    var window: IslandWindow!
    var webView: WKWebView!
    var compactShape: CompactShapeView!
    var nativeSpinner: CompactSpinnerView!
    var statusItem: NSStatusItem!
    var bridge: BridgeServer?
    var latestDshJSON = ""
    private var lastDshState: [String: Any] = [:]
    private var nativeWalletRows: [[String: Any]]?
    private var nativeBonusRows: [[String: Any]]?
    private var balanceFetching = false
    private var balanceFetchAttempt: TimeInterval = 0
    private var dshBalanceTimer: Timer?
    let eventStore = EKEventStore()
    var calendarGranted = false
    var remindersGranted = false
    var calendarRequested = false
    var calendarTimer: Timer?
    /// 所有日历和提醒的读写都在这条队列上，不占用界面线程
    private let calendarQueue = DispatchQueue(label: "aster.calendar", qos: .userInitiated)
    private var calendarRefreshItem: DispatchWorkItem?
    private var lastPageCrash: CFTimeInterval = 0
    fileprivate var vaultDocs: [VaultDocument] = []
    fileprivate var vaultBacklinks: [String: [String]] = [:]
    fileprivate var vaultAttachments: [[String: String]] = []
    fileprivate var vaultPath: URL?
    var vaultTimer: Timer?
    /// 电脑状态：在后台取样，而且只在首页展开时才取
    private let statsQueue = DispatchQueue(label: "aster.stats", qos: .utility)
    private var statsTimer: DispatchSourceTimer?
    private let vaultPathKey = "Aster.obsidianVaultPath"
    private var lastCPU: (user: UInt64, system: UInt64, idle: UInt64, nice: UInt64)?
    private var lastNet: (up: UInt64, down: UInt64, time: Date)?
    private var diskRowsCache: [[String: Any]] = []
    private var diskRowsCacheAt = Date.distantPast
    private var diskRowsCacheVolumeCount = 0
    private var weatherTimer: Timer?
    private var weatherFetching = false
    private var weatherRetry: Timer?
    private var weatherRetryCount = 0
    private var latestWeatherJSON: String?
    private let locationManager = CLLocationManager()
    private var pendingLocationRequest = false
    var launchAtLoginItem: NSMenuItem?
    var visibilityItem: NSMenuItem?
    private let selectedCalendarsKey = "Aster.selectedEventCalendars"
    private let selectedRemindersKey = "Aster.selectedReminderLists"
    private let syncRangeKey = "Aster.syncRangeDays"
    private let includeUndatedKey = "Aster.includeUndatedReminders"

    var isOpen = false
    var previewing = false
    private let activityQueue = DispatchQueue(label: "aster.activity", qos: .utility)
    private var claudeActivityTimer: DispatchSourceTimer?
    private var claudeActivityStamp: TimeInterval = 0
    /// 每个来源各记各的：上次改动的时间，和读到的会话
    private var activitySources: [String: (stamp: TimeInterval, sessions: [[String: Any]])] = [:]
    private lazy var activityPaths = [Links.support + "/claude-activity.jsonl", Links.codexLog]
    private var claudeActivityBusy = false
    var settingsOpen = false
    var compactExt = false
    var currentView = "home"
    var locked = false
    var hoverStart: CFTimeInterval?
    var previewHideStart: CFTimeInterval?
    var outsideStart: CFTimeInterval?
    var suppressCloseUntil: CFTimeInterval = 0
    var hoverTimer: Timer?
    private var hoverInterval: TimeInterval = 0

    // 由 NSScreen 的 notch 安全区动态计算
    var notchWidth: CGFloat = 179
    var notchHeight: CGFloat = 32
    var hasDetectedNotch = false
    /// 窗口顶部离屏幕顶部的距离：始终贴着屏幕顶部
    var topInset: CGFloat = 0
    /// 当前所在屏幕的编号（NSScreenNumber）
    var placedScreenID: UInt32 = 0

    let openWidth: CGFloat = 820
    /// 展开后面板有多高，由页面告诉这里
    var openHeight: CGFloat = 630
    /// 收起时，岛的左右边缘离镜头中线（或屏幕中线）多远，由页面告诉这里
    var reachLeft: CGFloat = 90
    var reachRight: CGFloat = 90
    /// 这块屏幕的样子：auto 自动，cam 镜头两边，bar 菜单栏里
    var screenShape = "auto"
    /// 系统给出了镜头的准确位置
    var cameraReported = false
    /// 镜头的中线；没有镜头时就是屏幕中线
    var centerX: CGFloat = 0
    /// 这块屏幕的菜单栏现在看不到（别的应用全屏，或设成了自动隐藏）
    var menuBarAway = false
    private var menuBarMisses = 0
    private var menuBarCheckedAt: CFTimeInterval = 0
    /// 菜单栏上的字是深色的（浅色壁纸）
    var menuBarIsLight = false
    private var appearanceWatch: NSKeyValueObservation?
    private var locationAskedAt: CFTimeInterval = 0
    private var locationQuiet = false
    private var weatherAgain = false
    /// 输入框里有刚打、还没发出去的字，由页面告诉这里
    var typing = false
    private var restingAt = CGPoint.zero
    private var restingSince: CFTimeInterval = 0
    private var activityFast = true

    func applicationDidFinishLaunching(_ notification: Notification) {
        try? FileManager.default.removeItem(atPath: "/tmp/aster-calendar.log")   // 旧版把日程标题写在这里，清掉
        guard isOnlyInstance() else { NSApp.terminate(nil); return }
        if let cached = UserDefaults.standard.string(forKey: "Aster.weatherPayload"),
           let data = cached.data(using: .utf8),
           let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let cachedDate = object["date"] as? String,
           cachedDate == Self.weatherDateString() {
            latestWeatherJSON = cached
        }
        NSApp.setActivationPolicy(.accessory)
        setupStatusItem()
        setupWindow()
        setupMouseTracking()
        NotificationCenter.default.addObserver(self, selector: #selector(screensChanged),
                                               name: NSApplication.didChangeScreenParametersNotification, object: nil)
        if usesDSH { setupBridge() }
        setupClaudeActivity()
        repairLaunchAgent()
        linkQueue.async { [weak self] in
            Links.refresh()
            self?.pushLinks()
        }
        observeSystem()
        watchMenuBarAppearance()
        checkMenuBarSoon()
    }

    /// 应用已经在运行时又双击了一次图标：直接展开给你看
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        openHome()
        return false
    }

    private func isOnlyInstance() -> Bool {
        guard let id = Bundle.main.bundleIdentifier else { return true }
        for _ in 0..<12 {
            let others = NSRunningApplication.runningApplications(withBundleIdentifier: id)
                .filter { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier && !$0.isTerminated }
            if others.isEmpty { return true }
            Thread.sleep(forTimeInterval: 0.2)   // 更新时旧的那个可能正在退出
        }
        return false
    }

    private func observeSystem() {
        let center = NotificationCenter.default
        center.addObserver(forName: .NSCalendarDayChanged, object: nil, queue: .main) { [weak self] _ in
            self?.callPage("__asterNewDay")
            self?.pushCalendarData()
            self?.fetchWeather()
        }
        center.addObserver(forName: .EKEventStoreChanged, object: eventStore, queue: .main) { [weak self] _ in
            self?.refreshCalendarSoon()
        }
        let workspace = NSWorkspace.shared.notificationCenter
        workspace.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.checkMenuBarSoon()
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
                self?.pushCalendarData()
                self?.refreshLocation()
                self?.fetchWeather()
            }
        }
        for name in [NSWorkspace.activeSpaceDidChangeNotification, NSWorkspace.didActivateApplicationNotification] {
            workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in self?.checkMenuBarSoon() }
        }
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification] {
            workspace.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.statsQueue.async { self?.diskRowsCacheAt = .distantPast }
            }
        }
    }

    /// 装了 DeepSeek Harness 才开本机桥接，没装就不监听端口
    private var usesDSH: Bool {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.deepseek.dsh") != nil
            || FileManager.default.fileExists(atPath: Links.dshFolder)
    }

    // MARK: - Aster bridge

    func setupBridge() {
        guard bridge == nil else { return }
        let server = BridgeServer()
        server.onState = { [weak self] state in
            self?.applyDshState(state)
        }
        server.start(port: 8787)
        bridge = server
    }

    func applyDshState(_ state: [String: Any]) {
        lastDshState = state
        var merged = state
        mergeNativeBalance(into: &merged)
        guard let json = SafeJSON.text(merged) else { return }
        latestDshJSON = json
        pushDshState()
        if let account = state["account"] as? [String: Any],
           account["signedIn"] as? Bool == true,
           (account["wallets"] as? [Any])?.isEmpty != false {
            fetchNativeBalance()
        }
    }

    private func mergeNativeBalance(into state: inout [String: Any]) {
        guard let rows = nativeWalletRows else { return }
        guard var account = state["account"] as? [String: Any],
              account["signedIn"] as? Bool == true else { return }
        account["wallets"] = rows
        account["bonusWallets"] = nativeBonusRows ?? []
        state["account"] = account
    }

    private func fetchNativeBalance() {
        guard usesDSH, !balanceFetching else { return }
        let now = Date().timeIntervalSince1970
        guard now - balanceFetchAttempt > 25 else { return }
        balanceFetchAttempt = now
        let path = NSHomeDirectory() + "/.dsh/.credentials.yaml"
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return }
        let pattern = #"deepseek-account-platform/default:[\s\S]*?token:\s*([^\s]+)[\s\S]*?issuer:\s*([^\s]+)"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let tokenRange = Range(match.range(at: 1), in: text),
              let issuerRange = Range(match.range(at: 2), in: text) else {
            calendarLog("native balance: credentials unavailable")
            return
        }
        let token = String(text[tokenRange]).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
        let issuer = String(text[issuerRange]).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
        guard let url = URL(string: issuer.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/api/v0/users/get_user_summary") else { return }
        var request = URLRequest(url: url)
        request.timeoutInterval = 12
        request.setValue(token, forHTTPHeaderField: "x-dsh-auth-token")
        request.setValue("application/json", forHTTPHeaderField: "accept")
        balanceFetching = true
        URLSession.shared.dataTask(with: request) { [weak self] data, response, error in
            guard let self else { return }
            DispatchQueue.main.async {
                self.balanceFetching = false
                guard error == nil, let data,
                      let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let payload = root["data"] as? [String: Any],
                      let biz = payload["biz_data"] as? [String: Any] else {
                    self.calendarLog("native balance fetch failed: \(error?.localizedDescription ?? "bad response")")
                    return
                }
                let normal = biz["normal_wallets"] as? [[String: Any]] ?? []
                let bonus = biz["bonus_wallets"] as? [[String: Any]] ?? []
                guard !normal.isEmpty || !bonus.isEmpty else { return }
                self.nativeWalletRows = normal
                self.nativeBonusRows = bonus
                self.calendarLog("native balance ok wallets=\(normal.count)")
                if !self.lastDshState.isEmpty {
                    self.applyDshState(self.lastDshState)
                }
            }
        }.resume()
    }

    func pushDshState() {
        guard !latestDshJSON.isEmpty, webView != nil else { return }
        let base64 = Data(latestDshJSON.utf8).base64EncodedString()
        let js = "window.__asterApplyDshState && window.__asterApplyDshState(JSON.parse(new TextDecoder().decode(Uint8Array.from(atob('\(base64)'), c => c.charCodeAt(0)))));"
        webView?.evaluateJavaScript(js, completionHandler: nil)
    }

    // MARK: - Menu bar

    /// 菜单栏图标：和应用图标同一个形状，∞ 形的莫比乌斯带。
    /// 矢量绘制的模板图，任何分辨率都清晰，并随菜单栏深浅自动变色。
    static func makeStatusIcon() -> NSImage {
        typealias V = (x: Double, y: Double, z: Double)
        let width = 22.0, height = 16.0, pad = 1.0
        let steps = 240, half = 0.14, phase = 1.7, yaw = 0.2, pitch = -0.36
        let line = 1.3, gap = 1.0

        func curve(_ u: Double) -> V {
            let s = sin(u), q = 1 / (1 + s * s)
            return (1.34 * cos(u) * q, 1.62 * s * cos(u) * q, 0.30 * s)
        }
        func turn(_ v: V) -> V {
            let c = cos(pitch), s = sin(pitch), c2 = cos(yaw), s2 = sin(yaw)
            let y = v.y * c - v.z * s, z = v.y * s + v.z * c
            return (v.x * c2 + z * s2, y, -v.x * s2 + z * c2)
        }
        var a: [V] = [], b: [V] = []
        for i in 0...steps {
            let u = 2 * Double.pi * Double(i) / Double(steps)
            let c = curve(u), p = curve(u + 0.01), n = curve(u - 0.01)
            let dx = p.x - n.x, dy = p.y - n.y, dz = p.z - n.z
            let l = sqrt(dx * dx + dy * dy + dz * dz)
            let d: V = (dx / l, dy / l, dz / l)
            let bl = max(1e-9, sqrt(d.x * d.x + d.y * d.y))
            let side: V = (d.y / bl, -d.x / bl, 0)
            let up: V = (side.y * d.z, -side.x * d.z, side.x * d.y - side.y * d.x)
            let ch = cos(u / 2 + phase) * half, sh = sin(u / 2 + phase) * half
            let w: V = (side.x * ch + up.x * sh, side.y * ch + up.y * sh, up.z * sh)
            a.append(turn((c.x + w.x, c.y + w.y, c.z + w.z)))
            b.append(turn((c.x - w.x, c.y - w.y, c.z - w.z)))
        }
        let xs = (a + b).map { $0.x }, ys = (a + b).map { $0.y }
        let minX = xs.min() ?? -1, maxX = xs.max() ?? 1, minY = ys.min() ?? -1, maxY = ys.max() ?? 1
        let scale = (width - 2 * pad) / (maxX - minX)
        func place(_ v: V) -> NSPoint {
            NSPoint(x: width / 2 + (v.x - (minX + maxX) / 2) * scale, y: height / 2 + (v.y - (minY + maxY) / 2) * scale)
        }
        let pa = a.map(place), pb = b.map(place)
        // 两股在中间交叉：离得远的在下，近的在上
        let q1 = steps / 4, q3 = steps * 3 / 4
        let firstIsBack = a[q1].z + b[q1].z < a[q3].z + b[q3].z
        let back = firstIsBack ? q1 : q3, front = firstIsBack ? q3 : q1, reach = steps / 6

        // 绕过一圈后两条边互换，所以序号超出一圈时要交换着取
        func edge(_ k: Int, _ other: Bool) -> NSPoint {
            let lap = Int((Double(k) / Double(steps)).rounded(.down))
            return (lap % 2 == 0) != other ? pa[k - lap * steps] : pb[k - lap * steps]
        }
        func strand(_ from: Int, _ to: Int, _ thickness: Double) {
            let path = NSBezierPath()
            path.lineJoinStyle = .round
            path.lineWidth = CGFloat(thickness)
            path.move(to: edge(from, false))
            for k in (from + 1)...to { path.line(to: edge(k, false)) }
            for k in stride(from: to, through: from, by: -1) { path.line(to: edge(k, true)) }
            path.close()
            path.fill()
            path.stroke()
        }
        let image = NSImage(size: NSSize(width: width, height: height), flipped: false) { _ in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            ctx.beginTransparencyLayer(auxiliaryInfo: nil)
            NSColor.black.set()
            strand(back - reach, back + reach, line)
            ctx.saveGState()
            ctx.setBlendMode(.clear)                       // 上面那股两侧留一道缝，看得出谁压着谁
            strand(front - reach, front + reach, line + 2 * gap)
            ctx.restoreGState()
            strand(back + reach, back + steps - reach, line)
            ctx.endTransparencyLayer()
            return true
        }
        image.isTemplate = true
        return image
    }

    func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.title = ""
            button.image = AppDelegate.makeStatusIcon()
            button.imagePosition = .imageLeading
            button.setAccessibilityLabel("Aster")
            button.font = NSFont.systemFont(ofSize: 11, weight: .medium)
            button.toolTip = "Aster"
        }
        func item(_ title: String, _ action: Selector, _ key: String = "") -> NSMenuItem {
            let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
            item.target = self
            return item
        }
        let menu = NSMenu()
        menu.delegate = self
        menu.addItem(item("展开 Aster", #selector(openHome)))
        menu.addItem(item("设置…", #selector(openSettings), ","))
        if usesDSH { menu.addItem(item("打开 DeepSeek Harness", #selector(openChat))) }
        menu.addItem(.separator())
        let launchItem = item("登录时启动", #selector(toggleLaunchAtLogin))
        launchAtLoginItem = launchItem
        menu.addItem(launchItem)
        let visibility = item("隐藏 Aster", #selector(toggleVisibility))
        visibilityItem = visibility
        menu.addItem(visibility)
        let tools = NSMenu()
        tools.addItem(item("重新同步日历和提醒", #selector(requestCalendarPermission)))
        tools.addItem(item("补上未来 7 天的开始提醒", #selector(backfillCalendarAlarms)))
        tools.addItem(item("清理今天的重复日程…", #selector(dedupeTodayEvents)))
        tools.addItem(.separator())
        tools.addItem(item("权限状态…", #selector(showPermissionStatus)))
        tools.addItem(item("重新载入界面", #selector(reload)))
        let toolsItem = NSMenuItem(title: "工具", action: nil, keyEquivalent: "")
        toolsItem.submenu = tools
        menu.addItem(toolsItem)
        menu.addItem(.separator())
        menu.addItem(item("退出 Aster", #selector(quit), "q"))
        statusItem.menu = menu
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        launchAtLoginItem?.state = launchAtLoginEnabled ? .on : .off
        visibilityItem?.title = window?.isVisible == true ? "隐藏 Aster" : "显示 Aster"
    }

    @objc func openSettings() {
        presentIsland(view: "settings")
    }

    // MARK: - Login item & permissions

    private var launchAgentURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/com.aster.island.plist")
    }

    private var launchAtLoginEnabled: Bool {
        FileManager.default.fileExists(atPath: launchAgentURL.path)
    }

    /// 应用被挪动或重装后，让「登录时启动」仍然指向现在这一份
    private func repairLaunchAgent() {
        guard launchAtLoginEnabled, let executable = Bundle.main.executablePath,
              let data = try? Data(contentsOf: launchAgentURL),
              let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any],
              (plist["ProgramArguments"] as? [String])?.first != executable,
              executable.hasPrefix("/Applications/") || executable.hasPrefix(NSHomeDirectory() + "/Applications/") else { return }
        setLaunchAtLogin(true)
    }

    @objc func toggleLaunchAtLogin() {
        setLaunchAtLogin(!launchAtLoginEnabled)
    }

    func setLaunchAtLogin(_ enabled: Bool) {
        let fm = FileManager.default
        do {
            if enabled {
                try fm.createDirectory(at: launchAgentURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                guard let executable = Bundle.main.executablePath else { return }
                let plist: [String: Any] = [
                    "Label": "com.aster.island",
                    "ProgramArguments": [executable],
                    "RunAtLoad": true,
                    "ProcessType": "Interactive",
                    "LimitLoadToSessionType": "Aqua",
                ]
                let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
                try data.write(to: launchAgentURL, options: .atomic)
                calendarLog("launch at login enabled \(executable)")
            } else if launchAtLoginEnabled {
                try fm.removeItem(at: launchAgentURL)
                calendarLog("launch at login disabled")
            }
            launchAtLoginItem?.state = launchAtLoginEnabled ? .on : .off
            pushPreferences()
        } catch {
            calendarLog("launch at login failed \(error.localizedDescription)")
            let alert = NSAlert()
            alert.messageText = "设置登录启动失败"
            alert.informativeText = error.localizedDescription
            alert.runModal()
        }
    }

    private let linkQueue = DispatchQueue(label: "aster.links", qos: .userInitiated)

    private func pushLinks(_ result: [String: Any] = [:]) {
        guard let json = jsonString(["claude": Links.claude(), "codex": Links.codex(), "dsh": Links.dsh(), "result": result]) else { return }
        callPage("__asterLinks", json)
    }

    /// 接上或断开；改别人的设置要读写文件，放到后台做，一次只做一件
    func setLink(_ id: String, _ on: Bool) {
        linkQueue.async { [weak self] in
            do {
                let text = try id == "dsh" ? Links.setDSH(on) : id == "codex" ? Links.setCodex(on) : Links.setClaude(on)
                self?.pushLinks(["ok": true, "text": text])
                if id == "dsh", on { DispatchQueue.main.async { self?.setupBridge() } }
            } catch {
                self?.pushLinks(["ok": false, "text": (error as? Links.Failure)?.text ?? "没有成功，没有改动"])
            }
        }
    }

    func pushPreferences() {
        let eventStatus = EKEventStore.authorizationStatus(for: .event)
        let reminderStatus = EKEventStore.authorizationStatus(for: .reminder)
        let hasManualWeather = UserDefaults.standard.bool(forKey: "Aster.weatherManual")
        let payload: [String: Any] = [
            "launchAtLogin": launchAtLoginEnabled,
            "calendarAuth": calendarAuthLabel(eventStatus),
            "reminderAuth": calendarAuthLabel(reminderStatus),
            "screenAuth": CGPreflightScreenCaptureAccess() ? "已授权" : "未授权",
            "version": Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0",
            "weatherAuto": !hasManualWeather,
            "weatherPrecise": UserDefaults.standard.bool(forKey: "Aster.weatherPrecise"),
            "weatherCity": UserDefaults.standard.string(forKey: "Aster.weatherCity") ?? "",
            "onboardingCompleted": UserDefaults.standard.bool(forKey: "Aster.onboardingCompleted"),
            "notchWidth": Int(notchWidth),
            "hasNotch": hasDetectedNotch,
            "notchHeight": Double(notchHeight),
            "notchManual": hasDetectedNotch && notchWidthIsManual,
            "screenShape": screenShape,
            "shapeChoice": CGDisplayIsBuiltin(placedScreenID) != 0 && !cameraReported,
            "screenMode": UserDefaults.standard.string(forKey: "Aster.screenMode") ?? "follow",
            "startReminders": startRemindersEnabled,
            "hasDSH": usesDSH,
        ]
        guard let json = jsonString(payload) else { return }
        callPage("__asterPreferences", json)
    }


    func findNodeBinary() -> String? {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        let candidates = ["/opt/homebrew/bin/node", "/usr/local/bin/node", "/usr/bin/node"]
        for c in candidates where fm.isExecutableFile(atPath: c) { return c }
        let dshRoots = home.appendingPathComponent(".dsh/dsh-runtimes")
        if let en = fm.enumerator(at: dshRoots, includingPropertiesForKeys: nil) {
            for case let u as URL in en {
                if u.path.hasSuffix("/dependencies/node/bin/node") && fm.isExecutableFile(atPath: u.path) { return u.path }
            }
        }
        return nil
    }

    let dshKbSearchJS = #"""
const fs = require('fs');
const zlib = require('zlib');
const path = require('path');
const query = String(process.argv[2] || '').toLowerCase();
const root = process.argv[3] || '';
if (!query || !root) { process.stdout.write('[]'); process.exit(0); }

function walk(dir, out) {
  let ents;
  try { ents = fs.readdirSync(dir, { withFileTypes: true }); } catch { return out; }
  for (const e of ents) {
    const p = path.join(dir, e.name);
    if (e.isDirectory()) walk(p, out);
    else if (e.isFile() && (e.name.endsWith('.zstd') || e.name.endsWith('.jsonl'))) out.push(p);
  }
  return out;
}
function textOf(o) {
  if (!o || typeof o !== 'object') return '';
  if (o.type === 'user/message') {
    const c = o.data && o.data.content;
    if (typeof c === 'string') return c;
    if (Array.isArray(c)) return c.filter(x => x && x.type === 'text' && x.text).map(x => x.text).join('\n');
  }
  if (o.type === 'assistant/message') {
    const m = o.data && o.data.message;
    const c = m && m.content;
    if (Array.isArray(c)) return c.filter(x => x && x.type === 'text' && x.text).map(x => x.text).join('\n');
    if (typeof c === 'string') return c;
  }
  return '';
}
function snippetFor(text, q) {
  const i = text.toLowerCase().indexOf(q);
  if (i < 0) return '';
  const a = Math.max(0, i - 70), b = Math.min(text.length, i + q.length + 180);
  return text.slice(a, b).replace(/\s+/g, ' ').trim();
}

const files = walk(root, []);
const out = [];
for (const file of files) {
  if (out.length >= 20) break;
  let text;
  try {
    const buf = fs.readFileSync(file);
    text = (file.endsWith('.zstd') ? zlib.zstdDecompressSync(buf) : buf).toString('utf8');
  } catch { continue; }
  let title = '', model = '', when = 0, found = null;
  const lines = text.split('\n');
  for (let i = 0; i < lines.length; i++) {
    const line = lines[i];
    if (!line) continue;
    let o;
    try { o = JSON.parse(line); } catch { continue; }
    if (o.type === 'session/title' && o.data && o.data.title && !title) title = String(o.data.title);
    if (o.type === 'request/header' && o.data && o.data.header && o.data.header.config && o.data.header.config.model) model = String(o.data.header.config.model);
    if (!when && (o.createdAt || o.time)) when = Number(o.createdAt || o.time) || 0;
    const t = textOf(o);
    if (t && t.toLowerCase().includes(query)) { found = snippetFor(t, query); if (found) break; }
  }
  if (!found) continue;
  if (!title) title = path.basename(path.dirname(file));
  if (title.length > 60) title = title.slice(0, 60);
  out.push({
    source: 'DSH', title, snippet: found, path: file, id: file,
    date: when ? new Date(when).toISOString() : '', model
  });
}
process.stdout.write(JSON.stringify(out));
"""#

    func dshKbSearch(_ query: String) -> [[String: Any]] {
        guard let node = findNodeBinary() else { return [] }
        let root = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".dsh/sessions").path
        let p = Process()
        p.executableURL = URL(fileURLWithPath: node)
        p.arguments = ["-e", dshKbSearchJS, query, root]
        let outPipe = Pipe()
        p.standardOutput = outPipe
        p.standardError = FileHandle.nullDevice
        do { try p.run() } catch { return [] }
        let data = outPipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0,
              let arr = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return [] }
        return arr
    }

    // MARK: - Usage (real provider data only)

    func pushUsage(_ payload: [String: Any]) {
        guard let json = jsonString(payload) else { return }
        callPage("__asterUsage", json)
    }

    func handleUsageGet() {
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self else { return }
            var out: [String: Any] = [:]
            // Claude Code 的状态栏脚本会把官方给出的额度写在这里
            let ccPath = NSHomeDirectory() + "/Library/Application Support/Aster/claude-rate-limits.json"
            if let data = FileManager.default.contents(atPath: ccPath),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let rl = obj["rate_limits"] as? [String: Any] {
                var cc: [String: Any] = [:]
                for k in ["five_hour", "seven_day"] {
                    if let w = rl[k] as? [String: Any] {
                        cc[k] = ["used": w["used_percentage"] as? Double ?? 0, "resets": w["resets_at"] as? Double ?? 0]
                    }
                }
                if !cc.isEmpty { out["claudeCode"] = cc }
            }
            if self.hasAIKey("deepseek"), let key = self.loadAIKey("deepseek", quiet: true), !key.isEmpty,
               let url = URL(string: "https://api.deepseek.com/user/balance") {
                var req = URLRequest(url: url)
                req.timeoutInterval = 15
                req.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
                let gate = DispatchSemaphore(value: 0)
                var balance: [String: Any]?
                URLSession.shared.dataTask(with: req) { data, resp, _ in
                    defer { gate.signal() }
                    guard (resp as? HTTPURLResponse)?.statusCode == 200, let data,
                          let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                          let all = obj["balance_infos"] as? [[String: Any]],
                          let first = all.first(where: { (Double($0["total_balance"] as? String ?? "") ?? 0) > 0 }) ?? all.first,
                          let total = first["total_balance"] as? String, !total.isEmpty else { return }
                    balance = ["balance": total, "currency": first["currency"] as? String ?? "", "available": obj["is_available"] as? Bool ?? false]
                }.resume()
                gate.wait()
                if let balance { out["deepseek"] = balance } else { out["deepseekFailed"] = true }
            }
            out["updatedAt"] = Date().timeIntervalSince1970 * 1000
            self.pushUsage(out)
        }
    }

    // MARK: - AI chat (user-provided key, no DSH required)

    func sendAIChatResult(_ payload: [String: Any]) {
        guard let json = jsonString(payload) else { return }
        callPage("__asterAIChat", json)
    }

    /// 各家的默认模型。用户在设置里填了模型名就用用户的。
    static let defaultModels = ["deepseek": "deepseek-flash", "openai": "gpt-6.2-sol",
                                "anthropic": "claude-sonnet-5-6", "gemini": "gemini-3.8-flash"]

    /// 自定义接口：必须是 https；本机上跑的模型允许用 http
    private func customBase(_ raw: Any?) -> String? {
        var base = (raw as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        while base.hasSuffix("/") { base.removeLast() }
        guard let url = URL(string: base), let scheme = url.scheme?.lowercased(), let host = url.host?.lowercased() else { return nil }
        let local = host == "localhost" || host == "127.0.0.1" || host.hasSuffix(".local")
        return scheme == "https" || (scheme == "http" && local) ? base : nil
    }

    private func networkCode(_ error: Error?) -> String {
        guard let code = (error as? URLError)?.code else { return error == nil ? "http" : "network" }
        switch code {
        case .timedOut: return "timeout"
        case .notConnectedToInternet, .dataNotAllowed: return "offline"
        case .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed: return "unreachable"
        default: return "network"
        }
    }

    private func serviceMessage(_ object: [String: Any]?) -> String {
        if let error = object?["error"] as? [String: Any], let text = error["message"] as? String { return String(text.prefix(200)) }
        if let text = object?["error"] as? String { return String(text.prefix(200)) }
        if let text = object?["message"] as? String { return String(text.prefix(200)) }
        return ""
    }

    /// 读取 Key；返回 nil 表示不能继续，原因放在 reason 里
    private func usableKey(_ provider: String, typed: String = "", base: String?) -> (key: String, reason: String?) {
        if !typed.isEmpty { return (typed, nil) }
        if let key = loadAIKey(provider), !key.isEmpty { return (key, nil) }
        if provider == "custom", let base, base.hasPrefix("http://") { return ("", nil) }
        return ("", hasAIKey(provider) ? "key-locked" : "no-key")
    }

    func performAIChat(_ body: [String: Any]) {
        let id = body["id"] as? String ?? ""
        let provider = body["provider"] as? String ?? "deepseek"
        func fail(_ code: String) {
            sendAIChatResult(["id": id, "ok": false, "text": "", "status": 0, "error": code, "detail": ""])
        }
        let base = provider == "custom" ? customBase(body["baseUrl"]) : nil
        if provider == "custom" && base == nil { fail("bad-base"); return }
        let (key, reason) = usableKey(provider, base: base)
        if let reason { fail(reason); return }
        let typed = (body["model"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let model = typed.isEmpty ? (Self.defaultModels[provider] ?? "") : typed
        if model.isEmpty { fail("no-model"); return }
        let system = body["system"] as? String ?? ""
        let turns: [[String: String]] = (body["messages"] as? [[String: Any]] ?? []).compactMap { turn in
            guard let text = turn["content"] as? String, !text.isEmpty else { return nil }
            return ["role": (turn["role"] as? String) == "assistant" ? "assistant" : "user", "content": text]
        }
        guard !turns.isEmpty else { fail("empty"); return }

        var urlString = ""
        var headers: [String: String] = ["Content-Type": "application/json"]
        var payload: [String: Any] = ["model": model, "messages": [["role": "system", "content": system]] + turns]
        switch provider {
        case "anthropic":
            urlString = "https://api.anthropic.com/v1/messages"
            headers["x-api-key"] = key
            headers["anthropic-version"] = "2023-06-01"
            payload = ["model": model, "max_tokens": 4096, "system": system, "messages": turns]
        case "gemini":
            let name = model.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? model
            urlString = "https://generativelanguage.googleapis.com/v1beta/models/\(name):generateContent"
            headers["x-goog-api-key"] = key
            let contents: [[String: Any]] = turns.map { turn in
                ["role": turn["role"] == "assistant" ? "model" : "user", "parts": [["text": turn["content"] ?? ""]]]
            }
            payload = ["systemInstruction": ["parts": [["text": system]]], "contents": contents,
                       "generationConfig": ["responseMimeType": "application/json"]]
        case "custom":
            urlString = (base ?? "") + "/chat/completions"
            if !key.isEmpty { headers["Authorization"] = "Bearer " + key }
        case "openai":
            urlString = "https://api.openai.com/v1/chat/completions"
            headers["Authorization"] = "Bearer " + key
            payload["response_format"] = ["type": "json_object"]
        default:
            urlString = "https://api.deepseek.com/chat/completions"
            headers["Authorization"] = "Bearer " + key
            payload["response_format"] = ["type": "json_object"]
            if !model.contains("reasoner") { payload["thinking"] = ["type": "disabled"] }   // 排日程不需要长时间思考，回得更快
        }
        guard let url = URL(string: urlString) else { fail("bad-base"); return }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = 80
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        req.httpBody = SafeJSON.data(payload)
        URLSession.shared.dataTask(with: req) { [weak self] data, resp, err in
            guard let self else { return }
            let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let object = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            var text = ""
            if provider == "anthropic" {
                text = (object?["content"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }.joined()
            } else if provider == "gemini" {
                let content = (object?["candidates"] as? [[String: Any]])?.first?["content"] as? [String: Any]
                text = (content?["parts"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }.joined()
            } else if let message = (object?["choices"] as? [[String: Any]])?.first?["message"] as? [String: Any] {
                if let content = message["content"] as? String { text = content }
                else if let parts = message["content"] as? [[String: Any]] { text = parts.compactMap { $0["text"] as? String }.joined() }
            }
            let ok = err == nil && (200..<300).contains(status) && !text.isEmpty
            let code = ok ? "" : err != nil ? self.networkCode(err) : (200..<300).contains(status) ? "blank" : "http"
            self.sendAIChatResult(["id": id, "ok": ok, "text": ok ? text : "", "status": status,
                                   "error": code, "detail": ok ? "" : self.serviceMessage(object)])
        }.resume()
    }

    /// 测试连接：用刚填的 Key，没填就用钥匙串里已保存的；同时取回可用的模型名
    func performAITest(_ body: [String: Any]) {
        let id = body["id"] as? String ?? ""
        let provider = body["provider"] as? String ?? "deepseek"
        func reply(_ ok: Bool, _ status: Int, _ error: String, _ detail: String = "", _ models: [String] = []) {
            guard let json = jsonString(["id": id, "ok": ok, "status": status, "error": error, "detail": detail, "models": models]) else { return }
            callPage("__asterAIResponse", json)
        }
        let base = provider == "custom" ? customBase(body["baseUrl"]) : nil
        if provider == "custom" && base == nil { reply(false, 0, "bad-base"); return }
        let typed = (body["key"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let (key, reason) = usableKey(provider, typed: typed, base: base)
        if let reason { reply(false, 0, reason); return }
        let addresses = ["deepseek": "https://api.deepseek.com/models", "openai": "https://api.openai.com/v1/models",
                         "anthropic": "https://api.anthropic.com/v1/models?limit=200",
                         "gemini": "https://generativelanguage.googleapis.com/v1beta/models?pageSize=200"]
        guard let url = URL(string: addresses[provider] ?? (base ?? "") + "/models") else { reply(false, 0, "bad-base"); return }
        var req = URLRequest(url: url)
        req.timeoutInterval = 20
        switch provider {
        case "anthropic":
            req.setValue(key, forHTTPHeaderField: "x-api-key")
            req.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        case "gemini": req.setValue(key, forHTTPHeaderField: "x-goog-api-key")
        default: if !key.isEmpty { req.setValue("Bearer " + key, forHTTPHeaderField: "Authorization") }
        }
        URLSession.shared.dataTask(with: req) { [weak self] data, resp, err in
            guard let self else { return }
            let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let object = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
            let rows = (object?["data"] as? [[String: Any]]) ?? (object?["models"] as? [[String: Any]]) ?? []
            let names = rows.compactMap { ($0["id"] as? String) ?? ($0["name"] as? String)?.replacingOccurrences(of: "models/", with: "") }
            let ok = err == nil && (200..<300).contains(status)
            reply(ok, status, ok ? "" : self.networkCode(err), ok ? "" : self.serviceMessage(object), Array(names.prefix(400)))
        }.resume()
    }

    // MARK: - Local AI knowledge (read-only scan)

    private let localKbFoldersKey = "Aster.localKbFolders"
    private var kbResultPaths: Set<String> = []

    func localKbFolderPaths() -> [String] {
        return UserDefaults.standard.stringArray(forKey: localKbFoldersKey) ?? []
    }

    func localKbBaseDirectories() -> [URL] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return [
            home.appendingPathComponent(".claude/projects"),
            home.appendingPathComponent(".codex/sessions"),
            home.appendingPathComponent(".gemini/tmp"),
        ]
    }

    func localKbFiles() -> [URL] {
        let fm = FileManager.default
        var out: [URL] = []
        var roots = localKbBaseDirectories()
        for path in localKbFolderPaths() { roots.append(URL(fileURLWithPath: path)) }
        var seen: Set<String> = []
        for root in roots {
            guard let en = fm.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey], options: [.skipsHiddenFiles]) else { continue }
            var n = 0
            for case let u as URL in en {
                n += 1
                if n > 3000 { break }
                let ext = u.pathExtension.lowercased()
                if ext != "jsonl" && ext != "md" && ext != "txt" && ext != "markdown" { continue }
                guard let v = try? u.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]), v.isRegularFile == true else { continue }
                if (v.fileSize ?? 0) > 25_000_000 { continue }
                let p = u.path
                if seen.insert(p).inserted { out.append(u) }
                if out.count >= 2500 { break }
            }
            if out.count >= 2500 { break }
        }
        return out
    }

    func localKbSourceLabel(_ url: URL) -> String {
        let p = url.path
        if p.contains("/.claude/") { return "Claude Code" }
        if p.contains("/.codex/") { return "Codex" }
        if p.contains("/.gemini/") { return "Gemini CLI" }
        return "文件夹"
    }

    func localKbText(_ obj: [String: Any]) -> String? {
        guard let msg = obj["message"] as? [String: Any] else { return nil }
        if let c = msg["content"] as? String { return c }
        guard let arr = msg["content"] as? [[String: Any]] else { return nil }
        var parts: [String] = []
        for item in arr {
            if let t = item["text"] as? String, !t.isEmpty { parts.append(t) }
            else if item["type"] as? String == "tool_result" {
                if let c = item["content"] as? String { parts.append(c) }
                else if let sub = item["content"] as? [[String: Any]] {
                    for x in sub { if let t = x["text"] as? String { parts.append(t) } }
                }
            }
        }
        if parts.isEmpty { return nil }
        return parts.joined(separator: "\n")
    }

    func localKbSnippet(_ text: String, query: String) -> String? {
        guard let r = text.range(of: query, options: .caseInsensitive) else { return nil }
        let a = text.index(r.lowerBound, offsetBy: -70, limitedBy: text.startIndex) ?? text.startIndex
        let b = text.index(r.upperBound, offsetBy: 180, limitedBy: text.endIndex) ?? text.endIndex
        return String(text[a..<b]).replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func pushLocalKb(_ payload: [String: Any]) {
        guard let json = jsonString(payload) else { return }
        callPage("__asterLocalKb", json)
    }

    func pushLocalKbSources() {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser
        func count(_ url: URL, exts: Set<String>) -> Int {
            guard let en = fm.enumerator(at: url, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles]) else { return 0 }
            var n = 0
            for case let u as URL in en {
                if exts.contains(u.pathExtension.lowercased()) { n += 1 }
                if n > 5000 { break }
            }
            return n
        }
        let claude = count(home.appendingPathComponent(".claude/projects"), exts: ["jsonl"])
        let codex = count(home.appendingPathComponent(".codex/sessions"), exts: ["jsonl","zst"])
        var dsh = 0
        if let lst = try? fm.contentsOfDirectory(at: home.appendingPathComponent(".dsh/sessions"), includingPropertiesForKeys: [.isDirectoryKey]) {
            for u in lst {
                if let v = try? u.resourceValues(forKeys: [.isDirectoryKey]), v.isDirectory == true {
                    if let sub = try? fm.contentsOfDirectory(at: u, includingPropertiesForKeys: nil) { dsh += sub.count }
                }
            }
        }
        let cursor = fm.fileExists(atPath: home.appendingPathComponent("Library/Application Support/Cursor/User/globalStorage/state.vscdb").path)
        let gemini = count(home.appendingPathComponent(".gemini/tmp"), exts: ["json"])
        var sources: [[String: Any]] = [
            ["id": "claude", "name": "Claude Code", "count": claude, "label": claude > 0 ? "\(claude) 个会话" : "没找到会话", "connected": claude > 0, "type": "session"],
            ["id": "dsh", "name": "DSH", "count": dsh, "label": dsh > 0 ? "\(dsh) 个工作区（先只列名）" : "没找到会话", "connected": dsh > 0, "type": "session"],
            ["id": "codex", "name": "Codex", "count": codex, "label": codex > 0 ? "\(codex) 个会话" : "没找到会话", "connected": codex > 0, "type": "session"],
            ["id": "cursor", "name": "Cursor", "count": cursor ? 1 : 0, "label": cursor ? "找到本地数据库" : "没装或没数据", "connected": cursor, "type": "session"],
            ["id": "gemini", "name": "Gemini CLI", "count": gemini, "label": gemini > 0 ? "\(gemini) 个文件" : "没找到会话", "connected": gemini > 0, "type": "session"],
        ]
        let folders = localKbFolderPaths()
        sources.append(["id": "folders", "name": "文件夹", "count": folders.count, "label": folders.isEmpty ? "还没加" : "\(folders.count) 个文件夹", "connected": !folders.isEmpty, "type": "folder"])
        let connectedSources = sources.filter { ($0["connected"] as? Bool) == true }
        let payload: [String: Any] = ["sources": connectedSources, "folders": folders]
        guard let json = jsonString(payload) else { return }
        callPage("__asterLocalKbSources", json)
    }

    func localKbSearch(_ query: String, requestId: String) {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if q.isEmpty { return }
        let started = Date()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let files = self.localKbFiles()
            var results: [[String: Any]] = []
            var scanned = 0
            for url in files {
                if results.count >= 20 { break }
                scanned += 1
                guard let data = try? Data(contentsOf: url),
                      let text = String(data: data, encoding: .utf8) else { continue }
                let source = self.localKbSourceLabel(url)
                if url.pathExtension.lowercased() == "jsonl" {
                    var title = ""
                    var model = ""
                    var date = ""
                    var hit = false
                    for raw in text.split(separator: "\n", omittingEmptySubsequences: true) {
                        guard let line = raw as Substring?, let lineData = String(line).data(using: .utf8),
                              let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any] else { continue }
                        let type = obj["type"] as? String ?? ""
                        if date.isEmpty, let ts = obj["timestamp"] as? String { date = ts }
                        if model.isEmpty, let msg = obj["message"] as? [String: Any], let m = msg["model"] as? String { model = m }
                        if title.isEmpty, type == "user", let t = self.localKbText(obj) {
                            title = t.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
                            if title.contains("<pasted_content") { title = "" }
                        }
                        if type == "user" || type == "assistant", let t = self.localKbText(obj) {
                            if let snip = self.localKbSnippet(t, query: q) {
                                if title.isEmpty { title = url.deletingPathExtension().lastPathComponent }
                                var res: [String: Any] = [
                                    "source": source, "title": title, "snippet": snip, "path": url.path,
                                    "date": date, "model": model, "id": "\(url.path):\(results.count)"
                                ]
                                if title.count > 60 { res["title"] = String(title.prefix(60)) }
                                results.append(res)
                                hit = true
                                break
                            }
                        }
                    }
                    _ = hit
                } else if let snip = self.localKbSnippet(text, query: q) {
                    results.append([
                        "source": source, "title": url.lastPathComponent, "snippet": snip,
                        "path": url.path, "date": "", "model": "", "id": "\(url.path):\(results.count)"
                    ])
                }
            }
            if results.count < 20 {
                let ds = self.dshKbSearch(q)
                results.append(contentsOf: ds.prefix(20 - results.count))
            }
            let paths = Set(results.compactMap { $0["path"] as? String })
            DispatchQueue.main.async { self.kbResultPaths = paths }
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            self.pushLocalKb(["kind": "search", "requestId": requestId, "query": q, "results": results, "scanned": scanned, "tookMs": ms])
        }
    }

    func chooseLocalKbFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "加入知识库"
        panel.message = "选一个文件夹，Aster 只读它的文本文件（md / txt / jsonl）"
        NSApp.activate(ignoringOtherApps: true)
        if panel.runModal() == .OK, let url = panel.url {
            var arr = localKbFolderPaths()
            if !arr.contains(url.path) { arr.append(url.path) }
            UserDefaults.standard.set(arr, forKey: localKbFoldersKey)
            DispatchQueue.global(qos: .userInitiated).async { self.pushLocalKbSources() }
        }
    }

    // MARK: - AI keys (Keychain) and provider requests

    private let aiKeychainService = "com.aster.island.ai"
    let aiProviders = ["deepseek", "openai", "anthropic", "gemini", "custom"]
    private let aiKeyLock = NSLock()
    private var aiKeyCache: [String: String] = [:]
    private var aiKeyRefused: Set<String> = []

    private func aiKeyQuery(_ provider: String) -> [String: Any] {
        return [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: aiKeychainService,
            kSecAttrAccount as String: provider,
        ]
    }

    /// 只看有没有存过，不读内容，所以系统不会弹出钥匙串提示
    func hasAIKey(_ provider: String) -> Bool {
        var q = aiKeyQuery(provider)
        q[kSecReturnAttributes as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        return SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess
    }

    /// quiet 用于后台自动刷新：你在钥匙串提示里点过「拒绝」后，不会反复弹出
    func loadAIKey(_ provider: String, quiet: Bool = false) -> String? {
        aiKeyLock.lock()
        defer { aiKeyLock.unlock() }
        if let cached = aiKeyCache[provider] { return cached }
        if quiet && aiKeyRefused.contains(provider) { return nil }
        var q = aiKeyQuery(provider)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data, let key = String(data: data, encoding: .utf8) else {
            if status != errSecItemNotFound { aiKeyRefused.insert(provider) }
            return nil
        }
        aiKeyRefused.remove(provider)
        aiKeyCache[provider] = key
        return key
    }

    func saveAIKey(_ provider: String, _ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        aiKeyLock.lock()
        defer { aiKeyLock.unlock() }
        aiKeyCache[provider] = nil
        aiKeyRefused.remove(provider)
        SecItemDelete(aiKeyQuery(provider) as CFDictionary)
        if trimmed.isEmpty { return true }
        var q = aiKeyQuery(provider)
        q[kSecValueData as String] = Data(trimmed.utf8)
        let status = SecItemAdd(q as CFDictionary, nil)
        if status == errSecSuccess { aiKeyCache[provider] = trimmed } else { calendarLog("AI keychain save failed \(status)") }
        return status == errSecSuccess
    }

    func pushAIState() {
        var keys: [String: Bool] = [:]
        for p in aiProviders { keys[p] = hasAIKey(p) }
        guard let json = jsonString(["keys": keys]) else { return }
        callPage("__asterAIState", json)
    }

    func setWeatherCity(_ city: String) {
        let trimmed = city.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            UserDefaults.standard.removeObject(forKey: "Aster.weatherLatitude")
            UserDefaults.standard.removeObject(forKey: "Aster.weatherLongitude")
            UserDefaults.standard.removeObject(forKey: "Aster.weatherCity")
            UserDefaults.standard.removeObject(forKey: "Aster.weatherManual")
            UserDefaults.standard.set(false, forKey: "Aster.weatherPrecise")
            pushPreferences()
            fetchWeather()
            return
        }
        var components = URLComponents(string: "https://geocoding-api.open-meteo.com/v1/search")
        components?.queryItems = [
            URLQueryItem(name: "name", value: trimmed),
            URLQueryItem(name: "count", value: "1"),
            URLQueryItem(name: "language", value: "zh"),
            URLQueryItem(name: "format", value: "json"),
        ]
        guard let url = components?.url else { return }
        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        URLSession.shared.dataTask(with: request) { [weak self] data, _, _ in
            guard let self else { return }
            func answer(_ payload: [String: Any]) {
                if let json = self.jsonString(payload) { self.callPage("__asterWeatherCityResult", json) }
            }
            guard let data, let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                answer(["ok": false, "error": "没连上网，稍后再试"])
                return
            }
            guard let first = (root["results"] as? [[String: Any]])?.first,
                  let latitude = first["latitude"] as? Double,
                  let longitude = first["longitude"] as? Double else {
                answer(["ok": false, "error": "找不到这个城市，换个写法试试"])
                return
            }
            let displayName = first["name"] as? String ?? trimmed
            UserDefaults.standard.set(latitude, forKey: "Aster.weatherLatitude")
            UserDefaults.standard.set(longitude, forKey: "Aster.weatherLongitude")
            UserDefaults.standard.set(displayName, forKey: "Aster.weatherCity")
            UserDefaults.standard.set(true, forKey: "Aster.weatherManual")
            UserDefaults.standard.set(false, forKey: "Aster.weatherPrecise")
            DispatchQueue.main.async {
                self.pushPreferences()
                self.fetchWeather()
                answer(["ok": true, "city": displayName])
            }
        }.resume()
    }

    private func calendarAuthLabel(_ status: EKAuthorizationStatus) -> String {
        switch status {
        case .fullAccess, .authorized: return "已授权"
        case .writeOnly: return "仅写入"
        case .denied: return "已拒绝"
        case .restricted: return "受限"
        default: return "未决定"
        }
    }

    @objc func showPermissionStatus() {
        let eventStatus = EKEventStore.authorizationStatus(for: .event)
        let reminderStatus = EKEventStore.authorizationStatus(for: .reminder)
        let screen = CGPreflightScreenCaptureAccess()
        let lines = [
            "日历：\(calendarAuthLabel(eventStatus))",
            "提醒事项：\(calendarAuthLabel(reminderStatus))",
            "屏幕录制：\(screen ? "已授权" : "未授权")",
            "",
            "登录时启动：\(launchAtLoginEnabled ? "已开启" : "已关闭")",
        ]
        let alert = NSAlert()
        alert.messageText = "Aster 权限状态"
        alert.informativeText = lines.joined(separator: "\n")
        alert.addButton(withTitle: "好")
        alert.addButton(withTitle: "打开隐私设置")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertSecondButtonReturn,
           let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - Claude Code / Codex activity (hook-written JSONL)

    func setupClaudeActivity() {
        claudeActivityTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: activityQueue)
        timer.schedule(deadline: .now() + 0.5, repeating: 0.8, leeway: .milliseconds(200))
        timer.setEventHandler { [weak self] in self?.readClaudeActivity() }
        claudeActivityTimer = timer
        timer.resume()
    }

    /// 记录会越写越长，只读最后一段
    private func activityTail(_ path: String) -> String? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        try? handle.seek(toOffset: size > 262_144 ? size - 262_144 : 0)
        guard let data = try? handle.readToEnd() else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    private func paceActivity() {
        let fast = claudeActivityBusy || Date().timeIntervalSince1970 - claudeActivityStamp < 600
        guard fast != activityFast else { return }
        activityFast = fast
        claudeActivityTimer?.schedule(deadline: .now() + (fast ? 0.8 : 3), repeating: fast ? 0.8 : 3, leeway: .milliseconds(fast ? 200 : 1000))
    }

    private func readClaudeActivity() {
        defer { paceActivity() }
        var changed = false
        for path in activityPaths {
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
                  let mod = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 else { continue }
            let known = activitySources[path]
            if mod == known?.stamp {
                // 半小时没有新记录还显示「进行中」，多半是那边被直接关掉了
                if known?.sessions.isEmpty == false, Date().timeIntervalSince1970 - mod > 1800 {
                    activitySources[path] = (mod, [])
                    changed = true
                }
                continue
            }
            guard let text = activityTail(path) else { continue }
            activitySources[path] = (mod, activitySessions(text, name: path == Links.codexLog ? "Codex" : ""))
            claudeActivityStamp = max(claudeActivityStamp, mod)
            changed = true
        }
        guard changed else { return }
        let nowMs = Date().timeIntervalSince1970 * 1000
        let arr = activityPaths.flatMap { activitySources[$0]?.sessions ?? [] }.filter { s in
            let since = (s["since"] as? NSNumber)?.doubleValue ?? 0
            if s["state"] as? String == "done" && nowMs - since > 6000 { return false }
            return nowMs - since <= 7_200_000
        }
        claudeActivityBusy = !arr.isEmpty
        guard let json = jsonString(["sessions": arr]) else { return }
        callPage("__asterClaudeActivity", json)
    }

    /// 从记录里算出每个会话现在的状态；没开始和已结束的不要
    private func activitySessions(_ text: String, name: String) -> [[String: Any]] {
        var sessions: [String: [String: Any]] = [:]
        for line in text.split(separator: "\n").suffix(500) {
            guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any] else { continue }
            let sid = obj["session"] as? String ?? ""
            if sid.isEmpty { continue }
            let at = (obj["at"] as? NSNumber)?.doubleValue ?? 0
            var s = sessions[sid] ?? ["id": sid, "model": name, "from": name.lowercased(), "state": "idle", "since": 0.0]
            if let m = obj["model"] as? String, !m.isEmpty { s["model"] = m.hasPrefix("gpt-") ? "GPT-" + m.dropFirst(4) : m }
            var state: String?
            switch obj["event"] as? String ?? "" {
            case "UserPromptSubmit": state = "running"
            case "PermissionRequest": state = "pending"
            case "Notification": if obj["notification"] as? String == "permission_prompt" { state = "pending" }
            case "PostToolUseFailure": state = "error"
            case "Stop": state = "done"
            case "SessionEnd", "Interrupt": state = "ended"   // Interrupt：Codex 做到一半被你停下
            default: break
            }
            if let state { s["state"] = state; s["since"] = at }
            sessions[sid] = s
        }
        return sessions.values.filter { !["idle", "ended"].contains($0["state"] as? String ?? "idle") }
    }

    // MARK: - Window

    func screenID(_ screen: NSScreen) -> UInt32 {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? 0
    }

    /// 按设置决定应该出现在哪块屏幕
    func targetScreen() -> NSScreen? {
        if UserDefaults.standard.string(forKey: "Aster.screenMode") == "primary" {
            return NSScreen.screens.first
        }
        let p = NSEvent.mouseLocation
        return NSScreen.screens.first(where: { NSMouseInRect(p, $0.frame, false) }) ?? NSScreen.screens.first
    }

    /// 岛现在所在的屏幕；那块屏被拔掉时为 nil
    func placedScreen() -> NSScreen? {
        NSScreen.screens.first(where: { screenID($0) == placedScreenID })
    }

    func windowFrame(on screen: NSScreen) -> NSRect {
        let w = min(900, screen.frame.width - 40)
        let h = min(820, screen.frame.height - topInset - 40)
        return NSRect(x: centerX - w / 2, y: screen.frame.maxY - topInset - h, width: w, height: h)
    }

    /// 移到指定屏幕，并重新测量刘海
    func placeWindow(on screen: NSScreen) {
        guard window != nil else { return }
        measureNotch(on: screen)
        window.setFrame(windowFrame(on: screen), display: true)
        applyNotchMetrics()
        pushPreferences()
        checkMenuBarSoon()
    }

    /// 把刘海尺寸同步给原生绘制层和页面
    func applyNotchMetrics() {
        compactShape?.notchWidth = notchWidth
        compactShape?.notchHeight = notchHeight
        compactShape?.isHidden = !hasDetectedNotch
        compactShape?.needsDisplay = true
        nativeSpinner?.setDark(menuBarIsLight && !hasDetectedNotch)
        webView?.evaluateJavaScript(notchScript() + "\nwindow.__asterScreen && window.__asterScreen();", completionHandler: nil)
    }

    /// 有镜头：信息长在镜头两边。没有镜头：菜单栏里一颗胶囊，上下各留一点空
    func notchScript() -> String {
        let pill = min(26, max(18, notchHeight - 6))
        return """
        (function () {
          const root = document.documentElement, set = function (k, v) { root.style.setProperty(k, v + 'px'); };
          set('--notch-w', \(notchWidth)); set('--notch-h', \(notchHeight)); set('--notch-r', 8);
          set('--pill-h', \(pill)); set('--pill-t', \((notchHeight - pill) / 2));
          root.classList.toggle('no-notch', \(!hasDetectedNotch));
          root.classList.toggle('mb-light', \(menuBarIsLight));
        })();
        """
    }

    // MARK: - 菜单栏：深浅，和看不看得到

    /// 菜单栏图标会跟着壁纸变深变浅，胶囊里的字跟它保持一致
    private func syncMenuBarAppearance() {
        guard let button = statusItem?.button else { return }
        let match = button.effectiveAppearance.bestMatch(from: [.vibrantLight, .vibrantDark, .aqua, .darkAqua])
        let light = match == .vibrantLight || match == .aqua
        guard light != menuBarIsLight else { return }
        menuBarIsLight = light
        applyNotchMetrics()
    }

    private func watchMenuBarAppearance() {
        appearanceWatch = statusItem?.button?.observe(\.effectiveAppearance) { [weak self] _, _ in
            DispatchQueue.main.async { self?.syncMenuBarAppearance() }
        }
        syncMenuBarAppearance()
    }

    /// 别的应用全屏、或菜单栏自动隐藏时，系统的菜单栏窗口不在这块屏幕上。只看窗口位置，不需要任何权限
    private func menuBarIsVisible(on screen: NSScreen) -> Bool {
        guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]],
              let primary = NSScreen.screens.first else { return true }
        let level = Int(CGWindowLevelForKey(.mainMenuWindow))
        let top = primary.frame.maxY - screen.frame.maxY          // 窗口列表以左上角为原点
        return windows.contains { info in
            guard (info[kCGWindowLayer as String] as? Int) == level,
                  let bounds = info[kCGWindowBounds as String] as? [String: Any],
                  let rect = CGRect(dictionaryRepresentation: bounds as CFDictionary) else { return false }
            return rect.height < 60 && rect.minY > top - rect.height * 0.6 && rect.minY < top + 4
                && rect.minX <= screen.frame.minX + 4 && rect.maxX >= screen.frame.maxX - 4
        }
    }

    /// 菜单栏收起来时，天气和日程也让开；它一回来就跟着回来
    private func checkMenuBar() {
        guard !isOpen, let screen = placedScreen() else { return }
        menuBarCheckedAt = CACurrentMediaTime()
        syncMenuBarAppearance()
        let visible = menuBarIsVisible(on: screen)
        menuBarMisses = visible ? 0 : menuBarMisses + 1
        // 左右切换桌面时菜单栏会滑过去，连着两次看不到才算真的收起来了
        if !visible, !menuBarAway, menuBarMisses < 2 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { [weak self] in self?.checkMenuBar() }
            return
        }
        guard menuBarAway == visible else { return }
        menuBarAway = !visible
        callPage("__asterQuiet", menuBarAway ? "true" : "false")
    }

    private func checkMenuBarSoon() {
        for delay in [0.05, 0.6, 1.4] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.checkMenuBar() }
        }
    }

    @objc func screensChanged() {
        guard let screen = placedScreen() ?? targetScreen() else { return }
        guard window != nil else { setupWindow(); return }
        placeWindow(on: screen)
    }

    func measureNotch(on screen: NSScreen) {
        placedScreenID = screenID(screen)
        hasDetectedNotch = false
        cameraReported = false
        topInset = 0
        centerX = screen.frame.midX
        screenShape = savedShapes()[shapeKey(screen)] ?? "auto"
        let bar = screen.frame.maxY - screen.visibleFrame.maxY
        let inset = screen.safeAreaInsets.top
        if screenShape != "bar" {
            if let left = screen.auxiliaryTopLeftArea,
               let right = screen.auxiliaryTopRightArea,
               right.minX > left.maxX {
                // 镜头两边的空位系统会给出准确位置，高度、宽度、中线都按它来
                hasDetectedNotch = true
                cameraReported = true
                notchWidth = right.minX - left.maxX
                notchHeight = max(20, left.height)
                centerX = (left.maxX + right.minX) / 2
            } else if let guess = guessCamera(on: screen) {
                hasDetectedNotch = true
                notchWidth = guess.width
                notchHeight = max(20, inset > 0 ? inset : guess.height)
            } else if inset > 0 || screenShape == "cam" {
                hasDetectedNotch = true
                notchWidth = 185
                notchHeight = inset > 0 ? inset : max(24, min(bar, 40))
            }
        }
        if !hasDetectedNotch {
            // 没有镜头：待在菜单栏正中间，高度跟菜单栏一致
            notchWidth = 179
            notchHeight = bar >= 20 ? min(bar, 40) : 24
        } else if notchWidthIsManual {
            notchWidth = CGFloat(min(360, UserDefaults.standard.double(forKey: "Aster.notchWidthOverride")))
        }
    }

    /// 系统没给出镜头位置时的估算：电脑自带的屏幕、长宽比又不是 16:10，就是带刘海的那几款。镜头大约 37 × 6.4 毫米
    private func guessCamera(on screen: NSScreen) -> (width: CGFloat, height: CGFloat)? {
        let id = screenID(screen)
        let frame = screen.frame
        guard CGDisplayIsBuiltin(id) != 0, frame.height > 0 else { return nil }
        let ratio = frame.width / frame.height
        guard ratio > 1.5, ratio < 1.58 else { return nil }
        let size = CGDisplayScreenSize(id)
        guard size.width > 200, size.height > 120 else {
            return (width: (frame.width * 0.122).rounded(), height: (frame.width * 0.0218).rounded())
        }
        return (width: (frame.width * 37 / size.width).rounded(), height: (frame.height * 6.4 / size.height).rounded())
    }

    /// 每块屏幕可以单独指定样子，自动认错时用
    private func shapeKey(_ screen: NSScreen) -> String {
        let id = screenID(screen)
        return "\(CGDisplayVendorNumber(id))-\(CGDisplayModelNumber(id))-\(CGDisplaySerialNumber(id))"
    }

    private func savedShapes() -> [String: String] {
        return UserDefaults.standard.dictionary(forKey: "Aster.screenShapes") as? [String: String] ?? [:]
    }

    func setScreenShape(_ shape: String) {
        guard let screen = placedScreen() ?? targetScreen() else { return }
        var shapes = savedShapes()
        if shape == "cam" || shape == "bar" { shapes[shapeKey(screen)] = shape } else { shapes.removeValue(forKey: shapeKey(screen)) }
        UserDefaults.standard.set(shapes, forKey: "Aster.screenShapes")
        placeWindow(on: screen)
    }

    var notchWidthIsManual: Bool { UserDefaults.standard.double(forKey: "Aster.notchWidthOverride") >= 100 }

    func setNotchWidth(_ w: CGFloat) {
        guard hasDetectedNotch else { return }
        notchWidth = min(360, max(112, w))
        UserDefaults.standard.set(Double(notchWidth), forKey: "Aster.notchWidthOverride")
        applyNotchMetrics()
        pushPreferences()
    }

    func setupWindow() {
        guard window == nil, let screen = targetScreen() else { return }
        measureNotch(on: screen)

        let frame = windowFrame(on: screen)
        let size = frame.size
        window = IslandWindow(contentRect: frame,
                              styleMask: [.borderless],
                              backing: .buffered,
                              defer: false)
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.isMovable = false
        window.isMovableByWindowBackground = false
        window.acceptsMouseMovedEvents = true
        window.hidesOnDeactivate = false
        window.isReleasedWhenClosed = false
        window.ignoresMouseEvents = true
        window.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]

        let config = WKWebViewConfiguration()
        config.userContentController.add(self, name: "aster")

        // 注入真实刘海尺寸，避免用猜的 204×38
        let rootScript = notchScript()
        let userScript = WKUserScript(source: rootScript, injectionTime: .atDocumentStart, forMainFrameOnly: true)
        config.userContentController.addUserScript(userScript)

        webView = IslandWebView(frame: NSRect(origin: .zero, size: size), configuration: config)
        webView.setValue(false, forKey: "drawsBackground")
        webView.wantsLayer = true
        webView.layer?.backgroundColor = NSColor.clear.cgColor
        webView.autoresizingMask = [.width, .height]
        webView.allowsMagnification = false
        webView.navigationDelegate = self
        webView.uiDelegate = self

        let container = NSView(frame: NSRect(origin: .zero, size: size))
        container.wantsLayer = true
        container.layer?.backgroundColor = NSColor.clear.cgColor
        // 只占顶部一条，不必给整个窗口都分配一层画布
        compactShape = CompactShapeView(frame: NSRect(x: 0, y: size.height - 60, width: size.width, height: 60))
        compactShape.autoresizingMask = [.width, .minYMargin]
        container.addSubview(compactShape)
        webView.frame = container.bounds
        container.addSubview(webView)
        nativeSpinner = CompactSpinnerView(frame: .zero)
        nativeSpinner.isHidden = true
        container.addSubview(nativeSpinner)
        window.contentView = container
        applyNotchMetrics()

        // 点击瞬间激活并立即展开，不依赖 hover 计时
        NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown]) { [weak self] event in
            guard let self, let w = self.window, w.isVisible else { return event }
            guard let m = self.pointerMetrics() else { return event }
            let onIsland = !self.isOpen && self.overIsland(m, staying: self.previewing)
            let inOpen = self.isOpen && m.topY >= -2 && m.topY <= self.openHeight + 10 && abs(m.x) <= self.openWidth / 2 + 20
            if onIsland || inOpen {
                NSApp.activate(ignoringOtherApps: true)
                if onIsland {
                    self.hoverStart = nil
                    self.hidePreview()
                    self.openIsland()
                }
            }
            return event
        }

        loadPage()
        window.orderFrontRegardless()
    }

    /// 页面跟着应用走：每次启动都用应用自带的那一份，更新应用后不会还停在旧界面。
    /// 地址保持不变，本机保存的设置和记录都还在。
    func loadPage() {
        let fm = FileManager.default
        let supportDir = fm.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Aster", isDirectory: true)
        try? fm.createDirectory(at: supportDir, withIntermediateDirectories: true)
        let page = supportDir.appendingPathComponent("island.html")
        guard let bundled = Bundle.main.url(forResource: "island", withExtension: "html") else {
            webView.loadFileURL(page, allowingReadAccessTo: fm.homeDirectoryForCurrentUser)
            return
        }
        if let fresh = try? Data(contentsOf: bundled), fresh != (try? Data(contentsOf: page)) {
            try? fresh.write(to: page, options: .atomic)
        }
        if fm.fileExists(atPath: page.path) {
            webView.loadFileURL(page, allowingReadAccessTo: fm.homeDirectoryForCurrentUser)
        } else {
            webView.loadFileURL(bundled, allowingReadAccessTo: bundled.deletingLastPathComponent())
        }
    }

    /// 调用页面里的回调；页面还没准备好时直接忽略
    func callPage(_ function: String, _ arguments: String = "") {
        let run: () -> Void = { [weak self] in
            self?.webView?.evaluateJavaScript("window.\(function) && window.\(function)(\(arguments));", completionHandler: nil)
        }
        if Thread.isMainThread { run() } else { DispatchQueue.main.async(execute: run) }
    }

    /// 岛里只有自己这一页：把文件拖进来或点到链接，都不会把界面顶掉
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        guard let url = navigationAction.request.url else { decisionHandler(.cancel); return }
        if navigationAction.targetFrame?.isMainFrame == false { decisionHandler(url.scheme == "about" ? .allow : .cancel); return }
        if url.isFileURL && url.lastPathComponent == "island.html" { decisionHandler(.allow); return }
        if let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http" { NSWorkspace.shared.open(url) }
        decisionHandler(.cancel)
    }

    /// 系统内存紧张时可能会回收网页进程，那样岛会变成空白；这里自动重新载入
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        isOpen = false
        previewing = false
        compactShape.isOpen = false
        compactShape.needsDisplay = true
        updateStatsSampling()
        let now = CACurrentMediaTime()
        let wait = now - lastPageCrash < 20 ? 8.0 : 0.4
        lastPageCrash = now
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in self?.loadPage() }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        applyNotchMetrics()
        if menuBarAway { callPage("__asterQuiet", "true") }
        pushDshState()
        fetchNativeBalance()
        if usesDSH, dshBalanceTimer == nil {
            dshBalanceTimer = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in
                self?.balanceFetchAttempt = 0
                self?.fetchNativeBalance()
            }
        }
        // 第一次使用时先看引导，由你在引导里点按钮再请求权限，不在一启动就连弹几个窗口
        let returning = UserDefaults.standard.bool(forKey: "Aster.onboardingCompleted")
        if returning || EKEventStore.authorizationStatus(for: .event) != .notDetermined { setupCalendar() }
        scanVault()
        startSystemStats()
        locationManager.delegate = self
        locationManager.desiredAccuracy = kCLLocationAccuracyHundredMeters
        if !UserDefaults.standard.bool(forKey: "Aster.weatherManual") {
            let status = locationManager.authorizationStatus
            if status == .authorizedAlways || status == .authorized {
                pendingLocationRequest = true
                locationQuiet = true
                locationAskedAt = CACurrentMediaTime()
                locationManager.requestLocation()
            } else if status == .notDetermined, returning, UserDefaults.standard.bool(forKey: "Aster.weatherPrecise") {
                requestPreciseLocation()
            }
        }
        startWeather()
        pushPreferences()
        if UserDefaults.standard.bool(forKey: "Aster.autoBackfillAlarms") {
            UserDefaults.standard.set(false, forKey: "Aster.autoBackfillAlarms")
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
                self?.backfillCalendarAlarms()
            }
        }
    }

    // MARK: - Obsidian vault (read-only)

    private func defaultVaultURL() -> URL {
        let root = FileManager.default.homeDirectoryForCurrentUser
        return root.appendingPathComponent("Library/Mobile Documents/iCloud~md~obsidian/Documents/Obsidian Vault")
    }

    private func currentVaultURL() -> URL? {
        if let stored = UserDefaults.standard.string(forKey: vaultPathKey), !stored.isEmpty {
            let url = URL(fileURLWithPath: stored)
            if FileManager.default.fileExists(atPath: url.path) { return url }
        }
        let fallback = defaultVaultURL()
        if FileManager.default.fileExists(atPath: fallback.path) { return fallback }
        return nil
    }

    func chooseVault() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "选择 Obsidian Vault"
        panel.begin { [weak self] response in
            guard response == .OK, let url = panel.urls.first else { return }
            UserDefaults.standard.set(url.path, forKey: self?.vaultPathKey ?? "Aster.obsidianVaultPath")
            self?.scanVault()
        }
    }

    private func vaultTagList(_ content: String) -> [String] {
        var tags = Set<String>()
        let lines = content.components(separatedBy: .newlines)
        var inFrontmatter = false
        for line in lines {
            if line.trimmingCharacters(in: .whitespaces) == "---" {
                inFrontmatter.toggle()
                continue
            }
            if inFrontmatter, let range = line.range(of: "tags:", options: [.caseInsensitive]) {
                let value = String(line[range.upperBound...])
                let cleaned = value.replacingOccurrences(of: "[", with: "").replacingOccurrences(of: "]", with: "")
                for tag in cleaned.split(whereSeparator: { $0 == "," || $0 == " " }) {
                    let t = tag.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !t.isEmpty { tags.insert(t.hasPrefix("#") ? String(t.dropFirst()) : t) }
                }
            }
        }
        let regex = try? NSRegularExpression(pattern: "#([\\p{L}\\p{N}_-]+)")
        if let regex {
            let range = NSRange(content.startIndex..<content.endIndex, in: content)
            for match in regex.matches(in: content, range: range) {
                if match.numberOfRanges > 1, let r = Range(match.range(at: 1), in: content) {
                    tags.insert(String(content[r]))
                }
            }
        }
        return tags.sorted()
    }

    func scanVault() {
        guard let root = currentVaultURL() else {
            DispatchQueue.main.async { [weak self] in
                self?.webView?.evaluateJavaScript("window.__asterVaultError && window.__asterVaultError('找不到 Obsidian vault');", completionHandler: nil)
            }
            return
        }
        let known: [String: VaultDocument] = vaultPath == root ? Dictionary(vaultDocs.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a }) : [:]
        vaultPath = root
        let rootPath = root.path
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let fm = FileManager.default
            guard let enumerator = fm.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey], options: [.skipsHiddenFiles], errorHandler: nil) else { return }
            var docs: [VaultDocument] = []
            var attachments: [[String: String]] = []
            let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "webp", "gif", "heic"]
            for case let url as URL in enumerator {
                if url.pathComponents.contains(".obsidian") || url.pathComponents.contains(".trash") { continue }
                let ext = url.pathExtension.lowercased()
                if imageExtensions.contains(ext) {
                    let rel = String(url.path.dropFirst(rootPath.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                    attachments.append(["name": url.lastPathComponent, "relPath": rel])
                    continue
                }
                guard ext == "md" else { continue }
                let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
                if let size = values?.fileSize, size > 2_000_000 { continue }
                let rel = String(url.path.dropFirst(rootPath.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                if let old = known[rel], let changed = values?.contentModificationDate, old.updatedAt == changed { docs.append(old); continue }
                guard let content = try? String(contentsOf: url, encoding: .utf8) else { continue }
                let folder = (rel as NSString).deletingLastPathComponent
                let title = url.deletingPathExtension().lastPathComponent
                let tags = self?.vaultTagList(content) ?? []
                docs.append(VaultDocument(id: rel, relPath: rel, title: title, folder: folder, content: content, tags: tags, updatedAt: values?.contentModificationDate ?? Date()))
            }
            docs.sort { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
            var titleIndex: [String: String] = [:]
            for doc in docs {
                let titleKey = doc.title.lowercased()
                let pathKey = doc.relPath.lowercased().replacingOccurrences(of: ".md", with: "")
                titleIndex[titleKey] = doc.id
                titleIndex[pathKey] = doc.id
                titleIndex[doc.relPath.lowercased()] = doc.id
                titleIndex[(doc.relPath as NSString).deletingPathExtension.lowercased()] = doc.id
            }
            var backlinks: [String: [String]] = [:]
            let regex = try? NSRegularExpression(pattern: "\\[\\[([^\\]|#]+)")
            for doc in docs {
                let range = NSRange(doc.content.startIndex..<doc.content.endIndex, in: doc.content)
                for match in regex?.matches(in: doc.content, range: range) ?? [] {
                    guard match.numberOfRanges > 1, let r = Range(match.range(at: 1), in: doc.content) else { continue }
                    let target = doc.content[r]
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                        .lowercased()
                        .replacingOccurrences(of: ".md", with: "")
                    if let targetId = titleIndex[target], targetId != doc.id {
                        backlinks[targetId, default: []].append(doc.id)
                    }
                }
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.vaultDocs = docs
                self.vaultBacklinks = backlinks
                self.calendarLog("vault index docs=\(docs.count) backlinks=\(backlinks.count) attachments=\(attachments.count)")
                self.vaultAttachments = attachments
                self.pushVaultIndex()
            }
        }
    }

    private func jsonString(_ value: Any) -> String? { SafeJSON.text(value) }

    private func isoDate(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }

    func pushVaultIndex() {
        let folders = Array(Set(vaultDocs.map { $0.folder }.filter { !$0.isEmpty })).sorted()
        let notes: [[String: Any]] = vaultDocs.map { doc in
            [
                "id": doc.id, "relPath": doc.relPath, "title": doc.title, "folder": doc.folder,
                "tags": doc.tags, "updatedAt": isoDate(doc.updatedAt),
            ]
        }
        let payload: [String: Any] = [
            "vault": vaultPath?.lastPathComponent ?? "Obsidian Vault",
            "path": vaultPath?.path ?? "",
            "folders": folders,
            "notes": notes,
            "attachments": vaultAttachments,
        ]
        guard let json = jsonString(payload) else { return }
        webView?.evaluateJavaScript("window.__asterVaultIndex && window.__asterVaultIndex(\(json));", completionHandler: nil)
        vaultTimer?.invalidate()
        vaultTimer = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in self?.scanVault() }
    }

    private func fuzzyScore(_ haystack: String, _ needle: String) -> Int {
        let rawHay = haystack.lowercased()
        let rawNeedle = needle.lowercased()
        guard !rawNeedle.isEmpty else { return 0 }
        if let range = rawHay.range(of: rawNeedle) {
            let distance = rawHay.distance(from: rawHay.startIndex, to: range.lowerBound)
            return 120 - min(60, distance)
        }
        var cursor = rawHay.startIndex
        var matches = 0
        for character in rawNeedle {
            guard let index = rawHay[cursor...].firstIndex(of: character) else { return 0 }
            matches += 1
            cursor = rawHay.index(after: index)
        }
        return matches == rawNeedle.count ? 35 : 0
    }

    func performVaultSearch(query: String, requestId: String, anyTokens: Bool = false) {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            if let args = jsonString([requestId, ["results": []]]) {
                let inner = String(args.dropFirst().dropLast())
                webView?.evaluateJavaScript("window.__asterVaultSearch && window.__asterVaultSearch(\(inner));", completionHandler: nil)
            }
            return
        }
        let docs = vaultDocs
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.searchVault(docs, trimmed: trimmed, requestId: requestId, anyTokens: anyTokens)
        }
    }

    private func searchVault(_ docs: [VaultDocument], trimmed: String, requestId: String, anyTokens: Bool) {
        let tokens = trimmed.lowercased().split(whereSeparator: { $0.isWhitespace }).map(String.init)
        var results: [[String: Any]] = []
        for doc in docs {
            let title = doc.title.lowercased()
            let folder = doc.folder.lowercased()
            let tags = doc.tags.joined(separator: " ").lowercased()
            let body = doc.content.lowercased()
            var total = 0
            var matched = !anyTokens
            for token in tokens {
                let score = max(fuzzyScore(title, token) * 4, fuzzyScore(tags, token) * 2, fuzzyScore(folder, token), fuzzyScore(body, token))
                if score > 0 {
                    matched = true
                    total += score
                } else if !anyTokens {
                    matched = false
                    break
                }
            }
            guard matched else { continue }
            let text = doc.content
            var from = text.startIndex
            if let first = tokens.first, let range = text.range(of: first, options: .caseInsensitive) {
                from = text.index(range.lowerBound, offsetBy: -40, limitedBy: text.startIndex) ?? text.startIndex
            }
            let to = text.index(from, offsetBy: 120, limitedBy: text.endIndex) ?? text.endIndex
            let snippet = String(text[from..<to]).replacingOccurrences(of: "\n", with: " ")
            results.append([
                "id": doc.id, "relPath": doc.relPath, "title": doc.title, "folder": doc.folder,
                "tags": doc.tags, "snippet": snippet, "score": total,
            ])
        }
        results.sort { (($0["score"] as? Int) ?? 0) > (($1["score"] as? Int) ?? 0) }
        let payload: [String: Any] = ["results": Array(results.prefix(50))]
        if let args = jsonString([requestId, payload]) {
            callPage("__asterVaultSearch", String(args.dropFirst().dropLast()))
        }
    }

    func pushVaultNote(id: String) {
        guard let doc = vaultDocs.first(where: { $0.id == id }) else { return }
        let backlinks: [[String: String]] = (vaultBacklinks[id] ?? []).compactMap { sourceId in
            guard let source = vaultDocs.first(where: { $0.id == sourceId }) else { return nil }
            return ["id": source.id, "title": source.title]
        }
        let payload: [String: Any] = [
            "id": doc.id, "relPath": doc.relPath, "title": doc.title, "folder": doc.folder,
            "content": doc.content, "tags": doc.tags, "updatedAt": isoDate(doc.updatedAt),
            "backlinks": backlinks,
        ]
        guard let json = jsonString(payload) else { return }
        webView?.evaluateJavaScript("window.__asterVaultNote && window.__asterVaultNote(\(json));", completionHandler: nil)
    }

    func openObsidian(id: String) {
        guard let doc = vaultDocs.first(where: { $0.id == id }), let root = vaultPath else { return }
        var components = URLComponents()
        components.scheme = "obsidian"
        components.host = "open"
        components.queryItems = [
            URLQueryItem(name: "vault", value: root.lastPathComponent),
            URLQueryItem(name: "file", value: doc.relPath),
        ]
        if let url = components.url { NSWorkspace.shared.open(url) }
    }

    // MARK: - System stats

    private func startSystemStats() {
        // 启动时先取一次，第一次展开就有数字；之后只在首页展开时才继续取
        statsQueue.asyncAfter(deadline: .now() + 1.0) { [weak self] in self?.pushSystemStats() }
        updateStatsSampling()
    }

    func updateStatsSampling() {
        let wanted = isOpen && currentView == "home"
        if wanted {
            guard statsTimer == nil else { return }
            let timer = DispatchSource.makeTimerSource(queue: statsQueue)
            timer.schedule(deadline: .now() + 0.05, repeating: 2.0, leeway: .milliseconds(200))
            timer.setEventHandler { [weak self] in self?.pushSystemStats() }
            statsTimer = timer
            timer.resume()
        } else {
            statsTimer?.cancel()
            statsTimer = nil
        }
    }

    /// 在 statsQueue 上运行
    private func pushSystemStats() {
        // 隔了一阵再取，先量一个起点，否则得到的是这段时间的平均值
        if Date().timeIntervalSince(lastNet?.time ?? .distantPast) > 6 {
            _ = cpuUsage()
            _ = networkRates()
            Thread.sleep(forTimeInterval: 0.4)
        }
        let cpu = Int(cpuUsage().rounded())
        let ram = Int(memoryUsage().rounded())
        let net = networkRates()
        let disks = mountedDisks()
        let first = disks.first
        let payload: [String: Any] = [
            "cpu": max(0, min(100, cpu)),
            "ram": max(0, min(100, ram)),
            "ramPressure": memoryPressureLevel(),
            "netUp": formatRate(net.up),
            "netDown": formatRate(net.down),
            "disks": disks,
            "diskName": first?["name"] as? String ?? "Macintosh HD",
            "diskUsed": first?["used"] as? Int ?? 0,
            "diskTotal": first?["total"] as? Int ?? 0,
            "diskFree": first?["free"] as? Int ?? 0,
        ]
        guard let json = jsonString(payload) else { return }
        callPage("__asterSystemStats", json)
    }

    private func cpuUsage() -> Double {
        var info = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return 0 }
        let user = UInt64(info.cpu_ticks.0)
        let system = UInt64(info.cpu_ticks.1)
        let idle = UInt64(info.cpu_ticks.2)
        let nice = UInt64(info.cpu_ticks.3)
        defer { lastCPU = (user, system, idle, nice) }
        guard let previous = lastCPU else { return 0 }
        let deltaUser = user &- previous.user
        let deltaSystem = system &- previous.system
        let deltaIdle = idle &- previous.idle
        let deltaNice = nice &- previous.nice
        let total = deltaUser &+ deltaSystem &+ deltaIdle &+ deltaNice
        guard total > 0 else { return 0 }
        return Double(deltaUser &+ deltaSystem &+ deltaNice) / Double(total) * 100
    }

    private func memoryUsage() -> Double {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return 0 }
        let pageSize = UInt64(vm_kernel_page_size)
        // 与“活动监视器”的“已使用内存”一致：App 内存 + 联动 + 被压缩。
        // 文件缓存随时可以释放，不算占用。
        let internalPages = UInt64(stats.internal_page_count)
        let purgeable = UInt64(stats.purgeable_count)
        let app = (internalPages > purgeable ? internalPages - purgeable : 0) * pageSize
        let wired = UInt64(stats.wire_count) * pageSize
        let compressed = UInt64(stats.compressor_page_count) * pageSize
        let total = ProcessInfo.processInfo.physicalMemory
        guard total > 0 else { return 0 }
        return Double(app + wired + compressed) / Double(total) * 100
    }

    /// 系统给出的内存压力：1 正常，2 警告，4 严重
    private func memoryPressureLevel() -> Int {
        var level: Int32 = 1
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0) == 0 else { return 1 }
        return Int(level)
    }

    private func networkRates() -> (up: Double, down: Double) {
        var addressPointer: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addressPointer) == 0, let first = addressPointer else { return (0, 0) }
        defer { freeifaddrs(first) }
        var up: UInt64 = 0
        var down: UInt64 = 0
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let ptr = cursor {
            let interface = ptr.pointee
            if let addr = interface.ifa_addr, addr.pointee.sa_family == UInt8(AF_LINK),
               let dataPointer = interface.ifa_data {
                let name = String(cString: interface.ifa_name)
                if name != "lo0" {
                    let data = dataPointer.assumingMemoryBound(to: if_data.self).pointee
                    up += UInt64(data.ifi_obytes)
                    down += UInt64(data.ifi_ibytes)
                }
            }
            cursor = interface.ifa_next
        }
        let now = Date()
        defer { lastNet = (up, down, now) }
        guard let previous = lastNet else { return (0, 0) }
        let elapsed = max(0.2, now.timeIntervalSince(previous.time))
        let upDelta = up >= previous.up ? up - previous.up : 0
        let downDelta = down >= previous.down ? down - previous.down : 0
        return (Double(upDelta) / elapsed, Double(downDelta) / elapsed)
    }

    private func diskutilInfo(_ path: String) -> [String: Any]? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/diskutil")
        process.arguments = ["info", "-plist", path]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { return nil }
            return try PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any]
        } catch {
            return nil
        }
    }

    private func partitionIndex(_ identifier: String?) -> Int {
        guard let identifier, let s = identifier.lastIndex(of: "s") else { return 999 }
        return Int(identifier[identifier.index(after: s)...]) ?? 999
    }

    private func mountedDisks() -> [[String: Any]] {
        let keys: [URLResourceKey] = [
            .volumeNameKey, .volumeTotalCapacityKey, .volumeAvailableCapacityKey,
            .volumeIsInternalKey, .volumeIsRemovableKey, .volumeIsEjectableKey,
        ]
        guard let urls = FileManager.default.mountedVolumeURLs(
            includingResourceValuesForKeys: keys,
            options: [.skipHiddenVolumes]
        ) else { return diskRowsCache }
        if !diskRowsCache.isEmpty,
           Date().timeIntervalSince(diskRowsCacheAt) < 300,
           diskRowsCacheVolumeCount == urls.count {
            return diskRowsCache
        }

        // One physical disk / APFS container can expose several volumes. Group by
        // ParentWholeDisk so a 3-partition external SSD is one card, not three.
        var groups: [String: [String: Any]] = [:]
        for url in urls {
            guard let values = try? url.resourceValues(forKeys: Set(keys)) else { continue }
            let info = diskutilInfo(url.path)
            if (info?["BusProtocol"] as? String) == "Disk Image" { continue }   // 打开的安装包不算磁盘
            let parent = info?["ParentWholeDisk"] as? String
                ?? info?["DeviceIdentifier"] as? String
                ?? url.path
            let name = values.volumeName ?? url.lastPathComponent
            let internalDisk = (info?["Internal"] as? Bool) ?? values.volumeIsInternal ?? false
            let removable = (info?["RemovableMedia"] as? Bool) ?? values.volumeIsRemovable ?? false
            let device = info?["DeviceIdentifier"] as? String
            let index = partitionIndex(device)
            let isAPFS = (info?["FilesystemType"] as? String) == "apfs"
            let containerTotal = (info?["APFSContainerSize"] as? NSNumber)?.int64Value ?? 0
            let containerFree = (info?["APFSContainerFree"] as? NSNumber)?.int64Value ?? 0
            let volumeTotal = (values.volumeTotalCapacity as NSNumber?)?.int64Value ?? 0
            let volumeFree = (values.volumeAvailableCapacity as NSNumber?)?.int64Value ?? 0
            var group = groups[parent] ?? [
                "name": "磁盘", "total": Int64(0), "free": Int64(0),
                "internal": internalDisk, "removable": removable,
                "partitions": 0, "bestIndex": 999,
            ]
            group["partitions"] = (group["partitions"] as? Int ?? 0) + 1
            if index < (group["bestIndex"] as? Int ?? 999) {
                group["bestIndex"] = index
                group["name"] = name
            }
            if isAPFS {
                group["total"] = max(group["total"] as? Int64 ?? 0, containerTotal)
                group["free"] = max(group["free"] as? Int64 ?? 0, containerFree)
            } else {
                group["total"] = (group["total"] as? Int64 ?? 0) + volumeTotal
                group["free"] = (group["free"] as? Int64 ?? 0) + volumeFree
            }
            group["internal"] = (group["internal"] as? Bool ?? false) || internalDisk
            group["removable"] = (group["removable"] as? Bool ?? false) || removable
            groups[parent] = group
        }

        var rows: [[String: Any]] = []
        for (_, value) in groups {
            let totalBytes = value["total"] as? Int64 ?? 0
            guard totalBytes > 0 else { continue }
            let freeBytes = value["free"] as? Int64 ?? 0
            let total = Int(totalBytes / 1_000_000_000)
            let free = Int(freeBytes / 1_000_000_000)
            rows.append([
                "name": value["name"] as? String ?? "磁盘",
                "used": max(0, total - free),
                "total": total,
                "free": free,
                "internal": value["internal"] as? Bool ?? false,
                "removable": value["removable"] as? Bool ?? false,
                "partitions": value["partitions"] as? Int ?? 1,
            ])
        }
        rows.sort { a, b in
            let ai = a["internal"] as? Bool ?? false
            let bi = b["internal"] as? Bool ?? false
            if ai != bi { return ai && !bi }
            return (a["name"] as? String ?? "") < (b["name"] as? String ?? "")
        }
        diskRowsCache = rows
        diskRowsCacheAt = Date()
        diskRowsCacheVolumeCount = urls.count
        return rows
    }

    private func formatRate(_ bytesPerSecond: Double) -> String {
        if bytesPerSecond >= 1_048_576 { return String(format: "%.1fM/s", bytesPerSecond / 1_048_576) }
        if bytesPerSecond >= 1024 { return String(format: "%.1fK/s", bytesPerSecond / 1024) }
        return "0K/s"
    }

    private func startWeather() {
        weatherTimer?.invalidate()
        fetchWeather()
        weatherTimer = Timer.scheduledTimer(withTimeInterval: 1800, repeats: true) { [weak self] _ in
            self?.fetchWeather()
        }
    }

    /// 带着电脑换了地方：醒来时悄悄重新定位一次，半小时内不重复
    private func refreshLocation() {
        guard UserDefaults.standard.bool(forKey: "Aster.weatherPrecise"), !UserDefaults.standard.bool(forKey: "Aster.weatherManual"),
              !pendingLocationRequest, CACurrentMediaTime() - locationAskedAt > 1800 else { return }
        let status = locationManager.authorizationStatus
        guard status == .authorizedAlways || status == .authorized else { return }
        locationAskedAt = CACurrentMediaTime()
        locationQuiet = true
        pendingLocationRequest = true
        locationManager.requestLocation()
    }

    func requestPreciseLocation() {
        locationQuiet = false
        let status = locationManager.authorizationStatus
        pendingLocationRequest = true
        switch status {
        case .notDetermined:
            locationManager.requestWhenInUseAuthorization()
        case .authorizedAlways, .authorized:
            locationManager.requestLocation()
        default:
            pendingLocationRequest = false
            evaluateWeatherLocationResult(ok: false, city: "", error: "定位权限未开启")
        }
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        guard pendingLocationRequest else { return }
        if manager.authorizationStatus == .authorizedAlways || manager.authorizationStatus == .authorized {
            manager.requestLocation()
        } else if manager.authorizationStatus == .denied || manager.authorizationStatus == .restricted {
            pendingLocationRequest = false
            evaluateWeatherLocationResult(ok: false, city: "", error: "定位权限被拒绝")
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard pendingLocationRequest, let location = locations.last else { return }
        pendingLocationRequest = false
        CLGeocoder().reverseGeocodeLocation(location, preferredLocale: Locale(identifier: "zh_CN")) { [weak self] placemarks, _ in
            guard let self else { return }
            let mark = placemarks?.first
            let city = (mark?.locality ?? mark?.administrativeArea ?? "当前位置").replacingOccurrences(of: "市", with: "")
            let district = mark?.subLocality ?? mark?.subAdministrativeArea ?? ""
            let label: String
            if !district.isEmpty && !city.contains(district) {
                label = city + district
            } else {
                label = city
            }
            self.calendarLog("weather precise location ok")
            UserDefaults.standard.set(location.coordinate.latitude, forKey: "Aster.weatherLatitude")
            UserDefaults.standard.set(location.coordinate.longitude, forKey: "Aster.weatherLongitude")
            UserDefaults.standard.set(label, forKey: "Aster.weatherCity")
            UserDefaults.standard.set(false, forKey: "Aster.weatherManual")
            UserDefaults.standard.set(true, forKey: "Aster.weatherPrecise")
            DispatchQueue.main.async {
                self.pushPreferences()
                self.fetchWeather()
                self.evaluateWeatherLocationResult(ok: true, city: label, error: "")
            }
        }
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        pendingLocationRequest = false
        evaluateWeatherLocationResult(ok: false, city: "", error: "定位失败")
    }

    private func evaluateWeatherLocationResult(ok: Bool, city: String, error: String) {
        if locationQuiet { locationQuiet = false; return }
        let payload: [String: Any] = ["ok": ok, "city": city, "error": error]
        guard let json = jsonString(payload) else { return }
        webView?.evaluateJavaScript("window.__asterWeatherLocationResult && window.__asterWeatherLocationResult(\(json));", completionHandler: nil)
    }

    private func requestIPLocation(_ urlString: String,
                                   parser: @escaping ([String: Any]) -> (Double, Double, String)?,
                                   onFailure: @escaping () -> Void) {
        guard let url = URL(string: urlString) else { onFailure(); return }
        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        URLSession.shared.dataTask(with: request) { data, _, _ in
            if let data,
               let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let location = parser(root) {
                self.weatherLocationCompletion?(location.0, location.1, location.2)
            } else {
                onFailure()
            }
        }.resume()
    }

    private var weatherLocationCompletion: ((Double, Double, String) -> Void)?

    private func resolveWeatherLocation(completion: @escaping (Double, Double, String) -> Void) {
        let lat = UserDefaults.standard.double(forKey: "Aster.weatherLatitude")
        let lon = UserDefaults.standard.double(forKey: "Aster.weatherLongitude")
        let manualCity = UserDefaults.standard.string(forKey: "Aster.weatherCity") ?? ""
        if lat != 0, lon != 0 {
            completion(lat, lon, manualCity)
            return
        }
        weatherLocationCompletion = completion
        requestIPLocation("https://ipwho.is/?lang=zh-CN", parser: { root in
            guard let lat = root["latitude"] as? Double, let lon = root["longitude"] as? Double else { return nil }
            return (lat, lon, root["city"] as? String ?? "")
        }, onFailure: { [weak self] in
            guard let self else { return }
            self.requestIPLocation("https://ipinfo.io/json", parser: { root in
                guard let loc = root["loc"] as? String else { return nil }
                let parts = loc.split(separator: ",")
                guard parts.count == 2, let lat = Double(parts[0]), let lon = Double(parts[1]) else { return nil }
                return (lat, lon, root["city"] as? String ?? "")
            }, onFailure: {
                self.calendarLog("weather location lookup failed")
                self.finishWeather(retry: true)
            })
        })
    }

    private func localizedWeatherCity(_ city: String, completion: @escaping (String) -> Void) {
        let trimmed = city.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { completion(city); return }
        var components = URLComponents(string: "https://geocoding-api.open-meteo.com/v1/search")
        components?.queryItems = [
            URLQueryItem(name: "name", value: trimmed),
            URLQueryItem(name: "count", value: "1"),
            URLQueryItem(name: "language", value: "zh"),
            URLQueryItem(name: "format", value: "json"),
        ]
        guard let url = components?.url else { completion(city); return }
        var request = URLRequest(url: url)
        request.timeoutInterval = 6
        URLSession.shared.dataTask(with: request) { data, _, _ in
            guard let data,
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let results = root["results"] as? [[String: Any]],
                  let name = results.first?["name"] as? String, !name.isEmpty else {
                completion(city)
                return
            }
            completion(name)
        }.resume()
    }

    /// 一次查询结束。没查到就过一会儿再试，刚开机还没连上网时不会一直空着
    private func finishWeather(retry: Bool) {
        DispatchQueue.main.async {
            self.weatherFetching = false
            self.weatherRetry?.invalidate()
            self.weatherRetry = nil
            if self.weatherAgain { self.weatherAgain = false; self.fetchWeather(); return }
            guard retry else { self.weatherRetryCount = 0; return }
            self.weatherRetryCount += 1
            let wait = min(900.0, 30.0 * pow(2.0, Double(min(self.weatherRetryCount, 6) - 1)))
            self.weatherRetry = Timer.scheduledTimer(withTimeInterval: wait, repeats: false) { [weak self] _ in self?.fetchWeather() }
        }
    }

    private func fetchWeather() {
        guard !weatherFetching else { weatherAgain = true; return }
        weatherFetching = true
        resolveWeatherLocation { [weak self] latitude, longitude, rawCity in
            guard let self else { return }
            let city = rawCity
            var components = URLComponents(string: "https://api.open-meteo.com/v1/forecast")
                components?.queryItems = [
                    URLQueryItem(name: "latitude", value: String(latitude)),
                    URLQueryItem(name: "longitude", value: String(longitude)),
                    URLQueryItem(name: "current", value: "temperature_2m,weather_code,precipitation"),
                    URLQueryItem(name: "hourly", value: "precipitation_probability,precipitation,weather_code"),
                    URLQueryItem(name: "daily", value: "temperature_2m_max,temperature_2m_min,precipitation_probability_max"),
                    URLQueryItem(name: "timezone", value: "auto"),
                    URLQueryItem(name: "forecast_days", value: "2"),
                ]
                guard let url = components?.url else { self.finishWeather(retry: false); return }
                var request = URLRequest(url: url)
                request.timeoutInterval = 8
                URLSession.shared.dataTask(with: request) { [weak self] data, _, _ in
                    guard let self else { return }
                    guard let data,
                          let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                          let current = root["current"] as? [String: Any],
                          let daily = root["daily"] as? [String: Any] else {
                        self.calendarLog("open-meteo unavailable; trying wttr fallback")
                        self.fetchWeatherFallback(latitude: latitude, longitude: longitude, city: city)
                        return
                    }
                    let round = { (value: NSNumber?) -> Int? in value.map { Int($0.doubleValue.rounded()) } }
                    let temp = round(current["temperature_2m"] as? NSNumber) ?? 0
                    let code = (current["weather_code"] as? NSNumber)?.intValue ?? 0
                    let highs = daily["temperature_2m_max"] as? [NSNumber] ?? []
                    let lows = daily["temperature_2m_min"] as? [NSNumber] ?? []
                    let rain = daily["precipitation_probability_max"] as? [NSNumber] ?? []
                    let high = max(temp, round(highs.first) ?? temp)
                    let low = min(temp, round(lows.first) ?? temp)
                    let rainChance = rain.first?.intValue ?? 0
                    let hourly = root["hourly"] as? [String: Any]
                    let hourlyTimes = hourly?["time"] as? [String] ?? []
                    let hourlyProbs = hourly?["precipitation_probability"] as? [NSNumber] ?? []
                    let hourlyPrecip = hourly?["precipitation"] as? [NSNumber] ?? []
                    let hourlyCodes = hourly?["weather_code"] as? [NSNumber] ?? []
                    let zone = (root["utc_offset_seconds"] as? NSNumber).flatMap { TimeZone(secondsFromGMT: $0.intValue) } ?? .current
                    var localCalendar = Calendar(identifier: .gregorian)
                    localCalendar.timeZone = zone
                    let timeFormatter = DateFormatter()
                    timeFormatter.locale = Locale(identifier: "en_US_POSIX")
                    timeFormatter.timeZone = zone
                    timeFormatter.dateFormat = "yyyy-MM-dd'T'HH:mm"
                    let hourFormatter = DateFormatter()
                    hourFormatter.locale = Locale(identifier: "en_US_POSIX")
                    hourFormatter.timeZone = zone
                    hourFormatter.dateFormat = "HH:mm"
                    var rainStart = ""
                    var rainStartType = ""
                    let now = Date()
                    for i in 0..<min(hourlyTimes.count, hourlyProbs.count) {
                        // 每一格说的是「到这个整点为止的一小时」，所以开始的时间要往前推一小时
                        guard let hourEnd = timeFormatter.date(from: hourlyTimes[i]), hourEnd > now else { continue }
                        let hourBegin = hourEnd.addingTimeInterval(-3600)
                        guard localCalendar.isDate(hourBegin, inSameDayAs: now) else { break }
                        let probability = hourlyProbs[i].intValue
                        let amount = i < hourlyPrecip.count ? hourlyPrecip[i].doubleValue : 0
                        if probability >= 45 || amount >= 0.1 {
                            rainStart = hourFormatter.string(from: hourBegin > now ? hourBegin : hourEnd)
                            if i < hourlyCodes.count { rainStartType = self.rainKind(hourlyCodes[i].intValue) }
                            break
                        }
                    }
                    let currentPrecip = (current["precipitation"] as? NSNumber)?.doubleValue ?? 0
                    let rainingNow = currentPrecip >= 0.1
                    var currentLabel = self.weatherLabel(code)
                    if !rainingNow && (currentLabel.contains("雨") || currentLabel.contains("雪") || currentLabel.contains("雷")) {
                        currentLabel = "多云"
                    }
                    let currentRainKind = self.rainKind(code)
                    let rainType = rainingNow ? (currentRainKind.isEmpty ? currentLabel : currentRainKind) : rainStartType
                    let payload: [String: Any] = [
                        "temp": temp, "high": high, "low": low,
                        "rain": rainChance, "city": city,
                        "rainStart": rainStart,
                        "rainType": rainType,
                        "rainingNow": rainingNow,
                        "label": currentLabel,
                    ]
                    self.publishWeatherPayload(payload)
                }.resume()
        }
    }

    private static func weatherDateString() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone.current
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: Date())
    }

    private func publishWeatherPayload(_ payload: [String: Any]) {
        var payload = payload
        payload["date"] = Self.weatherDateString()
        guard let json = jsonString(payload) else { finishWeather(retry: false); return }
        UserDefaults.standard.set(json, forKey: "Aster.weatherPayload")
        calendarLog("weather ok")
        finishWeather(retry: false)
        DispatchQueue.main.async {
            self.latestWeatherJSON = json
            self.callPage("__asterWeather", json)
        }
    }

    private func weatherDescription(_ value: String) -> String {
        let d = value.lowercased()
        if d.contains("thunder") { return "雷雨" }
        if d.contains("blizzard") { return "暴雪" }
        if d.contains("snow") { return d.contains("heavy") ? "大雪" : "有雪" }
        if d.contains("sleet") || d.contains("freezing") { return "雨夹雪" }
        if d.contains("torrential") { return "暴雨" }
        if d.contains("heavy rain") { return "大雨" }
        if d.contains("moderate rain") { return "中雨" }
        if d.contains("rain shower") || d.contains("patchy rain") { return d.contains("light") ? "阵雨" : "阵雨" }
        if d.contains("drizzle") { return "毛毛雨" }
        if d.contains("rain") { return "小雨" }
        if d.contains("fog") || d.contains("mist") { return "有雾" }
        if d.contains("haze") || d.contains("smoke") || d.contains("smoky") { return "霾" }
        if d.contains("overcast") { return "阴" }
        if d.contains("cloudy") { return "多云" }
        if d.contains("sunny") || d.contains("clear") { return "晴" }
        return "局部多云"
    }

    private func weatherDescriptionKind(_ value: String) -> String {
        let d = value.lowercased()
        if d.contains("thunder") { return "雷阵雨" }
        if d.contains("blizzard") { return "暴雪" }
        if d.contains("heavy snow") { return "大雪" }
        if d.contains("snow") { return "小雪" }
        if d.contains("sleet") || d.contains("freezing") { return "冻雨" }
        if d.contains("torrential") { return "暴雨" }
        if d.contains("heavy rain") { return "大雨" }
        if d.contains("moderate rain") { return "中雨" }
        if d.contains("drizzle") { return "毛毛雨" }
        if d.contains("rain shower") || d.contains("patchy rain") { return "阵雨" }
        if d.contains("rain") { return "小雨" }
        return ""
    }

    private func fetchWeatherFallback(latitude: Double, longitude: Double, city: String) {
        guard let url = URL(string: "https://wttr.in/\(latitude),\(longitude)?format=j1") else {
            finishWeather(retry: false)
            return
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        URLSession.shared.dataTask(with: request) { [weak self] data, _, error in
            guard let self else { return }
            guard error == nil, let data,
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let current = (root["current_condition"] as? [[String: Any]])?.first,
                  let days = root["weather"] as? [[String: Any]],
                  let today = days.first else {
                self.finishWeather(retry: true)
                self.calendarLog("wttr fallback failed: \(error?.localizedDescription ?? "bad response")")
                return
            }
            let temp = Int(current["temp_C"] as? String ?? "0") ?? 0
            let high = Int(today["maxtempC"] as? String ?? "\(temp)") ?? temp
            let low = Int(today["mintempC"] as? String ?? "\(temp)") ?? temp
            let currentDesc = ((current["weatherDesc"] as? [[String: Any]])?.first?["value"] as? String) ?? ""
            let currentPrecip = Double(current["precipMM"] as? String ?? "0") ?? 0
            var label = self.weatherDescription(currentDesc)
            let rainingNow = currentPrecip >= 0.1
            if !rainingNow && (label.contains("雨") || label.contains("雪") || label.contains("雷")) {
                let cloud = Int(current["cloudcover"] as? String ?? "0") ?? 0
                label = cloud >= 70 ? "阴" : "多云"
            }
            let currentKind = rainingNow ? self.weatherDescriptionKind(currentDesc) : ""
            let hourly = today["hourly"] as? [[String: Any]] ?? []
            let now = Calendar.current.dateComponents([.hour, .minute], from: Date())
            let nowMinutes = (now.hour ?? 0) * 60 + (now.minute ?? 0)
            var rainStart = ""
            var rainKind = ""
            var chance = 0
            for slot in hourly {
                let clock = Int(slot["time"] as? String ?? "0") ?? 0          // 写作 300、1500，也就是 3:00、15:00
                let slotMinutes = clock / 100 * 60 + clock % 100
                let slotChance = Int(slot["chanceofrain"] as? String ?? "0") ?? 0
                let slotPrecip = Double(slot["precipMM"] as? String ?? "0") ?? 0
                chance = max(chance, slotChance)
                if slotMinutes <= nowMinutes { continue }
                if rainStart.isEmpty && (slotChance >= 45 || slotPrecip >= 0.1) {
                    rainStart = String(format: "%02d:%02d", slotMinutes / 60, slotMinutes % 60)
                    let desc = ((slot["weatherDesc"] as? [[String: Any]])?.first?["value"] as? String) ?? ""
                    rainKind = self.weatherDescriptionKind(desc)
                }
            }
            let rainType = rainingNow ? (currentKind.isEmpty ? label : currentKind) : rainKind
            let payload: [String: Any] = [
                "temp": temp, "high": high, "low": low,
                "rain": chance, "city": city,
                "rainStart": rainStart,
                "rainType": rainType,
                "rainingNow": rainingNow,
                "label": label,
            ]
            self.publishWeatherPayload(payload)
        }.resume()
    }

    private func rainKind(_ code: Int) -> String {
        switch code {
        case 51: return "毛毛雨"
        case 53: return "小雨"
        case 55: return "中雨"
        case 56, 57, 66, 67: return "冻雨"
        case 61: return "小雨"
        case 63: return "中雨"
        case 65: return "大雨"
        case 71: return "小雪"
        case 73: return "中雪"
        case 75: return "大雪"
        case 77: return "米雪"
        case 80: return "阵雨"
        case 81: return "中阵雨"
        case 82: return "强阵雨"
        case 85, 86: return "阵雪"
        case 95: return "雷阵雨"
        case 96, 99: return "雷暴冰雹"
        default: return ""
        }
    }

    private func weatherLabel(_ code: Int) -> String {
        switch code {
        case 0: return "晴"
        case 1, 2: return "少云"
        case 3: return "阴"
        case 45, 48: return "有雾"
        case 51, 53, 55, 56, 57: return "毛毛雨"
        case 61, 63, 65, 66, 67: return "有雨"
        case 71, 73, 75, 77: return "有雪"
        case 80, 81, 82: return "阵雨"
        case 85, 86: return "阵雪"
        case 95, 96, 99: return "雷雨"
        default: return "局部多云"
        }
    }

    // MARK: - EventKit

    /// 排查问题用，默认关闭；只记状态和数量，不记日程内容。
    /// 打开：defaults write com.aster.island Aster.debugLog -bool true（写到 ~/Library/Logs/Aster.log）
    func calendarLog(_ text: @autoclosure () -> String) {
        guard UserDefaults.standard.bool(forKey: "Aster.debugLog") else { return }
        let line = Data("\(Date()) \(text())\n".utf8)
        Self.logQueue.async {
            let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Aster.log")
            let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
            if size < 512_000, let handle = try? FileHandle(forWritingTo: url) {
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: line)
                try? handle.close()
            } else {
                try? line.write(to: url)
            }
        }
    }
    private static let logQueue = DispatchQueue(label: "aster.log", qos: .background)

    func setupCalendar() {
        guard !calendarRequested else {
            pushCalendarData()
            return
        }
        calendarRequested = true
        let eventStatus = EKEventStore.authorizationStatus(for: .event).rawValue
        let reminderStatus = EKEventStore.authorizationStatus(for: .reminder).rawValue
        calendarLog("setup start event=\(eventStatus) reminder=\(reminderStatus)")
        // 只有系统真的要弹权限窗口时才把自己带到前面，平时启动不抢焦点
        if EKEventStore.authorizationStatus(for: .event) == .notDetermined || EKEventStore.authorizationStatus(for: .reminder) == .notDetermined {
            NSApp.activate(ignoringOtherApps: true)
        }
        let group = DispatchGroup()
        if #available(macOS 14.0, *) {
            group.enter()
            eventStore.requestFullAccessToEvents { [weak self] granted, error in
                self?.calendarGranted = granted
                self?.calendarLog("events granted=\(granted) error=\(error?.localizedDescription ?? "nil")")
                group.leave()
            }
            group.enter()
            eventStore.requestFullAccessToReminders { [weak self] granted, error in
                self?.remindersGranted = granted
                self?.calendarLog("reminders granted=\(granted) error=\(error?.localizedDescription ?? "nil")")
                group.leave()
            }
        } else {
            group.enter()
            eventStore.requestAccess(to: .event) { [weak self] granted, _ in
                self?.calendarGranted = granted
                group.leave()
            }
            group.enter()
            eventStore.requestAccess(to: .reminder) { [weak self] granted, _ in
                self?.remindersGranted = granted
                group.leave()
            }
        }
        group.notify(queue: .main) { [weak self] in
            self?.calendarLog("requests complete")
            self?.calendarQueue.async { self?.ensureDefaultCalendarSelections() }
            self?.pushCalendarData()
            self?.pushPreferences()
            self?.startCalendarTimer()
            if ProcessInfo.processInfo.environment["ASTER_DEDUPE_TODAY"] == "1" {
                self?.dedupeTodayEvents()
            } else if UserDefaults.standard.bool(forKey: "Aster.dedupeTodayOnce") {
                UserDefaults.standard.set(false, forKey: "Aster.dedupeTodayOnce")
                self?.dedupeTodayEvents()
            }
        }
    }

    func startCalendarTimer() {
        calendarTimer?.invalidate()
        calendarTimer = Timer.scheduledTimer(withTimeInterval: 300, repeats: true) { [weak self] _ in
            self?.pushCalendarData()
        }
    }

    private var selectedCalendarIDs: [String] {
        UserDefaults.standard.stringArray(forKey: selectedCalendarsKey) ?? []
    }

    private var selectedReminderIDs: [String] {
        UserDefaults.standard.stringArray(forKey: selectedRemindersKey) ?? []
    }

    private var syncRangeDays: Int {
        let value = UserDefaults.standard.integer(forKey: syncRangeKey)
        return value > 0 ? value : 30
    }

    private var includeUndatedReminders: Bool {
        UserDefaults.standard.bool(forKey: includeUndatedKey)
    }

    private func authorizationName(_ status: EKAuthorizationStatus) -> String {
        switch status {
        case .notDetermined: return "notDetermined"
        case .restricted: return "restricted"
        case .denied: return "denied"
        case .authorized: return "authorized"
        case .fullAccess: return "fullAccess"
        case .writeOnly: return "writeOnly"
        @unknown default: return "unknown"
        }
    }

    func ensureDefaultCalendarSelections() {
        if selectedCalendarIDs.isEmpty == false,
           let def = eventStore.defaultCalendarForNewEvents,
           !selectedCalendarIDs.contains(def.calendarIdentifier) {
            var ids = selectedCalendarIDs
            ids.append(def.calendarIdentifier)
            UserDefaults.standard.set(ids, forKey: selectedCalendarsKey)
        }
        if selectedReminderIDs.isEmpty == false,
           let def = eventStore.defaultCalendarForNewReminders(),
           !selectedReminderIDs.contains(def.calendarIdentifier) {
            var ids = selectedReminderIDs
            ids.append(def.calendarIdentifier)
            UserDefaults.standard.set(ids, forKey: selectedRemindersKey)
        }
    }

    func applyCalendarConfig(_ body: [String: Any]) {
        if let calendars = body["calendars"] as? [String] {
            UserDefaults.standard.set(calendars, forKey: selectedCalendarsKey)
        }
        if let reminders = body["reminders"] as? [String] {
            UserDefaults.standard.set(reminders, forKey: selectedRemindersKey)
        }
        if let range = body["rangeDays"] as? Int {
            UserDefaults.standard.set(range, forKey: syncRangeKey)
        }
        if let includeUndated = body["includeUndated"] as? Bool {
            UserDefaults.standard.set(includeUndated, forKey: includeUndatedKey)
        }
        calendarRequested = true
        calendarLog("config saved calendars=\(selectedCalendarIDs.count) reminders=\(selectedReminderIDs.count) range=\(syncRangeDays)")
        pushCalendarData()
    }

    /// 系统通知日历有变化时，稍等一下合并成一次刷新
    func refreshCalendarSoon() {
        calendarRefreshItem?.cancel()
        let item = DispatchWorkItem { [weak self] in self?.pushCalendarData(refreshSources: false) }
        calendarRefreshItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0, execute: item)
    }

    func pushCalendarData(refreshSources: Bool = true) {
        guard calendarRequested else { return }
        calendarQueue.async { [weak self] in
            self?.syncStartReminders()
            self?.collectCalendarData(refreshSources: refreshSources)
        }
    }

    private func collectCalendarData(refreshSources: Bool) {
        let began = CACurrentMediaTime()
        let cal = Calendar.current
        let now = Date()
        let start = cal.date(byAdding: .month, value: -1, to: now) ?? now.addingTimeInterval(-86400 * 31)
        let end = cal.date(byAdding: .month, value: 2, to: now) ?? now.addingTimeInterval(86400 * 62)
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]
        let group = DispatchGroup()
        var eventRows: [[String: Any]] = []
        var reminderRows: [[String: Any]] = []

        let allEventCalendars = calendarGranted ? eventStore.calendars(for: .event) : []
        let allReminderCalendars = remindersGranted ? eventStore.calendars(for: .reminder) : []
        let selectedCalendars = selectedCalendarIDs
        let selectedReminders = selectedReminderIDs
        let eventFilterCalendars = selectedCalendars.isEmpty ? nil : allEventCalendars.filter { selectedCalendars.contains($0.calendarIdentifier) }
        let reminderFilterCalendars = selectedReminders.isEmpty ? nil : allReminderCalendars.filter { selectedReminders.contains($0.calendarIdentifier) }

        if calendarGranted {
            if refreshSources { eventStore.refreshSourcesIfNecessary() }
            let predicate = eventStore.predicateForEvents(withStart: start, end: end, calendars: eventFilterCalendars)
            let events = eventStore.events(matching: predicate).sorted { $0.startDate < $1.startDate }
            var seenEvents = Set<String>()
            eventRows = events.prefix(800).compactMap { event in
                let startString = iso.string(from: event.startDate)
                let endString = iso.string(from: event.endDate ?? event.startDate)
                let title = event.title ?? "未命名日程"
                let key = "\(title)|\(startString)|\(endString)|\(event.isAllDay)"
                if seenEvents.contains(key) { return nil }
                seenEvents.insert(key)
                var row: [String: Any] = [
                    "id": event.eventIdentifier ?? UUID().uuidString,
                    "title": title,
                    "start": startString,
                    "end": endString,
                    "allDay": event.isAllDay,
                    "hasAlarm": !(event.alarms?.isEmpty ?? true),
                    "calendar": event.calendar?.title ?? "日历",
                ]
                if let location = event.location, !location.isEmpty { row["location"] = location }
                return row
            }
        }

        if remindersGranted {
            group.enter()
            let predicate = eventStore.predicateForReminders(in: reminderFilterCalendars)
            let own = Set(startReminderMap.values)   // Aster 自己建的「开始提醒」不算待办
            eventStore.fetchReminders(matching: predicate) { reminders in
                let now = Date()
                let today = Calendar.current.startOfDay(for: now)
                let minDue = Calendar.current.date(byAdding: .day, value: -14, to: today) ?? now
                var maxDue = Calendar.current.date(byAdding: .day, value: max(0, self.syncRangeDays - 1), to: today) ?? now
                maxDue = Calendar.current.date(byAdding: .day, value: 1, to: Calendar.current.startOfDay(for: maxDue))?.addingTimeInterval(-1) ?? maxDue
                let rows = (reminders ?? []).compactMap { reminder -> [String: Any]? in
                    guard let title = reminder.title, !title.isEmpty else { return nil }
                    if own.contains(reminder.calendarItemIdentifier) || (reminder.notes ?? "").hasPrefix(Self.startReminderNote) { return nil }
                    var dueDate: Date?
                    if let components = reminder.dueDateComponents,
                       let due = Calendar.current.date(from: components) {
                        dueDate = due
                    }
                    if reminder.isCompleted {
                        guard let completed = reminder.completionDate,
                              completed > (Calendar.current.date(byAdding: .day, value: -2, to: now) ?? now) else { return nil }
                    } else if let due = dueDate {
                        guard due >= minDue, due <= maxDue else { return nil }
                    } else {
                        guard self.includeUndatedReminders else { return nil }
                    }
                    var row: [String: Any] = [
                        "id": reminder.calendarItemIdentifier,
                        "title": title,
                        "completed": reminder.isCompleted,
                        "calendar": reminder.calendar?.title ?? "提醒事项",
                    ]
                    if let due = dueDate {
                        row["due"] = iso.string(from: due)
                        row["dateOnly"] = reminder.dueDateComponents?.hour == nil
                    }
                    if let notes = reminder.notes, !notes.isEmpty { row["notes"] = String(notes.prefix(240)) }
                    return row
                }
                reminderRows = Array(rows.prefix(300))
                group.leave()
            }
        }

        group.notify(queue: calendarQueue) { [weak self] in
            guard let self else { return }
            let payload: [String: Any] = [
                "available": self.calendarGranted || self.remindersGranted,
                "calendarGranted": self.calendarGranted,
                "remindersGranted": self.remindersGranted,
                "generatedAt": iso.string(from: Date()),
                "events": eventRows,
                "reminders": reminderRows,
                "calendars": allEventCalendars.map { ["id": $0.calendarIdentifier, "title": $0.title, "source": $0.source.title] },
                "reminderLists": allReminderCalendars.map { ["id": $0.calendarIdentifier, "title": $0.title, "source": $0.source.title] },
                "settings": [
                    "calendars": selectedCalendars,
                    "reminders": selectedReminders,
                    "rangeDays": self.syncRangeDays,
                    "includeUndated": self.includeUndatedReminders,
                ],
                "eventAuth": self.authorizationName(EKEventStore.authorizationStatus(for: .event)),
                "reminderAuth": self.authorizationName(EKEventStore.authorizationStatus(for: .reminder)),
            ]
            guard let json = SafeJSON.text(payload) else { return }
            self.calendarLog("push events=\(eventRows.count) reminders=\(reminderRows.count) took=\(Int((CACurrentMediaTime() - began) * 1000))ms main=\(Thread.isMainThread)")
            self.callPage("__asterCalendarData", json)
        }
    }

    @objc func dedupeTodayEvents() {
        guard calendarGranted else { openCalendarPrivacy(); return }
        calendarQueue.async { [weak self] in
            guard let self else { return }
            let cal = Calendar.current
            let dayStart = cal.startOfDay(for: Date())
            guard let dayEnd = cal.date(byAdding: .day, value: 1, to: dayStart) else { return }
            let events = self.eventStore.events(matching: self.eventStore.predicateForEvents(withStart: dayStart, end: dayEnd, calendars: nil))
            var groups: [String: [EKEvent]] = [:]
            for event in events where event.calendar?.allowsContentModifications == true {
                let title = (event.title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                guard !title.isEmpty else { continue }
                let key = "\(event.calendar.calendarIdentifier)|\(title)|\(event.startDate.timeIntervalSince1970)|\(event.endDate.timeIntervalSince1970)|\(event.isAllDay)"
                groups[key, default: []].append(event)
            }
            let extras = groups.values.flatMap { group in
                group.sorted { ($0.creationDate ?? .distantPast) < ($1.creationDate ?? .distantPast) }.dropFirst()
            }
            let names = extras.map { $0.title ?? "未命名" }
            DispatchQueue.main.async {
                let alert = NSAlert()
                NSApp.activate(ignoringOtherApps: true)
                guard !extras.isEmpty else {
                    alert.messageText = "今天没有重复的日程"
                    alert.runModal()
                    return
                }
                alert.messageText = "删除今天 \(extras.count) 条重复日程？"
                alert.informativeText = "每组只保留最早建的那一条，删掉：\n" + names.prefix(8).joined(separator: "\n") + (names.count > 8 ? "\n…" : "")
                alert.addButton(withTitle: "删除重复")
                alert.addButton(withTitle: "取消")
                guard alert.runModal() == .alertFirstButtonReturn else { return }
                self.calendarQueue.async {
                    for event in extras { try? self.eventStore.remove(event, span: .thisEvent, commit: false) }
                    try? self.eventStore.commit()
                    self.pushCalendarData()
                }
            }
        }
    }

    private func openCalendarPrivacy() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Calendars") { NSWorkspace.shared.open(url) }
    }

    // MARK: - 日程开始前的提醒
    // 开着时，未来 7 天的每个日程会在「提醒事项」里有一条「开始：…」，提前 15 分钟响。
    // Aster 只会改动、删除自己建的这些，靠编号和备注双重确认。

    private static let startReminderNote = "Aster · 日程开始提醒"
    private let startReminderLead: TimeInterval = 15 * 60
    private let startReminderMapKey = "Aster.startReminderIDs"
    private let startReminderEnabledKey = "Aster.startReminders"

    /// 键是「日程编号|开始时间」，重复日程的每一次都单独算
    private var startReminderMap: [String: String] {
        get { UserDefaults.standard.dictionary(forKey: startReminderMapKey) as? [String: String] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: startReminderMapKey) }
    }

    /// 以前就在用的保持开着；新装的默认关，由你决定要不要往「提醒事项」里写
    var startRemindersEnabled: Bool {
        if let stored = UserDefaults.standard.object(forKey: startReminderEnabledKey) as? Bool { return stored }
        let value = !startReminderMap.isEmpty
        UserDefaults.standard.set(value, forKey: startReminderEnabledKey)
        return value
    }

    func setStartReminders(_ enabled: Bool) {
        UserDefaults.standard.set(enabled, forKey: startReminderEnabledKey)
        pushPreferences()
        guard !enabled else { pushCalendarData(); return }
        calendarQueue.async { [weak self] in                                      // 关掉时把还没响的一起撤掉
            guard let self, self.remindersGranted else { return }
            for id in self.startReminderMap.values {
                if let reminder = self.ownReminder(id), !reminder.isCompleted { try? self.eventStore.remove(reminder, commit: false) }
            }
            try? self.eventStore.commit()
            self.startReminderMap = [:]
            self.collectCalendarData(refreshSources: false)
        }
    }

    private func startReminderKey(_ event: EKEvent) -> String? {
        guard let id = event.eventIdentifier, let start = event.startDate else { return nil }
        return "\(id)|\(Int(start.timeIntervalSince1970))"
    }

    private func ownReminder(_ id: String) -> EKReminder? {
        guard let reminder = eventStore.calendarItem(withIdentifier: id) as? EKReminder,
              (reminder.notes ?? "").hasPrefix(Self.startReminderNote) else { return nil }
        return reminder
    }

    /// 在 calendarQueue 上运行，返回是否新建了一条
    @discardableResult
    private func addStartReminder(for event: EKEvent) -> Bool {
        guard remindersGranted, let key = startReminderKey(event), startReminderMap[key] == nil,
              let list = eventStore.defaultCalendarForNewReminders(),
              let title = event.title, !title.isEmpty, event.startDate.timeIntervalSinceNow > 90 else { return false }
        let reminder = EKReminder(eventStore: eventStore)
        reminder.calendar = list
        reminder.title = "开始：\(title)"
        let due = max(Date().addingTimeInterval(45), event.startDate.addingTimeInterval(-startReminderLead))
        reminder.dueDateComponents = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: due)
        let formatter = DateFormatter()
        formatter.dateFormat = "M月d日 HH:mm"
        reminder.notes = "\(Self.startReminderNote) · 日程时间 \(formatter.string(from: event.startDate))"
        reminder.addAlarm(EKAlarm(absoluteDate: due))
        do {
            try eventStore.save(reminder, commit: true)
            startReminderMap[key] = reminder.calendarItemIdentifier
            return true
        } catch {
            calendarLog("create start reminder failed: \(error.localizedDescription)")
            return false
        }
    }

    /// 让开始提醒跟日程保持一致：日程改期或删除后，旧提醒一起撤掉；已经开始的自动勾掉
    @discardableResult
    private func syncStartReminders(force: Bool = false) -> Int {
        guard calendarGranted, remindersGranted else { return 0 }
        var map = startReminderMap
        let enabled = startRemindersEnabled || force
        guard enabled || !map.isEmpty else { return 0 }
        let now = Date()
        guard let horizon = Calendar.current.date(byAdding: .day, value: 7, to: now) else { return 0 }
        let events = eventStore.events(matching: eventStore.predicateForEvents(withStart: now, end: horizon, calendars: nil))
            .filter { !$0.isAllDay && $0.startDate > now && $0.status != .canceled }
        let valid = Set(events.compactMap(startReminderKey))
        var changed = false
        for (key, reminderID) in map where !valid.contains(key) {
            let start = key.split(separator: "|").last.flatMap { Double($0) } ?? 0
            if start > horizon.timeIntervalSince1970 { continue }                 // 还没进入 7 天范围，先不动
            if let reminder = ownReminder(reminderID), !reminder.isCompleted {
                if start == 0 || start > now.timeIntervalSince1970 {
                    try? eventStore.remove(reminder, commit: false)               // 日程改期或删了
                } else {
                    reminder.isCompleted = true                                   // 日程已经开始
                    try? eventStore.save(reminder, commit: false)
                }
                changed = true
            }
            map[key] = nil
        }
        if changed { try? eventStore.commit() }
        if map != startReminderMap { startReminderMap = map }
        let added = enabled ? events.reduce(0) { $0 + (addStartReminder(for: $1) ? 1 : 0) } : 0
        calendarLog("start reminders enabled=\(enabled) upcoming=\(events.count) tracked=\(startReminderMap.count) added=\(added)")
        return added
    }

    @objc func backfillCalendarAlarms() {
        guard calendarGranted, remindersGranted else { requestCalendarPermission(); return }
        calendarQueue.async { [weak self] in
            guard let self else { return }
            let added = self.syncStartReminders(force: true)
            self.collectCalendarData(refreshSources: false)
            if let json = self.jsonString(["added": added, "missing": 0]) { self.callPage("__asterAlarmBackfill", json) }
        }
    }

    /// 把写入结果告诉页面；没写成功就如实说
    private func finishCalendarWrite(_ body: [String: Any], _ error: String?) {
        let payload: [String: Any] = ["action": body["action"] as? String ?? "", "title": body["title"] as? String ?? "",
                                      "ok": error == nil, "error": error ?? ""]
        if let json = jsonString(payload) { callPage("__asterCalendarWriteResult", json) }
        collectCalendarData(refreshSources: false)
    }

    private func isoDate(from text: Any?) -> Date? {
        guard let text = text as? String else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: text) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: text)
    }

    func handleCalendarWrite(_ body: [String: Any]) {
        calendarQueue.async { [weak self] in self?.writeCalendar(body) }
    }

    /// 在 calendarQueue 上运行
    private func writeCalendar(_ body: [String: Any]) {
        let action = body["action"] as? String ?? ""
        let isReminder = action.hasSuffix("reminder")
        guard isReminder ? remindersGranted : calendarGranted else {
            finishCalendarWrite(body, isReminder ? "还没允许访问提醒事项" : "还没允许访问日历")
            return
        }
        do {
            switch action {
            case "complete-reminder":
                guard let id = body["id"] as? String, let reminder = eventStore.calendarItem(withIdentifier: id) as? EKReminder else {
                    finishCalendarWrite(body, "这条提醒已经不在了")
                    return
                }
                reminder.isCompleted = body["completed"] as? Bool ?? true
                try eventStore.save(reminder, commit: true)
            case "create-reminder":
                guard let title = body["title"] as? String, !title.isEmpty else { return }
                guard let list = eventStore.defaultCalendarForNewReminders() else {
                    finishCalendarWrite(body, "「提醒事项」里没有可用的列表")
                    return
                }
                let reminder = EKReminder(eventStore: eventStore)
                reminder.title = title
                reminder.calendar = list
                if let due = isoDate(from: body["due"]) {
                    reminder.dueDateComponents = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: due)
                    if due.timeIntervalSinceNow > 0 { reminder.addAlarm(EKAlarm(absoluteDate: due)) }
                } else {
                    reminder.dueDateComponents = Calendar.current.dateComponents([.year, .month, .day], from: Date())   // 只写今天，不定时间，也不会马上响
                }
                try eventStore.save(reminder, commit: true)
                include(list.calendarIdentifier, in: selectedRemindersKey)
            case "create-event":
                guard let title = body["title"] as? String, !title.isEmpty,
                      let start = isoDate(from: body["start"]), let end = isoDate(from: body["end"]) else {
                    finishCalendarWrite(body, "日程的时间不完整")
                    return
                }
                guard let calendar = eventStore.defaultCalendarForNewEvents else {
                    finishCalendarWrite(body, "「日历」里没有可以写入的日历")
                    return
                }
                let event = EKEvent(eventStore: eventStore)
                event.title = title
                event.startDate = start
                event.endDate = max(end, start.addingTimeInterval(300))
                event.calendar = calendar
                try eventStore.save(event, span: .thisEvent, commit: true)
                include(calendar.calendarIdentifier, in: selectedCalendarsKey)
                addStartReminder(for: event)
            case "update-event":
                guard let id = body["id"] as? String, let start = isoDate(from: body["start"]), let end = isoDate(from: body["end"]),
                      let event = findEvent(id, startingAt: isoDate(from: body["from"])) else {
                    finishCalendarWrite(body, "没找到这条日程，可能已经改过了")
                    return
                }
                guard event.calendar?.allowsContentModifications == true else {
                    finishCalendarWrite(body, "这个日历是只读的，改不了")
                    return
                }
                event.startDate = start
                event.endDate = max(end, start.addingTimeInterval(300))
                try eventStore.save(event, span: .thisEvent, commit: true)
                syncStartReminders()
            default:
                return
            }
            finishCalendarWrite(body, nil)
        } catch {
            calendarLog("\(action) failed: \(error.localizedDescription)")
            finishCalendarWrite(body, error.localizedDescription)
        }
    }

    /// 重复日程共用一个编号，要按开始时间找到具体是哪一次
    private func findEvent(_ id: String, startingAt start: Date?) -> EKEvent? {
        if let start {
            let predicate = eventStore.predicateForEvents(withStart: start.addingTimeInterval(-60), end: start.addingTimeInterval(86400), calendars: nil)
            if let match = eventStore.events(matching: predicate).first(where: {
                $0.eventIdentifier == id && abs($0.startDate.timeIntervalSince(start)) < 60
            }) { return match }
        }
        return eventStore.event(withIdentifier: id)
    }

    private func include(_ id: String, in key: String) {
        var ids = UserDefaults.standard.stringArray(forKey: key) ?? []
        guard !ids.isEmpty, !ids.contains(id) else { return }
        ids.append(id)
        UserDefaults.standard.set(ids, forKey: key)
    }

    // MARK: - Page bridge

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard message.name == "aster", let body = message.body as? [String: Any] else { return }
        if let type = body["type"] as? String {
            if type == "choose-vault" {
                DispatchQueue.main.async { self.chooseVault() }
                return
            }
            if type == "vault-refresh" {
                DispatchQueue.main.async { self.scanVault() }
                return
            }
            if type == "vault-search", let query = body["query"] as? String,
               let requestId = body["requestId"] as? String {
                let anyTokens = body["any"] as? Bool ?? false
                DispatchQueue.main.async { self.performVaultSearch(query: query, requestId: requestId, anyTokens: anyTokens) }
                return
            }
            if type == "vault-read", let id = body["id"] as? String {
                DispatchQueue.main.async { self.pushVaultNote(id: id) }
                return
            }
            if type == "open-obsidian", let id = body["id"] as? String {
                DispatchQueue.main.async { self.openObsidian(id: id) }
                return
            }
            if type == "capture-screenshot" {
                DispatchQueue.main.async { self.captureScreenshot() }
                return
            }
            if type == "open-dsh" {
                DispatchQueue.main.async { self.openDSH() }
                return
            }
            if type == "request-calendar" {
                DispatchQueue.main.async { self.requestCalendarPermission() }
                return
            }
            if type == "calendar-refresh" {
                DispatchQueue.main.async { self.pushCalendarData() }
                return
            }
            if type == "set-start-reminders", let enabled = body["enabled"] as? Bool {
                DispatchQueue.main.async { self.setStartReminders(enabled) }
                return
            }
            if type == "timer-done" {
                DispatchQueue.main.async { self.ringTimer() }
                return
            }
            if type == "open-integration" {
                DispatchQueue.main.async { self.revealIntegration() }
                return
            }
            if type == "calendar-write" {
                handleCalendarWrite(body)
                return
            }
            if type == "calendar-backfill-alarms" {
                DispatchQueue.main.async { self.backfillCalendarAlarms() }
                return
            }
            if type == "calendar-config" {
                DispatchQueue.main.async { self.applyCalendarConfig(body) }
                return
            }
            if type == "onboarding-complete" {
                UserDefaults.standard.set(true, forKey: "Aster.onboardingCompleted")
                DispatchQueue.main.async { self.pushPreferences() }
                return
            }
            if type == "onboarding-reset" {
                UserDefaults.standard.set(false, forKey: "Aster.onboardingCompleted")
                DispatchQueue.main.async { self.pushPreferences() }
                return
            }
            if type == "settings-get" {
                DispatchQueue.main.async { self.pushPreferences() }
                return
            }
            if type == "settings-set-launch", let enabled = body["enabled"] as? Bool {
                DispatchQueue.main.async { self.setLaunchAtLogin(enabled) }
                return
            }
            if type == "settings-open-permissions",
               let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy") {
                DispatchQueue.main.async { NSWorkspace.shared.open(url) }
                return
            }
            if type == "weather-set-city", let city = body["city"] as? String {
                DispatchQueue.main.async { self.setWeatherCity(city) }
                return
            }
            if type == "weather-reset-city" {
                DispatchQueue.main.async { self.setWeatherCity("") }
                return
            }
            if type == "weather-use-location" {
                DispatchQueue.main.async { self.requestPreciseLocation() }
                return
            }
            if type == "weather-get" {
                DispatchQueue.main.async {
                    if let json = self.latestWeatherJSON {
                        self.webView?.evaluateJavaScript("window.__asterWeather && window.__asterWeather(\(json));", completionHandler: nil)
                    } else {
                        self.fetchWeather()
                    }
                }
                return
            }
            if type == "open-url", let raw = body["url"] as? String, let url = URL(string: raw),
               let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http" {
                DispatchQueue.main.async { NSWorkspace.shared.open(url) }
                return
            }
            if type == "open-ai" {
                let id = body["id"] as? String ?? ""
                let raw = body["url"] as? String ?? ""
                DispatchQueue.main.async { self.openAI(id: id, fallback: raw) }
                return
            }
            if type == "usage-get" {
                self.handleUsageGet()
                return
            }
            if type == "local-kb-search", let query = body["query"] as? String {
                let rid = body["requestId"] as? String ?? ""
                self.localKbSearch(query, requestId: rid)
                return
            }
            if type == "local-kb-sources" {
                DispatchQueue.global(qos: .userInitiated).async { self.pushLocalKbSources() }
                return
            }
            if type == "local-kb-remove-folder", let path = body["path"] as? String {
                UserDefaults.standard.set(localKbFolderPaths().filter { $0 != path }, forKey: localKbFoldersKey)
                DispatchQueue.global(qos: .userInitiated).async { self.pushLocalKbSources() }
                return
            }
            if type == "kb-reveal", let path = body["path"] as? String {
                // 只认刚搜出来的文件，页面不能让访达去打开任意路径
                if kbResultPaths.contains(path), FileManager.default.fileExists(atPath: path) {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
                }
                return
            }
            if type == "local-kb-choose-folder" {
                DispatchQueue.main.async { self.chooseLocalKbFolder() }
                return
            }
            if type == "ai-state-get" {
                DispatchQueue.main.async { self.pushAIState() }
                return
            }
            if type == "ai-key-save", let provider = body["provider"] as? String, let key = body["key"] as? String {
                DispatchQueue.main.async {
                    let ok = self.saveAIKey(provider, key)
                    self.pushAIState()
                    if let json = self.jsonString(["provider": provider, "ok": ok]) { self.callPage("__asterAIKeySaved", json) }
                }
                return
            }
            if type == "ai-key-clear", let provider = body["provider"] as? String {
                DispatchQueue.main.async {
                    _ = self.saveAIKey(provider, "")
                    self.pushAIState()
                    if let json = self.jsonString(["provider": provider, "ok": true, "cleared": true]) { self.callPage("__asterAIKeySaved", json) }
                }
                return
            }
            if type == "ai-chat" {
                DispatchQueue.global(qos: .userInitiated).async { self.performAIChat(body) }
                return
            }
            if type == "ai-test" {
                DispatchQueue.global(qos: .userInitiated).async { self.performAITest(body) }
                return
            }
            if type == "set-notch-width", let w = body["width"] as? Double, w.isFinite {
                DispatchQueue.main.async { self.setNotchWidth(CGFloat(w)) }
                return
            }
            if type == "notch-redetect" {
                DispatchQueue.main.async {
                    // 清掉手动宽度，恢复自动测量
                    UserDefaults.standard.removeObject(forKey: "Aster.notchWidthOverride")
                    if let screen = self.placedScreen() ?? self.targetScreen() { self.placeWindow(on: screen) }
                }
                return
            }
            if type == "set-screen-shape", let shape = body["shape"] as? String {
                DispatchQueue.main.async { self.setScreenShape(shape) }
                return
            }
            if type == "links-get" {
                linkQueue.async { self.pushLinks() }
                return
            }
            if type == "set-link", let id = body["id"] as? String, let on = body["on"] as? Bool {
                setLink(id, on)
                return
            }
            if type == "set-screen-mode", let mode = body["mode"] as? String {
                DispatchQueue.main.async {
                    UserDefaults.standard.set(mode == "primary" ? "primary" : "follow", forKey: "Aster.screenMode")
                    self.pushPreferences()
                }
                return
            }
            guard ["send", "command", "stop", "new", "select", "approval", "question", "mira-send"].contains(type) else { return }
            var command: [String: Any] = ["type": type]
            if let text = body["text"] as? String { command["text"] = text }
            if let sessionId = body["sessionId"] as? String { command["sessionId"] = sessionId }
            if let id = body["id"] as? String { command["id"] = id }
            if let choice = body["choice"] as? String { command["choice"] = choice }
            if let selected = body["selected"] as? [String] { command["selected"] = selected }
            if let skip = body["skip"] as? Bool { command["skip"] = skip }
            if let image = body["image"] as? [String: Any] { command["image"] = image }
            if let file = body["file"] as? [String: Any] { command["file"] = file }
            if let line = body["line"] as? String { command["line"] = line }
            if let context = body["context"] as? [String: Any] { command["context"] = context }
            bridge?.enqueue(command)
            return
        }
        func number(_ key: String) -> Double {
            let value = body[key] as? Double ?? 0
            return value.isFinite ? value : 0
        }
        let open = body["open"] as? Bool ?? false
        let view = body["view"] as? String ?? "home"
        let isLocked = body["locked"] as? Bool ?? false
        let isTyping = body["typing"] as? Bool ?? false
        let ext = body["ext"] as? Bool ?? false
        let wingLeftW = number("wingLeftW")
        let wingRightW = number("wingRightW")
        let spinning = body["spinning"] as? Bool ?? false
        let spinX = number("spinX")
        let spinY = number("spinY")
        let spinW = number("spinW")
        let spinH = number("spinH")
        let settingsOpen = body["settingsOpen"] as? Bool ?? false
        let reach = (number("extL"), number("extR"))
        let openH = number("openH")
        DispatchQueue.main.async {
            self.locked = isLocked
            self.typing = isTyping
            let justClosed = self.isOpen && !open
            self.isOpen = open
            self.reachLeft = CGFloat(reach.0)
            self.reachRight = CGFloat(reach.1)
            if openH > 100 { self.openHeight = CGFloat(openH) }
            if justClosed { self.checkMenuBarSoon() }
            if open { self.previewing = false }
            self.compactExt = ext
            self.settingsOpen = settingsOpen
            self.currentView = view
            self.hoverStart = nil
            self.outsideStart = nil
            self.compactShape.isOpen = open
            self.compactShape.setWingWidths(left: CGFloat(wingLeftW), right: CGFloat(wingRightW))
            self.compactShape.notchWidth = self.notchWidth
            self.compactShape.notchHeight = self.notchHeight
            self.compactShape.needsDisplay = true
            let showSpinner = spinning && !open && spinW > 2 && spinH > 2
            self.nativeSpinner.isHidden = !showSpinner
            if showSpinner {
                let height = self.window.contentView?.bounds.height ?? self.webView.bounds.height
                // The spinner has one fixed size; only its center follows the text layout.
                let side: CGFloat = 13
                let centerX = spinX + spinW / 2
                let centerY = height - (spinY + spinH / 2)
                self.nativeSpinner.place(NSRect(x: centerX - side / 2, y: centerY - side / 2, width: side, height: side))
                self.nativeSpinner.setSpinning(true)
            } else {
                self.nativeSpinner.setSpinning(false)
            }
            if open {
                self.window.ignoresMouseEvents = false
            }
            self.updateStatsSampling()
        }
    }

    /// 倒计时结束：响一声。岛收起时页面会在两侧显示「时间到」
    func ringTimer() {
        if let sound = NSSound(named: "Glass") { sound.play() } else { NSSound.beep() }
    }

    /// 在访达里显示随应用附带的集成说明
    func revealIntegration() {
        guard let folder = Bundle.main.resourceURL?.appendingPathComponent("集成/claude-code/README.md"),
              FileManager.default.fileExists(atPath: folder.path) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([folder])
    }

    // MARK: - Native hover / close

    func setupMouseTracking() {
        setHoverInterval(0.1)
    }

    private func setHoverInterval(_ interval: TimeInterval) {
        guard hoverTimer == nil || abs(hoverInterval - interval) > 0.001 else { return }
        hoverTimer?.invalidate()
        hoverInterval = interval
        let timer = Timer(timeInterval: interval, target: self, selector: #selector(pollMouse), userInfo: nil, repeats: true)
        timer.tolerance = interval * 0.15
        RunLoop.main.add(timer, forMode: .common)
        hoverTimer = timer
    }

    /// 鼠标离屏幕顶边多远、在中线左边（负）还是右边（正）
    func pointerMetrics() -> (topY: CGFloat, x: CGFloat)? {
        // 以岛所在的屏幕为准；NSScreen.main 会随焦点窗口变化，多屏时会算错
        guard let screen = placedScreen() else { return nil }
        let p = NSEvent.mouseLocation
        guard p.x >= screen.frame.minX, p.x <= screen.frame.maxX else { return (10_000, 10_000) }
        return (screen.frame.maxY - topInset - p.y, p.x - centerX)
    }

    /// 鼠标在不在收起的岛上：镜头和它两侧的内容，或菜单栏里的胶囊。进入时下边缘收紧一点，离开时放宽一点
    private func overIsland(_ m: (topY: CGFloat, x: CGFloat), staying: Bool) -> Bool {
        let core = hasDetectedNotch ? notchWidth / 2 : 0
        var left = max(core, reachLeft), right = max(core, reachRight), bottom = staying ? notchHeight : notchHeight - 6
        if !hasDetectedNotch, menuBarAway, !staying {
            // 全屏时胶囊收起来了：只有把鼠标顶到屏幕最上沿正中才叫它出来
            left = 90; right = 90; bottom = 2
        }
        return m.topY >= -2 && m.topY <= bottom && m.x >= -left - 8 && m.x <= right + 8
    }

    @objc func pollMouse() {
        // 收起状态下才换屏，展开时不打断
        if window != nil, !isOpen, !previewing, let target = targetScreen(), screenID(target) != placedScreenID {
            placeWindow(on: target)
        }
        guard let window, window.isVisible, let m = pointerMetrics() else { return }
        let near = isOpen || previewing || (m.topY < 150 && abs(m.x) < 420)
        let now = CACurrentMediaTime()
        if m.topY != restingAt.y || m.x != restingAt.x { restingAt = CGPoint(x: m.x, y: m.topY); restingSince = now }
        // 鼠标停着不动时少醒几次，笔记本用电池时更省电
        setHoverInterval(near ? 1.0 / 30.0 : now - restingSince > 4 ? 0.25 : 0.1)
        if now - menuBarCheckedAt > (menuBarAway ? (near ? 0.3 : 1.5) : 4) { checkMenuBar() }
        let inCompact = overIsland(m, staying: false)
        let inOpen = m.topY >= -2 && m.topY <= openHeight + 10 && abs(m.x) <= openWidth / 2 + 20
        let interactive = isOpen ? inOpen : (inCompact || (previewing && overIsland(m, staying: true)))
        if window.ignoresMouseEvents == interactive {
            window.ignoresMouseEvents = !interactive
        }

        if isOpen {
            if inOpen {
                outsideStart = nil
                return
            }
            if locked || typing && window.isKeyWindow && NSApp.isActive {
                outsideStart = nil
                return
            }
            if now < suppressCloseUntil { return }
            if outsideStart == nil {
                outsideStart = now
            } else if now - (outsideStart ?? now) > 0.10 {
                outsideStart = nil
                closeIsland()
            }
        } else {
            let inPreview = previewing && overIsland(m, staying: true)
            // 停在镜头上马上出预览；只是从两侧或胶囊上路过，等一下再说
            let patience = hasDetectedNotch && abs(m.x) <= notchWidth / 2 ? 0.05 : 0.16
            if inCompact || inPreview {
                previewHideStart = nil
                if !previewing {
                    if hoverStart == nil {
                        hoverStart = now
                    } else if now - (hoverStart ?? now) > patience {
                        hoverStart = nil
                        showPreview()
                    }
                }
            } else {
                hoverStart = nil
                if previewing {
                    if previewHideStart == nil {
                        previewHideStart = now
                    } else if now - (previewHideStart ?? now) > 0.10 {
                        previewHideStart = nil
                        hidePreview()
                    }
                }
            }
        }
    }

    func showPreview() {
        guard !previewing else { return }
        previewing = true
        webView?.evaluateJavaScript("window.__asterPreview && window.__asterPreview(true);", completionHandler: nil)
    }

    func hidePreview() {
        guard previewing else { return }
        previewing = false
        webView?.evaluateJavaScript("window.__asterPreview && window.__asterPreview(false);", completionHandler: nil)
    }

    func openIsland() {
        hidePreview()
        webView?.evaluateJavaScript("window.__asterOpen && window.__asterOpen();", completionHandler: nil)
    }

    func closeIsland() {
        webView?.evaluateJavaScript("window.__asterClose && window.__asterClose();", completionHandler: nil)
    }

    func screenshotResult(_ ok: Bool, _ message: String) {
        guard let json = SafeJSON.text([ok, message]) else { return }
        let inner = String(json.dropFirst().dropLast())
        webView?.evaluateJavaScript("window.__asterScreenshotResult && window.__asterScreenshotResult(\(inner));", completionHandler: nil)
    }

    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping ([URL]?) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        panel.begin { response in
            completionHandler(response == .OK ? panel.urls : nil)
        }
    }

    func captureScreenshot() {
        let path = NSTemporaryDirectory() + "aster-shot-\(UUID().uuidString).png"
        NSApp.activate(ignoringOtherApps: true)
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            process.arguments = ["-i", "-x", path]
            do {
                try process.run()
                process.waitUntilExit()
                guard FileManager.default.fileExists(atPath: path) else {
                    if !CGPreflightScreenCaptureAccess() {
                        DispatchQueue.main.async { self.screenshotResult(false, "截屏失败：请检查 Aster 的屏幕录制权限") }
                    }
                    return
                }
                let data = try Data(contentsOf: URL(fileURLWithPath: path))
                try? FileManager.default.removeItem(atPath: path)
                guard !data.isEmpty else {
                    DispatchQueue.main.async { self.screenshotResult(false, "截屏失败：请检查 Aster 的屏幕录制权限") }
                    return
                }
                let dataUrl = "data:image/png;base64," + data.base64EncodedString()
                DispatchQueue.main.async {
                    guard let json = SafeJSON.text([dataUrl, "Aster 截图.png"]) else { return }
                    let inner = String(json.dropFirst().dropLast())
                    self.webView?.evaluateJavaScript("window.__asterAttachScreenshot && window.__asterAttachScreenshot(\(inner));", completionHandler: nil)
                }
            } catch {
                try? FileManager.default.removeItem(atPath: path)
                DispatchQueue.main.async { self.screenshotResult(false, "截屏失败：请检查 Aster 的屏幕录制权限") }
            }
        }
    }

    @objc func openHome() {
        presentIsland(view: "home")
    }

    private func presentIsland(view: String) {
        guard window != nil else { return }
        window.orderFrontRegardless()
        suppressCloseUntil = CACurrentMediaTime() + 2.0
        NSApp.activate(ignoringOtherApps: true)
        webView?.evaluateJavaScript("window.__setView && window.__setView('\(view)'); window.__asterOpen && window.__asterOpen();", completionHandler: nil)
    }

    /// 顶栏的「打开 AI」：装了应用就打开应用，否则打开网页
    func openAI(id: String, fallback: String) {
        let bundles = ["chatgpt": "com.openai.chat",
                       "claude": "com.anthropic.claudefordesktop",
                       "dsh": "com.deepseek.dsh"]
        if let bundle = bundles[id], let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle) {
            if id == "dsh" { openDSH(); return }
            NSWorkspace.shared.openApplication(at: app, configuration: NSWorkspace.OpenConfiguration(), completionHandler: nil)
            return
        }
        guard let url = URL(string: fallback), url.scheme?.lowercased() == "https" else { return }
        NSWorkspace.shared.open(url)
    }

    func openDSH() {
        let bundleID = "com.deepseek.dsh"
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else {
            if let web = URL(string: "https://chat.deepseek.com/") { NSWorkspace.shared.open(web) }
            return
        }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.openApplication(at: url, configuration: configuration) { _, _ in
            // 对方窗口关着、或系统没把它带到前面时，再请系统打开一次
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) {
                guard NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first?.isActive != true else { return }
                let task = Process()
                task.executableURL = URL(fileURLWithPath: "/usr/bin/open")
                task.arguments = ["-b", bundleID]
                try? task.run()
            }
        }
    }

    @objc func requestCalendarPermission() {
        let event = EKEventStore.authorizationStatus(for: .event), reminder = EKEventStore.authorizationStatus(for: .reminder)
        if !calendarRequested || event == .notDetermined || reminder == .notDetermined {
            calendarRequested = false
            setupCalendar()
        } else if event == .denied && reminder == .denied {
            openCalendarPrivacy()                  // 拒绝过以后系统不会再弹窗，只能去设置里打开
        } else {
            pushCalendarData()
            pushPreferences()
        }
    }

    @objc func openChat() {
        openDSH()
    }

    @objc func reload() {
        webView?.reload()
    }

    @objc func toggleVisibility() {
        guard let window else { return }
        if window.isVisible {
            window.orderOut(nil)
        } else {
            window.orderFrontRegardless()
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    @objc func quit() {
        NSApp.terminate(nil)
    }
}

if let flag = CommandLine.arguments.dropFirst().first, ["--claude-hook", "--claude-statusline", "--codex-hook"].contains(flag) {
    Links.runAsHelper(flag)
    exit(0)
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
