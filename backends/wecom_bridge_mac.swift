import ApplicationServices
import Cocoa
import Foundation

let TOOL_VERSION = "2.3.0"

struct ChatMessage: Codable, Equatable {
    let sender: String
    let isMe: Bool? // nil means the AX tree does not identify the author
    let quoted: String
    let text: String
    let timestamp: String
    var direction: String

    init(sender: String, isMe: Bool?, quoted: String, text: String, timestamp: String) {
        self.sender = sender
        self.isMe = isMe
        self.quoted = quoted
        self.text = text
        self.timestamp = timestamp
        self.direction = isMe.map { $0 ? "outgoing" : "incoming" } ?? "unknown"
    }

    var key: MessageKey { MessageKey(text: text, quote: quoted) }
}

struct MessageKey: Codable, Equatable {
    let text: String
    let quote: String
}

struct ReadResult: Codable {
    let ok: Bool
    let activeGroup: String?
    let messages: [ChatMessage]
    let inputValue: String?
    let error: String?
}

struct WatchResult: Codable {
    let ok: Bool
    let chat: String?
    let isDirectMessage: Bool
    let triggered: [ChatMessage]
    let recent: [ChatMessage]
    let error: String?
}

struct SendResult: Codable {
    let ok: Bool
    let method: String?
    let error: String?
}

struct PidInfo: Codable {
    let pid: Int32
    let group: String
    let groups: [String]
    let mentions: [String]
    let selfName: String?
    let triggerMode: String?
    let dmRequireMentions: Bool?
    let startedAt: String
}

struct StatusResult: Codable {
    let ok: Bool
    let running: Bool
    let pid: Int32?
    let group: String?
    let groups: [String]
    let mentions: [String]
    let selfName: String?
    let triggerMode: String?
    let dmRequireMentions: Bool?
    let startedAt: String?
}

struct RuntimeRules: Codable {
    var triggerMode: String      // "default" | "keywords" | "all"
    var mentions: [String]
    var selfName: String
    var dmRequireMentions: Bool
    var updatedAt: String?
}

struct StopResult: Codable {
    let ok: Bool
    let stopped: Bool
    let pid: Int32?
    let message: String
}

struct SavedConfig: Codable {
    let group: String
    let mentions: [String]
    let selfName: String
}

struct DoctorResult: Codable {
    let ok: Bool
    let ready: Bool
    let os: String
    let arch: String
    let version: String
    let accessibilityTrusted: Bool
    let wecomRunning: Bool
    let wecomPid: Int32?
    let mainWindowFound: Bool
    let windowTitles: [String]
    let chatElementsFound: Bool
    let activeGroup: String?
    let isDirectMessage: Bool?
    let geometryUnstable: Bool
    let unknownCount: Int
    let messageCount: Int
    let inputWritable: Bool
    let groupMembers: [String]
    let chatList: [String]
    let watcherRunning: Bool
    let lastConfig: SavedConfig?
    let issues: [String]
    let fixSteps: [String]
}

struct SwitchResult: Codable {
    let ok: Bool
    let activeGroup: String?
    let matchedRow: String?
    let error: String?
}

struct WatchState: Codable {
    var tails: [String: [MessageKey]] = [:]
    var sidebar: [String: String] = [:]
}

// MARK: - CLI Utilities

func printJSON<T: Encodable>(_ obj: T) {
    let enc = JSONEncoder()
    enc.outputFormatting = [.prettyPrinted]
    if let data = try? enc.encode(obj), let str = String(data: data, encoding: .utf8) {
        print(str)
    }
}

func argValue(_ flag: String) -> String? {
    let args = CommandLine.arguments
    if let idx = args.firstIndex(of: flag), idx + 1 < args.count {
        return args[idx + 1]
    }
    return nil
}

func hasFlag(_ flag: String) -> Bool {
    return CommandLine.arguments.contains(flag)
}

func defaultPidFile() -> String {
    if let custom = argValue("--pid-file"), !custom.isEmpty {
        return custom
    }
    let exeURL = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
    let baseDir = exeURL.deletingLastPathComponent().deletingLastPathComponent()
    return baseDir.appendingPathComponent(".wecom_watcher.pid").path
}

// MARK: - PID Lifecycle Management (Easy Start / Status / Stop)

func isProcessAlive(_ pid: Int32) -> Bool {
    if pid <= 0 { return false }
    return kill(pid, 0) == 0 || errno == EPERM
}

func readPidInfo(from path: String) -> PidInfo? {
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return nil }
    return try? JSONDecoder().decode(PidInfo.self, from: data)
}

func stopExistingWatcher(pidFile: String) -> StopResult {
    guard let info = readPidInfo(from: pidFile) else {
        try? FileManager.default.removeItem(atPath: pidFile)
        return StopResult(ok: true, stopped: false, pid: nil, message: "No active watcher found.")
    }
    let oldPid = info.pid
    let selfPid = ProcessInfo.processInfo.processIdentifier
    if oldPid == selfPid || !isProcessAlive(oldPid) {
        try? FileManager.default.removeItem(atPath: pidFile)
        return StopResult(ok: true, stopped: false, pid: nil, message: "Stale PID file cleaned up; no watcher was running.")
    }
    _ = kill(oldPid, SIGTERM)
    for _ in 0..<15 {
        usleep(50_000)
        if !isProcessAlive(oldPid) { break }
    }
    if isProcessAlive(oldPid) {
        _ = kill(oldPid, SIGKILL)
        usleep(50_000)
    }
    try? FileManager.default.removeItem(atPath: pidFile)
    return StopResult(ok: true, stopped: true, pid: oldPid, message: "Stopped watcher process \(oldPid) (group: \(info.group)).")
}

var gActivePidFile: String? = nil

func defaultRuntimeRulesFile() -> String {
    let exeURL = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
    let baseDir = exeURL.deletingLastPathComponent().deletingLastPathComponent()
    return baseDir.appendingPathComponent(".wecom_runtime_rules.json").path
}

func loadRuntimeRules(from path: String) -> RuntimeRules? {
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)) else { return nil }
    return try? JSONDecoder().decode(RuntimeRules.self, from: data)
}

func saveRuntimeRules(_ rules: RuntimeRules, to path: String) {
    if let data = try? JSONEncoder().encode(rules) {
        try? data.write(to: URL(fileURLWithPath: path), options: .atomic)
    }
}

func fileMTime(_ path: String) -> Date? {
    guard let attrs = try? FileManager.default.attributesOfItem(atPath: path) else { return nil }
    return attrs[.modificationDate] as? Date
}

func writeWatcherPid(pidFile: String, groups: [String], mentions: [String], selfName: String, triggerMode: String, dmRequireMentions: Bool, startedAt: String) {
    let info = PidInfo(
        pid: ProcessInfo.processInfo.processIdentifier,
        group: groups.first ?? "",
        groups: groups,
        mentions: mentions,
        selfName: selfName,
        triggerMode: triggerMode,
        dmRequireMentions: dmRequireMentions,
        startedAt: startedAt
    )
    if let data = try? JSONEncoder().encode(info) {
        try? data.write(to: URL(fileURLWithPath: pidFile), options: .atomic)
    }
}

