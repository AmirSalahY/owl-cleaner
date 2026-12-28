// Closing and reopening the apps that own what is about to be cleaned.
//
// Only ever asks an app to quit, exactly like ⌘Q. There is deliberately no
// force path: an app that stays open has unsaved work or said no, and its
// items are skipped instead.

import AppKit

/// One running app whose files are in the delete set.
struct RunningAppChoice {
    let path: String
    let name: String
    let icon: NSImage?
    let itemIds: [String]
    let bytes: Double
    /// Shown under the name: what closing it costs, or why it can't be closed.
    let caution: String?
    let canQuit: Bool
}

enum RunningApps {
    /// Closing these ends whatever is running inside them, which reopening
    /// the app does not bring back.
    private static let hostsTerminals: Set<String> = [
        "com.microsoft.VSCode", "com.microsoft.VSCodeInsiders", "com.todesktop.230313mzl4w4u92",
        "com.googlecode.iterm2", "com.apple.Terminal", "dev.warp.Warp-Stable",
        "com.mitchellh.ghostty", "net.kovidgoyal.kitty", "org.alacritty", "dev.zed.Zed",
    ]
    private static let hostsContainers: Set<String> = ["com.docker.docker", "dev.kdrag0n.MacVirt"]

    static func instances(at path: String) -> [NSRunningApplication] {
        let wanted = URL(fileURLWithPath: path).standardizedFileURL.path
        return NSWorkspace.shared.runningApplications.filter {
            !$0.isTerminated && $0.bundleURL?.standardizedFileURL.path == wanted
        }
    }

    static func choice(path: String?, fallbackName: String, itemIds: [String], bytes: Double) -> RunningAppChoice {
        let key = path ?? "name:" + fallbackName
        guard let path, !path.hasPrefix("/System/"), let app = instances(at: path).first,
              app.processIdentifier != ProcessInfo.processInfo.processIdentifier else {
            return RunningAppChoice(path: key, name: fallbackName, icon: nil, itemIds: itemIds, bytes: bytes,
                                    caution: "Can't be closed from here. Quit it yourself to clean these.",
                                    canQuit: false)
        }
        var caution: String?
        if let id = app.bundleIdentifier {
            if hostsTerminals.contains(id) || id.hasPrefix("com.jetbrains.") {
                caution = "Closing it stops any terminals and tasks running inside."
            } else if hostsContainers.contains(id) {
                caution = "Closing it stops any running containers."
            }
        }
        return RunningAppChoice(path: path, name: ((path as NSString).lastPathComponent as NSString).deletingPathExtension, icon: app.icon,
                                itemIds: itemIds, bytes: bytes, caution: caution, canQuit: true)
    }

    /// Asks each app to quit and waits. `completion` gets the paths that
    /// closed; anything missing from it is still open.
    static func quit(_ paths: [String], timeout: TimeInterval = 30, completion: @escaping (Set<String>) -> Void) {
        // Already gone isn't ours to reopen, but it is fine to clean.
        for path in paths { instances(at: path).forEach { $0.terminate() } }
        let deadline = Date().addingTimeInterval(timeout)
        func check() {
            let open = paths.filter { !instances(at: $0).isEmpty }
            if open.isEmpty || Date() >= deadline {
                completion(Set(paths).subtracting(open))
            } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: check)
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: check)
    }
}

/// Apps we closed and owe the user back. Reopened once every item being
/// removed has finished, if Owl Cleaner quits, or after ten minutes whatever
/// happens — a wedged delete must not cost someone their open apps.
final class AppReopener {
    static let shared = AppReopener()

    private final class Batch {
        let paths: Set<String>
        var waiting: Set<String>
        init(paths: Set<String>, waiting: Set<String>) { self.paths = paths; self.waiting = waiting }
    }
    private var batches: [Batch] = []
    /// Swapped out when testing.
    var open: (String) -> Void = { path in
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        NSWorkspace.shared.openApplication(at: URL(fileURLWithPath: path), configuration: config)
    }

    private init() {
        NotificationCenter.default.addObserver(forName: NSApplication.willTerminateNotification,
                                               object: nil, queue: .main) { [weak self] _ in
            self?.batches.forEach { self?.reopen($0) }
        }
    }

    /// Reopen `paths` once `ids` have all finished. Call the result to drop
    /// ids that turned out not to be part of the delete.
    @discardableResult
    func reopen(_ paths: Set<String>, after ids: [String]) -> ([String]) -> Void {
        guard !paths.isEmpty else { return { _ in } }
        let batch = Batch(paths: paths, waiting: Set(ids))
        batches.append(batch)
        if batch.waiting.isEmpty { reopen(batch); return { _ in } }
        DispatchQueue.main.asyncAfter(deadline: .now() + 600) { [weak self] in self?.reopen(batch) }
        return { [weak self] kept in
            batch.waiting.formIntersection(kept)
            if batch.waiting.isEmpty { self?.reopen(batch) }
        }
    }

    func itemFinished(_ id: String) {
        for batch in batches {
            batch.waiting.remove(id)
            if batch.waiting.isEmpty { reopen(batch) }
        }
    }

    /// After a reconnect, some "finished" events may have been missed.
    func reconcile(isFinished: (String) -> Bool) {
        for batch in batches { batch.waiting.filter(isFinished).forEach(itemFinished) }
    }

    private func reopen(_ batch: Batch) {
        guard let index = batches.firstIndex(where: { $0 === batch }) else { return }
        batches.remove(at: index)
        batch.paths.forEach(open)
    }
}
