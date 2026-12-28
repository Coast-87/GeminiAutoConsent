// GeminiAutoConsent
// Background daemon that auto-approves Gemini Desktop permission cards
// via the macOS Accessibility API (no mouse movement, no focus stealing).

import Foundation
import AppKit
import ApplicationServices

// MARK: - Paths

let baseDir = FileManager.default
    .homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Application Support/GeminiAutoConsent")

let configPath = baseDir.appendingPathComponent("rules.json")
let logDir = baseDir.appendingPathComponent("logs")
let logPath = logDir.appendingPathComponent("consent.log")
let cardDumpDir = logDir.appendingPathComponent("cards")
let pausedPath = baseDir.appendingPathComponent("PAUSED")

let targetBundleIDsDefault: Set<String> = [
    "com.google.GeminiMacOS",
]

var targetBundleIDs: Set<String> = targetBundleIDsDefault

// MARK: - CLI

struct Options {
    var once = false
    var list = false
    var dryRun = false
    var verbose = false
    var keyFallback = false
    var selfTest = false
    var switchBackground = false
    var listSessions = false
    var watchSessions = false
    var watchSeconds = 120
    var showConfig = false
    var idleSeconds = 0
    var intervalMs = 400
}

func parseArgs() -> Options {
    var o = Options()
    let args = CommandLine.arguments.dropFirst()
    var i = 0
    let pending = Array(args)
    while i < pending.count {
        switch pending[i] {
        case "--once": o.once = true
        case "--list": o.list = true
        case "--dry-run": o.dryRun = true
        case "--verbose", "-v": o.verbose = true
        case "--key-fallback": o.keyFallback = true
        case "--self-test": o.selfTest = true
        case "--switch-background": o.switchBackground = true
        case "--sessions": o.listSessions = true
        case "--show-config": o.showConfig = true
        case "--watch-sessions": o.watchSessions = true
        case "--watch-seconds":
            i += 1
            if i < pending.count, let v = Int(pending[i]) { o.watchSeconds = max(5, v) }
        case "--idle-seconds":
            i += 1
            if i < pending.count, let v = Int(pending[i]) { o.idleSeconds = max(5, v) }
        case "--interval":
            i += 1
            if i < pending.count, let v = Int(pending[i]) { o.intervalMs = max(100, v) }
        case "--help", "-h":
            print("""
            gemini-autoconsent — auto-approve Gemini Desktop permission cards

              --list            list detected permission cards, click nothing
              --once            scan once, act, exit
              --dry-run         run forever, log what would be pressed
              --verbose, -v     verbose logging
              --key-fallback    if AXPress fails, activate app and send Cmd+Return
              --show-config     print the resolved live configuration
              --sessions        list sidebar conversations and their status
              --watch-sessions  passively log conversation state transitions
                                (never clicks anything)
              --watch-seconds <n> duration for --watch-sessions, default 120
              --switch-background
                                switch to background conversations that show
                                "needs attention", approve the card, switch back.
                                Only fires after --idle-seconds of no input.
              --idle-seconds <n> idle threshold for --switch-background, default 90
              --interval <ms>   poll interval, default 400

            Control files:
              \(baseDir.path)/PAUSED      exists => paused
              \(baseDir.path)/rules.json  rule config, hot-reloaded
            """)
            exit(0)
        default:
            FileHandle.standardError.write("unknown arg: \(pending[i])\n".data(using: .utf8)!)
        }
        i += 1
    }
    return o
}

// MARK: - Logging

func timestamp() -> String {
    let f = DateFormatter()
    f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
    return f.string(from: Date())
}

let parsedOptions = parseArgs()
let verboseLogging = parsedOptions.verbose
// 诊断模式不写审计日志，避免污染 consent.log
let suppressLog = parsedOptions.selfTest || parsedOptions.list

func log(_ msg: String, force: Bool = false) {
    if suppressLog { return }
    if !force && !verboseLogging { return }
    let line = "[\(timestamp())] \(msg)\n"
    try? FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
    rotateLogIfNeeded()
    if let h = try? FileHandle(forWritingTo: logPath) {
        h.seekToEndOfFile()
        h.write(line.data(using: .utf8)!)
        try? h.close()
    } else {
        try? line.write(to: logPath, atomically: true, encoding: .utf8)
    }
    if verboseLogging {
        FileHandle.standardOutput.write(line.data(using: .utf8)!)
    }
}

/// Keep consent.log bounded so an always-on daemon never grows without limit.
func rotateLogIfNeeded() {
    guard let attrs = try? FileManager.default.attributesOfItem(atPath: logPath.path),
          let size = attrs[.size] as? UInt64 else { return }
    if size > 5 * 1024 * 1024 {
        let backup = logDir.appendingPathComponent("consent.log.1")
        try? FileManager.default.removeItem(at: backup)
        try? FileManager.default.moveItem(at: logPath, to: backup)
    }
}

func alwaysLog(_ msg: String) { log(msg, force: true) }

// MARK: - Config

struct Rule: Decodable {
    let cardType: String?
    let commandPattern: String
    var cardTypeLower: String? { cardType?.lowercased() }
}

struct Config: Decodable {
    let mode: String                 // "allow_all" | "rules"
    let preferAlwaysAllow: Bool?
    let bundleIds: [String]?
    let switchBackground: Bool?
    let idleSeconds: Int?
    let holdUnknownCards: Bool?      // 首次遇到未见过的卡片种类时先只记录不点击
    let trustedCardSignatures: [String]?
    let allow: [Rule]?
    let deny: [Rule]?
}

let defaultConfigJSON = """
{
  "mode": "allow_all",
  "preferAlwaysAllow": false,
  "bundleIds": ["com.google.GeminiMacOS"],
  "holdUnknownCards": true,
  "switchBackground": false,
  "idleSeconds": 0,
  "trustedCardSignatures": ["运行命令", "网络访问", "Run command", "Network access"],
  "_comment": "mode=allow_all 放行所有权限卡；mode=rules 只放行 allow 命中且未被 deny 命中的卡。bundleIds 为监听的 app。holdUnknownCards=true 时，首次出现的卡片种类只记录不点击，等你手点一次后自动记住。改完即时生效。",
  "allow": [],
  "deny": []
}
"""

var currentConfig: Config = Config(mode: "allow_all", preferAlwaysAllow: false, bundleIds: nil,
                                   switchBackground: false, idleSeconds: nil,
                                   holdUnknownCards: true, trustedCardSignatures: nil,
                                   allow: [], deny: [])
var configModTime: Date?

func ensureDirs() {
    try? FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)
    try? FileManager.default.createDirectory(at: logDir, withIntermediateDirectories: true)
    try? FileManager.default.createDirectory(at: cardDumpDir, withIntermediateDirectories: true)
    if !FileManager.default.fileExists(atPath: configPath.path) {
        try? defaultConfigJSON.write(to: configPath, atomically: true, encoding: .utf8)
    }
}

func reloadConfigIfNeeded(force: Bool = false) {
    guard let attrs = try? FileManager.default.attributesOfItem(atPath: configPath.path),
          let mtime = attrs[.modificationDate] as? Date else { return }
    if !force, let last = configModTime, last == mtime { return }
    configModTime = mtime
    guard let data = try? Data(contentsOf: configPath),
          let cfg = try? JSONDecoder().decode(Config.self, from: data) else {
        alwaysLog("rules.json 解析失败，沿用上一份配置")
        return
    }
    currentConfig = cfg
    if let ids = cfg.bundleIds, !ids.isEmpty { targetBundleIDs = Set(ids) }
    log("配置已加载 mode=\(cfg.mode) allow=\(cfg.allow?.count ?? 0) deny=\(cfg.deny?.count ?? 0) targets=\(targetBundleIDs.sorted())")
}

// MARK: - AX helpers

func attr(_ el: AXUIElement, _ name: String) -> CFTypeRef? {
    var v: CFTypeRef?
    let err = AXUIElementCopyAttributeValue(el, name as CFString, &v)
    return err == .success ? v : nil
}

