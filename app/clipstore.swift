// Clipboard history: capture, storage, pinning, export/import.
//
// This is the most sensitive thing the app writes — the plaintext of
// everything the user has copied — so it is never stored in the clear:
//
//     "OWLC" | version | mode | [salt, passphrase mode only] | AES-GCM(zlib(JSON))
//
// mode 0 seals with a 256-bit key kept in the login Keychain, so the file is
// useless without the user's login. mode 1 derives the key from a passphrase
// (PBKDF2-SHA256), which is what makes an export portable to another Mac —
// a Keychain-bound key would not be.
//
// Compression happens before encryption, which is the only order that does
// anything: ciphertext is incompressible.
//
// node never reads this file. It gets counts from clipboard-meta.json and asks
// for a clear by dropping a marker file that the settings watcher notices.

import Cocoa
import CryptoKit
import CommonCrypto

struct ClipEntry: Codable, Equatable {
    var text: String
    var app: String?
    var bundleId: String?
    var at: Double
    var pinned: Bool = false

    init(text: String, app: String?, bundleId: String?, at: Double, pinned: Bool = false) {
        self.text = text; self.app = app; self.bundleId = bundleId
        self.at = at; self.pinned = pinned
    }

    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        text     = try c.decode(String.self, forKey: .text)
        app      = try c.decodeIfPresent(String.self, forKey: .app)
        bundleId = try c.decodeIfPresent(String.self, forKey: .bundleId)
        at       = try c.decodeIfPresent(Double.self, forKey: .at) ?? Date().timeIntervalSince1970
        pinned   = try c.decodeIfPresent(Bool.self, forKey: .pinned) ?? false
    }
}

enum ClipCryptoError: Error, LocalizedError {
    case notAnOwlFile, unsupportedVersion, wrongPassphrase, corrupt, noKey

    var errorDescription: String? {
        switch self {
        case .notAnOwlFile:       return "That isn't an Owl Cleaner clipboard export."
        case .unsupportedVersion: return "That export was made by a newer version of Owl Cleaner."
        case .wrongPassphrase:    return "Wrong passphrase, or the file has been modified."
        case .corrupt:            return "The file is damaged and can't be read."
        case .noKey:              return "The clipboard key is missing from your Keychain."
        }
    }
}

// MARK: - Container

enum ClipCrypto {
    private static let magic = Array("OWLC".utf8)
    private static let version: UInt8 = 1
    private static let saltBytes = 16
    private static let iterations: UInt32 = 210_000

