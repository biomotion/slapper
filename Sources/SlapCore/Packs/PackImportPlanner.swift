// PackImportPlanner.swift — pure planning of a custom-sound import; the audio work (decode, trim, normalise,
// write CAF) is SlapAudio's PackImporter. See docs/ARCHITECTURE.md §8.
import Foundation

/// One file that will be written into the new pack.
public struct ImportEntry: Sendable, Equatable {
    public var source: URL
    /// File name inside the pack, always .caf (the importer transcodes), e.g. "slap-punch_03.caf".
    public var targetFileName: String
    /// Group the file goes to, e.g. "slap.punch".
    public var groupKey: String

    public init(source: URL, targetFileName: String, groupKey: String) {
        self.source = source; self.targetFileName = targetFileName; self.groupKey = groupKey
    }
}

public struct ImportSkip: Sendable, Equatable {
    public var source: URL
    public var reason: String
    public init(source: URL, reason: String) { self.source = source; self.reason = reason }
}

/// A non-audio file copied verbatim into the new pack (the credits / licence file).
public struct ImportCopy: Sendable, Equatable {
    public var source: URL
    public var targetFileName: String
    public init(source: URL, targetFileName: String) { self.source = source; self.targetFileName = targetFileName }
}

public struct PackImportPlan: Sendable, Equatable {
    public var packID: String
    public var name: String
    public var entries: [ImportEntry]
    public var skipped: [ImportSkip]
    /// The manifest to write (formatVersion 2, category .custom, groups from `entries`; a folder that already
    /// has a manifest.json keeps its v2 fields, with file names rewritten to the .caf targets).
    public var manifest: SoundPackManifest
    /// Files copied as they are (manifest.credits points at the copied credits file).
    public var copies: [ImportCopy] = []

    public init(packID: String, name: String, entries: [ImportEntry], skipped: [ImportSkip], manifest: SoundPackManifest) {
        self.packID = packID; self.name = name; self.entries = entries; self.skipped = skipped; self.manifest = manifest
    }
}

/// File-name prefix convention (case-insensitive), applied to the file stem:
///   1. strip a trailing number: "_03", "-3", " 3", "(3)"
///   2. "-" and "_" between words become "." ("slap-punch" → "slap.punch", "usb_attach" → "usb.attach")
///   3. if the result is a known key or a prefix of one (slap, slap.tap/slap/punch, combo.hit.*, combo.tierN,
///      combo.ko, lid.open/close/creak, usb.attach/detach, power.connect/disconnect, alarm.siren1-3/armed/
///      disarmed) → that group; aliases: tap/slap/punch/hit → slap.*; open/close → lid.*; plug/unplug → usb.*;
///      charger-in/charger-out → power.*
///   4. otherwise → "slap" (loose clips become a random voice pack), keeping the input order.
/// Within a group, entries keep the order of the (natural-sorted) source names: that is the intensity order.
///
/// Details: numbers are stripped repeatedly ("slap_03 (2)" → "slap") but only after a separator or in
/// parentheses, so "combo-tier1" and "alarm-siren2" keep their digit; spaces and dots count as separators too
/// ("Slap Tap (2)" → "slap.tap"); "prefix" means whole dot segments ("lid", "combo.hit", not "combo.tier").
/// Extra aliases: creak → lid.creak, siren → alarm.siren1, ko → combo.ko, attach/detach → usb.*,
/// connect/disconnect → power.*. A file whose own name only gives "slap" uses the name of the folder it sits in
/// when that folder name is a key or alias ("punch/ow_01.wav" → slap.punch). When the clips include
/// slap.tap/slap/punch (or only combo.hit.*) but no plain "slap" group, a "slap" group listing them mildest →
/// most intense is added (`withSlapGroup`, also for manifest folders), so every play mode finds a clip.
public enum PackImportPlanner {
    /// Max files per import and max size per file (bytes) — larger inputs are skipped with a reason.
    public static let maxFiles = 200
    public static let maxFileBytes = 50 * 1024 * 1024
    /// Folders without a manifest are searched this deep (1 = the folder's own files).
    public static let maxFolderDepth = 2
    /// Credits files larger than this are not copied.
    public static let maxCreditsBytes = 1024 * 1024
    /// Names accepted as the credits file of a folder without a manifest (compared case-insensitively).
    public static let creditsFileNames: Set<String> = ["credits.md", "credits.txt"]

