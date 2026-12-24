// globe_listener — the Globe (fn) key, without Karabiner-Elements.
//
// Karabiner used to own the Globe key for Echo. After a macOS update its
// virtual keyboard driver stopped loading ("virtual_hid_keyboard is not ready"),
// and Karabiner runs none of its rules without that driver, so dictation died
// with it. Nothing Echo needs from the key requires a driver: a session event
// tap sees the Globe press and release, and can swallow the keys it acts on.
//
// Same behavior as the Karabiner rules it replaces:
//   hold Globe          dictate (starts on key down, ends on release)
//   tap Globe           AI Rewrite — Tink, then Ctrl+Opt+Shift+Cmd+A, the
//                       shortcut of the "AI Rewrite Global" service
//   Globe + Space       switch the dictation language
//   Cmd + Globe         speak the selection
//   Globe + C           start a spoken conversation with Claude; the next press
//                       of Globe ends it. macOS uses Globe + C for Control
//                       Center; it never sees this C
//
// A mouse button can stand in for Globe when it is held. Its number (5 is
// usually a side button) goes in ~/Library/Application Support/Echo/mouse_button.
// A click with it is not Echo's: in Chrome it goes back a page, elsewhere it only
// ends a conversation, if one is on.
// It is read from the mouse itself, because mouse software such as SteerMouse
// takes extra buttons before an event tap sees them; that software should have the
// button set to do nothing, or its own action happens as well.
//
// The tap is an active one (it swallows Space while Globe is down, and Globe
// itself), so it needs Accessibility. Children it starts — dictate.py, the paste
// helper — are attributed to this app by TCC, so it also needs access to the
// repo folder when that is in ~/Documents.

import Cocoa
import ApplicationServices
import IOKit.hid

let logPath = "/tmp/globe_listener.log"
func log(_ s: String) {
    let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
    let line = "[\(f.string(from: Date()))] \(s)\n"
    if let h = FileHandle(forWritingAtPath: logPath) {
        h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); h.closeFile()
    } else {
        try? line.write(toFile: logPath, atomically: true, encoding: .utf8)
    }
}

let support = NSString(string: "~/Library/Application Support/Echo").expandingTildeInPath
/// Where the Python tools live. setup.sh records it; the default is where the
/// repo has always been cloned.
let repo: String = {
    let f = support + "/repo_dir"
    if let s = try? String(contentsOfFile: f, encoding: .utf8) {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if !t.isEmpty { return t }
    }
    return NSString(string: "~/Documents/context-helper").expandingTildeInPath
}()

let startFlag = "/tmp/rewrite_record_start"
// Karabiner's default to_if_alone timeout: a press held longer than this is not
// a tap, even with no other key in between.
let tapMaxSeconds = 1.0

func sh(_ command: String) {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/sh")
    p.arguments = ["-c", command]
    p.standardInput = FileHandle.nullDevice
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { log("could not run: \(command) — \(error)") }
}

