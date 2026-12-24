// IntruderPhotoStore.swift — where intruder photos go and how they are written (pure functions + plain file I/O;
// no camera). Used by IntruderCamera for the camera stills, the dry run and the optional iCloud Drive copy.
//
//   names        <yyyyMMdd-HHmmss of the trigger, local time>-<n>.jpg, n = the still's number in the burst (1…);
//                taken names are never overwritten: n moves up to the next free number
//   folders      created 0700 (only the ones we create; existing folders keep their mode)
//   files        0600, written to a hidden temp file in the same folder, fsync'd, then published with
//                renamex_np(RENAME_EXCL) — no partial JPEG is ever visible (iCloud Drive would sync it), and an
//                existing file or symlink at the name is never replaced or followed
//   format       always JPEG: camera data that is not JPEG is re-encoded with ImageIO
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

enum IntruderPhotoError: Error, Equatable {
    case posix(String, Int32)
    case noFreeName
}

enum IntruderPhotoStore {
    static let fileExtension = "jpg"
    /// How far n may move up to find a free name.
    static let maxNameProbes = 1000
    static let jpegQuality = 0.9

    // MARK: - Paths

    /// ~/Pictures/Slapper/Intruders (or SLAPPER_INTRUDER_DIR).
    static func defaultDirectory(environment: CameraEnvironment, home: URL) -> URL {
        if let dir = environment.intruderDirectory { return dir }
        return home.appendingPathComponent("Pictures", isDirectory: true)
            .appendingPathComponent("Slapper", isDirectory: true)
            .appendingPathComponent("Intruders", isDirectory: true)
    }

    /// The iCloud Drive root of a normal (non-automated) run.
    static func iCloudDriveRoot(home: URL) -> URL {
        home.appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Mobile Documents", isDirectory: true)
            .appendingPathComponent("com~apple~CloudDocs", isDirectory: true)
    }

    /// <iCloud Drive>/Slapper/Intruders; nil when the iCloud Drive root is not a folder (iCloud Drive not set up)
    /// or when an automated run has no SLAPPER_ICLOUD_DIR (see CameraEnvironment).
    static func iCloudDirectory(environment: CameraEnvironment, home: URL,
                                isDirectory: (URL) -> Bool = Self.isDirectory) -> URL? {
        let root: URL
        if let override = environment.iCloudRoot {
            root = override
        } else if environment.isAutomated {
            return nil
        } else {
            root = iCloudDriveRoot(home: home)
        }
        guard isDirectory(root) else { return nil }
        return root.appendingPathComponent("Slapper", isDirectory: true)
            .appendingPathComponent("Intruders", isDirectory: true)
    }

    static func isDirectory(_ url: URL) -> Bool {
        var isDir: ObjCBool = false
        return FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
    }

    // MARK: - Names