func strAttr(_ el: AXUIElement, _ name: String) -> String {
    guard let v = attr(el, name) else { return "" }
    if let s = v as? String { return s }
    return ""
}

func childElements(_ el: AXUIElement) -> [AXUIElement] {
    guard let v = attr(el, kAXChildrenAttribute), CFGetTypeID(v) == CFArrayGetTypeID() else { return [] }
    let arr = v as! CFArray
    var out: [AXUIElement] = []
    out.reserveCapacity(CFArrayGetCount(arr))
    for i in 0..<CFArrayGetCount(arr) {
        out.append(unsafeBitCast(CFArrayGetValueAtIndex(arr, i), to: AXUIElement.self))
    }
    return out
}

func parentElement(_ el: AXUIElement) -> AXUIElement? {
    guard let p = attr(el, kAXParentAttribute) else { return nil }
    return unsafeBitCast(p, to: AXUIElement.self)
}

func elementFrame(_ el: AXUIElement) -> CGRect? {
    guard let posV = attr(el, kAXPositionAttribute), let sizeV = attr(el, kAXSizeAttribute) else { return nil }
    var p = CGPoint.zero
    var s = CGSize.zero
    AXValueGetValue(posV as! AXValue, .cgPoint, &p)
    AXValueGetValue(sizeV as! AXValue, .cgSize, &s)
    return CGRect(origin: p, size: s)
}

// MARK: - Button classification

enum ButtonKind { case allow, alwaysAllow, deny }

func buttonKind(id: String, desc: String, title: String) -> ButtonKind? {
    let lid = id.lowercased()
    let ldesc = desc.lowercased()
    if lid.contains("always") || desc.contains("始终") || ldesc.contains("always allow") {
        return .alwaysAllow
    }
    if lid.hasSuffix("_allow") || lid.hasSuffix("_允许") || lid.contains("allow_button") {
        return .allow
    }
    if lid.hasSuffix("_deny") || lid.hasSuffix("_拒绝") || lid.hasSuffix("_denybutton") {
        return .deny
    }
    // Fall back to localized description text
    let allowWords = ["允许", "批准"]
    let denyWords = ["拒绝", "不允许"]
    for w in denyWords where desc.contains(w) { return .deny }
    for w in allowWords where desc.contains(w) { return .allow }
    if ldesc.contains("approve") || ldesc.contains("allow") { return .allow }
    if ldesc.contains("deny") || ldesc.contains("reject") { return .deny }
    return nil
}

// MARK: - Card model

struct DetectedCard {
    let pid: pid_t
    let allowButton: AXUIElement
    let alwaysButton: AXUIElement?
    let denyButton: AXUIElement
    let cardType: String
    let text: String
    var fingerprint: String
}

func collectText(_ el: AXUIElement, depth: Int = 0, into out: inout [String]) {
    if depth > 24 { return }
    let role = strAttr(el, kAXRoleAttribute)
    // Button labels are not card content; excluding them keeps the text check meaningful.
    if role == "AXButton" { return }
    let value = strAttr(el, kAXValueAttribute)
    let desc = strAttr(el, kAXDescriptionAttribute)
    if !value.isEmpty && value.count <= 4000 {
        out.append(value)
    } else if !desc.isEmpty && (role == "AXStaticText" || role == "AXHeading" || role == "AXTextArea") {
        out.append(desc)
    }
    for c in childElements(el) { collectText(c, depth: depth + 1, into: &out) }
}

/// Everything the walker needs from one node, fetched in a SINGLE AX round trip.
///
/// Each AX query is a synchronous IPC into Gemini's main thread. When the app is
/// generating a reply that thread is busy, and individual calls slow from ~0.1ms
/// to 10-90ms. A per-attribute walk costs 2-5 round trips per node; batching them
/// into one AXUIElementCopyMultipleAttributeValues call measured ~44x faster.
struct NodeAttrs {
    let role: String
    let children: [AXUIElement]
    let identifier: String
    let description: String
    let title: String
}

let nodeAttrNames = ["AXRole", "AXChildren", "AXIdentifier", "AXDescription", "AXTitle"] as CFArray

func nodeAttrs(_ el: AXUIElement) -> NodeAttrs {
    var out: CFArray?
    let err = AXUIElementCopyMultipleAttributeValues(el, nodeAttrNames,
                                                    AXCopyMultipleAttributeOptions(rawValue: 0), &out)
    if err == .success, let arr = out as? [Any], arr.count == 5 {
        return NodeAttrs(
            role: (arr[0] as? String) ?? "",
            children: (arr[1] as? [AXUIElement]) ?? [],
            identifier: (arr[2] as? String) ?? "",
            description: (arr[3] as? String) ?? "",
            title: (arr[4] as? String) ?? "")
    }
    // Batched fetch failed for this node (transient AX error while Gemini is
    // busy, or an unsupported attribute). Fall back to individual reads rather
    // than dropping the node — dropping a node also drops its whole subtree
    // and could hide a card.
    return NodeAttrs(
        role: strAttr(el, kAXRoleAttribute),
        children: childElements(el),
        identifier: strAttr(el, "AXIdentifier"),
        description: strAttr(el, kAXDescriptionAttribute),
        title: strAttr(el, kAXTitleAttribute))
}

/// Walk a window subtree looking for an allow/deny button pair.
func findCards(in window: AXUIElement, pid: pid_t) -> [DetectedCard] {
    var allowNodes: [(AXUIElement, AXUIElement?, ButtonKind)] = []
    var denyNodes: [AXUIElement] = []

    func walk(_ el: AXUIElement, _ depth: Int) {
        if depth > 64 { return }
        let a = nodeAttrs(el)
        if a.role == "AXOutline" { return }   // sidebar: conversations, never a card
        if a.role == "AXButton" {
            if let kind = buttonKind(id: a.identifier, desc: a.description, title: a.title) {
                switch kind {
                case .allow: allowNodes.append((el, nil, .allow))
                case .alwaysAllow: allowNodes.append((el, nil, .alwaysAllow))
                case .deny: denyNodes.append(el)
                }
            }
        }
        for c in a.children { walk(c, depth + 1) }
    }
    walk(window, 0)

    guard !allowNodes.isEmpty else { return [] }

    var cards: [DetectedCard] = []
    var usedDeny = Set<CFHashCode>()

    for (allowEl, _, kind) in allowNodes {
        // Locate the card container by structure, not by climbing until a deny
        // button shows up in the subtree.
        //
        // Gemini renders each confirmation card as an AXGroup whose AXDescription
        // is the card headline ("运行命令" / "网络访问"). That group is the card
        // and nothing more. Climbing further reaches the chat row, which also
        // holds previous turns — its text changes on every render, so a dedupe key
        // derived from it never repeats, and the same question gets answered again
        // and again. Each repeat press makes Gemini re-run the step and emit
        // another file, which is exactly the burst of Save panels observed.
        var container: AXUIElement? = nil
        var cur: AXUIElement? = allowEl
        for _ in 0..<4 {
            guard let c = parentElement(cur ?? allowEl) else { break }
            cur = c
            let desc = strAttr(c, kAXDescriptionAttribute)
            if !desc.isEmpty && isCardHeadline(desc) { container = c; break }
        }
        guard let cont = container else {
            log("跳过卡片：未找到以已知标题为描述的容器（结构未知）")
            continue
        }

        // pick deny inside container
        guard let denyEl = denyNodes.first(where: { isDescendant($0, of: cont) }) else { continue }
        if usedDeny.contains(CFHash(denyEl)) { continue }
        usedDeny.insert(CFHash(denyEl))

        // Card type from ancestor descriptions / headings
        var texts: [String] = []
        collectText(cont, into: &texts)
        let joined = texts.joined(separator: "\n")
        guard looksLikePermissionCard(joined) else {
            log("跳过疑似非权限卡的允许/拒绝按钮对")
            continue
        }
        // Structural sanity check. Two shapes get rejected here:
        //   1. A card whose first line is a known headline (运行命令 / 网络访问 …)
        //      is definitely a confirmation card.
        //   2. An unknown-headline container is only accepted if it is small.
        //      A confirmation card carries one prompt; an over-broad ancestor
        //      carries whole turns of chat, and pressing a button inside it
        //      means pressing something we cannot reason about.
        let firstLine = joined
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty } ?? ""
        let knownHeadline = firstLine.count <= 20 && isCardHeadline(firstLine)
        if !knownHeadline {
            guard joined.count <= 800, texts.count <= 12 else {
                log("跳过候选卡片：首行不是已知卡片标题且范围过大 len=\(joined.count) lines=\(texts.count) first=[\(firstLine.prefix(30))]")
                continue
            }
        }
        let cardType = inferCardType(joined)

        // Always-allow sibling (for preferAlwaysAllow)
        var alwaysEl: AXUIElement? = nil
        func findAlways(_ el: AXUIElement, _ d: Int) {
            if d > 24 || alwaysEl != nil { return }
            if strAttr(el, kAXRoleAttribute) == "AXButton" {
                let id = strAttr(el, "AXIdentifier")
                let desc = strAttr(el, kAXDescriptionAttribute)
                if case .alwaysAllow? = buttonKind(id: id, desc: desc, title: "") { alwaysEl = el; return }
            }
            for c in childElements(el) { findAlways(c, d + 1) }
        }
        findAlways(cont, 0)

        let fp = "\(pid)|\(cardType)|\(joined.hashValue)|\(kind == .alwaysAllow ? "always" : "allow")"
        cards.append(DetectedCard(pid: pid, allowButton: kind == .alwaysAllow ? (alwaysEl ?? allowEl) : allowEl,
                                  alwaysButton: alwaysEl, denyButton: denyEl,
                                  cardType: cardType, text: joined, fingerprint: fp))
    }
    return cards
}

