// record_realtime.swift — streaming voice-recording daemon.
//
// A parallel alternative to record.swift: instead of writing an m4a file and
// uploading it after release, it streams live mic audio to OpenAI's realtime
// transcription WebSocket DURING the hold, so the (Russian) transcript is ready
// the instant the key is released. dictate.py then translates + pastes.
//
// It also shows a live caption HUD while you speak (see LiveHUD). The HUD is our
// own floating window and nothing is typed into the target app during dictation,
// so it behaves identically in every app — the only interaction with the app
// remains the single final paste.
//
// Trigger is identical to record.swift: Karabiner touches /tmp/rewrite_record_start
// on press and removes it on release. On release this daemon writes the transcript
// to /tmp/rewrite_transcript.txt and touches /tmp/rewrite_record.ready.
//
// The API key is read from ~/Library/Application Support/Echo/openai_key (env
// var also honoured). It canNOT come from ~/Documents/.env — TCC blocks that for
// a launchd/LaunchServices process — and `open -Wg`, which the LaunchAgent needs
// for the app to hold a Microphone grant, drops environment variables anyway.
//
// record.swift + the whisper-1 path stay intact; this runs only when its own
// LaunchAgent is loaded (and dictate.py has REALTIME_MODE = True).

import AVFoundation
import AudioToolbox
import AppKit
import Foundation
import MediaPlayer
import notify

// ── Anti-App-Nap ──────────────────────────────────────────────────────────────
let activityToken = ProcessInfo.processInfo.beginActivity(
    options: [.userInitiated, .idleSystemSleepDisabled],
    reason:  "Realtime voice dictation daemon must respond to the hotkey immediately")
_ = activityToken

// ── Paths / config ─────────────────────────────────────────────────────────────
let startFlag      = "/tmp/rewrite_record_start"
/// Loaded once at launch, so playing it costs nothing at the moment it matters.
let goClick: SystemSoundID = {
    var id: SystemSoundID = 0
    AudioServicesCreateSystemSoundID(URL(fileURLWithPath: "/System/Library/Sounds/Pop.aiff") as CFURL, &id)
    return id
}()
let readyFlag      = "/tmp/rewrite_record.ready"
let transcriptPath = "/tmp/rewrite_transcript.txt"
// The text as it stood at release, written before the final transcript exists.
// dictate.py starts translating it straight away; if the final transcript turns
// out the same — measured at 56% of dictations — that translation is used and
// the wait for the server no longer sits in front of it.
let provisionalPath = "/tmp/rewrite_transcript.provisional"
let logPath        = "/tmp/record_realtime.log"

// One append-mode descriptor, held open, writes serialised by a lock.
//
// The previous version re-opened the file per line and seeked to the end, with no
// lock: concurrent writes from the poll thread, the audio tap and the WebSocket
// handler interleaved mid-line, producing entries like "igured — using system
// default". Worse, the fallback branch wrote `atomically: true`, which REPLACES
// the file, so whole runs of history disappeared. That cost real debugging time —
// a missing line could mean either the event never happened or its write was
// lost, which are very different diagnoses.
let logLock = NSLock()
let logFD: Int32 = open(logPath, O_WRONLY | O_CREAT | O_APPEND, 0o644)

func log(_ s: String) {
    guard let data = "[\(Date())] \(s)\n".data(using: .utf8) else { return }
    logLock.lock(); defer { logLock.unlock() }
    if logFD >= 0 {
        _ = data.withUnsafeBytes { write(logFD, $0.baseAddress, $0.count) }
    }
}

// Key lookup: environment first (direct exec), then a key file. We can't read
// ~/Documents/.env — TCC blocks that for a launchd/LaunchServices process — but
// ~/Library/Application Support is readable, so the installer mirrors the key
// there (chmod 600). A file also survives `open -Wg`, which drops the
// environment but is required for the app to get a Microphone grant.
let keyFile = NSString(string: "~/Library/Application Support/Echo/openai_key")
              .expandingTildeInPath

func resolveAPIKey() -> String? {
    if let env = ProcessInfo.processInfo.environment["OPENAI_API_KEY"], !env.isEmpty {
        return env
    }
    if let s = try? String(contentsOfFile: keyFile, encoding: .utf8) {
        let k = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if !k.isEmpty { return k }
    }
    return nil
}

/// Inworld's, mirrored the same way. Used for listening only if `recognizer` says so.
let inworldKey: String? = {
    let path = NSString(string: "~/Library/Application Support/Echo/inworld_key").expandingTildeInPath
    let k = (try? String(contentsOfFile: path, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines)
    return (k ?? "").isEmpty ? nil : k
}()

guard let apiKey = resolveAPIKey() else {
    log("FATAL: no API key — set OPENAI_API_KEY or create \(keyFile)")
    exit(1)
}

// ── Live caption HUD ─────────────────────────────────────────────────────────
// Shows what you're saying, as you say it, in our OWN floating window. Nothing
// is typed into the target app while dictating, so this is completely
// independent of how any given app's input behaves — the only interaction with
// the app remains the single final paste that dictate.py already does.
//
// Non-activating, so a click or drag on it leaves the caret alone and the caret stays in the user's input field.
/// Icons from the design-system library, geometry untouched, at their native
/// 16px. Loaded as templates so each control tints them.
enum HUDIcon {
    static let mic = load("""
    <path d="M8 13V16" stroke="#333333" stroke-width="2" stroke-miterlimit="10" stroke-linejoin="round"/>
    <path d="M2.08299 8C2.5592 10.8374 5.0275 13 8 13C10.9725 13 13.4408 10.8374 13.917 8" stroke="#333333" stroke-width="2" stroke-miterlimit="10" stroke-linecap="round" stroke-linejoin="round"/>
    <rect x="5" y="1" width="6" height="9" rx="3" stroke="#333333" stroke-width="2"/>
    """)
    static let trash = load("""
    <path d="M14 3L13.0449 12.5509C13.015 12.8497 12.9749 13.1558 12.8148 13.4098C12.1955 14.3922 10.4382 15 8 15C5.23858 15 3.22618 14.2496 3 13L2 3" stroke="#333333" stroke-width="2" stroke-linecap="round"/>
    <ellipse cx="8" cy="3" rx="6" ry="2" stroke="#333333" stroke-width="2"/>
    """)
    static let send = load("""
    <path d="M15 1L1 6L11 12L15 1Z" stroke="#333333" stroke-width="2" stroke-miterlimit="10" stroke-linecap="round" stroke-linejoin="round"/>
    <path d="M5 9V13L7.497 10.004" stroke="#333333" stroke-width="2" stroke-miterlimit="10" stroke-linecap="round" stroke-linejoin="round"/>
    """)
    static let cross = load("""
    <path d="M4 4L12 12" stroke="#333333" stroke-width="2" stroke-miterlimit="10" stroke-linecap="round" stroke-linejoin="round"/>
    <path d="M12 4L4 12" stroke="#333333" stroke-width="2" stroke-miterlimit="10" stroke-linecap="round" stroke-linejoin="round"/>
    """)

    static let undo = load("""
    <path d="M5 12V8" stroke="#333333" stroke-width="2" stroke-miterlimit="10" stroke-linecap="round" stroke-linejoin="round"/>
    <path d="M1 8L5 12L9 8" stroke="#333333" stroke-width="2" stroke-miterlimit="10" stroke-linecap="round" stroke-linejoin="round"/>
    <path d="M10 13C12.761 13 15 10.761 15 8C15 5.239 12.761 3 10 3C7.239 3 5 5.239 5 8" stroke="#333333" stroke-width="2" stroke-miterlimit="10" stroke-linecap="round" stroke-linejoin="round"/>
    """)

    private static func load(_ paths: String) -> NSImage? {
        let svg = "<svg width=\"16\" height=\"16\" viewBox=\"0 0 16 16\" fill=\"none\" "
                + "xmlns=\"http://www.w3.org/2000/svg\">\(paths)</svg>"
        let img = NSImage(data: Data(svg.utf8))
        img?.isTemplate = true
        return img
    }
}

/// Base for everything clickable in the caption: a rounded fill that brightens
/// under the pointer. Acts on mouse-up inside, like any button. The caption's
/// process is never the active app, hence the .activeAlways tracking and
/// acceptsFirstMouse.
class HUDControl: NSView {
    var onClick: ((NSPoint) -> Void)?
    var restingAlpha: CGFloat { 0 }
    fileprivate var hovering = false { didSet { hoverChanged(); needsDisplay = true } }
    fileprivate func hoverChanged() {}

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }
    override func mouseEntered(with event: NSEvent) { hovering = true }
    override func mouseExited(with event: NSEvent) { hovering = false }
    override func viewDidHide() { super.viewDidHide(); hovering = false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {}          // claim the press
    override func mouseUp(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        if bounds.contains(p) { onClick?(p) }
    }
    /// Take the hit for the labels and images inside.
    override func hitTest(_ point: NSPoint) -> NSView? {
        !isHidden && frame.contains(point) ? self : nil
    }
    override func draw(_ dirtyRect: NSRect) {
        let alpha = hovering ? 0.14 : restingAlpha
        guard alpha > 0 else { return }
        NSColor.labelColor.withAlphaComponent(alpha).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 7, yRadius: 7).fill()
    }
}

/// A bare icon that gains a background on hover.
final class HUDIconButton: HUDControl {
    private let iv = NSImageView()
    init(_ image: NSImage?, tip: String) {
        super.init(frame: .zero)
        iv.image = image
        iv.imageScaling = .scaleNone
        iv.contentTintColor = .secondaryLabelColor
        addSubview(iv)
        toolTip = tip
    }
    required init?(coder: NSCoder) { fatalError() }
    func become(_ image: NSImage?, tip: String) {
        guard iv.image !== image else { return }
        iv.image = image
        toolTip = tip
    }
    override func hoverChanged() { iv.contentTintColor = hovering ? .labelColor : .secondaryLabelColor }
    override func layout() { super.layout(); iv.frame = bounds }
}

/// Which microphone is being heard. Only says so: it is picked in the menubar.
final class HUDMicHint: NSView {
    private let iv = NSImageView()
    let name = NSTextField(labelWithString: "")
    override init(frame: NSRect) {
        super.init(frame: frame)
        iv.image = HUDIcon.mic
        iv.imageScaling = .scaleNone
        iv.contentTintColor = .secondaryLabelColor
        name.font = .systemFont(ofSize: 12, weight: .medium)
        name.textColor = .secondaryLabelColor
        name.lineBreakMode = .byTruncatingTail
        addSubview(iv); addSubview(name)
        toolTip = "The microphone in use. Change it in Echo's menu"
    }
    required init?(coder: NSCoder) { fatalError() }
    override func layout() {
        super.layout()
        iv.frame = NSRect(x: 2, y: (bounds.height - 16) / 2, width: 16, height: 16)
        name.frame = NSRect(x: 22, y: (bounds.height - 16) / 2, width: max(0, bounds.width - 22), height: 16)
    }
}

/// Auto send, on or off. Filled with the accent color while on: it presses
/// Return for you, so it must never be on without being noticed.
final class HUDAutoSend: HUDControl {
    private let iv = NSImageView()
    private let title = NSTextField(labelWithString: "Auto send")
    var isOn = false { didSet { if isOn != oldValue { restyle() } } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        iv.image = HUDIcon.send
        iv.imageScaling = .scaleNone
        title.font = .systemFont(ofSize: 11, weight: .semibold)
        addSubview(iv); addSubview(title)
        restyle()
        toolTip = "When the text is ready, insert it where you started dictating and press Return"
    }
    required init?(coder: NSCoder) { fatalError() }
    private func restyle() {
        iv.contentTintColor = isOn ? .white : .secondaryLabelColor
        title.textColor = isOn ? .white : .secondaryLabelColor
        needsDisplay = true
    }
    override func layout() {
        super.layout()
        iv.frame = NSRect(x: 8, y: (bounds.height - 16) / 2, width: 16, height: 16)
        title.frame = NSRect(x: 28, y: (bounds.height - 14) / 2, width: max(0, bounds.width - 30), height: 14)
    }
    override func draw(_ dirtyRect: NSRect) {
        (isOn ? NSColor.controlAccentColor.withAlphaComponent(hovering ? 0.85 : 1)
              : NSColor.labelColor.withAlphaComponent(hovering ? 0.14 : 0.07)).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 7, yRadius: 7).fill()
    }
}

/// English / Russian, both always visible, the one that will be pasted filled.
/// A single word that changed on click never said what else it could be.
final class HUDLanguageSwitch: HUDControl {
    private let codes = ["en", "ru"]
    private let labels = ["EN", "RU"].map { NSTextField(labelWithString: $0) }
    var selected = "en" { didSet { if selected != oldValue { restyle() } } }
    var onPick: ((String) -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        for l in labels {
            l.font = .systemFont(ofSize: 11, weight: .semibold)
            l.alignment = .center
            addSubview(l)
        }
        restyle()
        toolTip = "Language of the pasted text. Middle-click anywhere or Globe + Space also switches it"
        onClick = { [weak self] p in
            guard let self = self else { return }
            self.onPick?(self.codes[p.x < self.bounds.midX ? 0 : 1])
        }
    }
    required init?(coder: NSCoder) { fatalError() }

    private func restyle() {
        for (c, l) in zip(codes, labels) { l.textColor = c == selected ? .labelColor : .secondaryLabelColor }
        needsDisplay = true
    }
    private func segment(_ i: Int) -> NSRect {
        let w = (bounds.width - 4) / 2
        return NSRect(x: 2 + CGFloat(i) * w, y: 2, width: w, height: bounds.height - 4)
    }
    override func layout() {
        super.layout()
        for (i, l) in labels.enumerated() {
            let r = segment(i)
            l.frame = NSRect(x: r.minX, y: r.midY - 7, width: r.width, height: 14)
        }
    }
    override func draw(_ dirtyRect: NSRect) {
        NSColor.labelColor.withAlphaComponent(hovering ? 0.11 : 0.07).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 7, yRadius: 7).fill()
        NSColor.labelColor.withAlphaComponent(0.18).setFill()
        NSBezierPath(roundedRect: segment(codes.firstIndex(of: selected) ?? 0), xRadius: 5, yRadius: 5).fill()
    }
}

/// The caption's right side: the microphone, clear and cancel on top; language
/// and auto send, the two that decide what happens on release, below. A block of
/// fixed size, centered in the panel height.
final class HUDControls: NSView {
    static let width: CGFloat = 176
    let language = HUDLanguageSwitch(frame: .zero)
    let autoSend = HUDAutoSend(frame: .zero)
    static let clearTip = "Clear the text so far and keep recording"
    let clear = HUDIconButton(HUDIcon.trash, tip: HUDControls.clearTip)
    /// The bucket, or the way back from it.
    func offerUndo(_ on: Bool) {
        clear.become(on ? HUDIcon.undo : HUDIcon.trash, tip: on ? "Bring the cleared text back" : Self.clearTip)
    }
    let cancel = HUDIconButton(HUDIcon.cross, tip: "Cancel this dictation. Nothing will be pasted")
    let mic = HUDMicHint(frame: .zero)

    override init(frame: NSRect) {
        super.init(frame: frame)
        [language, autoSend, clear, cancel, mic].forEach(addSubview)
    }
    required init?(coder: NSCoder) { fatalError() }

    override func layout() {
        super.layout()
        let h: CGFloat = 28, gap: CGFloat = 6
        let bottom = (bounds.height - h * 2 - gap) / 2, top = bottom + h + gap
        let right = bounds.width
        cancel.frame = NSRect(x: right - h, y: top, width: h, height: h)
        clear.frame = NSRect(x: right - h * 2 - 2, y: top, width: h, height: h)
        mic.frame = NSRect(x: 0, y: top, width: right - h * 2 - 8, height: h)
        language.frame = NSRect(x: 0, y: bottom, width: 76, height: h)
        autoSend.frame = NSRect(x: 82, y: bottom, width: right - 82, height: h)
    }
}

/// Words crossed out in the caption, to be left out of what gets translated.
///
/// The caption is not the text that is handed off: a fast draft is replaced by a
/// better one while speaking, and the final transcript comes after release. So a
/// cross-out is kept as the caption's words at the time of the click, and found
/// again in any later version by lining the two texts up word by word.
///
/// Words spoken in place of crossed-out ones (Patch) hang on the word they come
/// after, and move with it in the same way.
///
/// Crossed-out words leave the caption: at once when words spoken in their place
/// are there to stand in for them, otherwise after `linger` seconds, in which a
/// click brings them back.
final class WordCuts {
    /// One word as the caption shows it.
    struct Piece {
        var raw: String
        let gap: String                      // what stands before it
        let cut: Bool
        let added: Bool                      // spoken as a replacement
        let placeholder: Bool                // "…": a replacement not heard yet
        let owner: WordCuts                  // whose word `index` of `text` this is
        let index: Int
        let text: String
        var hidden = false                   // crossed out and gone from the caption
    }
    static let linger: TimeInterval = 1.5
    static var now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }     // tests set it
    private struct Word { let range: Range<String.Index>; let key: String; let raw: String }
    private let lock = NSLock()
    private var words: [Word] = []          // the caption when it was last clicked
    private var cut: [TimeInterval?] = []    // when each word was crossed out, if it is
    private var patches: [(after: Int, patch: Patch)] = []

    private static func split(_ t: String) -> [Word] {
        var out: [Word] = [], i = t.startIndex
        while i < t.endIndex {
            if t[i].isWhitespace { i = t.index(after: i); continue }
            var j = i
            while j < t.endIndex, !t[j].isWhitespace { j = t.index(after: j) }
            let raw = String(t[i..<j])
            let key = raw.lowercased().filter { $0.isLetter || $0.isNumber }
            out.append(Word(range: i..<j, key: key.isEmpty ? raw : key, raw: raw))
            i = j
        }
        return out
    }
    static func ranges(_ t: String) -> [Range<String.Index>] { split(t).map { $0.range } }

    /// The same word heard slightly differently: another ending, a typo.
    private static func alike(_ a: String, _ b: String) -> Bool {
        let shared = zip(a, b).prefix { $0 == $1 }.count
        return shared >= 3 || shared * 2 >= max(a.count, b.count)
    }

    /// Which of `new` are the crossed-out words. Lines the texts up at the least
    /// cost (edit distance over words); on a tie the earlier place wins, so
    /// repeating a crossed-out word later does not move the cross-out to it.
    /// `map` says where each old word is now, if it still is.
    private static func carry(_ old: [Word], _ cut: [TimeInterval?], to new: [Word]) -> (cut: [TimeInterval?], map: [Int?]) {
        var out = [TimeInterval?](repeating: nil, count: new.count)
        var map = [Int?](repeating: nil, count: old.count)
        guard !old.isEmpty else { return (out, map) }
        var p = 0
        while p < old.count, p < new.count, old[p].key == new[p].key { out[p] = cut[p]; map[p] = p; p += 1 }
        let n = old.count - p, m = new.count - p
        if n == 0 || m == 0 { return (out, map) }
        func swap(_ i: Int, _ j: Int) -> Int {
            let a = old[p + i].key, b = new[p + j].key
            return a == b ? 0 : alike(a, b) ? 2 : 5
        }
        let w = m + 1, gap = 3
        var cost = [Int](repeating: 0, count: (n + 1) * w)
        for i in 0...n { cost[i * w + m] = (n - i) * gap }
        for j in 0...m { cost[n * w + j] = (m - j) * gap }
        for i in stride(from: n - 1, through: 0, by: -1) {
            for j in stride(from: m - 1, through: 0, by: -1) {
                cost[i * w + j] = min(cost[(i + 1) * w + j + 1] + swap(i, j),
                                      cost[(i + 1) * w + j] + gap, cost[i * w + j + 1] + gap)
            }
        }
        var i = 0, j = 0
        while i < n && j < m {
            let c = cost[i * w + j]
            if c == cost[(i + 1) * w + j + 1] + swap(i, j) {
                out[p + j] = cut[p + i]
                map[p + i] = p + j
                i += 1; j += 1
            } else if c == cost[(i + 1) * w + j] + gap {
                i += 1
            } else {
                // A word the old text did not have. Inside a crossed-out run it
                // is one of those words heard as two.
                out[p + j] = p + i > 0 && cut[p + i] != nil ? cut[p + i - 1] : nil
                j += 1
            }
        }
        return (out, map)
    }

    /// Where a patch belongs now: after its word, or after the nearest earlier
    /// one that is still there (-1: at the start).
    private static func moved(_ after: Int, _ map: [Int?]) -> Int {
        var i = min(after, map.count - 1)
        while i >= 0 { if let j = map[i] { return j }; i -= 1 }
        return -1
    }

    private func rebase(_ text: String) {
        let now = Self.split(text), c = Self.carry(words, cut, to: now)
        patches = patches.map { (Self.moved($0.after, c.map), $0.patch) }
        words = now; cut = c.cut
    }

    /// `text` as shown: its own words, crossed out or not, and the replacements.
    func compose(_ text: String) -> [Piece] {
        lock.lock(); defer { lock.unlock() }
        let now = Self.split(text), c = Self.carry(words, cut, to: now)
        var at: [Int: [Patch]] = [:]
        for (after, patch) in patches { at[Self.moved(after, c.map), default: []].append(patch) }
        let time = Self.now()
        var hidden = c.cut.map { $0.map { time - $0 >= Self.linger } ?? false }
        for (i, those) in at where i >= 0 {
            // The words before it are what it replaces. While they are held with the
            // mouse they stay; then they go as soon as there is something instead.
            let held = those.contains { !$0.released }, there = those.contains { !$0.text.isEmpty }
            guard held || there else { continue }
            var j = i
            while j >= 0, c.cut[j] != nil { hidden[j] = !held; j -= 1 }
        }
        var out: [Piece] = [], end = text.startIndex
        func place(_ i: Int) {
            for patch in at[i] ?? [] {
                var new = patch.cuts.compose(patch.text).map {
                    Piece(raw: $0.raw, gap: " ", cut: $0.cut, added: true, placeholder: $0.placeholder,
                          owner: $0.owner, index: $0.index, text: $0.text, hidden: $0.hidden)
                }
                if new.isEmpty {
                    guard patch.live else { continue }
                    new = [Piece(raw: "…", gap: " ", cut: false, added: true, placeholder: true,
                                 owner: patch.cuts, index: 0, text: "")]
                } else { Self.fit(&new, over: i, now, c.cut.map { $0 != nil }) }
                out += new
            }
        }
        place(-1)
        for (i, w) in now.enumerated() {
            out.append(Piece(raw: w.raw, gap: String(text[end..<w.range.lowerBound]), cut: c.cut[i] != nil, added: false,
                             placeholder: false, owner: self, index: i, text: text, hidden: hidden[i]))
            end = w.range.upperBound
            place(i)
        }
        return out
    }

    /// A replacement is transcribed as a sentence of its own: "Wednesday." for
    /// "tuesday,". Give it the capital and the punctuation of what it replaces.
    private static func fit(_ new: inout [Piece], over i: Int, _ words: [Word], _ cut: [Bool]) {
        let marks = ".,!?…;:"
        guard let first = new.firstIndex(where: { !$0.cut }), let last = new.lastIndex(where: { !$0.cut }) else { return }
        let replaces = i >= 0 && cut[i]
        var start = i
        while replaces, start > 0, cut[start - 1] { start -= 1 }
        let lower = replaces ? words[start].raw.first { $0.isLetter }?.isLowercase ?? false : i >= 0
        for i in Set([0, first]) {
            let raw = new[i].raw
            if lower, let c = raw.first, c.isUppercase, raw.dropFirst().first?.isUppercase != true {
                new[i].raw = c.lowercased() + raw.dropFirst()
            }
        }
        for i in Set([last, new.count - 1]) {
            while let c = new[i].raw.last, marks.contains(c), new[i].raw.count > 1 { new[i].raw.removeLast() }
        }
        if replaces { new[last].raw += String(words[i].raw.reversed().prefix { marks.contains($0) }.reversed()) }
    }

    static func text(_ pieces: [Piece]) -> String {
        pieces.enumerated().map { ($0.offset == 0 ? "" : $0.element.gap.isEmpty ? " " : $0.element.gap) + $0.element.raw }.joined()
    }

    /// Hang `patch` on word `index` of `text`.
    func insert(_ patch: Patch, after index: Int, in text: String) {
        lock.lock(); defer { lock.unlock() }
        rebase(text)
        patches.append((index, patch))
    }

    /// Until every replacement has its final wording.
    func waitForPatches(seconds: Double) {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline, unfinished() { usleep(20_000) }
    }
    private func unfinished() -> Bool {
        lock.lock(); let all = patches.map { $0.patch }; lock.unlock()
        return all.contains { $0.live || $0.cuts.unfinished() }
    }

    func reset() { lock.lock(); words = []; cut = []; patches = []; lock.unlock() }

    /// One flag per word of `text`: is it crossed out?
    func flags(in text: String) -> [Bool] {
        lock.lock(); defer { lock.unlock() }
        return Self.carry(words, cut, to: Self.split(text)).cut.map { $0 != nil }
    }

    func set<S: Sequence>(_ range: S, to on: Bool, in text: String) where S.Element == Int {
        lock.lock(); defer { lock.unlock() }
        rebase(text)
        for i in range where cut.indices.contains(i) { cut[i] = on ? Self.now() : nil }
    }

    /// Cross out all of `text`, or bring all of it back. `rest` follows it and
    /// stays as it is. Crossed out this way it stays in the caption until `letGo`.
    func setAll(_ on: Bool, in text: String, before rest: String = "") {
        lock.lock(); defer { lock.unlock() }
        rebase(joined(text, rest))
        for i in 0..<Self.split(text).count { cut[i] = on ? .infinity : nil }
    }
    /// What `setAll` crossed out leaves the caption now.
    func letGo() {
        lock.lock(); defer { lock.unlock() }
        for i in cut.indices where cut[i] == .infinity { cut[i] = Self.now() - Self.linger }
    }

    /// All of `old` was crossed out, and now reads `new`: words that were not in
    /// it yet are crossed out as well.
    func grow(from old: String, to new: String, before rest: String) {
        lock.lock(); defer { lock.unlock() }
        rebase(joined(old, rest))
        let now = joined(new, rest), count = Self.split(new).count
        let before = cut.prefix(Self.split(old).count).compactMap { $0 }.first, kept = Set(Self.carry(words, cut, to: Self.split(now)).map.compactMap { $0 })
        rebase(now)
        for i in 0..<count where !kept.contains(i) { cut[i] = before ?? Self.now() }
    }

    /// `text` without the crossed-out words and with their replacements. A
    /// sentence that loses its last word keeps its full stop.
    func apply(to text: String) -> (text: String, removed: Int) {
        let all = compose(text).filter { !$0.placeholder }
        guard all.contains(where: { $0.cut || $0.added }) else { return (text, 0) }
        var out = ""
        for (i, w) in all.enumerated() {
            if w.cut {
                // A replacement right behind it brings its own punctuation.
                if let next = all[i...].first(where: { !$0.cut }), next.added { continue }
                if let stop = w.raw.last, ".?!…".contains(stop), let last = out.last, !".?!…".contains(last) {
                    if ",;:".contains(last) { out.removeLast() }
                    out.append(stop)
                }
                continue
            }
            if !out.isEmpty { out += w.gap.contains { $0.isNewline } ? "\n" : " " }
            out += w.raw
        }
        return (out, all.filter { $0.cut && !$0.added }.count)
    }
}

