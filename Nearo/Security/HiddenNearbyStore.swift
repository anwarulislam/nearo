//
//  HiddenNearbyStore.swift
//  Nearo
//
//  Persists unpaired nearby devices the user chose to hide from discovery lists.
//

import Foundation

public struct HiddenNearbyDevice: Codable, Identifiable, Equatable, Sendable {
    public let deviceId: String
    public var deviceName: String
    public var deviceType: DeviceType

    public var id: String { deviceId }
}

extension Notification.Name {
    static let hiddenNearbyDevicesDidChange = Notification.Name("NearoHiddenNearbyDevicesDidChange")
}

nonisolated public final class HiddenNearbyStore: @unchecked Sendable {
    public static let shared = HiddenNearbyStore()
    static let defaultsKey = "nearo_hidden_nearby_devices"

    private let lock = NSLock()
    private let defaults: UserDefaults
    private var devices: [String: HiddenNearbyDevice] = [:]

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        load()
    }

    public func isHidden(_ deviceId: String) -> Bool {
        lock.withLock {
            devices[deviceId] != nil
        }
    }

    public func allHidden() -> [HiddenNearbyDevice] {
        lock.withLock {
            devices.values.sorted {
                $0.deviceName.localizedStandardCompare($1.deviceName) == .orderedAscending
            }
        }
    }

    public func hide(deviceId: String, name: String, type: DeviceType) {
        let changed = lock.withLock { () -> Bool in
            let entry = HiddenNearbyDevice(deviceId: deviceId, deviceName: name, deviceType: type)
            if devices[deviceId] == entry {
                return false
            }
            devices[deviceId] = entry
            saveLocked()
            return true
        }
        if changed {
            notifyChange()
        }
    }

    public func unhide(deviceId: String) {
        let changed = lock.withLock { () -> Bool in
            guard devices.removeValue(forKey: deviceId) != nil else { return false }
            saveLocked()
            return true
        }
        if changed {
            notifyChange()
        }
    }

    public func unhideAll() {
        let changed = lock.withLock { () -> Bool in
            guard !devices.isEmpty else { return false }
            devices.removeAll()
            saveLocked()
            return true
        }
        if changed {
            notifyChange()
        }
    }

    private func load() {
        guard let data = defaults.data(forKey: Self.defaultsKey),
              let decoded = try? JSONDecoder().decode([String: HiddenNearbyDevice].self, from: data) else {
            devices = [:]
            return
        }
        devices = decoded
    }

    private func saveLocked() {
        guard let data = try? JSONEncoder().encode(devices) else { return }
        defaults.set(data, forKey: Self.defaultsKey)
    }

    private func notifyChange() {
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .hiddenNearbyDevicesDidChange, object: self)
        }
    }
}
