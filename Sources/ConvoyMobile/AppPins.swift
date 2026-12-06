import UIKit

/// Apps on the Macs that this iPhone or iPad shows on their own, as tiles in its list, with the icons
/// the Macs sent. A tile opens just that app, sized to this screen.
enum AppPins {
    struct Pin: Codable, Equatable {
        var serverID: String
        var app: PinnedApp
        var iconPNG: Data?
    }

    static let changed = Notification.Name("ConvoyAppPinsChanged")
    private static let storageKey = "pinnedApps"

    static var all: [Pin] {
        guard let data = UserDefaults.standard.data(forKey: storageKey) else { return [] }
        return (try? JSONDecoder().decode([Pin].self, from: data)) ?? []
    }

    static func isPinned(_ app: PinnedApp, on serverID: String) -> Bool {
        all.contains { $0.serverID == serverID && $0.app == app }
    }

    /// Pins the app, or unpins it if it is pinned.
    static func toggle(_ app: RemoteApp, on serverID: String) {
        let pinned = PinnedApp(bundleID: app.bundleID, name: app.name)
        var pins = all
        if pins.contains(where: { $0.serverID == serverID && $0.app == pinned }) {
            pins.removeAll { $0.serverID == serverID && $0.app == pinned }
        } else {
            pins.append(Pin(serverID: serverID, app: pinned, iconPNG: app.iconPNG))
        }
        UserDefaults.standard.set(try? JSONEncoder().encode(pins), forKey: storageKey)
        NotificationCenter.default.post(name: changed, object: nil)
    }
}
