// KeepAwakeScriptTests.swift — guard arguments, shell / AppleScript quoting, the admin scripts and osascript result
// parsing. The round trips run /bin/sh and osascript `do shell script` WITHOUT administrator privileges, with
// /usr/bin/printf as the command, so they prove the quoting without any prompt or system change. enable() and
// repairAfterReboot() are never called.
import Foundation
import Testing
@testable import SlapSecurity

@Suite("Keep Awake — guard arguments")
struct KeepAwakeArgumentTests {
    private let exe = "/Applications/Slapper.app/Contents/MacOS/Slapper"

    @Test("command line round-trips through parse, '-' meaning none")
    func roundTrip() {
        let full = KeepAwakeGuardArguments(appPID: 4242, fifoPath: "/Users/a b/Library/Application Support/Slapper/keepawake-guard.fifo",
                                           statePath: "/Users/a b/Library/Application Support/Slapper/keepawake-guard.json",
                                           logPath: "/Users/a b/Library/Logs/Slapper/keepawake-guard.log")
        #expect(full.commandLine.first == KeepAwakeGuard.argument)
        #expect(KeepAwakeGuardArguments.parse([exe] + full.commandLine) == .success(full))

        let bare = KeepAwakeGuardArguments(appPID: 77, fifoPath: nil, statePath: nil, logPath: nil)
        #expect(bare.commandLine == [KeepAwakeGuard.argument, "77", "-", "-", "-"])
        #expect(KeepAwakeGuardArguments.parse([exe] + bare.commandLine) == .success(bare))
        // The stub's documented short form `<exe> --slapper-keepawake-guard <app pid>` still parses.
        #expect(KeepAwakeGuardArguments.parse([exe, KeepAwakeGuard.argument, "77"]) == .success(bare))
        #expect(KeepAwakeGuardArguments.parse([exe, KeepAwakeGuard.argument, " 77 "]) == .success(bare))
    }

    @Test("only argv[1] selects guard mode")
    func notGuardMode() {
        #expect(KeepAwakeGuardArguments.parse([exe]) == .failure(.notGuardMode))
        #expect(KeepAwakeGuardArguments.parse([exe, "--other", KeepAwakeGuard.argument, "77"]) == .failure(.notGuardMode))
        #expect(KeepAwakeGuardArguments.parse([exe, "--slapper-sentinel", "0", "77"]) == .failure(.notGuardMode))
        // runIfRequested returns for all of these (guard mode would never return).
        KeepAwakeGuard.runIfRequested(arguments: [exe])
        KeepAwakeGuard.runIfRequested(arguments: [exe, "--slapper-sentinel", "0", "77"])
        KeepAwakeGuard.runIfRequested(arguments: [exe, "x", KeepAwakeGuard.argument])
    }

    @Test("bad pids are refused", arguments: ["0", "1", "-5", "abc", "99999999999", "", "12x"])
    func badPID(_ pid: String) {
        #expect(KeepAwakeGuardArguments.parse([exe, KeepAwakeGuard.argument, pid]) == .failure(.badPID(pid)))
    }

    @Test("missing pid and too many arguments")
    func shape() {
        #expect(KeepAwakeGuardArguments.parse([exe, KeepAwakeGuard.argument]) == .failure(.missingPID))
        #expect(KeepAwakeGuardArguments.parse([exe, KeepAwakeGuard.argument, "9", "/a", "/b", "/c", "/d"])
                == .failure(.tooManyArguments))
    }

    @Test("unsafe paths are refused",
          arguments: ["relative/fifo", "~/fifo", "/a/../etc/sudoers", "/a/..", "/a\nb", "/a\rb", "/a\u{0}b", "/a\tb",
                      "/a\u{2028}b"])
    func badPaths(_ path: String) {
        #expect(KeepAwakeGuardArguments.parse([exe, KeepAwakeGuard.argument, "9", path]) == .failure(.badPath(path)))
        #expect(KeepAwakeGuardArguments.parse([exe, KeepAwakeGuard.argument, "9", "-", path]) == .failure(.badPath(path)))
    }

    @Test("acceptable paths", arguments: ["/", "/a b/c", "/a/./b", "/a/..b/c", "/中文/資料夾", "/it's/\"q\"/$x"])
    func goodPaths(_ path: String) {
        #expect(KeepAwakeGuardArguments.isAcceptablePath(path))
    }
}

