//
//  ClipboardPlugin.swift
//  Nearo
//

import AppKit
import Foundation

public final class ClipboardPlugin: NearoPlugin, @unchecked Sendable {
    public let supportedPacketTypes = [
        "kdeconnect.clipboard",
        "kdeconnect.clipboard.connect"
    ]

    private var lastChangeCount: Int = 0
    private let state = nearo_clipboard_new()!

    private enum Source: UInt8 { case local, remote, reconnect }
    private func changed(_ text: String, source: Source, stamp: Int64 = 0, now: Int64) -> Bool {
        Data(text.utf8).withUnsafeBytes { bytes in
            nearo_clipboard_change(state, bytes.bindMemory(to: UInt8.self).baseAddress, bytes.count, source.rawValue, stamp, now)
        }
    }

    deinit { nearo_clipboard_free(state) }
    private var timer: Timer?
    @MainActor var onLocalChange: ((String) -> Void)?

    public init() {
        self.lastChangeCount = NSPasteboard.general.changeCount
        if let initial = NSPasteboard.general.string(forType: .string), !initial.isEmpty {
            _ = changed(initial, source: .local, now: 0)
        }
        startMonitoring()
    }

    private func startMonitoring() {
        DispatchQueue.main.async {
            self.timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.checkPasteboard() }
            }
        }
    }

    @MainActor private func checkPasteboard() {
        let currentCount = NSPasteboard.general.changeCount
        guard currentCount != lastChangeCount else { return }
        lastChangeCount = currentCount

        guard let text = NSPasteboard.general.string(forType: .string), !text.isEmpty else { return }

        guard changed(text, source: .local, now: Int64(Date().timeIntervalSince1970 * 1000)) else { return }
        NearoLog("[ClipboardPlugin] Broadcasting clipboard change to paired devices")
        onLocalChange?(text)
    }

    public func onConnected(connection: DeviceConnection) {}
    public func onDisconnected(connection: DeviceConnection) {}

    public func handlePacket(connection: DeviceConnection, packet: NetworkPacket) {
        guard packet.type == "kdeconnect.clipboard" || packet.type == "kdeconnect.clipboard.connect" else { return }

        guard let deviceId = connection.peerDeviceInfo?.deviceId,
              let paired = TrustStore.shared.pairedDevice(for: deviceId),
              paired.isClipboardSyncEnabled else {
            return
        }

        guard let content = packet.string(for: "content") else { return }

        let source: Source = packet.type == "kdeconnect.clipboard.connect" ? .reconnect : .remote
        guard changed(content, source: source, stamp: packet.int64(for: "timestamp"),
                      now: Int64(Date().timeIntervalSince1970 * 1000)) else { return }

        DispatchQueue.main.async {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(content, forType: .string)
            self.lastChangeCount = NSPasteboard.general.changeCount
            NearoLog("[ClipboardPlugin] Synced clipboard from \(connection.peerDeviceInfo?.deviceName ?? "Device")")
        }
    }
}