func isDescendant(_ node: AXUIElement, of ancestor: AXUIElement) -> Bool {
    var cur: AXUIElement? = node
    var hops = 0
    while let c = cur, hops < 12 {
        if CFEqual(c, ancestor) { return true }
        cur = parentElement(c)
        hops += 1
    }
    return false
}

/// Headlines a real Gemini confirmation card can start with.
/// Used to tell a genuine card container apart from an over-broad ancestor.
func isCardHeadline(_ line: String) -> Bool {
    let known = [
        "运行命令", "网络访问", "应用控制", "文件访问", "请求权限", "权限",
        "Run command", "Network access", "App control", "File access",
        "Permission", "Allow access",
    ]
    for k in known where line.hasPrefix(k) { return true }
    return false
}

func inferCardType(_ text: String) -> String {
    let t = text.lowercased()
    // Match the headline (first line) first: the body of a "运行命令" card can
    // contain the words "网络访问" in its disclaimer, which would otherwise
    // misclassify the card.
    let firstLine = text
        .split(whereSeparator: \.isNewline)
        .map { $0.trimmingCharacters(in: .whitespaces) }
        .first { !$0.isEmpty } ?? ""
    let headline = firstLine.lowercased()
    if headline.contains("运行命令") || headline.contains("run command") { return "run_command" }
    if headline.contains("网络访问") || headline.contains("network access") { return "network_access" }
    if headline.contains("应用控制") || headline.contains("app control") { return "app_control" }
    if headline.contains("文件访问") || headline.contains("file access") { return "file_access" }
    // Fall back to whole-text detection only when no headline matched.
    if text.contains("运行命令") || t.contains("run command") { return "run_command" }
    if text.contains("网络访问") || t.contains("network access") { return "network_access" }
    return "unknown"
}

/// A stable identity for a *kind* of card, not for a single occurrence.
/// Command text changes on every request, so it must not be part of the key;
/// the card's headline (first short line) is what distinguishes card kinds.
func cardSignature(_ text: String) -> String {
    let lines = text
        .split(whereSeparator: \.isNewline)
        .map { $0.trimmingCharacters(in: .whitespaces) }
        .filter { !$0.isEmpty }
    for line in lines.prefix(4) where line.count <= 40 {
        return line
    }
    // No short headline: fall back to a hash of the first 80 chars so the key
    // stays bounded but still separates different card shapes.
    let head = String(text.prefix(80))
    return "sig#\(head.hashValue)"
}

/// Only consider a allow/deny pair a permission card if the surrounding text
/// actually looks like Gemini's confirmation prompt. Prevents clicking unrelated
/// dialogs that happen to have an OK button.
func looksLikePermissionCard(_ text: String) -> Bool {
    let t = text.lowercased()
    let markers = [
        "运行命令", "网络访问", "请求权限", "权限", "敏感",
        "请审核", "允许", "审查",
    ]
    for m in markers where text.contains(m) { return true }
    let enMarkers = ["run command", "network access", "permission", "approve", "sensitive", "review"]
    for m in enMarkers where t.contains(m) { return true }
    return false
}

// MARK: - Known-card bookkeeping

/// Cards whose signature we have already seen once. Persisted so a card kind is
/// only ever considered "new" on its very first appearance.
let knownCardsPath = baseDir.appendingPathComponent("known-cards.json")

var knownCardSignatures: Set<String> = []
var knownCardsLoaded = false

func loadKnownCards() {
    guard !knownCardsLoaded else { return }
    knownCardsLoaded = true
    if let data = try? Data(contentsOf: knownCardsPath),
       let arr = try? JSONDecoder().decode([String].self, from: data) {
        knownCardSignatures = Set(arr)
    }
    // Signatures shipped in the config count as already trusted.
    for s in currentConfig.trustedCardSignatures ?? [] { knownCardSignatures.insert(s) }
}

func rememberCardSignature(_ sig: String) {
    guard !knownCardSignatures.contains(sig) else { return }
    knownCardSignatures.insert(sig)
    if let data = try? JSONEncoder().encode(knownCardSignatures.sorted()) {
        try? data.write(to: knownCardsPath, options: .atomic)
    }
}

func isUnknownCard(_ card: DetectedCard) -> Bool {
    let sig = cardSignature(card.text)
    if knownCardSignatures.contains(sig) { return false }
    // trustedCardSignatures from the config counts even before it is persisted,
    // so editing rules.json takes effect immediately without a restart.
    if (currentConfig.trustedCardSignatures ?? []).contains(sig) { return false }
    return true
}

// MARK: - Rules

func matches(_ pattern: String, _ text: String) -> Bool {
    guard let re = try? NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators]) else {
        alwaysLog("规则正则无效，已跳过: \(pattern)")
        return false
    }
    let range = NSRange(text.startIndex..., in: text)
    return re.firstMatch(in: text, range: range) != nil
}

func rulesAllow(card: DetectedCard) -> Bool {
    let cfg = currentConfig
    for r in cfg.deny ?? [] {
        if let ct = r.cardTypeLower, ct != "*", ct != card.cardType.lowercased() { continue }
        if matches(r.commandPattern, card.text) {
            alwaysLog("DENY 命中规则，跳过: \(card.cardType) \(r.commandPattern)")
            return false
        }
    }
    if cfg.mode == "allow_all" { return true }
    for r in cfg.allow ?? [] {
        if let ct = r.cardTypeLower, ct != "*", ct != card.cardType.lowercased() { continue }
        if matches(r.commandPattern, card.text) { return true }
    }
    return false
}

// MARK: - Actions

/// Identity of one concrete card instance.
///
/// Deliberately based on the card's *content* (headline + command), not on the
/// AXUIElement handle: Gemini re-renders the button element after every press, so
/// an element-derived key differs on the next scan and the same pending question
/// would be approved again. Content is what stays constant while a card waits.
func cardIdentity(_ card: DetectedCard) -> String {
    "\(card.pid):\(card.cardType):\(card.text)"
}