@Suite("Keep Awake — quoting")
struct KeepAwakeQuotingTests {
    @Test("shell words use single quotes; a quote becomes '\\''")
    func shellQuote() {
        #expect(KeepAwakeScript.shellQuote("plain") == "'plain'")
        #expect(KeepAwakeScript.shellQuote("a b") == "'a b'")
        #expect(KeepAwakeScript.shellQuote("it's") == "'it'\\''s'")
        #expect(KeepAwakeScript.shellQuote("") == "''")
        #expect(KeepAwakeScript.shellQuote("$HOME \"x\" `id`") == "'$HOME \"x\" `id`'")
    }

    @Test("control characters and line breaks are refused")
    func unsafeWords() {
        for bad in ["a\nb", "a\rb", "a\u{0}b", "a\tb", "a\u{2028}b", "a\u{2029}b", "a\u{85}b", "a\u{7F}b"] {
            #expect(throws: KeepAwakeScriptError.unsafeCharacter(bad)) { try KeepAwakeScript.shellCommand(["/bin/x", bad]) }
        }
        #expect(throws: KeepAwakeScriptError.emptyCommand) { try KeepAwakeScript.shellCommand([]) }
    }

    @Test("AppleScript literals escape backslash and double quote only")
    func appleScript() {
        #expect(KeepAwakeScript.appleScriptLiteral("plain") == "\"plain\"")
        #expect(KeepAwakeScript.appleScriptLiteral("say \"hi\"") == "\"say \\\"hi\\\"\"")
        #expect(KeepAwakeScript.appleScriptLiteral("a\\b") == "\"a\\\\b\"")
        #expect(KeepAwakeScript.appleScriptLiteral("'$x' 中文") == "\"'$x' 中文\"")
        for w in awkwardWords {
            #expect(decodeAppleScriptLiteral(Substring(KeepAwakeScript.appleScriptLiteral(w))) == w)
        }
    }

    @Test("/bin/sh reads every awkward word back unchanged", .timeLimit(.minutes(1)))
    func shellRoundTrip() async throws {
        let command = try KeepAwakeScript.shellCommand(["/usr/bin/printf", "%s\\n"] + awkwardWords)
        let r = await KeepAwakeOsascript.run(executable: "/bin/sh", arguments: ["-c", command], timeout: 20)
        #expect(r.status == 0 && !r.timedOut, "sh: \(r.stderr)")
        #expect(r.stdout == awkwardWords.map { $0 + "\n" }.joined())
    }

    @Test("osascript do shell script (no admin) runs the exact argv", .timeLimit(.minutes(1)))
    func osascriptRoundTrip() async throws {
        let words = awkwardWords.filter { !$0.isEmpty }
        let command = try KeepAwakeScript.shellCommand(["/usr/bin/printf", "<%s>"] + words)
        let source = KeepAwakeScript.doShellScript(command, prompt: nil, administrator: false)
        #expect(!source.contains("administrator"))
        let r = await KeepAwakeOsascript.run(executable: KeepAwakeScript.osascriptPath,
                                             arguments: KeepAwakeScript.osascriptArguments(source), timeout: 30)
        #expect(r.status == 0 && !r.timedOut, "osascript: \(r.stderr)")
        #expect(r.stdout.trimmingCharacters(in: .newlines) == words.map { "<\($0)>" }.joined())
    }
}

@Suite("Keep Awake — admin scripts")
struct KeepAwakeAdminScriptTests {
    private let args = KeepAwakeGuardArguments(
        appPID: 31337,
        fifoPath: "/Users/o'brien/Library/Application Support/Slapper/keepawake-guard.fifo",
        statePath: "/Users/o'brien/Library/Application Support/Slapper/keepawake-guard.json",
        logPath: "/Users/o'brien/Library/Logs/Slapper \"logs\"/keepawake-guard.log")
    private let exe = "/Users/o'brien/Applications/My \"Slapper\" $copy.app/Contents/MacOS/Slapper"

