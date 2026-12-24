// Slapper entry point.
//
// The same executable doubles as the crash sentinel (SensorSentinel spawns it with a sentinel argument), as the
// root keep-awake guard (KeepAwakeGuard: `--slapper-keepawake-guard …`, started through the admin prompt) and as
// the pack validator used by the Makefile (`--slapper-validate-packs`), so those checks must run before
// AppKit/SwiftUI start. SlapperApp is therefore not marked @main. Order: the sentinel first (M1 protocol
// `--slapper-sentinel <restoreUS> <parentPID>`, unchanged), then the guard, then the validator.
import SlapHardware
import SlapSecurity

SensorSentinel.runIfRequested()
KeepAwakeGuard.runIfRequested()
PackValidationCommand.runIfRequested()
SlapperApp.main()
