import AppKit
import Darwin
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var viewModel: AdminViewModel?
    private var sigTermSource: DispatchSourceSignal?
    private var sigIntSource: DispatchSourceSignal?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
        installSignalHandlers()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationWillTerminate(_ notification: Notification) {
        viewModel?.shutdownAll()
    }

    private func installSignalHandlers() {
        signal(SIGTERM, SIG_IGN)
        signal(SIGINT, SIG_IGN)

        let termSource = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        termSource.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                self?.viewModel?.shutdownAll()
                NSApp.terminate(nil)
                exit(0)
            }
        }
        termSource.resume()
        sigTermSource = termSource

        let intSource = DispatchSource.makeSignalSource(signal: SIGINT, queue: .main)
        intSource.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                self?.viewModel?.shutdownAll()
                NSApp.terminate(nil)
                exit(0)
            }
        }
        intSource.resume()
        sigIntSource = intSource
    }
}

@main
struct CFVPSAdminApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var viewModel = AdminViewModel()

    var body: some Scene {
        WindowGroup("CF VPS 综合管理面板") {
            ContentView(vm: viewModel)
                .frame(minWidth: 960, idealWidth: 1140, minHeight: 620, idealHeight: 720)
                .onAppear {
                    appDelegate.viewModel = viewModel
                }
        }
        .defaultSize(width: 1140, height: 720)
        .commands {
            CommandGroup(replacing: .newItem) {}
        }
    }
}