    @Test("guard launch command: quoted argv, detached, prints the pid")
    func launchCommand() throws {
        let cmd = try KeepAwakeScript.guardLaunchCommand(executable: exe, arguments: args)
        #expect(cmd.hasSuffix(" </dev/null >/dev/null 2>&1 & echo $!"))
        let argvPart = String(cmd.dropLast(" </dev/null >/dev/null 2>&1 & echo $!".count))
        #expect(argvPart == ([exe] + args.commandLine).map(KeepAwakeScript.shellQuote).joined(separator: " "))
        #expect(cmd.hasPrefix("'/Users/o'\\''brien/Applications/My \"Slapper\" $copy.app/Contents/MacOS/Slapper' '--slapper-keepawake-guard' '31337' "))
        #expect(throws: KeepAwakeScriptError.relativeExecutable("Slapper")) {
            try KeepAwakeScript.guardLaunchCommand(executable: "Slapper", arguments: args)
        }
    }

    @Test("sh parses the launch argv back to exactly the guard arguments", .timeLimit(.minutes(1)))
    func launchArgvRoundTrip() async throws {
        // Same quoting, but printf instead of the guard and without the background part.
        let command = try KeepAwakeScript.shellCommand(["/usr/bin/printf", "%s\\n", exe] + args.commandLine)
        let r = await KeepAwakeOsascript.run(executable: "/bin/sh", arguments: ["-c", command], timeout: 20)
        let argv = r.stdout.split(separator: "\n", omittingEmptySubsequences: false).dropLast().map(String.init)
        #expect(argv == [exe] + args.commandLine)
        #expect(KeepAwakeGuardArguments.parse(argv) == .success(args))
    }

    @Test("enable script = do shell script <launch command> with prompt … with administrator privileges")
    func enableScript() throws {
        let source = try KeepAwakeScript.enableScript(executable: exe, arguments: args)
        let parsed = try #require(parseDoShellScript(source))
        let launch = try KeepAwakeScript.guardLaunchCommand(executable: exe, arguments: args)
        #expect(parsed.command == launch)
        #expect(parsed.prompt == KeepAwakeScript.enablePrompt)
        #expect(parsed.admin)
        #expect(source.components(separatedBy: "with administrator privileges").count == 2)
        #expect(!source.contains("\n"))
        #expect(KeepAwakeScript.osascriptArguments(source) == ["-e", source])
        #expect(KeepAwakeScript.enablePrompt.contains("過熱") && KeepAwakeScript.enablePrompt.contains("15%"))
    }

    @Test("repair script runs only pmset -a disablesleep 0")
    func repairScript() throws {
        let parsed = try #require(parseDoShellScript(KeepAwakeScript.repairScript()))
        #expect(parsed.command == "'/usr/bin/pmset' '-a' 'disablesleep' '0'")
        #expect(parsed.prompt == KeepAwakeScript.repairPrompt)
        #expect(parsed.admin)
    }

    @Test("the admin prompts speak of the lid (蓋子), not the screen, and show no command line")
    func promptWording() {
        for prompt in [KeepAwakeScript.enablePrompt, KeepAwakeScript.repairPrompt] {
            #expect(prompt.contains("闔上蓋子") && !prompt.contains("闔上螢幕"), "\(prompt)")
            #expect(!prompt.contains("pmset") && !prompt.contains("disablesleep"), "\(prompt)")
        }
        #expect(KeepAwakeScript.repairPrompt == "Slapper 需要管理員權限，才能還原睡眠設定，讓 Mac 闔上蓋子時恢復正常睡眠。")
    }

    @Test("pmset arguments are exactly -a disablesleep 0|1")
    func pmset() {
        #expect(KeepAwakeScript.pmsetPath == "/usr/bin/pmset")
        #expect(KeepAwakeScript.osascriptPath == "/usr/bin/osascript")
        #expect(KeepAwakeScript.pmsetArguments(sleepDisabled: true) == ["-a", "disablesleep", "1"])
        #expect(KeepAwakeScript.pmsetArguments(sleepDisabled: false) == ["-a", "disablesleep", "0"])
    }

    @Test("osascript outcomes")
    func classify() {
        #expect(KeepAwakeScript.classify(status: 0, stdout: "  12345\n", stderr: "") == .ok("12345"))
        #expect(KeepAwakeScript.classify(status: 1, stdout: "", stderr: "0:94: execution error: User canceled. (-128)\n") == .cancelled)
        #expect(KeepAwakeScript.classify(status: 1, stdout: "", stderr: "0:94: execution error: 使用者已取消。 (-128)") == .cancelled)
        #expect(KeepAwakeScript.classify(status: 1, stdout: "", stderr: "execution error: The administrator user name or password was incorrect. (-60007)\n")
                == .failed("execution error: The administrator user name or password was incorrect. (-60007)"))
        #expect(KeepAwakeScript.classify(status: 3, stdout: "", stderr: " ") == .failed("osascript exit status 3"))
        #expect(KeepAwakeScript.classify(status: 15, stdout: "", stderr: "", timedOut: true) == .failed("administrator prompt timed out"))
        #expect(KeepAwakeScript.classify(status: 0, stdout: "x", stderr: "", timedOut: true) == .failed("administrator prompt timed out"))
    }

    @Test("guard pid from echo $!")
    func guardPID() {
        #expect(KeepAwakeScript.parseGuardPID("12345\n") == 12345)
        #expect(KeepAwakeScript.parseGuardPID("\r 4321 \r") == 4321)
        #expect(KeepAwakeScript.parseGuardPID("noise\n987\n\n") == 987)
        #expect(KeepAwakeScript.parseGuardPID("") == nil)
        #expect(KeepAwakeScript.parseGuardPID("1") == nil)
        #expect(KeepAwakeScript.parseGuardPID("abc") == nil)
    }
}