    static func seal(_ entries: [ClipEntry], passphrase: String?) throws -> Data {
        let json = try JSONEncoder().encode(entries)
        let body = (try? (json as NSData).compressed(using: .zlib) as Data) ?? json
        // The flag says whether we compressed, so a compression failure degrades
        // to a plain-JSON payload instead of an unreadable file.
        let compressed: UInt8 = body.count == json.count && body == json ? 0 : 1

        var out = Data(magic)
        out.append(version)
        out.append(passphrase == nil ? 0 : 1)
        out.append(compressed)

        let key: SymmetricKey
        if let passphrase {
            var salt = Data(count: saltBytes)
            _ = salt.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, saltBytes, $0.baseAddress!) }
            key = try derive(passphrase: passphrase, salt: salt)
            out.append(salt)
        } else {
            key = try ClipKeychain.loadOrCreate()
        }

        guard let combined = try AES.GCM.seal(body, using: key).combined else { throw ClipCryptoError.corrupt }
        out.append(combined)
        return out
    }

    static func open(_ data: Data, passphrase: String?) throws -> [ClipEntry] {
        guard data.count > magic.count + 3, Array(data.prefix(magic.count)) == magic else {
            throw ClipCryptoError.notAnOwlFile
        }
        var i = data.startIndex + magic.count
        guard data[i] <= version else { throw ClipCryptoError.unsupportedVersion }
        i += 1
        let mode = data[i]; i += 1
        let compressed = data[i]; i += 1

        let key: SymmetricKey
        if mode == 1 {
            guard let passphrase else { throw ClipCryptoError.wrongPassphrase }
            guard data.count >= i + saltBytes else { throw ClipCryptoError.corrupt }
            let salt = data[i ..< i + saltBytes]
            i += saltBytes
            key = try derive(passphrase: passphrase, salt: Data(salt))
        } else {
            key = try ClipKeychain.load()
        }

        let sealed: Data
        do { sealed = try AES.GCM.open(AES.GCM.SealedBox(combined: Data(data[i...])), using: key) }
        catch { throw mode == 1 ? ClipCryptoError.wrongPassphrase : ClipCryptoError.corrupt }

        let json = compressed == 1 ? ((try? (sealed as NSData).decompressed(using: .zlib) as Data) ?? sealed) : sealed
        guard let entries = try? JSONDecoder().decode([ClipEntry].self, from: json) else {
            throw ClipCryptoError.corrupt
        }
        return entries
    }

    // CryptoKit has HKDF but no password-based KDF, so this is CommonCrypto.
    private static func derive(passphrase: String, salt: Data) throws -> SymmetricKey {
        var out = Data(count: 32)
        let pw = Array(passphrase.utf8)
        let status: Int32 = out.withUnsafeMutableBytes { outBuf in
            salt.withUnsafeBytes { saltBuf in
                CCKeyDerivationPBKDF(
                    CCPBKDFAlgorithm(kCCPBKDF2), pw, pw.count,
                    saltBuf.baseAddress!.assumingMemoryBound(to: UInt8.self), salt.count,
                    CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), iterations,
                    outBuf.baseAddress!.assumingMemoryBound(to: UInt8.self), 32)
            }
        }
        guard status == kCCSuccess else { throw ClipCryptoError.corrupt }
        return SymmetricKey(data: out)
    }
}

// MARK: - Keychain

enum ClipKeychain {
    private static let service = "com.owlcleaner.owl-cleaner.clipboard"
    private static let account = "history-key"

    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    static func load() throws -> SymmetricKey {
        var q = query
        q[kSecReturnData as String] = true
        var item: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data, data.count == 32 else { throw ClipCryptoError.noKey }
        return SymmetricKey(data: data)
    }

    static func loadOrCreate() throws -> SymmetricKey {
        var lookup = query
        lookup[kSecReturnData as String] = true
        var item: CFTypeRef?
        let found = SecItemCopyMatching(lookup as CFDictionary, &item)
        if found == errSecSuccess, let data = item as? Data, data.count == 32 { return SymmetricKey(data: data) }
        // Only mint a key when there genuinely isn't one. Any other failure
        // (locked Keychain, denied prompt) is transient, and replacing the key
        // then would make the existing history permanently undecryptable.
        guard found == errSecItemNotFound else {
            OwlLog.error("clipboard", "Keychain read failed: \(found)")
            throw ClipCryptoError.noKey
        }
        let key = SymmetricKey(size: .bits256)
        let data = key.withUnsafeBytes { Data($0) }
        var q = query
        q[kSecValueData as String] = data
        // ThisDeviceOnly: a clipboard history has no business syncing to iCloud
        // Keychain and landing on another machine.
        q[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let status = SecItemAdd(q as CFDictionary, nil)
        guard status == errSecSuccess else {
            OwlLog.error("clipboard", "SecItemAdd failed: \(status)")
            throw ClipCryptoError.noKey
        }
        OwlLog.info("clipboard", "generated a new history key")
        return key
    }
}

// MARK: - Store

final class ClipboardStore {
    static let maxPinned = 50
    private static let maxEntryBytes = 5_000_000

