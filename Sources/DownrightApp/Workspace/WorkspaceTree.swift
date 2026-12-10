import Foundation

struct WorkspaceTree {
    final class Item {
        let name: String
        let relativePath: String
        let entry: WorkspaceIndexEntry?
        fileprivate(set) var children: [Item] = []

        init(name: String, relativePath: String, entry: WorkspaceIndexEntry? = nil) {
            self.name = name
            self.relativePath = relativePath
            self.entry = entry
        }

        var isFolder: Bool { entry == nil }
    }

    let roots: [Item]
    let filesByID: [String: Item]
    let foldersByPath: [String: Item]

    init(entries: [WorkspaceIndexEntry]) {
        var roots: [Item] = []
        var files: [String: Item] = [:]
        var folders: [String: Item] = [:]

        for entry in entries {
            let components = entry.relativePath.split(separator: "/")
            guard let filename = components.last else { continue }
            var parent: Item?
            var folderPath = ""
            for component in components.dropLast() {
                if !folderPath.isEmpty { folderPath += "/" }
                folderPath += component
                if let folder = folders[folderPath] {
                    parent = folder
                    continue
                }
                let folder = Item(name: String(component), relativePath: folderPath)
                if let parent { parent.children.append(folder) }
                else { roots.append(folder) }
                folders[folderPath] = folder
                parent = folder
            }
            let file = Item(name: String(filename), relativePath: entry.relativePath, entry: entry)
            if let parent { parent.children.append(file) }
            else { roots.append(file) }
            files[entry.id] = file
        }

        for folder in folders.values {
            folder.children.sort(by: Self.ordered)
        }
        self.roots = roots.sorted(by: Self.ordered)
        filesByID = files
        foldersByPath = folders
    }

    func ancestors(of item: Item) -> [Item] {
        var path = ""
        return item.relativePath.split(separator: "/").dropLast().compactMap { component in
            if !path.isEmpty { path += "/" }
            path += component
            return foldersByPath[path]
        }
    }

    private static func ordered(_ lhs: Item, _ rhs: Item) -> Bool {
        if lhs.isFolder != rhs.isFolder { return lhs.isFolder }
        return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
    }
}
