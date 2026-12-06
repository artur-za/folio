import Foundation

enum PageCaptureBridge {
    static let host = "studio.folio.capture"
    static let origin = "chrome-extension://eeminajolhemkepjimjcmhepkiegllho/"
    static let maxMessageBytes = 64 * 1024 * 1024
    static var inbox: URL { URL.applicationSupportDirectory.appending(path: "Folio/PageCaptures", directoryHint: .isDirectory) }

    static func fileURL(for id: UUID, in directory: URL) -> URL {
        directory.appendingPathComponent(id.uuidString + ".json")
    }

    // sendNativeMessage starts a separate process for each message. It must never enter NSApplication.run().
    static func runIfRequested() -> Bool {
        guard let caller = CommandLine.arguments.dropFirst().first, caller.hasPrefix("chrome-extension://") else { return false }
        let response = receive(from: caller, input: .standardInput, directory: inbox, open: openInFolio)
        try? writeReply(response, to: .standardOutput)
        return true
    }

    struct Reply: Codable {
        let ok: Bool
        let error: String?
        let archiveSaved: Bool?
    }

    static func receive(from caller: String, input: FileHandle, directory: URL,
                        open: (URL) throws -> Void) -> Reply {
        guard caller == origin else { return Reply(ok: false, error: "Неизвестное расширение браузера.", archiveSaved: nil) }
        do {
            let data = try readMessage(from: input)
            let page = try SavedPagePayload.decode(data)
            let id = UUID()
            let fm = FileManager.default
            try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try data.write(to: fileURL(for: id, in: directory), options: .atomic)
            // Only the queue ID crosses LaunchServices. Page contents stay in the local inbox.
            do { try open(URL(string: "folio://save-page?id=" + id.uuidString)!) }
            catch { return Reply(ok: false, error: "Снимок в очереди. Откройте Folio, чтобы его импортировать.", archiveSaved: nil) }
            return Reply(ok: true, error: nil, archiveSaved: page.archive != nil)
        } catch {
            return Reply(ok: false, error: "Не удалось принять снимок страницы в Folio.", archiveSaved: nil)
        }
    }

    private static func readMessage(from input: FileHandle) throws -> Data {
        let header = try readExactly(4, from: input)
        let count = Int(header.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) })
        guard (1...maxMessageBytes).contains(count) else { throw CocoaError(.fileReadCorruptFile) }
        let message = try readExactly(count, from: input)
        // A JSON object in UTF-8 cannot contain a literal zero byte (including UTF-16/32 padding).
        guard !message.contains(0), String(validating: message, as: UTF8.self) != nil else {
            throw CocoaError(.fileReadInapplicableStringEncoding)
        }
        return message
    }

    private static func readExactly(_ count: Int, from handle: FileHandle) throws -> Data {
        var buffer = Data()
        while buffer.count < count {
            guard let part = try handle.read(upToCount: min(1_048_576, count - buffer.count)), !part.isEmpty else {
                throw CocoaError(.fileReadCorruptFile)
            }
            buffer.append(part)
        }
        return buffer
    }

    static func writeReply(_ reply: Reply, to output: FileHandle) throws {
        let json = try JSONEncoder().encode(reply)
        // Native messaging uses a native-endian, unsigned 32-bit byte count in each direction.
        var length = UInt32(json.count)
        var frame = withUnsafeBytes(of: &length) { Data($0) }
        frame.append(json)
        try output.write(contentsOf: frame)
    }

    private static func openInFolio(_ url: URL) throws {
        let bundle = Bundle.main
        guard bundle.bundleURL.pathExtension == "app", bundle.bundleIdentifier == "studio.folio.references" else {
            throw CocoaError(.executableNotLoadable)
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        process.arguments = ["-a", bundle.bundleURL.path, url.absoluteString]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw CocoaError(.executableLoad) }
    }

    @discardableResult
    static func registerInstalledBrowsers() -> [String] {
        let bundle = Bundle.main
        guard bundle.bundleURL.pathExtension == "app", bundle.bundleIdentifier == "studio.folio.references",
              let executable = bundle.executableURL else { return [] }
        return registerInstalledBrowsers(in: .applicationSupportDirectory, executable: executable)
    }

    static func registerInstalledBrowsers(in support: URL, executable: URL) -> [String] {
        let browsers = [("Google Chrome", "Google/Chrome"), ("Arc", "Arc/User Data"), ("Microsoft Edge", "Microsoft Edge"),
                        ("Brave", "BraveSoftware/Brave-Browser"), ("Chromium", "Chromium"), ("Яндекс Браузер", "Yandex/YandexBrowser")]
        let manifest: [String: Any] = ["name": host, "description": "Сохранить страницу в Folio",
                                       "path": executable.path, "type": "stdio", "allowed_origins": [origin]]
        let fm = FileManager.default
        var failures: [String] = []
        for (name, path) in browsers {
            let profileRoot = support.appending(path: path, directoryHint: .isDirectory)
            var isDirectory: ObjCBool = false
            guard fm.fileExists(atPath: profileRoot.path, isDirectory: &isDirectory), isDirectory.boolValue else { continue }
            do {
                let hosts = profileRoot.appendingPathComponent("NativeMessagingHosts", isDirectory: true)
                try fm.createDirectory(at: hosts, withIntermediateDirectories: true)
                let file = hosts.appendingPathComponent(host + ".json")
                let data = try JSONSerialization.data(withJSONObject: manifest, options: [.sortedKeys, .prettyPrinted])
                if (try? Data(contentsOf: file)) != data { try data.write(to: file, options: .atomic) }
            } catch { failures.append(name) }
        }
        return failures
    }
}
