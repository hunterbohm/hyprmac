import AppKit
import CryptoKit

// Writes hyprland.conf's look-and-feel settings into OmniWM's settings.luau, which OmniWM reloads live.
// OmniWM 0.9 replaced settings.toml with settings.luau (it converted the old file once and stopped reading it).
// HyprMac reads the settings table, changes only the keys it owns, and writes it back the way OmniWM does.

struct RGBA: Equatable {
    var r: Double, g: Double, b: Double, a: Double

    var luau: LuauValue {
        .table(LuauTable(fields: ["alpha": .number(fmt(a)), "blue": .number(fmt(b)), "green": .number(fmt(g)), "red": .number(fmt(r))]))
    }
    private func fmt(_ v: Double) -> Double { (min(max(v, 0), 1) * 10000).rounded() / 10000 }
}

struct BorderSpec {
    var colors: [RGBA]
    var angle: Double?
}

enum ColorParser {
    /// Parse Hyprland color syntax: rgba(33ccffee) rgb(33ccff) rgba(51,204,255,0.93) 0xee33ccff, optionally
    /// several colors and an angle (`45deg`) for a gradient.
    static func parse(_ text: String) -> BorderSpec? {
        var colors: [RGBA] = []
        var angle: Double?
        var rest = Substring(text.trimmingCharacters(in: .whitespaces))
        while !rest.isEmpty {
            rest = rest.drop(while: { $0 == " " || $0 == "\t" })
            if rest.isEmpty { break }
            if rest.lowercased().hasPrefix("rgb") {
                guard let open = rest.firstIndex(of: "("), let close = rest.firstIndex(of: ")") else { return nil }
                let inner = rest[rest.index(after: open)..<close].replacingOccurrences(of: " ", with: "")
                guard let c = parseFunction(String(inner)) else { return nil }
                colors.append(c)
                rest = rest[rest.index(after: close)...]
            } else {
                let token = rest.prefix(while: { $0 != " " && $0 != "\t" })
                rest = rest.dropFirst(token.count)
                let t = token.lowercased()
                if t.hasSuffix("deg"), let v = Double(t.dropLast(3)) { angle = v; continue }
                if t.hasPrefix("0x"), t.count == 10, let v = UInt32(t.dropFirst(2), radix: 16) {
                    colors.append(RGBA(r: Double((v >> 16) & 0xff) / 255, g: Double((v >> 8) & 0xff) / 255,
                                       b: Double(v & 0xff) / 255, a: Double((v >> 24) & 0xff) / 255))
                    continue
                }
                if t.hasPrefix("#"), let c = hex(String(t.dropFirst())) { colors.append(c); continue }
                return nil
            }
        }
        return colors.isEmpty ? nil : BorderSpec(colors: colors, angle: angle)
    }

    private static func parseFunction(_ inner: String) -> RGBA? {
        if inner.contains(",") {
            let parts = inner.split(separator: ",").compactMap { Double($0) }
            guard parts.count >= 3 else { return nil }
            return RGBA(r: parts[0] / 255, g: parts[1] / 255, b: parts[2] / 255, a: parts.count > 3 ? parts[3] : 1)
        }
        return hex(inner)
    }

    private static func hex(_ s: String) -> RGBA? {
        guard s.count == 6 || s.count == 8, let v = UInt64(s, radix: 16) else { return nil }
        if s.count == 6 {
            return RGBA(r: Double((v >> 16) & 0xff) / 255, g: Double((v >> 8) & 0xff) / 255, b: Double(v & 0xff) / 255, a: 1)
        }
        return RGBA(r: Double((v >> 24) & 0xff) / 255, g: Double((v >> 16) & 0xff) / 255,
                    b: Double((v >> 8) & 0xff) / 255, a: Double(v & 0xff) / 255)
    }
}

/// A Luau value as OmniWM 0.9 writes it in settings.luau: strings, numbers, booleans and tables.
indirect enum LuauValue: Equatable {
    case string(String), number(Double), bool(Bool), table(LuauTable)
}

