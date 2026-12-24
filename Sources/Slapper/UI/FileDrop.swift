// FileDrop.swift — file URLs from a drag-and-drop (Finder files and folders), delivered on the main actor in
// the order they were dropped.
import AppKit
import Foundation
import UniformTypeIdentifiers

enum FileDrop {
    static let acceptedTypes: [UTType] = [.fileURL]

    /// Loads every provider's file URL; `completion` runs once on the main actor (possibly with []).
    static func loadURLs(from providers: [NSItemProvider], completion: @escaping @MainActor @Sendable ([URL]) -> Void) {
        let relevant = providers.filter { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }
        let slots = Slots(count: relevant.count)
        let group = DispatchGroup()
        for (index, provider) in relevant.enumerated() {
            group.enter()
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                if let url, url.isFileURL { slots.set(index, url) }
                group.leave()
            }
        }
        group.notify(queue: .main) {
            MainActor.assumeIsolated { completion(slots.urls) }
        }
    }

    /// Order-preserving result slots filled from the providers' callback threads.
    private final class Slots: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [URL?]

        init(count: Int) { values = Array(repeating: nil, count: count) }

        func set(_ index: Int, _ url: URL) {
            lock.lock(); defer { lock.unlock() }
            values[index] = url
        }

        var urls: [URL] {
            lock.lock(); defer { lock.unlock() }
            return values.compactMap { $0 }
        }
    }
}