    private(set) var entries: [ClipEntry] = []
    private var loaded = false
    private var storedCount = 0
    private var storedPinned = 0
    private var saveWork: DispatchWorkItem?
    private var deferredSave = false
    /// False when the on-disk history exists but couldn't be read. Saving then
    /// would write an empty store over a perfectly good file — the user's whole
    /// history destroyed by a transient Keychain refusal.
    private var readable = true
    private var lastLoadAttempt = Date.distantPast
    private var notifiedLocked = false

    var onChange: (() -> Void)?

    private var settings: ClipboardSettings { SettingsStore.shared.current.clipboard }

    func load() {
        loadMeta()
    }

    private func loadMeta() {
        guard !loaded else { writeMeta(); return }
        if let data = try? Data(contentsOf: OwlPaths.clipboardMeta),
           let meta = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            storedCount = meta["count"] as? Int ?? 0
            storedPinned = meta["pinned"] as? Int ?? 0
        } else {
            storedCount = FileManager.default.fileExists(atPath: OwlPaths.clipboard.path) ? 1 : 0
            storedPinned = 0
        }
        writeMeta()
    }

    @discardableResult
    func loadHistoryIfNeeded() -> Bool {
        guard !loaded else { return readable }
        lastLoadAttempt = Date()
        let pending = entries
        entries = []
        let path = OwlPaths.clipboard.path
        let data = try? Data(contentsOf: OwlPaths.clipboard)
        // "No file" and "a file we couldn't read" are different things: treating
        // the second as an empty history would let the next save overwrite it.
        if data == nil && !FileManager.default.fileExists(atPath: path) {
            entries = pending
            loaded = true
            readable = true
            storedCount = 0
            storedPinned = 0
            writeMeta()
            if !pending.isEmpty || deferredSave {
                deferredSave = false
                scheduleSave()
            }
            return true
        }
        do {
            guard let data else { throw CocoaError(.fileReadNoPermission) }
            entries = try ClipCrypto.open(data, passphrase: nil)
            // pending is newest-first and was captured after everything on
            // disk. Merge, then sort: mergeOne appends, so without the sort
            // the newest copies land on the last page — and are the first
            // thing trim() cuts at the size limit.
            for item in pending { mergeOne(item) }
            entries.sort { $0.at > $1.at }
            trim()
            loaded = true
            readable = true
            notifiedLocked = false
            OwlLog.info("clipboard", "loaded \(entries.count) entries (\(pending.count) captured before load)")
            if !pending.isEmpty || deferredSave {
                deferredSave = false
                scheduleSave()
            }
        } catch {
            entries = pending
            readable = false
            OwlLog.error("clipboard", "cannot read history (\(error.localizedDescription)) "
                + "— keeping new copies in memory and retrying; nothing is written until it unlocks")
            if !notifiedLocked {
                notifiedLocked = true
                notify("Clipboard history locked",
                       "Owl Cleaner couldn't unlock its saved history. New copies are still being "
                       + "collected and it will keep retrying. If this persists, quit and reopen the app; "
                       + "the file is at ~/Library/Application Support/Owl Cleaner.")
            }
        }
        writeMeta()
        return readable
    }

    /// A locked history retries on its own, so it recovers without a relaunch.
    private func retryLoadIfLocked() {
        guard !loaded, !readable, Date().timeIntervalSince(lastLoadAttempt) > 30 else { return }
        loadHistoryIfNeeded()
    }

    /// Newest first; an identical text is moved rather than duplicated.
    @discardableResult
    func add(text: String, app: String?, bundleId: String?) -> Bool {
        retryLoadIfLocked()
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        guard text.utf8.count <= Self.maxEntryBytes else {
            notify("Clipboard item not saved",
                   "That copy was too large (\(text.utf8.count / 1_000_000) MB) to add to history, "
                   + "but it's still on your clipboard for pasting.")
            return false
        }

        if let i = entries.firstIndex(where: { $0.text == text }) {
            var moved = entries.remove(at: i)
            moved.at = Date().timeIntervalSince1970
            moved.app = app ?? moved.app
            moved.bundleId = bundleId ?? moved.bundleId
            entries.insert(moved, at: 0)
        } else {
            entries.insert(ClipEntry(text: text, app: app, bundleId: bundleId,
                                     at: Date().timeIntervalSince1970), at: 0)
        }
        trim()
        scheduleSave()
        return true
    }

