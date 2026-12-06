import AVFoundation
import SwiftUI

/// Convoy for iPhone and iPad: a viewer only. Macs running Convoy in Server Mode appear by themselves
/// on the local network; one elsewhere, such as over Tailscale, is added once by its address.
@main
struct ConvoyApp: App {
    init() {
        // The server's sound plays as a video's would, with the ring switch on silent too.
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default, options: [.mixWithOthers])
        try? AVAudioSession.sharedInstance().setActive(true)
        ServerDirectory.shared.start()
        (SSHAccess.shared.transport as? DeviceSSHTransport)?.askForPassword = askForPassword
        #if DEBUG
        // CONVOY_TERMINAL=user@host opens a terminal on launch (for looking at it in the simulator), and
        // prints this device's public key so it can be put on that host.
        if let destination = ProcessInfo.processInfo.environment["CONVOY_TERMINAL"], let at = destination.firstIndex(of: "@") {
            print("convoy-key: " + DeviceSSHKey.publicKeyLine)
            let target = SSHTarget(user: String(destination[..<at]), host: String(destination[destination.index(after: at)...]))
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { SSHAccess.shared.transport.openSession(target) }
        }
        #endif
    }

    var body: some Scene {
        WindowGroup {
            ServerList()
                .preferredColorScheme(.dark)
                // convoy://everest opens a Mac by its name, for Shortcuts and links.
                .onOpenURL { url in ServerList.open(named: url.host() ?? "") }
        }
    }
}

/// The servers this device can see, kept current for SwiftUI.
@MainActor
final class DirectoryModel: ObservableObject {
    @Published private(set) var entries: [ServerDirectory.Entry] = []
    @Published private(set) var pins: [AppPins.Pin] = []
    private var pinObserver: NSObjectProtocol?

    init() {
        entries = ServerDirectory.shared.entries
        pins = AppPins.all
        pinObserver = NotificationCenter.default.addObserver(forName: AppPins.changed, object: nil, queue: .main) {
            [weak self] _ in MainActor.assumeIsolated { self?.pins = AppPins.all }
        }
        let previous = ServerDirectory.shared.onChange
        ServerDirectory.shared.onChange = { [weak self] in
            previous?()
            self?.entries = ServerDirectory.shared.entries
        }
    }
}

struct ServerList: View {
    @StateObject private var directory = DirectoryModel()
    @Environment(\.scenePhase) private var scenePhase
    @State private var addingAddress = false
    @State private var address = ""
    @State private var addProblem: String?

    private let columns = [GridItem(.adaptive(minimum: 300, maximum: 520), spacing: 20)]

    var body: some View {
        NavigationStack {
            ScrollView {
                if directory.entries.isEmpty {
                    emptyState
                } else {
                    if !pinnedApps.isEmpty {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 150, maximum: 240), spacing: 14)], spacing: 14) {
                            ForEach(pinnedApps, id: \.pin.app.bundleID) { item in
                                Button {
                                    ServerList.open(item.entry.server, app: item.pin.app)
                                } label: {
                                    AppTile(pin: item.pin, hostName: item.entry.server.name, isOnline: item.entry.isOnline)
                                }
                                .buttonStyle(.plain)
                                .disabled(!item.entry.isOnline)
                                .contextMenu {
                                    Button("Unpin", systemImage: "pin.slash", role: .destructive) {
                                        AppPins.toggle(
                                            RemoteApp(bundleID: item.pin.app.bundleID, name: item.pin.app.name), on: item.pin.serverID)
                                    }
                                }
                            }
                        }
                        .padding([.horizontal, .top], 20)
                    }
                    LazyVGrid(columns: columns, spacing: 24) {
                        ForEach(directory.entries, id: \.server.id) { entry in
                            // Tapped rather than a button, so the SSH button under it works on its own.
                            ListTile(entry: entry, live: scenePhase == .active)
                                .onTapGesture { if entry.isOnline { open(entry.server) } }
                        }
                    }
                    .padding(20)
                }
            }
            .navigationTitle("Convoy")
            .onAppear(perform: checkSSH)
            // A Mac found after the list appeared is checked as soon as it is.
            .onChange(of: directory.entries.map(\.server.id)) { _, _ in checkSSH() }
            .onChange(of: scenePhase) { _, phase in if phase == .active { checkSSH() } }
            .onReceive(Timer.publish(every: 30, on: .main, in: .common).autoconnect()) { _ in checkSSH() }
            .toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        address = ""
                        addingAddress = true
                    } label: {
                        Label("Add Mac by Address", systemImage: "plus")
                    }
                }
            }
            .alert(ServerDirectory.addressPrompt.title, isPresented: $addingAddress) {
                TextField(ServerDirectory.addressPrompt.placeholder, text: $address)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                Button("Cancel", role: .cancel) {}
                Button("Add") { add(address) }
            } message: {
                Text(ServerDirectory.addressPrompt.message)
            }
            .alert("Couldn't add that Mac", isPresented: Binding(get: { addProblem != nil }, set: { if !$0 { addProblem = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(addProblem ?? "")
            }
        }
    }

    /// Pinned apps whose Mac is known, with it.
    private var pinnedApps: [(pin: AppPins.Pin, entry: ServerDirectory.Entry)] {
        directory.pins.compactMap { pin in
            directory.entries.first { $0.server.id == pin.serverID }.map { (pin, $0) }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 14) {
            Image(systemName: "rectangle.on.rectangle")
                .font(.system(size: 44, weight: .light))
                .foregroundStyle(.secondary)
            Text("Looking for Macs…")
                .font(.title3.weight(.semibold))
            Text("Turn on Server Mode in Convoy on a Mac on this network and it appears here. For a Mac somewhere else, add it with +.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 360)
            ProgressView()
                .padding(.top, 4)
        }
        .padding(.top, 120)
        .frame(maxWidth: .infinity)
    }

    /// Looks again at what SSH can do for each Mac, at most every half minute.
    private func checkSSH() {
        SSHAccess.shared.check(directory.entries.map(\.server), unlessCheckedWithin: 30)
    }

    private func add(_ address: String) {
        ServerDirectory.shared.add(address: address) { problem in addProblem = problem }
    }

    /// Opens the server with this name once it has been found, waiting up to ten seconds for it.
    static func open(named name: String, attempt: Int = 0) {
        let match = ServerDirectory.shared.entries.first { $0.server.name.caseInsensitiveCompare(name) == .orderedSame }
        if let match, match.isOnline, open(match.server) {
            return
        } else if attempt < 20 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { open(named: name, attempt: attempt + 1) }
        }
    }

    private func open(_ server: KnownServer) {
        ServerList.open(server)
    }

    /// False when there is no window in front yet to show it in.
    @discardableResult
    static func open(_ server: KnownServer, app: PinnedApp? = nil) -> Bool {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let scene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        guard var top = scene?.windows.first(where: \.isKeyWindow)?.rootViewController ?? scene?.windows.first?.rootViewController
        else { return false }
        while let presented = top.presentedViewController { top = presented }
        guard !(top is StreamViewController) else { return true }
        top.present(StreamViewController(server: server, app: app), animated: true)
        return true
    }
}