    /// "yyyyMMdd-HHmmss" in `timeZone` (Gregorian calendar, independent of the user's locale).
    static func stamp(_ date: Date, timeZone: TimeZone = .current) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let c = calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        return String(format: "%04d%02d%02d-%02d%02d%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0,
                      c.hour ?? 0, c.minute ?? 0, c.second ?? 0)
    }

    /// "<stamp>-<n>.jpg" (n < 1 counts as 1).
    static func fileName(stamp: String, index: Int) -> String {
        "\(stamp)-\(max(1, index)).\(fileExtension)"
    }

    static func fileName(for date: Date, index: Int, timeZone: TimeZone = .current) -> String {
        fileName(stamp: stamp(date, timeZone: timeZone), index: index)
    }

    /// n of a "<stamp>-<n>.jpg" name, nil for any other name.
    static func index(inFileName name: String) -> Int? {
        guard name.hasSuffix(".\(fileExtension)") else { return nil }
        let base = name.dropLast(fileExtension.count + 1)
        guard let dash = base.lastIndex(of: "-"), let n = Int(base[base.index(after: dash)...]), n >= 1,
              isStamp(base[..<dash]) else { return nil }
        return n
    }

    /// "yyyyMMdd-HHmmss" shape: 8 digits, a dash, 6 digits.
    static func isStamp(_ text: Substring) -> Bool {
        let chars = Array(text.utf8)
        guard chars.count == 15 else { return false }
        return chars.enumerated().allSatisfy { k, c in k == 8 ? c == UInt8(ascii: "-") : (c >= 0x30 && c <= 0x39) }
    }

    // MARK: - JPEG

    /// JPEG SOI marker + the start of the next marker.
    static func isJPEG(_ data: Data) -> Bool {
        data.count >= 3 && data.prefix(3).elementsEqual([0xFF, 0xD8, 0xFF])
    }

    /// `data` itself when it already is a JPEG, else the first image ImageIO decodes from it re-encoded as JPEG
    /// (orientation kept). nil when nothing decodes.
    static func jpegData(from data: Data, quality: Double = jpegQuality) -> Data? {
        if isJPEG(data) { return data }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(source) > 0,
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        var properties: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
        if let meta = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
           let orientation = meta[kCGImagePropertyOrientation] {
            properties[kCGImagePropertyOrientation] = orientation
        }
        return encodeJPEG(image, properties: properties)
    }

    static func encodeJPEG(_ image: CGImage, properties: [CFString: Any]) -> Data? {
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out as CFMutableData, UTType.jpeg.identifier as CFString,
                                                          1, nil) else { return nil }
        CGImageDestinationAddImage(dest, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }

    /// The dry run's stand-in for a camera still: a 640×480 diagonal test pattern whose hue depends on `index`
    /// (so the stills of one burst differ). Drawn by us, offscreen.
    static func syntheticJPEG(index: Int, width: Int = 640, height: Int = 480) -> Data? {
        guard width > 0, height > 0,
              let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
                                  bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        let hue = Double((max(1, index) - 1) % 6) / 6
        func rgb(_ h: Double, _ v: Double) -> CGColor {
            // HSV (s = 0.6) → RGB.
            let s = 0.6, i = Int(h * 6) % 6, f = h * 6 - Double(Int(h * 6))
            let p = v * (1 - s), q = v * (1 - f * s), t = v * (1 - (1 - f) * s)
            let (r, g, b): (Double, Double, Double) = [(v, t, p), (q, v, p), (p, v, t), (p, q, v), (t, p, v), (v, p, q)][i]
            return CGColor(srgbRed: r, green: g, blue: b, alpha: 1)
        }
        ctx.setFillColor(rgb(hue, 0.35))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.setFillColor(rgb(hue, 0.85))
        let band = max(1, width / 10)
        for k in stride(from: -height, to: width, by: band * 2) {
            ctx.beginPath()
            ctx.move(to: CGPoint(x: k, y: 0))
            ctx.addLine(to: CGPoint(x: k + band, y: 0))
            ctx.addLine(to: CGPoint(x: k + band + height, y: height))
            ctx.addLine(to: CGPoint(x: k + height, y: height))
            ctx.closePath()
            ctx.fillPath()
        }
        guard let image = ctx.makeImage() else { return nil }
        return encodeJPEG(image, properties: [kCGImageDestinationLossyCompressionQuality: jpegQuality])
    }

    // MARK: - Writing

    /// Creates `directory` (and missing parents, 0700) if needed.
    static func ensureDirectory(_ directory: URL) throws {
        if isDirectory(directory) { return }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
    }

    /// Writes `data` as `<stamp>-<n>.jpg` in `directory` with the first free n ≥ `index`; returns the file.
    @discardableResult
    static func save(_ data: Data, in directory: URL, stamp: String, index: Int) throws -> URL {
        try ensureDirectory(directory)
        let temp = directory.appendingPathComponent(".slapper-\(UUID().uuidString).partial", isDirectory: false)
        try writeNew(data, to: temp)
        var published = false
        defer { if !published { unlink(temp.path) } }
        let first = max(1, index)
        for n in first..<(first + maxNameProbes) {
            let target = directory.appendingPathComponent(fileName(stamp: stamp, index: n), isDirectory: false)
            if renamex_np(temp.path, target.path, UInt32(RENAME_EXCL)) == 0 {
                published = true
                return target
            }
            let err = errno
            if err == EEXIST { continue }
            guard err == ENOTSUP || err == EINVAL || err == ENOSYS else { throw IntruderPhotoError.posix("rename", err) }
            // A file system without exclusive rename: create the final name exclusively instead (not atomic, but
            // still never replaces or follows anything).
            do {
                try writeNew(data, to: target)
                return target
            } catch IntruderPhotoError.posix(_, EEXIST) {
                continue
            }
        }
        throw IntruderPhotoError.noFreeName
    }

    /// Creates `url` exclusively (O_EXCL | O_NOFOLLOW), mode exactly 0600, writes everything and fsyncs.
    /// Removes the file again if anything fails after it was created.
    static func writeNew(_ data: Data, to url: URL) throws {
        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600))
        guard fd >= 0 else { throw IntruderPhotoError.posix("open", errno) }
        var ok = false
        defer {
            close(fd)
            if !ok { unlink(url.path) }
        }
        guard fchmod(fd, 0o600) == 0 else { throw IntruderPhotoError.posix("fchmod", errno) }
        try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard var p = raw.baseAddress else { return }
            var left = raw.count
            while left > 0 {
                let n = write(fd, p, left)
                if n < 0 {
                    if errno == EINTR { continue }
                    throw IntruderPhotoError.posix("write", errno)
                }
                left -= n
                p += n
            }
        }
        guard fsync(fd) == 0 else { throw IntruderPhotoError.posix("fsync", errno) }
        ok = true
    }
}
