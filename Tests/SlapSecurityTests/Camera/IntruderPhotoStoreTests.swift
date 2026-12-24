// IntruderPhotoStoreTests.swift — intruder photo paths, names, environment overrides, JPEG handling and the
// 0600 exclusive writer. Pure functions and temporary folders only: no camera, no real Pictures / iCloud Drive.
import Foundation
import Testing
@testable import SlapSecurity

private let utc = TimeZone(identifier: "UTC")!
private let taipei = TimeZone(identifier: "Asia/Taipei")!
private let home = URL(fileURLWithPath: "/Users/someone", isDirectory: true)

@Suite("IntruderPhotoStore names and paths")
struct IntruderPhotoNamingTests {
    @Test("stamp is yyyyMMdd-HHmmss in the given time zone, zero padded")
    func stamp() {
        #expect(IntruderPhotoStore.stamp(Date(timeIntervalSince1970: 0), timeZone: utc) == "19700101-000000")
        #expect(IntruderPhotoStore.stamp(Date(timeIntervalSince1970: 0), timeZone: taipei) == "19700101-080000")
        // 2026-10-19 03:15:02 +08:00
        let d = Date(timeIntervalSince1970: 1_792_350_902)
        #expect(IntruderPhotoStore.stamp(d, timeZone: taipei) == "20261019-031502")
        #expect(IntruderPhotoStore.stamp(d, timeZone: utc) == "20261018-191502")
        // Year boundary in local time.
        let newYear = Date(timeIntervalSince1970: 1_798_761_599)        // 2026-12-31 23:59:59 UTC
        #expect(IntruderPhotoStore.stamp(newYear, timeZone: utc) == "20261231-235959")
        #expect(IntruderPhotoStore.stamp(newYear, timeZone: taipei) == "20270101-075959")
    }

    @Test("file name is <stamp>-<n>.jpg with n ≥ 1")
    func fileName() {
        #expect(IntruderPhotoStore.fileName(stamp: "20261019-031502", index: 1) == "20261019-031502-1.jpg")
        #expect(IntruderPhotoStore.fileName(stamp: "20261019-031502", index: 12) == "20261019-031502-12.jpg")
        #expect(IntruderPhotoStore.fileName(stamp: "20261019-031502", index: 0) == "20261019-031502-1.jpg")
        #expect(IntruderPhotoStore.fileName(stamp: "20261019-031502", index: -4) == "20261019-031502-1.jpg")
        let name = IntruderPhotoStore.fileName(for: Date(timeIntervalSince1970: 1_792_350_902), index: 3, timeZone: taipei)
        #expect(name == "20261019-031502-3.jpg")
        let pattern = /^\d{8}-\d{6}-\d+\.jpg$/
        #expect(IntruderPhotoStore.fileName(for: Date(), index: 2).wholeMatch(of: pattern) != nil)
    }

    @Test("n is read back only from our own names")
    func indexFromName() {
        #expect(IntruderPhotoStore.index(inFileName: "20261019-031502-3.jpg") == 3)
        #expect(IntruderPhotoStore.index(inFileName: "20261019-031502-12.jpg") == 12)
        for other in ["20261019-031502-0.jpg", "20261019-031502--2.jpg", "20261019-031502-3.png", "20261019-031502.jpg",
                      "2026101-031502-3.jpg", "20261019_031502-3.jpg", "x-3.jpg", "-3.jpg", ".jpg", "",
                      ".slapper-0F6A2C3E.partial"] {
            #expect(IntruderPhotoStore.index(inFileName: other) == nil, "\(other)")
        }
        #expect(IntruderPhotoStore.isStamp("20261019-031502"))
        #expect(!IntruderPhotoStore.isStamp("2026101a-031502") && !IntruderPhotoStore.isStamp("20261019-0315021"))
    }

    @Test("default folder is ~/Pictures/Slapper/Intruders unless SLAPPER_INTRUDER_DIR replaces it")
    func defaultDirectory() {
        let normal = IntruderPhotoStore.defaultDirectory(environment: CameraEnvironment(), home: home)
        #expect(normal.path == "/Users/someone/Pictures/Slapper/Intruders")
        let env = CameraEnvironment(["SLAPPER_INTRUDER_DIR": "/private/tmp/x/intruders"])
        #expect(IntruderPhotoStore.defaultDirectory(environment: env, home: home).path == "/private/tmp/x/intruders")
    }

