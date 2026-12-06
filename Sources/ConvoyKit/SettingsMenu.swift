#if os(iOS)
import UIKit
#endif

/// One choice in a viewer's settings menu. The Mac and the iPhone and iPad each draw it as their own
/// kind of menu; what is in it, and what each choice does, is decided once here.
struct SettingsMenuItem {
    var title: String
    /// Said beside the title on a Mac, under it on an iPhone or iPad.
    var detail: String?
    /// An SF Symbol, where the platform's menus show one.
    var symbol: String?
    var isOn = false
    var isEnabled = true
    /// Nil for an entry that only informs.
    var action: (() -> Void)?
}

struct SettingsMenuSection {
    var title: String?
    var items: [SettingsMenuItem]
}

extension ViewerSession {
    /// The settings menu for a picture made for `display`, made afresh each time it opens so it shows
    /// the present choices. A Mac lists its `displays` first, to show which one the picture is made
    /// for. `extraItems` go with the switches at the end (Pin to Dock, Show Whole Screen).
    func settingsMenu(
        for display: ViewerDisplay?, displays: [ViewerDisplay] = [], extraItems: [SettingsMenuItem] = [],
        askForPassword: @escaping () -> Void, toggleStreamInfo: @escaping () -> Void, applied: @escaping () -> Void
    ) -> [SettingsMenuSection] {
        var sections: [SettingsMenuSection] = []
        if !displays.isEmpty {
            sections.append(SettingsMenuSection(title: "Optimized For", items: displays.map { other in
                SettingsMenuItem(
                    title: other.name, detail: "\(other.pixelWidth) × \(other.pixelHeight), \(other.refreshHertz) Hz",
                    isOn: other.name == display?.name, isEnabled: false)
            }))
        }
        if let display {
            let chosen = display.chosenSize(in: settings)
            sections.append(SettingsMenuSection(title: "Scaling", items: display.offeredSizes(in: settings).map { size in
                SettingsMenuItem(title: display.label(for: size), isOn: size == chosen) { [weak self] in
                    self?.settings.sizeKeys[display.name] = size.key
                    self?.apply()
                    applied()
                }
            }))
        }

        let ceiling = measuredMegabitsPerSecond
        var qualities = StreamQuality.allCases.map { quality in
            // A target the connection cannot carry is not offered.
            SettingsMenuItem(
                title: quality.label, detail: ViewerSettings.detail(for: quality, megabitsPerSecond: ceiling),
                isOn: quality == settings.quality, isEnabled: !ViewerSettings.exceedsLink(quality, megabitsPerSecond: ceiling)
            ) { [weak self] in
                self?.settings.quality = quality
                self?.apply()
                applied()
            }
        }
        qualities.append(SettingsMenuItem(title: "Measure Connection Again", symbol: "speedometer") { [weak self] in
            self?.measureSpeed()
        })
        sections.append(SettingsMenuSection(
            title: ceiling.map { String(format: "Quality (connection carries %.0f Mbit/s)", $0) } ?? "Quality",
            items: qualities))

        var switches = [
            SettingsMenuItem(title: "Play Sound", symbol: "speaker.wave.2", isOn: settings.playsSound) { [weak self] in
                self?.settings.playsSound.toggle()
                self?.apply()
                applied()
            },
        ]
        // A window showing one app never types the password, so it does not offer to keep one.
        if unlocksScreen {
            switches.append(SettingsMenuItem(
                title: "Remember Password for \(hostName)", symbol: "key", isOn: hasSavedPassword
            ) { [weak self] in
                guard let self else { return }
                if self.hasSavedPassword { self.forgetPassword() } else { askForPassword() }
            })
        }
        switches += extraItems
        switches.append(SettingsMenuItem(
            title: "Show Stream Info", symbol: "info.circle", isOn: ViewerSettings.showsStreamInfo, action: toggleStreamInfo))
        sections.append(SettingsMenuSection(items: switches))
        return sections
    }

    /// What to ask before keeping the server's login password.
    var passwordPrompt: (title: String, message: String, placeholder: String, confirm: String) {
        Self.passwordPrompt(for: hostName)
    }

    static func passwordPrompt(for hostName: String) -> (title: String, message: String, placeholder: String, confirm: String) {
        #if os(macOS)
        let device = "this Mac"
        #else
        let device = "this \(UIDevice.current.model)"
        #endif
        return (
            "Remember the login password for \(hostName)?",
            "Convoy will type it at \(hostName)'s lock screen for you, so you don't have to log in each time. It is kept in "
                + "\(device)'s keychain, and sent to \(hostName) over Convoy's encrypted connection when its screen is locked.",
            "Password for \(hostName)", "Remember"
        )
    }
}
