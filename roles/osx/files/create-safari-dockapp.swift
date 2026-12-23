#!/usr/bin/env swift
// Automates macOS Safari's "File -> Add to Dock..." using semantic UI elements
// (no hardcoded XY coordinates) and handles first-launch extension prompts:
//   - Closes Ghostery's "Welcome to Ghostery" onboarding window once loaded
//     (Ghostery persists onboarding=true on load, so closing prevents future prompts)
//   - Clicks "Always Allow" on any Safari extension permission sheets/dialogs
//
// Usage:
//   create-safari-dockapp.swift <app-name> <url> [--dismiss-only] [--keep-open]

import AppKit
import ApplicationServices
import Foundation

func fail(_ message: String) -> Never {
    fputs("ERROR: \(message)\n", stderr)
    exit(1)
}

func runProcess(_ launchPath: String, _ arguments: [String], stdin: String? = nil) -> (status: Int32, stdout: String, stderr: String) {
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: launchPath)
    proc.arguments = arguments

    let outPipe = Pipe()
    let errPipe = Pipe()
    proc.standardOutput = outPipe
    proc.standardError = errPipe

    if let input = stdin {
        let inPipe = Pipe()
        proc.standardInput = inPipe
        do {
            try proc.run()
        } catch {
            return (127, "", "Failed to launch \(launchPath): \(error)")
        }
        if let data = input.data(using: .utf8) {
            inPipe.fileHandleForWriting.write(data)
        }
        inPipe.fileHandleForWriting.closeFile()
    } else {
        do {
            try proc.run()
        } catch {
            return (127, "", "Failed to launch \(launchPath): \(error)")
        }
    }

    let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
    let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
    proc.waitUntilExit()

    let stdout = String(data: outData, encoding: .utf8) ?? ""
    let stderr = String(data: errData, encoding: .utf8) ?? ""
    return (proc.terminationStatus, stdout, stderr)
}

// MARK: - Argument parsing

var positional: [String] = []
var dismissOnly = false
var keepOpen = false

for arg in CommandLine.arguments.dropFirst() {
    switch arg {
    case "--dismiss-only":
        dismissOnly = true
    case "--keep-open":
        keepOpen = true
    case "-h", "--help":
        print("Usage: create-safari-dockapp.swift <app-name> <url> [--dismiss-only] [--keep-open]")
        exit(0)
    default:
        positional.append(arg)
    }
}

guard positional.count == 2 else {
    fail("Expected <app-name> <url>. Got \(positional.count) positional arguments.")
}

let appName = positional[0].trimmingCharacters(in: .whitespacesAndNewlines)
let appURL = positional[1].trimmingCharacters(in: .whitespacesAndNewlines)

guard !appName.isEmpty, !appName.contains("/") else {
    fail("Invalid app name: '\(appName)'")
}
guard appURL.hasPrefix("http://") || appURL.hasPrefix("https://") else {
    fail("URL must start with http:// or https://: '\(appURL)'")
}

let homeDir = FileManager.default.homeDirectoryForCurrentUser.path
let appPath = "\(homeDir)/Applications/\(appName).app"
let infoPlistPath = "\(appPath)/Contents/Info.plist"

if !dismissOnly && FileManager.default.fileExists(atPath: appPath) {
    print("Already exists: \(appPath)")
    exit(0)
}
if dismissOnly && !FileManager.default.fileExists(atPath: infoPlistPath) {
    fail("--dismiss-only requested, but \(appPath) does not exist.")
}

// Fail fast before opening Safari if this terminal lacks Accessibility trust.
guard AXIsProcessTrusted() else {
    fail(
        "Accessibility permission is not active for this terminal. " +
        "Enable your terminal under System Settings -> Privacy & Security -> " +
        "Device Control and Data Access (Accessibility), and quit/relaunch the terminal " +
        "if it was updated since it started."
    )
}

// MARK: - Step 1: Drive Safari's File -> Add to Dock...

