//
//  ShareInbox.swift
//  Nearo
//
//  Receives what the "Nearo" Share-menu extension hands over and sends it to
//  the connected phone. The writing side is NearoShare/ShareHandoff.swift;
//  the names below must match it.
//

import AppKit
import UserNotifications

@MainActor
final class ShareInbox {
    static let shared = ShareInbox()

    private static let pasteboardName = NSPasteboard.Name("com.anwar.Nearo.share")
    /// Connected devices, published for the extension's "Send to" chooser.
    private static let devicesPasteboardName = NSPasteboard.Name("com.anwar.Nearo.devices")
    private static let notificationName = Notification.Name("com.anwar.Nearo.shareRequest")
    /// Items older than this are ignored, so a stale hand-off is never replayed.
    private static let maximumAge: TimeInterval = 120

    private enum Key {
        static let kind = NSPasteboard.PasteboardType("com.anwar.nearo.kind")
        static let created = NSPasteboard.PasteboardType("com.anwar.nearo.created")
        static let path = NSPasteboard.PasteboardType("com.anwar.nearo.path")
        static let data = NSPasteboard.PasteboardType("com.anwar.nearo.data")
        static let name = NSPasteboard.PasteboardType("com.anwar.nearo.name")
        static let value = NSPasteboard.PasteboardType("com.anwar.nearo.value")
        static let device = NSPasteboard.PasteboardType("com.anwar.nearo.device")
        static let devices = NSPasteboard.PasteboardType("com.anwar.nearo.devices")
    }

    private var observer: NSObjectProtocol?
    private var publishedDevices: [[String: String]]?

    /// Lets the Share extension offer a choice when more than one device is
    /// connected. Only names, IDs and symbols; nothing sensitive.
    func publishConnectedDevices(_ devices: [DeviceViewModel]) {
        let list = devices.map { ["id": $0.id, "name": $0.name, "symbol": $0.deviceType.systemImageName] }
        guard list != publishedDevices,
              let json = try? JSONSerialization.data(withJSONObject: list) else { return }
        publishedDevices = list
        let pasteboard = NSPasteboard(name: Self.devicesPasteboardName)
        pasteboard.clearContents()
        pasteboard.setData(json, forType: Key.devices)
    }

