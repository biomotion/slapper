// KeepAwakeScript.swift — pure command-line pieces of Keep Awake With Lid Closed: the guard-mode argument list,
// POSIX shell quoting, AppleScript string escaping, the two admin scripts and osascript result parsing.
//
// Quoting has two layers. The guard command line is built word by word with POSIX single quotes (`'` → `'\''`),
// so spaces, `"`, `$`, backticks and `\` in a path stay literal for /bin/sh. That shell text is then put into an
// AppleScript string literal (`\` → `\\`, `"` → `\"`). osascript itself is started with an argv array (no outer
// shell). Control characters and line breaks are refused: no real path needs them and AppleScript would not keep
// them literally.
import Darwin
import Foundation

/// Guard-mode command line: `<exe> --slapper-keepawake-guard <app pid> [<fifo> [<state> [<log>]]]`.
/// "-" (or a missing argument) means "none". Paths must be absolute, without `..` components, NUL or line breaks.
struct KeepAwakeGuardArguments: Equatable {
    var appPID: pid_t
    var fifoPath: String?
    var statePath: String?
    var logPath: String?

    enum ParseError: Error, Equatable {
        case notGuardMode
        case missingPID
        case badPID(String)
        case badPath(String)
        case tooManyArguments
    }

    static let none = "-"

    /// `arguments` is the whole argv (argv[0] = executable, argv[1] = the guard flag).
    static func parse(_ arguments: [String]) -> Result<KeepAwakeGuardArguments, ParseError> {
        guard arguments.count > 1, arguments[1] == KeepAwakeGuard.argument else { return .failure(.notGuardMode) }
        let rest = Array(arguments.dropFirst(2))
        guard let pidText = rest.first else { return .failure(.missingPID) }
        guard rest.count <= 4 else { return .failure(.tooManyArguments) }
        guard let pid = Int32(pidText.trimmingCharacters(in: .whitespaces)), pid > 1 else {
            return .failure(.badPID(pidText))
        }
        var paths: [String?] = []
        for raw in rest.dropFirst() {
            if raw == none || raw.isEmpty { paths.append(nil); continue }
            guard isAcceptablePath(raw) else { return .failure(.badPath(raw)) }
            paths.append(raw)
        }
        while paths.count < 3 { paths.append(nil) }
        return .success(KeepAwakeGuardArguments(appPID: pid, fifoPath: paths[0], statePath: paths[1], logPath: paths[2]))
    }

    /// Absolute, no `..` component, no NUL / control character / line break, at most PATH_MAX bytes.
    static func isAcceptablePath(_ path: String) -> Bool {
        guard path.hasPrefix("/"), path.utf8.count < Int(PATH_MAX), !KeepAwakeScript.hasUnsafeCharacter(path) else {
            return false
        }
        return !path.split(separator: "/", omittingEmptySubsequences: true).contains("..")
    }

    /// argv after the executable (what `parse` reads back).
    var commandLine: [String] {
        [KeepAwakeGuard.argument, String(appPID), fifoPath ?? Self.none, statePath ?? Self.none, logPath ?? Self.none]
    }
}

enum KeepAwakeScriptError: Error, Equatable {
    case unsafeCharacter(String)
    case relativeExecutable(String)
    case emptyCommand
}

enum KeepAwakeScript {
    static let osascriptPath = "/usr/bin/osascript"
    static let pmsetPath = "/usr/bin/pmset"

    /// The only two root commands Keep Awake ever runs: `pmset -a disablesleep 1` and `pmset -a disablesleep 0`.
    static func pmsetArguments(sleepDisabled on: Bool) -> [String] {
        ["-a", "disablesleep", on ? "1" : "0"]
    }

    /// Text of the system's administrator prompt (the user sees it under "Slapper wants to make changes").
    static let enablePrompt = "Slapper 需要管理員權限，才能在闔上蓋子時讓 Mac 保持清醒（實驗性功能：可能過熱、耗電）。"
        + "Slapper 結束、當掉、電量低於 15% 或過熱時，會自動恢復正常睡眠。"
    static let repairPrompt = "Slapper 需要管理員權限，才能還原睡眠設定，讓 Mac 闔上蓋子時恢復正常睡眠。"

    // MARK: Shell

    /// NUL, control characters (tab included) and any Unicode line break.
    static func hasUnsafeCharacter(_ s: String) -> Bool {
        s.unicodeScalars.contains { $0.value == 0 || CharacterSet.controlCharacters.contains($0)
            || CharacterSet.newlines.contains($0) || $0.value == 0x2028 || $0.value == 0x2029 }
    }