func q(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'" }

// ── Actions ──────────────────────────────────────────────────────────────────
func startDictation() {
    FileManager.default.createFile(atPath: startFlag, contents: Data())
    // The frontmost app, as System Events names it — dictate.py reactivates it
    // by that name, so it must be the same name, not NSWorkspace's.
    sh("/usr/bin/osascript -e 'tell application \"System Events\" to return name of first process whose frontmost is true' > /tmp/rewrite_record_app.txt")
    sh("/usr/bin/python3 \(q(repo + "/dictate.py")) >> /tmp/dictate.err.log 2>&1")
}

func endDictation() {
    try? FileManager.default.removeItem(atPath: startFlag)
}

func rewrite() {
    sh("/usr/bin/afplay /System/Library/Sounds/Tink.aiff")
    let src = CGEventSource(stateID: .hidSystemState)
    let flags: CGEventFlags = [.maskControl, .maskAlternate, .maskShift, .maskCommand]
    for down in [true, false] {
        let e = CGEvent(keyboardEventSource: src, virtualKey: 0x00, keyDown: down)   // A
        e?.flags = flags
        e?.post(tap: .cghidEventTap)
    }
}

func toggleLanguage() { sh(q(support + "/bin/lang_toggle")) }
func speak() { sh("/usr/bin/python3 \(q(repo + "/speak.py"))") }

// ── The key ──────────────────────────────────────────────────────────────────
let kVKFunction: Int64 = 63
let kVKSpace: Int64 = 49
let kVKC: Int64 = 8
let talkFlag = "/tmp/rewrite_talk"      // read by the recorder and dictate.py
// Only right after Globe goes down: later, C would throw away a dictation that is
// already being spoken.
let talkWindowSeconds = 2.5
let conversationFile = "/tmp/rewrite_conversation"         // exists while one is on
let conversationEnd = "/tmp/rewrite_conversation_end"
var endingConversation = false

var globeDown = false
var downAt = Date()
var alone = true
var speakMode = false
var swallowSpaceUp = false
var swallowCUp = false
var tap: CFMachPort?

/// Globe, or the mouse button standing in for it. Whichever went down first owns
/// the press; the other is ignored until it is up.
enum Source: String { case globe = "Globe", mouse = "Mouse button" }
var source = Source.globe

func pressed(_ from: Source, command: Bool) {
    guard !globeDown else { return }
    globeDown = true
    source = from
    downAt = Date()
    alone = true
    speakMode = command
    if FileManager.default.fileExists(atPath: conversationFile) {
        // This press only ends the conversation: no dictation, no rewrite.
        endingConversation = true
        FileManager.default.createFile(atPath: conversationEnd, contents: Data())
        log("\(from.rawValue) → end the conversation")
        return
    }
    if speakMode { speak(); log("Cmd+\(from.rawValue) → speak") }
    else { startDictation(); log("\(from.rawValue) down → dictation start") }
}

func released(_ from: Source) {
    guard globeDown, source == from else { return }
    globeDown = false
    if endingConversation { endingConversation = false; return }
    if speakMode { return }
    endDictation()
    let held = -downAt.timeIntervalSinceNow
    if from == .globe && alone && held < tapMaxSeconds { rewrite(); log(String(format: "\(from.rawValue) tap (%.2fs) → rewrite", held)) }
    else { log(String(format: "\(from.rawValue) up after %.2fs", held)) }
}

// ── The mouse button ─────────────────────────────────────────────────────────
let mouseButton: Int? = {
    let raw = try? String(contentsOfFile: support + "/mouse_button", encoding: .utf8)
    guard let n = Int((raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)), n >= 3 else { return nil }
    return n                                  // never left or right
}()
var hid: IOHIDManager?

/// Shorter than this is a click. Nothing is started before it is over, so a click
/// does not open the microphone; the recorder has the last 0.4s from before the
/// start when the microphone is kept ready.
let clickSeconds = 0.2
var mouseWait: Timer?

func mouseDown(command: Bool) {
    mouseWait?.invalidate(); mouseWait = nil
    if command { pressed(.mouse, command: true); return }
    let t = Timer(timeInterval: clickSeconds, repeats: false) { _ in
        mouseWait = nil
        pressed(.mouse, command: false)
    }
    mouseWait = t
    RunLoop.main.add(t, forMode: .common)
}

func mouseUp() {
    guard let t = mouseWait else { released(.mouse); return }
    t.invalidate(); mouseWait = nil
    guard !globeDown else { return }
    if NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.google.Chrome" {
        goBack()
        log("Mouse button click → back in Chrome")
    } else if FileManager.default.fileExists(atPath: conversationFile) {
        FileManager.default.createFile(atPath: conversationEnd, contents: Data())
        log("Mouse button click → end the conversation")
    }
}

/// Cmd+[
func goBack() {
    let src = CGEventSource(stateID: .hidSystemState)
    for (key, down) in [(0x37, true), (0x21, true), (0x21, false), (0x37, false)] as [(CGKeyCode, Bool)] {
        let e = CGEvent(keyboardEventSource: src, virtualKey: key, keyDown: down)
        e?.flags = key == 0x37 && !down ? [] : .maskCommand
        e?.post(tap: .cghidEventTap)
        usleep(8_000)
    }
}

func watchMouse(_ button: Int) {
    let m = IOHIDManagerCreate(kCFAllocatorDefault, 0)
    IOHIDManagerSetDeviceMatching(m, [kIOHIDDeviceUsagePageKey: 1, kIOHIDDeviceUsageKey: 2] as CFDictionary)
    IOHIDManagerSetInputValueMatching(m, [kIOHIDElementUsagePageKey: 9, kIOHIDElementUsageKey: button] as CFDictionary)
    IOHIDManagerRegisterInputValueCallback(m, { _, _, _, value in
        if IOHIDValueGetIntegerValue(value) != 0 {
            mouseDown(command: CGEventSource.flagsState(.combinedSessionState).contains(.maskCommand))
        } else { mouseUp() }
    }, nil)
    // Unplugged, or its battery died, while held: that is a release.
    IOHIDManagerRegisterDeviceRemovalCallback(m, { _, _, _, _ in mouseWait?.invalidate(); mouseWait = nil; released(.mouse) }, nil)
    IOHIDManagerScheduleWithRunLoop(m, CFRunLoopGetMain(), CFRunLoopMode.commonModes.rawValue)
    let r = IOHIDManagerOpen(m, 0)
    hid = m
    log(r == 0 ? "mouse button \(button) works as Globe when held" : String(format: "mouse button: cannot read the mouse (0x%x)", r))
}