    /// Shared data (e.g. photos) is written here before sending.
    private var outgoingDirectory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("NearoOutgoing", isDirectory: true)
    }

    func start() {
        guard observer == nil else { return }
        removeOldOutgoingFiles()
        observer = DistributedNotificationCenter.default().addObserver(
            forName: Self.notificationName, object: nil, queue: .main
        ) { _ in
            Task { @MainActor in ShareInbox.shared.drain() }
        }
        // The extension launches Nearo when it isn't running; pick up what it left.
        // Give discovery a moment so a known phone has reconnected first.
        Task {
            try? await Task.sleep(for: .seconds(4))
            drain()
        }
    }

    private func drain() {
        let pasteboard = NSPasteboard(name: Self.pasteboardName)
        guard let items = pasteboard.pasteboardItems, !items.isEmpty else { return }
        // Items are read lazily from the pasteboard server, so copy every value
        // out before clearing; after clearContents() they all read as nil.
        let entries = items.map { item in
            Dictionary(uniqueKeysWithValues: item.types.compactMap { type in
                item.data(forType: type).map { (type, $0) }
            })
        }
        pasteboard.clearContents()

        var files: [URL] = []
        var folders: [URL] = []
        var links: [URL] = []
        var texts: [String] = []
        var chosenDeviceId: String?
        let now = Date().timeIntervalSince1970

        for item in entries {
            func string(_ key: NSPasteboard.PasteboardType) -> String? {
                item[key].flatMap { String(data: $0, encoding: .utf8) }
            }
            guard let created = string(Key.created).flatMap(Double.init),
                  now - created < Self.maximumAge,
                  let kind = string(Key.kind) else { continue }
            chosenDeviceId = chosenDeviceId ?? string(Key.device)

            switch kind {
            case "file":
                guard let path = string(Key.path) else { continue }
                var isDirectory: ObjCBool = false
                guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) else { continue }
                if isDirectory.boolValue {
                    folders.append(URL(fileURLWithPath: path, isDirectory: true))
                } else {
                    files.append(URL(fileURLWithPath: path))
                }
            case "data":
                if let data = item[Key.data],
                   let url = writeOutgoing(data, name: string(Key.name) ?? "Shared") {
                    files.append(url)
                }
            case "url":
                if let url = string(Key.value).flatMap(URL.init(string:)),
                   ["http", "https"].contains(url.scheme?.lowercased()) {
                    links.append(url)
                }
            case "text":
                if let text = string(Key.value), !text.isEmpty {
                    texts.append(text)
                }
            default:
                continue
            }
        }

        let total = files.count + folders.count + links.count + texts.count
        guard total > 0 else {
            NearoLog("[ShareInbox] Nothing sendable in \(entries.count) shared item(s)")
            return
        }

        let model = NearoAppModel.shared
        let device: DeviceViewModel
        if let chosenDeviceId {
            // Picked in the extension's chooser; it may have disconnected since.
            guard let chosen = model.connectedDevices.first(where: { $0.id == chosenDeviceId }) else {
                notify(title: "Device disconnected", body: "The device you chose is no longer connected. Share again to pick another.")
                return
            }
            device = chosen
        } else if let primary = model.primaryDevice {
            device = primary
        } else {
            notify(title: "No phone connected", body: "Open KDE Connect on your phone, then share again.")
            return
        }

        NearoLog("[ShareInbox] Sending \(files.count) file(s), \(folders.count) folder(s), \(links.count) link(s), \(texts.count) text(s) to \(device.name)")
        for link in links { NearoService.shared.sendURL(link, to: device.id) }
        for text in texts { NearoService.shared.sendText(text, to: device.id) }
        let names = files.map(\.lastPathComponent) + folders.map { Self.zipName(for: $0) }
        notify(title: "Sending to \(device.name)", body: summary(names: names, links: links.count, texts: texts.count))

        if folders.isEmpty {
            if !files.isEmpty { device.sendFiles(files) }
            return
        }
        // Zipping a large folder takes a while, so it happens off the main actor.
        let staging = outgoingDirectory
        Task {
            let zips = await Task.detached { folders.compactMap { Self.zip($0, into: staging) } }.value
            if zips.count < folders.count {
                notify(title: "Some folders weren't sent", body: "Nearo couldn't zip them. Check that the folders are still there and readable.")
            }
            let all = files + zips
            if !all.isEmpty { device.sendFiles(all) }
        }
    }

    private nonisolated static func zipName(for folder: URL) -> String {
        folder.lastPathComponent + ".zip"
    }

    /// The phone can't receive folders, so each one is sent as a zip.
    private nonisolated static func zip(_ folder: URL, into staging: URL) -> URL? {
        let directory = staging.appendingPathComponent(UUID().uuidString, isDirectory: true)
        let zip = directory.appendingPathComponent(zipName(for: folder))
        let ditto = Process()
        ditto.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        // Without --norsrc and --noextattr, ditto adds "._" AppleDouble files that show up on the phone.
        // No --keepParent: unzip tools already extract into a folder named after the zip.
        ditto.arguments = ["-c", "-k", "--norsrc", "--noextattr", "--noacl", folder.path, zip.path]
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try ditto.run()
            ditto.waitUntilExit()
        } catch {
            NearoLog("[ShareInbox] Could not zip \(folder.lastPathComponent): \(error)")
            return nil
        }
        guard ditto.terminationStatus == 0 else {
            NearoLog("[ShareInbox] ditto exited with \(ditto.terminationStatus) zipping \(folder.lastPathComponent)")
            return nil
        }
        return zip
    }

    private func summary(names: [String], links: Int, texts: Int) -> String {
        var parts: [String] = []
        if names.count == 1 { parts.append(names[0]) }
        if names.count > 1 { parts.append("\(names.count) files") }
        if links > 0 { parts.append(links == 1 ? "a link" : "\(links) links") }
        if texts > 0 { parts.append(texts == 1 ? "some text" : "\(texts) texts") }
        return parts.formatted(.list(type: .and))
    }

    private func writeOutgoing(_ data: Data, name: String) -> URL? {
        let directory = outgoingDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let url = SafeFilename.uniqueURL(in: directory, for: name)
            try data.write(to: url, options: .atomic)
            return url
        } catch {
            NearoLog("[ShareInbox] Could not stage shared data: \(error)")
            return nil
        }
    }

    /// Staged copies are only needed until they're sent; clear out old ones.
    private func removeOldOutgoingFiles() {
        let cutoff = Date().addingTimeInterval(-24 * 3600)
        let contents = (try? FileManager.default.contentsOfDirectory(
            at: outgoingDirectory, includingPropertiesForKeys: [.contentModificationDateKey]
        )) ?? []
        for url in contents {
            let modified = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate ?? .distantPast
            if modified < cutoff { try? FileManager.default.removeItem(at: url) }
        }
    }

    private func notify(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }
}