    func historyEntries() -> [ClipEntry] {
        _ = loadHistoryIfNeeded()
        return entries
    }

    var visibleCount: Int { loaded ? entries.count : storedCount + entries.count }

    /// - Returns: nil on success, or a reason to show the user.
    @discardableResult
    func togglePin(_ entry: ClipEntry) -> String? {
        _ = loadHistoryIfNeeded()
        guard let i = entries.firstIndex(where: { $0.text == entry.text }) else { return nil }
        if !entries[i].pinned && entries.filter({ $0.pinned }).count >= Self.maxPinned {
            return "You can pin up to \(Self.maxPinned) items."
        }
        entries[i].pinned.toggle()
        scheduleSave()
        return nil
    }

    /// Deletes one entry, pinned or not — an explicit ⌘⌫ means it.
    func delete(_ entry: ClipEntry) {
        _ = loadHistoryIfNeeded()
        guard let i = entries.firstIndex(where: { $0.text == entry.text }) else { return }
        entries.remove(at: i)
        scheduleSave()
    }

    /// Pinned entries are the point of pinning — Clear keeps them.
    func clear() {
        _ = loadHistoryIfNeeded()
        entries = entries.filter { $0.pinned }
        scheduleSave()
        OwlLog.info("clipboard", "history cleared, \(entries.count) pinned kept")
    }

    /// Merge, not replace: an import should never lose what's already here.
    /// Newest timestamp wins, pins are unioned.
    func merge(_ incoming: [ClipEntry]) -> Int {
        _ = loadHistoryIfNeeded()
        var added = 0
        for item in incoming {
            if mergeOne(item) { added += 1 }
        }
        entries.sort { $0.at > $1.at }
        trim()
        scheduleSave()
        return added
    }

    @discardableResult
    private func mergeOne(_ item: ClipEntry) -> Bool {
        if let i = entries.firstIndex(where: { $0.text == item.text }) {
            entries[i].at = max(entries[i].at, item.at)
            entries[i].app = item.app ?? entries[i].app
            entries[i].bundleId = item.bundleId ?? entries[i].bundleId
            entries[i].pinned = entries[i].pinned || item.pinned
            return false
        }
        entries.append(item)
        return true
    }

    private func trim() {
        guard entries.count > settings.historySize else { return }
        var kept: [ClipEntry] = []
        var unpinned = 0
        for e in entries {                    // already newest-first
            if e.pinned { kept.append(e); continue }
            if unpinned < settings.historySize { kept.append(e); unpinned += 1 }
        }
        entries = kept
    }

    /// Called when historySize changes under us.
    func applyLimits() { trim(); scheduleSave() }

    // MARK: persistence

