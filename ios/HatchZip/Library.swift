import Foundation
import SwiftUI

struct ArchiveFile: Identifiable, Hashable {
    let url: URL
    let size: Int64
    /// A HatchZip journal sits next to it: an extraction was started.
    let inProgress: Bool
    /// The journal is there but the archive is gone: only the cleanup is left.
    let interrupted: Bool

    var id: String { url.path }
    var name: String { url.lastPathComponent }
}

struct Folder: Identifiable, Hashable {
    let url: URL
    let name: String
    let isHome: Bool
    var id: String { url.path }
}

/// The folders HatchZip looks in: its own Documents folder, which the Files
/// app shows under On My iPhone, plus any folder the person picked, kept as
/// a security-scoped bookmark so access survives a relaunch.
final class Library: ObservableObject {
    @Published private(set) var folders: [Folder] = []
    /// Bumped whenever folder contents may have changed.
    @Published private(set) var revision = 0
    @Published var message: String?

    private let bookmarksKey = "folderBookmarks"
    private var accessing: Set<String> = []

    /// LiveContainer runs this app inside its own, with HOME and Documents
    /// redirected to a folder under LiveContainer's data, so there is no
    /// On My iPhone > HatchZip folder. It sets LC_HOME_PATH for every app it runs.
    static let inLiveContainer = ProcessInfo.processInfo.environment["LC_HOME_PATH"] != nil

    static var documents: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    init() {
        // Makes the folder show up in the Files app straight away.
        let readme = Self.documents.appendingPathComponent("Put archives here.txt")
        if !FileManager.default.fileExists(atPath: readme.path) {
            try? "Copy or move archives into this folder, then open HatchZip to extract them in place.\n"
                .write(to: readme, atomically: true, encoding: .utf8)
        }
        reloadFolders()
    }

    func refresh() {
        revision += 1
    }

    // MARK: Folders