/// A Luau table: named fields and/or list items. Reads the subset of Luau that OmniWM writes (`name = value`,
/// `["name"] = value`, list items, `--` comments) and writes it back the way OmniWM does: four-space indent, one
/// field per line, fields sorted by name. Comments inside the table are not kept (OmniWM drops them too when it saves).
final class LuauTable: Equatable {
    var fields: [String: LuauValue] = [:]
    var items: [LuauValue] = []

    init(fields: [String: LuauValue] = [:], items: [LuauValue] = []) { self.fields = fields; self.items = items }
    static func == (a: LuauTable, b: LuauTable) -> Bool { a.fields == b.fields && a.items == b.items }

    subscript(_ key: String) -> LuauValue? {
        get { fields[key] }
        set { fields[key] = newValue }
    }

    /// The table at `path`, made (and stored) when missing.
    func table(_ path: String...) -> LuauTable {
        var t = self
        for key in path {
            if case .table(let next)? = t.fields[key] { t = next; continue }
            let next = LuauTable()
            t.fields[key] = .table(next)
            t = next
        }
        return t
    }

    /// The table at `path`, or nil.
    func find(_ path: String...) -> LuauTable? {
        var t = self
        for key in path {
            guard case .table(let next)? = t.fields[key] else { return nil }
            t = next
        }
        return t
    }

    func string(_ key: String) -> String? { if case .string(let s)? = fields[key] { return s }; return nil }
    func number(_ key: String) -> Double? { if case .number(let n)? = fields[key] { return n }; return nil }

    func copy() -> LuauTable {
        func deep(_ v: LuauValue) -> LuauValue { if case .table(let t) = v { return .table(t.copy()) }; return v }
        return LuauTable(fields: fields.mapValues(deep), items: items.map(deep))
    }

    // MARK: Writing

    static let reserved: Set<String> = ["and", "break", "do", "else", "elseif", "end", "false", "for", "function", "if",
                                        "in", "local", "nil", "not", "or", "repeat", "return", "then", "true", "until", "while"]

    func write(indent: Int = 0) -> String {
        if fields.isEmpty && items.isEmpty { return "{}" }
        let pad = String(repeating: "    ", count: indent + 1)
        var out = "{\n"
        for item in items { out += pad + LuauTable.write(item, indent: indent + 1) + ",\n" }
        for key in fields.keys.sorted(by: { Array($0.utf8).lexicographicallyPrecedes(Array($1.utf8)) }) {
            out += pad + LuauTable.writeKey(key) + " = " + LuauTable.write(fields[key]!, indent: indent + 1) + ",\n"
        }
        return out + String(repeating: "    ", count: indent) + "}"
    }

    static func write(_ v: LuauValue, indent: Int) -> String {
        switch v {
        case .table(let t): return t.write(indent: indent)
        case .bool(let b): return b ? "true" : "false"
        case .number(let n): return n == n.rounded() && abs(n) < 1e15 ? String(Int64(n)) : "\(n)"
        case .string(let s): return quote(s)
        }
    }

    static func writeKey(_ key: String) -> String {
        let ident = key.first.map { $0 == "_" || $0.isLetter } == true && key.allSatisfy { $0 == "_" || ($0.isASCII && ($0.isLetter || $0.isNumber)) }
        return ident && !reserved.contains(key) ? key : "[\(quote(key))]"
    }

    static func quote(_ s: String) -> String {
        var out = "\""
        for c in s.unicodeScalars {
            switch c {
            case "\\": out += "\\\\"
            case "\"": out += "\\\""
            case "\n": out += "\\n"
            case "\r": out += "\\r"
            case "\t": out += "\\t"
            case _ where c.value < 32 || c.value == 127: out += String(format: "\\%03d", c.value)
            default: out.unicodeScalars.append(c)
            }
        }
        return out + "\""
    }

    // MARK: Reading

    struct ParseError: Error, CustomStringConvertible { let description: String }