    // Coalesce: a burst of copies shouldn't mean a burst of encrypt-and-write.
    private func scheduleSave() {
        onChange?()
        guard loaded else {
            deferredSave = true
            writeMeta()
            return
        }
        saveWork?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.save() }
        saveWork = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: w)
    }

    func flush() {
        saveWork?.cancel()
        saveWork = nil
        if !loaded && (deferredSave || !entries.isEmpty) {
            _ = loadHistoryIfNeeded()
        }
        save()
    }

    private func save() {
        guard readable else {
            OwlLog.warn("clipboard", "skipping save — history was never successfully read")
            return
        }
        do {
            if !loaded { _ = loadHistoryIfNeeded() }
            guard loaded && readable else { return }
            let data = try ClipCrypto.seal(entries, passphrase: nil)
            try writeProtected(data, to: OwlPaths.clipboard)
        } catch {
            OwlLog.error("clipboard", "save failed: \(error.localizedDescription)")
        }
        writeMeta()
    }

    // Create the temp file already at 0600 and rename it into place: writing
    // then chmod'ing leaves a window where the history is world-readable.
    private func writeProtected(_ data: Data, to url: URL) throws {
        let tmp = url.appendingPathExtension("tmp")
        try? FileManager.default.removeItem(at: tmp)
        guard FileManager.default.createFile(atPath: tmp.path, contents: data,
                                             attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    // Counts only — this one is plaintext on purpose, it's what the web UI reads.
    private func writeMeta() {
        let meta: [String: Any] = [
            "count": visibleCount,
            "pinned": loaded ? entries.filter { $0.pinned }.count : storedPinned + entries.filter { $0.pinned }.count,
            "bytes": ((try? FileManager.default.attributesOfItem(atPath: OwlPaths.clipboard.path))?[.size] as? Int) ?? 0,
            "updatedAt": Date().timeIntervalSince1970,
            "accessibility": AXIsProcessTrusted(),
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: meta) else { return }
        try? data.write(to: OwlPaths.clipboardMeta, options: .atomic)
    }

    // MARK: export / import

    func export(to url: URL, passphrase: String) throws {
        _ = loadHistoryIfNeeded()
        try writeProtected(try ClipCrypto.seal(entries, passphrase: passphrase), to: url)
        OwlLog.info("clipboard", "exported \(entries.count) entries")
    }

    /// - Returns: (added, total)
    func importFrom(_ url: URL, passphrase: String) throws -> (Int, Int) {
        _ = loadHistoryIfNeeded()
        let incoming = try ClipCrypto.open(try Data(contentsOf: url), passphrase: passphrase)
        let added = merge(incoming)
        OwlLog.info("clipboard", "imported \(incoming.count) entries, \(added) new")
        return (added, incoming.count)
    }
}

// MARK: - CopyClip 2 import

/// Reads CopyClip 2's Core Data store. Its schema lines up almost exactly with
/// ours — contents, timestamp, pinned flag and a source-app join — so the only
/// real work is the epoch.
///
/// Shelling out to /usr/bin/sqlite3 -json rather than linking SQLite: macOS
/// ships 3.51, the whole read is one query, and it matches how the rest of this
/// app talks to system tools.
enum CopyClipImport {
    // Core Data stores timestamps as seconds since 2001-01-01, not 1970.
    private static let coreDataEpoch = 978_307_200.0

    static var databaseURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/CopyClip/copyclip.sqlite")
    }

    static var isAvailable: Bool { FileManager.default.fileExists(atPath: databaseURL.path) }

    private struct Row: Decodable {
        let text: String?
        let ts: Double?
        let pinned: Int?
        let app: String?
        let bundleId: String?
    }

    /// - Parameter limit: how many to take, newest first (pinned prioritised).
    static func read(limit: Int, excluding excluded: [String]) throws -> [ClipEntry] {
        guard isAvailable else { throw ClipImportError.notInstalled }

        // Copy the store plus its WAL before reading: CopyClip may be running,
        // and reading the live file would both take locks on it and miss
        // anything still sitting in the write-ahead log.
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("owl-copyclip-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let copy = tmp.appendingPathComponent("copyclip.sqlite")
        for suffix in ["", "-wal", "-shm"] {
            let src = URL(fileURLWithPath: databaseURL.path + suffix)
            guard FileManager.default.fileExists(atPath: src.path) else { continue }
            try? FileManager.default.copyItem(at: src, to: URL(fileURLWithPath: copy.path + suffix))
        }
        guard FileManager.default.fileExists(atPath: copy.path) else { throw ClipImportError.unreadable }

        let sql = """
        SELECT c.ZCONTENTS AS text, c.ZDATERECORDED AS ts, c.ZPINNED AS pinned,
               s.ZNAME AS app, s.ZBUNDLE AS bundleId
        FROM ZCLIPPING c LEFT JOIN ZSOURCEAPP s ON s.Z_PK = c.ZSOURCE
        WHERE c.ZCONTENTS IS NOT NULL AND c.ZCONTENTS <> ''
          AND length(c.ZCONTENTS) <= 262144
        ORDER BY c.ZPINNED DESC, c.ZDATERECORDED DESC
        LIMIT \(max(1, limit));
        """

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        proc.arguments = ["-json", "-readonly", copy.path, sql]
        let out = Pipe()
        proc.standardOutput = out
        proc.standardError = Pipe()
        try proc.run()
        // Read before waiting: a large result can fill the pipe buffer and
        // deadlock a process that is waiting to be reaped.
        let data = out.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else { throw ClipImportError.unreadable }
        guard !data.isEmpty else { return [] }

        let rows = try JSONDecoder().decode([Row].self, from: data)
        let skip = Set(excluded)
        return rows.compactMap { r in
            guard let text = r.text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            // Honour the exclusion list here too — importing from an app the
            // user asked never to record would quietly undo that choice.
            if let b = r.bundleId, skip.contains(b) { return nil }
            return ClipEntry(text: text, app: r.app, bundleId: r.bundleId,
                             at: (r.ts ?? 0) + coreDataEpoch, pinned: (r.pinned ?? 0) == 1)
        }
    }
}

enum ClipImportError: Error, LocalizedError {
    case notInstalled, unreadable

    var errorDescription: String? {
        switch self {
        case .notInstalled: return "No CopyClip 2 history found on this Mac."
        case .unreadable:   return "CopyClip 2's history couldn't be read."
        }
    }
}

// MARK: - Private browsing

/// Browsers don't mark private-mode copies on the pasteboard — there is no API
/// for it and no convention like ConcealedType. What they *do* is put the mode
/// in the window title, so that's what this reads, through the Accessibility
/// API we already need for auto-paste.
///
/// This is best-effort by nature:
///   - Chromium (Chrome, Brave, Edge, Arc, Vivaldi) appends the mode after the
///     browser name: "Page - Brave - Incognito". Reliable.
///   - Firefox family appends "Private Browsing" to the title. Reliable.
///   - Safari does NOT mark its private windows in the title at all, so it
///     can't be detected this way — exclude Safari by app if you need that.
///   - The marker words are localised, so a non-English browser UI won't match.
///
/// The exclusion list is the airtight option; this is the convenient one. When
/// something slips through, it can be deleted from the panel with ⌘⌫.
enum PrivateBrowsing {
    // Real observed titles:
    //   Brave    "New Private Tab - Brave (Private)"
    //   Chrome   "New Tab - Google Chrome (Incognito)"
    //   Edge     "Page - Microsoft Edge (InPrivate)"
    //   Firefox  "Page — Mozilla Firefox Private Browsing"
    // Note Brave says "Private", not "Incognito" — matching only on the latter
    // is why this silently did nothing for Brave.
    private static let markers: Set<String> = ["private", "incognito", "inprivate"]

    // Only ask about apps that have such a mode. Reading the AX tree of every
    // app on every copy would be wasteful and pointless.
    private static let browsers: Set<String> = [
        "com.apple.Safari", "com.google.Chrome", "com.google.Chrome.canary",
        "com.brave.Browser", "com.brave.Browser.beta", "com.microsoft.edgemac",
        "company.thebrowser.Browser", "com.vivaldi.Vivaldi", "com.operasoftware.Opera",
        "org.mozilla.firefox", "org.mozilla.firefoxdeveloperedition", "app.zen-browser.zen",
        "com.kagi.kagimacOS", "org.chromium.Chromium",
    ]

    static func isBrowser(_ bundleId: String?) -> Bool {
        guard let bundleId else { return false }
        return browsers.contains(bundleId)
    }

    static func isPrivateWindow(pid: pid_t) -> Bool {
        guard let title = focusedWindowTitle(pid: pid) else {
            OwlLog.warn("clipboard", "no window title from AX (pid \(pid)) — can't tell if private")
            return false
        }
        let verdict = titleLooksPrivate(title)
        // Log only the trailing segment ("Brave (Private)"), never the page
        // title — this file is plain text and a browsing trail has no business
        // in it. Enough to diagnose, harmless to keep.
        OwlLog.info("clipboard", "window mode check: \(trailingSegment(title)) -> private=\(verdict)")
        return verdict
    }

    /// The "Brave (Private)" part of "Some Page - Brave (Private)".
    static func trailingSegment(_ title: String) -> String {
        var tail = title
        for sep in [" - ", " — ", " – "] {
            let parts = tail.components(separatedBy: sep)
            if parts.count > 1, let last = parts.last { tail = last }
        }
        return tail
    }

    /// Match whole words in the trailing segment only. The full title starts
    /// with the page title, so a plain `contains` would drop an article *about*
    /// incognito mode — silently discarding things the user wanted is its own
    /// bug, and a worse one than missing a private window.
    static func titleLooksPrivate(_ title: String) -> Bool {
        let lower = title.lowercased()

        var tail = lower
        var sawSeparator = false
        for sep in [" - ", " — ", " – "] {
            let parts = tail.components(separatedBy: sep)
            if parts.count > 1, let last = parts.last { tail = last; sawSeparator = true }
        }

        // No separator means no "… - Browser (Mode)" suffix to reason about, so
        // the whole string is the page title. Only the unambiguous Firefox
        // phrasing is safe to match there.
        guard sawSeparator else { return lower.contains("private browsing") }

        let words = Set(tail.components(separatedBy: CharacterSet.alphanumerics.inverted)
                            .filter { !$0.isEmpty })
        return !words.isDisjoint(with: markers)
    }

    private static func focusedWindowTitle(pid: pid_t) -> String? {
        // Without Accessibility this returns nil, and detection degrades to
        // "don't know" rather than to a wrong answer.
        guard AXIsProcessTrusted() else {
            OwlLog.warn("clipboard", "no Accessibility — private-window detection is off")
            return nil
        }
        let app = AXUIElementCreateApplication(pid)

        // Prefer the focused window, but fall back to the frontmost one: a
        // browser window that isn't the app's *focused* window (because our own
        // panel or another app holds focus) still reports through AXWindows.
        var window: AXUIElement?
        var ref: CFTypeRef?
        if AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &ref) == .success,
           let r = ref, CFGetTypeID(r) == AXUIElementGetTypeID() {
            window = (r as! AXUIElement)
        } else if AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &ref) == .success,
                  let list = ref as? [AXUIElement], let first = list.first {
            window = first
        }
        guard let window else { return nil }

        var titleRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(window, kAXTitleAttribute as CFString, &titleRef) == .success else { return nil }
        return titleRef as? String
    }
}