@Suite("Keep Awake — SAFE_MODE / MUTE policy")
struct KeepAwakePolicyTests {
    @Test("SAFE_MODE and MUTE refuse; clearly-false values do not")
    func refusal() {
        #expect(KeepAwakePolicy.refusal(environment: [:]) == nil)
        for v in ["1", "true", "YES", " on ", "anything"] {
            #expect(KeepAwakePolicy.refusal(environment: ["SLAPPER_SAFE_MODE": v]) == "SLAPPER_SAFE_MODE")
            #expect(KeepAwakePolicy.refusal(environment: ["SLAPPER_MUTE": v]) == "SLAPPER_MUTE")
        }
        for v in ["", "0", "false", "No", "off", "  "] {
            #expect(KeepAwakePolicy.refusal(environment: ["SLAPPER_SAFE_MODE": v, "SLAPPER_MUTE": v]) == nil)
        }
        #expect(KeepAwakePolicy.refusal(environment: ["SLAPPER_SAFE_MODE": "1", "SLAPPER_MUTE": "1"]) == "SLAPPER_SAFE_MODE")
    }

    @Test("enable's preflight throws disabledBySafeMode (enable itself is never called)")
    func preflight() throws {
        #expect(throws: KeepAwakeError.disabledBySafeMode) {
            try KeepAwakeGuard.preflight(environment: ["SLAPPER_SAFE_MODE": "1"])
        }
        #expect(throws: KeepAwakeError.disabledBySafeMode) {
            try KeepAwakeGuard.preflight(environment: ["SLAPPER_MUTE": "1"])
        }
        try KeepAwakeGuard.preflight(environment: [:])
    }

    @Test("guard dry run: SLAPPER_KEEPAWAKE_DRY_RUN or SLAPPER_SAFE_MODE")
    func dryRun() {
        #expect(!KeepAwakePolicy.guardDryRun(environment: [:]))
        #expect(KeepAwakePolicy.guardDryRun(environment: ["SLAPPER_KEEPAWAKE_DRY_RUN": "1"]))
        #expect(KeepAwakePolicy.guardDryRun(environment: ["SLAPPER_SAFE_MODE": "1"]))
        #expect(!KeepAwakePolicy.guardDryRun(environment: ["SLAPPER_MUTE": "1"]))
    }
}