    @Test("the public default folder ends in Pictures/Slapper/Intruders under the home folder (path only)")
    func publicDefaultDirectory() {
        guard ProcessInfo.processInfo.environment["SLAPPER_INTRUDER_DIR"] == nil else { return }
        let dir = IntruderCamera.defaultDirectory()
        #expect(dir.path.hasSuffix("/Pictures/Slapper/Intruders"))
        #expect(dir.path.hasPrefix(FileManager.default.homeDirectoryForCurrentUser.path))
    }

    @Test("iCloud folder exists only when the iCloud Drive root is a folder")
    func iCloudDirectory() throws {
        let tmp = try CameraTempFolder("icloud-home")
        defer { tmp.remove() }
        let fakeHome = tmp.url
        let root = IntruderPhotoStore.iCloudDriveRoot(home: fakeHome)
        #expect(root.path.hasSuffix("/Library/Mobile Documents/com~apple~CloudDocs"))
        // Not set up.
        #expect(IntruderPhotoStore.iCloudDirectory(environment: CameraEnvironment(), home: fakeHome) == nil)
        // Set up.
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let dir = IntruderPhotoStore.iCloudDirectory(environment: CameraEnvironment(), home: fakeHome)
        #expect(dir?.path == root.appendingPathComponent("Slapper/Intruders").path)
        // A plain file where the root should be is not iCloud Drive.
        let fileHome = try CameraTempFolder("icloud-file")
        defer { fileHome.remove() }
        let fileRoot = IntruderPhotoStore.iCloudDriveRoot(home: fileHome.url)
        try FileManager.default.createDirectory(at: fileRoot.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: fileRoot)
        #expect(IntruderPhotoStore.iCloudDirectory(environment: CameraEnvironment(), home: fileHome.url) == nil)
    }

    @Test("automated runs never get the real iCloud Drive; SLAPPER_ICLOUD_DIR replaces its root")
    func iCloudAutomated() throws {
        let tmp = try CameraTempFolder("icloud-auto")
        defer { tmp.remove() }
        let realRoot = IntruderPhotoStore.iCloudDriveRoot(home: tmp.url)
        try FileManager.default.createDirectory(at: realRoot, withIntermediateDirectories: true)
        for env in [CameraEnvironment(safeMode: true), CameraEnvironment(dryRun: true),
                    CameraEnvironment(intruderDirectory: tmp.sub("photos"))] {
            #expect(env.isAutomated)
            #expect(IntruderPhotoStore.iCloudDirectory(environment: env, home: tmp.url) == nil)
        }
        let fakeRoot = tmp.sub("fake-cloud")
        let env = CameraEnvironment(safeMode: true, dryRun: true, iCloudRoot: fakeRoot)
        #expect(IntruderPhotoStore.iCloudDirectory(environment: env, home: tmp.url) == nil)      // root missing
        try FileManager.default.createDirectory(at: fakeRoot, withIntermediateDirectories: true)
        #expect(IntruderPhotoStore.iCloudDirectory(environment: env, home: tmp.url)?.path
                == fakeRoot.appendingPathComponent("Slapper/Intruders").path)
    }
}

@Suite("CameraEnvironment")
struct CameraEnvironmentTests {
    @Test("no variables: a normal run")
    func empty() {
        let env = CameraEnvironment([:])
        #expect(env == CameraEnvironment())
        #expect(!env.isAutomated)
    }

    @Test("flags are fail-safe: anything but 0/false/no/off turns them on")
    func flags() {
        for on in ["1", "true", "YES", " on ", "2", "anything"] {
            #expect(CameraEnvironment.flag(on), "\(on)")
            #expect(CameraEnvironment(["SLAPPER_SAFE_MODE": on]).safeMode)
            #expect(CameraEnvironment(["SLAPPER_SELFIE_DRY_RUN": on]).dryRun)
        }
        for off in ["0", "false", "No", "OFF", "", "  "] {
            #expect(!CameraEnvironment.flag(off), "\(off)")
        }
        #expect(!CameraEnvironment.flag(nil))
    }