// MARK: - Pasteboard watcher

/// NSPasteboard has no change notification, so polling changeCount is the only
/// option — it's a cheap Mach round-trip and it's what every clipboard manager
/// does.
final class PasteboardWatcher {
    private var timer: Timer?
    private var lastChangeCount = NSPasteboard.general.changeCount
    private var suppressed = -1
    private var activity: NSObjectProtocol?
    /// Owners sometimes bump changeCount before they've finished writing
    /// their types; an empty read gets a few more tries before we give up.
    private var retry: (count: Int, n: Int) = (-1, 0)

    var onCapture: ((_ text: String, _ app: String?, _ bundleId: String?) -> Void)?

    // Password managers mark their copies with these. Honoured only when the
    // user turns ignoreConcealed on.
    private static let concealed: Set<NSPasteboard.PasteboardType> = [
        .init("org.nspasteboard.ConcealedType"),
        .init("org.nspasteboard.TransientType"),
        .init("org.nspasteboard.AutoGeneratedType"),
    ]

    func start() {
        stop()
        // Whatever was copied while we weren't watching is not ours to record.
        lastChangeCount = NSPasteboard.general.changeCount
        // A timer in a background accessory app is a prime App Nap victim: the
        // system stretches its interval to seconds, and every copy made in the
        // gap but the last is lost. This opts out of the throttling without
        // preventing sleep.
        activity = ProcessInfo.processInfo.beginActivity(
            options: .userInitiatedAllowingIdleSystemSleep, reason: "Clipboard history capture")
        let t = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in self?.poll() }
        t.tolerance = 0.05
        // .common, or it stalls while the menu bar popover is open — exactly
        // when the user is most likely to be watching.
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func stop() {
        timer?.invalidate(); timer = nil
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
        activity = nil
    }

