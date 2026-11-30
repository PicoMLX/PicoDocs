import ZIPFoundation

/// The component paths are relative to the package, even when the package is
/// the single top-level directory in a ZIP attachment.
struct IWAPackageIndex {
    private var isPresent = false
    private(set) var loose: [(path: String, entry: Entry)] = []
    private(set) var nested: Entry?

    static func scan(_ archive: Archive, budget: inout IWAComponentBudget) throws -> Self {
        var root = Self()
        var wrapped = Self()
        var folder: Substring?
        var sharesFolder = true
        for entry in archive {
            let path = entry.path
            try budget.scan(path)
            root.add(entry, path: path[...])
            guard sharesFolder else { continue }
            guard let slash = path.firstIndex(of: "/"), slash != path.startIndex else {
                sharesFolder = false
                continue
            }
            let top = path[..<slash]
            guard folder == nil || folder == top else {
                sharesFolder = false
                continue
            }
            folder = top
            wrapped.add(entry, path: path[path.index(after: slash)...])
        }
        return root.isPresent || !sharesFolder ? root : wrapped
    }

    private mutating func add(_ entry: Entry, path: Substring) {
        if path == "Index.zip" {
            isPresent = true
            if nested == nil { nested = entry }
        } else if path.hasPrefix("Index/") {
            isPresent = true
            if entry.type == .file, path.hasSuffix(".iwa") {
                loose.append((String(path), entry))
            }
        }
    }
}