/// A server's shared tile in the list. Its picture runs only while the tile is on screen and the app
/// is in front.
struct ListTile: View {
    let entry: ServerDirectory.Entry
    let live: Bool
    @StateObject private var preview: TilePreview
    @StateObject private var ssh: SSHTileState

    init(entry: ServerDirectory.Entry, live: Bool) {
        self.entry = entry
        self.live = live
        _preview = StateObject(wrappedValue: TilePreview(entry))
        _ssh = StateObject(wrappedValue: SSHTileState(server: entry.server, isOnline: entry.isOnline))
    }

    var body: some View {
        ServerTile(preview: preview, note: ssh.note) {
            SSHTileButton(ssh: ssh) { action in action?() }
        }
        .onAppear {
            ssh.isOnline = entry.isOnline
            if live, entry.isOnline { preview.start() }
        }
        .onDisappear { preview.stop() }
        .onChange(of: live) { _, isLive in
            if isLive, entry.isOnline { preview.start() } else { preview.stop() }
        }
        // The tile outlives the moment it was made: it follows the Mac coming online or going away.
        .onChange(of: entry.isOnline) { _, isOnline in
            ssh.isOnline = isOnline
            if isOnline, live { preview.start() }
        }
    }
}

/// A pinned app: its icon, with its name and the Mac it is on, as a Mac's Dock names it.
struct AppTile: View {
    let pin: AppPins.Pin
    let hostName: String
    let isOnline: Bool

    var body: some View {
        HStack(spacing: 12) {
            Group {
                if let png = pin.iconPNG, let icon = UIImage(data: png) {
                    Image(uiImage: icon).resizable()
                } else {
                    Image(systemName: "macwindow").resizable().scaledToFit().padding(8).foregroundStyle(.secondary)
                }
            }
            .frame(width: 44, height: 44)
            VStack(alignment: .leading, spacing: 2) {
                Text(pin.app.name)
                    .font(.headline)
                    .lineLimit(1)
                Text(isOnline ? hostName : "\(hostName) · Offline")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .background(Color(white: 0.08), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .opacity(isOnline ? 1 : 0.6)
    }
}

/// Asks for a server's login password, for SSH to use where there is no terminal to type it in, and
/// keeps it as Remember Password does. Then carries on with what needed it.
private func askForPassword(_ server: KnownServer, then: @escaping () -> Void) {
    let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    guard var top = (scenes.first { $0.activationState == .foregroundActive } ?? scenes.first)?.windows.first?.rootViewController
    else { return }
    while let presented = top.presentedViewController { top = presented }
    let prompt = ViewerSession.passwordPrompt(for: server.name)
    let alert = UIAlertController(title: prompt.title, message: prompt.message, preferredStyle: .alert)
    alert.addTextField { field in
        field.isSecureTextEntry = true
        field.placeholder = prompt.placeholder
        field.textContentType = .password
    }
    alert.addAction(UIAlertAction(title: "Cancel", style: .cancel))
    alert.addAction(UIAlertAction(title: prompt.confirm, style: .default) { [weak alert] _ in
        guard let password = alert?.textFields?.first?.text, !password.isEmpty,
            SavedPasswords.save(password, for: server.id, serverName: server.name)
        else { return }
        then()
    })
    top.present(alert, animated: true)
}
