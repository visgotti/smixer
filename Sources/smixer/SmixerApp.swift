import AppKit
import SwiftUI

/// Front door for both the menu-bar app and the headless `--selftest` path.
@main
enum Launcher {
    static func main() {
        if CommandLine.arguments.contains("--selftest") {
            SelfTest.run()
        }
        if CommandLine.arguments.contains("--presettest") {
            PresetTest.run()
        }
        if CommandLine.arguments.contains("--rescuetest") {
            RescueTest.run()
        }
        if CommandLine.arguments.contains("--dump") {
            ProcessDump.run()
        }
        SmixerApp.main()
    }
}

struct SmixerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @ObservedObject private var model = MixerModel.shared

    var body: some Scene {
        MenuBarExtra {
            MixerView(model: model)
        } label: {
            Image(systemName: model.hasAdjustments ? "slider.vertical.3" : "speaker.wave.2")
        }
        .menuBarExtraStyle(.window)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var signalSources: [DispatchSourceSignal] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        installSignalHandlers()
    }

    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated { MixerModel.shared.shutDown() }
    }

    /// A killed process would otherwise leave its taps alive and its apps muted, so
    /// catch the terminal signals and tear the engine down first.
    private func installSignalHandlers() {
        for signalNumber in [SIGINT, SIGTERM] {
            signal(signalNumber, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: signalNumber, queue: .main)
            source.setEventHandler {
                MainActor.assumeIsolated { MixerModel.shared.shutDown() }
                exit(0)
            }
            source.resume()
            signalSources.append(source)
        }
    }
}
