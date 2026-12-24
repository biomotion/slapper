// PackValidationCommand.swift — `Slapper --slapper-validate-packs <packs dir>…`: checks every pack folder with
// the app's own validator and exits (make app / make validate-packs). Runs before AppKit starts: no UI, no
// sensors, no defaults, no audio output.
//
// Per folder: PackLibrary's scan (manifest decode, v1 file checks, v2 rules of SoundPack.validateV2, folder name
// as pack ID), then every listed file is decoded (AudioAnalysis) and must contain audio.
import Foundation
import SlapCore
@preconcurrency import SlapAudio

enum PackValidationCommand {
    static let argument = "--slapper-validate-packs"

    /// If argv[1] is the validation flag: validates, prints one line per pack and exits (0 = all OK).
    static func runIfRequested(arguments: [String] = CommandLine.arguments) {
        guard arguments.count >= 2, arguments[1] == argument else { return }
        let dirs = Array(arguments.dropFirst(2))
        guard !dirs.isEmpty else {
            print("usage: Slapper \(argument) <packs folder>…")
            exit(64)
        }
        var failures = 0
        for dir in dirs {
            let root = URL(fileURLWithPath: (dir as NSString).expandingTildeInPath, isDirectory: true)
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: root.path, isDirectory: &isDir), isDir.boolValue else {
                print("packs folder not found: \(root.path)")
                failures += 1
                continue
            }
            let library = PackLibrary(roots: [PackRoot(url: root, source: .builtIn)])
            for issue in library.issues {
                print("pack INVALID: \(issue.directory.lastPathComponent): \(issue.message)")
                failures += 1
            }
            for summary in library.summaries {
                failures += validate(summary, library: library) ? 0 : 1
            }
            if library.summaries.isEmpty && library.issues.isEmpty {
                print("no packs in \(root.path)")
                failures += 1
            }
            print("\(library.summaries.count) packs OK, \(library.issues.count) invalid in \(root.path)")
        }
        exit(failures == 0 ? 0 : 1)
    }

    private static func validate(_ summary: PackSummary, library: PackLibrary) -> Bool {
        let pack: SoundPack
        do { pack = try library.pack(id: summary.id) } catch {
            print("pack INVALID: \(summary.id): \((error as? LocalizedError)?.errorDescription ?? "\(error)")")
            return false
        }
        var seconds = 0.0
        var bad: [String] = []
        for url in pack.allURLs {
            do {
                let stats = try AudioAnalysis.analyze(url)
                if stats.duration <= 0 || stats.peak <= 0 { bad.append("\(url.lastPathComponent): silent or empty") }
                seconds += stats.duration
            } catch {
                bad.append("\(url.lastPathComponent): \((error as? LocalizedError)?.errorDescription ?? "\(error)")")
            }
        }
        if !bad.isEmpty {
            print("pack INVALID: \(summary.id): " + bad.joined(separator: "; "))
            return false
        }
        print(String(format: "pack OK: %@ (%@) category=%@ mode=%@ files=%d decoded=%.1fs keys=%@", summary.id, summary.name,
                     summary.category.rawValue, summary.playMode.rawValue, pack.allURLs.count, seconds,
                     summary.keys.joined(separator: ",")))
        return true
    }
}
