//
//  LibraryStatus.swift
//  MultiScan
//
//  What iCloud can bring to light about the library while the app is running, for the views to react to. `AppModelContainer` looks (after every download, and when the app comes to the front) and writes it down here.
//
//  - **Another device writes with a newer version of the app.** This build can't read all of what is there and would write over it, so the "Update Required" screen takes the place of the app in every window at once. Looking only at launch wasn't enough: the check runs before that session's download, and the app can stay open for days after it.
//  - **Another device may still run an older version.** 1.6 shows the pages 2.0 has edited as blank and saves over them, and a copy that is already running doesn't notice (see `SchemaMetadata`). All 2.0 can do is say so, once for each device.
//

import Foundation
import Observation

@Observable
final class LibraryStatus {
    static let shared = LibraryStatus()

    /// The schema version of data that has arrived from a newer version of the app. Once it is set the store is off limits (`AppModelContainer.isStoreUsable`), until the app is updated.
    private(set) var newerVersion: Int?

    /// The devices to warn about: last heard from with an older version, recently, and not mentioned before. Empty when there is nothing to say.
    private(set) var devicesToUpdate: Set<String> = []

    /// UserDefaults key for the devices the user has been told about, by `SchemaMetadata.deviceID`.
    static let mentionedDevicesKey = "multiScanMentionedOlderDevices"

    /// How recently a device must have been in use to be worth a warning. One that hasn't opened the library for longer is more likely to be gone than to be running.
    static let olderDeviceWindow: TimeInterval = 30 * 24 * 60 * 60

    @ObservationIgnored private let defaults: UserDefaults

    /// Tests make their own, with their own preferences; the app uses `shared`.
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func foundData(fromNewerVersion version: Int) {
        newerVersion = version
    }

    func foundDevices(onOlderVersion devices: Set<String>) {
        let mentioned = defaults.stringArray(forKey: Self.mentionedDevicesKey) ?? []
        let new = devices.subtracting(mentioned)
        if new != devicesToUpdate { devicesToUpdate = new }
    }

    /// The user has read the warning.
    func dismissDevicesToUpdate() {
        guard !devicesToUpdate.isEmpty else { return }
        let mentioned = Set(defaults.stringArray(forKey: Self.mentionedDevicesKey) ?? [])
        defaults.set(mentioned.union(devicesToUpdate).sorted(), forKey: Self.mentionedDevicesKey)
        devicesToUpdate = []
    }
}