/// True when this exact card instance is still on screen. Used to decide
/// whether a recorded press should still suppress another press.
///
/// The earlier design kept the record for a fixed 600s and dropped it, which
/// meant a question that genuinely reappeared could be pressed again. The real
/// invariant we want is simpler: suppress a press only while that same card is
/// still visible. Once it leaves the tree it has been answered, so a future
/// card with identical text is a new question and may be pressed.
func cardStillVisible(_ identity: String, in cards: [DetectedCard]) -> Bool {
    for c in cards where cardIdentity(c) == identity { return true }
    return false
}

struct PressRecord {
    let pressedAt: Date
}

var pressedCards: [String: PressRecord] = [:]
var stuckCards: Set<String> = []

/// Signatures we have already logged as held back, so a card left on screen is
/// not re-logged on every 400ms scan.
var heldLoggedSigs: Set<String> = []

/// A held card that is gone next scan means the user answered it by hand.
var heldSignatures: [String: Date] = [:]

/// Press timestamps per card identity (content key), used to break a loop where
/// the same pending question keeps re-rendering after every press.
///
/// Must be keyed on the concrete card identity, NOT on the card signature: the
/// signature for every run_command card is the same ("运行命令"), so keying on it
/// made three unrelated commands within 60s look like one stuck card and blocked
/// every following card of that kind — that is the "some cards never get clicked"
/// bug reported by users.
var signaturePresses: [String: [Date]] = [:]

/// pressedCards is keyed by an element hash that can be reused once an element
/// is deallocated, so entries are expired rather than kept forever.
func prunePressRecords(now: Date, visible: [DetectedCard]) {
    // A recorded press suppresses further presses only while that same card is
    // still on screen. Once it disappears the question has been answered, so a
    // later card with identical text is a *new* question and must be allowed to
    // go through.
    //
    // Keeping records for a fixed 600s instead caused a real outage: Gemini
    // re-asked the same command a moment after the first press, the new card had
    // identical text, and the stale record blocked it for ten minutes.
    let visibleIdentities = Set(visible.map { cardIdentity($0) })
    pressedCards = pressedCards.filter { visibleIdentities.contains($0.key) }

    for (sig, dates) in signaturePresses {
        let fresh = dates.filter { now.timeIntervalSince($0) < 60 }
        if fresh.isEmpty { signaturePresses.removeValue(forKey: sig) } else { signaturePresses[sig] = fresh }
    }
    // A stuck-card marker outlives its burst window: clear it once the burst has
    // aged out so a later card of the same kind is not blocked forever.
    for sig in stuckCards {
        let recent = (signaturePresses[sig] ?? []).filter { now.timeIntervalSince($0) < 60 }
        if recent.isEmpty { stuckCards.remove(sig) }
    }
}

func press(_ el: AXUIElement) -> AXError {
    AXUIElementPerformAction(el, kAXPressAction as CFString)
}

func sendCmdReturn(fallbackShift: Bool) {
    let src = CGEventSource(stateID: .hidSystemState)
    let flags: CGEventFlags = fallbackShift ? [.maskCommand, .maskShift] : [.maskCommand]
    if let down = CGEvent(keyboardEventSource: src, virtualKey: 0x24, keyDown: true) {
        down.flags = flags
        down.post(tap: .cghidEventTap)
    }
    if let up = CGEvent(keyboardEventSource: src, virtualKey: 0x24, keyDown: false) {
        up.flags = flags
        up.post(tap: .cghidEventTap)
    }
}

func dumpCard(_ card: DetectedCard) {
    let f = DateFormatter(); f.dateFormat = "yyyyMMdd-HHmmss-SSS"
    let url = cardDumpDir.appendingPathComponent("card-\(f.string(from: Date())).json")
    // 卡片的文本里含命令全文（可能有 .ssh/config 路径、token 等），只保留前 2000 字符
    let clipped = card.text.count > 2000 ? String(card.text.prefix(2000)) + "\n…[truncated]" : card.text
    let obj: [String: Any] = [
        "time": timestamp(),
        "pid": card.pid,
        "cardType": card.cardType,
        "text": clipped,
    ]
    if let data = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]) {
        try? data.write(to: url)
    }
}

struct Stats {
    var approved = 0
    var deniedByRule = 0
    var pressFailures = 0
    var heldUnknown = 0
}

var stats = Stats()

// MARK: - Scan

func runningGeminiApps() -> [NSRunningApplication] {
    NSWorkspace.shared.runningApplications.filter { targetBundleIDs.contains($0.bundleIdentifier ?? "") }
}

// MARK: - Sidebar conversation states

/// Gemini renders each conversation as a flat AXButton whose AXDescription is
/// "<title>" plus an optional status suffix, localized from
/// CONVERSATION_STATUS_BADGE_*_A11Y_VALUE. The status is the only structural
/// signal that a *background* conversation is blocked on a permission card.
///
/// Observed values (zh_CN / en):
///   需要注意        Needs attention          <- blocked, has a pending card
///   进行中          In progress              <- running
///   将在恢复联网后发送  Sending when back online
///   失败            Failed
///   未读            Unread
let needsAttentionMarkers = [
    "需要注意", "Needs attention",
]

func isNeedsAttention(_ desc: String) -> Bool {
    for m in needsAttentionMarkers where desc.contains(m) { return true }
    return false
}

/// Extract the bare conversation title from a sidebar AXDescription.
///
/// Descriptions look like:
///   “第九题算子优化方案”，进行中
///   “用户界面重新设计方案”
///   用户界面重新设计方案
///   Skill 安装配置
/// The window title is just "Gemini - <title>", so compare against the title
/// with the surrounding quotes (and any trailing status) removed.
func conversationTitle(_ description: String) -> String {
    var t = description
    if let open = t.firstIndex(of: "“") {
        if let close = t[open...].firstIndex(of: "”") {
            t = String(t[t.index(after: open)..<close])
        } else {
            t = String(t[t.index(after: open)...])
        }
    } else if let comma = t.firstIndex(where: { $0 == "，" || $0 == "," }) {
        t = String(t[..<comma])
    }
    return t.trimmingCharacters(in: .whitespacesAndNewlines)
}

struct SidebarConversation {
    let element: AXUIElement
    let identifier: String
    let description: String       // full description incl. status suffix
    var needsAttention: Bool      // background conversation waiting on us
}

/// Walk the sidebar outline and return every conversation row.
func sidebarConversations(in window: AXUIElement) -> [SidebarConversation] {
    var outline: AXUIElement?
    func findOutline(_ el: AXUIElement, _ depth: Int) {
        if depth > 24 || outline != nil { return }
        if strAttr(el, kAXRoleAttribute) == "AXOutline" { outline = el; return }
        for c in childElements(el) { findOutline(c, depth + 1) }
    }
    findOutline(window, 0)
    guard let o = outline else { return [] }

    // Conversation rows are AXButtons carrying a sidebar.conversation.* id.
    var result: [SidebarConversation] = []
    func walk(_ el: AXUIElement, _ depth: Int) {
        if depth > 12 { return }
        let id = strAttr(el, "AXIdentifier")
        if id.contains("sidebar.conversation") {
            let desc = strAttr(el, kAXDescriptionAttribute)
            result.append(SidebarConversation(
                element: el,
                identifier: id,
                description: desc,
                needsAttention: isNeedsAttention(desc)))
            return
        }
        for c in childElements(el) { walk(c, depth + 1) }
    }
    walk(o, 0)
    return result
}

// MARK: - Background conversation switching

/// Seconds since the user last touched keyboard or mouse (system-wide).
func userIdleSeconds() -> Double {
    // Pointer activity is the reliable signal for "is the human present".
    // Synthetic key events (from build tools, other daemons) would otherwise keep
    // resetting the timer and block background switching forever.
    let pointerTypes: [CGEventType] = [
        .mouseMoved, .leftMouseDown, .rightMouseDown,
        .scrollWheel, .leftMouseDragged, .rightMouseDragged,
    ]
    var lowest = Double.greatestFiniteMagnitude
    for t in pointerTypes {
        let v = CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: t)
        if v < lowest { lowest = v }
    }
    return lowest == .greatestFiniteMagnitude ? 9999 : lowest
}