    /// Reads a table literal starting at `text[i]` (which must be `{`), leaving `i` just past its `}`.
    static func read(_ text: [UInt8], _ i: inout Int) throws -> LuauTable {
        func fail(_ what: String) -> ParseError {
            let line = text[0..<min(i, text.count)].filter { $0 == 10 }.count + 1
            return ParseError(description: "line \(line): \(what)")
        }
        func skip() {
            while i < text.count {
                if text[i] == 32 || text[i] == 9 || text[i] == 10 || text[i] == 13 { i += 1; continue }
                if text[i] == 45, i + 1 < text.count, text[i + 1] == 45 {
                    i += 2
                    // --[[ ... ]] or --[==[ ... ]==] block comment, else a comment to the end of the line.
                    if i < text.count, text[i] == 91 {
                        var j = i + 1, level = 0
                        while j < text.count && text[j] == 61 { level += 1; j += 1 }
                        if j < text.count, text[j] == 91 {
                            let close = [93] + [UInt8](repeating: 61, count: level) + [93]
                            i = j + 1
                            while i < text.count && !(text[i] == 93 && Array(text[i..<min(i + close.count, text.count)]) == close) { i += 1 }
                            i = min(i + close.count, text.count)
                            continue
                        }
                    }
                    while i < text.count && text[i] != 10 { i += 1 }
                    continue
                }
                break
            }
        }
        func isIdent(_ c: UInt8, first: Bool) -> Bool {
            (c >= 65 && c <= 90) || (c >= 97 && c <= 122) || c == 95 || (!first && c >= 48 && c <= 57)
        }
        func readString() throws -> String {
            let q = text[i]; i += 1
            var bytes: [UInt8] = []
            while i < text.count && text[i] != q {
                guard text[i] == 92, i + 1 < text.count else { bytes.append(text[i]); i += 1; continue }
                i += 1
                let e = text[i]
                func hexDigit(_ c: UInt8) -> UInt32? {
                    switch c { case 48...57: return UInt32(c - 48); case 97...102: return UInt32(c - 87); case 65...70: return UInt32(c - 55); default: return nil }
                }
                switch e {
                case 110: bytes.append(10); i += 1
                case 114: bytes.append(13); i += 1
                case 116: bytes.append(9); i += 1
                case 97: bytes.append(7); i += 1
                case 98: bytes.append(8); i += 1
                case 102: bytes.append(12); i += 1
                case 118: bytes.append(11); i += 1
                case 10: bytes.append(10); i += 1
                case 120:  // \xXX
                    guard i + 2 < text.count, let h = hexDigit(text[i + 1]), let l = hexDigit(text[i + 2]) else { throw fail("bad \\x escape") }
                    bytes.append(UInt8(h * 16 + l)); i += 3
                case 117:  // \u{XXXX}
                    guard i + 1 < text.count, text[i + 1] == 123 else { throw fail("bad \\u escape") }
                    var j = i + 2, v: UInt32 = 0
                    while j < text.count, let d = hexDigit(text[j]) { v = v * 16 + d; j += 1 }
                    guard j < text.count, text[j] == 125, let scalar = Unicode.Scalar(v) else { throw fail("bad \\u escape") }
                    bytes += Array(String(Character(scalar)).utf8); i = j + 1
                case 122:  // \z skips the white space that follows
                    i += 1
                    while i < text.count && (text[i] == 32 || text[i] == 9 || text[i] == 10 || text[i] == 13) { i += 1 }
                case 48...57:  // \ddd
                    var j = i, v = 0
                    while j < text.count && j < i + 3 && text[j] >= 48 && text[j] <= 57 { v = v * 10 + Int(text[j] - 48); j += 1 }
                    guard v <= 255 else { throw fail("bad \\ddd escape") }
                    bytes.append(UInt8(v)); i = j
                default: bytes.append(e); i += 1  // \\ \" \'
                }
            }
            guard i < text.count else { throw fail("unterminated string") }
            i += 1
            return String(decoding: bytes, as: UTF8.self)
        }
        func readValue() throws -> LuauValue {
            skip()
            guard i < text.count else { throw fail("value expected") }
            let c = text[i]
            if c == 123 { return .table(try read(text, &i)) }
            if c == 34 || c == 39 { return .string(try readString()) }
            var j = i
            while j < text.count, !(text[j] == 44 || text[j] == 125 || text[j] == 59 || text[j] == 32 || text[j] == 10 || text[j] == 13 || text[j] == 9) { j += 1 }
            let word = String(decoding: text[i..<j], as: UTF8.self)
            i = j
            if word == "true" { return .bool(true) }
            if word == "false" { return .bool(false) }
            if let n = Double(word) { return .number(n) }
            throw fail("can't read \"\(word)\"")
        }
        guard i < text.count, text[i] == 123 else { throw fail("{ expected") }
        i += 1
        let table = LuauTable()
        while true {
            skip()
            guard i < text.count else { throw fail("} expected") }
            if text[i] == 125 { i += 1; return table }
            var key: String?
            if text[i] == 91 {  // ["key"] = value
                i += 1; skip()
                guard i < text.count, text[i] == 34 || text[i] == 39 else { throw fail("quoted key expected") }
                key = try readString(); skip()
                guard i < text.count, text[i] == 93 else { throw fail("] expected") }
                i += 1
            } else if isIdent(text[i], first: true) {
                var j = i
                while j < text.count && isIdent(text[j], first: false) { j += 1 }
                var k = j
                while k < text.count && (text[k] == 32 || text[k] == 9) { k += 1 }
                if k < text.count, text[k] == 61, !(k + 1 < text.count && text[k + 1] == 61) {
                    key = String(decoding: text[i..<j], as: UTF8.self)
                    i = j
                }
            }
            if let key {
                skip()
                guard i < text.count, text[i] == 61 else { throw fail("= expected") }
                i += 1
                table.fields[key] = try readValue()
            } else {
                table.items.append(try readValue())
            }
            skip()
            if i < text.count, text[i] == 44 || text[i] == 59 { i += 1 }
        }
    }
}

