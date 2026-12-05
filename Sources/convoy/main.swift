import AppKit
import Foundation

setvbuf(stdout, nil, _IOLBF, 0)
if SSHAccess.answerPasswordQuestion() { exit(0) }
let arguments = Array(CommandLine.arguments.dropFirst())

var options = AppDelegate.LaunchOptions()
options.forceServer = arguments.contains("--server")

// A terminated server must still take its virtual display away.
for signalNumber in [SIGTERM, SIGINT, SIGHUP] {
    signal(signalNumber, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: signalNumber, queue: .main)
    source.setEventHandler {
        Server.shared.stopNow()
        exit(0)
    }
    source.resume()
    signalSources.append(source)
}

// SIGUSR2 starts a fresh copy of the app from disk and exits, so a server can be updated without
// anything opening on its screen. The copy is a new process: replacing this one in place (exec) keeps
// the process id, which leaves the menu bar connection retrying ten times a second and freezes the
// process for about 95 ms twice a second.
signal(SIGUSR2, SIG_IGN)
let restartSource = DispatchSource.makeSignalSource(signal: SIGUSR2, queue: .main)
restartSource.setEventHandler {
    Server.shared.stopNow()
    let replacement = Process()
    replacement.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
    replacement.arguments = Array(CommandLine.arguments.dropFirst())
    try? replacement.run()
    exit(0)
}
restartSource.resume()
signalSources.append(restartSource)

let application = NSApplication.shared
let delegate = AppDelegate(options: options)
application.delegate = delegate
application.setActivationPolicy(.accessory)
application.run()