func registerWatcherPid(pidFile: String, groups: [String], mentions: [String], selfName: String, triggerMode: String, dmRequireMentions: Bool) -> String {
    _ = stopExistingWatcher(pidFile: pidFile)
    let startedAt = ISO8601DateFormatter().string(from: Date())
    writeWatcherPid(pidFile: pidFile, groups: groups, mentions: mentions, selfName: selfName, triggerMode: triggerMode, dmRequireMentions: dmRequireMentions, startedAt: startedAt)
    gActivePidFile = pidFile
    signal(SIGTERM) { _ in
        if let f = gActivePidFile { try? FileManager.default.removeItem(atPath: f) }
        exit(0)
    }
    signal(SIGINT) { _ in
        if let f = gActivePidFile { try? FileManager.default.removeItem(atPath: f) }
        exit(0)
    }
    return startedAt
}

func clearWatcherPidIfOwned() {
    guard let f = gActivePidFile else { return }
    if let info = readPidInfo(from: f), info.pid == ProcessInfo.processInfo.processIdentifier {
        try? FileManager.default.removeItem(atPath: f)
    }
}

// MARK: - Optional Webhook HTTP Transport (100% Background, Zero GUI)

func sendViaWebhookText(webhookURL: String, text: String) -> SendResult {
    guard let url = URL(string: webhookURL) else {
        return SendResult(ok: false, method: nil, error: "Invalid webhook URL")
    }
    var req = URLRequest(url: url)
    req.httpMethod = "POST"
    req.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
    let payload: [String: Any] = ["msgtype": "text", "text": ["content": text]]
    guard let body = try? JSONSerialization.data(withJSONObject: payload) else {
        return SendResult(ok: false, method: nil, error: "Failed to encode webhook JSON")
    }
    req.httpBody = body

    let sem = DispatchSemaphore(value: 0)
    var out = SendResult(ok: false, method: nil, error: "Webhook request timed out")
    URLSession.shared.dataTask(with: req) { data, _, err in
        defer { sem.signal() }
        if let e = err {
            out = SendResult(ok: false, method: nil, error: "Webhook network error: \(e.localizedDescription)")
            return
        }
        if let d = data,
           let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
           let errcode = obj["errcode"] as? Int {
            if errcode == 0 {
                out = SendResult(ok: true, method: "webhook_http_text", error: nil)
            } else {
                let errmsg = (obj["errmsg"] as? String) ?? "errcode \(errcode)"
                out = SendResult(ok: false, method: nil, error: "Webhook API error: \(errmsg)")
            }
        } else {
            out = SendResult(ok: true, method: "webhook_http_text", error: nil)
        }
    }.resume()
    _ = sem.wait(timeout: .now() + 15)
    return out
}

func sendViaWebhookFile(webhookURL: String, filePath: String) -> SendResult {
    let fileURL = URL(fileURLWithPath: filePath)
    guard FileManager.default.fileExists(atPath: fileURL.path),
          let fileData = try? Data(contentsOf: fileURL) else {
        return SendResult(ok: false, method: nil, error: "File not found or unreadable: \(filePath)")
    }
    guard let comps = URLComponents(string: webhookURL),
          let key = comps.queryItems?.first(where: { $0.name == "key" })?.value,
          !key.isEmpty,
          let uploadURL = URL(string: "https://qyapi.weixin.qq.com/cgi-bin/webhook/upload_media?key=\(key)&type=file") else {
        return SendResult(ok: false, method: nil, error: "Could not extract 'key' query param from webhook URL")
    }

    let boundary = "----WeComBridge\(UUID().uuidString)"
    var body = Data()
    let filename = fileURL.lastPathComponent
    body.append("--\(boundary)\r\n".data(using: .utf8)!)
    body.append("Content-Disposition: form-data; name=\"media\"; filename=\"\(filename)\"; filelength=\(fileData.count)\r\n".data(using: .utf8)!)
    body.append("Content-Type: application/octet-stream\r\n\r\n".data(using: .utf8)!)
    body.append(fileData)
    body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)

    var uploadReq = URLRequest(url: uploadURL)
    uploadReq.httpMethod = "POST"
    uploadReq.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
    uploadReq.httpBody = body

    let sem1 = DispatchSemaphore(value: 0)
    var mediaId: String? = nil
    var uploadErr: String? = nil
    URLSession.shared.dataTask(with: uploadReq) { data, _, err in
        defer { sem1.signal() }
        if let e = err { uploadErr = e.localizedDescription; return }
        if let d = data, let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
            if let mid = obj["media_id"] as? String, !mid.isEmpty {
                mediaId = mid
            } else {
                uploadErr = (obj["errmsg"] as? String) ?? "upload_media failed"
            }
        }
    }.resume()
    _ = sem1.wait(timeout: .now() + 30)

    guard let mid = mediaId else {
        return SendResult(ok: false, method: nil, error: "Webhook upload_media failed: \(uploadErr ?? "unknown")")
    }

    guard let sendURL = URL(string: webhookURL) else {
        return SendResult(ok: false, method: nil, error: "Invalid webhook URL")
    }
    var sendReq = URLRequest(url: sendURL)
    sendReq.httpMethod = "POST"
    sendReq.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
    sendReq.httpBody = try? JSONSerialization.data(withJSONObject: ["msgtype": "file", "file": ["media_id": mid]])

    let sem2 = DispatchSemaphore(value: 0)
    var out = SendResult(ok: false, method: nil, error: "Webhook file send timed out")
    URLSession.shared.dataTask(with: sendReq) { data, _, err in
        defer { sem2.signal() }
        if let e = err { out = SendResult(ok: false, method: nil, error: e.localizedDescription); return }
        if let d = data, let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any], let ec = obj["errcode"] as? Int, ec != 0 {
            out = SendResult(ok: false, method: nil, error: (obj["errmsg"] as? String) ?? "errcode \(ec)")
        } else {
            out = SendResult(ok: true, method: "webhook_http_file", error: nil)
        }
    }.resume()
    _ = sem2.wait(timeout: .now() + 15)
    return out
}

// MARK: - Accessibility Helpers

func findWeComApp() -> NSRunningApplication? {
    if let app = NSRunningApplication.runningApplications(withBundleIdentifier: "com.tencent.WeWorkMac").first {
        return app
    }
    return NSWorkspace.shared.runningApplications.first {
        let name = ($0.localizedName ?? "").lowercased()
        return name == "企业微信" || name == "wecom" || name == "wxwork"
    }
}

func axString(_ el: AXUIElement, _ attr: String) -> String {
    var ref: CFTypeRef?
    if AXUIElementCopyAttributeValue(el, attr as CFString, &ref) == .success, let s = ref as? String {
        return s
    }
    return ""
}

func axChildren(_ el: AXUIElement) -> [AXUIElement] {
    var ref: CFTypeRef?
    if AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &ref) == .success, let arr = ref as? [AXUIElement] {
        return arr
    }
    return []
}

func axPos(_ el: AXUIElement) -> CGPoint? {
    var ref: CFTypeRef?
    if AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &ref) == .success, let v = ref {
        var pt = CGPoint.zero
        if AXValueGetValue(v as! AXValue, .cgPoint, &pt) { return pt }
    }
    return nil
}

func axSize(_ el: AXUIElement) -> CGSize? {
    var ref: CFTypeRef?
    if AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &ref) == .success, let v = ref {
        var sz = CGSize.zero
        if AXValueGetValue(v as! AXValue, .cgSize, &sz) { return sz }
    }
    return nil
}

func axIsSettable(_ el: AXUIElement, _ attr: String) -> Bool {
    var b: DarwinBoolean = false
    AXUIElementIsAttributeSettable(el, attr as CFString, &b)
    return b.boolValue
}

func getAllWindows(_ pid: pid_t) -> [AXUIElement] {
    let appEl = AXUIElementCreateApplication(pid)
    var winsRef: CFTypeRef?
    guard AXUIElementCopyAttributeValue(appEl, kAXWindowsAttribute as CFString, &winsRef) == .success,
          let wins = winsRef as? [AXUIElement] else {
        return []
    }
    return wins
}