/// OmniWM's settings.luau: `--!strict`, `local settings: OmniWMSettings = { ... }`, `return settings`. The text
/// around the table is kept as it is.
struct SettingsFile {
    var head: String
    var settings: LuauTable
    var tail: String

    init(_ text: String) throws {
        let bytes = Array(text.utf8)
        guard let assign = text.range(of: "local settings"),
              let brace = text[assign.upperBound...].firstIndex(of: "{") else {
            throw LuauTable.ParseError(description: "no `local settings = {` in the file")
        }
        var i = text.utf8.distance(from: text.utf8.startIndex, to: brace.samePosition(in: text.utf8)!)
        let start = i
        settings = try LuauTable.read(bytes, &i)
        head = String(decoding: bytes[0..<start], as: UTF8.self)
        tail = String(decoding: bytes[i...], as: UTF8.self)
    }

    var text: String { head + settings.write() + tail }
}

enum OmniSettings {
    static func modifierName(_ m: MacMods) -> String? {
        var parts: [String] = []
        if m.contains(.control) { parts.append("control") }
        if m.contains(.option) { parts.append("option") }
        if m.contains(.command) { parts.append("command") }
        if m.contains(.shift) { parts.append("shift") }
        guard let first = parts.first else { return nil }
        return first + parts.dropFirst().map { $0.prefix(1).uppercased() + $0.dropFirst() }.joined()
    }

    /// Hyprland's gaps_out: one value, or top, right, bottom, left (two or three values work like CSS).
    static func parseGapsOut(_ text: String) -> (top: Double, right: Double, bottom: Double, left: Double)? {
        let n = text.split(whereSeparator: { $0 == "," || $0 == " " }).compactMap { Double($0) }.map { max(0, $0) }
        switch n.count {
        case 1: return (n[0], n[0], n[0], n[0])
        case 2: return (n[0], n[1], n[0], n[1])
        case 3: return (n[0], n[1], n[2], n[1])
        case 4...: return (n[0], n[1], n[2], n[3])
        default: return nil
        }
    }