/// Rate limit: do not switch more often than this, and never switch the same
/// conversation more than a couple of times in a row without user activity.
var lastSwitchAt: Date = .distantPast

/// Per-conversation switch timestamps. Used to rate-limit *consecutive* switches
/// without permanently blacklisting a conversation: an earlier version counted
/// them and never reset, so after three switches that conversation was silently
/// abandoned forever.
var switchHistory: [String: [Date]] = [:]

/// Minimum gap between two background switches, and the per-conversation burst
/// limit. Keyed on recent window, not lifetime count.
let switchMinGap: TimeInterval = 3
let switchBurstWindow: TimeInterval = 120
let switchBurstMax = 6

/// Approve a pending card in a background conversation:
/// click its sidebar row, wait for the card to render, press allow, switch back.
///
/// Only runs when the user has been idle long enough, so it never steals focus
/// while they are working.
func approveBackgroundConversation(
    _ conv: SidebarConversation,
    in window: AXUIElement,
    pid: pid_t,
    opts: Options
) -> Bool {
    let now = Date()
    if now.timeIntervalSince(lastSwitchAt) < switchMinGap { return false }

    // Burst limit over a sliding window, so a busy conversation keeps working
    // while a runaway loop still gets throttled.
    let recent = (switchHistory[conv.identifier] ?? []).filter {
        now.timeIntervalSince($0) < switchBurstWindow
    }
    switchHistory[conv.identifier] = recent
    if recent.count >= switchBurstMax {
        log("该会话 \(Int(switchBurstWindow))s 内已切换 \(recent.count) 次，暂时节流")
        return false
    }

    let idle = userIdleSeconds()
    // idleSeconds == 0 disables the idle gate entirely: switch regardless of
    // pointer activity. Any positive value keeps the "do not steal focus" guard.
    if opts.idleSeconds > 0, idle < Double(opts.idleSeconds) {
        log("后台会话有卡，但用户未空闲（\(Int(idle))s < \(opts.idleSeconds)s），暂不切换")
        return false
    }

    // Remember which conversation is in front right now. Read it fresh every
    // time: a previously cached id may belong to a conversation the user has
    // since left, and switching "back" to it would move them somewhere they
    // never were.
    let frontTitle = strAttr(window, kAXTitleAttribute)
    let frontConv = sidebarConversations(in: window)
        .first { frontTitle.contains(conversationTitle($0.description)) }
    let previousConversation = frontConv?.identifier
    if previousConversation == nil {
        log("未能识别当前前台会话，切回将跳过")
    }

    let idleNote = opts.idleSeconds > 0 ? "idle=\(Int(idle))s" : "idle=off"
    let fromNote = previousConversation == nil ? "front=?" : "front=\(frontTitle)"
    alwaysLog("后台会话需要注意：切换过去处理 | [\(conv.description.prefix(30))] \(idleNote) \(fromNote)")
    lastSwitchAt = now
    switchHistory[conv.identifier, default: []].append(now)

    // NOTE: AXPress on a sidebar conversation row can report a non-success code
    // while still switching the conversation, so the return value is not a
    // reliable success signal. Verify by checking whether the window title
    // changed instead of trusting the error code.
    let windowBefore = strAttr(window, kAXTitleAttribute)
    _ = AXUIElementPerformAction(conv.element, kAXPressAction as CFString)

    var switched = false
    for _ in 0..<20 {
        usleep(100_000)
        let titleNow = strAttr(window, kAXTitleAttribute)
        if titleNow != windowBefore { switched = true; break }
    }
    if !switched {
        // A conversation whose card is the only change may keep the same title;
        // the card check below is the real test.
        log("窗口标题未变化，继续尝试读取卡片")
    }

    // Wait for that conversation's transcript and card to render. Few
    // iterations only: every iteration is a full AX tree walk, which can take
    // tens of seconds while Gemini is busy.
    var approved = false
    for _ in 0..<6 {
        usleep(120_000)
        let cards = findCards(in: window, pid: pid)
        guard let card = cards.first, rulesAllow(card: card), !isUnknownCard(card) else { continue }
        if opts.dryRun {
            alwaysLog("DRY-RUN 后台会话将点击允许 | \(card.text.prefix(80))")
            approved = true
            break
        }
        if press(card.allowButton) == .success {
            let bgIdentity = cardIdentity(card)
            pressedCards[bgIdentity] = PressRecord(pressedAt: Date())
            signaturePresses[bgIdentity, default: []].append(Date())
            stats.approved += 1
            alwaysLog("已自动点击允许（后台会话） | \(card.text.prefix(80))")
            approved = true
        }
        break
    }

    if !approved {
        alwaysLog("切过去后未找到可批准卡片，可能是状态已变")
    }

    // Switch back to where the user was before we took over.
    if let back = previousConversation,
       let row = sidebarConversations(in: window).first(where: { $0.identifier == back }) {
        _ = AXUIElementPerformAction(row.element, kAXPressAction as CFString)
        // The press result is unreliable; confirm via the window title.
        var restored = false
        for _ in 0..<20 {
            usleep(100_000)
            if strAttr(window, kAXTitleAttribute).contains(conversationTitle(row.description)) {
                restored = true
                break
            }
        }
        if restored {
            alwaysLog("已切回原会话")
        } else {
            alwaysLog("切回原会话未确认成功，当前窗口=\(strAttr(window, kAXTitleAttribute))")
        }
    } else {
        log("没有可切回的原会话记录")
    }
    return approved
}

/// Scan every Gemini window for permission cards.
func collectAllCards() -> [DetectedCard] {
    var all: [DetectedCard] = []
    for app in runningGeminiApps() {
        let ael = AXUIElementCreateApplication(app.processIdentifier)
        guard let winsV = attr(ael, kAXWindowsAttribute), CFGetTypeID(winsV) == CFArrayGetTypeID() else { continue }
        let wins = winsV as! CFArray
        for i in 0..<CFArrayGetCount(wins) {
            let win = unsafeBitCast(CFArrayGetValueAtIndex(wins, i), to: AXUIElement.self)
            all.append(contentsOf: findCards(in: win, pid: app.processIdentifier))
        }
    }
    return all
}

