import Foundation

extension String {
    /// Writes the text into a file (UTF-8). An existing file is replaced in one step, like `write(to:atomically:)`, but it keeps
    /// what the Finder shows about it: tags, color label, comment (all extended attributes), access rights and creation date.
    /// The modification date is the current time (callers that want to keep the old one set it again afterwards).
    func writeKeepingMetadata(to target: URL) throws {
        let fm = FileManager.default
        let url = target.resolvingSymlinksInPath()               // an alias link stays a link; the file it points to is written
        guard fm.fileExists(atPath: url.path) else { try write(to: url, atomically: true, encoding: .utf8); return }
        // the new text goes into a hidden file next to the original, gets the original's metadata, then takes its place
        let tmp = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString.prefix(8)).gpxorg")
        do {
            try write(to: tmp, atomically: false, encoding: .utf8)
            _ = copyfile(url.path, tmp.path, nil, copyfile_flags_t(COPYFILE_XATTR | COPYFILE_ACL))
            if let old = try? fm.attributesOfItem(atPath: url.path) {
                var keep: [FileAttributeKey: Any] = [:]
                if let c = old[.creationDate] { keep[.creationDate] = c }
                if let p = old[.posixPermissions] { keep[.posixPermissions] = p }
                if !keep.isEmpty { try? fm.setAttributes(keep, ofItemAtPath: tmp.path) }
            }
            guard rename(tmp.path, url.path) == 0 else { throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: url.path]) }
        } catch {
            try? fm.removeItem(at: tmp)
            throw error
        }
    }
}
