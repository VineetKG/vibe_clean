import Foundation

/// Folders of recordings, renders, screenshots and frame dumps inside your git repositories that git ignores:
/// output a tool or script wrote, not a project's assets, which git would track. They pile up pass after pass
/// (`captures/pass10` … `captures/pass17`), and the older passes are rarely opened again.
///
/// Only folders that are mostly media count, so a cache or a build folder that happens to hold a few images isn't
/// one. A folder is listed when it may not be needed anymore: a newer capture sits next to it, or nothing in it
/// changed for a month. The newest capture of a series that's still changing is left alone.
enum CaptureFolders {
    struct Capture: Sendable, Hashable {
        var url: URL
        /// Bytes on disk, everything in it.
        var size: Int64
        var mediaFiles: Int
        /// Last change to anything in it.
        var lastChange: Date?
        /// The newer capture next to it, when it's one of a series.
        var newerSibling: String?

        /// "a newer capture, pass17, is next to it" or "unchanged since March 2026"; nil when it may still be in use.
        func mayNotBeNeeded(now: Date = Date()) -> String? {
            if let newerSibling { return "a newer capture, \(newerSibling), is next to it" }
            guard let lastChange, now.timeIntervalSince(lastChange) >= CaptureFolders.untouchedFor else { return nil }
            return "unchanged since \(lastChange.formatted(.dateTime.month(.wide).year()))"
        }
    }

    /// File types that recordings, renders and frame dumps are made of.
    static let mediaExtensions: Set<String> = [
        "mov", "mp4", "m4v", "mkv", "avi", "webm", "gif",
        "png", "jpg", "jpeg", "heic", "webp", "tif", "tiff", "exr", "dpx", "dng", "raw",
        "wav", "aif", "aiff", "m4a", "mp3", "flac", "caf",
    ]

    /// Ignored folders that are build outputs, dependencies or caches, covered elsewhere or not media at all.
    static let skippedNames: Set<String> = Set(ProjectArtifacts.rules.map(\.folderName)).union([
        "dist", "build", "DerivedData", "venv", "__pycache__", "vendor", "coverage", "tmp", "cache", "Caches",
    ])

    /// A folder counts as captures when at least this share of its bytes is media.
    static let mediaShare = 0.8
    /// A folder of a series counts from this size.
    static let seriesMemberSize: Int64 = 100_000_000
    /// A capture with nothing newer next to it is listed when nothing in it changed for this long.
    static let untouchedFor: TimeInterval = 30 * 86_400

    /// Captures in these repositories of at least `minimumSize` that may not be needed anymore.
    static func find(
        inRepositories repositories: [URL], minimumSize: Int64, seriesMemberSize: Int64 = CaptureFolders.seriesMemberSize, now: Date = Date()
    ) -> [Capture] {
        repositories.flatMap { repository in
            ignoredFolders(in: repository).flatMap { captures(in: $0, minimumSize: minimumSize, seriesMemberSize: seriesMemberSize) }
        }
        .filter { $0.mayNotBeNeeded(now: now) != nil }
    }

    /// The main checkouts that hold these projects, once each. Linked worktrees are left out: Git worktrees
    /// offers them whole.
    static func repositories(holding projects: [URL], home: URL) -> [URL] {
        var seen = Set<String>()
        return projects.compactMap { project in
            guard let dotGit = GitWorktrees.dotGit(containing: project, home: home), FileInfo.isDirectory(dotGit) else { return nil }
            let root = dotGit.deletingLastPathComponent().standardizedFileURL
            return seen.insert(root.path).inserted ? root : nil
        }
    }