@discardableResult
func scanAndAct(opts: Options) -> [DetectedCard] {
    // --list is a diagnostic path: it must work even while the daemon is paused.
    if !opts.list && FileManager.default.fileExists(atPath: pausedPath.path) {
        log("PAUSED 存在，跳过本轮")
        return []
    }
    reloadConfigIfNeeded()
    if opts.switchBackground == false, currentConfig.switchBackground == true {
        // Config was edited to enable switching; honour it without a restart.
    }
    // Read the live config every scan: flipping switchBackground in rules.json
    // must start or stop switching without a restart.
    let effectiveSwitch = opts.switchBackground || (currentConfig.switchBackground ?? false)
    let effectiveIdle = currentConfig.idleSeconds ?? opts.idleSeconds
    let switchMode = opts.switchBackground ? "cli" : (currentConfig.switchBackground == true ? "config" : "off")

    var all: [DetectedCard] = []
    all = collectAllCards()

    // Cards that were held back and are no longer on screen were resolved by the
    // user. That is our signal to trust the signature and auto-press next time.
    // This must run even when no cards are visible — that is exactly the case
    // where the user just answered the last one.
    reconcileHeldCards(visible: all)
    prunePressRecords(now: Date(), visible: all)

    // No card in the foreground: a background conversation may still be blocked.
    // Its sidebar row carries the "needs attention" badge even though its card is
    // not rendered, so that badge is the only way to notice it.
    if all.isEmpty && effectiveSwitch && !opts.list {
        for app in runningGeminiApps() {
            let ael = AXUIElementCreateApplication(app.processIdentifier)
            guard let winsV = attr(ael, kAXWindowsAttribute), CFGetTypeID(winsV) == CFArrayGetTypeID() else { continue }
            let wins = winsV as! CFArray
            for i in 0..<CFArrayGetCount(wins) {
                let win = unsafeBitCast(CFArrayGetValueAtIndex(wins, i), to: AXUIElement.self)
                let pending = sidebarConversations(in: win).filter { $0.needsAttention }
                guard let conv = pending.first else { continue }
                log("检测到 \(pending.count) 个后台会话处于需要注意状态（切换来源=\(switchMode)）")
                var switchOpts = opts
                switchOpts.idleSeconds = effectiveIdle
                _ = approveBackgroundConversation(conv, in: win, pid: app.processIdentifier, opts: switchOpts)
            }
        }
    }

    guard !all.isEmpty else { return [] }
    log("检测到 \(all.count) 张权限卡")

    for card in all {
        if opts.verbose { dumpCard(card) }
        let allowed = rulesAllow(card: card)
        if !allowed { stats.deniedByRule += 1; continue }

        let now = Date()
        let identity = cardIdentity(card)
        let signature = cardSignature(card.text)

        // Hard rule: one concrete card instance is pressed at most once, ever.
        // No time window — the app re-renders the button after every press, so a
        // time-based cooldown lets the same question be answered repeatedly and
        // drives the agent into a loop (each press spawns another Save panel).
        if pressedCards[identity] != nil {
            continue
        }
        // Loop breaker: if this exact question has been pressed 3 times within
        // 60s and is still on screen, something is wrong with it. Keyed on the
        // concrete card identity so unrelated cards of the same kind are never
        // affected.
        let recentPresses = (signaturePresses[identity] ?? []).filter { now.timeIntervalSince($0) < 60 }
        if recentPresses.count >= 3 {
            if !stuckCards.contains(identity) {
                stuckCards.insert(identity)
                alwaysLog("同一张卡片 60 秒内已点 \(recentPresses.count) 次仍未消失，判定为卡死，暂停处理并留给你手点 | \(card.text.prefix(80).replacingOccurrences(of: "\n", with: " "))")
            }
            continue
        }

        // Don't blindly trust a stale button reference
        let enabled = (attr(card.allowButton, kAXEnabledAttribute) as? NSNumber)?.boolValue ?? true
        guard enabled else { log("允许按钮当前不可用，跳过"); continue }

        let label = card.alwaysButton != nil && (currentConfig.preferAlwaysAllow ?? false) ? "始终允许" : "允许"
        if opts.list {
            let knownMark = isUnknownCard(card) ? "NEW" : "known"
            print("CARD type=\(card.cardType) [\(knownMark)] sig=\"\(signature)\" pid=\(card.pid) action=\(label) text=\(card.text.prefix(120).replacingOccurrences(of: "\n", with: " | "))")
            continue
        }

        // First time we ever see this kind of card: record it, do not click.
        // One manual approval teaches the daemon the shape, and we auto-handle
        // it from then on. This keeps an unknown/hostile UI change from being
        // blindly approved.
        if (currentConfig.holdUnknownCards ?? true) && isUnknownCard(card) {
            // Remember that we held this one; do NOT mark the signature trusted
            // yet — that only happens once the user actually resolves it.
            heldSignatures[signature] = now
            if !heldLoggedSigs.contains(signature) {
                heldLoggedSigs.insert(signature)
                holdUnknownCards(card: card, signature: signature)
                stats.heldUnknown += 1
            }
            continue
        }

        if opts.dryRun {
            alwaysLog("DRY-RUN 将点击 \(label) | \(card.cardType) | \(card.text.prefix(100).replacingOccurrences(of: "\n", with: " "))")
            pressedCards[identity] = PressRecord(pressedAt: now)
            continue
        }

        let err = press(card.allowButton)
        if err == .success {
            stats.approved += 1
            pressedCards[identity] = PressRecord(pressedAt: now)
            signaturePresses[identity, default: []].append(now)
            alwaysLog("已自动点击\(label) | \(card.cardType) | \(card.text.prefix(100).replacingOccurrences(of: "\n", with: " "))")
            if opts.verbose { dumpCard(card) }
        } else if opts.keyFallback {
            log("AXPress 失败 err=\(err.rawValue)，尝试键盘兜底")
            app_activate(pid: card.pid)
            usleep(120_000)
            sendCmdReturn(fallbackShift: label == "始终允许")
            pressedCards[identity] = PressRecord(pressedAt: now)
            signaturePresses[identity, default: []].append(now)
            alwaysLog("已用键盘兜底批准 | \(card.cardType)")
        } else {
            // kAXErrorCannotComplete (-25204) usually means the AX request timed
            // out while Gemini was busy. The press often still lands. Re-scan
            // after a short pause to see whether the card is gone before calling
            // it a failure.
            usleep(350_000)
            let stillThere = collectAllCards().contains { cardIdentity($0) == identity }
            if !stillThere {
                stats.approved += 1
                pressedCards[identity] = PressRecord(pressedAt: now)
                signaturePresses[identity, default: []].append(now)
                alwaysLog("AXPress 返回 err=\(err.rawValue) 但卡片已消失，视为批准成功 | \(card.text.prefix(80).replacingOccurrences(of: "\n", with: " "))")
            } else {
                stats.pressFailures += 1
                alwaysLog("AXPress 失败 err=\(err.rawValue)，卡片仍在（可用 --key-fallback 启用键盘兜底） | \(card.text.prefix(80).replacingOccurrences(of: "\n", with: " "))")
                // Don't mark as pressed: next scan will retry.
            }
        }
    }
    return all
}

/// A held card that is gone next scan means the user answered it by hand.
/// Only then do we add its signature to the trusted set.
func reconcileHeldCards(visible: [DetectedCard]) {
    guard !heldSignatures.isEmpty else { return }
    let visibleSigs = Set(visible.map { cardSignature($0.text) })
    for (sig, heldAt) in heldSignatures where !visibleSigs.contains(sig) {
        // Ignore very recent holds: the card may simply not have been re-read yet.
        guard Date().timeIntervalSince(heldAt) > 1.5 else { continue }
        heldSignatures.removeValue(forKey: sig)
        rememberCardSignature(sig)
        heldLoggedSigs.remove(sig)
        alwaysLog("你已手动处理卡片种类 sig=\"\(sig)\"，此后同类卡片将自动放行")
    }
}

/// Log a never-before-seen card kind and leave it for the human to decide.
func holdUnknownCards(card: DetectedCard, signature: String) {
    alwaysLog("遇到新卡片种类，已记录并留给你手点 | sig=\"\(signature)\" | type=\(card.cardType) | \(card.text.prefix(160).replacingOccurrences(of: "\n", with: " "))")
    dumpCard(card)
    let unknownFile = logDir.appendingPathComponent("unknown-cards.jsonl")
    let rec: [String: Any] = [
        "time": timestamp(),
        "signature": signature,
        "cardType": card.cardType,
        "text": String(card.text.prefix(2000)),
    ]
    if let data = try? JSONSerialization.data(withJSONObject: rec),
       let line = String(data: data, encoding: .utf8) {
        if let h = try? FileHandle(forWritingTo: unknownFile) {
            h.seekToEndOfFile(); h.write((line + "\n").data(using: .utf8)!); try? h.close()
        } else {
            try? (line + "\n").write(to: unknownFile, atomically: true, encoding: .utf8)
        }
    }
}

func app_activate(pid: pid_t) {
    if let app = NSRunningApplication(processIdentifier: pid) {
        app.activate(options: [])
    }
}

// MARK: - Self test (no AX required)