    /// Call before writing to the pasteboard ourselves, so the paste-back
    /// doesn't come straight back in as a new capture.
    func suppressNextChange() { suppressed = NSPasteboard.general.changeCount + 1 }

    /// Text for the pasteboard's current contents, best representation first.
    private func readText(_ pb: NSPasteboard) -> String? {
        guard let items = pb.pasteboardItems, !items.isEmpty else { return nil }
        // pb.string(forType:) only ever reads pasteboardItems[0], so a multi-item
        // copy (several spreadsheet cells, Finder items) would lose everything
        // after the first. Join all items instead.
        let plain = items.compactMap { $0.string(forType: .string) }.joined(separator: "\n")
        if !plain.isEmpty { return plain }

        // Files copied in Finder carry no text; their paths are the useful part.
        let paths = items.compactMap { item -> String? in
            guard let raw = item.string(forType: .fileURL), let url = URL(string: raw), url.isFileURL else { return nil }
            return url.path
        }
        if !paths.isEmpty { return paths.joined(separator: "\n") }

        // Rich text with no plain-text twin.
        let rich = items.compactMap { item -> String? in
            guard let d = item.data(forType: .rtf),
                  let a = NSAttributedString(rtf: d, documentAttributes: nil) else { return nil }
            return a.string
        }.joined(separator: "\n")
        return rich.isEmpty ? nil : rich
    }

