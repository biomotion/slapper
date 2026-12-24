// SettingsTreeDecoder.swift — the JSON-tree plumbing behind SettingsCodecV2.decode (docs/ARCHITECTURE.md §6):
// deep merge of a stored document over the defaults' document, and the leaf-by-leaf fallback when the merged
// document still does not decode. Generic over the decoded type; works on JSONSerialization trees.
import Foundation

struct SettingsTreeDecoder<T: Decodable> {
    typealias Object = [String: Any]

    /// JSON object of T's default value. Nil optionals are absent from it (synthesized Codable skips them).
    let defaults: Object
    /// True for a default sub-object that is one value rather than a struct, so a stored value replaces it
    /// whole instead of being merged key by key (enums with associated values, e.g. SoundRef).
    let isAtomic: (Object) -> Bool

    init(defaults: Object, isAtomic: @escaping (Object) -> Bool = { _ in false }) {
        self.defaults = defaults
        self.isAtomic = isAtomic
    }

    /// Merged decode first; if that fails, absorbs the stored document subtree by subtree.
    /// Never nil when `defaults` itself decodes.
    func decode(_ stored: Object) -> T? {
        if let value = Self.value(of: merge(defaults, stored) as? Object) { return value }
        var accepted = defaults
        for key in stored.keys.sorted() {
            absorb(stored[key]!, at: [key], defaultNode: defaults[key], into: &accepted)
        }
        return Self.value(of: accepted)
    }

    // MARK: Merge

    /// Struct objects merge key by key (stored wins). Keys absent from the defaults are carried along: a nil
    /// optional and a map entry are absent there too, and the decoder ignores keys that are really unknown,
    /// so they never reach the result. Arrays, scalars, null and atomic objects replace the default.
    func merge(_ base: Any?, _ stored: Any) -> Any {
        guard let base = mergeable(base), let stored = stored as? Object else { return stored }
        var out = base
        for (key, value) in stored { out[key] = merge(base[key], value) }
        return out
    }

    private func mergeable(_ node: Any?) -> Object? {
        guard let object = node as? Object, !isAtomic(object) else { return nil }
        return object
    }

    // MARK: Leaf-by-leaf fallback

    /// Tries `stored` (merged over the default) at `path`. On failure: a struct object (or an object with no
    /// default, i.e. a map entry or a nil optional) is absorbed key by key; an array keeps the elements that
    /// decode on their own (order preserved); anything else keeps the default.
    /// Invariant: `accepted` always decodes (it starts as the defaults and only takes decoding trials).
    private func absorb(_ stored: Any, at path: [String], defaultNode: Any?, into accepted: inout Object) {
        var trial = accepted
        Self.set(merge(defaultNode, stored), at: path[...], in: &trial)
        if Self.value(of: trial) != nil { accepted = trial; return }

        if let object = stored as? Object, defaultNode == nil || mergeable(defaultNode) != nil {
            let defaultObject = defaultNode as? Object
            if defaultObject == nil {
                // A map entry: keep it (with its broken fields at their defaults) if an empty one decodes.
                var empty = accepted
                Self.set(Object(), at: path[...], in: &empty)
                if Self.value(of: empty) != nil { accepted = empty }
            }
            for key in object.keys.sorted() {
                absorb(object[key]!, at: path + [key], defaultNode: defaultObject?[key], into: &accepted)
            }
        } else if let array = stored as? [Any] {
            var base = accepted
            Self.set([Any](), at: path[...], in: &base)
            guard Self.value(of: base) != nil else { return }      // not an array field: keep the default
            // Elements decode independently, so each is checked alone (linear, not quadratic, in the count).
            let kept = array.filter { element in
                var single = base
                Self.set([element], at: path[...], in: &single)
                return Self.value(of: single) != nil
            }
            Self.set(kept, at: path[...], in: &base)
            if Self.value(of: base) != nil { accepted = base }
        }
    }

    // MARK: Helpers

    static func value(of tree: Object?) -> T? {
        guard let tree, JSONSerialization.isValidJSONObject(tree),
              let data = try? JSONSerialization.data(withJSONObject: tree) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    /// Sets `value` at `path`, creating (or replacing non-object) intermediate nodes.
    static func set(_ value: Any, at path: ArraySlice<String>, in object: inout Object) {
        guard let key = path.first else { return }
        if path.count == 1 { object[key] = value; return }
        var child = object[key] as? Object ?? [:]
        set(value, at: path.dropFirst(), in: &child)
        object[key] = child
    }

    /// Parses `data` as a JSON object (nil for anything else, including top-level arrays and fragments).
    static func object(from data: Data) -> Object? {
        (try? JSONSerialization.jsonObject(with: data)) as? Object
    }

    /// JSON object of an Encodable value.
    static func object<E: Encodable>(encoding value: E) -> Object? {
        guard let data = try? JSONEncoder().encode(value) else { return nil }
        return object(from: data)
    }
}