/// One set per hold: a release that is still being transcribed keeps its own
/// while the next hold starts clean.
private let cutsLock = NSLock()
private var currentCuts = WordCuts()
var wordCuts: WordCuts { cutsLock.lock(); defer { cutsLock.unlock() }; return currentCuts }
func newWordCuts() { cutsLock.lock(); currentCuts = WordCuts(); cutsLock.unlock() }

/// A dictation that has been released but not inserted yet. Pressing Globe again
/// before it is takes it back: its text opens the new caption and speech carries
/// on from there.
///
/// dictate.py may be a moment from pasting when that press comes, so exactly one
/// side has to win. Each release puts down a file; whoever deletes it owns the
/// text — dictate.py just before it pastes, or the next hold as it starts.
final class Delivery {
    let id = String(Int(Date().timeIntervalSince1970 * 1000))
    let releasedAt = Date()
    fileprivate(set) var text: String        // a draft until `final`
    fileprivate(set) var final = false
    fileprivate(set) var continued = false
    fileprivate var path: String { "/tmp/rewrite_deliver." + id }
    init(_ text: String) { self.text = text }
}
let deliveryIdPath = "/tmp/rewrite_transcript.id"
private let deliveryLock = NSLock()
private var lastDelivery: Delivery?          // the newest release
private var carried: Delivery?               // what the current hold continues

/// At release. The text is what the caption shows; `finish` replaces it.
func newDelivery(_ draft: String) -> Delivery {
    deliveryLock.lock(); defer { deliveryLock.unlock() }
    let d = Delivery(draft)
    FileManager.default.createFile(atPath: d.path, contents: nil)
    lastDelivery = d
    return d
}

/// The final text is known. `handOff` writes it out for dictate.py, unless the
/// next hold has already taken this dictation over. Under the lock, so a hold
/// starting now cannot have its fresh files overwritten by the previous one's.
@discardableResult
func finish(_ d: Delivery, _ text: String, handOff: () -> Void) -> Bool {
    deliveryLock.lock(); defer { deliveryLock.unlock() }
    d.text = text
    d.final = true
    if d.continued { return false }
    try? d.id.write(toFile: deliveryIdPath, atomically: true, encoding: .utf8)
    handOff()
    return true
}

/// At key down: take back the last dictation if it has not been inserted.
func continueLastDelivery() -> Bool {
    deliveryLock.lock(); defer { deliveryLock.unlock() }
    carried = nil
    defer { lastDelivery = nil; try? FileManager.default.removeItem(atPath: deliveryIdPath) }
    // The limit only matters if dictate.py died without delivering: that text
    // must not turn up in front of something said much later.
    guard let d = lastDelivery, unlink(d.path) == 0,
          -d.releasedAt.timeIntervalSinceNow < 90, !(d.final && d.text.isEmpty) else { return false }
    d.continued = true
    carried = d
    return true
}

func currentCarried() -> Delivery? { deliveryLock.lock(); defer { deliveryLock.unlock() }; return carried }
/// Cancelled: the earlier words go too.
func dropCarried() { deliveryLock.lock(); carried = nil; deliveryLock.unlock() }

/// What the bucket cleared. It stays in front of what is said afterwards as text
/// carried over, all of it crossed out, so bringing it back is only a matter of
/// removing the line. It stays in sight until the speaker goes on. Belongs to one hold: a new one has other cuts.
final class Cleared {
    static let offered: TimeInterval = 5     // undo is there this long after they went on
    let delivery: Delivery, cuts: WordCuts
    private(set) var wentOn: Date?
    private(set) var undone = false
    init(_ draft: String, _ cuts: WordCuts) { delivery = Delivery(draft); self.cuts = cuts }

    var current: Bool { !undone && currentCarried() === delivery && wordCuts === cuts }
    func carry() { deliveryLock.lock(); carried = delivery; deliveryLock.unlock() }
    /// The last words were still being transcribed when it was cleared.
    func settle(_ text: String?) {
        let rest = saidText()
        deliveryLock.lock(); defer { deliveryLock.unlock() }
        if let text = text, !text.isEmpty, text != delivery.text {
            if !undone { cuts.grow(from: delivery.text, to: text, before: rest) }
            delivery.text = text
        }
        delivery.final = true
    }
    /// New words came.
    func goOn() { wentOn = Date(); cuts.letGo() }
    func undo() {
        let rest = saidText()
        deliveryLock.lock(); defer { deliveryLock.unlock() }
        undone = true
        cuts.setAll(false, in: delivery.text, before: rest)
    }
}

func carriedText(_ d: Delivery?) -> String {
    deliveryLock.lock(); defer { deliveryLock.unlock() }
    return d?.text ?? ""
}
/// The previous release can still be waiting for its last words when a quick
/// continuation is itself released.
func waitUntilFinal(_ d: Delivery?, seconds: Double) {
    guard let d = d else { return }
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
        deliveryLock.lock(); let done = d.final; deliveryLock.unlock()
        if done { return }
        usleep(20_000)
    }
}
func joined(_ a: String, _ b: String) -> String {
    let a = a.trimmingCharacters(in: .whitespacesAndNewlines), b = b.trimmingCharacters(in: .whitespacesAndNewlines)
    return a.isEmpty ? b : b.isEmpty ? a : a + " " + b
}

/// The caption's text. Click a word to cross it out, drag across several, click
/// again to bring one back. It lays its own text out, so the word under the
/// pointer is exactly the word drawn there.
final class HUDCaption: NSView {
    private let storage = NSTextStorage()
    private let lm = NSLayoutManager()
    private let box = NSTextContainer(size: NSSize(width: 100, height: 100_000))
    private let font = NSFont.systemFont(ofSize: 16, weight: .medium)

    var textWidth: CGFloat = 100 { didSet { box.size.width = textWidth } }
    var textColor: NSColor = .labelColor { didSet { restyle() } }
    var stringValue: String { storage.string }

    private var full = ""                    // the whole caption; the display may drop its start
    private var words: [NSRange] = []        // in the display; length 0 when scrolled away
    private var cut: [Bool] = []
    var added: [Bool] = []                   // set before `show`: words spoken as replacements
    private var hover: Int? { didSet { if hover != oldValue { needsDisplay = true } } }
    private var press: (from: Int, to: Int, on: Bool)?
    var pressing: Bool { press != nil }
    /// The drag is over: `range` of `text` was crossed out, or brought back.
    var onCut: ((ClosedRange<Int>, Bool, String) -> Void)?
    /// The mouse went down to cross words out, and came up again.
    var onHold: (() -> Void)?
    var onLetGo: (() -> Void)?
    private var holding = false

    override init(frame: NSRect) {
        super.init(frame: frame)
        clipsToBounds = true
        storage.addLayoutManager(lm)
        lm.addTextContainer(box)
        box.lineFragmentPadding = 2
    }
    required init?(coder: NSCoder) { fatalError() }
    override var isFlipped: Bool { true }
    override var allowsVibrancy: Bool { textColor == .labelColor }

    func height(of text: String) -> CGFloat {
        let s = NSTextStorage(string: text, attributes: [.font: font]), l = NSLayoutManager()
        let c = NSTextContainer(size: NSSize(width: textWidth, height: 100_000))
        c.lineFragmentPadding = 2
        s.addLayoutManager(l); l.addTextContainer(c)
        l.ensureLayout(for: c)
        return ceil(l.usedRect(for: c).height)
    }

    /// Plain text whose words cannot be clicked: an error, or nothing.
    func show(message: String) {
        full = ""; words = []; cut = []; added = []; press = nil; hover = nil
        storage.setAttributedString(NSAttributedString(string: message))
        restyle()
    }

    /// `display` is `text`, or "…" and the end of it when it does not all fit.
    func show(_ text: String, display: String, cut flags: [Bool]) {
        full = text
        cut = flags
        let len = (display as NSString).length
        let shift = display == text ? 0 : (text as NSString).length - (len - 1) - 1
        words = WordCuts.ranges(text).map {
            let r = NSRange($0, in: text)
            let from = max(r.location - shift, shift == 0 ? 0 : 1), to = NSMaxRange(r) - shift
            return to > from ? NSRange(location: from, length: to - from) : NSRange(location: 0, length: 0)
        }
        if let h = hover, h >= words.count { hover = nil }
        storage.setAttributedString(NSAttributedString(string: display))
        restyle()
    }

    private func isCut(_ i: Int) -> Bool {
        if let p = press, (min(p.from, p.to)...max(p.from, p.to)).contains(i) { return p.on }
        return cut.indices.contains(i) && cut[i]
    }

    private func restyle() {
        storage.beginEditing()
        storage.setAttributes([.font: font, .foregroundColor: textColor],
                              range: NSRange(location: 0, length: storage.length))
        for (i, r) in words.enumerated() where r.length > 0 && !isCut(i) && added.indices.contains(i) && added[i] {
            storage.addAttribute(.foregroundColor, value: NSColor.controlAccentColor, range: r)
        }
        for (i, r) in words.enumerated() where r.length > 0 && isCut(i) {
            // The spaces between neighbors too, so a run reads as one line.
            var r = r
            if i + 1 < words.count, isCut(i + 1) { r.length = words[i + 1].location - r.location }
            storage.addAttributes([.foregroundColor: NSColor.secondaryLabelColor,
                                   .strikethroughStyle: NSUnderlineStyle.single.rawValue,
                                   .strikethroughColor: NSColor.labelColor], range: r)
        }
        storage.endEditing()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let glyphs = lm.glyphRange(for: box)
        if press == nil, let h = hover, words.indices.contains(h), words[h].length > 0 {
            NSColor.labelColor.withAlphaComponent(0.12).setFill()
            lm.enumerateEnclosingRects(forGlyphRange: lm.glyphRange(forCharacterRange: words[h], actualCharacterRange: nil),
                                       withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0), in: box) { r, _ in
                NSBezierPath(roundedRect: r.insetBy(dx: -2, dy: 0), xRadius: 4, yRadius: 4).fill()
            }
        }
        lm.drawGlyphs(forGlyphRange: glyphs, at: .zero)
    }

    /// The word at a point in this view. `nearest` also takes the closest word on
    /// the line, for a drag that runs past the end of it.
    func word(at p: NSPoint, nearest: Bool = false) -> Int? {
        guard storage.length > 0, words.contains(where: { $0.length > 0 }) else { return nil }
        let g = lm.glyphIndex(for: p, in: box)
        let c = lm.characterIndexForGlyph(at: g)
        if !nearest {
            // A little slack around the line, none past its last word.
            let used = lm.lineFragmentUsedRect(forGlyphAt: g, effectiveRange: nil)
            guard used.insetBy(dx: -3, dy: 0).contains(p) else { return nil }
        }
        // A space belongs to the word before it, so there are no dead gaps.
        return words.lastIndex { $0.length > 0 && $0.location <= c } ?? words.firstIndex { $0.length > 0 }
    }

    /// Only the words themselves take the mouse; around them the window drags.
    override func hitTest(_ point: NSPoint) -> NSView? {
        guard !isHidden, let sv = superview else { return nil }
        let p = convert(point, from: sv)
        return bounds.contains(p) && word(at: p) != nil ? self : nil
    }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                       owner: self, userInfo: nil))
    }
    override func mouseMoved(with e: NSEvent) { hover = word(at: convert(e.locationInWindow, from: nil)) }
    override func mouseEntered(with e: NSEvent) { mouseMoved(with: e) }
    override func mouseExited(with e: NSEvent) { hover = nil }
    /// Globe came up with the mouse still down: what was selected counts.
    override func viewDidHide() { super.viewDidHide(); hover = nil; finishPress(); letGo() }

    override func mouseDown(with e: NSEvent) {
        guard let i = word(at: convert(e.locationInWindow, from: nil)) else { return }
        press = (i, i, !(cut.indices.contains(i) && cut[i]))
        restyle()
        if press?.on == true { holding = true; onHold?() }
    }
    override func mouseDragged(with e: NSEvent) {
        guard press != nil, let i = word(at: convert(e.locationInWindow, from: nil), nearest: true) else { return }
        press?.to = i
        restyle()
    }
    override func mouseUp(with e: NSEvent) { finishPress(); letGo() }
    private func letGo() {
        if holding { holding = false; onLetGo?() }
    }
    /// Also called when speech begins during the press: the selection is settled.
    func finishPress() {
        guard let p = press else { return }
        press = nil
        onCut?(min(p.from, p.to)...max(p.from, p.to), p.on, full)
    }
}

/// The panel. A press on a control or a word goes to it; anywhere else it drags
/// the window. The middle button switches the language anywhere.
final class HUDContent: NSVisualEffectView {
    enum Drag { case began, moved, ended }
    var interactive = true                   // off while folded into the circle
    var onMiddleClick: (() -> Void)?
    /// Pointer position in SCREEN coordinates: the window moves under the
    /// pointer, so window coordinates would chase themselves.
    var onDrag: ((Drag, NSPoint) -> Void)?

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard interactive, let hit = super.hitTest(point) else { return nil }
        if let t = NSApp.currentEvent?.type,
           [.otherMouseDown, .otherMouseUp].contains(t) { return self }
        return hit is HUDControl || hit is HUDCaption ? hit : self
    }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) { onDrag?(.began, NSEvent.mouseLocation) }
    override func mouseDragged(with event: NSEvent) { onDrag?(.moved, NSEvent.mouseLocation) }
    override func mouseUp(with event: NSEvent) { onDrag?(.ended, NSEvent.mouseLocation) }
    override func otherMouseDown(with event: NSEvent) {
        if event.buttonNumber == 2 { onMiddleClick?() }
    }
}

/// The microphone level as a scrolling strip across the whole caption, shown
/// until the first words arrive — in place of a "Listening…" label.
///
/// With a recognition delay above minimal, text takes a couple of seconds to
/// appear — measured at a median of 2.4s after the key goes down. For all that
/// time a static "Listening…" looked exactly like a dictation that had failed.
/// This moves with your voice from the first buffer, so it is visible at once
/// that speech is being heard. Newest on the right; a buffer is ~43ms, so the
/// strip holds the last few seconds.
final class LevelMeter: NSView {
    private var levels: [CGFloat] = []
    private let barW: CGFloat = 3, gap: CGFloat = 3

    private var capacity: Int { max(1, Int((bounds.width + gap) / (barW + gap))) }

    func push(_ level: CGFloat) {
        levels.append(level)
        if levels.count > capacity { levels.removeFirst(levels.count - capacity) }
        needsDisplay = true
    }

    func reset() { levels.removeAll(); needsDisplay = true }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.labelColor.withAlphaComponent(0.75).setFill()
        // Right-aligned, so history scrolls in from the right edge; slots not yet
        // filled draw as the silence floor — a row of dots, never an empty panel.
        let n = capacity
        let padded = [CGFloat](repeating: 0, count: max(0, n - levels.count)) + levels
        for (i, l) in padded.enumerated() {
            let h = max(3, bounds.height * l)
            let r = NSRect(x: CGFloat(i) * (barW + gap), y: (bounds.height - h) / 2,
                           width: barW, height: h)
            NSBezierPath(roundedRect: r, xRadius: barW / 2, yRadius: barW / 2).fill()
        }
    }
}

final class LiveHUD {
    static let shared = LiveHUD()

    private var window: NSWindow?
    private var label: HUDCaption?
    private var bgView: NSVisualEffectView?
    private let width: CGFloat = 800
    // The panel grows with the text instead of reserving a fixed block of screen.
    // Growth was what previously made a whole line appear at once, but the cause
    // was specifically setFrame(display: TRUE) forcing a synchronous redraw on
    // the main thread mid-speech. Resizing with display: false lets AppKit
    // coalesce the redraw, so we can have both fit-to-content and smooth text.
    // Tall enough that three control rows beside the caption are not cramped;
    // the caption itself only needs one line at this size.
    private let minHeight: CGFloat = 84
    // Three lines, then it scrolls. Measured from the field's own metrics once it
    // exists rather than set as a pixel guess, so it is exactly three lines
    // whatever the font does. The caption sits over the interface being dictated
    // into, and past a few lines it is in the way — the newest words are what
    // matter while speaking, and the whole text arrives on release anyway.
    private var maxHeight: CGFloat = 420
    private var currentHeight: CGFloat = 0
    private let padX: CGFloat = 18
    private let padY: CGFloat = 12
    // The controls' share of the width, right margin included. Reserved rather
    // than overlaid, so a long caption can never run underneath them.
    private let controlsMargin: CGFloat = 12
    private var rightW: CGFloat { HUDControls.width + controlsMargin }
    private var controls: HUDControls?
    private var badgeTimer: Timer?
    private let bottomInset: CGFloat = 90
    private var meter: LevelMeter?

    // Where the caption was dragged to, for the rest of this dictation: its
    // horizontal middle and the edge that stays put as it changes size. It wins
    // over the field's position, through the stretch and the loading circle too.
    private struct Anchor { var x: CGFloat; var y: CGFloat; let pinsTop: Bool; var screen: NSRect }
    private var dragged: Anchor?
    private var grab: (pointer: NSPoint, anchor: Anchor)?

    // Opens as a small capsule holding only the level meter, and stretches into
    // the full caption when the first words arrive. Until there are words there
    // is nothing for the full width to hold, and a big empty bar over the screen
    // promised more than was happening. The stretch keeps its anchor: centred
    // horizontally, and pinned at the edge facing the field (or the screen
    // bottom), so it grows away from what you are typing into.
    private var compact = false
    private let compactSize = NSSize(width: 300, height: 40)
    private let capsuleMicW: CGFloat = 110
    private var capsuleMic: NSTextField?
    private var expanding = false             // any frame animation in flight
    private var queuedHeight: CGFloat?
    private var glideQueued = false
    // Bumped by every show / collapse / hide, so a delayed appearance that has
    // been overtaken by one of them does nothing when it fires.
    private var showGen = 0

    // On release the caption folds into a small circle with a spinner, which
    // stays until the text is in. If there is no field to put it in, the paste
    // helper opens its "click a text field" window out of this same circle.
    private var dot = false
    private let dotSize: CGFloat = 36
    private var spinner: NSProgressIndicator?
    private var dotTimer: Timer?
    private var dotSince = Date()
    static let dotFramePath = "/tmp/rewrite_hud_dot"
    static let insertedPath = "/tmp/rewrite_insert_done"

    // Ease-out with a barely visible overshoot: the second control point sits a
    // little above 1, so the motion runs a few percent past its end and settles
    // back — enough to feel physical, not enough to read as a bounce.
    private static let settle = CAMediaTimingFunction(controlPoints: 0.3, 1.18, 0.55, 1.0)

    private func build() {
        // NSPanel, not NSWindow: .nonactivatingPanel only means anything on a panel,
        // and the caption has controls. An ordinary window would activate this
        // process on click and take focus away from the field being dictated into.
        let w = NSPanel(contentRect: NSRect(x: 0, y: 0, width: width, height: minHeight),
                        styleMask: [.borderless, .nonactivatingPanel],
                        backing: .buffered, defer: false)
        w.isFloatingPanel = true
        w.becomesKeyOnlyIfNeeded = true
        w.isOpaque = false
        w.backgroundColor = .clear
        w.level = .floating                 // above normal windows
        w.ignoresMouseEvents = false        // buttons, dragging
        w.allowsToolTipsWhenApplicationIsInactive = true   // this process never is active
        w.hasShadow = true
        // Follow the user across Spaces / over fullscreen apps.
        w.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]

        let bg = HUDContent(frame: NSRect(x: 0, y: 0, width: width, height: minHeight))
        bg.material = .hudWindow
        bg.blendingMode = .behindWindow
        bg.state = .active
        bg.wantsLayer = true
        bg.layer?.cornerRadius = 14
        bg.layer?.masksToBounds = true
        bg.autoresizingMask = [.width, .height]

        let tf = HUDCaption(frame: NSRect(x: padX, y: padY,
                                          width: width - rightW - padX * 2,
                                          height: minHeight - padY * 2))
        tf.textWidth = width - rightW - padX * 2
        tf.onHold = { replacer.press() }
        tf.onLetGo = { replacer.release() }
        tf.onCut = { [weak self] range, on, _ in
            guard let shown = self?.shown, shown.indices.contains(range.upperBound) else { return }
            // Words can belong to the dictation or to a replacement in it.
            var left = shown[range].filter { !$0.placeholder }
            while let p = left.first {
                p.owner.set(left.filter { $0.owner === p.owner }.map { $0.index }, to: on, in: p.text)
                left.removeAll { $0.owner === p.owner }
            }
            self?.lastCut = shown[range.upperBound]
            log("caption: \(range.count) word(s) \(on ? "crossed out" : "brought back")")
            // Whatever arrived during the press, or the same text restyled.
            guard let self = self else { return }
            if self.pendingText == nil { self.pendingText = self.shownText }
            self.flush()
            if on { DispatchQueue.main.asyncAfter(deadline: .now() + WordCuts.linger + 0.05) { refreshCaption() } }
        }
        let m = LevelMeter(frame: .zero)
        m.isHidden = true
        tf.autoresizingMask = [.width, .height]

        // Which language this will be pasted in and which microphone is live are
        // worth showing while speaking: both can change mid-hold, and otherwise
        // the only way to find out is to finish the sentence and see.
        let c = HUDControls(frame: NSRect(x: width - rightW, y: 0, width: HUDControls.width, height: minHeight))
        c.autoresizingMask = [.minXMargin, .height]
        c.language.onPick = { [weak self] code in self?.setLanguage(code) }
        c.clear.onClick = { [weak self] _ in self?.clearTranscript() }
        c.cancel.onClick = { _ in DispatchQueue.global().async { cancelDictation() } }
        c.autoSend.onClick = { [weak self] _ in self?.toggleAutoSend() }

        bg.addSubview(tf)
        bg.addSubview(m)
        bg.addSubview(c)

        // The capsule's right side: which microphone is being heard.
        let cm = NSTextField(labelWithString: "")
        cm.font = .systemFont(ofSize: 11, weight: .medium)
        cm.textColor = .secondaryLabelColor
        cm.alignment = .right
        cm.lineBreakMode = .byTruncatingTail
        cm.frame = NSRect(x: compactSize.width - 16 - capsuleMicW, y: (compactSize.height - 14) / 2,
                          width: capsuleMicW, height: 14)
        cm.isHidden = true
        bg.addSubview(cm)
        capsuleMic = cm

        bg.onMiddleClick = { [weak self] in self?.toggleLanguage() }
        bg.onDrag = { [weak self] phase, p in self?.drag(phase, p) }