func findMainWindow(_ pid: pid_t) -> AXUIElement? {
    let wins = getAllWindows(pid)
    for w in wins {
        let t = axString(w, kAXTitleAttribute)
        if t == "企业微信" || t.lowercased() == "wecom" {
            return w
        }
    }
    return wins.max { (a, b) in
        let sa = axSize(a) ?? .zero
        let sb = axSize(b) ?? .zero
        return (sa.width * sa.height) < (sb.width * sb.height)
    }
}

struct ChatElements {
    let headerText: String
    let messageTable: AXUIElement
    let inputArea: AXUIElement
    let memberTable: AXUIElement?
}

func findChatElements(_ win: AXUIElement) -> ChatElements? {
    var editableInputs: [(el: AXUIElement, area: CGFloat, y: CGFloat)] = []
    var allTables: [(el: AXUIElement, x: CGFloat, y: CGFloat, w: CGFloat, h: CGFloat)] = []
    var allTextFields: [(el: AXUIElement, val: String, x: CGFloat, y: CGFloat, w: CGFloat)] = []

    var visited = 0
    func walk(_ el: AXUIElement, _ depth: Int) {
        if depth > 10 || visited > 1500 { return }
        visited += 1
        let role = axString(el, kAXRoleAttribute)

        if role == "AXTextArea" && axIsSettable(el, kAXValueAttribute) {
            if let p = axPos(el), let s = axSize(el), s.width > 120 && s.height > 30 {
                editableInputs.append((el, s.width * s.height, p.y))
            }
            return
        }
        if role == "AXTable" {
            if let p = axPos(el), let s = axSize(el), s.width > 80 && s.height > 80 {
                allTables.append((el, p.x, p.y, s.width, s.height))
            }
            return
        }
        if role == "AXTextField" || role == "AXStaticText" {
            let val = axString(el, kAXValueAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
            if !val.isEmpty && val.count < 80, let p = axPos(el), let s = axSize(el) {
                allTextFields.append((el, val, p.x, p.y, s.width))
            }
            return
        }

        for c in axChildren(el) {
            walk(c, depth + 1)
        }
    }

    walk(win, 0)

    guard let inputEntry = editableInputs.max(by: { ($0.y, $0.area) < ($1.y, $1.area) }) else {
        return nil
    }
    let inputEl = inputEntry.el
    let inputPos = axPos(inputEl) ?? .zero
    let inputSize = axSize(inputEl) ?? .zero
    let inputCenterX = inputPos.x + inputSize.width / 2.0

    let msgTableEntry = allTables
        .filter { t in
            let tCenterX = t.x + t.w / 2.0
            return abs(tCenterX - inputCenterX) < max(inputSize.width * 0.6, 150) && t.y < inputPos.y
        }
        .max { ($0.w * $0.h) < ($1.w * $1.h) }

    guard let msgTable = msgTableEntry else { return nil }

    let memberTableEntry = allTables
        .filter { t in t.x >= msgTable.x + msgTable.w - 20 }
        .max { ($0.w * $0.h) < ($1.w * $1.h) }

    let headerEntry = allTextFields
        .filter { tf in
            tf.x >= inputPos.x - 40 && tf.x <= inputPos.x + inputSize.width && tf.y < inputPos.y
        }
        .min { $0.y < $1.y }

    return ChatElements(
        headerText: headerEntry?.val ?? "",
        messageTable: msgTable.el,
        inputArea: inputEl,
        memberTable: memberTableEntry?.el
    )
}

func findLeftChatTable(_ win: AXUIElement) -> AXUIElement? {
    var tables: [(el: AXUIElement, x: CGFloat, w: CGFloat, h: CGFloat)] = []
    var visited = 0
    func walk(_ el: AXUIElement, _ depth: Int) {
        if depth > 8 || visited > 800 { return }
        visited += 1
        if axString(el, kAXRoleAttribute) == "AXTable" {
            if let p = axPos(el), let s = axSize(el), s.width > 100 && s.height > 100 {
                tables.append((el, p.x, s.width, s.height))
            }
            return
        }
        for c in axChildren(el) { walk(c, depth + 1) }
    }
    walk(win, 0)
    return tables.min { $0.x < $1.x }?.el
}

func normalizeSidebarTime(_ t: String) -> String {
    // Ignore relative ticking labels ("刚刚", "1分钟前", "48分钟前") so they never cause phantom chat switches!
    if t == "刚刚" || t.contains("分钟前") || t.contains("秒前") { return "" }
    return t
}

struct SidebarChatEntry {
    let name: String
    let preview: String
    let time: String
    let row: AXUIElement

    var sig: String { "\(preview)||\(normalizeSidebarTime(time))" }
}

func extractSidebarEntries(_ win: AXUIElement) -> [SidebarChatEntry] {
    guard let tbl = findLeftChatTable(win) else { return [] }
    var entries: [SidebarChatEntry] = []
    var seen = Set<String>()
    for row in axChildren(tbl).prefix(35) {
        if axString(row, kAXRoleAttribute) != "AXRow" { continue }
        if let sz = axSize(row), sz.height < 42 { continue }
        guard let cell = axChildren(row).first else { continue }
        var texts: [String] = []
        for c in axChildren(cell) {
            if axString(c, kAXRoleAttribute) == "AXStaticText" {
                let v = axString(c, kAXValueAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
                if !v.isEmpty { texts.append(v) }
            }
        }
        guard let name = texts.first, name.count < 60, !seen.contains(name) else { continue }
        seen.insert(name)
        let preview = texts.count >= 2 ? texts[1] : ""
        let timeStr = texts.count >= 3 ? texts[2] : ""
        entries.append(SidebarChatEntry(name: name, preview: preview, time: timeStr, row: row))
    }
    return entries
}

func extractChatList(_ win: AXUIElement) -> [String] {
    return extractSidebarEntries(win).map { $0.name }
}

func switchGroup(pid: pid_t, targetGroup: String) -> SwitchResult {
    guard let win = findMainWindow(pid), let tbl = findLeftChatTable(win) else {
        return SwitchResult(ok: false, activeGroup: nil, matchedRow: nil, error: "Could not locate WeCom chat list")
    }
    let query = targetGroup.trimmingCharacters(in: .whitespacesAndNewlines)
    var exactRow: (AXUIElement, String)? = nil
    var partialRow: (AXUIElement, String)? = nil

    for row in axChildren(tbl) {
        if axString(row, kAXRoleAttribute) != "AXRow" { continue }
        if let sz = axSize(row), sz.height < 42 { continue }
        guard let cell = axChildren(row).first else { continue }
        for c in axChildren(cell) {
            if axString(c, kAXRoleAttribute) == "AXStaticText" {
                let v = axString(c, kAXValueAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
                if v.isEmpty { continue }
                if v == query {
                    exactRow = (row, v)
                } else if partialRow == nil && v.lowercased().contains(query.lowercased()) {
                    partialRow = (row, v)
                }
                break
            }
        }
        if exactRow != nil { break }
    }

    guard let chosen = exactRow ?? partialRow else {
        return SwitchResult(ok: false, activeGroup: findChatElements(win)?.headerText, matchedRow: nil, error: "在左侧会话列表中未找到「\(query)」（请先在企业微信里滑出或搜索该群）")
    }

    func waitSwitched(_ maxMs: Int) -> String? {
        let steps = max(1, maxMs / 50)
        for _ in 0..<steps {
            usleep(50_000)
            if let cur = findChatElements(win)?.headerText, !cur.isEmpty,
               (cur == chosen.1 || cur == query || cur.lowercased().contains(query.lowercased())) {
                return cur
            }
        }
        return nil
    }

    // Ensure row is scrolled into view before selecting
    AXUIElementPerformAction(chosen.0, "AXScrollToVisible" as CFString)

    // Tier 1: silent background AXSelected
    _ = AXUIElementSetAttributeValue(chosen.0, kAXSelectedAttribute as CFString, kCFBooleanTrue)
    if let matched = waitSwitched(400) {
        return SwitchResult(ok: true, activeGroup: matched, matchedRow: chosen.1, error: nil)
    }

    // Tier 2: silent background AXPress on row and cell
    AXUIElementPerformAction(chosen.0, kAXPressAction as CFString)
    if let cell = axChildren(chosen.0).first {
        AXUIElementPerformAction(cell, kAXPressAction as CFString)
    }
    if let matched = waitSwitched(350) {
        return SwitchResult(ok: true, activeGroup: matched, matchedRow: chosen.1, error: nil)
    }

    // Tier 3: brief foreground click fallback (for macOS/WeCom builds where background AXSelected doesn't open the pane)
    if let app = NSRunningApplication(processIdentifier: pid),
       let p = axPos(chosen.0), let s = axSize(chosen.0), s.width > 10 && s.height > 10 {
        let prevApp = NSWorkspace.shared.frontmostApplication
        app.activate()
        usleep(180_000)
        let clickPt = CGPoint(x: p.x + s.width / 2, y: p.y + s.height / 2)
        let src = CGEventSource(stateID: .hidSystemState)
        CGEvent(mouseEventSource: src, mouseType: .leftMouseDown, mouseCursorPosition: clickPt, mouseButton: .left)?.post(tap: .cghidEventTap)
        usleep(30_000)
        CGEvent(mouseEventSource: src, mouseType: .leftMouseUp, mouseCursorPosition: clickPt, mouseButton: .left)?.post(tap: .cghidEventTap)
        let matched = waitSwitched(450)
        if let pa = prevApp, pa.processIdentifier != pid {
            usleep(60_000)
            pa.activate()
        }
        if let m = matched {
            return SwitchResult(ok: true, activeGroup: m, matchedRow: chosen.1, error: nil)
        }
    }

    let active = findChatElements(win)?.headerText ?? ""
    return SwitchResult(ok: false, activeGroup: active, matchedRow: chosen.1, error: "已定位到「\(chosen.1)」但未能切换右侧聊天窗口（当前仍为「\(active)」）")
}

func extractGroupMembers(from memberTable: AXUIElement?) -> [String] {
    guard let tbl = memberTable else { return [] }
    var members: [String] = []
    for row in axChildren(tbl) {
        if axString(row, kAXRoleAttribute) != "AXRow" { continue }
        guard let cell = axChildren(row).first else { continue }
        var texts: [String] = []
        for c in axChildren(cell) {
            if axString(c, kAXRoleAttribute) == "AXStaticText" {
                let v = axString(c, kAXValueAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
                if !v.isEmpty && v != "群公告" && v != "群主" {
                    texts.append(v)
                }
            }
        }
        if let first = texts.first, !first.contains("http") && first.count < 40 {
            members.append(first)
        }
    }
    return members
}

func looksLikeTimestamp(_ s: String) -> Bool {
    if s.range(of: #"\d:\d"#, options: .regularExpression) != nil { return true }
    if s.contains("昨天") || s.contains("星期") || s.range(of: #"\d+月\d+日"#, options: .regularExpression) != nil { return true }
    return false
}

// A second read rejects transient coordinates, including corrupt zero-sized frames.
func bubbleSide(_ el: AXUIElement, tableX: CGFloat, width: CGFloat) -> Bool? {
    guard let pos = axPos(el), let size = axSize(el),
          pos.x.isFinite, size.width >= 2, size.height > 0,
          width > 0, width < 20000, tableX.isFinite,
          pos == axPos(el), size == axSize(el) else { return nil }
    let left = pos.x - tableX
    let right = width - left - size.width
    guard left >= -2, right >= -2, abs(left - right) > 20 else { return nil }
    return left > right
}

func contactLabel(_ label: String, chat: String) -> Bool {
    guard !chat.isEmpty, label.last == ":" || label.last == "：" else { return false }
    let name = label.dropLast().trimmingCharacters(in: .whitespaces)
    return name == chat || ["(", "（"].contains { bracket in
        let end = bracket == "(" ? ")" : "）"
        return (name.hasPrefix(chat + bracket) && name.hasSuffix(end))
            || name.hasSuffix(bracket + chat + end)
    }
}

func parseMessages(from table: AXUIElement, chatName: String, dm: Bool) -> [ChatMessage] {
    let rows = axChildren(table)
    let tblX = axPos(table)?.x ?? .nan
    let tblW = axSize(table)?.width ?? 0

    var msgs: [ChatMessage] = []
    var lastTimestamp = ""

    for row in rows {
        if axString(row, kAXRoleAttribute) != "AXRow" { continue }
        guard let cell = axChildren(row).first else { continue }
        var sender = ""
        var textAreas: [(text: String, element: AXUIElement)] = []
        var staticTexts: [(text: String, element: AXUIElement)] = []

        for c in axChildren(cell) {
            let role = axString(c, kAXRoleAttribute)
            if role == "AXButton" {
                let title = axString(c, kAXTitleAttribute)
                if !title.isEmpty && title != "按钮" {
                    sender = title
                }
            } else if role == "AXTextArea" {
                let val = axString(c, kAXValueAttribute)
                if !val.isEmpty {
                    textAreas.append((val, c))
                }
            } else if role == "AXStaticText" {
                let val = axString(c, kAXValueAttribute).trimmingCharacters(in: .whitespacesAndNewlines)
                if !val.isEmpty {
                    staticTexts.append((val, c))
                }
            }
        }

        if sender.isEmpty && textAreas.isEmpty {
            if let ts = staticTexts.first, looksLikeTimestamp(ts.text) {
                lastTimestamp = ts.text
                continue
            }
            if !staticTexts.isEmpty {
                let first = staticTexts[0]
                let isRight = bubbleSide(first.element, tableX: tblX, width: tblW)
                msgs.append(ChatMessage(
                    sender: isRight == false && dm ? chatName : "",
                    isMe: isRight,
                    quoted: "",
                    text: "[文件/卡片] \(first.text)",
                    timestamp: lastTimestamp
                ))
            }
            continue
        }

        guard let mainEntry = textAreas.last else { continue }
        let quoted = textAreas.count >= 2 ? textAreas[0].text : ""
        let side = bubbleSide(mainEntry.element, tableX: tblX, width: tblW)
        // A quoted author's label does not establish who wrote the reply.
        let named = dm ? (sender == chatName && !sender.isEmpty ||
            (quoted.isEmpty && staticTexts.contains { contactLabel($0.text, chat: chatName) }))
            : !sender.isEmpty
        let isMe: Bool? = named ? (side == true ? nil : false) : side
        if isMe == false && dm { sender = chatName }

        var rowTs = lastTimestamp
        for st in staticTexts {
            if looksLikeTimestamp(st.text) {
                rowTs = st.text
                lastTimestamp = st.text
                break
            }
        }

        let mainText = mainEntry.text
        if !mainText.isEmpty || !sender.isEmpty {
            msgs.append(ChatMessage(
                sender: sender,
                isMe: isMe,
                quoted: quoted,
                text: mainText,
                timestamp: rowTs
            ))
        }
    }
    return msgs
}

// MARK: - Local Input Injection (Background-First, Zero Mouse Steal for Text)

func postKeyToPid(_ pid: pid_t, keyCode: CGKeyCode, flags: CGEventFlags = []) {
    let src = CGEventSource(stateID: .hidSystemState)
    if let down = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: true),
       let up = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: false) {
        down.flags = flags
        up.flags = flags
        down.postToPid(pid)
        usleep(30_000)
        up.postToPid(pid)
    }
}

func postKeyGlobal(keyCode: CGKeyCode, flags: CGEventFlags = []) {
    let src = CGEventSource(stateID: .hidSystemState)
    if let down = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: true),
       let up = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: false) {
        down.flags = flags
        up.flags = flags
        down.post(tap: .cghidEventTap)
        usleep(30_000)
        up.post(tap: .cghidEventTap)
    }
}

func inputText(_ el: AXUIElement) -> String? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(el, kAXValueAttribute as CFString, &value) == .success else { return nil }
    return value as? String
}

func sendMessage(app: NSRunningApplication, pid: pid_t, targetGroup: String, text: String) -> SendResult {
    if let webhook = argValue("--webhook"), !webhook.isEmpty {
        return sendViaWebhookText(webhookURL: webhook, text: text)
    }
    guard var win = findMainWindow(pid), var els = findChatElements(win) else {
        return SendResult(ok: false, method: nil, error: "Could not locate WeCom main window or chat elements")
    }
    // If not currently on targetGroup, silently switch in background first!
    if els.headerText != targetGroup {
        let sw = switchGroup(pid: pid, targetGroup: targetGroup)
        if sw.ok, let w2 = findMainWindow(pid), let e2 = findChatElements(w2) {
            win = w2
            els = e2
        }
    }
    guard els.headerText == targetGroup else {
        return SendResult(ok: false, method: nil, error: "Active group is '\(els.headerText)', expected '\(targetGroup)'. Aborted for safety.")
    }

    guard let draft = inputText(els.inputArea), draft.isEmpty else {
        return SendResult(ok: false, method: nil, error: "输入框有草稿或无法读取，已取消发送。")
    }
    let setErr = AXUIElementSetAttributeValue(els.inputArea, kAXValueAttribute as CFString, text as CFString)
    if setErr != .success {
        return SendResult(ok: false, method: nil, error: "Failed to set input box value (AXError \(setErr.rawValue))")
    }
    usleep(40_000)

    AXUIElementSetAttributeValue(els.inputArea, kAXFocusedAttribute as CFString, kCFBooleanTrue)
    usleep(30_000)

    guard let current = findChatElements(win), current.headerText == targetGroup,
          CFEqual(current.inputArea, els.inputArea), inputText(current.inputArea) == text,
          inputHasFocus(current.inputArea) else {
        return SendResult(ok: false, method: nil, error: "会话、焦点或输入内容已变化，已取消按键。")
    }
    let useCmd = hasFlag("--cmd-return")
    postKeyToPid(pid, keyCode: 36, flags: useCmd ? [.maskCommand] : [])
    for _ in 0..<10 {
        usleep(100_000)
        guard let active = findChatElements(win), active.headerText == targetGroup,
              CFEqual(active.inputArea, current.inputArea) else { break }
        if inputText(current.inputArea) == "" {
            return SendResult(ok: true, method: useCmd ? "background_cmd_return" : "background_return", error: nil)
        }
    }
    return SendResult(ok: false, method: nil, error: "发送未确认，请检查会话和发送快捷键，勿自动重发。")
}

func inputHasFocus(_ el: AXUIElement) -> Bool {
    var value: CFTypeRef?
    return AXUIElementCopyAttributeValue(el, kAXFocusedAttribute as CFString, &value) == .success
        && (value as? Bool) == true
}

func sendFile(app: NSRunningApplication, pid: pid_t, targetGroup: String, filePath: String) -> SendResult {
    if let webhook = argValue("--webhook"), !webhook.isEmpty {
        return sendViaWebhookFile(webhookURL: webhook, filePath: filePath)
    }
    let url = URL(fileURLWithPath: filePath)
    guard FileManager.default.fileExists(atPath: url.path) else {
        return SendResult(ok: false, method: nil, error: "File not found: \(filePath)")
    }
    guard var win = findMainWindow(pid), var els = findChatElements(win) else {
        return SendResult(ok: false, method: nil, error: "Could not locate WeCom main window")
    }
    if els.headerText != targetGroup {
        let sw = switchGroup(pid: pid, targetGroup: targetGroup)
        if sw.ok, let w2 = findMainWindow(pid), let e2 = findChatElements(w2) {
            win = w2
            els = e2
        }
    }
    guard els.headerText == targetGroup else {
        return SendResult(ok: false, method: nil, error: "Active group is '\(els.headerText)', expected '\(targetGroup)'. Aborted for safety.")
    }

    let escapedPath = url.path.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
    let cbProc = Process()
    cbProc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    cbProc.arguments = ["-e", "set the clipboard to (POSIX file \"\(escapedPath)\")"]
    try? cbProc.run()
    cbProc.waitUntilExit()

    let prevApp = NSWorkspace.shared.frontmostApplication
    app.activate()
    usleep(220_000)

    var method: String? = nil
    if let w2 = findMainWindow(pid), let els2 = findChatElements(w2), els2.headerText == targetGroup {
        if let p = axPos(els2.inputArea), let s = axSize(els2.inputArea) {
            let clickPt = CGPoint(x: p.x + s.width / 2, y: p.y + s.height / 2)
            let src = CGEventSource(stateID: .hidSystemState)
            CGEvent(mouseEventSource: src, mouseType: .leftMouseDown, mouseCursorPosition: clickPt, mouseButton: .left)?.post(tap: .cghidEventTap)
            usleep(30_000)
            CGEvent(mouseEventSource: src, mouseType: .leftMouseUp, mouseCursorPosition: clickPt, mouseButton: .left)?.post(tap: .cghidEventTap)
            usleep(100_000)
        }
        postKeyGlobal(keyCode: 9, flags: [.maskCommand])
        usleep(400_000)
        postKeyGlobal(keyCode: 36, flags: [])
        usleep(350_000)
        method = "posix_clipboard_cmd_v_return"
    }

    if let pa = prevApp, pa.processIdentifier != pid {
        usleep(80_000)
        pa.activate()
    }

    if let m = method {
        return SendResult(ok: true, method: m, error: nil)
    }
    return SendResult(ok: false, method: nil, error: "Failed to paste and send file")
}

// Match the previous tail anywhere, including when older history was prepended.
// Multiple possible anchors, missing context or backwards scrolling are not arrivals.
func additions(_ old: [MessageKey]?, _ now: [MessageKey]) -> Range<Int> {
    let none = now.count..<now.count
    guard let old = old, !now.isEmpty else { return none }
    if old.isEmpty { return 0..<now.count }
    if now.count <= old.count && old.suffix(now.count).elementsEqual(now) { return none }
    if now.starts(with: old) && old.count < 64 { return old.count..<now.count }
    if now.count >= old.count {
        let matches = (0...(now.count - old.count)).filter {
            now[$0..<($0 + old.count)].elementsEqual(old)
        }
        if matches.count == 1 { return (matches[0] + old.count)..<now.count }
        if !matches.isEmpty { return none }
    }
    let maxOverlap = min(now.count, old.count - 1)
    guard maxOverlap >= 2 else { return none }
    for n in stride(from: maxOverlap, through: 2, by: -1) {
        if old.suffix(n).elementsEqual(now.prefix(n)) {
            guard now.prefix(n).contains(where: { $0 != now[0] }) else { return none }
            return n..<now.count
        }
    }
    return none
}

// Keep the last known bottom while the user scrolls back or rows disappear.
func isOlderView(_ old: [MessageKey], _ now: [MessageKey]) -> Bool {
    guard !now.isEmpty, !old.isEmpty else { return false }
    if now.starts(with: old) && now.count > old.count { return false }
    if now.count <= old.count {
        for i in 0...(old.count - now.count) {
            if old[i..<(i + now.count)].elementsEqual(now) { return true }
        }
    }
    guard min(now.count, old.count) >= 2 else { return false }
    return (2...min(now.count, old.count)).contains { n in
        now.suffix(n).elementsEqual(old.prefix(n))
    }
}

func emptyTable(_ table: AXUIElement) -> Bool {
    var value: CFTypeRef?
    return AXUIElementCopyAttributeValue(table, kAXChildrenAttribute as CFString, &value) == .success
        && (value as? [AXUIElement])?.isEmpty == true
}

func unstable(_ a: [ChatMessage], _ b: [ChatMessage]) -> Bool {
    a.map(\.key) == b.map(\.key) && a.map(\.isMe) != b.map(\.isMe)
}

func confirmed(_ a: ChatMessage, _ b: ChatMessage, selfName: String) -> Bool {
    a.key == b.key && a.isMe == false && b.isMe == false && a.sender == b.sender
        && (selfName.isEmpty || b.sender != selfName)
}

func hostArch() -> String {
    var sysinfo = utsname()
    uname(&sysinfo)
    return withUnsafePointer(to: &sysinfo.machine) {
        $0.withMemoryRebound(to: CChar.self, capacity: 1) { String(cString: $0) }
    }
}

func defaultConfigFile() -> String {
    let exeURL = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
    let baseDir = exeURL.deletingLastPathComponent().deletingLastPathComponent()
    return baseDir.appendingPathComponent(".wecom_config.json").path
}

func loadSavedConfig() -> SavedConfig? {
    guard let data = try? Data(contentsOf: URL(fileURLWithPath: defaultConfigFile())) else { return nil }
    return try? JSONDecoder().decode(SavedConfig.self, from: data)
}

func saveConfig(group: String, mentions: [String], selfName: String) {
    let cfg = SavedConfig(group: group, mentions: mentions, selfName: selfName)
    if let data = try? JSONEncoder().encode(cfg) {
        try? data.write(to: URL(fileURLWithPath: defaultConfigFile()))
    }
}

func runDoctor() -> Never {
    let openSettings = hasFlag("--open-settings")
    let waitPerm = hasFlag("--wait-permission")
    let waitSeconds = Int(argValue("--wait-seconds") ?? "45") ?? 45

    var trusted = AXIsProcessTrusted()
    if !trusted && waitPerm {
        // Wait for macOS TCC Accessibility grant propagation (can take 5-45s after user toggles switch)
        let deadline = Date().addingTimeInterval(TimeInterval(max(5, waitSeconds)))
        while !trusted && Date() < deadline {
            sleep(2)
            trusted = AXIsProcessTrusted()
        }
    }

    var issues: [String] = []
    var fixSteps: [String] = []

    if !trusted {
        issues.append("macOS Accessibility permission is NOT granted yet (or still propagating in TCC).")
        fixSteps.append("打开 macOS「系统设置」→「隐私与安全性」→「辅助功能」，勾选当前运行 Agent/终端的应用（如 WorkBuddy、Terminal、豆包、Antigravity 等）。刚勾选后系统生效可能需要几秒到 1 分钟，请运行 doctor --wait-permission 自动等待生效。")
        if openSettings {
            let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(opts)
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
            p.arguments = ["x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"]
            try? p.run()
            p.waitUntilExit()
        }
    }

    let app = findWeComApp()
    let running = app != nil
    let pid = app?.processIdentifier
    if !running {
        issues.append("WeCom (企业微信) is not running.")
        fixSteps.append("请先启动电脑端「企业微信」并登录账号。")
    }

    var winTitles: [String] = []
    var mainWinFound = false
    var chatFound = false
    var activeGroup: String? = nil
    var directChat: Bool?
    var geometryUnstable = false
    var unknownCount = 0
    var msgCount = 0
    var inputWritable = false
    var members: [String] = []
    var chats: [String] = []

    if trusted, let p = pid {
        let wins = getAllWindows(p)
        winTitles = wins.map { axString($0, kAXTitleAttribute) }
        if let mw = findMainWindow(p) {
            mainWinFound = true
            chats = extractChatList(mw)
            if let els = findChatElements(mw) {
                chatFound = true
                activeGroup = els.headerText.isEmpty ? nil : els.headerText
                let fastMode = hasFlag("--fast")
                var msgs = parseMessages(from: els.messageTable, chatName: els.headerText, dm: els.memberTable == nil)
                if !fastMode {
                    for _ in 1..<5 {
                        usleep(60_000)
                        let next = parseMessages(from: els.messageTable, chatName: els.headerText, dm: els.memberTable == nil)
                        if unstable(msgs, next) { geometryUnstable = true }
                        msgs = next
                    }
                }
                directChat = els.memberTable == nil
                msgCount = msgs.count
                unknownCount = msgs.filter { $0.isMe == nil }.count
                if !fastMode && (geometryUnstable || unknownCount > 0) {
                    issues.append("部分消息归属未知或不稳定，监听会跳过无法确认的消息。")
                    fixSteps.append("停留在聊天底部重新运行 doctor，确认 read 中对方消息为 incoming。")
                }
                inputWritable = axIsSettable(els.inputArea, kAXValueAttribute)
                members = extractGroupMembers(from: els.memberTable)
            } else {
                issues.append("WeCom main window found, but chat message list or input box could not be located.")
                fixSteps.append("请点击打开企业微信主窗口，并点进一个具体的群聊界面（确保窗口未最小化且停留在聊天页）。")
            }
        } else {
            issues.append("No visible WeCom window found.")
            fixSteps.append("请将企业微信主窗口从状态栏/最小化状态恢复显示，并点进要监听的群聊。")
        }
    }

    let pidInfo = readPidInfo(from: defaultPidFile())
    let watcherRunning = pidInfo.map { isProcessAlive($0.pid) } ?? false

    let ready = trusted && running && mainWinFound && chatFound && inputWritable
    let res = DoctorResult(
        ok: true,
        ready: ready,
        os: "macOS \(ProcessInfo.processInfo.operatingSystemVersionString)",
        arch: hostArch(),
        version: TOOL_VERSION,
        accessibilityTrusted: trusted,
        wecomRunning: running,
        wecomPid: pid,
        mainWindowFound: mainWinFound,
        windowTitles: winTitles,
        chatElementsFound: chatFound,
        activeGroup: activeGroup,
        isDirectMessage: directChat,
        geometryUnstable: geometryUnstable,
        unknownCount: unknownCount,
        messageCount: msgCount,
        inputWritable: inputWritable,
        groupMembers: members,
        chatList: chats,
        watcherRunning: watcherRunning,
        lastConfig: loadSavedConfig(),
        issues: issues,
        fixSteps: fixSteps
    )
    printJSON(res)
    exit(ready ? 0 : 2)
}

func groupWake(_ text: String, _ name: String) -> Bool {
    if text.contains("库库") { return true }
    guard !name.isEmpty else { return false }
    let pattern = "[@＠]" + NSRegularExpression.escapedPattern(for: name) + #"(?=$|[\s\p{P}\u200B])"#
    return text.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil
}

func runWatch(pid: pid_t, targetGroups: [String]) -> Never {
    let mentionsRaw = argValue("--mentions") ?? ""
    var mentions = mentionsRaw.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    var selfName = argValue("--self-name") ?? ""
    let stateFile = argValue("--state-file") ?? ""
    let pollMs = UInt32(argValue("--poll-ms") ?? "300") ?? 300
    var dmRequireMentions = hasFlag("--dm-require-mentions")
    var triggerMode = argValue("--trigger-mode") ?? (dmRequireMentions ? "keywords" : "default")
    let pidFile = defaultPidFile()
    let rulesFile = defaultRuntimeRulesFile()

    let startedAt = registerWatcherPid(pidFile: pidFile, groups: targetGroups, mentions: mentions, selfName: selfName, triggerMode: triggerMode, dmRequireMentions: dmRequireMentions)
    saveConfig(group: targetGroups.joined(separator: ","), mentions: mentions, selfName: selfName)
    saveRuntimeRules(RuntimeRules(triggerMode: triggerMode, mentions: mentions, selfName: selfName, dmRequireMentions: dmRequireMentions, updatedAt: startedAt), to: rulesFile)
    var lastRulesMTime = fileMTime(rulesFile)

    func hotReloadRulesIfNeeded() {
        guard let mt = fileMTime(rulesFile), mt != lastRulesMTime else { return }
        lastRulesMTime = mt
        guard let r = loadRuntimeRules(from: rulesFile) else { return }
        triggerMode = r.triggerMode
        mentions = r.mentions.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        selfName = r.selfName.trimmingCharacters(in: .whitespaces)
        dmRequireMentions = r.dmRequireMentions
        writeWatcherPid(pidFile: pidFile, groups: targetGroups, mentions: mentions, selfName: selfName, triggerMode: triggerMode, dmRequireMentions: dmRequireMentions, startedAt: startedAt)
    }

    let stream = hasFlag("--stream")
    let stateURL = URL(fileURLWithPath: stateFile)
    var state = WatchState()
    if !stateFile.isEmpty, let data = try? Data(contentsOf: stateURL),
       let saved = try? JSONDecoder().decode(WatchState.self, from: data) {
        state = saved
    }
    func persistState() {
        guard !stateFile.isEmpty else { return }
        do { try JSONEncoder().encode(state).write(to: stateURL, options: .atomic) }
        catch {
            clearWatcherPidIfOwned()
            printJSON(SendResult(ok: false, method: nil, error: "无法保存监听状态，已暂停。"))
            exit(1)
        }
    }
    func emit(_ hit: WatchResult) {
        if stream {
            if let data = try? JSONEncoder().encode(hit) {
                FileHandle.standardOutput.write(data + Data([10]))
            }
        } else {
            clearWatcherPidIfOwned()
            printJSON(hit)
            exit(0)
        }
    }

    func checkChat(_ els: ChatElements, window: AXUIElement, preview: String? = nil) -> (checked: Bool, emitted: Bool) {
        let chat = els.headerText
        let isDM = els.memberTable == nil
        let msgs = parseMessages(from: els.messageTable, chatName: chat, dm: isDM)
        if msgs.isEmpty {
            guard state.tails[chat] == nil, preview == nil, emptyTable(els.messageTable) else { return (false, false) }
            usleep(120_000)
            guard let current = findChatElements(window), current.headerText == chat,
                  emptyTable(current.messageTable) else { return (false, false) }
            state.tails[chat] = []
            persistState()
            return (true, false)
        }
        let keys = msgs.map(\.key)
        let old = state.tails[chat]
        let tail = Array(keys.suffix(64))
        if old == tail { return (true, false) }
        if let old = old, isOlderView(old, keys) { return (true, false) }
        var range = additions(old, keys)
        if old == nil, let preview = preview, !preview.isEmpty, let last = msgs.last,
           preview == last.text || (!last.sender.isEmpty && preview == last.sender + ": " + last.text) {
            range = (msgs.count - 1)..<msgs.count
        }
        usleep(90_000)
        guard let current = findChatElements(window), current.headerText == chat,
              (current.memberTable == nil) == isDM else { return (false, false) }
        let verified = parseMessages(from: current.messageTable, chatName: chat, dm: isDM)
        guard verified.map(\.key) == keys else { return (false, false) }
        state.tails[chat] = tail
        var triggered: [ChatMessage] = []
        for i in range {
            let m = verified[i]
            guard confirmed(msgs[i], m, selfName: selfName) else { continue }
            let trimmed = m.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }

            let lower = trimmed.lowercased()
            let matched: Bool
            if triggerMode == "all" {
                matched = true
            } else if triggerMode == "keywords" {
                matched = trimmed.contains("库库") || mentions.contains { lower.contains($0.lowercased()) }
            } else {
                if isDM ? (!dmRequireMentions || mentions.isEmpty) : groupWake(trimmed, selfName) {
                    matched = true
                } else {
                    matched = mentions.contains { lower.contains($0.lowercased()) }
                }
            }
            if matched { triggered.append(m) }
        }

        persistState()
        if !triggered.isEmpty {
            emit(WatchResult(ok: true, chat: chat, isDirectMessage: isDM, triggered: triggered,
                             recent: Array(verified.suffix(8)), error: nil))
            return (true, true)
        }
        return (true, false)
    }

    func poll() {
        hotReloadRulesIfNeeded()
        guard let curApp = findWeComApp(), let win = findMainWindow(curApp.processIdentifier),
              let active = findChatElements(win) else { return }
        let entries = targetGroups.count == 1 && targetGroups[0] == active.headerText
            ? [] : extractSidebarEntries(win).filter { targetGroups.contains($0.name) }
        let current = active.headerText
        if targetGroups.contains(current) {
            if !checkChat(active, window: win).checked { return }
        }
        var dirty = false
        for entry in entries {
            let previous = state.sidebar[entry.name]
            if previous == entry.sig { continue }
            let oldPreview = previous?.components(separatedBy: "||").first
            let previewChanged = (oldPreview != entry.preview)
            if previous != nil && entry.name != current && previewChanged {
                guard let front = findChatElements(win), inputText(front.inputArea) == "" else { continue }
                let restoreChat = front.headerText
                guard switchGroup(pid: curApp.processIdentifier, targetGroup: entry.name).ok,
                      let next = findChatElements(win), next.headerText == entry.name else { continue }
                let res = checkChat(next, window: win, preview: entry.preview)
                // Restore the chat the user was originally viewing if no reply was triggered (or in stream mode)
                if !restoreChat.isEmpty && restoreChat != entry.name && (!res.emitted || stream) {
                    _ = switchGroup(pid: curApp.processIdentifier, targetGroup: restoreChat)
                }
                if !res.checked { continue }
            }
            state.sidebar[entry.name] = entry.sig
            dirty = true
        }
        if dirty { persistState() }
    }
    while true {
        autoreleasepool { poll() }
        usleep(min(10000, max(100, pollMs)) * 1000)
    }
}