    /// OmniWM skips a settings change that lands while it is still starting, and then keeps IPC off.
    /// If it is running but not answering a few seconds after we wrote its settings, restart it once.
    static func ensureOmniWMPickedUp() {
        let bundle = "com.barut.OmniWM"
        guard !NSRunningApplication.runningApplications(withBundleIdentifier: bundle).isEmpty else { return }
        for _ in 0..<10 {
            if Dispatchers.omniwmctl(["ping"], quiet: true).ok { return }
            usleep(500_000)
        }
        Log.write("OmniWM missed the new settings; restarting it")
        NSRunningApplication.runningApplications(withBundleIdentifier: bundle).forEach { $0.terminate() }
        for i in 0..<40 {
            if NSRunningApplication.runningApplications(withBundleIdentifier: bundle).isEmpty { break }
            if i == 20 { NSRunningApplication.runningApplications(withBundleIdentifier: bundle).forEach { $0.forceTerminate() } }
            usleep(250_000)
        }
        let open = Process()
        open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        open.arguments = ["-g", "-b", bundle]
        try? open.run()
        open.waitUntilExit()
    }

    static func menuBarHeight() -> Double {
        guard let s = NSScreen.screens.first else { return 24 }
        let h = s.frame.maxY - s.visibleFrame.maxY
        return h > 0 ? Double(h) : 0
    }

    /// Apply the config to OmniWM's settings. Returns a short summary of what changed, or nil when nothing did.
    @discardableResult
    static func apply(_ config: HyprConfig) -> String? {
        let path = Paths.omniSettings
        guard let original = try? String(contentsOfFile: path, encoding: .utf8) else {
            Log.write("OmniWM settings not found at \(path); start OmniWM 0.9 or later once first")
            return nil
        }
        let file: SettingsFile
        do { file = try SettingsFile(original) } catch {
            Log.write("could not read OmniWM settings \(path): \(error)")
            return nil
        }
        let before = file.settings.copy()
        let s = file.settings

        // HyprMac owns the keyboard; OmniWM's own shortcuts would double-fire.
        let general = s.table("general")
        general["hotkeysEnabled"] = .bool(false)
        general["ipcEnabled"] = .bool(true)

        // Gaps: the config's, none on the laptop screen alone when `hyprmac:laptop_gaps = false`,
        // or the recording stage while record mode is on (which also hides the border).
        var gapsIn = config.double("general:gaps_in")
        var gapsOut = config.setting("general:gaps_out").flatMap(parseGapsOut)
        if config.bool("hyprmac:laptop_gaps") == false && Screens.laptopOnly() {
            gapsIn = 0
            gapsOut = (0, 0, 0, 0)
        }
        let stage = Modes.recordGaps()
        if let gin = stage == nil ? gapsIn : 0 {
            s.table("gaps")["size"] = .number(min(64, max(0, gin * 2)))
        }
        let outer = s.table("gaps", "outer")
        if let stage {
            // Already in OmniWM's terms (top gap measured from the screen's top edge).
            outer["top"] = .number(stage.top)
            outer["right"] = .number(stage.right)
            outer["bottom"] = .number(stage.bottom)
            outer["left"] = .number(stage.left)
        } else if let g = gapsOut {
            outer["left"] = .number(g.left)
            outer["right"] = .number(g.right)
            outer["bottom"] = .number(g.bottom)
            // OmniWM measures the top gap from the screen edge and subtracts the menu bar first.
            outer["top"] = .number(g.top + menuBarHeight())
        }
        applyScreenGaps(stage == nil ? gapsOut?.top : nil, reserved: stage == nil ? Modes.reserved() : [:], s)
        // A lone window keeps the gaps, as in Hyprland (OmniWM's "fill" would stretch it over them, and off
        // the recording stage). A size bigger than any screen means "fill the gapped area".
        s.table("dwindle")["singleWindowFit"] = .string("100000x100000")
        s.table("niri")["singleWindowFit"] = .string("100000x100000")
        let borders = s.table("borders")
        if stage != nil {
            borders["enabled"] = .bool(false)
        } else if let bs = config.double("general:border_size") {
            borders["enabled"] = .bool(bs > 0)
            if bs > 0 { borders["width"] = .number(min(12, max(1, bs))) }
        }
        if let colorText = config.setting("general:col.active_border"), let spec = ColorParser.parse(colorText) {
            borders["color"] = spec.colors[0].luau
            borders["darkColor"] = nil
            if spec.colors.count >= 2 {
                let a = (spec.angle ?? 45).truncatingRemainder(dividingBy: 360)
                let norm = a < 0 ? a + 360 : a
                let dir = (norm < 90 || (norm >= 180 && norm < 270)) ? "topLeftToBottomRight" : "topRightToBottomLeft"
                borders["gradient"] = .table(LuauTable(fields: [
                    "direction": .string(dir), "enabled": .bool(true),
                    "start": spec.colors[0].luau, "end": spec.colors[spec.colors.count - 1].luau,
                ]))
            } else {
                borders["gradient"] = nil
            }
        }
        if let layout = config.setting("general:layout")?.lowercased() {
            general["defaultLayoutType"] = .string((layout == "scrolling" || layout == "niri" || layout == "scroller") ? "niri" : "dwindle")
        }
        if let anim = config.bool("animations:enabled") { general["animationsEnabled"] = .bool(anim) }
        if let speed = config.double("animations:speed") { general["animationSpeed"] = .number(min(4, max(0.25, speed))) }
        if let fm = config.setting("input:follow_mouse") {
            s.table("focus")["followsMouse"] = .bool(!(fm == "0" || fm.lowercased() == "false"))
        }
        let dwindle = s.table("dwindle")
        if let m = config.double("dwindle:split_width_multiplier") { dwindle["splitWidthMultiplier"] = .number(m) }
        if let v = config.bool("dwindle:smart_split") { dwindle["smartSplit"] = .bool(v) }
        if let r = config.double("dwindle:default_split_ratio") { dwindle["defaultSplitRatio"] = .number(min(1.9, max(0.1, r))) }
        // `bindm` (drag with a modifier) has no OmniWM setting since 0.9, which dropped mouseMoveModifierKey and
        // mouseResizeModifierKey; its strict schema refuses keys it doesn't know.

        applyWorkspaces(config, s)

        guard s != before else { return nil }
        let backup = path + ".hyprmac-backup"
        if !FileManager.default.fileExists(atPath: backup) {
            try? original.write(toFile: backup, atomically: true, encoding: .utf8)
        }
        do {
            try file.text.write(toFile: path, atomically: true, encoding: .utf8)
            Log.write("updated OmniWM settings")
            return "OmniWM settings updated"
        } catch {
            Log.write("could not write OmniWM settings: \(error)")
            return nil
        }
    }