    /// Every key the convention can produce by exact match.
    public static let knownKeys: Set<String> = {
        var keys: Set<String> = [
            EventKey.slap, EventKey.slap(.tap), EventKey.slap(.slap), EventKey.slap(.punch),
            EventKey.comboHitLight, EventKey.comboHitMedium, EventKey.comboHitHeavy, EventKey.comboKO,
            EventKey.lidOpen, EventKey.lidClose, EventKey.lidCreak,
            EventKey.usbAttach, EventKey.usbDetach, EventKey.powerConnect, EventKey.powerDisconnect,
            EventKey.alarmArmed, EventKey.alarmDisarmed,
        ]
        for n in 1...SoundPack.maxComboTiers { keys.insert(EventKey.comboTier(n)) }
        for n in 1...3 { keys.insert(EventKey.alarmSiren(n)) }
        return keys
    }()

    /// Normalised stem → key.
    public static let aliases: [String: String] = [
        "tap": EventKey.slap(.tap), "punch": EventKey.slap(.punch), "hit": EventKey.slap(.slap),
        "open": EventKey.lidOpen, "close": EventKey.lidClose,
        "plug": EventKey.usbAttach, "unplug": EventKey.usbDetach,
        "charger.in": EventKey.powerConnect, "charger.out": EventKey.powerDisconnect,
        "creak": EventKey.lidCreak, "siren": EventKey.alarmSiren(1), "alarm.siren": EventKey.alarmSiren(1),
        "ko": EventKey.comboKO, "attach": EventKey.usbAttach, "detach": EventKey.usbDetach,
        "connect": EventKey.powerConnect, "disconnect": EventKey.powerDisconnect,
    ]

    /// Group key for one file name per the convention above, or nil if the extension is not audio.
    public static func groupKey(forFileName name: String) -> String? {
        let last = (name as NSString).lastPathComponent
        guard isAudioFileName(last) else { return nil }
        return matchedKey(forStem: (last as NSString).deletingPathExtension) ?? EventKey.slap
    }

    /// `items` are dropped files and/or folders (a folder with manifest.json is imported as that pack;
    /// a folder without one contributes its audio files recursively, depth ≤ 2).
    ///
    /// One plan makes one pack: when several dropped folders have a manifest, the first one is planned and the
    /// other items are skipped (call `plan` once per such folder to import them all).
    public static func plan(items: [URL], suggestedName: String, existingIDs: Set<String>) -> PackImportPlan {
        let fm = FileManager.default
        var skipped: [ImportSkip] = []
        var manifestFolders: [URL] = []
        var looseItems: [URL] = []
        for raw in items {
            let item = raw.standardizedFileURL
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: item.path, isDirectory: &isDir) else {
                skipped.append(ImportSkip(source: item, reason: "找不到這個檔案或資料夾"))
                continue
            }
            if isDir.boolValue, fm.fileExists(atPath: item.appendingPathComponent(SoundPack.manifestFileName).path) {
                manifestFolders.append(item)
            } else {
                looseItems.append(item)
            }
        }