// Offline checks exercise the same parsing decisions and events as watch, without WeCom.
func selfTest() {
    func keys(_ items: [String]) -> [MessageKey] { items.map { MessageKey(text: $0, quote: "") } }
    func msg(_ mine: Bool?, _ who: String = "A") -> ChatMessage {
        ChatMessage(sender: who, isMe: mine, quoted: "", text: "好", timestamp: "")
    }
    let old = keys(["好","好","甲","乙"])
    let next = keys(["甲","乙","好"])
    let tests: [(String, Bool)] = [
        ("same short reply", !isOlderView(keys(["好","好"]), keys(["好","好","好"]))),
        ("first message", additions([], keys(["好"])) == 0..<1),
        ("scroll back", isOlderView(old, keys(["早","好","好","甲"]))),
        ("shrink", isOlderView(old, keys(["好","甲"]))),
        ("return to bottom", additions(old, old).isEmpty),
        ("append after scroll", !isOlderView(old, old + keys(["新"]))),
        ("startup", additions(nil, old).isEmpty),
        ("unchanged", additions(old, old).isEmpty),
        ("history", additions(old, keys(["早"]) + old).isEmpty),
        ("repeat", additions(old, old + keys(["乙","乙"])) == 4..<6),
        ("sliding", additions(old, next) == 2..<3),
        ("lost anchor", additions(old, keys(["新"])).isEmpty),
        ("unstable", unstable([msg(true)], [msg(false)])),
        ("no replay", additions([msg(true).key], [msg(false).key]).isEmpty),
        ("mention", groupWake("@小明 你好", "小明")),
        ("other", !groupWake("@小明哥 你好", "小明")),
        ("default", groupWake("库库在吗", "")),
        ("bare", !groupWake("小明", "小明")),
        ("manual", !confirmed(msg(true), msg(true), selfName: "")),
        ("unknown", !confirmed(msg(nil), msg(nil), selfName: "")),
        ("flip", !confirmed(msg(true), msg(false), selfName: "")),
        ("self", !confirmed(msg(false), msg(false), selfName: "A")),
        ("incoming", confirmed(msg(false), msg(false), selfName: "")),
        ("alias", contactLabel("张三(小张):", chat: "张三")),
        ("wrong name", !contactLabel("张三丰:", chat: "张三")),
        ("two chats", (try? JSONDecoder().decode(WatchState.self, from: JSONEncoder().encode(
            WatchState(tails: ["A": old, "B": next]))).tails["B"]) == next)
    ]
    let failures = tests.filter { !$0.1 }.map { $0.0 }
    printJSON(["passed": tests.count - failures.count, "failed": failures.count])
    if !failures.isEmpty { print(failures); exit(1) }
}

