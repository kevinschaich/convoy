import Foundation

/// The shell text that runs an agent's command on a server the way it asked: over SSH in the account's
/// login shell, or inside the session at the server's screen. Root goes through sudo (`SSHAccess.run`).
enum RemoteCommand {
    /// Over SSH, in the account's login shell, so what its profile puts on PATH (Homebrew) is there.
    static func loginShell(_ command: String) -> String {
        "exec \"${SHELL:-/bin/zsh}\" -l -c " + quoted(command)
    }

    /// Inside the session at the screen, as a login item runs: there the login keychain is open, apps
    /// such as Messages can be scripted and macOS can ask its questions. SSH has none of that. The
    /// command runs once as a launchd job of that session; its output and exit status come back, and the
    /// job and its folder are removed. Stopped after `seconds`.
    static func inDesktop(_ command: String, seconds: Double) -> String {
        let encoded = Data(command.utf8).base64EncodedString()
        // It stops itself before Convoy gives up on the SSH connection, so it always cleans up.
        let tenths = max(Int((seconds - min(8, seconds / 3)) * 10), 10)
        let script = """
            [ "$(stat -f %Su /dev/console)" = "$(id -un)" ] || { echo "$(id -un) is not logged in at this Mac's screen"; exit 125; }
            d=$(mktemp -d /tmp/convoy-run.XXXXXX) || exit 125
            label="com.kevinschaich.convoy.run.${d##*.}"
            cleanup() { launchctl bootout "gui/$(id -u)/$label" 2>/dev/null; rm -rf "$d"; }
            trap 'cleanup; exit 129' HUP INT TERM PIPE
            echo \(encoded) | base64 -D > "$d/command"
            cat > "$d/job.plist" <<PLIST
            <?xml version="1.0" encoding="UTF-8"?>
            <plist version="1.0"><dict><key>Label</key><string>$label</string>
            <key>ProgramArguments</key><array><string>/bin/sh</string><string>-c</string>
            <string>$SHELL -l "$d/command" &gt; "$d/output" 2&gt;&amp;1; echo \\$? &gt; "$d/status"</string></array>
            <key>RunAtLoad</key><true/></dict></plist>
            PLIST
            launchctl bootstrap "gui/$(id -u)" "$d/job.plist" || { rm -rf "$d"; exit 125; }
            i=0; while [ ! -s "$d/status" ] && [ $i -lt \(tenths) ]; do sleep 0.1; i=$((i + 1)); done
            cat "$d/output" 2>/dev/null
            if [ -s "$d/status" ]; then s=$(cat "$d/status"); else
              echo "(stopped: still running after $((i / 10)) seconds; a dialog on the screen may be waiting for an answer)"; s=124
            fi
            cleanup
            exit $s
            """
        return "/bin/sh -c " + quoted(script)
    }

    /// Brings an app to the front of the screen and prints the name of the app that is then in front,
    /// so input meant for it cannot land in another. It asks AppKit through JavaScript for Automation,
    /// which works over SSH and scripts no other app, so macOS asks no permission for it.
    static func bringToFront(_ app: String) -> String {
        let front = "ObjC.import('AppKit'); $.NSWorkspace.sharedWorkspace.frontmostApplication.localizedName.js"
        return """
            open -a \(quoted(app)) || exit 1
            for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
              front=$(osascript -l JavaScript -e \(quoted(front)) 2>/dev/null)
              [ "$front" = \(quoted(app)) ] && break; sleep 0.1
            done
            echo "$front"
            """
    }

    static func quoted(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