        let sp = NSProgressIndicator(frame: NSRect(x: (dotSize - 16) / 2, y: (dotSize - 16) / 2,
                                                   width: 16, height: 16))
        sp.style = .spinning
        sp.controlSize = .small
        sp.isDisplayedWhenStopped = false
        sp.isHidden = true
        bg.addSubview(sp)
        spinner = sp
        w.contentView = bg
        window = w
        label = tf
        meter = m
        controls = c
        bgView = bg
        maxHeight = max(minHeight, heightFor("X\nX\nX") + padY * 2)
    }

    /// Update the column immediately, rather than waiting for the next tick.
    func refreshNow() { DispatchQueue.main.async { self.refreshBadge() } }

    private var cleared: Cleared?

    /// The bucket: cross out everything said so far, without stopping the
    /// recording. Clicked again while it offers that, bring it back.
    func clearTranscript() {
        if undoOffered(), let c = cleared {
            c.undo()
            cleared = nil
            log("caption: cleared text brought back")
            refreshCaption()
            refreshBadge()
            return
        }
        replacer.end()
        // What was already crossed out or replaced is settled by this: bringing
        // the text back brings back what was to be inserted.
        let cuts = wordCuts, before = currentCarried(), main = session
        let draft = cuts.apply(to: captionText()).text
        newWordCuts()
        let c = Cleared(draft, wordCuts)
        c.cuts.setAll(true, in: draft)
        main?.clearSoFar()
        previewSession?.clearSoFar()
        c.carry()
        cleared = c
        refreshCaption()
        refreshBadge()
        DispatchQueue.global(qos: .userInitiated).async {
            let exact = main?.clearedText(waiting: 1.5)
            cuts.waitForPatches(seconds: 2)
            waitUntilFinal(before, seconds: 2)
            c.settle(exact.map { cuts.apply(to: joined(carriedText(before), $0)).text })
            refreshCaption()
        }
    }

    /// Until something new is said, and a few seconds longer.
    private func undoOffered() -> Bool {
        guard let c = cleared, c.current, !carriedText(c.delivery).isEmpty else { return false }
        guard let wentOn = c.wentOn else { return true }
        return -wentOn.timeIntervalSinceNow < Cleared.offered || shown.allSatisfy { $0.cut || $0.placeholder }
    }

    private static let languagePath =
        NSString(string: "~/Library/Application Support/Echo/output_language").expandingTildeInPath

    /// Read fresh each time — dictate.py reads the same file per dictation, so
    /// what the switch says is exactly what will be pasted.
    private func currentLanguage() -> String {
        let raw = (try? String(contentsOfFile: Self.languagePath, encoding: .utf8)) ?? ""
        return raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("ru") ? "ru" : "en"
    }

    func toggleLanguage() { setLanguage(currentLanguage() == "ru" ? "en" : "ru") }

    /// Set the language from the caption itself. Writes the same file the menubar
    /// item and Globe + Space write, so all three always agree.
    func setLanguage(_ code: String) {
        let dir = (Self.languagePath as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try? (code + "\n").write(toFile: Self.languagePath, atomically: true, encoding: .utf8)
        log("caption: language set to \(code) by click")
        DispatchQueue.main.async { self.refreshBadge() }
    }

    /// "on" or "off"; dictate.py reads it when the text is ready. Off is for one
    /// dictation: the next one starts with it on again.
    private static let autoSendPath =
        NSString(string: "~/Library/Application Support/Echo/auto_send").expandingTildeInPath

    private func autoSendOn() -> Bool {
        (try? String(contentsOfFile: Self.autoSendPath, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines) == "on"
    }

    static func setAutoSend(_ on: Bool) {
        try? (on ? "on\n" : "off\n").write(toFile: autoSendPath, atomically: true, encoding: .utf8)
    }

    func toggleAutoSend() {
        let on = !autoSendOn()
        Self.setAutoSend(on)
        log("caption: auto send \(on ? "on" : "off")")
        refreshBadge()
    }

    private func refreshBadge() {
        controls?.language.selected = currentLanguage()
        controls?.autoSend.isOn = autoSendOn()
        controls?.offerUndo(undoOffered())

        // Published by the recorder when it opens the device, so this is the mic
        // actually in use rather than the one that was asked for. Deliberately a
        // file read, not a CoreAudio query: this runs on a timer several times a
        // second while the caption is up, and CoreAudio is exactly the thing that
        // has been hanging on this machine.
        let mic = (try? String(contentsOfFile: "/tmp/echo_input_actual.txt", encoding: .utf8))?
                  .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let shown = mic.isEmpty ? "—" : mic.replacingOccurrences(of: " Microphone", with: "")
        controls?.mic.name.stringValue = shown
        capsuleMic?.stringValue = shown
    }

    /// Move with the pointer. The anchor is where the drag began plus how far the
    /// pointer has gone, so stopping at a screen edge and coming back stays exact.
    private func drag(_ phase: HUDContent.Drag, _ p: NSPoint) {
        guard let w = window, !dot else { grab = nil; return }
        switch phase {
        case .began:
            // Keep growing the way it already does: down when it sits below the
            // field, up when it sits above one or at the bottom of the screen.
            let top = dragged?.pinsTop ?? (fieldSide == true)
            grab = (p, Anchor(x: w.frame.midX, y: top ? w.frame.maxY : w.frame.minY, pinsTop: top, screen: .zero))
        case .moved:
            guard let g = grab else { return }
            let dx = p.x - g.pointer.x, dy = p.y - g.pointer.y
            if dragged == nil && hypot(dx, dy) < 3 { return }     // a click, not a drag
            guard let screen = (NSScreen.screens.first { $0.frame.contains(p) } ?? w.screen)?.visibleFrame else { return }
            dragged = Anchor(x: g.anchor.x + dx, y: g.anchor.y + dy, pinsTop: g.anchor.pinsTop, screen: screen)
            glideQueued = false
            reposition(height: currentHeight)          // held until any animation ends
        case .ended:
            grab = nil
        }
    }

    /// Height `text` needs at the full text width, whatever the shape is now.
    private func heightFor(_ text: String) -> CGFloat { label?.height(of: text) ?? 0 }

    /// Beside the field being dictated into when its position is known — below
    /// it, or above if there is no room below — so the caption never covers what
    /// you are writing in. Otherwise bottom-centre of the screen holding the
    /// pointer, like live captions.
    ///
    /// The side is chosen once per recording, against the caption's MAXIMUM
    /// height, so it never jumps from below to above as the text grows. Below,
    /// the top edge stays put and it grows downward; above, it grows upward.
    ///
    /// `display: false` is important: the synchronous variant forces an immediate
    /// relayout on the main thread, which is what previously stalled the caption
    /// at each line wrap. This way AppKit redraws on its own next cycle.
    private func reposition(height: CGFloat) {
        guard let w = window, !dot else { return }
        // A resize mid-stretch would cut the animation off; apply it after.
        if expanding { queuedHeight = height; return }
        w.setFrame(targetFrame(height: height), display: false)
        updateChrome()
    }

    private func targetFrame(height: CGFloat) -> NSRect {
        let pw = dot ? dotSize : compact ? compactSize.width : width
        let ph = dot ? dotSize : compact ? compactSize.height : height
        if let d = dragged {
            let x = min(max(d.x - pw / 2, d.screen.minX), d.screen.maxX - pw)
            let y = min(max(d.pinsTop ? d.y - ph : d.y, d.screen.minY), d.screen.maxY - ph)
            return NSRect(x: x, y: y, width: pw, height: ph)
        }
        return placement(width: pw, height: ph) ?? {
            let mouse = NSEvent.mouseLocation
            let screen = NSScreen.screens.first { $0.frame.contains(mouse) }?.visibleFrame
                      ?? NSScreen.main?.visibleFrame
                      ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
            return NSRect(x: screen.midX - pw / 2, y: screen.minY + bottomInset,
                          width: pw, height: ph)
        }()
    }

    /// Which parts show in each shape, and the corner radius that goes with it.
    private func updateChrome() {
        let bg = bgView as? HUDContent
        bg?.layer?.cornerRadius = dot ? dotSize / 2 : compact ? compactSize.height / 2 : 14
        label?.isHidden = compact || dot
        controls?.isHidden = compact || dot
        capsuleMic?.isHidden = !compact || dot
        if dot { meter?.isHidden = true }
        spinner?.isHidden = !dot
        // Autoresizing is off while folded: shrinking to a 36pt circle would
        // squeeze the caption below zero width, AppKit clamps it, and on the
        // way back it came out wider than its slot — running under the
        // controls. The full layout is set explicitly instead.
        bg?.autoresizesSubviews = !dot
        if !compact && !dot, let bg = bg {
            let b = bg.bounds
            label?.frame = NSRect(x: padX, y: padY, width: width - rightW - padX * 2,
                                  height: max(0, b.height - padY * 2))
            controls?.frame = NSRect(x: width - rightW, y: 0, width: HUDControls.width, height: b.height)
            controls?.needsLayout = true
        }
        bg?.interactive = !dot
    }

    /// Appear by rising a few points into place while fading in, with the same
    /// faint overshoot as the stretch. Shown WITHOUT taking focus.
    private func riseIn() {
        guard let w = window else { return }
        let final = w.frame
        if expanding { w.orderFrontRegardless(); return }   // an error is already stretching it
        w.setFrame(final.offsetBy(dx: 0, dy: -14), display: false)
        w.alphaValue = 0
        w.orderFrontRegardless()
        expanding = true
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.3
            ctx.timingFunction = Self.settle
            w.animator().setFrame(final, display: true)
            w.animator().alphaValue = 1
        }, completionHandler: { self.animationEnded() })
    }

    /// Whatever was held back while a frame animation ran: a move to the field
    /// that turned up meanwhile, or a height the text grew to.
    private func animationEnded() {
        expanding = false
        if glideQueued { glideQueued = false; glide(); return }
        if let q = queuedHeight { queuedHeight = nil; reposition(height: q) }
    }

    /// Move to where the caption belongs now — beside a field whose position
    /// arrived after it was already showing — by sliding, not jumping.
    private func glide() {
        guard let w = window, w.isVisible else { return }
        if expanding { glideQueued = true; return }
        let target = targetFrame(height: currentHeight)
        if target == w.frame { return }
        expanding = true
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.3
            ctx.timingFunction = Self.settle
            w.animator().setFrame(target, display: true)
        }, completionHandler: {
            self.updateChrome()
            self.animationEnded()
            self.placeMeter(listening: (self.label?.stringValue ?? "").isEmpty && self.errorText == nil)
        })
    }

    /// Release: fold into the loading circle, at the same anchor. Called on key
    /// up; the circle stays until dictate.py reports the text delivered (or the
    /// paste helper takes over with its own window).
    func collapse() {
        DispatchQueue.main.async {
            self.showGen += 1
            guard let w = self.window, w.isVisible, !self.dot else { return }
            self.dot = true
            self.compact = false
            self.queuedHeight = nil
            self.glideQueued = false
            self.dotSince = Date()
            w.alphaValue = 1
            self.updateChrome()
            self.spinner?.isHidden = true          // until the shape has settled
            self.badgeTimer?.invalidate(); self.badgeTimer = nil
            let target = self.targetFrame(height: self.dotSize)
            // Where the circle sits, for the paste helper to grow its window from.
            try? "\(target.minX) \(target.minY) \(target.width) \(target.height)"
                .write(toFile: Self.dotFramePath, atomically: true, encoding: .utf8)
            self.expanding = true
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.3
                ctx.timingFunction = Self.settle
                w.animator().setFrame(target, display: true)
            }, completionHandler: {
                self.expanding = false
                guard self.dot else { return }
                self.spinner?.isHidden = false
                self.spinner?.startAnimation(nil)
            })
            self.dotTimer?.invalidate()
            let t = Timer.scheduledTimer(withTimeInterval: 0.08, repeats: true) { [weak self] _ in
                guard let self = self else { return }
                let done = (try? FileManager.default.attributesOfItem(atPath: Self.insertedPath))?[.modificationDate]
                    .flatMap { $0 as? Date }.map { $0 >= self.dotSince.addingTimeInterval(-0.5) } ?? false
                // A cap, so a dictate.py that never reports back cannot leave the
                // circle spinning on screen.
                if done || -self.dotSince.timeIntervalSinceNow > 30 { self.dismissDot() }
            }
            RunLoop.main.add(t, forMode: .common)
            self.dotTimer = t
        }
    }

    /// The text is in (or handed on): the circle fades out where it is.
    private func dismissDot() {
        dotTimer?.invalidate(); dotTimer = nil
        guard dot, let w = window else { return }
        let gen = showGen
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.18
            w.animator().alphaValue = 0
        }, completionHandler: {
            guard gen == self.showGen else { return }   // a new dictation took the window
            self.spinner?.stopAnimation(nil)
            self.dot = false
            w.orderOut(nil)
            w.alphaValue = 1
        })
    }

    /// Capsule → full caption, keeping the anchor. The text and controls
    /// appear once the shape has settled, not stretched along with it.
    private func expand(height: CGFloat) {
        guard compact, !dot, let w = window else { return }
        w.alphaValue = 1          // words can arrive while it is still rising in
        compact = false
        meter?.isHidden = true
        label?.isHidden = true; controls?.isHidden = true
        capsuleMic?.isHidden = true
        (bgView as? HUDContent)?.layer?.cornerRadius = 14
        expanding = true
        let target = targetFrame(height: height)
        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.28
            ctx.timingFunction = Self.settle
            w.animator().setFrame(target, display: true)
        }, completionHandler: {
            self.updateChrome()
            self.animationEnded()
            self.placeMeter(listening: (self.label?.stringValue ?? "").isEmpty && self.errorText == nil)
        })
    }

    /// Chosen side for this recording: nil until the field's position is known.
    private var fieldSide: Bool? = nil        // true = below the field
    private let fieldGap: CGFloat = 8

    /// A frame beside the field, or nil to fall back to the screen default.
    /// The field's position is published by the paste helper when it captures
    /// the field at hold start (accessibility coordinates, top-left origin).
    private func placement(width: CGFloat, height: CGFloat) -> NSRect? {
        guard let raw = try? String(contentsOfFile: "/tmp/rewrite_field_frame", encoding: .utf8),
              let attrs = try? FileManager.default.attributesOfItem(atPath: "/tmp/rewrite_field_frame"),
              let mtime = attrs[.modificationDate] as? Date,
              mtime >= recordingStartedAt.addingTimeInterval(-2) else { return nil }
        let n = raw.split(separator: " ").compactMap { Double($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
        guard n.count == 4, let h0 = NSScreen.screens.first?.frame.height else { return nil }
        // To Cocoa coordinates: bottom-left origin.
        let field = NSRect(x: n[0], y: h0 - n[1] - n[3], width: n[2], height: n[3])
        guard let screen = NSScreen.screens.first(where: {
                  $0.frame.intersects(field) })?.visibleFrame else { return nil }

        if fieldSide == nil {
            let roomBelow = field.minY - fieldGap - screen.minY
            let roomAbove = screen.maxY - (field.maxY + fieldGap)
            if roomBelow >= maxHeight { fieldSide = true }
            else if roomAbove >= maxHeight { fieldSide = false }
            else { fieldSide = roomBelow >= roomAbove }
        }
        var x = field.midX - width / 2
        x = min(max(x, screen.minX + 8), screen.maxX - width - 8)
        var y = fieldSide! ? field.minY - fieldGap - height : field.maxY + fieldGap
        y = min(max(y, screen.minY), screen.maxY - height)
        return NSRect(x: x, y: y, width: width, height: height)
    }

    func show() {
        DispatchQueue.main.async {
            if self.window == nil { self.build() }
            self.label?.show(message: "")
            self.meter?.reset()
            self.refreshBadge()
            // Poll while visible: the language can change mid-hold and there is no
            // notification to hang this off.
            self.badgeTimer?.invalidate()
            let t = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
                guard let self = self else { return }
                self.refreshBadge()
                // The field's position can land after the caption appears; slide
                // beside it as soon as it does.
                if self.fieldSide == nil, self.dragged == nil, !self.dot, self.window?.isVisible == true,
                   self.placement(width: 1, height: 1) != nil { self.glide() }
            }
            RunLoop.main.add(t, forMode: .common)
            self.badgeTimer = t
            self.pendingText = nil
            self.fieldSide = nil
            self.dragged = nil
            self.grab = nil
            self.compact = true
            self.dot = false
            self.dotTimer?.invalidate(); self.dotTimer = nil
            self.spinner?.stopAnimation(nil)
            self.window?.orderOut(nil)
            self.window?.alphaValue = 1
            self.expanding = false
            self.queuedHeight = nil
            self.glideQueued = false
            self.currentHeight = self.minHeight
            self.updateChrome()
            if let w = self.window {
                // Back to the full layout at full size before shrinking to the
                // capsule, so autoresizing starts from frames that are right.
                (self.bgView as? HUDContent)?.autoresizesSubviews = false
                w.setFrame(NSRect(origin: w.frame.origin, size: NSSize(width: self.width, height: self.minHeight)), display: false)
                let c = self.compact; self.compact = false; self.updateChrome(); self.compact = c
                self.updateChrome()
            }
            self.showGen += 1
            self.appear(gen: self.showGen, until: Date().addingTimeInterval(0.35))
        }
    }

    /// Rise in beside the field — waiting a moment for its position if it has
    /// not been published yet. Appearing at the screen default and then moving
    /// was the flicker: capsule at the bottom, stretch, then a jump to the field.
    private func appear(gen: Int, until: Date) {
        guard gen == showGen else { return }
        if placement(width: 1, height: 1) == nil && Date() < until {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) { self.appear(gen: gen, until: until) }
            return
        }
        reposition(height: minHeight)
        placeMeter(listening: true)
        applyError()                      // it may have arrived before the caption
        riseIn()
        if pendingText != nil && !flushQueued { flush() }
    }

    /// Latest text awaiting display, and whether a flush is already queued.
    /// Deltas can arrive faster than the window can redraw, so the newest text
    /// is applied on a fixed interval instead of once per delta.
    private var pendingText: String?
    private var flushQueued = false
    private let flushInterval = 0.05

    func update(_ text: String) {
        DispatchQueue.main.async {
            self.pendingText = text
            guard !self.flushQueued else { return }
            self.flushQueued = true
            DispatchQueue.main.asyncAfter(deadline: .now() + self.flushInterval) {
                self.flush()
            }
        }
    }

    /// What the caption shows now, and the plain text it was made from.
    private var shown: [WordCuts.Piece] = []
    private var shownText = ""
    private var lastCut: WordCuts.Piece?

    /// Speech began while words were held: it goes in after them.
    func insert(_ patch: Patch) {
        DispatchQueue.main.async {
            self.label?.finishPress()
            guard let p = self.lastCut else { return }
            p.owner.insert(patch, after: p.index, in: p.text)
            refreshCaption()
        }
    }

    /// Main thread only. Sets the visible text, then grows the panel to fit it —
    /// resizing only when the height actually changed, and never with a
    /// synchronous redraw. Past maxHeight the front is trimmed instead, which
    /// reads as the caption scrolling up.
    private func flush() {
        flushQueued = false
        guard let raw = pendingText, let label = label else { return }
        // Not on screen yet (text carried over is there before the window is):
        // stretching now would do it in the wrong place. `appear` flushes.
        if compact, !dot, window?.isVisible != true { return }
        if label.pressing { return }      // words must not move while being selected; onCut flushes
        pendingText = nil
        if errorText != nil || dot { return }

        shownText = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let c = cleared, c.current, c.wentOn == nil, saidText().contains(where: { $0.isLetter || $0.isNumber }) {
            c.goOn()
            DispatchQueue.main.asyncAfter(deadline: .now() + Cleared.offered + 0.05) { refreshCaption() }
        }
        shown = wordCuts.compose(shownText).filter { !$0.hidden }
        let t = WordCuts.text(shown)
        var display = t

        let fits = maxHeight - padY * 2
        if heightFor(display) > fits {
            // Binary-search the longest suffix that still fits, so the newest
            // words — what's being spoken right now — stay visible.
            let chars = Array(display)
            var lo = 0, hi = chars.count
            while lo < hi {
                let mid = (lo + hi) / 2                     // drop `mid` chars
                let candidate = "…" + String(chars[mid...])
                if heightFor(candidate) > fits { lo = mid + 1 } else { hi = mid }
            }
            display = lo >= chars.count ? String(chars.suffix(40))
                                        : "…" + String(chars[lo...])
        }
        controls?.offerUndo(undoOffered())
        label.added = shown.map { $0.added }
        label.show(t, display: display, cut: shown.map { $0.cut })

        let h = min(max(heightFor(display) + padY * 2, minHeight), maxHeight)
        if compact && !t.isEmpty {
            currentHeight = h
            expand(height: h)
            return
        }
        if abs(h - currentHeight) > 0.5 {
            currentHeight = h
            reposition(height: h)
        }
        placeMeter(listening: t.isEmpty)
    }

    /// Set when the API refused this recording outright. Shown instead of the
    /// meter and never overwritten by an (empty) caption until the next hold.
    private var errorText: String?

    func showError(_ msg: String) {
        DispatchQueue.main.async {
            guard self.errorText == nil else { return }
            self.errorText = msg
            self.applyError()
        }
    }

    func clearError() {
        DispatchQueue.main.async {
            self.errorText = nil
            self.label?.textColor = .labelColor
        }
    }

    private func applyError() {
        guard let msg = errorText, let label = label, !dot else { return }
        meter?.isHidden = true
        label.textColor = .systemRed
        label.show(message: msg)
        let h = min(max(heightFor(msg) + padY * 2, minHeight), maxHeight)
        currentHeight = h
        if compact { expand(height: h) } else { reposition(height: h) }
    }

    /// Microphone level, 0…1, from the audio tap.
    func level(_ l: CGFloat) {
        DispatchQueue.main.async { self.meter?.push(l) }
    }

    /// The meter stands in for text until there is some: once words are on
    /// screen they are the proof of hearing. It fills the caption's text area,
    /// centred vertically in the panel.
    private func placeMeter(listening: Bool) {
        guard let m = meter, !expanding else { return }
        if dot { m.isHidden = true; return }
        m.isHidden = !listening
        guard listening else { return }
        if compact {
            let h: CGFloat = 16
            m.frame = NSRect(x: 18, y: (compactSize.height - h) / 2,
                             width: compactSize.width - 18 - 16 - capsuleMicW - 12, height: h)
        } else {
            let h: CGFloat = 28
            let panelH = window?.frame.height ?? minHeight
            m.frame = NSRect(x: padX, y: (panelH - h) / 2,
                             width: width - rightW - padX * 2, height: h)
        }
        m.needsDisplay = true
    }

    func hide() {
        DispatchQueue.main.async {
            self.showGen += 1
            self.dot = false
            self.dotTimer?.invalidate(); self.dotTimer = nil
            self.spinner?.stopAnimation(nil)
            self.meter?.reset()
            self.badgeTimer?.invalidate()
            self.badgeTimer = nil
            self.window?.orderOut(nil)
        }
    }
}

// Declared above RealtimeSession, which reads it when a session is built. Top-level
// globals initialise in source order and the poll thread starts during that init,
// so a start flag already present at launch can reach this before it exists —
// the ordering trap that has already caused one crash in this file.
let delayFile = NSString(string: "~/Library/Application Support/Echo/transcribe_delay")
                .expandingTildeInPath

/// The configured tier, falling back to the default for anything unrecognised — a
/// typo in the file must not be able to take dictation down.
func transcribeDelay() -> String {
    guard let raw = try? String(contentsOfFile: delayFile, encoding: .utf8) else {
        return RealtimeSession.defaultDelay
    }
    let v = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    return RealtimeSession.validDelays.contains(v) ? v : RealtimeSession.defaultDelay
}

/// Leave out the sounds of thinking: "um", "uh", "э-э", "мм". hesitation.py does
/// the same to the translation, so keep the two alike.
///
/// Kept: words that mean something ("mm-hmm", "uh-huh", "ага", "а"), units
/// ("10 mm"), abbreviations ("UM"), and a sound in quotes, which is being talked
/// about.
enum Hesitation {
    private static func whole(_ p: String) -> NSRegularExpression {
        try! NSRegularExpression(pattern: "^(?:" + p + ")$", options: .caseInsensitive)
    }
    private static let sound = whole("u+h+m*|u+m+|e+rm+|e+r|e+h|h+m+|m{2,}"
        + "|э+(?:-э+)*(?:-?[мх]*м)?|[мхг]м+|м{2,}|м+(?:-м+)+|а{3,}|а+(?:-а+)+|ы{2,}")
    private static let unit = whole("mm|мм")
    /// "ten mm", "в мм": the unit, not the sound.
    private static let counted = whole(".*\\d|в|in|per|сколько|несколько|few|"
        + "(?:one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|thir|fif|twen|for|hundred|"
        + "од[ин]|дв[аеу]|тр[ие]|четыр|пят|шест|сем|вос[еь]м|девя|деся|сорок|сто$|полтор).*")
    private static let letter = whole("букв\\w*|letter")
    private static func fits(_ r: NSRegularExpression, _ s: String) -> Bool {
        r.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
    }
    private static let dashes = "—–-", ends = ".!?…"

    static func removed(from text: String) -> String {
        var out: [(gap: String, word: String)] = []
        var space = "", capital = false      // left behind by a sound that was dropped
        var rest = Substring(text)
        while true {
            var gap = String(rest.prefix { $0.isWhitespace })
            rest = rest.dropFirst(gap.count)
            var token = String(rest.prefix { !$0.isWhitespace })
            if token.isEmpty { break }
            rest = rest.dropFirst(token.count)

            let core = token.drop { (dashes + "…").contains($0) }
            var body = core
            while let c = body.last, (",;:" + ends + dashes).contains(c) { body.removeLast() }
            let tail = core.dropFirst(body.count), word = String(body)
            let before = out.last?.word ?? ""
            let bare = before.trimmingCharacters(in: CharacterSet(charactersIn: ",;:\"'«»()" + ends + dashes))
            var isSound = !word.isEmpty && (fits(sound, word)
                || (word.lowercased() == "ah" && (tail.first == "," || tail.first == "…")))
            if isSound, word.count > 1, word == word.uppercased() { isSound = false }
            if isSound, fits(unit, word), fits(counted, bare) { isSound = false }
            if isSound, fits(letter, bare) { isSound = false }
            if isSound {
                if gap.contains("\n"), !space.contains("\n") { space = gap }
                let ended = before.last.map { ends.contains($0) } ?? true
                if ended, word.first!.isUppercase { capital = true }
                // Its full stop ends the words before it.
                let end = tail.trimmingCharacters(in: CharacterSet(charactersIn: "…,;:" + dashes))
                if let e = end.first, end != "...", !before.isEmpty, !ended {
                    var b = before
                    while let c = b.last, (",;:" + dashes).contains(c) { b.removeLast() }
                    out[out.count - 1].word = b + String(e)
                }
                continue
            }
            if !space.isEmpty { gap = space; space = "" }
            if capital { token = token.prefix(1).uppercased() + token.dropFirst(); capital = false }
            out.append((out.isEmpty ? "" : gap, token))
        }
        return out.map { $0.gap + $0.word }.joined()
    }
}