func handle(_ type: CGEventType, _ event: CGEvent) -> Unmanaged<CGEvent>? {
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        log("event tap was disabled (\(type.rawValue)) — re-enabling")
        if let t = tap { CGEvent.tapEnable(tap: t, enable: true) }
        return Unmanaged.passUnretained(event)
    }
    let code = event.getIntegerValueField(.keyboardEventKeycode)

    if type == .flagsChanged && code == kVKFunction {
        if event.flags.contains(.maskSecondaryFn) { pressed(.globe, command: event.flags.contains(.maskCommand)) }
        else { released(.globe) }
        // Swallowed, as under Karabiner: macOS never sees Globe itself, so its
        // own Globe action (emoji, input source, dictation) does not fire too.
        return nil
    }
    // The stand-in button, when no mouse software takes it: handled from the
    // mouse, so its usual action (such as Back) must not happen too.
    if (type == .otherMouseDown || type == .otherMouseUp), let b = mouseButton,
       event.getIntegerValueField(.mouseEventButtonNumber) == Int64(b - 1) {
        return nil
    }

    if type == .keyDown && globeDown {
        alone = false
        if code == kVKSpace && !speakMode {
            if event.getIntegerValueField(.keyboardEventAutorepeat) == 0 {
                toggleLanguage(); log("Globe + Space → language")
            }
            swallowSpaceUp = true
            return nil
        }
        if code == kVKC && !speakMode {
            if endingConversation { swallowCUp = true; return nil }
            if event.getIntegerValueField(.keyboardEventAutorepeat) == 0 {
                let held = -downAt.timeIntervalSinceNow
                if held < talkWindowSeconds {
                    FileManager.default.createFile(atPath: talkFlag, contents: Data())
                    log("Globe + C → conversation with Claude")
                } else { log(String(format: "C pressed %.1fs into the hold — ignored", held)) }
            }
            swallowCUp = true
            return nil
        }
    }
    if type == .keyUp && code == kVKSpace && swallowSpaceUp {
        swallowSpaceUp = false
        return nil
    }
    if type == .keyUp && code == kVKC && swallowCUp {
        swallowCUp = false
        return nil
    }
    // A click while held also means it was not a tap.
    if globeDown && (type == .leftMouseDown || type == .rightMouseDown || type == .otherMouseDown) {
        alone = false
    }
    return Unmanaged.passUnretained(event)
}

func installTap() -> Bool {
    let types: [CGEventType] = [.flagsChanged, .keyDown, .keyUp, .leftMouseDown, .rightMouseDown, .otherMouseDown, .otherMouseUp]
    let mask = types.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << $1.rawValue) }
    guard let t = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap,
                                    options: .defaultTap, eventsOfInterest: mask,
                                    callback: { _, type, event, _ in handle(type, event) },
                                    userInfo: nil) else { return false }
    tap = t
    let src = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, t, 0)
    CFRunLoopAddSource(CFRunLoopGetCurrent(), src, .commonModes)
    CGEvent.tapEnable(tap: t, enable: true)
    return true
}

// ── Start ────────────────────────────────────────────────────────────────────
let app = NSApplication.shared
app.setActivationPolicy(.prohibited)
log("globe_listener started (repo: \(repo))")

// Touch the repo once now, so a folder-access prompt (if any) appears at login
// rather than on the first dictation — and is answered for this app, which is
// what its children are checked against.
if FileManager.default.isReadableFile(atPath: repo + "/dictate.py"),
   (try? Data(contentsOf: URL(fileURLWithPath: repo + "/dictate.py"))) != nil {
    log("repo readable")
} else {
    log("repo NOT readable — dictate.py will fail to start; allow folder access for Echo Globe")
}

// The recorder asks for the conversation process here rather than starting it
// itself: what this app starts may type into other apps, and read the repo.
let talkStart = "/tmp/rewrite_talk_start"
Timer.scheduledTimer(withTimeInterval: 0.15, repeats: true) { _ in
    guard unlink(talkStart) == 0 else { return }
    sh("cd \(q(repo)) && /usr/bin/python3 -c 'import talk; talk.start()'")
    log("conversation process asked for")
}

if let b = mouseButton { watchMouse(b) }

if !installTap() {
    log("no event tap — asking for Accessibility")
    let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
    _ = AXIsProcessTrustedWithOptions(opts)
    // Retry until granted; launchd keeps this process alive meanwhile.
    Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { t in
        if installTap() { log("event tap installed"); t.invalidate() }
    }
} else {
    log("event tap installed")
}
app.run()