// MARK: - Main

let cmd = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "doctor"
if cmd == "--version" || cmd == "version" {
    print(TOOL_VERSION)
    exit(0)
}
if cmd == "self-test" { selfTest(); exit(0) }
if cmd == "doctor" {
    runDoctor()
}
if cmd == "status" {
    let pf = defaultPidFile()
    if let info = readPidInfo(from: pf), isProcessAlive(info.pid) {
        printJSON(StatusResult(ok: true, running: true, pid: info.pid, group: info.group, groups: info.groups, mentions: info.mentions, selfName: info.selfName, triggerMode: info.triggerMode, dmRequireMentions: info.dmRequireMentions, startedAt: info.startedAt))
    } else {
        try? FileManager.default.removeItem(atPath: pf)
        printJSON(StatusResult(ok: true, running: false, pid: nil, group: nil, groups: [], mentions: [], selfName: nil, triggerMode: nil, dmRequireMentions: nil, startedAt: nil))
    }
    exit(0)
}
if cmd == "stop" {
    let res = stopExistingWatcher(pidFile: defaultPidFile())
    printJSON(res)
    exit(0)
}

// Allow pure webhook send / send-file even without checking WeCom window
if cmd == "send", let webhook = argValue("--webhook"), !webhook.isEmpty {
    guard let text = argValue("--text"), !text.isEmpty else {
        printJSON(SendResult(ok: false, method: nil, error: "Missing --text"))
        exit(1)
    }
    let res = sendViaWebhookText(webhookURL: webhook, text: text)
    printJSON(res)
    exit(res.ok ? 0 : 1)
}
if cmd == "send-file", let webhook = argValue("--webhook"), !webhook.isEmpty {
    guard let path = argValue("--file"), !path.isEmpty else {
        printJSON(SendResult(ok: false, method: nil, error: "Missing --file"))
        exit(1)
    }
    let res = sendViaWebhookFile(webhookURL: webhook, filePath: path)
    printJSON(res)
    exit(res.ok ? 0 : 1)
}