// ── Realtime WebSocket session ───────────────────────────────────────────────
/// OpenAI does the listening: it understands Russian mixed with English terms
/// better. "inworld" in ~/Library/Application Support/Echo/recognizer switches to
/// Inworld (0.13s to the final text against ~0.5s, at a tenth of the price), read
/// anew for each recording. OpenAI is its backup: the sound of an utterance is kept until
/// its text is in, so if Inworld fails OpenAI hears all of it again, and Inworld
/// is left alone for the next minutes.
final class RealtimeSession {
    private static let downLock = NSLock()
    private static var downUntil = Date.distantPast
    private static func inworldUsable() -> Bool {
        let path = NSString(string: "~/Library/Application Support/Echo/recognizer").expandingTildeInPath
        guard (try? String(contentsOfFile: path, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "inworld" else { return false }
        downLock.lock(); defer { downLock.unlock() }
        return inworldKey != nil && downUntil < Date()
    }
    private(set) var onInworld: Bool
    /// Inworld failed during this session and OpenAI is redoing it.
    private(set) var fellBack = false
    private let key: String
    private var closed = false
    private var kept: [Data] = []            // the utterance so far, for the backup
    private var rescue = ""                  // what Inworld had when it failed
    private var owed = false                 // the backup still has to be told to finish
    private var ownCommit = false            // …and that one is counted already
    private var partial = ""                 // Inworld's text for the turn being spoken
    private var breaks: [Int] = []           // words after which the caption breaks a line
    private var turnBytes = 0                // sent since Inworld last closed a turn
    private var maybeForced = false
    /// Inworld closes a turn by itself after 30s of sound.
    private static let forcedTurn = (27.5 * 48000)...(31.0 * 48000)

    // gpt-live-transcribe streams transcript deltas AS SPEECH ARRIVES, which is
    // what makes the live HUD actually live. gpt-4o-transcribe only emits text
    // once an utterance has been committed, so nothing appeared until you
    // paused. The trade-off: this model rejects turn_detection ("Turn detection
    // is not supported for this transcription model"), so there are no
    // speech_started/stopped events and pauses are inferred from gaps between
    // deltas instead.
    static let model = "gpt-live-transcribe"
    // Russian only, not ["ru","en"]. With both listed the model auto-detects per
    // utterance and reliably mis-called the opening word as English before
    // settling into Russian — the first word of almost every dictation. The
    // speaker dictates in Russian; English technical terms inside that speech
    // survive fine, and the translate step in dictate.py turns the whole thing
    // into English regardless, so there is nothing for "en" to earn here.
    static let languages = ["ru"]

    // How much audio the model hears before committing tokens. The server names
    // all five when it rejects a bad one: minimal, low, medium, high, xhigh.
    // Lower gets text on screen sooner and identifies the language worse — which
    // is what made the opening words come back as Chinese or English.
    //
    // Read per session rather than baked in, so it can be changed from the
    // menubar and apply to the next hold. Only the speaker can judge this trade.
    static let validDelays = ["minimal", "low", "medium", "high", "xhigh"]
    static let defaultDelay = "low"
    let delay: String

    /// A preview session exists only to put words on screen quickly: it runs at
    /// "minimal" alongside the main session, on the same audio, and its text is
    /// never pasted. The main session keeps the slower, more accurate tier the
    /// speaker chose, and its transcript is what gets handed off. So the caption
    /// no longer has to wait for accuracy, and accuracy no longer has to be traded
    /// for a caption that keeps up.
    let isPreview: Bool

    // Told to the model as context, which is why this string is Russian: it is
    // functional input to an acoustic model, not copy anyone reads. Priming with
    // Russian text is what stops the opening words being decoded as some other
    // language — "languages" turns out to be a hint list the model can still
    // depart from, confirmed by asking the server what it applied: it reports
    // languages ["ru"] and a separate, unused prompt field. With delay "minimal"
    // the model commits tokens before it has heard enough to identify the
    // language, so the first word or two came back as Chinese, English or
    // nonsense. The domain words are here for the same reason — they are the
    // vocabulary actually being dictated, so the model reaches for them instead
    // of inventing look-alikes.
    static let prompt = "Транскрибируй речь только на русском языке. "
                      + "Не переключайся на другие языки. Тематика — "
                      + "веб-интерфейсы: инпут, кнопка, дропдаун, домен, "
                      + "воркспейс, мобильная версия, иконка в меню."

    private var ws: URLSessionWebSocketTask
    private let lock = NSLock()
    private var configured = false
    private var pending: [Data] = []       // audio captured before session.updated
    // Two texts, deliberately: `deltaText` is the fast, rougher stream used only
    // to drive the live HUD, while `transcript` holds the server's authoritative
    // completed transcription and is what actually gets pasted. Streaming trades
    // accuracy for latency, so this keeps the preview snappy without degrading
    // the result. deltaText is the fallback if no completed event arrives.
    private(set) var transcript = ""
    private var deltaText = ""
    private var lastActivity = Date()
    // Every committed utterance produces exactly one transcription. Counting
    // both lets stopRecording wait for the LAST segment instead of guessing
    // from "the transcript stopped growing" — which bailed early after a pause
    // and silently dropped the tail of the dictation.
    private var committedCount = 0
    private var completedCount = 0
    // Utterances committed at or before this point were cleared by the user. Their
    // transcriptions are still in flight and will arrive afterwards; without this
    // they would append themselves back into a transcript that was just emptied.
    private var discardThrough = 0
    private var binned: String? = nil        // …their text all the same, for undo
    // CLEAR used to only empty the text. But nothing is committed until release
    // — there is no server VAD on this model — so the whole hold was one
    // utterance, and the speech before CLEAR came back inside the final
    // transcript and was pasted anyway. CLEAR now commits the audio so far as an
    // utterance of its own and discards that item by id: its deltas, and its
    // completed transcript, whenever they arrive.
    private var discardedItems = Set<String>()
    private var discardNextCommit = false
    private var currentItemId: String?
    private var bytesSinceCommit = 0
    private var commitRejected = false

    // Pause tracking: a noticeable silence between utterances almost always
    // means a new thought, so it becomes a line break instead of a space.
    // speech_started/stopped bracket each utterance, and they arrive in order,
    // so a FIFO of "was this utterance preceded by a long pause?" lines up with
    // the transcription-completed events.
    // Pause detection for the LIVE CAPTION ONLY. Earlier attempts failed because
    // delta arrival tracked the model's processing rhythm rather than speech, but
    // with delay="minimal" deltas now land as the words are spoken, so a gap
    // between them does correspond to a real pause.
    //
    // This is deliberately cosmetic: it marks up `deltaText` (the HUD string),
    // never `transcript` (what gets pasted). The pasted text is paragraphed by
    // the translate step in dictate.py, which splits on meaning. So a mistuned
    // threshold can only look wrong on screen — it cannot corrupt the output.
    //
    // Threshold picked from 125 logged breaks rather than by feel. Their gaps
    // form a dense cluster from 1.0–2.25s (78% of them) and then collapse to a
    // thin tail — two populations: ordinary between-phrase timing, and pauses the
    // speaker actually meant. 1.2s sliced through the middle of the first one, so
    // the caption broke mid-sentence while dictating normally. 2.5s sits in the
    // gap between them and keeps the 18% that look deliberate.
    // Raised from 2.5s and softened from a blank line to a single line break:
    // the caption is three lines tall, and a blank line spent a third of it on
    // what was usually an ordinary breath. Only a pause of 3s or more earns a
    // new line now. The pasted text is unaffected — the translate step
    // paragraphs it by meaning.
    static let pauseBreakSeconds = 3.0
    private var lastDeltaAt: Date? = nil

    init(key: String, preview: Bool = false) {
        isPreview = preview
        delay = preview ? "minimal" : transcribeDelay()
        self.key = key
        onInworld = !preview && Self.inworldUsable()
        ws = onInworld ? Self.inworldSocket() : Self.openAISocket(key)
    }

    private static func openAISocket(_ key: String) -> URLSessionWebSocketTask {
        var req = URLRequest(url: URL(string: "wss://api.openai.com/v1/realtime?intent=transcription")!)
        req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        return URLSession(configuration: .default).webSocketTask(with: req)
    }
    private static func inworldSocket() -> URLSessionWebSocketTask {
        var req = URLRequest(url: URL(string: "wss://api.inworld.ai/stt/v1/transcribe:streamBidirectional")!)
        req.setValue("Basic \(inworldKey ?? "")", forHTTPHeaderField: "Authorization")
        return URLSession(configuration: .default).webSocketTask(with: req)
    }

    func start() {
        ws.resume()
        receive()
        if onInworld {
            lock.lock(); configured = true; lock.unlock()      // it takes sound straight after this
            sendJSON(["transcribeConfig": [
                "modelId": "inworld/inworld-stt-1.5", "language": "ru",
                "audioEncoding": "LINEAR16", "sampleRateHertz": 24000, "numberOfChannels": 1,
                "prompts": inworldVocabulary(),
                // No turns of its own: commit() says when the speaker is done.
                "inworldSttV1Config": ["vadThreshold": 0],
            ] as [String: Any]])
        } else { configureOpenAI() }
    }

    private func configureOpenAI() {
        // Configure the transcription session (GA format, validated by probe).
        sendJSON([
            "type": "session.update",
            "session": [
                "type": "transcription",
                "audio": ["input": [
                    "format": ["type": "audio/pcm", "rate": 24000],
                    "transcription": [
                        "model": Self.model,
                        // "languages" (plural array) is the documented field. The
                        // singular "language" was silently ignored, leaving the
                        // model to auto-detect — which is why a stray Chinese
                        // character sometimes appeared at the start. Both ru and
                        // en are listed because dictation mixes them ("localhost",
                        // "restore").
                        "languages": Self.languages,
                        "prompt": Self.prompt + vocabularyHint(),
                        // Lowest latency, so words appear as they're spoken. Safe
                        // because the text we paste comes from the completed
                        // transcript, not this stream — a rougher live preview
                        // costs us nothing.
                        "delay": delay,
                    ],
                    // No turn_detection here: gpt-live-transcribe rejects it.
                ]],
            ],
        ])
    }

    private func sendJSON(_ obj: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: obj),
              let s = String(data: data, encoding: .utf8) else { return }
        ws.send(.string(s)) { e in if let e = e { log("send err: \(e)") } }
    }

    /// Feed 24kHz/PCM16 mono audio. Buffered until the session is configured.
    func sendAudio(_ pcm: Data) {
        lock.lock()
        let ready = configured
        if !ready { pending.append(pcm) }
        bytesSinceCommit += pcm.count
        turnBytes += pcm.count
        let inworld = onInworld
        if inworld { kept.append(pcm) }
        lock.unlock()
        if inworld {
            sendJSON(["audioChunk": ["content": pcm.base64EncodedString()]])
        } else if ready {
            sendJSON(["type": "input_audio_buffer.append", "audio": pcm.base64EncodedString()])
        }
    }

    func commit() {
        lock.lock()
        let empty = bytesSinceCommit == 0
        bytesSinceCommit = 0
        if onInworld {
            if empty { commitRejected = true; lock.unlock(); return }
            committedCount += 1
            let mine = committedCount
            lock.unlock()
            sendJSON(["endTurn": [String: Any]()])
            // It answers in 0.1-0.2s, with an empty text when there were no words.
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.9) { [weak self] in
                guard let self = self else { return }
                self.lock.lock(); let late = self.onInworld && self.completedCount < mine; self.lock.unlock()
                if late { self.fallBack("no text 0.9s after the end") }
            }
            return
        }
        // Being redone by OpenAI and not connected yet: told once the sound is in.
        if fellBack && !configured { owed = true; ownCommit = true; committedCount += 1; lock.unlock(); return }
        lock.unlock()
        sendJSON(["type": "input_audio_buffer.commit"])
    }
    func close() {
        lock.lock(); closed = true; kept = []; let w = ws; lock.unlock()
        w.cancel(with: .normalClosure, reason: nil)
    }

    /// Let OpenAI hear everything again, from the start of the utterance.
    private func fallBack(_ why: String) {
        lock.lock()
        guard onInworld, !closed else { lock.unlock(); return }
        let old = ws
        rescue = inworldText()
        if completedCount < discardThrough { binned = nil }      // it is not transcribed again
        onInworld = false; fellBack = true; configured = false
        pending = kept; kept = []
        transcript = ""; deltaText = ""; partial = ""; breaks = []; lastDeltaAt = nil
        // Pieces cleared by the user are not in `kept`; one asked for still counts.
        owed = committedCount > completedCount && committedCount > discardThrough
        ownCommit = owed
        committedCount = owed ? 1 : 0; completedCount = 0; discardThrough = 0
        ws = Self.openAISocket(key)
        let new = ws
        lock.unlock()
        old.cancel(with: .goingAway, reason: nil)
        Self.downLock.lock(); Self.downUntil = Date().addingTimeInterval(5 * 60); Self.downLock.unlock()
        log("Inworld: \(why) — OpenAI takes over")
        new.resume()
        receive()
        configureOpenAI()
    }

    /// Everything Inworld has heard. Call with the lock held.
    private func inworldText() -> String {
        [transcript, partial].filter { !$0.isEmpty }.joined(separator: " ")
    }

    /// Names it writes wrongly every time. "Эко" only as a capitalized word of its
    /// own: that is how it writes a name, unlike "эко-упаковка".
    private static func knownNames(_ s: String) -> String {
        s.replacingOccurrences(of: "\\bCloud Code\\b", with: "Claude Code", options: [.regularExpression, .caseInsensitive])
         .replacingOccurrences(of: "(?<=[\\p{L},] )Эко(?![\\w-])", with: "Echo", options: .regularExpression)
    }

    private func handleInworld(_ obj: [String: Any]) {
        if let e = obj["error"] as? [String: Any] {
            fallBack(String("\(e["message"] ?? e)".prefix(160)))
            return
        }
        guard let t = (obj["result"] as? [String: Any])?["transcription"] as? [String: Any],
              let raw = t["transcript"] as? String else { return }
        // It writes a silence as " ... ".
        let text = Self.knownNames(raw.replacingOccurrences(of: " ... ", with: " "))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        lock.lock()
        guard onInworld else { lock.unlock(); return }
        let cleared = completedCount < discardThrough
        if t["isFinal"] as? Bool != true {
            if !cleared { partial = text }
        } else {
            if !cleared, !text.isEmpty { transcript += transcript.isEmpty ? text : " " + text }
            if cleared { bin(text) }
            partial = ""
            if completedCount < committedCount {
                // Let go right at 30s? Then this may be the turn it closed by
                // itself, with the last words still to come.
                if !maybeForced, Self.forcedTurn.contains(Double(turnBytes)) {
                    maybeForced = true
                    let mine = committedCount
                    DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.35) { [weak self] in
                        guard let self = self else { return }
                        self.lock.lock()
                        if self.onInworld, self.maybeForced { self.maybeForced = false; self.completedCount = max(self.completedCount, mine) }
                        self.lock.unlock()
                    }
                } else { maybeForced = false; completedCount += 1 }
            }
            turnBytes = 0
        }
        let words = inworldText().split(separator: " ")
        let before = deltaText.split(whereSeparator: { $0.isWhitespace }).count
        let first = lastDeltaAt == nil && !words.isEmpty
        if words.count > before {
            if let last = lastDeltaAt, before > 0, -last.timeIntervalSinceNow >= Self.pauseBreakSeconds { breaks.append(before) }
            lastDeltaAt = Date()
        }
        var shown = ""
        for (i, w) in words.enumerated() { shown += (i == 0 ? "" : breaks.contains(i) ? "\n" : " ") + w }
        deltaText = shown
        lastActivity = Date()
        let counts = "\(completedCount)/\(committedCount)"
        lock.unlock()
        if first { log("caption: first text \(Int(-recordingStartedAt.timeIntervalSinceNow * 1000))ms after press (Inworld)") }
        if t["isFinal"] as? Bool == true {
            log("utterance transcribed \(counts) (\(text.count) chars, Inworld)" + (cleared ? " — discarded, cleared by the user" : ""))
        }
        refreshCaption()
    }
    /// What the last clear threw away, once all of it is transcribed; nil if that
    /// did not come in time.
    func clearedText(waiting seconds: Double) -> String? {
        let deadline = Date().addingTimeInterval(seconds)
        // Its commit is confirmed by the server a moment later (OpenAI).
        usleep(100_000)
        while Date() < deadline {
            lock.lock()
            let done = completedCount >= discardThrough && !discardNextCommit, t = binned
            lock.unlock()
            if t == nil { return nil }
            if done { return t.map { Hesitation.removed(from: $0) } }
            usleep(20_000)
        }
        return nil
    }
    private func bin(_ text: String) {       // with the lock held
        if let b = binned, !text.isEmpty { binned = b.isEmpty ? text : b + " " + text }
    }
    func idleSeconds() -> TimeInterval { -lastActivity.timeIntervalSinceNow }

    /// The text to hand off: the server's completed transcription, or the
    /// streamed delta text if (unexpectedly) no completed event ever arrived, so
    /// a dictation is never silently lost.
    /// Throw away everything said so far and keep listening.
    ///
    /// For the case where the opening words came out wrong: rather than stopping,
    /// pasting the mistake and starting again, drop what has accumulated and carry
    /// on talking. Only the text after this point is pasted.
    ///
    /// The recording is untouched — this clears what has been transcribed, not the
    /// audio stream, so speech continues to arrive without a gap.
    func clearSoFar() {
        lock.lock()
        binned = transcript
        transcript = ""
        deltaText = ""
        lastDeltaAt = nil
        partial = ""; breaks = []; rescue = ""
        if onInworld {
            kept = []
            let cut = bytesSinceCommit > 0
            lock.unlock()
            if cut { commit() }
            lock.lock(); discardThrough = committedCount; lock.unlock()
            log("caption: cleared by the user — keeping the recording running")
            refreshCaption()
            return
        }
        if fellBack && !configured { pending = []; bytesSinceCommit = 0 }
        // Everything already committed is now unwanted, including the utterances
        // whose transcriptions have not come back yet.
        discardThrough = committedCount
        if let id = currentItemId { discardedItems.insert(id) }
        // Cut the audio here, so what was said before CLEAR is its own utterance
        // and can be thrown away. Skipped when nothing has been sent since the last
        // cut: committing an empty buffer is an API error.
        let cut = bytesSinceCommit >= 4800
        if cut { discardNextCommit = true }
        lock.unlock()
        if cut { commit() }
        log("caption: cleared by the user — keeping the recording running"
            + (isPreview ? " (preview)" : ""))
        refreshCaption()
    }

    func finalText() -> String { Hesitation.removed(from: heardText()) }
    private func heardText() -> String {
        lock.lock(); defer { lock.unlock() }
        if onInworld { return inworldText() }
        let t = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.isEmpty { return t }
        if !rescue.isEmpty { log("the backup had no text in time — using what Inworld heard"); return rescue }
        let d = deltaText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !d.isEmpty { log("no completed transcript — falling back to delta text") }
        return d
    }

    /// Both texts as they stand, for comparing what the delta stream already had
    /// against what waiting for the authoritative transcript actually bought.
    func textsNow() -> (completed: String, delta: String) {
        lock.lock(); defer { lock.unlock() }
        return (Hesitation.removed(from: transcript),
                Hesitation.removed(from: deltaText.count < rescue.count ? rescue : deltaText))
    }

    /// True once every committed utterance has come back transcribed.
    func allSegmentsTranscribed() -> Bool {
        lock.lock(); defer { lock.unlock() }
        return completedCount >= committedCount
    }

    func segmentCounts() -> (committed: Int, completed: Int) {
        lock.lock(); defer { lock.unlock() }
        return (committedCount, completedCount)
    }

    /// Set when a commit is rejected for an empty buffer — that commit will
    /// never produce a transcription, so nothing should wait for it.
    func sawRejectedCommit() -> Bool {
        lock.lock(); defer { lock.unlock() }
        return commitRejected
    }

    private func flushPending() {
        lock.lock(); let buffered = pending; pending = []; configured = true; lock.unlock()
        for chunk in buffered {
            sendJSON(["type": "input_audio_buffer.append", "audio": chunk.base64EncodedString()])
        }
        if !buffered.isEmpty { log("flushed \(buffered.count) buffered chunks") }
        lock.lock(); let finish = owed; owed = false; lock.unlock()
        if finish { sendJSON(["type": "input_audio_buffer.commit"]) }
    }

    private func receive() {
        lock.lock(); let from = ws; lock.unlock()
        from.receive { [weak self] result in
            guard let self = self else { return }
            self.lock.lock(); let (current, inworld, over) = (self.ws === from, self.onInworld, self.closed); self.lock.unlock()
            guard current else { return }        // Inworld's, after OpenAI took over
            switch result {
            case .failure(let e):
                if inworld {
                    if !over { self.fallBack("\(e.localizedDescription)") }
                    return
                }
                log("recv error\(self.isPreview ? " (preview)" : ""): \(e)")
                // A dead preview must not leave the caption empty: hand the
                // caption back to the main session, which still streams deltas.
                if self === previewSession { captionFromPreview = false }
            case .success(let msg):
                switch msg {
                case .string(let s): self.handle(s)
                case .data(let d): self.handle(String(decoding: d, as: UTF8.self))
                @unknown default: break
                }
                self.receive()
            }
        }
    }

    private func handle(_ s: String) {
        guard let data = s.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        lock.lock(); let inworld = onInworld; lock.unlock()
        if inworld { handleInworld(obj); return }
        guard let type = obj["type"] as? String else { return }
        switch type {
        case "session.updated":
            flushPending()
        case "input_audio_buffer.committed":
            lock.lock()
            if ownCommit { ownCommit = false } else { committedCount += 1 }
            let n = committedCount
            if discardNextCommit, let id = obj["item_id"] as? String {
                discardedItems.insert(id)
                discardNextCommit = false
            }
            lock.unlock()
            log("utterance committed (#\(n)) — awaiting its transcription")
        case "conversation.item.input_audio_transcription.completed":
            // Authoritative text for this utterance — this is what gets pasted.
            let seg = (obj["transcript"] as? String ?? "")
                      .trimmingCharacters(in: .whitespacesAndNewlines)
            lock.lock()
            completedCount += 1
            let stale = completedCount <= discardThrough
                || discardedItems.contains(obj["item_id"] as? String ?? "")
            if !seg.isEmpty && !stale {
                transcript += transcript.isEmpty ? seg : " " + seg
            }
            if stale { bin(seg) }
            lastActivity = Date()
            let (c, d) = (committedCount, completedCount)
            lock.unlock()
            // Deliberately does NOT refresh the HUD. `transcript` and `deltaText`
            // accumulate independently, so showing the completed text here made
            // the display jump backwards to a shorter, earlier state mid-speech
            // (text appeared to freeze on a word, then leap forward). The HUD
            // follows only the monotonically growing delta stream.
            log("utterance transcribed \(d)/\(c) (\(seg.count) chars)"
                + (stale ? " — discarded, cleared by the user" : ""))
        case "conversation.item.input_audio_transcription.delta":
            // Deltas stream as speech arrives and are purely additive, so they
            // ARE the transcript — we build it here rather than waiting for the
            // completed event. That also lets us mark pauses: a gap in delta
            // arrival means the speaker stopped talking, i.e. a new thought.
            let d = obj["delta"] as? String ?? ""
            if d.isEmpty { return }
            lock.lock()
            let item = obj["item_id"] as? String
            if let item = item, discardedItems.contains(item) { lock.unlock(); return }
            if let item = item { currentItemId = item }
            // Time to the first caption text. This is the number that matters when
            // weighing `delay`: "minimal" commits tokens on very little audio,
            // which is why the opening words can be decoded as the wrong language,
            // and "low" (the only other accepted value) trades some of this
            // latency for more evidence before committing.
            let isFirstText = lastDeltaAt == nil
            var gap = 0.0
            if let last = lastDeltaAt { gap = -last.timeIntervalSinceNow }
            let isBreak = lastDeltaAt != nil && gap >= Self.pauseBreakSeconds
                          && !deltaText.isEmpty
                          // The full stop of the sentence before the pause.
                          && !(d.first { $0 != " " }.map { ".,!?…;:".contains($0) } ?? false)
            if isBreak {
                // Blank line for a new thought; drop the delta's leading space so
                // the new paragraph isn't indented.
                deltaText += "\n" + String(d.drop(while: { $0 == " " }))
            } else {
                deltaText += d
            }
            lastDeltaAt = Date()
            lastActivity = Date()
            let live = deltaText
            lock.unlock()
            // Exactly one session drives the caption: the preview while it is
            // alive, the main session otherwise. Both logging first text keeps the
            // two latencies comparable.
            if isFirstText {
                let ms = Int(-recordingStartedAt.timeIntervalSinceNow * 1000)
                log("caption: first text \(ms)ms after press (delay: \(delay)\(isPreview ? ", preview" : ""))")
            }
            if isBreak { log(String(format: "caption: pause %.2fs → break%@", gap, isPreview ? " (preview)" : "")) }
            _ = live
            refreshCaption()
        case "error":
            // Server VAD usually commits every utterance on its own, so our
            // final explicit commit often finds an empty buffer. That's
            // expected and harmless — don't log it as an error.
            if s.contains("input_audio_buffer_commit_empty") {
                lock.lock(); commitRejected = true; lock.unlock()
                log("final commit had nothing left (VAD already committed) — ok")
            } else {
                log("API error: \(s)")
                // Errors that mean nothing will come back at all are shown, not just
                // logged: otherwise the caption simply stays empty and it looks like
                // the microphone. Both sessions report it; the first one wins.
                if let msg = accountErrorMessage(s) {
                    LiveHUD.shared.showError(msg)
                    try? msg.write(toFile: apiErrorPath, atomically: true, encoding: .utf8)
                }
            }
        default:
            break
        }
    }
}

/// Loudest meter reading this recording — logged on stop, so a meter that never
/// moves can be told from a quiet room.
var meterPeak: CGFloat = 0

/// Loudness of the converted audio mapped to 0…1 for the meter: -50 dBFS (room
/// hush) is empty, -12 dBFS (normal speech close to the mic) is full.
///
/// Measured on the 16-bit PCM that is actually sent, not the device buffer: the
/// device's own format varies (it read as silence on this Mac, every time), while
/// this one is fixed — and it is exactly what the recogniser hears.
func micLevel(_ pcm: Data) -> CGFloat {
    let n = pcm.count / 2
    guard n > 0 else { return 0 }
    var sum: Double = 0
    pcm.withUnsafeBytes { raw in
        for v in raw.bindMemory(to: Int16.self) { let f = Double(v) / 32768; sum += f * f }
    }
    let db = 20 * log10(max(sqrt(sum / Double(n)), 1e-7))
    return CGFloat(min(max((db + 50) / 38, 0), 1))
}