        let trimmedName = suggestedName.trimmingCharacters(in: .whitespacesAndNewlines)
        if let folder = manifestFolders.first {
            for other in manifestFolders.dropFirst() + looseItems {
                skipped.append(ImportSkip(source: other, reason: "一次只能匯入一個含 manifest.json 的資料夾，這個項目沒有匯入"))
            }
            return planManifestFolder(folder, suggestedName: trimmedName, existingIDs: existingIDs, skipped: skipped)
        }
        let fallbackName = looseItems.count == 1 && isDirectory(looseItems[0]) ? looseItems[0].lastPathComponent : "自訂音效"
        let name = trimmedName.isEmpty ? fallbackName : trimmedName
        return planLoose(looseItems, name: name, packID: makePackID(name: name, existing: existingIDs),
                         skipped: skipped, extraNotes: [])
    }

    /// "custom-<ascii slug of name>", made unique against `existing` with "-2", "-3" …; never a built-in id.
    /// Non-Latin names are transliterated ("我的音效" → "custom-wo-de-yin-xiao"); the comparison with
    /// `existing` ignores case (folder names on APFS do too).
    public static func makePackID(name: String, existing: Set<String>) -> String {
        var slug = asciiSlug(name)
        while slug == "custom" || slug.hasPrefix("custom-") {
            slug = slug == "custom" ? "" : String(slug.dropFirst("custom-".count))
        }
        slug = String(slug.prefix(maxSlugLength))
        while slug.hasSuffix("-") { slug.removeLast() }
        if slug.isEmpty { slug = "pack" }
        let base = "custom-" + slug
        let taken = Set(existing.map { $0.lowercased() })
        if !taken.contains(base) { return base }
        var n = 2
        while taken.contains("\(base)-\(n)") { n += 1 }
        return "\(base)-\(n)"
    }

    // MARK: - Convention

    /// Leaves room for "custom-" and a "-NNN" suffix inside PackLibrary.maxPackIDLength.
    static let maxSlugLength = 48
    static let maxTargetStemLength = 100

    /// Whole-segment prefixes of the known keys ("slap", "combo", "combo.hit", "lid", …).
    static let knownPrefixes: Set<String> = {
        var prefixes: Set<String> = []
        for key in knownKeys { prefixes.formUnion(SoundPack.fallbackChain(key).dropFirst()) }
        return prefixes
    }()

    static func isAudioFileName(_ name: String) -> Bool {
        PackFormat.audioExtensions.contains((name as NSString).pathExtension.lowercased())
    }

    /// The key a stem names (known key, whole-segment prefix or alias), nil if it names none.
    static func matchedKey(forStem stem: String) -> String? {
        let k = normalizedStem(stem)
        if knownKeys.contains(k) || knownPrefixes.contains(k) { return k }
        return aliases[k]
    }

    /// Lower-cased stem without trailing numbers, separator runs ("-", "_", " ", ".") collapsed into ".".
    static func normalizedStem(_ stem: String) -> String {
        var chars = Array(stem.lowercased())
        while let cut = trailingNumberStart(chars) { chars.removeSubrange(cut...) }
        var out = ""
        var pendingDot = false
        for c in chars {
            if isSeparator(c) {
                pendingDot = !out.isEmpty
                continue
            }
            if pendingDot { out.append("."); pendingDot = false }
            out.append(c)
        }
        return out
    }

    private static func isSeparator(_ c: Character) -> Bool {
        c == "-" || c == "_" || c == "." || c.isWhitespace
    }

    private static func isDigit(_ c: Character) -> Bool { c.isASCII && c.isNumber }

    /// Start index of a trailing "(3)", "_03", "-3", " 3" (with any separators before it), or nil.
    private static func trailingNumberStart(_ chars: [Character]) -> Int? {
        var end = chars.count
        while end > 0, chars[end - 1].isWhitespace { end -= 1 }
        guard end > 0 else { return nil }
        var i = end
        if chars[i - 1] == ")" {
            i -= 1
            let digitsEnd = i
            while i > 0, isDigit(chars[i - 1]) { i -= 1 }
            guard i < digitsEnd, i > 0, chars[i - 1] == "(" else { return nil }
            i -= 1
        } else {
            let digitsEnd = i
            while i > 0, isDigit(chars[i - 1]) { i -= 1 }
            guard i < digitsEnd, i > 0, isSeparator(chars[i - 1]) else { return nil }
        }
        while i > 0, isSeparator(chars[i - 1]) { i -= 1 }
        return i
    }

    private static func asciiSlug(_ name: String) -> String {
        let latin = name.applyingTransform(.toLatin, reverse: false) ?? name
        let folded = latin.folding(options: [.diacriticInsensitive, .caseInsensitive, .widthInsensitive], locale: nil)
        var slug = ""
        for scalar in folded.lowercased().unicodeScalars {
            let v = scalar.value
            if (0x61...0x7A).contains(v) || (0x30...0x39).contains(v) {
                slug.unicodeScalars.append(scalar)
            } else if !slug.isEmpty, !slug.hasSuffix("-") {
                slug.append("-")
            }
        }
        while slug.hasSuffix("-") { slug.removeLast() }
        return slug
    }

    // MARK: - Planning

    private struct Candidate {
        var url: URL
        /// Key hinted by the containing folder's name (nil if the folder name is not a key).
        var folderKey: String?
    }

    /// Natural order: numbers by value, case-insensitive, locale-independent.
    static func naturalLess(_ a: String, _ b: String) -> Bool {
        switch a.compare(b, options: [.numeric, .caseInsensitive, .widthInsensitive]) {
        case .orderedAscending: return true
        case .orderedDescending: return false
        case .orderedSame: return a < b
        }
    }

    private static func isDirectory(_ url: URL) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
    }

    /// Size of the file (following symlinks), nil if unreadable.
    private static func fileSize(_ url: URL) -> Int? {
        let path = url.resolvingSymlinksInPath().path
        return (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? NSNumber)?.intValue
    }

    /// nil if the file can be imported, else the reason it is skipped.
    private static func rejection(forAudioFile url: URL) -> String? {
        guard isAudioFileName(url.lastPathComponent) else {
            return "不是支援的音訊格式（支援 wav、aif、aiff、caf、m4a、mp3、flac、ogg、opus）"
        }
        guard let size = fileSize(url) else { return "無法讀取這個檔案" }
        if size == 0 { return "檔案是空的" }
        if size > maxFileBytes { return "檔案超過 \(maxFileBytes / 1024 / 1024) MB 的上限" }
        return nil
    }

    private static let tooManyFilesReason = "超過一次最多 \(maxFiles) 個檔案的上限"

    /// Unique (case-insensitive) "<stem>.caf" names inside the new pack.
    private struct TargetNamer {
        var used: Set<String> = []

        mutating func name(for source: URL) -> String {
            var stem = (source.lastPathComponent as NSString).deletingPathExtension
            stem = stem.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
            stem = stem.trimmingCharacters(in: .whitespacesAndNewlines)
            while stem.hasPrefix(".") { stem.removeFirst() }
            stem = String(stem.prefix(PackImportPlanner.maxTargetStemLength))
            if stem.isEmpty { stem = "clip" }
            var candidate = stem + ".caf"
            var n = 2
            while used.contains(candidate.lowercased()) || candidate.lowercased() == SoundPack.manifestFileName {
                candidate = "\(stem)-\(n).caf"
                n += 1
            }
            used.insert(candidate.lowercased())
            return candidate
        }

        mutating func reserve(_ name: String) { used.insert(name.lowercased()) }
    }

    /// Audio files of loose items: files as dropped, folders searched to `maxFolderDepth`.
    private static func collect(_ items: [URL], skipped: inout [ImportSkip], copies: inout [ImportCopy]) -> [Candidate] {
        let fm = FileManager.default
        var out: [Candidate] = []
        func folderKey(_ folder: URL) -> String? { matchedKey(forStem: folder.lastPathComponent) }
        func walk(_ folder: URL, depth: Int, isTop: Bool) {
            let children = (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil,
                                                        options: [.skipsHiddenFiles])) ?? []
            for child in children.sorted(by: { naturalLess($0.lastPathComponent, $1.lastPathComponent) }) {
                if isDirectory(child) {
                    if depth < maxFolderDepth {
                        walk(child, depth: depth + 1, isTop: false)
                    } else {
                        skipped.append(ImportSkip(source: child, reason: "資料夾層數太深（最多 \(maxFolderDepth) 層），裡面的檔案沒有匯入"))
                    }
                    continue
                }
                // An unreadable manifest.json (fallback import) is reported once by the caller, not as a clip.
                if child.lastPathComponent.lowercased() == SoundPack.manifestFileName { continue }
                if isTop, copies.isEmpty, creditsFileNames.contains(child.lastPathComponent.lowercased()),
                   let size = fileSize(child), size <= maxCreditsBytes {
                    copies.append(ImportCopy(source: child, targetFileName: child.lastPathComponent))
                    continue
                }
                if let why = rejection(forAudioFile: child) {
                    skipped.append(ImportSkip(source: child, reason: why))
                } else {
                    out.append(Candidate(url: child, folderKey: folderKey(folder)))
                }
            }
        }
        for item in items {
            if isDirectory(item) {
                walk(item, depth: 1, isTop: true)
            } else if let why = rejection(forAudioFile: item) {
                skipped.append(ImportSkip(source: item, reason: why))
            } else {
                out.append(Candidate(url: item, folderKey: nil))
            }
        }
        return out
    }

    private static func planLoose(_ items: [URL], name: String, packID: String, skipped initialSkips: [ImportSkip],
                                  extraNotes: [ImportSkip]) -> PackImportPlan {
        var skipped = initialSkips + extraNotes
        var copies: [ImportCopy] = []
        var candidates = collect(items, skipped: &skipped, copies: &copies)
        candidates.sort { a, b in
            let (na, nb) = (a.url.lastPathComponent, b.url.lastPathComponent)
            return na == nb ? naturalLess(a.url.path, b.url.path) : naturalLess(na, nb)
        }
        if candidates.count > maxFiles {
            for c in candidates[maxFiles...] { skipped.append(ImportSkip(source: c.url, reason: tooManyFilesReason)) }
            candidates.removeSubrange(maxFiles...)
        }

        var namer = TargetNamer()
        for c in copies { namer.reserve(c.targetFileName) }
        var entries: [ImportEntry] = []
        var groups: [String: [String]] = [:]
        for c in candidates {
            let stem = (c.url.lastPathComponent as NSString).deletingPathExtension
            let key = matchedKey(forStem: stem) ?? c.folderKey ?? EventKey.slap
            let target = namer.name(for: c.url)
            entries.append(ImportEntry(source: c.url, targetFileName: target, groupKey: key))
            groups[key, default: []].append(target)
        }
        var manifest = SoundPackManifest(id: packID, name: name, groups: groups.mapValues { SoundGroup(files: $0) })
        manifest.groups = withSlapGroup(manifest.groups)
        manifest.formatVersion = PackFormat.currentVersion
        manifest.category = .custom
        manifest.credits = copies.first?.targetFileName
        var plan = PackImportPlan(packID: packID, name: name, entries: entries, skipped: skipped, manifest: manifest)
        plan.copies = copies
        return plan
    }

    /// `groups` plus a "slap" group when it has none (or an empty one): slap.tap + slap.slap + slap.punch,
    /// else combo.hit + combo.hit.light/medium/heavy, mildest → most intense, without duplicates. The random,
    /// forceOrdered and escalation modes (and tiered's fallback) read "slap", so an imported pack always has
    /// it when it has any slap-like clip. PackImporter re-applies it after dropping files that failed.
    public static func withSlapGroup(_ groups: [String: SoundGroup]) -> [String: SoundGroup] {
        guard groups[EventKey.slap]?.files.isEmpty ?? true else { return groups }
        func files(_ keys: [String]) -> [String] {
            var seen = Set<String>()
            return keys.flatMap { groups[$0]?.files ?? [] }.filter { seen.insert($0).inserted }
        }
        var union = files([EventKey.slap(.tap), EventKey.slap(.slap), EventKey.slap(.punch)])
        if union.isEmpty {
            union = files(["combo.hit", EventKey.comboHitLight, EventKey.comboHitMedium, EventKey.comboHitHeavy])
        }
        guard !union.isEmpty else { return groups }
        var out = groups
        out[EventKey.slap] = SoundGroup(files: union)
        return out
    }

    private static func planManifestFolder(_ folder: URL, suggestedName: String, existingIDs: Set<String>,
                                           skipped initialSkips: [ImportSkip]) -> PackImportPlan {
        let manifestURL = folder.appendingPathComponent(SoundPack.manifestFileName)
        let source: SoundPackManifest
        do {
            source = try JSONDecoder().decode(SoundPackManifest.self, from: Data(contentsOf: manifestURL))
        } catch {
            // Unreadable manifest: import the folder's audio by the file-name convention instead.
            let name = suggestedName.isEmpty ? folder.lastPathComponent : suggestedName
            let note = ImportSkip(source: manifestURL, reason: "manifest.json 無法解析，改用檔名分群匯入")
            return planLoose([folder], name: name, packID: makePackID(name: name, existing: existingIDs),
                             skipped: initialSkips, extraNotes: [note])
        }

        let sourceName = source.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = !sourceName.isEmpty ? sourceName : (!suggestedName.isEmpty ? suggestedName : folder.lastPathComponent)
        let idBase = source.id.trimmingCharacters(in: .whitespacesAndNewlines)
        let packID = makePackID(name: idBase.isEmpty ? name : idBase, existing: existingIDs)

        var skipped = initialSkips
        var copies: [ImportCopy] = []
        var namer = TargetNamer()
        if let credits = source.credits, SoundPack.isContained(credits) {
            let url = folder.appendingPathComponent(credits)
            if !isDirectory(url), let size = fileSize(url), size <= maxCreditsBytes {
                let target = (credits as NSString).lastPathComponent
                copies.append(ImportCopy(source: url, targetFileName: target))
                namer.reserve(target)
            }
        }

        var entries: [ImportEntry] = []
        var targetFor: [String: String] = [:]          // source file name → target
        var rejected: Set<String> = []
        var groups: [String: SoundGroup] = [:]
        for key in source.groups.keys.sorted() {
            let group = source.groups[key]!
            var files: [String] = []
            for file in group.files {
                if let target = targetFor[file] { files.append(target); continue }
                if rejected.contains(file) { continue }
                let url = folder.appendingPathComponent(file)
                let why: String?
                if !SoundPack.isContained(file) {
                    why = "manifest 裡的路徑不在資料夾內"
                } else if !FileManager.default.fileExists(atPath: url.path) || isDirectory(url) {
                    why = "manifest 列出的音檔不存在"
                } else if entries.count >= maxFiles {
                    why = tooManyFilesReason
                } else {
                    why = rejection(forAudioFile: url)
                }
                if let why {
                    rejected.insert(file)
                    skipped.append(ImportSkip(source: url, reason: why))
                    continue
                }
                let target = namer.name(for: url)
                targetFor[file] = target
                entries.append(ImportEntry(source: url, targetFileName: target, groupKey: key))
                files.append(target)
            }
            guard !files.isEmpty else { continue }
            var rewritten = group
            rewritten.files = files
            groups[key] = rewritten
        }

        var manifest = source
        manifest.id = packID
        manifest.name = name
        manifest.groups = withSlapGroup(groups)
        manifest.formatVersion = PackFormat.currentVersion
        manifest.category = source.category ?? .custom
        manifest.credits = copies.first?.targetFileName
        if let mode = manifest.playMode, !playModeIsServable(mode, groups: manifest.groups) {
            manifest.playMode = nil
            skipped.append(ImportSkip(source: manifestURL,
                                      reason: "manifest 指定的播放模式「\(mode.rawValue)」缺少需要的音檔群組，改成自動判斷"))
        }
        var plan = PackImportPlan(packID: packID, name: name, entries: entries, skipped: skipped, manifest: manifest)
        plan.copies = copies
        return plan
    }

    private static func playModeIsServable(_ mode: PlayMode, groups: [String: SoundGroup]) -> Bool {
        switch mode {
        case .escalation, .forceOrdered: return !(groups[EventKey.slap]?.files.isEmpty ?? true)
        case .combo: return groups.contains { SoundPack.isComboHitKey($0.key) && !$0.value.files.isEmpty }
        case .random, .tiered: return true
        }
    }
}
