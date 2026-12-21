import AppKit
import NetlaneCore

/// Updates from the public channel (UpdateFeed): download, SHA-256 check, replace the app, start it again.
enum Updater {
    static func fetchManifest() async throws -> UpdateManifest {
        do { return try UpdateFeed.parseRelease(try await Net.text(UpdateFeed.releaseUrl, accept: "application/vnd.github+json")) }
        catch { throw FormatError("Не удалось узнать последний релиз: " + ((error as? FormatError)?.message ?? error.localizedDescription)) }
    }

    /// A quarantined app opened straight from «Загрузки» runs from a read-only copy and cannot replace itself.
    static var installedPath: String { Bundle.main.bundlePath }
    static var canReplaceItself: Bool {
        let path = installedPath
        return path.hasSuffix(".app") && !path.contains("/AppTranslocation/") && FileManager.default.isWritableFile(atPath: (path as NSString).deletingLastPathComponent)
    }

    static let logFile = URL(fileURLWithPath: NSHomeDirectory() + "/Library/Logs/Netlane/update.log")

    /// One line of ~/Library/Logs/Netlane/update.log, shared by the old and the new copy.
    static func log(_ text: String) {
        let stamp = ISO8601DateFormatter().string(from: Date())
        let line = Data((stamp + " " + text + "\n").utf8)
        try? FileManager.default.createDirectory(at: logFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let handle = try? FileHandle(forWritingTo: logFile) { handle.seekToEndOfFile(); handle.write(line); try? handle.close() }
        else { try? line.write(to: logFile) }
    }

    // MARK: Files

    /// The verified archive of the offered version, with its signature.
    static var folder: URL { StateStore.directory.appendingPathComponent("update-ready", isDirectory: true) }
    static func archive(_ version: String) -> (zip: URL, signature: URL) {
        let zip = folder.appendingPathComponent("Netlane-macos-" + version + ".zip")
        return (zip, zip.appendingPathExtension("sig"))
    }
    private static var stagedFile: URL { folder.appendingPathComponent("ready.json") }
    static func staged() -> StagedUpdate? { (try? Data(contentsOf: stagedFile)).flatMap { try? JSONDecoder().decode(StagedUpdate.self, from: $0) } }
    static func stage(_ update: StagedUpdate) throws { try JSONEncoder().encode(update).write(to: stagedFile, options: .atomic) }
    static func dropStaged() { try? FileManager.default.removeItem(at: folder) }

    /// The version that already tried to install itself, and the version that started last (the installer waits for it, see `apply`).
    private static func note(_ name: String) -> URL { StateStore.directory.appendingPathComponent("update-" + name) }
    private static func read(_ name: String) -> String? { try? String(contentsOf: note(name), encoding: .utf8) }
    private static func write(_ name: String, _ text: String) {
        try? FileManager.default.createDirectory(at: StateStore.directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        do { try text.write(to: note(name), atomically: true, encoding: .utf8) } catch { log("cannot write update-\(name): \(error.localizedDescription)") }
    }
    static var attempted: String? { read("attempted") }
    static func markAttempted(_ version: String) { write("attempted", version) }
    static func markStarted() { write("started", AppInfo.version) }

    // MARK: Download and install

    private static func verified(_ version: String) -> Bool {
        let paths = archive(version)
        guard let data = try? Data(contentsOf: paths.zip, options: .mappedIfSafe), let signature = try? Data(contentsOf: paths.signature) else { return false }
        return ReleaseSignature.verify(data, signature: signature)
    }

    /// Downloads the archive with its signature and checks both, reporting each stage; an archive that is
    /// already here is only checked.
    static func download(_ manifest: UpdateManifest, progress: @escaping @MainActor (String) -> Void) async throws {
        let version = manifest.version
        if await Task.detached(operation: { verified(version) }).value { return }
        log("update \(AppInfo.version) → \(version): start")
        var archive: URL?
        var failure = "Не удалось скачать обновление."
        for address in [manifest.url, manifest.mirror].compactMap({ $0 }) {
            await progress("Скачиваю версию " + version + "…")
            do {
                let downloaded = try await Net.download(address)
                log("downloaded \(address) sha256=\(downloaded.sha256)")
                if downloaded.sha256 != manifest.sha256 { try? FileManager.default.removeItem(at: downloaded.file); failure = "Контрольная сумма архива не совпала. Обновление не установлено."; continue }
                archive = downloaded.file
                break
            } catch {
                failure = "Не удалось скачать обновление: " + ((error as? FormatError)?.message ?? error.localizedDescription)
                log("download failed \(address): \(error.localizedDescription)")
            }
        }
        guard let zip = archive else { throw FormatError(failure) }
        defer { try? FileManager.default.removeItem(at: zip) }
        // The owner's signature decides, not GitHub: without it nothing is unpacked or started.
        await progress("Проверяю подпись…")
        guard let signatureUrl = manifest.signatureUrl else { throw FormatError("Обновление не подписано владельцем.") }
        let signatureFile: URL
        do { signatureFile = try await Net.download(signatureUrl).file }
        catch { throw FormatError("Не удалось скачать подпись обновления.") }
        defer { try? FileManager.default.removeItem(at: signatureFile) }
        // Only one version waits at a time.
        dropStaged()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let paths = Updater.archive(version)
        try FileManager.default.copyItem(at: zip, to: paths.zip)
        try FileManager.default.copyItem(at: signatureFile, to: paths.signature)
        guard await Task.detached(operation: { verified(version) }).value else { throw refused(version) }
        log("signature ok for \(version)")
    }

    private static func refused(_ version: String) -> FormatError {
        dropStaged()
        log("signature check failed for \(version)")
        return FormatError("Подпись обновления не прошла проверку. Обновление не установлено.")
    }

    /// Unpacks the downloaded archive and returns the new executable. The signature is checked again: the
    /// archive may have waited for days.
    static func unpack(_ version: String) async throws -> URL {
        try await Task.detached(priority: .userInitiated) {
            guard verified(version) else { throw refused(version) }
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("Netlane-update-" + UUID().uuidString, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            do {
                guard run("/usr/bin/ditto", ["-x", "-k", archive(version).zip.path, folder.path]) == 0 else { throw FormatError("Не удалось распаковать обновление.") }
                let contents = folder.appendingPathComponent("Netlane.app/Contents", isDirectory: true)
                let executable = contents.appendingPathComponent("MacOS/Netlane")
                guard FileManager.default.isExecutableFile(atPath: executable.path) else { throw FormatError("В архиве обновления нет Netlane.app.") }
                // The signature does not name the version: an old signed archive under a new tag must not install itself.
                let plist = (try? Data(contentsOf: contents.appendingPathComponent("Info.plist"))).flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) } as? [String: Any]
                let inside = plist?["CFBundleShortVersionString"] as? String
                guard UpdatePolicy.isSame(inside, version) else { throw FormatError("В архиве обновления другая версия: " + (inside ?? "?") + " вместо " + version + ".") }
                log("unpacked to \(executable.path)")
                return executable
            } catch { try? FileManager.default.removeItem(at: folder); throw error }
        }.value
    }

    /// Hands over to the unpacked new version (see `apply`) and quits this copy. `hidden`: the app comes back
    /// without a window, in the menu bar.
    @MainActor
    static func handOver(to executable: URL, version: String, hidden: Bool) throws {
        // The new version upgrades the root helper from this very archive: the helper checks the
        // signature again itself, so no administrator password is needed after an update.
        let paths = archive(version)
        Helper.keepArchive(paths.zip, signature: paths.signature, version: version)
        let process = Process()
        process.executableURL = executable
        process.arguments = ["--apply-update", installedPath, String(ProcessInfo.processInfo.processIdentifier)] + (hidden ? ["--hidden"] : [])
        do { try process.run() }
        catch { log("cannot start the new copy: \(error.localizedDescription)"); throw FormatError("Не удалось запустить новую версию: " + error.localizedDescription) }
        log("handed over to pid \(process.processIdentifier), quitting")
        // The new copy waits for this one to exit. terminate can be held back (an open sheet, a menu):
        // if the app is still alive two seconds later, it exits anyway; the helper stops the VPN on its own.
        for window in NSApp.windows { if let sheet = window.attachedSheet { window.endSheet(sheet) } }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { log("terminate did not finish, exiting"); exit(0) }
        NSApp.terminate(nil)
    }

    /// «Обновить»: everything at once, reporting each stage.
    @MainActor
    static func install(_ manifest: UpdateManifest, progress: @escaping @MainActor (String) -> Void) async throws {
        guard canReplaceItself else { throw FormatError("Перенесите Netlane в папку «Программы» и запустите оттуда: из текущего места приложение не может обновить себя.") }
        try await download(manifest, progress: progress)
        progress("Распаковываю…")
        let executable = try await unpack(manifest.version)
        progress("Перезапускаю Netlane…")
        try handOver(to: executable, version: manifest.version, hidden: false)
    }

    @discardableResult
    static func run(_ tool: String, _ arguments: [String]) -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice; process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return -1 }
        process.waitUntilExit()
        return process.terminationStatus
    }

    /// Waits until the installed app says that it is up (`markStarted`). An app that exits before that, or does
    /// not appear for a minute, has not started; one that is alive but slow is left alone.
    private static func started(_ target: String) -> Bool {
        let pattern = NSRegularExpression.escapedPattern(for: target + "/Contents/MacOS/Netlane")
        var seen = false
        for second in 0..<180 {
            sleep(1)
            // The process first, the note second: an app that reported and quit has started.
            let running = run("/usr/bin/pgrep", ["-f", pattern]) == 0
            if read("started") != nil { return true }
            if running { seen = true } else if seen || second >= 60 { return false }
        }
        return seen
    }

    /// Runs inside the freshly downloaded copy: waits for the old version to quit, puts itself in its
    /// place and opens it. If the new version does not start, the previous one comes back.
    /// Journal: ~/Library/Logs/Netlane/update.log.
    static func apply(target: String, pid: Int32, hidden: Bool) -> Never {
        func note(_ text: String) { log(text) }
        let source = Bundle.main.bundlePath
        note("update \(AppInfo.version): \(source) → \(target)")
        guard target.hasSuffix("/Netlane.app") || target.hasSuffix(".app"), source.hasSuffix(".app"), source != target else { note("unexpected paths"); exit(2) }
        for _ in 0..<600 where kill(pid, 0) == 0 { usleep(100_000) }
        if kill(pid, 0) == 0 { note("the old version did not quit"); exit(3) }
        // A hidden, unique name next to the app: a copy installed by an older installer belongs to root and
        // may not be deletable by this user, so a leftover must never block the next update.
        // Whatever happens next, this version does not install itself a second time.
        markAttempted(AppInfo.version)
        let parent = (target as NSString).deletingLastPathComponent
        let backup = parent + "/.Netlane.app.previous-" + String(Int(Date().timeIntervalSince1970))
        let open = ["-n", target] + (hidden ? ["--args", "--hidden"] : [])
        do {
            try FileManager.default.moveItem(atPath: target, toPath: backup)
            var installed = run("/usr/bin/ditto", [source, target]) == 0
            if installed {
                note("installed")
                try? FileManager.default.removeItem(at: Updater.note("started"))
                installed = run("/usr/bin/open", open) == 0 && started(target)
                note(installed ? "started" : "the new version did not start")
            }
            if installed {
                do { try FileManager.default.removeItem(atPath: backup) } catch { note("previous copy left at \(backup): \(error.localizedDescription)") }
            } else {
                try? FileManager.default.removeItem(atPath: target)
                try FileManager.default.moveItem(atPath: backup, toPath: target)
                note("the previous version is back")
                run("/usr/bin/open", open)
            }
        } catch {
            note("failed: \(error.localizedDescription)")
            run("/usr/bin/open", open)
        }
        try? FileManager.default.removeItem(atPath: (source as NSString).deletingLastPathComponent)
        exit(0)
    }
}