/// Written when the API refuses a recording, so dictate.py can say why nothing
/// was pasted rather than just logging an empty transcript.
let apiErrorPath = "/tmp/rewrite_api_error"

/// A plain-English message for API errors that mean no text will ever arrive:
/// the account is out of credits, or the key is wrong. nil for anything else.
func accountErrorMessage(_ raw: String) -> String? {
    if raw.contains("insufficient_quota") || raw.contains("credit_balance_exhausted") {
        return "OpenAI credits exhausted — add credits at platform.openai.com → Billing"
    }
    if raw.contains("invalid_api_key") {
        return "OpenAI rejected the API key — check it in Echo's settings"
    }
    return nil
}

// ── Vocabulary (edited from the menubar) ─────────────────────────────────────
// Names the model would otherwise swap for a commoner word — "Jev" for Jeff,
// "Lemme" for Lemmy. Listing them in the prompt makes the model reach for them.
// Read per session, so an edit applies to the next hold. The phrase is in
// Russian because the rest of the prompt is — a switch of language inside the
// prompt is itself a cue the model follows.
func vocabularyHint() -> String {
    let words = vocabularyWords()
    return words.isEmpty ? "" : " Названия: " + words.joined(separator: ", ") + "."
}
/// For Inworld, which refuses the whole request over a character it doesn't allow.
func inworldVocabulary() -> [String] {
    let extra = CharacterSet(charactersIn: " .,'():!?;-")
    return Array((["Claude Code", "Echo"] + vocabularyWords()).map { w in
        String(String.UnicodeScalarView(w.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) || extra.contains($0) }))
    }.filter { !$0.isEmpty }.prefix(100))
}
func vocabularyWords() -> [String] {
    let path = NSString(string: "~/Library/Application Support/Echo/vocabulary.json")
               .expandingTildeInPath
    guard let data = FileManager.default.contents(atPath: path),
          let list = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return [] }
    return list.compactMap { $0["word"] as? String }.filter { !$0.isEmpty }
}

// ── Input device pinning ─────────────────────────────────────────────────────
// Opening the mic on a Bluetooth headset forces macOS to switch it from A2DP
// (high-quality output) to HFP/SCO (low-quality two-way), which costs ~1.5-2s
// while the link renegotiates and audibly degrades whatever you're listening to.
// Recording from a wired input instead avoids the switch completely, so the
// headphones are never touched and there's no stall before capture starts.
//
// Opt-in and machine-specific: hardware differs per user, so by default we pin
// nothing and simply use whatever macOS has selected as the input. To pin a
// device, write its name (or any distinctive part of it) into
// ~/Library/Application Support/Echo/input_device. A name that matches nothing
// currently connected also falls back to the system default, so unplugging the
// device never breaks dictation.
//
// Run `record_realtime --list-inputs` to print the available input device names.
let inputDeviceFile = NSString(string: "~/Library/Application Support/Echo/input_device")
                      .expandingTildeInPath

// Where we publish the device the engine is REALLY on, for the menubar to read.
// Only written when a pin was attempted — that's the only case where "what we
// asked for" and "what we got" can disagree. With no pin the menubar resolves
// the system default itself, so the daemon needn't touch the engine at all.
// Lives in /tmp deliberately: it describes this process's live state and should
// not outlive it.
let actualInputFile = "/tmp/echo_input_actual.txt"

/// nil = use whatever macOS has selected.
func preferredInputName() -> String? {
    guard let s = try? String(contentsOfFile: inputDeviceFile, encoding: .utf8) else { return nil }
    let name = s.trimmingCharacters(in: .whitespacesAndNewlines)
    return name.isEmpty ? nil : name
}

/// Does this device actually have input channels? (Output-only devices share
/// the same name as their input counterpart on some hardware.)
func hasInputChannels(_ id: AudioDeviceID) -> Bool {
    var addr = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyStreamConfiguration,
        mScope: kAudioDevicePropertyScopeInput,
        mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr, size > 0 else { return false }
    let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: 16)
    defer { raw.deallocate() }
    guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, raw) == noErr else { return false }
    let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
    return list.reduce(0) { $0 + Int($1.mNumberChannels) } > 0
}

/// The system default input device.
func defaultInputDeviceID() -> AudioDeviceID? {
    var addr = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultInputDevice,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)
    var id = AudioDeviceID(0)
    var sz = UInt32(MemoryLayout<AudioDeviceID>.size)
    guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject),
                                     &addr, 0, nil, &sz, &id) == noErr else { return nil }
    return id
}

/// Human-readable name of one device.
func deviceName(_ id: AudioDeviceID) -> String? {
    var addr = AudioObjectPropertyAddress(
        mSelector: kAudioObjectPropertyName,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)
    var cfName: CFString = "" as CFString
    var sz = UInt32(MemoryLayout<CFString?>.size)
    guard AudioObjectGetPropertyData(id, &addr, 0, nil, &sz, &cfName) == noErr else { return nil }
    return cfName as String
}

func inputDevice(matching target: String) -> AudioDeviceID? {
    var addr = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDevices,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject),
                                         &addr, 0, nil, &size) == noErr else { return nil }
    var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
    guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject),
                                     &addr, 0, nil, &size, &ids) == noErr else { return nil }
    for id in ids where hasInputChannels(id) {
        var nameAddr = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var cfName: CFString = "" as CFString
        var sz = UInt32(MemoryLayout<CFString?>.size)
        if AudioObjectGetPropertyData(id, &nameAddr, 0, nil, &sz, &cfName) == noErr {
            if (cfName as String).localizedCaseInsensitiveContains(target) { return id }
        }
    }
    return nil
}

/// Every device that can capture audio, by id and name. The engine's own
/// internal aggregate is left out — it is not a microphone anyone can pick.
func inputDeviceList() -> [(id: AudioDeviceID, name: String)] {
    var addr = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDevices,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject),
                                         &addr, 0, nil, &size) == noErr else { return [] }
    var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
    guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject),
                                     &addr, 0, nil, &size, &ids) == noErr else { return [] }
    return ids.compactMap { id in
        guard hasInputChannels(id), let n = deviceName(id),
              !n.hasPrefix("CADefaultDeviceAggregate") else { return nil }
        return (id, n)
    }
}

/// Point macOS at a different input — the same setting as System Settings →
/// Sound → Input, and what the menubar picker does.
func setDefaultInputDevice(_ id: AudioDeviceID) -> Bool {
    var addr = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDefaultInputDevice,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)
    var dev = id
    return AudioObjectSetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil,
                                      UInt32(MemoryLayout<AudioDeviceID>.size), &dev) == noErr
}

let switchLock = NSLock()
var switchingInput = false

// `kill -USR1 <pid>` / `kill -USR2 <pid>` switch to the next / previous mic, the
// same as scrolling over the caption — so the switch can be exercised without a
// mouse, from a script or a test.
let switchSignals: [DispatchSourceSignal] = [(SIGUSR1, 1), (SIGUSR2, -1)].map { sig, step in
    signal(sig, SIG_IGN)
    let src = DispatchSource.makeSignalSource(signal: sig, queue: .global())
    src.setEventHandler { switchInput(step: step) }
    src.resume()
    return src
}

/// Move the recording in progress to the next (step +1) or previous (-1) mic.
///
/// Scrolled from the caption. The recognisers never see a seam: the WebSocket
/// sessions stay open and the same audio handler is moved onto a fresh engine
/// built on the new device, so the stream just continues from another mic.
/// The choice is also remembered as the preferred input, so the menubar's guard
/// keeps it instead of pulling the old one back a second later. If the new mic
/// will not start, everything goes back to the old one and the recording goes
/// on — a failed switch must never cost the dictation.
/// Reopen the CURRENT default input on a fresh engine, mid-hold.
///
/// For a microphone that opened but delivers digital silence — every sample
/// exactly zero. Seen in 3 of 12 holds on 2026-12-17 (Studio Display mic, with
/// AirPods and an iPhone also offering inputs): the engine runs, buffers
/// arrive on time, and they are all zeros, so the whole dictation was silently
/// empty. A real microphone never produces exact zeros, even in a quiet room.
func reopenInput(reason: String) {
    switchLock.lock()
    if switchingInput { switchLock.unlock(); return }
    switchingInput = true
    switchLock.unlock()
    defer { switchLock.lock(); switchingInput = false; switchLock.unlock() }

    stateLock.lock(); let live = isRecording; stateLock.unlock()
    guard live, let tap = micTapBlock else { return }
    let name = defaultInputDeviceID().flatMap { deviceName($0) } ?? "?"
    log("reopening the input (\(reason)) — default is \(name)")
    let began = Date()
    mic?.stop()
    _ = tap
    if let m = openMic(why: "reopen") {
        mic = m
        log("input reopened after \(Int(-began.timeIntervalSinceNow * 1000))ms")
        return
    }
    mic = nil
    log("could not reopen the input")
    LiveHUD.shared.showError("Microphone isn't sending sound. Release Globe and try again.")
}

func switchInput(step: Int) {
    switchLock.lock()
    if switchingInput { switchLock.unlock(); log("input switch: ignored, one already in progress"); return }
    switchingInput = true
    switchLock.unlock()
    defer { switchLock.lock(); switchingInput = false; switchLock.unlock() }

    stateLock.lock(); let live = isRecording; stateLock.unlock()
    guard live, let tap = micTapBlock else { log("input switch: no recording in progress"); return }
    let devices = inputDeviceList()
    guard devices.count > 1 else { log("input switch: only one microphone available"); return }
    guard let cur = defaultInputDeviceID(),
          let i = devices.firstIndex(where: { $0.id == cur }) else {
        log("input switch: the current input is not in the device list"); return
    }
    let next = devices[(i + step + devices.count) % devices.count]
    log("input switch: \(devices[i].name) → \(next.name)  (order: \(devices.map(\.name).joined(separator: ", ")))")

    func startFresh() -> Bool {
        _ = tap
        do { mic = try MicCapture(tap: micRouter); return true } catch {
            log("input switch: \(next.name) would not start — \(error)")
            mic = nil
            return false
        }
    }

    let began = Date()
    mic?.stop()
    guard setDefaultInputDevice(next.id) else {
        log("input switch: macOS refused \(next.name)")
        _ = startFresh()
        return
    }
    usleep(150_000)               // let the default change land before opening it
    log("input switch: default set after \(Int(-began.timeIntervalSinceNow * 1000))ms, opening")
    // A device switch to a different sample rate (EarPods 44.1kHz → Studio
    // Display 48kHz) can still present the old format to an engine created right
    // after the change, and the engine refuses to start (-10868). Give the new
    // device a moment and try again before giving up.
    var opened = startFresh()
    for wait in [300_000, 600_000] where !opened {
        usleep(useconds_t(wait))
        opened = startFresh()
        if opened { log("input switch: opened on retry after \(wait / 1000)ms") }
    }
    if opened {
        try? next.name.write(toFile: actualInputFile, atomically: true, encoding: .utf8)
        try? next.name.write(toFile: NSString(string: "~/Library/Application Support/Echo/preferred_input")
                                       .expandingTildeInPath, atomically: true, encoding: .utf8)
        log("input switch: now on \(next.name) (\(Int(-began.timeIntervalSinceNow * 1000))ms)")
    } else {
        _ = setDefaultInputDevice(cur)
        usleep(150_000)
        log(startFresh() ? "input switch failed — back on \(deviceName(cur) ?? "the previous mic")"
                         : "input switch failed and the previous mic would not reopen")
    }
}

/// Names of every device that can capture audio.
func availableInputNames() -> [String] {
    var addr = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDevices,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject),
                                         &addr, 0, nil, &size) == noErr else { return [] }
    var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
    guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject),
                                     &addr, 0, nil, &size, &ids) == noErr else { return [] }
    var names: [String] = []
    for id in ids where hasInputChannels(id) {
        var nameAddr = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var cfName: CFString = "" as CFString
        var sz = UInt32(MemoryLayout<CFString?>.size)
        if AudioObjectGetPropertyData(id, &nameAddr, 0, nil, &sz, &cfName) == noErr {
            names.append(cfName as String)
        }
    }
    return names
}

// Signalled once the pin attempt has finished (successfully or not). Recording
// waits on this: changing the input device while the engine is being configured
// invalidates its format, which showed up as a -10868 FormatNotSupported and a
// tap that delivered 0 bytes — the HUD appeared but nothing was ever heard.
// A hang while opening the audio graph needs its own guard.
//
// `engine.inputNode` can block indefinitely when CoreAudio is wedged. It happens
// on the poll thread, so the whole flag loop stops: no recording, no error, no
// further holds, and the zero-capture watchdog below never fires because it counts
// COMPLETED recordings and a hang never completes one. Dictation just stops, which
// is exactly the silent failure this recorder is supposed to have stopped having.
//
// So bound it. If a hold hasn't got the engine running shortly after the key went
// down, say so and exit: launchd supplies a clean process, which cures a wedge
// confined to this one. A wedge in CoreAudio itself will hang the next process
// too — the repeated log lines are then the diagnosis, and the cure is restarting
// coreaudiod, which no amount of restarting this daemon can substitute for.
let engineWatchLock = NSLock()
var engineStartSeq = 0
var engineStartDone = 0

func beginEngineWatch() -> Int {
    engineWatchLock.lock(); defer { engineWatchLock.unlock() }
    engineStartSeq += 1
    return engineStartSeq
}

func finishEngineWatch(_ seq: Int) {
    engineWatchLock.lock(); defer { engineWatchLock.unlock() }
    engineStartDone = max(engineStartDone, seq)
}

func engineWatchPending(_ seq: Int) -> Bool {
    engineWatchLock.lock(); defer { engineWatchLock.unlock() }
    return engineStartDone < seq
}

// Self-healing. Every way this recorder has broken looks the same from outside:
// the process is alive and responsive, the flags still work, and every recording
// captures zero bytes — a wedged CoreAudio graph, a device that vanished, an
// engine that refused to start. None of it recovers in-process; all of it is
// cured by a fresh process, which launchd will hand us for free on exit.
//
// So count consecutive silent recordings and exit once it is clearly not a
// one-off, rather than staying up and quietly dropping every dictation until
// someone notices and restarts by hand.
var deadCaptures = 0
let deadCaptureLimit = 2
var recordingStartedAt = Date()

// Longest we will wait after release for the server to finish transcribing
// before handing off whatever the delta stream holds. Only a backstop: across 24
// dictations the server finished in a median of 777ms and never over 998ms, and
// the wait has never actually timed out. Set with margin above that, because
// hitting it is exactly the case that loses the end of a dictation.
let handoffCapSeconds = 1.5

// How long Globe must be held before the caption appears. Above a tap (AI
// Rewrite, typically well under 200ms) and far below a dictation, so the caption
// shows for one and never for the other.
let hudMinHoldSeconds = 0.4

let pinSettled = DispatchSemaphore(value: 0)
var pinSignalled = false
let pinLock = NSLock()

func signalPinSettled() {
    pinLock.lock(); defer { pinLock.unlock() }
    if !pinSignalled { pinSignalled = true; pinSettled.signal() }
}

/// Input-device selection is NOT done here any more.
///
/// This used to set kAudioOutputUnitProperty_CurrentDevice on the engine's input
/// unit. Doing so leaves the graph unable to start at all: engine.start() then
/// fails with -10868 FormatNotSupported for every device tried, captures nothing,
/// and does not recover in-process — pointing the unit back at the system default
/// and resetting the engine fails identically. The practical effect was that
/// choosing a microphone silently ended dictation, with no caption and no audio,
/// until the recorder was restarted without a pin.
///
/// The menubar's Microphone picker moves the macOS default input instead, which
/// is the configuration this recorder already runs correctly on. So there is
/// nothing to override here; we only warn about a leftover config file, because
/// applying it is what used to break capture.
func pinInputDevice() {
    defer { signalPinSettled() }
    guard let want = preferredInputName() else {
        log("using the system default input")
        return
    }
    log("ignoring stale pin '\(want)' — pinning broke capture and is no longer applied")
    log("delete \(inputDeviceFile) to silence this")
}

// ── Live PCM capture (AVAudioEngine → 24kHz Int16) ───────────────────────────
// A var since the caption's scroll-to-switch: a live microphone change builds a
// fresh engine on the new device rather than restarting this one (see
// switchInput). Restarting the same engine on a new device failed with -10868
// every time — the engine stays bound to the device it was created on.
var mic: MicCapture?

/// The default input, opened directly through an AUHAL unit.
///
/// Was an AVAudioEngine until 2026-12-21. Measured on the Studio Display mic,
/// from start to first audio: the engine took 0.86-0.94s cold and 0.24-0.27s
/// when the mic was already running for another app; the device itself, opened
/// directly, 0.46-0.49s cold and 0.05-0.07s warm. The difference is the engine
/// building a "CADefaultDeviceAggregate" device on every start. Everything said
/// in that gap was lost, so it is gone now. The cold ~0.44s that remains is the
/// microphone's own power-up.
///
/// Delivers ~100ms AVAudioPCMBuffers (mono Float32 at the device rate) to the
/// same tap block the engine used, on a serial queue rather than the realtime
/// I/O thread, so the converter, sessions and meter downstream are unchanged.
final class MicCapture {
    enum Failure: Error { case noComponent, status(String, OSStatus), noFormat }

    private var unit: AudioUnit?
    let device: AudioDeviceID
    let format: AVAudioFormat
    private let deviceChannels: UInt32
    private let tap: AVAudioNodeTapBlock
    private let queue = DispatchQueue(label: "echo.mic", qos: .userInteractive)
    // Render target, allocated once: AudioUnitRender writes the device's
    // channels here, deinterleaved.
    private let renderBuffer: AVAudioPCMBuffer
    private var pending: [Float] = []
    private let chunkFrames: Int

    init(tap: @escaping AVAudioNodeTapBlock, on chosen: AudioDeviceID? = nil) throws {
        guard let dev = chosen ?? defaultInputDeviceID() else { throw Failure.noFormat }
        device = dev
        self.tap = tap
        var desc = AudioComponentDescription(componentType: kAudioUnitType_Output,
                                             componentSubType: kAudioUnitSubType_HALOutput,
                                             componentManufacturer: kAudioUnitManufacturer_Apple,
                                             componentFlags: 0, componentFlagsMask: 0)
        guard let comp = AudioComponentFindNext(nil, &desc) else { throw Failure.noComponent }
        var u: AudioUnit?
        var st = AudioComponentInstanceNew(comp, &u)
        guard st == noErr, let au = u else { throw Failure.status("new", st) }
        unit = au
        var one: UInt32 = 1, zero: UInt32 = 0
        AudioUnitSetProperty(au, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1, &one, 4)
        AudioUnitSetProperty(au, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0, &zero, 4)
        var d = dev
        st = AudioUnitSetProperty(au, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                  &d, UInt32(MemoryLayout<AudioDeviceID>.size))
        guard st == noErr else { AudioComponentInstanceDispose(au); throw Failure.status("device", st) }

        // The device's own format on the input side; the client side asks for the
        // same rate and channel count as Float32 deinterleaved (AUHAL does not
        // resample input).
        var devFmt = AudioStreamBasicDescription()
        var sz = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        st = AudioUnitGetProperty(au, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 1, &devFmt, &sz)
        guard st == noErr, devFmt.mSampleRate > 0, devFmt.mChannelsPerFrame > 0 else {
            AudioComponentInstanceDispose(au); throw Failure.noFormat
        }
        deviceChannels = devFmt.mChannelsPerFrame
        guard let client = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: devFmt.mSampleRate,
                                         channels: deviceChannels, interleaved: false),
              let mono = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: devFmt.mSampleRate,
                                       channels: 1, interleaved: false),
              let rb = AVAudioPCMBuffer(pcmFormat: client, frameCapacity: 8192) else {
            AudioComponentInstanceDispose(au); throw Failure.noFormat
        }
        var cfmt = client.streamDescription.pointee
        st = AudioUnitSetProperty(au, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1,
                                  &cfmt, UInt32(MemoryLayout<AudioStreamBasicDescription>.size))
        guard st == noErr else { AudioComponentInstanceDispose(au); throw Failure.status("format", st) }
        format = mono
        renderBuffer = rb
        chunkFrames = Int(devFmt.mSampleRate / 10)
        pending.reserveCapacity(chunkFrames * 2)

        var cb = AURenderCallbackStruct(inputProc: { ref, flags, ts, bus, frames, _ in
            Unmanaged<MicCapture>.fromOpaque(ref).takeUnretainedValue().render(flags, ts, bus, frames)
        }, inputProcRefCon: Unmanaged.passUnretained(self).toOpaque())
        AudioUnitSetProperty(au, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0,
                             &cb, UInt32(MemoryLayout<AURenderCallbackStruct>.size))
        st = AudioUnitInitialize(au)
        guard st == noErr else { AudioComponentInstanceDispose(au); throw Failure.status("init", st) }
        st = AudioOutputUnitStart(au)
        guard st == noErr else {
            AudioUnitUninitialize(au); AudioComponentInstanceDispose(au); unit = nil
            throw Failure.status("start", st)
        }
    }

    private func render(_ flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
                        _ ts: UnsafePointer<AudioTimeStamp>, _ bus: UInt32, _ frames: UInt32) -> OSStatus {
        guard let au = unit, frames <= renderBuffer.frameCapacity else { return noErr }
        renderBuffer.frameLength = frames
        let abl = renderBuffer.mutableAudioBufferList
        let ablp = UnsafeMutableAudioBufferListPointer(abl)
        for i in 0..<ablp.count { ablp[i].mDataByteSize = frames * 4 }
        let st = AudioUnitRender(au, flags, ts, bus, frames, abl)
        guard st == noErr, let ch = renderBuffer.floatChannelData else { return st }
        // The first channel is the microphone; any others are discarded, as the
        // engine's mono conversion effectively did.
        pending.append(contentsOf: UnsafeBufferPointer(start: ch[0], count: Int(frames)))
        if pending.count >= chunkFrames {
            let chunk = pending
            pending.removeAll(keepingCapacity: true)
            let fmt = format, tap = self.tap
            queue.async {
                guard let out = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(chunk.count)) else { return }
                out.frameLength = AVAudioFrameCount(chunk.count)
                chunk.withUnsafeBufferPointer { src in
                    out.floatChannelData![0].update(from: src.baseAddress!, count: chunk.count)
                }
                tap(out, AVAudioTime(hostTime: mach_absolute_time()))
            }
        }
        return noErr
    }

    func stop() {
        guard let au = unit else { return }
        unit = nil
        AudioOutputUnitStop(au)
        AudioUnitUninitialize(au)
        AudioComponentInstanceDispose(au)
        // The unit is stopped, so `pending` is ours now: hand over the last
        // partial chunk too — it holds the final word of the dictation.
        let rest = pending
        pending.removeAll()
        let fmt = format, tap = self.tap
        if !rest.isEmpty {
            queue.async {
                guard let out = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: AVAudioFrameCount(rest.count)) else { return }
                out.frameLength = AVAudioFrameCount(rest.count)
                rest.withUnsafeBufferPointer { src in
                    out.floatChannelData![0].update(from: src.baseAddress!, count: rest.count)
                }
                tap(out, AVAudioTime(hostTime: mach_absolute_time()))
            }
        }
        queue.sync {}            // let the last chunks through before returning
    }

    deinit { stop() }
}

/// Open the default input for `tap`, retrying on a new unit (0, 300, 600ms) —
/// the failures seen in practice were transient, around device changes.
func openMic(why: String) -> MicCapture? {
    let tap = micRouter
    for (i, wait) in [0, 300_000, 600_000].enumerated() {
        usleep(useconds_t(wait))
        do {
            let m = try MicCapture(tap: tap)
            if i > 0 { log("\(why): mic opened on attempt \(i + 1)") }
            return m
        } catch {
            log("\(why): mic attempt \(i + 1) failed — \(error)")
        }
    }
    return nil
}

// ── The headphones' own microphone ───────────────────────────────────────────
/// The input belonging to the Bluetooth headphones the sound goes to. The two
/// are separate devices whose ids differ only in the ending (":input"/":output").
func headphoneMicrophone() -> AudioDeviceID? {
    func ids(_ sel: AudioObjectPropertySelector) -> [AudioDeviceID] {
        var a = AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        let sys = AudioObjectID(kAudioObjectSystemObject)
        var n = UInt32(0)
        guard AudioObjectGetPropertyDataSize(sys, &a, 0, nil, &n) == noErr, n > 0 else { return [] }
        var v = [AudioDeviceID](repeating: 0, count: Int(n) / MemoryLayout<AudioDeviceID>.size)
        return AudioObjectGetPropertyData(sys, &a, 0, nil, &n, &v) == noErr ? v : []
    }
    func stem(_ id: AudioDeviceID) -> String? {
        var a = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDeviceUID, mScope: kAudioObjectPropertyScopeGlobal,
                                           mElement: kAudioObjectPropertyElementMain)
        var v: CFString = "" as CFString, n = UInt32(MemoryLayout<CFString?>.size)
        guard AudioObjectGetPropertyData(id, &a, 0, nil, &n, &v) == noErr, let c = (v as String).lastIndex(of: ":") else { return nil }
        return String((v as String)[..<c])
    }
    func hasInput(_ id: AudioDeviceID) -> Bool {
        var a = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreams, mScope: kAudioObjectPropertyScopeInput,
                                           mElement: kAudioObjectPropertyElementMain)
        var n = UInt32(0)
        return AudioObjectGetPropertyDataSize(id, &a, 0, nil, &n) == noErr && n > 0
    }
    guard let out = ids(kAudioHardwarePropertyDefaultOutputDevice).first, isBluetooth(out), let want = stem(out) else { return nil }
    return ids(kAudioHardwarePropertyDevices).first { hasInput($0) && stem($0) == want }
}

