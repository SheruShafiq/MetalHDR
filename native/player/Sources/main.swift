import AppKit
import Foundation

setvbuf(stdout, nil, _IONBF, 0)
let args = Array(CommandLine.arguments.dropFirst())
if let i = args.firstIndex(of: "--compile-models"), i + 2 < args.count {
    do { try NeuralScaler.compileAll(from: URL(fileURLWithPath: args[i + 1]), to: URL(fileURLWithPath: args[i + 2])); exit(0) } catch { print("error: \(error)"); exit(1) }
}
if args.contains("--render") { exit(RenderCLI.run(args)) }
Prefs.testing = args.contains("--play-test") || args.contains("--ui-shot")
if args.contains("--ui-shot") { exit(UIShot.run(args)) }
if args.contains("--play-test") { exit(PlayTest.run(args)) }
PlayerApp.run()