    private func poll() {
        let pb = NSPasteboard.general
        let count = pb.changeCount
        guard count != lastChangeCount else { return }
        lastChangeCount = count
        guard count != suppressed else { return }

        let settings = SettingsStore.shared.current.clipboard
        if settings.ignoreConcealed,
           let types = pb.types, !Self.concealed.isDisjoint(with: Set(types)) {
            OwlLog.info("clipboard", "skipped a concealed item")
            return
        }

        guard let text = readText(pb), !text.isEmpty else {
            if retry.count != count { retry = (count, 0) }
            if retry.n < 3 {
                retry.n += 1
                lastChangeCount = count - 1     // look at this change again next tick
            } else {
                OwlLog.info("clipboard", "change \(count) had no readable text (types: "
                    + "\((pb.types ?? []).map(\.rawValue).prefix(4).joined(separator: ", ")))")
            }
            return
        }

        let front = NSWorkspace.shared.frontmostApplication
        let bundleId = front?.bundleIdentifier

        if let bundleId, settings.excludedApps.contains(bundleId) {
            OwlLog.info("clipboard", "skipped — \(bundleId) is excluded")
            return
        }
        if settings.ignorePrivateBrowsing, PrivateBrowsing.isBrowser(bundleId),
           let pid = front?.processIdentifier, PrivateBrowsing.isPrivateWindow(pid: pid) {
            OwlLog.info("clipboard", "skipped — private browsing window in \(bundleId ?? "?")")
            return
        }

        OwlLog.info("clipboard", "captured \(text.count) chars from \(bundleId ?? "unknown")")
        onCapture?(text, front?.localizedName, bundleId)
    }
}