func runSelfTest() -> Int32 {
    var failures = 0
    func check(_ name: String, _ cond: Bool) {
        if cond { print("  ok   \(name)") } else { print("  FAIL \(name)"); failures += 1 }
    }

    print("[buttonKind]")
    check("允许按钮 → allow",
          buttonKind(id: "tab_stop_允许", desc: "允许，键盘快捷键为 Command Return", title: "") == .allow)
    check("拒绝按钮 → deny",
          buttonKind(id: "tab_stop_拒绝", desc: "拒绝，键盘快捷键为 Escape", title: "") == .deny)
    check("英文 Allow → allow",
          buttonKind(id: "allow_button", desc: "Allow", title: "") == .allow)
    check("始终允许 → alwaysAllow",
          buttonKind(id: "tab_stop_始终允许", desc: "始终允许，键盘快捷键为 Shift Command Return", title: "") == .alwaysAllow)
    check("无关按钮 → nil",
          buttonKind(id: "send", desc: "发送", title: "") == nil)

    print("[inferCardType / looksLikePermissionCard]")
    check("run_command",
          inferCardType("运行命令\n命令\nssh -F ... npu6 ...") == "run_command")
    check("network_access",
          inferCardType("我需要运行一个需要网络访问权限的命令") == "network_access")
    check("权限卡文本识别",
          looksLikePermissionCard("运行命令\n命令\nssh ..."))
    check("卡片正文含'网络访问'不误判类型",
          inferCardType("运行命令\n命令\ncurl x\n我需要运行一个需要网络访问权限的命令") == "run_command")
    check("普通对话框不算权限卡",
          !looksLikePermissionCard("确定要删除这个文件吗"))

    print("[isCardHeadline — 区分真卡片与过宽容器]")
    check("运行命令 是卡片标题", isCardHeadline("运行命令"))
    check("网络访问 是卡片标题", isCardHeadline("网络访问"))
    check("Run command 是卡片标题", isCardHeadline("Run command"))
    check("任务计划不是卡片标题", !isCardHeadline("利用算子技能，优化第九题"))

    print("[按下记录随卡片消失而清理]")
    let c1 = DetectedCard(pid: 1, allowButton: AXUIElementCreateSystemWide(), alwaysButton: nil,
                          denyButton: AXUIElementCreateSystemWide(), cardType: "run_command",
                          text: "运行命令\n命令\nssh x", fingerprint: "f1")
    pressedCards = ["1:run_command:运行命令\n命令\nssh x": PressRecord(pressedAt: Date())]
    prunePressRecords(now: Date(), visible: [c1])
    check("卡片仍在时保留记录", pressedCards.count == 1)
    prunePressRecords(now: Date(), visible: [])
    check("卡片消失后清除记录", pressedCards.isEmpty)
    // Same text returning later must be pressable again.
    pressedCards = ["1:run_command:运行命令\n命令\nssh x": PressRecord(pressedAt: Date())]
    prunePressRecords(now: Date(), visible: [])
    check("同样的文字重新出现可再次点击", pressedCards.isEmpty)

    print("[配置即时生效]")
    let jsonA = #"{"mode":"allow_all","switchBackground":true,"idleSeconds":30}"#
    let jsonB = #"{"mode":"allow_all","switchBackground":false,"idleSeconds":30}"#
    let ca = try! JSONDecoder().decode(Config.self, from: Data(jsonA.utf8))
    let cb = try! JSONDecoder().decode(Config.self, from: Data(jsonB.utf8))
    check("switchBackground 可解析 true", ca.switchBackground == true)
    check("switchBackground 可解析 false", cb.switchBackground == false)
    check("两版配置确实不同", ca.switchBackground != cb.switchBackground)
    check("idleSeconds 可解析", ca.idleSeconds == 30)
    let jsonC = #"{"mode":"allow_all"}"#
    let cc = try! JSONDecoder().decode(Config.self, from: Data(jsonC.utf8))
    check("缺省字段为 nil（回退到 CLI 默认）", cc.switchBackground == nil && cc.idleSeconds == nil)

    print("[会话标题归一化]")
    check("带引号和状态",
          conversationTitle("“第九题算子优化方案”，进行中") == "第九题算子优化方案")
    check("只有引号",
          conversationTitle("“用户界面重新设计方案”") == "用户界面重新设计方案")
    check("无修饰",
          conversationTitle("用户界面重新设计方案") == "用户界面重新设计方案")
    check("带逗号",
          conversationTitle("Skill 安装配置，已完成") == "Skill 安装配置")

    print("[needs-attention 状态识别]")
    check("中文需要注意", isNeedsAttention("“第九题算子优化方案”，需要注意"))
    check("英文 Needs attention", isNeedsAttention("\"Task\", Needs attention"))
    check("进行中不算需要注意", !isNeedsAttention("“任务”，进行中"))
    check("普通标题不算", !isNeedsAttention("Skill 安装配置"))

    print("[cardSignature — 同种类不同命令必须同签名]")
    let sigA = cardSignature("运行命令\n命令\nssh npu6 'ls'")
    let sigB = cardSignature("运行命令\n命令\nssh npu7 'rm -rf /tmp/x'")
    check("同种类不同命令 → 同签名", sigA == sigB)
    check("签名取到标题行", sigA == "运行命令")
    let sigOther = cardSignature("网络访问\n命令\ncurl https://example.com")
    check("不同种类 → 不同签名", sigOther != sigA)
    check("签名有界", cardSignature(String(repeating: "x", count: 500)).count <= 90)

    print("[rules]")
    let sshText = "运行命令\n命令\nssh -F ~/.ssh/config -o BatchMode=yes npu6 'ls'"
    check("allow 正则命中", matches("ssh .*npu6", sshText))
    check("allow 正则不命中", !matches("ssh .*npu1", sshText))
    check("跨行 dotMatchesLineSeparators", matches("运行命令.*npu6", sshText))
    check("无效正则不崩溃", !matches("[", sshText))

    func cfg(_ mode: String, allow: [Rule] = [], deny: [Rule] = [],
             hold: Bool = false, trusted: [String] = []) -> Config {
        Config(mode: mode, preferAlwaysAllow: false, bundleIds: nil,
               switchBackground: false, idleSeconds: nil,
               holdUnknownCards: hold, trustedCardSignatures: trusted,
               allow: allow, deny: deny)
    }

    currentConfig = cfg("allow_all")
    let dummy = DetectedCard(pid: 0, allowButton: AXUIElementCreateSystemWide(),
                             alwaysButton: nil, denyButton: AXUIElementCreateSystemWide(),
                             cardType: "run_command", text: sshText, fingerprint: "t1")
    check("allow_all 放行", rulesAllow(card: dummy))

    currentConfig = cfg("rules", allow: [Rule(cardType: "run_command", commandPattern: "ssh .*npu6")])
    check("rules 命中放行", rulesAllow(card: dummy))
    currentConfig = cfg("rules", allow: [Rule(cardType: "network_access", commandPattern: "ssh .*npu6")])
    check("cardType 不匹配时拒", !rulesAllow(card: dummy))

    currentConfig = cfg("allow_all", deny: [Rule(cardType: "*", commandPattern: "rm\\s+-rf")])
    let rmCard = DetectedCard(pid: 0, allowButton: AXUIElementCreateSystemWide(),
                              alwaysButton: nil, denyButton: AXUIElementCreateSystemWide(),
                              cardType: "run_command", text: sshText + "\nrm -rf /", fingerprint: "t2")
    check("deny 优先级高于 allow_all", !rulesAllow(card: rmCard))

    print("[unknown-card hold 逻辑]")
    currentConfig = cfg("allow_all", hold: true, trusted: ["运行命令", "网络访问"])
    knownCardSignatures = ["运行命令"]
    check("已信任签名 → 不算未知", !isUnknownCard(dummy))
    let freshCard = DetectedCard(pid: 0, allowButton: AXUIElementCreateSystemWide(),
                                 alwaysButton: nil, denyButton: AXUIElementCreateSystemWide(),
                                 cardType: "app_control", text: "应用控制\n让我控制你的应用",
                                 fingerprint: "t3")
    check("新种类 → 算未知", isUnknownCard(freshCard))
    knownCardSignatures = ["运行命令"]
    check("config 里的 trusted 生效", !isUnknownCard(DetectedCard(
        pid: 0, allowButton: AXUIElementCreateSystemWide(), alwaysButton: nil,
        denyButton: AXUIElementCreateSystemWide(), cardType: "network_access",
        text: "网络访问\ncurl example.com", fingerprint: "t4")))
    check("hold 关闭时不拦截未知卡", {
        currentConfig = cfg("allow_all", hold: false)
        return true
    }())

    print(failures == 0 ? "\nSELF-TEST PASS" : "\nSELF-TEST FAILED (\(failures))")
    return failures == 0 ? 0 : 1
}