    /// One POSIX shell word: everything literal inside single quotes; a `'` becomes `'\''`.
    static func shellQuote(_ word: String) -> String {
        "'" + word.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Quoted words joined by spaces. Refuses words with unsafe characters.
    static func shellCommand(_ argv: [String]) throws -> String {
        guard !argv.isEmpty else { throw KeepAwakeScriptError.emptyCommand }
        for word in argv where hasUnsafeCharacter(word) { throw KeepAwakeScriptError.unsafeCharacter(word) }
        return argv.map(shellQuote).joined(separator: " ")
    }

    /// Starts the guard detached from do shell script (stdin/stdout/stderr redirected, `&`) and prints its pid.
    static func guardLaunchCommand(executable: String, arguments: KeepAwakeGuardArguments) throws -> String {
        guard executable.hasPrefix("/") else { throw KeepAwakeScriptError.relativeExecutable(executable) }
        return try shellCommand([executable] + arguments.commandLine) + " </dev/null >/dev/null 2>&1 & echo $!"
    }

    // MARK: AppleScript

    /// An AppleScript string literal (`"…"` with `\` and `"` escaped).
    static func appleScriptLiteral(_ s: String) -> String {
        var out = "\""
        for ch in s {
            switch ch {
            case "\\": out += "\\\\"
            case "\"": out += "\\\""
            default: out.append(ch)
            }
        }
        return out + "\""
    }

    static func doShellScript(_ command: String, prompt: String?, administrator: Bool) -> String {
        var source = "do shell script " + appleScriptLiteral(command)
        if let prompt { source += " with prompt " + appleScriptLiteral(prompt) }
        if administrator { source += " with administrator privileges" }
        return source
    }

    /// The enable script: one admin prompt, then the guard runs as root in the background.
    static func enableScript(executable: String, arguments: KeepAwakeGuardArguments) throws -> String {
        doShellScript(try guardLaunchCommand(executable: executable, arguments: arguments),
                      prompt: enablePrompt, administrator: true)
    }

    /// The repair script (after a reboot left disablesleep on): `pmset -a disablesleep 0` behind one admin prompt.
    static func repairScript() -> String {
        let command = ([pmsetPath] + pmsetArguments(sleepDisabled: false)).map(shellQuote).joined(separator: " ")
        return doShellScript(command, prompt: repairPrompt, administrator: true)
    }

    static func osascriptArguments(_ source: String) -> [String] { ["-e", source] }

    // MARK: Results

    enum Outcome: Equatable {
        case ok(String)
        case cancelled
        case failed(String)
    }

    /// osascript exit status + output → outcome. "User canceled" is AppleScript error -128 (any language).
    static func classify(status: Int32, stdout: String, stderr: String, timedOut: Bool = false) -> Outcome {
        if timedOut { return .failed("administrator prompt timed out") }
        if status == 0 { return .ok(stdout.trimmingCharacters(in: .whitespacesAndNewlines)) }
        if stderr.contains("(-128)") { return .cancelled }
        let message = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        return .failed(message.isEmpty ? "osascript exit status \(status)" : message)
    }

    /// The guard pid printed by `echo $!` (last non-empty line).
    static func parseGuardPID(_ stdout: String) -> pid_t? {
        let lines = stdout.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        guard let last = lines.last(where: { !$0.isEmpty }), let pid = Int32(last), pid > 1 else { return nil }
        return pid
    }
}

/// Environment switches. SLAPPER_SAFE_MODE / SLAPPER_MUTE refuse every privileged step (enable, repair): an
/// automated or muted run never asks for a password and never changes sleep settings. Any value except empty,
/// "0", "false", "no" or "off" counts as set (stricter than AppEnvironment.flag, on purpose).
enum KeepAwakePolicy {
    static func isSet(_ value: String?) -> Bool {
        guard let v = value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() else { return false }
        return !["", "0", "false", "no", "off"].contains(v)
    }

    /// Why enable / repair must refuse, nil when allowed.
    static func refusal(environment: [String: String]) -> String? {
        if isSet(environment["SLAPPER_SAFE_MODE"]) { return "SLAPPER_SAFE_MODE" }
        if isSet(environment["SLAPPER_MUTE"]) { return "SLAPPER_MUTE" }
        return nil
    }

    /// Guard side: SLAPPER_KEEPAWAKE_DRY_RUN=1 (or SLAPPER_SAFE_MODE=1) never runs pmset — it simulates the setting
    /// and allows running without root, for checks of the guard plumbing.
    static func guardDryRun(environment: [String: String]) -> Bool {
        isSet(environment["SLAPPER_KEEPAWAKE_DRY_RUN"]) || isSet(environment["SLAPPER_SAFE_MODE"])
    }
}