    private var bookmarks: [String: Data] {
        get { UserDefaults.standard.dictionary(forKey: bookmarksKey) as? [String: Data] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: bookmarksKey) }
    }

    func reloadFolders() {
        var list = [Folder(url: Self.documents, name: Self.inLiveContainer ? "HatchZip (in LiveContainer)" : "HatchZip (On My iPhone)", isHome: true)]
        var stored = bookmarks
        for (key, data) in stored.sorted(by: { $0.key < $1.key }) {
            var stale = false
            guard let url = try? URL(resolvingBookmarkData: data, options: [], relativeTo: nil, bookmarkDataIsStale: &stale) else {
                continue
            }
            if !accessing.contains(url.path), url.startAccessingSecurityScopedResource() {
                accessing.insert(url.path)
            }
            if stale, let renewed = try? url.bookmarkData() {
                stored[key] = renewed
            }
            if !list.contains(where: { $0.url.path == url.path }) {
                list.append(Folder(url: url, name: url.lastPathComponent, isHome: false))
            }
        }
        bookmarks = stored
        folders = list
        refresh()
    }

    func addFolder(_ url: URL) {
        guard url.startAccessingSecurityScopedResource() else {
            message = "HatchZip was not given access to \(url.lastPathComponent)."
            return
        }
        accessing.insert(url.path)
        do {
            let data = try url.bookmarkData()
            var stored = bookmarks
            stored[url.path] = data
            bookmarks = stored
            reloadFolders()
        } catch {
            message = "Could not remember \(url.lastPathComponent): \(error.localizedDescription)"
        }
    }

    func removeFolder(_ folder: Folder) {
        var stored = bookmarks
        stored = stored.filter { key, data in
            if key == folder.url.path { return false }
            var stale = false
            let url = try? URL(resolvingBookmarkData: data, options: [], relativeTo: nil, bookmarkDataIsStale: &stale)
            return url?.path != folder.url.path
        }
        bookmarks = stored
        if accessing.remove(folder.url.path) != nil {
            folder.url.stopAccessingSecurityScopedResource()
        }
        reloadFolders()
    }

    // MARK: Files

    /// Moves files into HatchZip's own folder. A move within the same disk
    /// takes no extra space, which is the point of extracting in place; a copy
    /// is the fallback when the other location refuses a move.
    func importFiles(_ urls: [URL]) {
        var moved = 0, copied = 0
        var failures: [String] = []
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let source = url.standardizedFileURL
            if source.deletingLastPathComponent().path == Self.documents.standardizedFileURL.path {
                continue
            }
            let target = Self.unique(Self.documents.appendingPathComponent(url.lastPathComponent))
            do {
                try FileManager.default.moveItem(at: source, to: target)
                moved += 1
            } catch {
                do {
                    try FileManager.default.copyItem(at: source, to: target)
                    copied += 1
                } catch {
                    failures.append("\(url.lastPathComponent): \(error.localizedDescription)")
                }
            }
        }
        var parts: [String] = []
        if moved > 0 { parts.append("Moved \(moved) file(s) into the HatchZip folder.") }
        if copied > 0 { parts.append("Copied \(copied) file(s), since their location does not allow moving them out. Delete the originals if you need the space.") }
        if !failures.isEmpty { parts.append("Failed: " + failures.joined(separator: "; ")) }
        if !parts.isEmpty { message = parts.joined(separator: "\n\n") }
        refresh()
    }

    /// A file opened in HatchZip from the Files app or another app's share sheet.
    func receive(_ url: URL) {
        importFiles([url])
    }

    private static func unique(_ url: URL) -> URL {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return url }
        let dir = url.deletingLastPathComponent()
        let ext = url.pathExtension
        let stem = url.deletingPathExtension().lastPathComponent
        var n = 2
        while true {
            let name = ext.isEmpty ? "\(stem) (\(n))" : "\(stem) (\(n)).\(ext)"
            let candidate = dir.appendingPathComponent(name)
            if !fm.fileExists(atPath: candidate.path) { return candidate }
            n += 1
        }
    }

    // MARK: Listing

    static let archiveExtensions: Set<String> = [
        "zip", "7z", "rar", "tar", "gz", "tgz", "bz2", "tbz", "tbz2", "xz", "txz", "zst", "tzst",
    ]

    /// Lists each archive once: `game.7z.002` and `game.part2.rar` are later
    /// volumes of a set, opened through the first one.
    static func isFirstVolume(_ name: String) -> Bool {
        let lower = name.lowercased()
        if lower.hasPrefix(".") || lower.contains(".hatchzip") { return false }
        let ext = (lower as NSString).pathExtension
        if ext == "rar" {
            let stem = (lower as NSString).deletingPathExtension
            if let r = stem.range(of: ".part", options: .backwards) {
                let digits = stem[r.upperBound...]
                if !digits.isEmpty, digits.allSatisfy({ $0.isASCII && $0.isNumber }) {
                    return Int(digits) == 1
                }
            }
            return true
        }
        if ext.count == 3, ext.allSatisfy({ $0.isASCII && $0.isNumber }) {
            return ext == "001"
        }
        return archiveExtensions.contains(ext)
    }

    static func archives(in folder: URL) -> [ArchiveFile] {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: folder.path) else { return [] }
        let present = Set(names)
        var out: [ArchiveFile] = []
        for name in names {
            if name.hasSuffix(".hatchzip") {
                let archiveName = String(name.dropLast(".hatchzip".count))
                if !present.contains(archiveName) {
                    out.append(ArchiveFile(url: folder.appendingPathComponent(archiveName), size: 0, inProgress: true, interrupted: true))
                }
                continue
            }
            guard isFirstVolume(name) else { continue }
            let url = folder.appendingPathComponent(name)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else { continue }
            let attributes = try? fm.attributesOfItem(atPath: url.path)
            let size = (attributes?[.size] as? NSNumber)?.int64Value ?? 0
            out.append(ArchiveFile(url: url, size: size, inProgress: present.contains(name + ".hatchzip"), interrupted: false))
        }
        return out.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }
}
