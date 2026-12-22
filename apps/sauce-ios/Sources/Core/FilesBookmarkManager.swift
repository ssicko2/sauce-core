import Foundation
import UniformTypeIdentifiers

// Indexing and changes to the list of bookmarks are serialized on this actor.
// Reads reopen the matching grant for the entire synchronous Rust operation.
actor FilesBookmarkManager {
    private static let bookmarkKey = "sauce.linked-folders.v1"
    private static let extensions = ["mp3", "m4a", "wav", "flac", "aiff", "aif", "ogg", "aac", "opus"]
    static var audioTypes: [UTType] {
        [.audio] + extensions.compactMap { UTType(filenameExtension: $0) }
    }
    private let documents: URL
    private let core: SauceCore

    init(documents: URL, core: SauceCore) {
        self.documents = documents
        self.core = core
    }

    private static var bookmarks: [Data] {
        get { UserDefaults.standard.array(forKey: bookmarkKey) as? [Data] ?? [] }
        set { UserDefaults.standard.set(newValue, forKey: bookmarkKey) }
    }

    private static func resolve(_ data: Data, stale: inout Bool) throws -> URL {
        try URL(resolvingBookmarkData: data, options: [], relativeTo: nil,
                bookmarkDataIsStale: &stale)
    }

    private static func scoped<T>(_ url: URL, _ body: () throws -> T) rethrows -> T {
        let granted = url.startAccessingSecurityScopedResource()
        defer { if granted { url.stopAccessingSecurityScopedResource() } }
        return try body()
    }

    private static func canonical(_ url: URL) -> String {
        url.standardizedFileURL.resolvingSymlinksInPath().path
    }

    private static func openGrant(for path: String) -> URL? {
        for data in bookmarks {
            var stale = false
            guard let url = try? resolve(data, stale: &stale) else { continue }
            guard url.startAccessingSecurityScopedResource() else { continue }
            if canonical(URL(fileURLWithPath: path)).hasPrefix(canonical(url) + "/") { return url }
            url.stopAccessingSecurityScopedResource()
        }
        return nil
    }

    static func withScopedAccess<T>(for path: String, _ work: () throws -> T) rethrows -> T {
        let grant = openGrant(for: path)
        defer { grant?.stopAccessingSecurityScopedResource() }
        return try work()
    }

    static func withScopedExport<T>(for path: String, _ work: () async throws -> T) async rethrows -> T {
        let grant = openGrant(for: path)
        defer { grant?.stopAccessingSecurityScopedResource() }
        return try await work()
    }

    // A full outgoing manifest can read tracks in several linked folders.
    // Release every grant when the synchronous QUIC operation returns.
    static func withLibraryAccess<T>(_ work: () throws -> T) rethrows -> T {
        let open = bookmarks.compactMap { data -> URL? in
            var stale = false
            guard let url = try? resolve(data, stale: &stale),
                  url.startAccessingSecurityScopedResource() else { return nil }
            return url
        }
        defer { for url in open { url.stopAccessingSecurityScopedResource() } }
        return try work()
    }

    static func readSelection(_ url: URL) throws -> Data {
        try scoped(url) {
            var problem: NSError?
            var contents: Result<Data, Error>?
            NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &problem) { source in
                contents = Result { try Data(contentsOf: source) }
            }
            if let problem { throw problem }
            guard let contents else { throw CocoaError(.fileReadUnknown) }
            return try contents.get()
        }
    }

    func link(_ folder: URL) throws -> [String] {
        try Self.scoped(folder) {
            let bookmark = try folder.bookmarkData(options: .minimalBookmark,
                                                   includingResourceValuesForKeys: nil, relativeTo: nil)
            var records = Self.bookmarks.filter { data in
                var stale = false
                guard let old = try? Self.resolve(data, stale: &stale) else { return true }
                return old.standardizedFileURL != folder.standardizedFileURL
            }
            records.append(bookmark)
            Self.bookmarks = records
        }
        return try refresh()
    }

    private func scanDocuments() throws -> [String] {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey]
        let children = try FileManager.default.contentsOfDirectory(
            at: documents, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles])
        var issues = [String]()
        for url in children {
            // Sync already publishes the sender's UUID, metadata and exact revision.
            guard url.lastPathComponent.lowercased() != "synced" else { continue }
            do {
                let info = try url.resourceValues(forKeys: keys)
                guard info.isSymbolicLink != true else { continue }
                if info.isDirectory == true {
                    let result = try core.scanDirectory(dirPath: url.path, kind: .song)
                    issues.append(contentsOf: result.errors)
                } else if info.isRegularFile == true && Self.extensions.contains(url.pathExtension.lowercased()) {
                    _ = try core.importLocalFile(audioPath: url.path, kind: .song)
                }
            } catch {
                issues.append("\(url.lastPathComponent) • \(error.localizedDescription)")
            }
        }
        return issues
    }

    func refresh() throws -> [String] {
        var issues = try scanDocuments()
        var records = Self.bookmarks
        let root = Self.canonical(documents)
        for index in records.indices {
            do {
                var stale = false
                let url = try Self.resolve(records[index], stale: &stale)
                try Self.scoped(url) {
                    if stale {
                        records[index] = try url.bookmarkData(options: .minimalBookmark,
                                                              includingResourceValuesForKeys: nil, relativeTo: nil)
                    }
                    let path = Self.canonical(url)
                    guard path != root, !path.hasPrefix(root + "/") else { return }
                    let result = try core.scanDirectory(dirPath: url.path, kind: .song)
                    issues.append(contentsOf: result.errors)
                }
            } catch {
                issues.append("Link this folder again in Files. \(error.localizedDescription)")
            }
        }
        Self.bookmarks = records
        return issues
    }

    func importFiles(_ urls: [URL]) throws -> [String] {
        let fm = FileManager.default
        let imports = documents.appendingPathComponent("Imports", isDirectory: true)
        try fm.createDirectory(at: imports, withIntermediateDirectories: true)
        var issues = [String]()
        for url in urls {
            do {
                try Self.scoped(url) {
                    let local = Self.canonical(url)
                    let root = Self.canonical(documents)
                    if local.hasPrefix(root + "/Synced/") { return }
                    if local.hasPrefix(root + "/") {
                        _ = try core.importLocalFile(audioPath: local, kind: .song)
                        return
                    }
                    let ext = url.pathExtension
                    let stem = url.deletingPathExtension().lastPathComponent
                    var target = imports.appendingPathComponent(url.lastPathComponent)
                    var suffix = 2
                    while fm.fileExists(atPath: target.path) {
                        if fm.contentsEqual(atPath: url.path, andPath: target.path) {
                            _ = try core.importLocalFile(audioPath: target.path, kind: .song)
                            return
                        }
                        target = imports.appendingPathComponent("\(stem) (\(suffix)).\(ext)")
                        suffix += 1
                    }
                    // Coordinate the read so a Files provider can download a placeholder.
                    var coordinationError: NSError?
                    var copyError: Error?
                    NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinationError) { source in
                        do { try fm.copyItem(at: source, to: target) }
                        catch { copyError = error }
                    }
                    if let coordinationError { throw coordinationError }
                    if let copyError { throw copyError }
                    do { _ = try core.importLocalFile(audioPath: target.path, kind: .song) }
                    catch {
                        try? fm.removeItem(at: target)
                        throw error
                    }
                }
            } catch {
                issues.append("\(url.lastPathComponent) • \(error.localizedDescription)")
            }
        }
        return issues
    }
}