/// Moves a conversation that a headphone press started to their microphone. The
/// Mac's own setting is left alone, so everything else keeps its microphone.
///
/// Bluetooth takes a second or so to switch to a call, so the other microphone
/// goes on until this one delivers; if it never does, that one stays.
func moveToHeadphoneMicrophone(_ dev: AudioDeviceID) -> Bool {
    for _ in 0..<150 {                       // the maintenance thread may be opening the other one
        switchLock.lock()
        if !switchingInput { switchingInput = true; switchLock.unlock(); break }
        switchLock.unlock()
        usleep(20_000)
    }
    defer { switchLock.lock(); switchingInput = false; switchLock.unlock() }
    guard Conversation.shared.isActive else { return false }
    let began = Date()
    let first = DispatchSemaphore(value: 0)
    var delivering = false
    let m: MicCapture
    do {
        m = try MicCapture(tap: { b, w in
            if !delivering {
                // Silence at first: the link isn't up yet.
                guard let d = b.floatChannelData, (0..<Int(b.frameLength)).contains(where: { d[0][$0] != 0 }) else { return }
                delivering = true
                first.signal()
            }
            micRouter(b, w)
        }, on: dev)
    } catch {
        log("headphone microphone: would not open — \(error)")
        return false
    }
    guard first.wait(timeout: .now() + 4) == .success, Conversation.shared.isActive else {
        m.stop()
        log("headphone microphone: no sound from it — staying with the other one")
        return false
    }
    Conversation.shared.setOwnMicrophone(dev)            // before the maintenance thread looks again
    if !Conversation.shared.isActive { Conversation.shared.setOwnMicrophone(nil) }
    let old = mic
    mic = m
    old?.stop()
    log("headphone microphone: \(deviceName(dev) ?? "?"), \(Int(m.format.sampleRate))Hz, \(Int(-began.timeIntervalSinceNow * 1000))ms to start")
    return true
}

// ── Always-on microphone ─────────────────────────────────────────────────────
// The Studio Display mic needs ~0.44s to power up from cold, and everything
// said in that time was lost. With this on (the default; menubar toggle), the
// mic stays open between dictations: a press starts recording at once, and the
// last ~0.4s before it is kept too. Audio outside a hold goes nowhere but a
// small rolling buffer. Never for a Bluetooth input: holding an AirPods mic
// open keeps them in low-quality call mode, so those open on press as before.
let alwaysOnFile = NSString(string: "~/Library/Application Support/Echo/mic_always_on").expandingTildeInPath

/// The file holds "0" (off), a number of minutes ("10", "30") or "all" (no
/// standby). Missing, or the older "1", means 10 minutes.
func alwaysOnSetting() -> String {
    let raw = (try? String(contentsOfFile: alwaysOnFile, encoding: .utf8))?
        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    return (raw.isEmpty || raw == "1") ? "10" : raw
}

func alwaysOnWanted() -> Bool { alwaysOnSetting() != "0" }

func isBluetooth(_ dev: AudioDeviceID) -> Bool {
    var t = UInt32(0); var sz = UInt32(4)
    var a = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyTransportType,
                                       mScope: kAudioObjectPropertyScopeGlobal,
                                       mElement: kAudioObjectPropertyElementMain)
    guard AudioObjectGetPropertyData(dev, &a, 0, nil, &sz, &t) == noErr else { return false }
    return t == kAudioDeviceTransportTypeBluetooth || t == kAudioDeviceTransportTypeBluetoothLE
}

/// Every mic chunk lands here. During a hold it goes to the hold's tap block;
/// otherwise into the pre-roll, the last few chunks before a press. The first
/// chunk after a hold attaches carries the pre-roll in ahead of it, on the
/// mic's own queue, so the order is never mixed.
let routerLock = NSLock()
var holdTap: AVAudioNodeTapBlock?
var preRoll: [AVAudioPCMBuffer] = []
let preRollChunks = 4                       // ~0.4s at 100ms a chunk
var lastChunkAt = Date.distantPast

let micRouter: AVAudioNodeTapBlock = { buf, when in
    routerLock.lock()
    lastChunkAt = Date()
    guard let t = holdTap else {
        preRoll.append(buf)
        if preRoll.count > preRollChunks { preRoll.removeFirst() }
        routerLock.unlock()
        return
    }
    let pre = preRoll
    preRoll.removeAll()
    routerLock.unlock()
    for b in pre { t(b, when) }
    t(buf, when)
}

/// Route the mic to a hold. Returns whether the always-on mic is live now.
func attachHold(_ t: @escaping AVAudioNodeTapBlock) -> Bool {
    routerLock.lock(); defer { routerLock.unlock() }
    let live = -lastChunkAt.timeIntervalSinceNow < 0.5
    if !live { preRoll.removeAll() }        // not recent: not "just before the press"
    holdTap = t
    return live
}

func detachHold() {
    routerLock.lock(); holdTap = nil; preRoll.removeAll(); routerLock.unlock()
}

/// Whether the mic should stay open after this hold.
func keepMicOpen() -> Bool {
    guard alwaysOnWanted(), withinReadyWindow(), let m = mic else { return false }
    return !isBluetooth(m.device)
}

var alwaysOnRetryAfter = Date.distantPast

/// The mic stays ready only this long after the last Globe press (menubar:
/// 10 min, 30 min or always); then it goes to standby (closed, no orange dot)
/// until the next press, which opens it the slow way once and starts a new
/// window. Nothing opens it at launch.
var lastGlobePress = Date.distantPast

func withinReadyWindow() -> Bool {
    let v = alwaysOnSetting()
    if v == "all" { return lastGlobePress != .distantPast }
    let minutes = Double(v) ?? 10
    return -lastGlobePress.timeIntervalSinceNow < minutes * 60
}

/// Once a second, between holds: open, close or reopen the always-on mic to
/// match the setting and the current default input. On its own thread — the
/// CoreAudio calls here have hung before, and must never stall the Globe key.
var micStaysUntil = Date.distantPast
func maintainMic() {
    if Date() < micStaysUntil && !Conversation.shared.isActive { return }
    stateLock.lock(); let rec = isRecording; stateLock.unlock()
    if rec || micPermissionPending() { return }
    switchLock.lock()
    if switchingInput { switchLock.unlock(); return }
    switchingInput = true
    switchLock.unlock()
    defer { switchLock.lock(); switchingInput = false; switchLock.unlock() }

    let def = Conversation.shared.ownMicrophone ?? defaultInputDeviceID()
    var reason: String?
    if Conversation.shared.isActive && def != nil { reason = nil }     // in use, whatever the setting
    else if !alwaysOnWanted() { reason = "turned off" }
    else if !withinReadyWindow() { reason = "standby — no Globe press for \(alwaysOnSetting()) min" }
    else if def == nil { reason = "no input device" }
    else if isBluetooth(def!) { reason = "the input is Bluetooth (\(deviceName(def!) ?? "?"))" }
    if let r = reason {
        if let m = mic { m.stop(); mic = nil; detachHold(); log("always-on mic closed: \(r)") }
        return
    }
    if let m = mic {
        routerLock.lock(); let quiet = -lastChunkAt.timeIntervalSinceNow; routerLock.unlock()
        if m.device == def! && quiet < 2 { return }
        log(m.device != def! ? "always-on mic: the default input changed — reopening"
                             : "always-on mic: no audio for \(Int(quiet))s — reopening")
        m.stop(); mic = nil
    }
    guard Date() >= alwaysOnRetryAfter else { return }
    // The headphones went away or stopped delivering: back to the usual one.
    if Conversation.shared.ownMicrophone != nil {
        Conversation.shared.setOwnMicrophone(nil)
        log("headphone microphone: lost — back to the usual one")
    }
    if let m = openMic(why: "always-on") {
        mic = m
        log("always-on mic open: \(deviceName(m.device) ?? "?")")
    } else {
        alwaysOnRetryAfter = Date().addingTimeInterval(30)
        log("always-on mic would not open — retrying in 30s")
    }
}

/// The current recording's audio handler, kept so a fresh engine can be given
/// the very same one: same converter, same sessions, nothing for them to notice.
var micTapBlock: AVAudioNodeTapBlock?
var converter: AVAudioConverter?
var session: RealtimeSession?
/// The fast session behind the live caption. See RealtimeSession.isPreview.
var previewSession: RealtimeSession?
/// Whether the caption follows the preview (normally) or the main session (if
/// the preview could not be opened or dropped).
var captionFromPreview = false

/// The caption: the accurate session's words so far, then the fast preview's
/// words beyond them.
///
/// The preview runs ahead of the main session by about a second, and gets more
/// words wrong. So new words appear the moment the preview hears them, and are
/// then overwritten by the main session's version as it catches up — the caption
/// corrects itself in place, and by release it is the accurate text. Aligned by
/// word count: the two streams transcribe the same audio, so the main session's
/// Nth word is close enough to the preview's for this purpose, and a miss only
/// shows for the moment until the main session overtakes it.
func refreshCaption() { LiveHUD.shared.update(captionText()) }

/// Everything this dictation holds: what it continues, then what is being said.
func captionText() -> String { joined(carriedText(currentCarried()), saidText()) }
/// What is being said, without what was carried over.
func saidText() -> String {
    let main = session?.textsNow().delta ?? ""
    return captionFromPreview ? ahead(main, previewSession?.textsNow().delta ?? "") : main
}
/// The accurate words so far, then the fast ones beyond them.
func ahead(_ main: String, _ fast: String) -> String {
    if main.isEmpty { return fast }
    let covered = main.split(whereSeparator: { $0.isWhitespace }).count
    let tail = fast.split(whereSeparator: { $0.isWhitespace }).dropFirst(covered)
    return tail.isEmpty ? main : main + " " + tail.joined(separator: " ")
}

// ── Saying words again ───────────────────────────────────────────────────────

/// What was said while crossed-out words were held with the mouse. It has its own
/// sessions, so nothing of it reaches the end of the dictation.
final class Patch {
    let cuts = WordCuts()                    // its own words can be crossed out too
    private let main: RealtimeSession, fast: RealtimeSession?   // Inworld needs no fast one
    private let lock = NSLock()
    private var final: String?
    private var letGo = false

    init(key: String) {
        main = RealtimeSession(key: key)
        fast = main.onInworld ? nil : RealtimeSession(key: key, preview: true)
        main.start(); fast?.start()
    }
    func hear(_ pcm: Data) { main.sendAudio(pcm); fast?.sendAudio(pcm) }
    var live: Bool { lock.lock(); defer { lock.unlock() }; return final == nil }
    /// The mouse is up: from here it stands in for the words it replaces.
    var released: Bool { lock.lock(); defer { lock.unlock() }; return letGo }
    var text: String {
        lock.lock(); let f = final; lock.unlock()
        return f ?? ahead(main.textsNow().delta, fast?.textsNow().delta ?? "")
    }
    func finish() {
        lock.lock(); letGo = true; lock.unlock()
        refreshCaption()
        main.commit(); fast?.commit()
        DispatchQueue.global(qos: .userInitiated).async {
            let began = Date()
            while -began.timeIntervalSinceNow < (self.main.fellBack ? 5 : 2) {
                let c = self.main.segmentCounts()
                if self.main.sawRejectedCommit() || (c.committed > 0 && c.completed >= c.committed) { break }
                usleep(20_000)
            }
            let exact = self.main.finalText().trimmingCharacters(in: .whitespacesAndNewlines)
            let heard = exact.isEmpty ? self.text : exact
            self.lock.lock(); self.final = heard; self.lock.unlock()
            self.main.close(); self.fast?.close()
            log("caption: replacement — \(heard.count) chars")
            refreshCaption()
        }
    }
}

/// Decides, while the mouse holds crossed-out words, whether what the microphone
/// hears replaces them. A click, a silent drag, or a sentence that simply went on
/// during the click all leave the dictation as it was.
final class Replacer {
    private enum Phase { case idle, tail, holding, talking, last }
    private let lock = NSLock()
    private var phase = Phase.idle
    private var room = SpeechDetector()      // only for the level of the room
    private var loud = false
    private var quiet = 0, spoken = 0
    private var since = Date()
    private var kept: [Data] = []            // heard during the press, not yet placed
    private var patch: Patch?
    private var key = ""

    func reset(key: String) {
        lock.lock(); self.key = key; phase = .idle; kept = []; patch = nil; room = SpeechDetector(); loud = false; lock.unlock()
    }
    func press() {
        lock.lock(); defer { lock.unlock() }
        guard phase == .idle else { return }
        since = Date(); kept = []; spoken = 0; quiet = 0
        // Still finishing a word? That one belongs to the dictation.
        phase = loud ? .tail : .holding
    }
    /// Returns whether the audio was taken, or false if it is the dictation's.
    func take(_ pcm: Data) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let db = SpeechDetector.loudness(pcm)
        _ = room.feed(db)
        loud = db > (room.floor ?? -60) + 8
        switch phase {
        case .idle: return false
        case .tail:
            quiet = loud ? 0 : quiet + 1
            if quiet >= 2 { phase = .holding }
            return false
        case .holding:
            kept.append(pcm)
            spoken = loud ? spoken + 1 : max(0, spoken - 1)
            if spoken >= 2, -since.timeIntervalSinceNow >= 0.4 {
                let p = Patch(key: key)
                kept.suffix(12).forEach(p.hear)
                kept = []
                patch = p
                phase = .talking
                LiveHUD.shared.insert(p)
                log("caption: saying the selected words again")
            }
            return true
        case .talking:
            patch?.hear(pcm)
            return true
        case .last:                          // the chunk the mouse came up in
            patch?.hear(pcm)
            close()
            return true
        }
    }
    func release() {
        lock.lock(); defer { lock.unlock() }
        switch phase {
        case .talking: phase = .last
        case .holding, .tail: giveBack(); phase = .idle
        case .idle, .last: break
        }
    }
    /// The hold is over, whatever the mouse is doing.
    func end() {
        lock.lock(); defer { lock.unlock() }
        if phase == .talking || phase == .last { close() } else { giveBack(); phase = .idle }
    }
    private func giveBack() {
        for c in kept { session?.sendAudio(c); previewSession?.sendAudio(c) }
        kept = []
    }
    private func close() { patch?.finish(); patch = nil; phase = .idle }
}
let replacer = Replacer()

/// The caption's ×: abandon this dictation entirely.
///
/// Recording stops now, both sessions close, the caption goes away, and an
/// empty transcript is handed to dictate.py — which pastes nothing. Releasing
/// Globe afterwards finds no recording in progress and does nothing more.
func cancelDictation() {
    stateLock.lock()
    guard isRecording else { stateLock.unlock(); return }
    isRecording = false
    stateLock.unlock()

    if keepMicOpen() { detachHold() } else { mic?.stop(); mic = nil; detachHold() }
    replacer.end()
    session?.close(); session = nil
    closePreview()
    dropCarried()
    meterPeak = 0
    LiveHUD.shared.hide()
    try? FileManager.default.removeItem(atPath: provisionalPath)
    try? "".write(toFile: transcriptPath, atomically: true, encoding: .utf8)
    FileManager.default.createFile(atPath: readyFlag, contents: Data())
    log("cancelled by the user — nothing will be pasted")
}

func closePreview() {
    previewSession?.close()
    previewSession = nil
}
let targetFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 24000,
                                 channels: 1, interleaved: true)!

func convertToPCM16(_ input: AVAudioPCMBuffer) -> Data? {
    guard let converter = converter else { return nil }
    let ratio = targetFormat.sampleRate / input.format.sampleRate
    let cap = AVAudioFrameCount(Double(input.frameLength) * ratio) + 1024
    guard let out = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: cap) else { return nil }
    var fed = false
    var err: NSError?
    converter.convert(to: out, error: &err) { _, status in
        if fed { status.pointee = .noDataNow; return nil }
        fed = true; status.pointee = .haveData; return input
    }
    if let err = err { log("convert err: \(err)"); return nil }
    guard let ch = out.int16ChannelData, out.frameLength > 0 else { return nil }
    return Data(bytes: ch[0], count: Int(out.frameLength) * 2)
}

let stateLock = NSLock()
var isRecording = false
var sentBytes = 0

/// macOS ties the microphone permission to the exact build of an ad-hoc signed
/// app, so every reinstall makes it ask again — and until someone answers,
/// opening the mic just blocks inside coreaudiod. That was the "freeze" of
/// 2026-12-21 and the slow first dictation after each deploy. Asking at launch
/// puts the question up on its own instead of in the middle of a dictation.
func micPermissionPending() -> Bool {
    AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined
}

func askForMicrophone() {
    let status = AVCaptureDevice.authorizationStatus(for: .audio)
    log("microphone permission: \(["not decided yet", "restricted", "denied", "granted"][min(status.rawValue, 3)])")
    guard status == .notDetermined else { return }
    AVCaptureDevice.requestAccess(for: .audio) { ok in
        log("microphone permission: \(ok ? "granted" : "denied") by the user")
    }
}

func startRecording() {
    if micPermissionPending() {
        // Hand off empty at once: nothing can be recorded, and opening the mic
        // now would hang until the 8s watchdog killed the process and the
        // permission question with it.
        log("hold: skipping — macOS is waiting for the microphone permission")
        try? "".write(toFile: transcriptPath, atomically: true, encoding: .utf8)
        FileManager.default.createFile(atPath: readyFlag, contents: Data())
        LiveHUD.shared.clearError()
        LiveHUD.shared.show()
        LiveHUD.shared.showError("macOS is asking for microphone access. Click Allow, then dictate again.")
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) {
            stateLock.lock(); let rec = isRecording; stateLock.unlock()
            if !rec { LiveHUD.shared.hide() }
        }
        return
    }
    // Guard against a double-start: the poll loop and any retry path must not
    // create two sessions / two mic taps.
    stateLock.lock()
    if isRecording { stateLock.unlock(); return }
    isRecording = true
    sentBytes = 0
    stateLock.unlock()

    log("hold: start")   // everything below has hung at least once; mark the phases

    // Watch this attempt: if the engine isn't running shortly, the graph is stuck
    // and only a fresh process can help.
    let watch = beginEngineWatch()
    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 8.0) {
        guard engineWatchPending(watch), !micPermissionPending() else { return }
        log("AUDIO STUCK: the engine did not start within 8s of the key going down.")
        log("Exiting for a clean recorder. If this repeats, CoreAudio itself is wedged —")
        log("reset it with: sudo launchctl kickstart -k system/com.apple.audio.coreaudiod")
        exit(1)
    }

    // Before the files below are removed: this is what stops the previous
    // release from writing them again.
    if continueLastDelivery() { log("hold: continuing the previous dictation — it was not inserted yet") }
    else { LiveHUD.setAutoSend(true) }       // a continued one keeps what was chosen for it
    try? FileManager.default.removeItem(atPath: readyFlag)
    try? FileManager.default.removeItem(atPath: transcriptPath)
    try? FileManager.default.removeItem(atPath: provisionalPath)

    // The HUD is deliberately NOT shown here. It used to appear the moment the
    // key went down, but everything below still has to happen first — the
    // WebSocket connect, the device-pin wait, and the CoreAudio device open — so
    // the caption sat on screen while the microphone was still closed. It read as
    // "go ahead, speak", and the first few words were spoken into a mic that
    // wasn't open yet. It now appears from the audio tap on the first buffer that
    // actually reaches us, so the HUD being visible means we really are listening.
    let pressedAt = Date()
    if let m = (try? FileManager.default.attributesOfItem(atPath: "/tmp/rewrite_record_start"))?[.modificationDate] as? Date {
        log("hold: start flag seen \(Int(pressedAt.timeIntervalSince(m) * 1000))ms after the key went down")
    }
    LiveHUD.shared.clearError()
    newWordCuts()
    replacer.reset(key: apiKey)
    try? FileManager.default.removeItem(atPath: apiErrorPath)
    recordingStartedAt = pressedAt
    lastGlobePress = pressedAt

    let s = RealtimeSession(key: apiKey)
    s.start()
    session = s
    if s.onInworld {                 // its text is both quick and final: one session does
        previewSession = nil
        captionFromPreview = false
    } else {
        let pv = RealtimeSession(key: apiKey, preview: true)
        pv.start()
        previewSession = pv
        captionFromPreview = true
    }

    // Don't read the input format until the device pin has settled — doing so
    // mid-pin picked up a stale format and the tap then produced no audio at all.
    // Bounded, so a slow/hung CoreAudio call costs one recording's device
    // preference rather than the recording itself.
    if pinSettled.wait(timeout: .now() + 3.0) == .timedOut {
        log("input pin still pending — recording from the current device")
    }
    pinSettled.signal()   // keep it available for later recordings

    func phase(_ what: String) {
        log("hold: \(what) at \(Int(Date().timeIntervalSince(pressedAt) * 1000))ms")
    }
    phase("sessions created, pin settled")

    converter = nil                 // rebuilt from the first real buffer
    var loggedFirst = false
    var hudShown = false
    // Consecutive buffers of exact digital silence, and reopens this hold.
    var zeroRun = 0
    var reopens = 0
    // Named so a device switch can put it back after tearing the graph down.
    let tapBlock: AVAudioNodeTapBlock = { buffer, _ in
        // Build the converter from the buffer we are actually handed, so a device
        // change can't leave one behind that still expects the previous rate.
        if let c = converter, c.inputFormat.isEqual(buffer.format) {
            // reuse
        } else {
            converter = AVAudioConverter(from: buffer.format, to: targetFormat)
        }
        guard let pcm = convertToPCM16(buffer), !pcm.isEmpty else {
            if !loggedFirst { loggedFirst = true; log("tap: got buffer frames=\(buffer.frameLength) but conversion produced nothing") }
            return
        }
        if !loggedFirst {
            loggedFirst = true
            let ms = Int(Date().timeIntervalSince(pressedAt) * 1000)
            log("tap: first audio ok — \(buffer.frameLength) frames in → \(pcm.count) bytes out (\(ms)ms after press)")
        }
        // Tied to a converted, non-empty buffer rather than to `loggedFirst`,
        // which the failure branch above also sets — the caption must only ever
        // promise what the mic is actually delivering.
        //
        // Held back for a moment, though. A Globe TAP is AI Rewrite, and since the
        // recording starts on key-down there is now a real, brief recording behind
        // every tap: audio arrives about 140ms in, so the caption flashed
        // "Listening…" and vanished on every rewrite. Waiting until the key has
        // been down longer than a tap means it never appears for one, while a
        // genuine hold — seconds of speech — still gets it almost immediately.
        //
        // Not a delay on the recording: audio is captured from key-down either
        // way, so nothing spoken is lost by showing the caption later.
        if !hudShown {
            hudShown = true
            let waited = Date().timeIntervalSince(pressedAt)
            let remaining = max(0, hudMinHoldSeconds - waited)
            DispatchQueue.main.asyncAfter(deadline: .now() + remaining) {
                // Only if the key is still down. A tap has released by now, and a
                // caption appearing after the fact would be worse than the flash.
                stateLock.lock(); let live = isRecording; stateLock.unlock()
                if live {
                    LiveHUD.shared.show()
                    if currentCarried() != nil { refreshCaption() }
                } else {
                    log("caption: suppressed — Globe was tapped, not held")
                }
            }
        }
        // ~0.5s of nothing but zeros: the device is open but not delivering.
        // Reopen it, at most twice per hold.
        let allZero = pcm.withUnsafeBytes { raw in raw.allSatisfy { $0 == 0 } }
        zeroRun = allZero ? zeroRun + 1 : 0
        if zeroRun == 5 && reopens < 2 {
            reopens += 1
            zeroRun = 0
            DispatchQueue.global().async { reopenInput(reason: "digital silence") }
        }
        let lvl = micLevel(pcm)
        meterPeak = max(meterPeak, lvl)
        LiveHUD.shared.level(lvl)
        if !replacer.take(pcm) {
            session?.sendAudio(pcm)
            previewSession?.sendAudio(pcm)
        }
        stateLock.lock(); sentBytes += pcm.count; stateLock.unlock()
    }
    micTapBlock = tapBlock

    // The always-on mic may be mid-reopen on its maintenance thread.
    for _ in 0..<75 {
        switchLock.lock(); let busy = switchingInput; switchLock.unlock()
        if !busy { break }
        usleep(20_000)
    }
    if attachHold(tapBlock), let m = mic {
        if FileManager.default.fileExists(atPath: startFlag) { AudioServicesPlaySystemSound(goClick) }
        finishEngineWatch(watch)
        let name = deviceName(m.device) ?? "?"
        log("recording started (\(name), always-on, with ~0.4s before the press, "
            + "\(Int(Date().timeIntervalSince(pressedAt) * 1000))ms after press)")
        try? name.write(toFile: actualInputFile, atomically: true, encoding: .utf8)
        return
    }
    mic?.stop(); mic = nil
    guard let m = openMic(why: "hold") else {
        detachHold()
        finishEngineWatch(watch)
        log("the microphone would not open")
        // Say so at once, in the caption, instead of letting the speaker talk
        // into nothing. And start a clean process as soon as this hold is
        // handed off, rather than after a second lost dictation.
        restartAfterHandoff = true
        LiveHUD.shared.show()
        LiveHUD.shared.showError("Microphone didn't start. Release Globe and try again.")
        return
    }
    mic = m
    // The "go" click: the mic is capturing from this instant, so this is when
    // speech stops being lost. Played here rather than with the caption, which
    // rises in later on purpose. Skipped if Globe is already up — that was a
    // tap (AI Rewrite, which has its own Tink), not a dictation.
    if FileManager.default.fileExists(atPath: startFlag) {
        AudioServicesPlaySystemSound(goClick)
    }
    finishEngineWatch(watch)
    let name = deviceName(m.device) ?? "?"
    log("recording started (\(name), \(Int(m.format.sampleRate))Hz, delay: \(s.delay), "
        + "\(Int(Date().timeIntervalSince(pressedAt) * 1000))ms after press)")
    // Which device is being heard, for the caption to show.
    try? name.write(toFile: actualInputFile, atomically: true, encoding: .utf8)
}