    /// Top-level folders git ignores in a repository, not hidden ones or skipped names.
    static func ignoredFolders(in repository: URL) -> [URL] {
        let arguments = ["-C", repository.path, "ls-files", "-z", "--others", "--ignored", "--exclude-standard", "--directory"]
        guard let output = try? CommandRunner.run("/usr/bin/git", arguments, timeout: 30), output.status == 0 else { return [] }
        return output.stdout.split(separator: "\0").compactMap { entry in
            // Folders end in a slash; single ignored files are left to the large-file search.
            guard entry.hasSuffix("/") else { return nil }
            let relative = String(entry.dropLast())
            let isSkipped = relative.split(separator: "/").contains { $0.hasPrefix(".") || skippedNames.contains(String($0)) }
            return isSkipped ? nil : repository.appendingPathComponent(relative, isDirectory: true)
        }
    }

    /// The folder as one capture, or, when it holds a series of captures, each one of them with the newest marked.
    static func captures(in folder: URL, minimumSize: Int64, seriesMemberSize: Int64) -> [Capture] {
        let tally = Tally(of: folder)
        let series = tally.children
            .filter { !$0.key.hasPrefix(".") && $0.value.isMostlyMedia && $0.value.bytes >= seriesMemberSize }
            .map { folder.appendingPathComponent($0.key, isDirectory: true) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        if series.count >= 2 {
            return markNewest(series.compactMap { capture(of: $0, tally: tally.children[$0.lastPathComponent]) })
        }
        guard tally.whole.isMostlyMedia, tally.whole.bytes >= minimumSize, let whole = capture(of: folder, tally: tally.whole) else {
            return []
        }
        return [whole]
    }

    /// Every capture but the most recently changed one names that one as newer.
    static func markNewest(_ series: [Capture]) -> [Capture] {
        guard let newest = series.max(by: { ($0.lastChange ?? .distantPast) < ($1.lastChange ?? .distantPast) }) else { return series }
        return series.map { capture in
            var capture = capture
            if capture.url != newest.url { capture.newerSibling = newest.url.lastPathComponent }
            return capture
        }
    }

    /// Sized again the way cleaning frees it: data shared with clones outside the folder doesn't count.
    private static func capture(of folder: URL, tally: Tally.Count?) -> Capture? {
        guard let tally else { return nil }
        return Capture(url: folder, size: DirectorySize.reclaimableSize(of: folder), mediaFiles: tally.mediaFiles, lastChange: tally.lastChange)
    }

    /// What a folder holds, as a whole and for each folder in it, from one walk.
    struct Tally {
        struct Count {
            var bytes: Int64 = 0
            var mediaBytes: Int64 = 0
            var mediaFiles = 0
            var lastChange: Date?

            var isMostlyMedia: Bool { bytes > 0 && Double(mediaBytes) / Double(bytes) >= CaptureFolders.mediaShare }

            mutating func add(bytes: Int64, isMedia: Bool, modified: Date?) {
                self.bytes += bytes
                if isMedia {
                    mediaBytes += bytes
                    mediaFiles += 1
                }
                if let modified, modified > lastChange ?? .distantPast { lastChange = modified }
            }
        }

        var whole = Count()
        /// By the name of the folder they're in, right inside the walked folder.
        var children: [String: Count] = [:]

        init(of folder: URL) {
            let keys: Set<URLResourceKey> = [.isRegularFileKey, .totalFileAllocatedSizeKey, .contentModificationDateKey]
            guard let walker = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: Array(keys)) else { return }
            let depth = folder.standardizedFileURL.pathComponents.count
            for case let url as URL in walker {
                guard let values = try? url.resourceValues(forKeys: keys), values.isRegularFile == true else { continue }
                let bytes = Int64(values.totalFileAllocatedSize ?? 0)
                let isMedia = CaptureFolders.mediaExtensions.contains(url.pathExtension.lowercased())
                whole.add(bytes: bytes, isMedia: isMedia, modified: values.contentModificationDate)
                let components = url.standardizedFileURL.pathComponents
                // Files right in the folder belong to no child.
                if components.count > depth + 1 {
                    children[components[depth], default: Count()].add(bytes: bytes, isMedia: isMedia, modified: values.contentModificationDate)
                }
            }
        }
    }
}
