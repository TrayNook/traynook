#!/usr/bin/swift
// Scope a normal quit to one foreground check. Never stop a public build or a
// different checkout, and never start a copy that was already closed.
import AppKit

let dev = "io.github.mahenzon.TrayNook.dev"
let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
let app = root.appendingPathComponent("dist/TrayNook Dev.app").resolvingSymlinksInPath()
let check = Process()
let arguments = CommandLine.arguments.dropFirst()
guard let command = arguments.first, FileManager.default.isExecutableFile(atPath: command) else {
  fputs("Usage: Scripts/with-traynook-closed.swift path/to/check [arguments...]\n", stderr)
  exit(2)
}
check.executableURL = URL(fileURLWithPath: command)
check.arguments = Array(arguments.dropFirst())

func running() -> [NSRunningApplication] {
  [dev, "io.github.mahenzon.TrayNook"].flatMap {
    NSRunningApplication.runningApplications(withBundleIdentifier: $0)
  }.filter { !$0.isTerminated }
}

func isLocalDev(_ process: NSRunningApplication) -> Bool {
  process.bundleIdentifier == dev && process.bundleURL?.resolvingSymlinksInPath().path == app.path
    && process.isFinishedLaunching
}

func waitUntil(_ ready: () -> Bool) -> Bool {
  let deadline = ContinuousClock.now + .seconds(10)
  while !ready() && ContinuousClock.now < deadline {
    RunLoop.current.run(until: Date().addingTimeInterval(0.05))
  }
  return ready()
}

func restore() -> Bool {
  // Someone may have launched the app during the check. Avoid a reopen
  // event (which opens Settings) and never run two menu bar controllers.
  if running().isEmpty {
    let launch = Process()
    launch.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    launch.arguments = ["-g", app.path]
    do { try launch.run() } catch { return false }
    launch.waitUntilExit()
    guard launch.terminationStatus == 0 else { return false }
  }
  return waitUntil {
    let apps = running()
    return apps.count == 1 && isLocalDev(apps[0])
  }
}

var interrupted: Int32?
let signals = [SIGINT, SIGTERM, SIGHUP].map { number in
  signal(number, SIG_IGN)
  let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
  source.setEventHandler {
    interrupted = 128 + number
    if check.isRunning { check.terminate() }
  }
  source.resume()
  return source
}

let runCheck = { () -> Int32 in
  guard interrupted == nil, running().isEmpty else { return interrupted ?? 1 }
  do { try check.run() } catch {
    fputs("Could not run check: \(error.localizedDescription)\n", stderr)
    return 1
  }
  check.waitUntilExit()
  return interrupted ?? (check.terminationReason == .exit ? check.terminationStatus : 128 + check.terminationStatus)
}

let initial = running()
guard let original = initial.first else { exit(runCheck()) }
guard initial.count == 1, isLocalDev(original), !original.isActive,
  Bundle(url: app)?.bundleIdentifier == dev, original.terminate() else {
  fputs("Expected one inactive TrayNook Dev from this checkout. No checks ran.\n", stderr)
  exit(1)
}
let closed = waitUntil { original.isTerminated }
let result = closed ? runCheck() : 1
guard restore() else {
  fputs("Could not verify TrayNook Dev after the check. Check the running app and reopen \(app.path).\n", stderr)
  exit(1)
}
print("TrayNook Dev is running again.")
exit(result)
