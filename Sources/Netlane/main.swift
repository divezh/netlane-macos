import SwiftUI

// The freshly downloaded copy is started with «--apply-update <installed app> <pid> [--hidden]»: it replaces the
// installed app with itself and opens it (see Updater.apply). Everything else is the normal start.
func applyUpdateIfAsked() {
    let arguments = CommandLine.arguments
    guard let index = arguments.firstIndex(of: "--apply-update"), arguments.count > index + 2, let pid = Int32(arguments[index + 2]) else { return }
    Updater.apply(target: arguments[index + 1], pid: pid, hidden: arguments.contains("--hidden"))
}

applyUpdateIfAsked()
if let index = CommandLine.arguments.firstIndex(of: "--render"), CommandLine.arguments.count > index + 1 {
    MainActor.assumeIsolated { Render.run(to: CommandLine.arguments[index + 1]) }
}
if #available(macOS 13.0, *) {
    NetlaneApp.main()
} else {
    MainActor.assumeIsolated { MontereyAppDelegate.run() }
}