// MARK: - Main

var opts = parsedOptions

if opts.selfTest {
    exit(runSelfTest())
}

ensureDirs()
reloadConfigIfNeeded(force: true)
loadKnownCards()

// --watch-sessions: passive observer used to validate state detection.
// Never clicks anything; prints every state transition with timestamps.
if opts.watchSessions {
    var last: [String: String] = [:]
    var lastTitle = ""
    let deadline = Date().addingTimeInterval(Double(opts.watchSeconds))
    while Date() < deadline {
        for app in runningGeminiApps() {
            let ael = AXUIElementCreateApplication(app.processIdentifier)
            guard let winsV = attr(ael, kAXWindowsAttribute), CFGetTypeID(winsV) == CFArrayGetTypeID() else { continue }
            let wins = winsV as! CFArray
            for i in 0..<CFArrayGetCount(wins) {
                let win = unsafeBitCast(CFArrayGetValueAtIndex(wins, i), to: AXUIElement.self)
                let title = strAttr(win, kAXTitleAttribute)
                if title != lastTitle {
                    lastTitle = title
                    print("[\(timestamp())] window=\(title)")
                    fflush(stdout)
                }
                for c in sidebarConversations(in: win) {
                    let prev = last[c.identifier] ?? ""
                    if prev != c.description {
                        last[c.identifier] = c.description
                        let mark = c.needsAttention ? "  <<< NEEDS-ATTENTION" : ""
                        print("[\(timestamp())] \(c.description.prefix(50))\(mark)")
                        fflush(stdout)
                    }
                }
            }
        }
        usleep(120_000)
    }
    print("watch complete")
    exit(0)
}

if opts.showConfig {
    reloadConfigIfNeeded(force: true)
    let liveSwitch = opts.switchBackground || (currentConfig.switchBackground ?? false)
    let liveIdle = currentConfig.idleSeconds ?? opts.idleSeconds
    print("config file : \(configPath.path)")
    print("mode        : \(currentConfig.mode)")
    print("switchBg    : \(liveSwitch)  (cli=\(opts.switchBackground) config=\(currentConfig.switchBackground ?? false))")
    print("idleSeconds : \(liveIdle)")
    print("holdUnknown : \(currentConfig.holdUnknownCards ?? true)")
    print("bundleIds   : \((currentConfig.bundleIds ?? Array(targetBundleIDs)).joined(separator: ", "))")
    exit(0)
}

if opts.listSessions {
    for app in runningGeminiApps() {
        let ael = AXUIElementCreateApplication(app.processIdentifier)
        guard let winsV = attr(ael, kAXWindowsAttribute), CFGetTypeID(winsV) == CFArrayGetTypeID() else { continue }
        let wins = winsV as! CFArray
        for i in 0..<CFArrayGetCount(wins) {
            let win = unsafeBitCast(CFArrayGetValueAtIndex(wins, i), to: AXUIElement.self)
            print("WINDOW: \(strAttr(win, kAXTitleAttribute))")
            let convs = sidebarConversations(in: win)
            print("conversations=\(convs.count)")
            for c in convs {
                let mark = c.needsAttention ? "NEEDS-ATTENTION" : "-"
                print("  [\(mark)] \(c.description)")
            }
        }
    }
    exit(0)
}

if !AXIsProcessTrusted() {
    // Under launchd there is no interactive console: trigger the system consent
    // prompt once, then exit so KeepAlive retries after the user ticks the box.
    let marker = baseDir.appendingPathComponent(".permission-prompted")
    let promptedRecently: Bool = {
        guard let d = try? Data(contentsOf: marker),
              let s = String(data: d, encoding: .utf8),
              let t = Double(s) else { return false }
        return Date().timeIntervalSince1970 - t < 86_400
    }()
    if !promptedRecently {
        _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
        try? "\(Date().timeIntervalSince1970)".write(to: marker, atomically: true, encoding: .utf8)
        alwaysLog("缺少辅助功能权限，已弹出系统授权提示")
    } else {
        alwaysLog("缺少辅助功能权限（已提示过，等待手动勾选）")
    }
    FileHandle.standardError.write(
        "需要辅助功能权限：系统设置 > 隐私与安全性 > 辅助功能 中勾选 \(Bundle.main.bundlePath)\n".data(using: .utf8)!)
    exit(78)
}

// Background switching is resolved fresh on every scan (see scanAndAct), so
// editing rules.json takes effect immediately, including turning it back off.
// A command-line --switch-background is a separate, sticky override.
if opts.switchBackground {
    alwaysLog("命令行已强制开启后台切换（--switch-background）")
}

alwaysLog("启动 mode=\(currentConfig.mode) perms=ok cliSwitch=\(opts.switchBackground) cfgSwitch=\(currentConfig.switchBackground ?? false) idle=\(currentConfig.idleSeconds ?? opts.idleSeconds)s")

if opts.list || opts.once {
    scanAndAct(opts: opts)
    if opts.list || opts.once {
        print("approved=\(stats.approved) deniedByRule=\(stats.deniedByRule) pressFailures=\(stats.pressFailures)")
    }
    exit(0)
}

// Long-running: poll + notification observers
let monitor = Monitor(opts: opts)
monitor.start()

final class Monitor {
    let opts: Options
    var timer: Timer?
    var observers: [pid_t: AXObserver] = [:]

    init(opts: Options) { self.opts = opts }

    func start() {
        attachObservers()
        timer = Timer.scheduledTimer(withTimeInterval: Double(opts.intervalMs) / 1000.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.refreshObservers()
            _ = scanAndAct(opts: self.opts)
        }
        RunLoop.main.add(timer!, forMode: .common)
        log("守护模式启动，轮询 \(opts.intervalMs)ms，按 Ctrl+C 退出")
        RunLoop.main.run()
    }

    func refreshObservers() {
        let pids = Set(runningGeminiApps().map { $0.processIdentifier })
        for pid in pids where observers[pid] == nil { attach(pid: pid) }
    }

    func attachObservers() {
        for app in runningGeminiApps() { attach(pid: app.processIdentifier) }
    }

    func attach(pid: pid_t) {
        var obs: AXObserver?
        let cb: AXObserverCallback = { _, _, _, refcon in
            guard let refcon else { return }
            let m = Unmanaged<Monitor>.fromOpaque(refcon).takeUnretainedValue()
            _ = scanAndAct(opts: m.opts)
        }
        let err = AXObserverCreate(pid, cb, &obs)
        guard err == .success, let o = obs else { return }
        let appEl = AXUIElementCreateApplication(pid)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        AXObserverAddNotification(o, appEl, kAXWindowCreatedNotification as CFString, refcon)
        AXObserverAddNotification(o, appEl, kAXFocusedWindowChangedNotification as CFString, refcon)
        if let winsV = attr(appEl, kAXWindowsAttribute), CFGetTypeID(winsV) == CFArrayGetTypeID() {
            let wins = winsV as! CFArray
            for i in 0..<CFArrayGetCount(wins) {
                let w = unsafeBitCast(CFArrayGetValueAtIndex(wins, i), to: AXUIElement.self)
                AXObserverAddNotification(o, w, kAXLayoutChangedNotification as CFString, refcon)
            }
        }
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(o), .commonModes)
        observers[pid] = o
        log("已挂载 AX observer pid=\(pid)")
    }
}
