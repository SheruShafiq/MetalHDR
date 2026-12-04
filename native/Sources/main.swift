// MetalHDR Helper: one binary, three roles.
//
//   * Native-messaging host for the Chrome extension (Chrome starts it with the
//     calling extension's origin as the first argument): live display
//     brightness / EDR headroom, ffprobe/ffmpeg playback of any local file
//     over a token-protected 127.0.0.1 HTTP server, and "Open With" requests.
//   * "Open With MetalHDR" app (launched by Finder / LaunchServices): hands
//     the files to the extension's player through a spool folder.
//   * Command-line tools for testing (--displays, --probe, --locate, --open).
import AppKit
import Foundation

let helperVersion = "0.1.0"

signal(SIGPIPE, SIG_IGN)
let args = CommandLine.arguments

if args.count > 1, args[1].hasPrefix("chrome-extension://") {
    Host.run(origin: args[1])
} else if args.count > 1, args[1].hasPrefix("--") {
    exit(CLI.run(Array(args.dropFirst())))
} else {
    OpenWithApp.run()
}