let targetGroup = argValue("--group") ?? ""
let groupsRaw = argValue("--groups") ?? ""
var targetGroups = groupsRaw.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
if targetGroups.isEmpty && !targetGroup.isEmpty {
    targetGroups = targetGroup.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
}
guard let app = findWeComApp() else {
    printJSON(ReadResult(ok: false, activeGroup: nil, messages: [], inputValue: nil, error: "WeCom (企业微信) is not running"))
    exit(1)
}
let pid = app.processIdentifier

switch cmd {
case "read":
    guard let win = findMainWindow(pid), let els = findChatElements(win) else {
        printJSON(ReadResult(ok: false, activeGroup: nil, messages: [], inputValue: nil, error: "Could not locate WeCom main window or chat elements. Run 'doctor' to diagnose."))
        exit(1)
    }
    let msgs = parseMessages(from: els.messageTable, chatName: els.headerText, dm: els.memberTable == nil)
    let inputVal = axString(els.inputArea, kAXValueAttribute)
    printJSON(ReadResult(ok: true, activeGroup: els.headerText, messages: msgs, inputValue: inputVal, error: nil))

case "switch-group":
    guard !targetGroup.isEmpty else {
        printJSON(SwitchResult(ok: false, activeGroup: nil, matchedRow: nil, error: "Missing --group"))
        exit(1)
    }
    let res = switchGroup(pid: pid, targetGroup: targetGroup)
    printJSON(res)
    if !res.ok { exit(1) }

case "send":
    guard !targetGroup.isEmpty else {
        printJSON(SendResult(ok: false, method: nil, error: "Missing --group"))
        exit(1)
    }
    guard let text = argValue("--text"), !text.isEmpty else {
        printJSON(SendResult(ok: false, method: nil, error: "Missing --text"))
        exit(1)
    }
    let res = sendMessage(app: app, pid: pid, targetGroup: targetGroup, text: text)
    printJSON(res)
    if !res.ok { exit(1) }

case "send-file":
    guard !targetGroup.isEmpty else {
        printJSON(SendResult(ok: false, method: nil, error: "Missing --group"))
        exit(1)
    }
    guard let path = argValue("--file"), !path.isEmpty else {
        printJSON(SendResult(ok: false, method: nil, error: "Missing --file"))
        exit(1)
    }
    let res = sendFile(app: app, pid: pid, targetGroup: targetGroup, filePath: path)
    printJSON(res)
    if !res.ok { exit(1) }

case "watch":
    guard !targetGroups.isEmpty else {
        printJSON(WatchResult(ok: false, chat: nil, isDirectMessage: false, triggered: [], recent: [], error: "Missing --group or --groups"))
        exit(1)
    }
    runWatch(pid: pid, targetGroups: targetGroups)

case "reply-and-watch":
    guard !targetGroup.isEmpty else {
        printJSON(SendResult(ok: false, method: nil, error: "Missing --group (target chat to reply to)"))
        exit(1)
    }
    guard let text = argValue("--text"), !text.isEmpty else {
        printJSON(SendResult(ok: false, method: nil, error: "Missing --text"))
        exit(1)
    }
    let res = sendMessage(app: app, pid: pid, targetGroup: targetGroup, text: text)
    if !res.ok {
        printJSON(res)
        exit(1)
    }
    let watchTargets = targetGroups.isEmpty ? [targetGroup] : targetGroups
    runWatch(pid: pid, targetGroups: watchTargets)

default:
    print("Unknown command: \(cmd). Valid commands: self-test, doctor, status, stop, read, send, send-file, watch, reply-and-watch")
    exit(1)
}
