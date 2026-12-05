// MetalHDR: system-wide SDR→HDR for chosen apps (menu bar app).
//   MetalHDR                 run (menu bar)
//   MetalHDR --ctl '<json>'  talk to the running app (see Control.swift)
import AppKit
import Foundation

setvbuf(stdout, nil, _IONBF, 0)
let args = Array(CommandLine.arguments.dropFirst())
if args.contains("--self-test") { exit(SelfTest.run()) }
if args.contains("--bench") { exit(Bench.run()) }
if let i = args.firstIndex(of: "--ctl") { exit(Control.client(i + 1 < args.count ? args[i + 1] : "{\"cmd\":\"status\"}")) }
#if METALHDR_DEBUG
if let i = args.firstIndex(of: "--render-ui"), i + 1 < args.count { exit(renderUI(to: args[i + 1])) }
#endif
ScreenApp.run()
