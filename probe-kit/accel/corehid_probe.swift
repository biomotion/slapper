// corehid_probe.swift — Step 1: does the public CoreHID API stream SPU accel reports
// WITHOUT any IORegistry wake?  Read-only: no property writes of any kind.
//
// build: swiftc -O -swift-version 5 corehid_probe.swift -o corehid_probe
// run:   ./corehid_probe [seconds=5] [usage=3]
import Foundation
import CoreHID

setvbuf(stdout, nil, _IOLBF, 0)
let args = CommandLine.arguments
let seconds = args.count > 1 ? (Double(args[1]) ?? 5) : 5
let usage = args.count > 2 ? (UInt16(args[2]) ?? 3) : 3

// Hard safety timeout: the process always exits on its own.
DispatchQueue.main.asyncAfter(deadline: .now() + seconds + 15) {
    print("HARD TIMEOUT reached, exiting"); exit(3)
}

final class Stats: @unchecked Sendable {
    let lock = NSLock()
    var reports = 0
    var lengths: [Int: Int] = [:]
    var firstHex: [String] = []
    var matched = 0
    var startedAt: Date?
    func add(_ d: Data) {
        lock.lock(); defer { lock.unlock() }
        reports += 1
        lengths[d.count, default: 0] += 1
        if firstHex.count < 5 { firstHex.append(d.map { String(format: "%02x", $0) }.joined(separator: " ")) }
    }
    func noteMatched() { lock.lock(); matched += 1; lock.unlock() }
    func markStart() { lock.lock(); startedAt = Date(); lock.unlock() }
    func dump(_ tag: String) {
        lock.lock(); defer { lock.unlock() }
        print("[\(tag)] matched=\(matched) reports=\(reports) lengths=\(lengths)")
        for (i, h) in firstHex.enumerated() { print("  r\(i): \(h)") }
    }
}
let stats = Stats()

func finish() -> Never {
    stats.dump("final after \(seconds)s")
    exit(0)
}

Task {
    let manager = HIDDeviceManager()
    let criteria = HIDDeviceManager.DeviceMatchingCriteria(
        primaryUsage: HIDUsage(page: 0xFF00, usage: usage), transport: .spu)
    do {
        for try await note in await manager.monitorNotifications(matchingCriteria: [criteria]) {
            guard case .deviceMatched(let ref) = note else { print("notification: \(note)"); continue }
            stats.noteMatched()
            guard let client = HIDDeviceClient(deviceReference: ref) else {
                print("HIDDeviceClient(deviceReference:) returned nil for \(ref)"); continue
            }
            let product = await client.product ?? "?"
            let transport = await client.transport.map { "\($0)" } ?? "?"
            let builtIn = await client.isBuiltIn
            let pu = await client.primaryUsage, vid = await client.vendorID, pid = await client.productID
            let desc = await client.descriptor
            print("matched \(ref): product=\(product) transport=\(transport) builtIn=\(builtIn) "
                  + "primaryUsage=\(pu) vid=0x\(String(vid, radix: 16)) pid=0x\(String(pid, radix: 16)) "
                  + "descriptor=\(desc.map { String(format: "%02X", $0) }.joined(separator: " "))")
            // Start the counting window now that the device is matched.
            stats.markStart()
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { finish() }
            Task {
                do {
                    let stream = await client.monitorNotifications(
                        reportIDsToMonitor: [HIDReportID.allReports], elementsToMonitor: [])
                    print("monitorNotifications stream created; counting for \(seconds) s")
                    for try await ev in stream {
                        switch ev {
                        case .inputReport(_, let data, _): stats.add(data)
                        default: print("client notification: \(ev)")
                        }
                    }
                    print("client stream ended")
                } catch {
                    print("client stream threw: \(error) (\(String(reflecting: error)))")
                }
            }
        }
        print("manager stream ended")
    } catch {
        print("manager stream threw: \(error) (\(String(reflecting: error)))")
    }
}

// If nothing ever matches, still exit.
DispatchQueue.main.asyncAfter(deadline: .now() + seconds + 5) {
    stats.dump("no-match timeout"); exit(1)
}
dispatchMain()
