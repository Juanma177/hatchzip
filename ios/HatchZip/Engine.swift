import Foundation

/// What `hz_inspect` returns. Every field but `ok` is optional, since a
/// failure carries only `kind` and `error`.
struct SpacePlan: Decodable {
    var free: UInt64 = 0
    var needed: UInt64 = 0
    var keepFree: UInt64 = 0
    var fits: Bool = false
    var freeAfter: UInt64 = 0
    var normalNeeds: UInt64 = 0
    var inPlaceNeeds: UInt64 = 0
    var normalFits: Bool = false
    var inPlaceFits: Bool = false
    var reclaims: Bool = true
    var solidBlockBound: Bool = false
    var archiveKeptWhole: Bool = false
}

struct Entry: Decodable, Identifiable, Hashable {
    var path: String
    var size: UInt64
    var dir: Bool
    var id: String { path }
}

struct Inspection: Decodable {
    var ok: Bool
    var kind: String? = nil
    var error: String? = nil
    var state: String? = nil
    var name: String? = nil
    var format: String? = nil
    var entries: Int? = nil
    var totalSize: UInt64? = nil
    var remaining: UInt64? = nil
    var encrypted: Bool? = nil
    var output: String? = nil
    var keep: Bool? = nil
    var selected: Bool? = nil
    var plan: SpacePlan? = nil
    var planKeep: SpacePlan? = nil
    var inPlaceRefusal: String? = nil
    var existing: Int? = nil
    var list: [Entry]? = nil
}

struct ExtractResult: Decodable {
    var ok: Bool
    var kind: String? = nil
    var error: String? = nil
    var outcome: String? = nil
    var output: String? = nil
    var entries: Int? = nil
    var kept: Bool? = nil
    var skipped: Int? = nil
    var warning: String? = nil
    var saved: Bool? = nil
    var count: Int? = nil
}

/// The Rust engine (crates/ios), called through hatchzip.h. Both calls block,
/// so they run off the main thread.
enum Engine {
    static func inspect(_ path: String, password: String?, keepFree: UInt64) -> Inspection {
        let raw = path.withCString { a in
            withOptionalCString(password) { p in hz_inspect(a, p, keepFree) }
        }
        return decode(raw) ?? Inspection(ok: false, kind: "other", error: "The engine gave no answer.")
    }

    /// `existing`: 0 refuse, 1 replace, 2 keep the files already there.
    static func extract(_ path: String, password: String?, keepArchive: Bool, existing: UInt32, keepFree: UInt64) -> ExtractResult {
        let raw = path.withCString { a in
            withOptionalCString(password) { p in hz_extract(a, p, keepArchive, existing, keepFree) }
        }
        return decode(raw) ?? ExtractResult(ok: false, kind: "other", error: "The engine gave no answer.")
    }

    static func progress() -> HzProgress {
        var p = HzProgress()
        hz_progress(&p)
        return p
    }

    static func stop() {
        hz_stop()
    }

    private static func decode<T: Decodable>(_ raw: UnsafeMutablePointer<CChar>?) -> T? {
        guard let raw else { return nil }
        let text = String(cString: raw)
        hz_string_free(raw)
        return try? JSONDecoder().decode(T.self, from: Data(text.utf8))
    }

    private static func withOptionalCString<R>(_ s: String?, _ body: (UnsafePointer<CChar>?) -> R) -> R {
        if let s, !s.isEmpty {
            return s.withCString { body($0) }
        }
        return body(nil)
    }
}

enum Format {
    static func bytes(_ n: UInt64) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(clamping: n), countStyle: .file)
    }
}

enum Settings {
    static let reserveKey = "reserveGB"
    static let defaultReserveGB = 1.0

    /// Free space every extraction leaves untouched, so iOS itself never runs out.
    static var reserveBytes: UInt64 {
        let gb = UserDefaults.standard.object(forKey: reserveKey) as? Double ?? defaultReserveGB
        return UInt64(max(0, gb) * 1_000_000_000)
    }
}