    @Test("folders: trimmed, tilde expanded, standardised; blank is unset")
    func folders() {
        let env = CameraEnvironment(["SLAPPER_INTRUDER_DIR": "  ~/slapper-check/photos ",
                                     "SLAPPER_ICLOUD_DIR": "/private/tmp/a/../cloud"])
        #expect(env.intruderDirectory?.path
                == FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("slapper-check/photos").path)
        #expect(env.iCloudRoot?.path == "/private/tmp/cloud")
        #expect(env.isAutomated)
        #expect(CameraEnvironment(["SLAPPER_INTRUDER_DIR": "   "]).intruderDirectory == nil)
        // Standardising never consults the file system (an existing /private/… path keeps its prefix).
        let existing = FileManager.default.temporaryDirectory.path
        #expect(CameraEnvironment(["SLAPPER_INTRUDER_DIR": existing]).intruderDirectory?.path
                == URL(fileURLWithPath: existing).path)
        #expect(CameraEnvironment(["SLAPPER_INTRUDER_DIR": "/private/tmp"]).intruderDirectory?.path == "/private/tmp")
        #expect(!CameraEnvironment(["SLAPPER_ICLOUD_DIR": "/tmp/c"]).isAutomated)    // only redirects iCloud
    }
}

@Suite("IntruderPhotoStore JPEG")
struct IntruderPhotoJPEGTests {
    @Test("JPEG detection by the SOI marker")
    func detection() {
        #expect(IntruderPhotoStore.isJPEG(Data([0xFF, 0xD8, 0xFF, 0xE0])))
        #expect(!IntruderPhotoStore.isJPEG(Data([0xFF, 0xD8])))
        #expect(!IntruderPhotoStore.isJPEG(Data()))
        #expect(!IntruderPhotoStore.isJPEG(FakeImages.png()))
        #expect(IntruderPhotoStore.isJPEG(FakeImages.jpeg(index: 1)))
    }

    @Test("JPEG passes through unchanged, other formats are re-encoded, garbage is nil")
    func conversion() throws {
        let jpeg = FakeImages.jpeg(index: 2)
        #expect(IntruderPhotoStore.jpegData(from: jpeg) == jpeg)
        let converted = try #require(IntruderPhotoStore.jpegData(from: FakeImages.png(width: 40, height: 30)))
        #expect(IntruderPhotoStore.isJPEG(converted))
        #expect(FakeImages.typeIdentifier(converted) == "public.jpeg")
        #expect(FakeImages.size(converted).map { [$0.0, $0.1] } == [40, 30])
        #expect(IntruderPhotoStore.jpegData(from: Data("not an image".utf8)) == nil)
        #expect(IntruderPhotoStore.jpegData(from: Data()) == nil)
    }

    @Test("the dry run's generated image is a 640×480 JPEG that differs per still")
    func synthetic() throws {
        let a = try #require(IntruderPhotoStore.syntheticJPEG(index: 1))
        let b = try #require(IntruderPhotoStore.syntheticJPEG(index: 2))
        #expect(IntruderPhotoStore.isJPEG(a) && IntruderPhotoStore.isJPEG(b))
        #expect(FakeImages.size(a).map { [$0.0, $0.1] } == [640, 480])
        #expect(a != b)
        #expect(IntruderPhotoStore.syntheticJPEG(index: 1, width: 0, height: 10) == nil)
    }
}

@Suite("IntruderPhotoStore writing")
struct IntruderPhotoWriteTests {
    private let stamp = "20261019-031502"

    @Test("save creates missing folders 0700 and the file 0600 with the exact bytes, no temp file left")
    func save() throws {
        let tmp = try CameraTempFolder("save")
        defer { tmp.remove() }
        let dir = tmp.sub("Pictures/Slapper/Intruders")
        let data = FakeImages.jpeg(index: 1)
        let url = try IntruderPhotoStore.save(data, in: dir, stamp: stamp, index: 1)
        #expect(url.lastPathComponent == "20261019-031502-1.jpg")
        #expect(url.deletingLastPathComponent().standardizedFileURL.path == dir.standardizedFileURL.path)
        #expect(try Data(contentsOf: url) == data)
        #expect(posixMode(url) == 0o600)
        #expect(posixMode(dir) == 0o700)
        #expect(posixMode(tmp.sub("Pictures/Slapper")) == 0o700)
        #expect(posixMode(tmp.sub("Pictures")) == 0o700)
        #expect(listing(dir) == ["20261019-031502-1.jpg"])
    }

