import Foundation
import AppKit

/// App Sandbox: the program may only touch folders that the user has chosen in an Open dialog. Such a choice is kept as a
/// security-scoped bookmark, so that the folder (and everything below it) is still reachable at the next start.
enum ScopedAccess {
    /// Only the App Store build (App Sandbox) needs this; in the other build the functions do nothing.
    private static let key = "scopedBookmarks"                          // path -> bookmark data
    nonisolated(unsafe) private static var open: [String: URL] = [:]     // folders whose access is switched on

    /// The real home folder (inside the sandbox NSHomeDirectory() is the container of the program).
    static var realHome: URL {
        if let pw = getpwuid(getuid()), let d = pw.pointee.pw_dir { return URL(fileURLWithPath: String(cString: d), isDirectory: true) }
        return URL(fileURLWithPath: NSHomeDirectory())
    }

    /// Called with every folder or file that comes out of an Open dialog.
    static func remember(_ url: URL) {
        #if APPSTORE
        let path = url.standardizedFileURL.path
        // already covered by a folder that is open: nothing to add
        if open.keys.contains(where: { path == $0 || path.hasPrefix($0 == "/" ? "/" : $0 + "/") }) { return }
        guard let data = try? url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil) else { return }
        var all = (UserDefaults.standard.dictionary(forKey: key) as? [String: Data]) ?? [:]
        // folders below the new one are covered by it
        for k in all.keys where k.hasPrefix(path == "/" ? "/" : path + "/") { all[k] = nil; open[k]?.stopAccessingSecurityScopedResource(); open[k] = nil }
        all[path] = data
        UserDefaults.standard.set(all, forKey: key)
        if url.startAccessingSecurityScopedResource() { open[path] = url }
        #endif
    }

    /// At the start: switch the access to all remembered folders on again.
    static func restoreAll() {
        #if APPSTORE
        var all = (UserDefaults.standard.dictionary(forKey: key) as? [String: Data]) ?? [:]
        var changed = false
        for (path, data) in all {
            var stale = false
            guard let url = try? URL(resolvingBookmarkData: data, options: .withSecurityScope, relativeTo: nil, bookmarkDataIsStale: &stale) else {
                all[path] = nil; changed = true; continue          // folder gone or renamed
            }
            if url.startAccessingSecurityScopedResource() { open[path] = url }
            if stale, let fresh = try? url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil) { all[path] = fresh; changed = true }
        }
        if changed { UserDefaults.standard.set(all, forKey: key) }
        #endif
    }
}

extension NSOpenPanel {
    /// Like `runModal()`, and what was chosen stays accessible after a restart.
    func runRemembering() -> NSApplication.ModalResponse {
        let r = runModal()
        if r == .OK { for u in urls { ScopedAccess.remember(u) } }
        return r
    }
}