    /// OmniWM subtracts each screen's own menu bar before applying the top gap. A monitor whose menu bar
    /// auto-hides has none there (OmniWM's bar reserves its own room instead), while the MacBook's notch strip
    /// always counts, so the global top gap, sized for the main screen, would leave extra space below the bar
    /// on the other screen. Each screen whose menu bar differs from the main screen's gets its own top gap in
    /// `monitorGapOverrides`, and a screen with room reserved at an edge (`reserve`) gets that edge's gap
    /// widened there; HyprMac's rows carry an id made from the display, so it can replace them.
    private static func applyScreenGaps(_ top: Double?, reserved: [String: (top: Double, right: Double, bottom: Double, left: Double)],
                                        _ s: LuauTable) {
        let rows = s.table("monitorGapOverrides")
        rows.items.removeAll { item in
            guard case .table(let row) = item, let uuid = row.string("monitorDisplayUUID") else { return false }
            return row.string("id") == gapRowId(uuid)
        }
        guard let main = NSScreen.screens.first else { return }
        func global(_ side: String) -> Double { s.find("gaps", "outer")?.number(side) ?? 0 }
        for screen in NSScreen.screens {
            guard let uuid = Screens.uuid(screen) else { continue }
            let inset = Screens.menuBarInset(screen)
            let ownTop = top.flatMap { screen != main && inset != Screens.menuBarInset(main) ? $0 + Double(inset) : nil }
            let r = reserved[uuid.uppercased()] ?? (0, 0, 0, 0)
            var fields: [String: LuauValue] = [:]
            if ownTop != nil || r.top > 0 { fields["outerGapTop"] = .number((ownTop ?? global("top")) + r.top) }
            if r.right > 0 { fields["outerGapRight"] = .number(global("right") + r.right) }
            if r.bottom > 0 { fields["outerGapBottom"] = .number(global("bottom") + r.bottom) }
            if r.left > 0 { fields["outerGapLeft"] = .number(global("left") + r.left) }
            guard !fields.isEmpty else { continue }
            fields["id"] = .string(gapRowId(uuid))
            fields["monitorDisplayUUID"] = .string(uuid)
            fields["monitorName"] = .string(screen.localizedName)
            rows.items.append(.table(LuauTable(fields: fields)))
        }
    }