/// Set when this hold could not open the microphone at all; the process exits
/// once the hold is handed off.
var restartAfterHandoff = false

func stopRecording() {
    stateLock.lock()
    if !isRecording { stateLock.unlock(); return }
    isRecording = false
    let bytes = sentBytes
    stateLock.unlock()
    // How long Globe was held, taken now — before the waits below.
    let heldFor = -recordingStartedAt.timeIntervalSinceNow

    // A mic switch mid-flight is swapping engines; let it land first.
    for _ in 0..<100 {
        switchLock.lock(); let busy = switchingInput; switchLock.unlock()
        if !busy { break }
        usleep(20_000)
    }
    if keepMicOpen() {
        // The mic keeps running: wait for the chunk that holds the moment of
        // release (chunks are 100ms) before letting go of the stream.
        usleep(150_000)
        detachHold()
    } else {
        mic?.stop(); mic = nil      // flushes the last partial chunk first
        detachHold()
    }
    log("stopped — streamed \(bytes) bytes of PCM"
        + String(format: "  (meter peak %.2f)", Double(meterPeak)))
    meterPeak = 0
    replacer.end()
    guard let s = session else { return }
    // Committing an empty buffer is an API error; skip it and hand off empty.
    // A Globe TAP is AI Rewrite, not dictation. With the always-on mic a tap
    // still carries ~0.4s from before the press, which can hold the end of
    // whatever was being said — never transcribe and paste that.
    let wasTap = heldFor < hudMinHoldSeconds || holdBecameTalk
    if bytes < 4800 || wasTap {          // < 100ms at 24kHz/16-bit, or a tap
        log(holdBecameTalk ? "Globe + C — this hold starts a conversation" : wasTap ? "Globe was tapped, not held — discarding the audio"
                   : "too little audio (\(bytes) bytes) — skipping commit")
        // Nothing new was said, but this press took back a dictation that was
        // about to be inserted. Send that on its way again.
        let carry = currentCarried()
        waitUntilFinal(carry, seconds: handoffCapSeconds)
        let kept = wordCuts.apply(to: carriedText(carry)).text
        if kept.isEmpty { LiveHUD.shared.hide() } else {
            log("handing the previous dictation on unchanged")
            LiveHUD.shared.collapse()
        }
        dropCarried()
        finish(newDelivery(kept), kept) {
            try? kept.write(toFile: transcriptPath, atomically: true, encoding: .utf8)
            FileManager.default.createFile(atPath: readyFlag, contents: Data())
        }
        s.close(); session = nil; closePreview()

        // Nothing at all, from a hold long enough that there should have been
        // something. A brief tap is not evidence of anything, so it doesn't count.
        let held = -recordingStartedAt.timeIntervalSinceNow
        if restartAfterHandoff {
            log("the microphone would not start — exiting so launchd starts a clean recorder")
            exit(1)
        }
        if bytes == 0 && held >= 1.0 {
            deadCaptures += 1
            log("captured nothing after \(String(format: "%.1f", held))s (\(deadCaptures)/\(deadCaptureLimit))")
            if deadCaptures >= deadCaptureLimit {
                // The handoff above already completed, so dictate.py is not left
                // waiting on a process that is about to disappear.
                log("audio is not working — exiting so launchd starts a clean recorder")
                exit(1)
            }
        }
        return
    }
    deadCaptures = 0
    LiveHUD.shared.collapse()
    let committedBefore = s.segmentCounts().committed
    s.commit()
    // The preview commits too, so its last words reach the caption while the main
    // session finishes; it is closed with the handoff.
    previewSession?.commit()

    // Wait for EVERY committed utterance to come back transcribed before handing
    // off. The previous heuristic ("transcript stopped growing and went quiet")
    // bailed ~150ms after release whenever the user had paused, silently losing
    // the tail of the dictation. Now we wait on the actual segment count.
    let pv = previewSession
    let cuts = wordCuts, carry = currentCarried()
    let delivery = newDelivery(cuts.apply(to: captionText()).text)
    DispatchQueue.global().async {
        let began = Date()

        // What the caption held when the key came up. Logged against the final
        // text below, because this is the number that says how much of a
        // dictation only arrives AFTER release.
        let deltaAtRelease = s.textsNow().delta
        let early = deltaAtRelease.trimmingCharacters(in: .whitespacesAndNewlines)
        if !early.isEmpty {
            try? cuts.apply(to: joined(carriedText(carry), early)).text.write(toFile: provisionalPath, atomically: true, encoding: .utf8)
        }

        // Wait for the trailing commit to register, rather than sleeping a flat
        // 250ms for it. Until it does, "all segments transcribed" is trivially
        // true and would hand off before the last words exist.
        let commitDeadline = Date().addingTimeInterval(0.4)
        while Date() < commitDeadline,
              s.segmentCounts().committed == committedBefore {
            usleep(25_000)
        }

        // Wait for the server to say it is done — not for the delta stream to go
        // quiet.
        //
        // Breaking on quiet was tried and it cut dictations short. With delay set
        // above "minimal" the model holds back its last words until the commit
        // forces them out, so the stream is often already silent when the key
        // comes up: the quiet check passed ~85ms after release, before those words
        // existed. The evidence for it was misread, too. Deltas matched the
        // completed transcript only because the comparison was made AFTER the
        // wait — the wait was what let them catch up.
        //
        // A fixed delay after release would need to be ~1s every time to be safe.
        // The server's completion is exact: it takes as long as this dictation
        // needs and no longer.
        let waiting = Date()
        var stopReason = "cap"
        while -waiting.timeIntervalSinceNow < (s.fellBack ? 4.5 : handoffCapSeconds) {
            if s.allSegmentsTranscribed(), s.onInworld || s.idleSeconds() > 0.15 { stopReason = "server"; break }
            usleep(25_000)
        }

        let (c, d) = s.segmentCounts()
        if d < c { log("WARNING: timed out with \(d)/\(c) segments transcribed") }
        let text = s.finalText()
        waitUntilFinal(carry, seconds: handoffCapSeconds)
        cuts.waitForPatches(seconds: s.fellBack ? 5 : 2)
        let kept = cuts.apply(to: joined(carriedText(carry), text))
        if kept.removed > 0 { log("handoff: left out \(kept.removed) crossed-out word(s)") }
        let handed = finish(delivery, kept.text) {
            try? kept.text.write(toFile: transcriptPath, atomically: true, encoding: .utf8)
            FileManager.default.createFile(atPath: readyFlag, contents: Data())
        }
        if !handed {
            log("taken over by the next hold — not handed off")
            refreshCaption()              // the final wording, in its caption
        }

        // How much of the text only existed after release. If the caption at
        // release routinely already matches the final text, translation could
        // start on it speculatively while this wait runs; if it routinely falls
        // short, that is the tail a shortcut here would lose.
        let waited = Int(-began.timeIntervalSinceNow * 1000)
        let atRelease = deltaAtRelease.trimmingCharacters(in: .whitespacesAndNewlines)
        let same = atRelease.filter { !$0.isWhitespace } == text.filter { !$0.isWhitespace }
        log("handoff: \(text.count) chars (\(d)/\(c) segments) after \(waited)ms via \(stopReason)"
            + "  [caption at release \(atRelease.count) chars, \(same ? "complete" : "SHORT")]")
        // The caption folded into the loading circle on release; it goes away
        // when dictate.py reports the text delivered.
        s.close()
        pv?.close()
    }
    session = nil
    previewSession = nil
}

// ── Poll loop (same trigger as record.swift) ─────────────────────────────────
// A dedicated thread rather than a Timer on the main run loop: audio capture
// and the WebSocket both drive their own queues, and a plain sleep-poll loop is
// immune to whether AppKit is servicing the main run loop in this launch
// context (a Timer silently never fired when launched outside launchd).
// `--list-inputs` prints the microphones this Mac can record from, then exits,
// so you can copy an exact name into the input_device file. Placed here because
// top-level globals in a Swift main file initialize in source order — running it
// earlier touched inputDeviceFile before it existed and segfaulted.
if CommandLine.arguments.contains("--list-inputs") {
    print("Available audio input devices:\n")
    for n in availableInputNames() { print("  \(n)") }
    print("\nCurrently configured: \(preferredInputName() ?? "(none — using the system default)")")
    print("\nTo pin one, write its name into:")
    print("  \(inputDeviceFile)")
    print("\nFor example:")
    print("  mkdir -p \"$HOME/Library/Application Support/Echo\"")
    print("  echo 'Your Device Name' > \"\(inputDeviceFile)\"")
    exit(0)
}

// Pin the input device once, in the background.
//
// This is an optimisation, not a requirement, so it must never gate startup:
// AudioUnitSetProperty(kAudioOutputUnitProperty_CurrentDevice) goes through the
// CoreAudio HAL and has been observed to block indefinitely (stack sits in
// HALC_ProxyObject::SetPropertyData) when the audio daemon is in a bad state.
// On the main thread that hung the whole recorder — no logging, no hotkey
// response. Off the main thread the daemon starts normally and simply records
// from the system default if the pin never lands.
//
// It must also not run on the poll thread while the engine is starting, which
// deadlocked in a different way, hence its own queue here.
DispatchQueue.global(qos: .userInitiated).async { pinInputDevice() }

// ── Conversation with Claude (Globe + C) ─────────────────────────────────────
// Globe + C, let go, and talk. Each time the speaker pauses, what they said goes
// to Claude and the answer is spoken; then it listens again, until Globe is
// pressed. A bubble shows the whole time which of those it is doing.
//
// Transcription is billed by the minute of audio sent, so silence is never sent:
// speech is detected here, on this Mac, and a session exists only while someone
// is talking. Nothing is sent while Claude thinks or speaks either, which also
// keeps its voice out of the microphone. Twenty quiet seconds end the mode.
//
// Claude and the voice live in talk.py's background process, started by
// dictate.py when it sees the same Globe + C, and reached through a socket.

/// Finds speech by loudness over the room's own noise, in 100ms chunks. The
/// threshold follows the room, because this Mac's quiet speech and another's
/// fan noise can be equally loud.
struct SpeechDetector {
    enum Event { case began, ended }
    static let pauseChunks = 6               // 0.6s of quiet ends a turn; talking on resumes it
    static let longestChunks = 900           // 90s: steady noise taken for speech
    private(set) var floor: Double?
    private(set) var speaking = false
    private var recent: [Bool] = []
    private var quiet = 0, length = 0
    /// How loud the speaker is: the fifth loudest chunk, of this utterance and
    /// of the last one that had words. A room that never gets near its own floor
    /// again (a fan, a street) is still well below the voice.
    private(set) var voice: Double?
    private var top: [Double] = [], last: [Double] = []
    private var level: Double? { top.count == 5 ? top[4] : nil }
    /// The utterance had words, so its level is the speaker's.
    /// It sinks slowly: a short word is mostly its own quiet end, and a level
    /// taken from that would let every rustle through.
    mutating func wasSpeech() { if let l = level { voice = max(l, (voice ?? -99) - 3) } }
    /// During an answer: only someone talking as loudly as before, for a moment.
    /// Headphone microphones pick up breath, handling and a trace of the answer.
    var strict = false
    /// What is heard now is the room, not speech.
    mutating func thisIsTheRoom() {
        if !last.isEmpty { floor = min(max(last.sorted()[last.count / 2], -80), -30) }
        rearm()
    }
    var summary: String {
        String(format: "%.1fs, voice %.0f, room %.0f, end %.0f dB", Double(length) / 10, level ?? -99, floor ?? -99,
               last.isEmpty ? -99 : last.sorted()[last.count / 2])
    }

    static func loudness(_ pcm: Data) -> Double {
        let n = pcm.count / 2
        guard n > 0 else { return -120 }
        var sum = 0.0
        pcm.withUnsafeBytes { raw in
            for v in raw.bindMemory(to: Int16.self) { let f = Double(v) / 32768; sum += f * f }
        }
        return max(20 * log10(max(sqrt(sum / Double(n)), 1e-6)), -120)
    }

    mutating func feed(_ db: Double) -> Event? {
        // Exact silence is a device warming up, not the room.
        if db <= -110 && !speaking { return nil }
        guard let f = floor else { floor = max(min(db, -45), -80); return nil }
        // Down fast, up slowly (slower still during speech): the level between
        // words, not of them.
        last.append(db)
        if last.count > 8 { last.removeFirst() }
        floor = max(db < f ? f + (db - f) * 0.3 : f + min(db - f, speaking ? 0.03 : 0.15), -80)
        if !speaking {
            recent.append(db > max(f + 10, (voice ?? -99) - (strict ? 10 : 18)))
            if recent.count > 3 { recent.removeFirst() }
            guard recent.filter({ $0 }).count >= (strict ? 3 : 2) else { return nil }
            speaking = true; quiet = 0; length = 0; recent = []; top = []
            return .began
        }
        length += 1
        top = Array((top + [db]).sorted(by: >).prefix(5))
        quiet = db < max(f + 7, (level ?? -99) - 14) ? quiet + 1 : 0
        guard quiet >= Self.pauseChunks || length >= Self.longestChunks else { return nil }
        speaking = false
        return .ended
    }

    /// Listening again after an answer; the room is still the same.
    mutating func rearm() { speaking = false; recent = []; quiet = 0; length = 0 }
}

/// The bubble: always on screen while the mode is on.
final class TalkBubble {
    static let shared = TalkBubble()
    enum Mode { case listening, thinking, searching, speaking, failed }

    private final class Orb: NSView {
        var color = NSColor.systemRed { didSet { needsDisplay = true } }
        var level: CGFloat = 0 { didSet { needsDisplay = true } }
        override func draw(_ r: NSRect) {
            let c = NSPoint(x: bounds.midX, y: bounds.midY)
            func disc(_ radius: CGFloat, _ alpha: CGFloat) {
                color.withAlphaComponent(alpha).setFill()
                NSBezierPath(ovalIn: NSRect(x: c.x - radius, y: c.y - radius, width: radius * 2, height: radius * 2)).fill()
            }
            disc(13 + 9 * level, 0.28)
            disc(11, 1)
        }
    }

    private var panel: NSPanel?
    private let orb = Orb(frame: NSRect(x: 12, y: 12, width: 48, height: 48))
    private let title = NSTextField(labelWithString: "")
    private let detail = NSTextField(labelWithString: "")
    private let clock = NSTextField(labelWithString: "")
    private let size = NSSize(width: 380, height: 72)
    private var timer: Timer?
    private var since = Date()
    private var mode = Mode.listening
    private var target: CGFloat = 0

    private func build() {
        let p = NSPanel(contentRect: NSRect(origin: .zero, size: size),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        p.isFloatingPanel = true
        p.becomesKeyOnlyIfNeeded = true
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.level = .statusBar
        p.isMovableByWindowBackground = true
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        let bg = NSVisualEffectView(frame: NSRect(origin: .zero, size: size))
        bg.material = .hudWindow; bg.blendingMode = .behindWindow; bg.state = .active
        bg.wantsLayer = true
        bg.layer?.cornerRadius = size.height / 2
        bg.layer?.masksToBounds = true
        title.font = .systemFont(ofSize: 15, weight: .semibold)
        title.frame = NSRect(x: 70, y: 37, width: 190, height: 20)
        detail.font = .systemFont(ofSize: 12)
        detail.textColor = .secondaryLabelColor
        detail.lineBreakMode = .byTruncatingHead      // the newest words stay visible
        detail.frame = NSRect(x: 70, y: 17, width: 250, height: 16)
        clock.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        clock.textColor = .secondaryLabelColor
        clock.alignment = .right
        clock.frame = NSRect(x: 262, y: 39, width: 58, height: 16)
        let close = HUDIconButton(HUDIcon.cross, tip: "End the conversation")
        close.frame = NSRect(x: size.width - 48, y: 22, width: 28, height: 28)
        close.onClick = { _ in Conversation.shared.end(why: "closed from the bubble") }
        [orb, title, detail, clock, close].forEach(bg.addSubview)
        p.contentView = bg
        panel = p
    }

    func show() {
        DispatchQueue.main.async {
            if self.panel == nil { self.build() }
            guard let p = self.panel else { return }
            let mouse = NSEvent.mouseLocation
            let s = (NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main)?.visibleFrame
                ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
            p.setFrame(NSRect(x: s.midX - self.size.width / 2, y: s.minY + 90,
                              width: self.size.width, height: self.size.height), display: false)
            self.since = Date()
            self.clock.stringValue = "0:00"
            self.timer?.invalidate()
            let t = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in self?.tick() }
            RunLoop.main.add(t, forMode: .common)
            self.timer = t
            p.orderFrontRegardless()
        }
    }

    private func tick() {
        let s = Int(-since.timeIntervalSinceNow)
        let c = String(format: "%d:%02d", s / 60, s % 60)
        if clock.stringValue != c { clock.stringValue = c }
        // Listening follows the voice over a slow pulse, so it never looks idle.
        let pulse = CGFloat(0.25 + 0.2 * sin(-since.timeIntervalSinceNow * (mode == .listening ? 3 : 6)))
        let goal = mode == .listening ? max(target, pulse) : pulse
        orb.level += (goal - orb.level) * 0.35
    }

    func set(_ m: Mode, _ text: String) {
        DispatchQueue.main.async {
            self.mode = m
            self.target = 0
            switch m {
            case .listening: self.title.stringValue = "Listening"; self.orb.color = .systemRed
            case .thinking:  self.title.stringValue = "Thinking"; self.orb.color = .systemOrange
            case .searching: self.title.stringValue = "Searching"; self.orb.color = .systemOrange
            case .speaking:  self.title.stringValue = "Claude is speaking"; self.orb.color = .systemBlue
            case .failed:    self.title.stringValue = "Conversation ended"; self.orb.color = .systemGray
            }
            self.detail.stringValue = text
        }
    }
    func words(_ text: String) {
        DispatchQueue.main.async { if self.mode == .listening, !text.isEmpty { self.detail.stringValue = text } }
    }
    func level(_ l: CGFloat) { DispatchQueue.main.async { self.target = l } }
    func hide() {
        DispatchQueue.main.async {
            self.timer?.invalidate(); self.timer = nil
            self.panel?.orderOut(nil)
        }
    }
}

/// Whether answers are heard in headphones, so that the microphone doesn't hear
/// them. Bluetooth counts: a speaker of that kind is told apart by the words.
func headphonesInUse() -> Bool {
    func value(_ id: AudioObjectID, _ sel: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope) -> UInt32? {
        var a = AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var v: UInt32 = 0, n = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(id, &a, 0, nil, &n, &v) == noErr ? v : nil
    }
    guard let out = value(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultOutputDevice,
                          kAudioObjectPropertyScopeGlobal) else { return false }
    let kind = value(out, kAudioDevicePropertyTransportType, kAudioObjectPropertyScopeGlobal)
    if kind == kAudioDeviceTransportTypeBluetooth || kind == kAudioDeviceTransportTypeBluetoothLE { return true }
    return value(out, kAudioDevicePropertyDataSource, kAudioObjectPropertyScopeOutput) == 0x6864706E   // "hdpn"
}

/// The two sounds of a conversation: up when it starts to hear you, down when it
/// is over. Made here, low enough in pitch to survive the narrow sound Bluetooth
/// headphones have while their microphone is on.
enum Chime {
    static let seconds = 0.75
    static let start = make([523.25, 783.99])
    static let end = make([783.99, 523.25])

    static func play(_ data: Data) {
        DispatchQueue.main.async {
            guard let s = NSSound(data: data) else { return }
            playing = s                                  // kept, or it stops at once
            s.play()
        }
    }
    private static var playing: NSSound?

    static func make(_ notes: [Double]) -> Data {
        let rate = 48000.0, lead = 0.12, step = 0.17     // silence first: the output may be waking up
        var pcm = Data()
        for i in 0..<Int(rate * seconds) {
            var v = 0.0
            for (k, f) in notes.enumerated() {
                let t = Double(i) / rate - lead - Double(k) * step
                guard t >= 0 else { continue }
                let shape = min(t / 0.008, 1) * exp(-t * (k == notes.count - 1 ? 8 : 13))
                v += shape * (sin(2 * .pi * f * t) + 0.25 * sin(4 * .pi * f * t) + 0.1 * sin(6 * .pi * f * t))
            }
            let left = seconds - Double(i) / rate
            var x = Int16(max(-1, min(1, v * 0.42 * min(left / 0.05, 1))) * 32767).littleEndian
            withUnsafeBytes(of: &x) { pcm.append(contentsOf: $0) }
        }
        var wav = Data()
        func u32(_ n: Int) { var x = UInt32(n).littleEndian; withUnsafeBytes(of: &x) { wav.append(contentsOf: $0) } }
        func u16(_ n: Int) { var x = UInt16(n).littleEndian; withUnsafeBytes(of: &x) { wav.append(contentsOf: $0) } }
        wav += "RIFF".utf8; u32(36 + pcm.count); wav += "WAVEfmt ".utf8; u32(16); u16(1); u16(1)
        u32(Int(rate)); u32(Int(rate) * 2); u16(2); u16(16); wav += "data".utf8; u32(pcm.count)
        return wav + pcm
    }
}

/// Silences the other apps during a conversation, so that only the answers are
/// heard. A process tap does it: nothing is recorded, their sound just doesn't
/// reach the output. It goes with this process, so a crash can't leave them mute.
///
/// It names the processes that use sound at the start. The player of the answers
/// starts later and so is never among them; neither is an app opened meanwhile.
final class OtherSound {
    static let shared = OtherSound()
    private let q = DispatchQueue(label: "echo.othersound")
    private var tap = AudioObjectID(kAudioObjectUnknown)

    private static func users() -> [AudioObjectID] {
        var a = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList,
                                           mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        let sys = AudioObjectID(kAudioObjectSystemObject)
        var n = UInt32(0)
        guard AudioObjectGetPropertyDataSize(sys, &a, 0, nil, &n) == noErr, n > 0 else { return [] }
        var ids = [AudioObjectID](repeating: 0, count: Int(n) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(sys, &a, 0, nil, &n, &ids) == noErr else { return [] }
        return ids.filter { id in
            var p = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyPID, mScope: kAudioObjectPropertyScopeGlobal,
                                               mElement: kAudioObjectPropertyElementMain)
            var pid = pid_t(0), size = UInt32(MemoryLayout<pid_t>.size)
            return AudioObjectGetPropertyData(id, &p, 0, nil, &size, &pid) == noErr && pid != getpid()
        }
    }
    func mute() {
        q.async {
            guard self.tap == kAudioObjectUnknown else { return }
            let others = Self.users()
            guard !others.isEmpty else { return }
            let d = CATapDescription(stereoMixdownOfProcesses: others)
            d.name = "Echo conversation"
            d.isPrivate = true
            d.muteBehavior = .muted
            var id = AudioObjectID(kAudioObjectUnknown)
            let st = AudioHardwareCreateProcessTap(d, &id)
            if st == noErr { self.tap = id }
            log("conversation: other sound " + (st == noErr ? "muted (\(others.count) processes)" : "could not be muted (\(st))"))
        }
    }
    /// After the closing chime, unless another conversation has begun by then.
    func restore() {
        q.asyncAfter(deadline: .now() + Chime.seconds) {
            guard self.tap != kAudioObjectUnknown, !Conversation.shared.isActive else { return }
            let st = AudioHardwareDestroyProcessTap(self.tap)
            self.tap = AudioObjectID(kAudioObjectUnknown)
            log("conversation: other sound is back" + (st == noErr ? "" : " (\(st))"))
        }
    }
}

let talkFlagPath = "/tmp/rewrite_talk"                   // Globe + C, from the listener
let conversationPath = "/tmp/rewrite_conversation"       // exists while the mode is on
let conversationEndPath = "/tmp/rewrite_conversation_end" // Globe was pressed during it

final class Conversation {
    static let shared = Conversation()
    static let quietLimit: TimeInterval = 20
    static let hint = "Press Globe to end"
    private var typing = ""                  // shown while what is said goes into a text field

    /// Thinking still hears: talking on before the answer starts adds to the
    /// question. Searching does not, as "let me look" may still be sounding.
    private enum State { case off, listening, hearing, thinking, searching, speaking }

    /// Someone began to talk during an answer. It pauses at once, and stops only
    /// if real words come of it; for a cough or an "uh-huh" it goes on.
    private struct Interruption {
        var from: State                      // what it goes back to
        var done = false                     // the answer ended in the meantime
    }
    private var interruption: Interruption?
    private var saying = ""                  // the answer so far, in case the microphone hears it
    private var lastWords = "", wordsAt = Date()     // of this utterance
    private var asked = false                // the question at hand has gone to Claude
    private var canInterrupt = false
    private var deafUntil = Date.distantPast
    private var interrupted = false          // the question being spoken cut an answer short
    private let q = DispatchQueue(label: "echo.conversation")
    private var state = State.off
    private var turn = 0                     // bumped by an end, to orphan what is in flight
    private var parts: [String?] = []        // one question, in the pieces pauses cut it into
    private var question = 0                 // bumped when `parts` starts over
    private var ending = false               // Globe came mid-sentence: answer that, then stop
    private var detector = SpeechDetector()
    private var before: [Data] = []          // the last moments before speech was noticed
    private var speech: RealtimeSession?
    private var key = ""
    private var lastSpeech = Date(), lastChunk = Date()
    private var sentSeconds = 0.0            // of speech, for the cost
    private var uttered = 0.0                // …in this utterance
    private var backupSeconds = 0.0          // of it, through OpenAI