if !dismissOnly {
    let appleScript = #"""
    on run argv
        set appName to item 1 of argv
        set appURL to item 2 of argv
        set winId to missing value

        try
            tell application "Safari"
                activate
                make new document with properties {URL:appURL}
                set winId to id of front window
                -- Wait for the page to finish loading (generous for slow connections)
                repeat 90 times
                    try
                        set targetWin to first window whose id is winId
                        set tabURL to URL of current tab of targetWin
                        set tabName to name of current tab of targetWin
                        if tabURL is not missing value and tabURL starts with "http" and tabName is not "" and tabName is not "Start Page" and tabName does not contain "Untitled" then
                            exit repeat
                        end if
                    end try
                    delay 0.5
                end repeat
                -- Allow manifest & icon fetch to settle before opening the sheet
                delay 1.5
                try
                    set index of (first window whose id is winId) to 1
                end try
                activate
            end tell

            tell application "System Events"
                tell process "Safari"
                    set frontmost to true
                    set addItem to menu item "Add to Dock…" of menu 1 of menu bar item "File" of menu bar 1
                    set menuReady to false
                    repeat 20 times
                        if enabled of addItem then
                            set menuReady to true
                            exit repeat
                        end if
                        delay 0.5
                    end repeat
                    if not menuReady then error "Safari menu item 'Add to Dock…' never became enabled."

                    click addItem

                    set sheetReady to false
                    repeat 40 times
                        if exists sheet 1 of window 1 then
                            set sheetReady to true
                            exit repeat
                        end if
                        delay 0.25
                    end repeat
                    if not sheetReady then error "Safari 'Add to Dock' sheet did not appear."

                    tell sheet 1 of window 1
                        set elems to entire contents
                        set nameField to missing value
                        repeat with i from 1 to count of elems
                            set el to item i of elems
                            try
                                if (role of el) is "AXTextField" then
                                    set nameField to el
                                    exit repeat
                                end if
                            end try
                        end repeat
                        if nameField is missing value then error "Could not locate app name text field in Add to Dock sheet."

                        -- Type the desired app name and verify AppKit accepted it
                        set nameMatched to false
                        repeat 3 times
                            set value of attribute "AXFocused" of nameField to true
                            delay 0.2
                            keystroke "a" using command down
                            delay 0.1
                            keystroke appName
                            delay 0.3
                            try
                                if (value of nameField as text) is appName then
                                    set nameMatched to true
                                    exit repeat
                                end if
                            end try
                        end repeat
                        if not nameMatched then
                            try
                                click button "Cancel"
                            end try
                            error "Failed to set app name text field to '" & appName & "'."
                        end if

                        click button "Add"
                    end tell

                    repeat 40 times
                        if not (exists sheet 1 of window 1) then exit repeat
                        delay 0.25
                    end repeat
                end tell
            end tell
        on error errMsg number errNum
            if winId is not missing value then
                tell application "Safari"
                    try
                        close (first window whose id is winId)
                    end try
                end tell
            end if
            error errMsg number errNum
        end try

        if winId is not missing value then
            tell application "Safari"
                try
                    close (first window whose id is winId)
                end try
            end tell
        end if
    end run
    """#

    print("Creating Safari Dock app '\(appName)' for \(appURL)...")
    let res = runProcess("/usr/bin/osascript", ["-", appName, appURL], stdin: appleScript)
    if res.status != 0 {
        fail("Safari Add to Dock failed (exit \(res.status)): \(res.stderr.trimmingCharacters(in: .whitespacesAndNewlines))")
    }

    // Wait for the signed .app bundle to finish landing on disk.
    var bundleReady = false
    for _ in 0..<30 {
        if FileManager.default.fileExists(atPath: infoPlistPath) {
            let cs = runProcess("/usr/bin/codesign", ["--verify", appPath])
            if cs.status == 0 {
                bundleReady = true
                break
            }
        }
        Thread.sleep(forTimeInterval: 0.5)
    }
    guard bundleReady else {
        fail("Timed out waiting for signed bundle at \(appPath)")
    }
    print("Created and verified: \(appPath)")
}

// MARK: - Step 2: Launch once, close Ghostery onboarding, accept "Always Allow" sheets

guard
    let plist = NSDictionary(contentsOfFile: infoPlistPath),
    let bundleId = plist["CFBundleIdentifier"] as? String,
    !bundleId.isEmpty
else {
    fail("Could not read CFBundleIdentifier from \(infoPlistPath)")
}

func axAttr(_ el: AXUIElement, _ key: String) -> AnyObject? {
    var val: CFTypeRef?
    guard AXUIElementCopyAttributeValue(el, key as CFString, &val) == .success else { return nil }
    return val
}

func buttonLabel(_ el: AXUIElement) -> String {
    if let t = axAttr(el, kAXTitleAttribute) as? String, !t.isEmpty { return t }
    if let d = axAttr(el, kAXDescriptionAttribute) as? String, !d.isEmpty { return d }
    return ""
}

func collectButtons(_ root: AXUIElement, depth: Int = 0, into result: inout [AXUIElement]) {
    if depth > 14 { return }
    let role = axAttr(root, kAXRoleAttribute) as? String ?? ""
    if role == kAXButtonRole {
        result.append(root)
    }
    let children = (axAttr(root, kAXChildrenAttribute) as? [AXUIElement]) ?? []
    for child in children {
        collectButtons(child, depth: depth + 1, into: &result)
    }
}

func findAlwaysAllowButton(in container: AXUIElement) -> (AXUIElement, String)? {
    var buttons: [AXUIElement] = []
    collectButtons(container, into: &buttons)

    var best: (AXUIElement, String, Int)? = nil
    for btn in buttons {
        let label = buttonLabel(btn)
        let rank: Int
        if label == "Always Allow" {
            rank = 3
        } else if label.hasPrefix("Always Allow on This") || label.hasPrefix("Always Allow on “") {
            rank = 2
        } else if label.hasPrefix("Always Allow") {
            rank = 1
        } else {
            continue
        }
        if best == nil || rank > best!.2 {
            best = (btn, label, rank)
        }
    }
    return best.map { ($0.0, $0.1) }
}

print("Launching '\(appName)' (\(bundleId)) to clear first-launch prompts...")
let openRes = runProcess("/usr/bin/open", [appPath])
if openRes.status != 0 {
    fail("Failed to launch \(appPath): \(openRes.stderr.trimmingCharacters(in: .whitespacesAndNewlines))")
}

var runningApp: NSRunningApplication?
for _ in 0..<30 {
    if let found = NSRunningApplication.runningApplications(withBundleIdentifier: bundleId).first {
        runningApp = found
        break
    }
    Thread.sleep(forTimeInterval: 0.5)
}

guard let app = runningApp else {
    fail("Launched \(appPath), but no running process appeared for \(bundleId)")
}

let axApp = AXUIElementCreateApplication(app.processIdentifier)
let startTime = Date()
var firstWindowAt: Date? = nil
var lastActionAt: Date? = nil
var ghosterySeenAt: Date? = nil
var handledAnything = false

let maxWatchSeconds: TimeInterval = 25.0
let minNoPromptWait: TimeInterval = 6.0
let quietAfterAction: TimeInterval = 3.0
let ghosterySettleSeconds: TimeInterval = 1.0

while Date().timeIntervalSince(startTime) < maxWatchSeconds {
    if app.isTerminated { break }

    let windows = (axAttr(axApp, kAXWindowsAttribute) as? [AXUIElement]) ?? []
    if !windows.isEmpty && firstWindowAt == nil {
        firstWindowAt = Date()
    }

    var actedThisTick = false

    // 1. Click "Always Allow" on any native Safari extension sheet or dialog window.
    for win in windows {
        let sheets = (axAttr(win, "AXSheets") as? [AXUIElement]) ?? []
        for sheet in sheets {
            if let (btn, label) = findAlwaysAllowButton(in: sheet) {
                print("  Clicking sheet button: \(label)")
                AXUIElementPerformAction(btn, kAXPressAction as CFString)
                actedThisTick = true
                handledAnything = true
                lastActionAt = Date()
                break
            }
        }
        if actedThisTick { break }

        let subrole = axAttr(win, kAXSubroleAttribute) as? String ?? ""
        if subrole == "AXDialog" || subrole == "AXSystemDialog" {
            if let (btn, label) = findAlwaysAllowButton(in: win) {
                print("  Clicking dialog button: \(label)")
                AXUIElementPerformAction(btn, kAXPressAction as CFString)
                actedThisTick = true
                handledAnything = true
                lastActionAt = Date()
                break
            }
        }
    }

    if actedThisTick {
        Thread.sleep(forTimeInterval: 0.75)
        continue
    }

    // 2. Close Ghostery's onboarding window once it has had a moment to persist onboarding=true.
    var ghosteryWindow: AXUIElement? = nil
    if !appName.localizedCaseInsensitiveContains("Ghostery") {
        for win in windows {
            let title = axAttr(win, kAXTitleAttribute) as? String ?? ""
            if title.localizedCaseInsensitiveContains("Ghostery") {
                ghosteryWindow = win
                break
            }
        }
    }

    if let gWin = ghosteryWindow {
        if ghosterySeenAt == nil {
            ghosterySeenAt = Date()
            let title = axAttr(gWin, kAXTitleAttribute) as? String ?? "Ghostery"
            print("  Detected Ghostery onboarding window ('\(title)'); waiting briefly for it to persist state...")
        }
        if Date().timeIntervalSince(ghosterySeenAt!) >= ghosterySettleSeconds {
            if let closeObj = axAttr(gWin, kAXCloseButtonAttribute) {
                let closeBtn = closeObj as! AXUIElement
                print("  Closing Ghostery onboarding window.")
                AXUIElementPerformAction(closeBtn, kAXPressAction as CFString)
                ghosterySeenAt = nil
                handledAnything = true
                lastActionAt = Date()
                Thread.sleep(forTimeInterval: 0.75)
                continue
            }
        }
    } else {
        ghosterySeenAt = nil
    }

    // 3. Exit once things have settled with no Ghostery window or pending sheets.
    let now = Date()
    if ghosteryWindow == nil {
        if let acted = lastActionAt, now.timeIntervalSince(acted) >= quietAfterAction {
            break
        }
        if !handledAnything, let firstWin = firstWindowAt, now.timeIntervalSince(firstWin) >= minNoPromptWait {
            break
        }
    }

    Thread.sleep(forTimeInterval: 0.5)
}

if !keepOpen && !app.isTerminated {
    print("Closing '\(appName)' after first-launch setup.")
    app.terminate()
    for _ in 0..<10 {
        if app.isTerminated { break }
        Thread.sleep(forTimeInterval: 0.5)
    }
}

print("Done: \(appPath)")