    @Test("an existing folder keeps its mode")
    func existingFolderMode() throws {
        let tmp = try CameraTempFolder("mode")
        defer { tmp.remove() }
        let dir = tmp.sub("shared")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o755])
        let url = try IntruderPhotoStore.save(FakeImages.jpeg(index: 1), in: dir, stamp: stamp, index: 2)
        #expect(url.lastPathComponent == "20261019-031502-2.jpg")
        #expect(posixMode(dir) == 0o755)
        #expect(posixMode(url) == 0o600)
    }

    @Test("taken names are never overwritten: n moves up to the next free number")
    func collisions() throws {
        let tmp = try CameraTempFolder("collide")
        defer { tmp.remove() }
        let dir = tmp.url
        let old = Data("old photo".utf8)
        try old.write(to: dir.appendingPathComponent("20261019-031502-1.jpg"))
        try old.write(to: dir.appendingPathComponent("20261019-031502-2.jpg"))
        let first = try IntruderPhotoStore.save(FakeImages.jpeg(index: 1), in: dir, stamp: stamp, index: 1)
        let second = try IntruderPhotoStore.save(FakeImages.jpeg(index: 2), in: dir, stamp: stamp, index: 2)
        let third = try IntruderPhotoStore.save(FakeImages.jpeg(index: 3), in: dir, stamp: stamp, index: 3)
        #expect([first, second, third].map(\.lastPathComponent)
                == ["20261019-031502-3.jpg", "20261019-031502-4.jpg", "20261019-031502-5.jpg"])
        #expect(try Data(contentsOf: dir.appendingPathComponent("20261019-031502-1.jpg")) == old)
        #expect(try Data(contentsOf: dir.appendingPathComponent("20261019-031502-2.jpg")) == old)
        #expect(listing(dir).filter { $0.hasPrefix(".") }.isEmpty)
    }

    @Test("a symlink at the name is neither followed nor replaced")
    func symlink() throws {
        let tmp = try CameraTempFolder("symlink")
        defer { tmp.remove() }
        let victim = tmp.sub("victim.txt")
        try Data("keep me".utf8).write(to: victim)
        let dir = tmp.sub("photos")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        let link = dir.appendingPathComponent("20261019-031502-1.jpg")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: victim)
        let url = try IntruderPhotoStore.save(FakeImages.jpeg(index: 1), in: dir, stamp: stamp, index: 1)
        #expect(url.lastPathComponent == "20261019-031502-2.jpg")
        #expect(isSymlink(link))
        #expect(try Data(contentsOf: victim) == Data("keep me".utf8))
    }

    @Test("writeNew refuses an existing file and leaves it alone")
    func writeNewExclusive() throws {
        let tmp = try CameraTempFolder("exclusive")
        defer { tmp.remove() }
        let existing = tmp.sub("a.jpg")
        try Data("original".utf8).write(to: existing)
        #expect(throws: IntruderPhotoError.posix("open", EEXIST)) {
            try IntruderPhotoStore.writeNew(Data("new".utf8), to: existing)
        }
        #expect(try Data(contentsOf: existing) == Data("original".utf8))
        let fresh = tmp.sub("b.jpg")
        try IntruderPhotoStore.writeNew(Data(), to: fresh)                  // empty data still creates the file
        #expect(posixMode(fresh) == 0o600)
        #expect(try Data(contentsOf: fresh).isEmpty)
    }

    @Test("a folder path that is a file fails cleanly")
    func folderIsAFile() throws {
        let tmp = try CameraTempFolder("notdir")
        defer { tmp.remove() }
        let file = tmp.sub("Intruders")
        try Data("x".utf8).write(to: file)
        #expect(throws: (any Error).self) {
            try IntruderPhotoStore.save(FakeImages.jpeg(index: 1), in: file, stamp: stamp, index: 1)
        }
        #expect(listing(tmp.url) == ["Intruders"])
    }
}