    /// The same UUID every time for a display (name-based, like a version 5 UUID).
    static func gapRowId(_ displayUUID: String) -> String {
        var b = Array(Insecure.SHA1.hash(data: Data("hyprmac.gap.\(displayUUID.uppercased())".utf8)).prefix(16))
        b[6] = (b[6] & 0x0F) | 0x50
        b[8] = (b[8] & 0x3F) | 0x80
        let h = b.map { String(format: "%02X", $0) }.joined()
        let cuts = [8, 12, 16, 20]
        var out = ""
        for (i, c) in h.enumerated() { if cuts.contains(i) { out.append("-") }; out.append(c) }
        return out
    }

    /// Workspace rules: make sure each listed workspace exists with its monitor and layout. Workspaces the
    /// config does not mention keep whatever OmniWM has, except that the per-workspace layout is reset to
    /// follow `general:layout` so one setting controls them all.
    static func applyWorkspaces(_ config: HyprConfig, _ s: LuauTable) {
        let hasLayout = config.setting("general:layout") != nil
        var rules: [Int: WorkspaceRule] = [:]
        for r in config.workspaces { rules[r.number] = r }
        func layoutName(_ l: String) -> String { (l == "scrolling" || l == "niri") ? "niri" : "dwindle" }

        let list = s.table("workspaces")
        var seen = Set<Int>()
        for item in list.items {
            guard case .table(let ws) = item, let n = ws.string("name").flatMap(Int.init) else { continue }
            seen.insert(n)
            let rule = rules[n]
            guard rule != nil || hasLayout else { continue }
            ws["layoutType"] = .string(rule?.layout.map(layoutName) ?? "default")
            guard let rule else { continue }
            // A display-specific workspace whose rule names no monitor keeps OmniWM's assignment, and its label
            // unless the rule gives one.
            let specific = ws.find("monitorAssignment")?.string("type") == "specificDisplay"
            if rule.monitor == nil && specific {
                if let name = rule.name, !name.isEmpty { ws["displayName"] = .string(name) }
                continue
            }
            ws["displayName"] = rule.name.flatMap { $0.isEmpty ? nil : .string($0) }
            if let m = rule.monitor?.lowercased(), ["main", "secondary", "tertiary"].contains(m) {
                ws["monitorAssignment"] = .table(LuauTable(fields: ["type": .string(m)]))
            } else if ws["monitorAssignment"] == nil {
                ws["monitorAssignment"] = .table(LuauTable(fields: ["type": .string("main")]))
            }
        }

        // Create workspaces the config names that OmniWM does not have yet.
        for n in rules.keys.filter({ !seen.contains($0) }).sorted() {
            let r = rules[n]!
            let monitor = r.monitor.map { $0.lowercased() }.flatMap { ["main", "secondary", "tertiary"].contains($0) ? $0 : nil } ?? "main"
            var fields: [String: LuauValue] = [
                "id": .string(UUID().uuidString), "layoutType": .string(r.layout.map(layoutName) ?? "default"), "name": .string("\(n)"),
                "monitorAssignment": .table(LuauTable(fields: ["type": .string(monitor)])),
            ]
            if let d = r.name, !d.isEmpty { fields["displayName"] = .string(d) }
            list.items.append(.table(LuauTable(fields: fields)))
        }
    }
}