    private let flagLock = NSLock()
    private var on = false
    var isActive: Bool { flagLock.lock(); defer { flagLock.unlock() }; return on }
    private var own: AudioDeviceID?
    /// The headphones' microphone, in a conversation that uses it.
    var ownMicrophone: AudioDeviceID? { flagLock.lock(); defer { flagLock.unlock() }; return own }
    func setOwnMicrophone(_ d: AudioDeviceID?) { flagLock.lock(); own = d; flagLock.unlock() }
    private func setActive(_ v: Bool) {
        flagLock.lock(); on = v; flagLock.unlock()
        if v { FileManager.default.createFile(atPath: conversationPath, contents: nil) }
        else { unlink(conversationPath) }
        unlink(conversationEndPath)
        HeadphoneButton.shared.conversationChanged()
    }

    /// Started with the headphone button: heard through the headphones too.
    func beginOnHeadphones(key: String) {
        guard !isActive else { return }
        begin(key: key, chime: false)
        if let dev = headphoneMicrophone(), moveToHeadphoneMicrophone(dev) {
            // Another room, as far as its loudness goes.
            q.async { if self.state == .listening { self.detector = SpeechDetector(); self.before = [] } }
        }
        guard isActive else { return }
        q.async { self.lastSpeech = Date() }
        Chime.play(Chime.start)                      // now it hears you
    }

    func begin(key: String, chime: Bool = true) {
        guard !isActive else { return }
        self.key = key
        setActive(true)
        // It ends itself when idle, and the headphone button doesn't start it.
        FileManager.default.createFile(atPath: "/tmp/rewrite_talk_start", contents: nil)
        OtherSound.shared.mute()
        q.async {
            self.turn += 1
            self.ending = false
            self.typing = ""
            self.detector = SpeechDetector()
            self.before = []
            self.sentSeconds = 0; self.backupSeconds = 0
            self.uttered = 0
            self.lastSpeech = Date(); self.lastChunk = Date()
            self.parts = []; self.question += 1
            self.interruption = nil; self.interrupted = false
            self.canInterrupt = headphonesInUse()
            // Through a loudspeaker, the microphone would take the chime for a voice.
            self.deafUntil = chime && !self.canInterrupt ? Date() + Chime.seconds : .distantPast
            self.state = .listening
            TalkBubble.shared.show()
            TalkBubble.shared.set(.listening, Self.hint)
            log("conversation: on")
            if chime { Chime.play(Chime.start) }
        }
        converter = nil
        _ = attachHold { buffer, _ in
            if converter == nil || !converter!.inputFormat.isEqual(buffer.format) {
                converter = AVAudioConverter(from: buffer.format, to: targetFormat)
            }
            guard let pcm = convertToPCM16(buffer), !pcm.isEmpty else { return }
            self.q.async { self.hear(pcm) }
        }
        DispatchQueue.global(qos: .userInitiated).async { maintainMic() }   // opens it if it is closed
    }

    private func hear(_ pcm: Data) {
        lastChunk = Date()
        guard lastChunk > deafUntil else { return }
        guard state == .listening || state == .hearing || state == .thinking
                || (canInterrupt && interruption == nil && (state == .speaking || state == .searching)) else { return }
        detector.strict = state == .speaking || state == .searching
        let event = detector.feed(SpeechDetector.loudness(pcm))
        TalkBubble.shared.level(micLevel(pcm))
        switch event {
        case .began:
            // Not finished after all, or an answer is being interrupted, or just a
            // noise. Claude keeps thinking until there are words.
            if state == .thinking || state == .speaking || state == .searching {
                interruption = Interruption(from: state)
                Self.tell(["pause": true])
            }
            state = .hearing
            lastWords = ""; wordsAt = Date()
            let s = RealtimeSession(key: key)
            s.start()
            for c in before { s.sendAudio(c) }
            s.sendAudio(pcm)
            uttered = Double(before.reduce(pcm.count) { $0 + $1.count }) / 48000
            sentSeconds += uttered
            before = []
            speech = s
        case .ended:
            log("conversation: pause after \(detector.summary)")
            detector.thisIsTheRoom()
            if interruption != nil { settle() } else { finishTurn() }
        case nil:
            if state == .hearing, let s = speech {
                s.sendAudio(pcm)
                sentSeconds += Double(pcm.count) / 48000
                uttered += Double(pcm.count) / 48000
                let words = s.textsNow().delta
                if words != lastWords { lastWords = words; wordsAt = Date() }
                if interruption != nil, meant(words) { interrupt() }
                TalkBubble.shared.words((said() + " " + words).trimmingCharacters(in: .whitespaces))
                // Too loud a room for a pause to show: the words tell. They come
                // about once a second.
                let still = -wordsAt.timeIntervalSinceNow
                if still > (words.isEmpty ? (interruption != nil ? 2 : 4) : 2.2) {
                    log("conversation: no new words for \(String(format: "%.1f", still))s, \(detector.summary)")
                    detector.thisIsTheRoom()
                    if interruption != nil { settle() } else { finishTurn() }
                }
            } else {
                before.append(pcm)
                if before.count > 6 { before.removeFirst() }
            }
        }
    }

    // ── Interrupting an answer ──

    private static func words(_ s: String) -> [String] {
        s.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
    }
    private static let nods: Set<String> = ["угу", "ага", "мм", "ммм", "м", "мгм", "хм", "э", "эм", "а", "ну", "да", "так", "ок", "окей",
                                            "понятно", "ясно", "хорошо", "uh", "huh", "mm", "hmm", "yeah", "ok", "okay"]
    /// Only "stop" or "wait": nothing for Claude to answer.
    private static let halts: Set<String> = ["стоп", "хватит", "подожди", "погоди", "подождите", "остановись", "тихо", "всё", "все",
                                             "спасибо", "stop", "wait", "enough"]
    private static func onlyHalts(_ s: String) -> Bool {
        let w = words(s)
        return w.contains { halts.contains($0) } && w.allSatisfy { halts.contains($0) || nods.contains($0) }
    }
    /// Whether these words are the user wanting to say something: more than a nod,
    /// and not the answer itself, coming back from a loudspeaker.
    private func meant(_ text: String) -> Bool {
        let w = Self.words(text)
        guard w.contains(where: { !Self.nods.contains($0) }) else { return false }
        // By their beginnings: the endings of Russian words are often misheard.
        let own = Set(Self.words(saying).map { $0.prefix(4) })
        let new = w.filter { !own.contains($0.prefix(4)) }.count
        return w.count <= 2 ? new == w.count : new * 2 >= w.count
    }
    /// It is a new question: the answer is over. Before there was an answer, it
    /// is more of the same question.
    private func interrupt() {
        let more = interruption?.from == .thinking
        interruption = nil
        if more {
            turn += 1
            Self.tell(["stop": true])
            TalkBubble.shared.set(.listening, said())
            log("conversation: went on talking — added to the question")
            return
        }
        interrupted = true
        turn += 1
        parts = []; question += 1
        Self.tell(["stop": true])
        TalkBubble.shared.set(.listening, "")
        log("conversation: the answer was interrupted")
    }
    /// The talking stopped before it was clear what it was.
    private func settle() {
        guard let s = speech else { goOn(); return }
        speech = nil
        detector.rearm(); before = []
        if let i = interruption { state = i.from }       // deaf until this is decided
        s.commit()
        let t = turn, seconds = uttered
        DispatchQueue.global(qos: .userInitiated).async {
            let began = Date()
            while -began.timeIntervalSinceNow < (s.fellBack ? 6 : 2), !s.sawRejectedCommit() {
                let c = s.segmentCounts()
                if c.committed > 0 && c.completed >= c.committed { break }
                usleep(20_000)
            }
            let text = s.finalText().trimmingCharacters(in: .whitespacesAndNewlines), viaBackup = !s.onInworld
            s.close()
            self.q.async {
                if viaBackup { self.backupSeconds += seconds }
                guard t == self.turn, self.interruption != nil else { return }
                if self.meant(text) {
                    self.interrupt()
                    self.parts.append(text)
                    self.detector.wasSpeech()
                    self.state = .thinking
                    self.asked = false
                    self.askIfReady()
                } else {
                    log("conversation: not an interruption (\(text.count) chars) — going on")
                    self.goOn()
                }
            }
        }
    }
    private func goOn() {
        guard let i = interruption else { return }
        interruption = nil
        detector.rearm(); before = []
        if i.done { listen(); return }
        state = i.from
        if state == .thinking && !asked { askIfReady(); return }
        Self.tell(["pause": false])
    }
    private static let orders = DispatchQueue(label: "echo.conversation.orders")     // kept in order
    private static func tell(_ body: [String: Any]) {
        orders.async { if let h = connect(wait: 0) { request(body, on: h) } }
    }

    /// The question so far.
    private func said() -> String {
        parts.compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " ")
    }

    /// The speaker paused: get the exact words, then ask.
    private func finishTurn() {
        guard let s = speech else { listen(); return }
        speech = nil
        state = .thinking
        detector.rearm()
        before = []
        TalkBubble.shared.set(.thinking, (said() + " " + s.textsNow().delta).trimmingCharacters(in: .whitespaces))
        s.commit()
        let at = parts.count, mine = question, seconds = uttered
        asked = false
        parts.append(nil)
        DispatchQueue.global(qos: .userInitiated).async {
            let began = Date()
            while -began.timeIntervalSinceNow < (s.fellBack ? 6 : 4) {
                let c = s.segmentCounts()
                if s.sawRejectedCommit() || (c.committed > 0 && c.completed >= c.committed) { break }
                usleep(20_000)
            }
            let text = s.finalText().trimmingCharacters(in: .whitespacesAndNewlines)
            let viaBackup = !s.onInworld
            s.close()
            self.q.async {
                if viaBackup { self.backupSeconds += seconds }
                guard mine == self.question else { return }
                self.parts[at] = text
                if !text.isEmpty { self.detector.wasSpeech() }
                self.askIfReady()
            }
        }
    }

    /// Ask once the speaker has paused and every piece is transcribed.
    private func askIfReady() {
        guard state == .thinking, !parts.contains(where: { $0 == nil }) else { return }
        let text = said()
        if text.filter({ $0.isLetter || $0.isNumber }).count < 2 {   // a cough, a door
            log("conversation: a sound, no words")
            if ending { finish("Globe was pressed") } else { listen(afterWords: false) }
            return
        }
        if interrupted, !ending, Self.onlyHalts(text) {
            log("conversation: told to stop — listening")
            listen()
            return
        }
        TalkBubble.shared.set(.thinking, text)
        // No closing punctuation: the transcriber heard a sentence break off.
        let brokenOff = !ending && !(text.last.map { ".!?…".contains($0) } ?? true)
        // Inworld ends even half a sentence with a full stop. So after one, Claude
        // begins at once but isn't heard before this, and talking on still counts.
        let hold = !ending && !brokenOff && text.last == "." ? 1.2 : 0
        let t = turn
        q.asyncAfter(deadline: .now() + (brokenOff ? 1.5 : 0)) {
            guard t == self.turn, self.state == .thinking, !self.asked else { return }
            self.asked = true
            log("conversation: question, \(text.count) chars in \(self.parts.count) part(s)\(brokenOff ? ", waited for more" : "")")
            let more = self.parts.count > 1
            DispatchQueue.global(qos: .userInitiated).async { self.ask(text, hold: hold, more: more, turn: t) }
        }
    }

    /// The silence that ends the conversation counts from the last words: a noise
    /// doesn't start it over.
    private func listen(afterWords: Bool = true) {
        detector.rearm()
        before = []
        parts = []; question += 1
        if afterWords { lastSpeech = Date() }
        state = .listening
        TalkBubble.shared.set(.listening, typing.isEmpty ? Self.hint : typing)
    }

    // ── talk.py ──
    private static let socketPath =
        NSString(string: "~/Library/Application Support/Echo/talk.sock").expandingTildeInPath

    private static func connect(wait: TimeInterval) -> FileHandle? {
        let deadline = Date().addingTimeInterval(wait)
        repeat {
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            var one: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            var a = sockaddr_un()
            a.sun_family = sa_family_t(AF_UNIX)
            withUnsafeMutableBytes(of: &a.sun_path) { p in
                p.copyBytes(from: Array(socketPath.utf8).prefix(p.count - 1))
            }
            let ok = withUnsafePointer(to: &a) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            if ok == 0 { return FileHandle(fileDescriptor: fd, closeOnDealloc: true) }
            close(fd)
            usleep(100_000)
        } while Date() < deadline
        return nil
    }
    private static func request(_ body: [String: Any], on h: FileHandle) {
        guard var d = try? JSONSerialization.data(withJSONObject: body) else { return }
        d.append(10)
        try? h.write(contentsOf: d)
    }

    private func ask(_ text: String, hold: Double, more: Bool, turn t: Int) {
        q.async { if t == self.turn { self.saying = ""; self.interrupted = false } }
        Self.orders.sync {}                  // a stop meant for the last answer goes first
        guard let h = Self.connect(wait: 6) else {
            q.async { self.fail("Claude's process isn't running. Press Globe + C to try again.", turn: t) }
            return
        }
        Self.request(["ask": text, "hold": hold, "more": more], on: h)
        var pending = Data()
        while true {
            let d = h.availableData
            if d.isEmpty { break }
            pending.append(d)
            while let nl = pending.firstIndex(of: 10) {
                let line = String(data: pending[pending.startIndex..<nl], encoding: .utf8) ?? ""
                pending = Data(pending[(nl + 1)...])
                if line == "SPEAKING" {
                    q.async {
                        guard t == self.turn else { return }
                        if self.interruption != nil {
                            self.interruption?.from = .speaking
                            Self.tell(["pause": true])       // it began after the first one
                            return
                        }
                        if self.state != .speaking { self.detector.rearm(); self.before = [] }
                        self.state = .speaking
                        TalkBubble.shared.set(.speaking, Self.hint)
                    }
                } else if line.hasPrefix("SAYS ") {
                    q.async { if t == self.turn { self.saying += " " + line.dropFirst(5) } }
                } else if line.hasPrefix("TYPING ") {
                    let mode = String(line.dropFirst(7))
                    q.async {
                        self.typing = mode == "off" ? "" : mode
                    }
                } else if line.hasPrefix("SEARCHING") {
                    q.async {
                        guard t == self.turn else { return }
                        if self.interruption != nil { self.interruption?.from = .searching; return }
                        self.state = .searching
                        TalkBubble.shared.set(.searching, line.hasSuffix("web") ? "On the web" : line.hasSuffix("mac") ? "Working on your Mac" : "Looking through your past chats")
                    }
                } else if line == "BYE" {
                    q.async {
                        guard t == self.turn else { return }
                        if self.interruption != nil { self.interruption?.done = true; return }
                        self.finish("told to disconnect")
                    }
                    return
                } else if line == "DONE" {
                    // The room keeps the last word for a moment.
                    q.asyncAfter(deadline: .now() + 0.3) {
                        guard t == self.turn else { return }
                        if self.interruption != nil { self.interruption?.done = true; return }
                        if self.ending { self.finish("Globe was pressed") } else { self.listen() }
                    }
                    return
                } else if line.hasPrefix("ERROR") {
                    q.async { self.fail(String(line.dropFirst(6)), turn: t) }
                    return
                }
            }
        }
        q.async { self.fail("Claude's process stopped.", turn: t) }
    }

    // ── Ending ──

    /// Globe during a conversation. Mid-sentence, that sentence is still
    /// answered; otherwise everything stops at once.
    func globePressed() {
        unlink(conversationEndPath)
        q.async {
            if self.state == .hearing, self.interruption == nil {
                self.ending = true
                detachHold()
                self.finishTurn()
            } else { self.finish("Globe was pressed") }
        }
    }
    func end(why: String) { q.async { self.finish(why) } }

    private func stop() {
        turn += 1
        question += 1
        interruption = nil
        state = .off
        detachHold()
        OtherSound.shared.restore()
        speech?.close(); speech = nil
        lastGlobePress = Date()              // the ready window counts from here
        setActive(false)
        setOwnMicrophone(nil)
        Chime.play(Chime.end)
        // Then the usual microphone again: changing it interrupts the headphones' sound.
        micStaysUntil = Date() + Chime.seconds
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + Chime.seconds) { maintainMic() }
        Self.tell(["stop": true, "heard": sentSeconds, "backup": backupSeconds])
    }
    private func finish(_ why: String) {
        guard state != .off else { return }
        stop()
        TalkBubble.shared.hide()
        log("conversation: off — \(why). \(String(format: "%.0f", sentSeconds))s of speech was sent for transcription")
    }
    private func fail(_ why: String, turn t: Int) {
        guard t == turn, state != .off else { return }
        stop()
        log("conversation: failed — \(why)")
        TalkBubble.shared.set(.failed, why)
        let shown = turn
        q.asyncAfter(deadline: .now() + 6) { if shown == self.turn { TalkBubble.shared.hide() } }
    }

    /// About once a second from the poll loop.
    func check() {
        guard isActive else { return }
        q.async {
            // A noise may be going on; if it is speech, words show within seconds.
            let noise = self.state == .hearing && self.interruption == nil && self.said().isEmpty
                && !self.lastWords.contains(where: { $0.isLetter })
            guard self.state == .listening || noise else { return }
            if -self.lastSpeech.timeIntervalSinceNow > Self.quietLimit + (noise ? 3 : 0) { self.finish("\(Int(Self.quietLimit))s of silence") }
            else if -self.lastChunk.timeIntervalSinceNow > 8 { self.fail("The microphone isn't delivering sound.", turn: self.turn) }
        }
    }
}

/// Globe + C arrived during a hold: that hold is no dictation. Closed as if it
/// had been a tap, which also sends on a dictation it had taken back.
var holdBecameTalk = false
func startConversation() {
    holdBecameTalk = true
    stopRecording()
    holdBecameTalk = false
    Conversation.shared.begin(key: apiKey)
}

/// The play button of the headphones starts a conversation, and ends it.
///
/// macOS sends that press to the app that last played something, so Echo poses as
/// that app while headphones are in use, and takes the place back when another app
/// gets it. Always as "paused" while idle: the headphones then send Play for a
/// press, and Pause mostly when they are taken out of the ears.
///
/// A keyboard's play key arrives as a toggle instead. That one, and next and
/// previous, are handed on to the app whose place this is.
final class HeadphoneButton {
    static let shared = HeadphoneButton()
    static let settingPath = NSString(string: "~/Library/Application Support/Echo/headphone_button").expandingTildeInPath
    private var holding = false, connected = false, ownUntil = Date.distantPast, awayUntil = Date.distantPast
    private var lastPress = Date.distantPast, since = Date.distantPast
    private var retakes: [Date] = []
    private var timer: Timer?, muteNote: Any?
    var talk: () -> Void = {}
    private let info = MPNowPlayingInfoCenter.default()
    private typealias Send = @convention(c) (UInt32, CFDictionary?) -> Bool
    private let send: Send? = {
        guard let h = dlopen("/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote", RTLD_LAZY),
              let f = dlsym(h, "MRMediaRemoteSendCommand") else { return nil }
        return unsafeBitCast(f, to: Send.self)
    }()

    /// On the main thread, once.
    func start() {
        var token: Int32 = 0
        notify_register_dispatch("com.apple.MediaRemote.activePlayerPathDidChange", &token, .main) { _ in
            guard self.holding, Date() > self.ownUntil, Date() > self.awayUntil else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { self.retake() }
        }
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in self.look() }
        watchMute()
    }
    private var wanted: Bool {
        let raw = (try? String(contentsOfFile: Self.settingPath, encoding: .utf8)) ?? ""
        return raw.trimmingCharacters(in: .whitespacesAndNewlines) != "0" && headphonesInUse()
    }
    private func look() {
        let want = wanted
        if want && !holding && Date() > awayUntil {
            holding = true
            take()
            if !connected { connected = true; since = Date(); log("headphone button: Echo's") }
        } else if !want && connected {
            holding = false; connected = false
            release()
            log("headphone button: given back")
        }
    }
    private var commands: [(MPRemoteCommand, () -> Void)] {
        let c = MPRemoteCommandCenter.shared()
        return [(c.playCommand, { self.pressed("Play") }), (c.pauseCommand, { self.pressed("Pause") }),
                (c.togglePlayPauseCommand, { self.handOn(2) }),
                (c.nextTrackCommand, { self.handOn(4) }), (c.previousTrackCommand, { self.handOn(5) })]
    }
    private var listening = false
    private func take() {
        if !listening {
            listening = true
            for (cmd, act) in commands {
                cmd.isEnabled = true
                cmd.addTarget { _ in DispatchQueue.main.async(execute: act); return .success }
            }
        }
        ownUntil = Date() + 1.5
        info.nowPlayingInfo = [MPMediaItemPropertyTitle: "Talk to Claude", MPMediaItemPropertyArtist: "Echo"]
        info.playbackState = .playing                    // this is what wins the place
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { self.show() }
    }
    /// Two apps that both insist would trade the place forever.
    private func retake() {
        guard holding, Date() > awayUntil else { return }
        retakes = retakes.filter { -$0.timeIntervalSinceNow < 60 } + [Date()]
        if retakes.count > 8 {
            awayUntil = Date() + 60; holding = false
            release()
            log("headphone button: another app keeps taking it — trying again in a minute")
            return
        }
        take()
    }
    /// Without commands an app can't have the place; clearing the info isn't enough.
    private func release() {
        for (cmd, _) in commands { cmd.removeTarget(nil); cmd.isEnabled = false }
        listening = false
        info.nowPlayingInfo = nil
        info.playbackState = .stopped
    }
    /// Playing during a conversation, so that a press, or taking them out, is a Pause.
    private func show() {
        guard holding else { return }
        info.playbackState = Conversation.shared.isActive ? .playing : .paused
    }
    /// With their microphone in use, AirPods send a press as "mute" instead.
    /// macOS only sends it to an app that also listens for the notification, see the end.
    private func watchMute() {
        try? AVAudioApplication.shared.setInputMuteStateChangeHandler { muted in
            guard muted else { return true }                 // undone, below
            DispatchQueue.main.async {
                self.pressed("Mute")
                do { try AVAudioApplication.shared.setInputMuted(false) }
                catch { log("headphone button: could not unmute — \(error)") }
            }
            return true
        }
        // Only counts once the handler above has set the audio application up.
        muteNote = NotificationCenter.default.addObserver(forName: AVAudioApplication.inputMuteStateChangeNotification,
                                                          object: nil, queue: .main) { _ in }
    }
    func conversationChanged() {
        DispatchQueue.main.async { self.ownUntil = max(self.ownUntil, Date() + 1); self.show() }
    }

    private func pressed(_ what: String) {
        guard holding, -lastPress.timeIntervalSinceNow > 0.7 else { return }
        lastPress = Date()
        if Conversation.shared.isActive {
            log("headphone button: \(what) — ends the conversation")
            Conversation.shared.end(why: "the headphone button was pressed")
            return
        }
        // Some send Play by themselves on connecting.
        guard -since.timeIntervalSinceNow > 3 else { log("headphone button: \(what) right after connecting — ignored"); return }
        if what == "Mute" { return }                     // only ever ends one
        if what == "Play" { begin(what); return }
        // Out of the ears, the sound moves elsewhere in a moment.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
            if headphonesInUse() { self.begin(what) } else { log("headphone button: Pause, headphones gone — ignored") }
        }
    }
    private func begin(_ what: String) {
        stateLock.lock(); let busy = isRecording; stateLock.unlock()
        guard !busy, !Conversation.shared.isActive else { return }
        log("headphone button: \(what) — starts a conversation")
        DispatchQueue.global(qos: .userInitiated).async { self.talk() }
    }
    private func handOn(_ command: UInt32) {
        guard holding else { return }
        awayUntil = Date() + 2
        holding = false                                  // look() takes it back
        release()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            let ok = self.send?(command, nil) ?? false
            log("headphone button: command \(command) handed on\(ok ? "" : " — failed")")
        }
    }
}

// Left by a recorder that died mid-conversation; the listener would keep
// treating Globe as "end it".
unlink(conversationPath); unlink(conversationEndPath)

let pollThread = Thread {
    log("poll thread running")
    var recording = false
    var ticks = 0
    while true {
        ticks += 1
        if Conversation.shared.isActive {
            if FileManager.default.fileExists(atPath: conversationEndPath) { Conversation.shared.globePressed() }
            if ticks % 20 == 0 { Conversation.shared.check() }
        } else if recording,
                  let at = (try? FileManager.default.attributesOfItem(atPath: talkFlagPath))?[.modificationDate] as? Date,
                  at >= recordingStartedAt.addingTimeInterval(-0.2) {
            stateLock.lock(); let live = isRecording; stateLock.unlock()
            if live { startConversation() }
        }
        let want = FileManager.default.fileExists(atPath: startFlag)
        if want && !recording {
            recording = true
            startRecording()
        } else if !want && recording {
            recording = false
            stopRecording()
        }
        usleep(50_000)   // 50ms → ≤50ms hotkey latency
    }
}
_ = goClick
_ = (Chime.start.count, Chime.end.count)
askForMicrophone()
pollThread.qualityOfService = .userInteractive
pollThread.start()

let micThread = Thread {
    sleep(2)
    while true {
        sleep(1)
        maintainMic()
    }
}
// (The 40s "freeze" once blamed on .utility here was an unanswered microphone
// permission prompt — see askForMicrophone.)
micThread.qualityOfService = .userInteractive
micThread.start()

// ── Graceful shutdown ────────────────────────────────────────────────────────
for sig in [SIGTERM, SIGINT, SIGHUP] {
    let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
    src.setEventHandler {
        try? FileManager.default.removeItem(atPath: startFlag)
        exit(0)
    }
    src.resume()
    signal(sig, SIG_IGN)
}

log("record_realtime daemon started")
// A real NSApplication run loop, needed to draw the live HUD. Safe now that the
// flag polling lives on its own thread — an earlier main-run-loop Timer was
// what silently never fired. .accessory = no dock icon, no menu bar.
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
HeadphoneButton.shared.talk = { Conversation.shared.beginOnHeadphones(key: apiKey) }
HeadphoneButton.shared.start()
app.run()
