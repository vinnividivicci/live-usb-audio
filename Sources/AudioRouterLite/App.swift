// Based on Audio Router Lite, Copyright (c) 2026 Rexcain, GPL-3.0-or-later.
// Modified for Live USB Audio, 2026-12-30 and 2026-12-31.
import AppKit
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        MainActor.assumeIsolated { SnapshotRunner.run(model: AppModel.shared) }
        // Needed when launched as a bare executable (e.g. `swift run`); harmless inside the .app bundle.
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated { AppModel.shared.shutdown() }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}

/// Credits and the legal notices the GPL asks interactive programs to show.
@MainActor
enum About {
    static func credits() -> NSAttributedString {
        let text = """
        Based on **[Audio Router Lite](https://github.com/Rexcain/audio-router-lite)** by Rexcain.

        Free software under the GNU General Public License, version 3 or later. You may share and change it under those terms. It comes with ABSOLUTELY NO WARRANTY.

        The full license and acknowledgements are in the Help menu. [Source code](https://github.com/vinnividivicci/live-usb-audio)
        """
        let s = NSMutableAttributedString(attributedString: (try? NSAttributedString(markdown: text, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? NSAttributedString(string: text))
        let all = NSRange(location: 0, length: s.length), style = NSMutableParagraphStyle()
        style.alignment = .center
        s.addAttributes([.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.labelColor, .paragraphStyle: style], range: all)
        return s
    }

    static func show() { NSApp.orderFrontStandardAboutPanel(options: [.credits: credits()]) }

    static func open(_ name: String, _ ext: String) {
        guard let url = Bundle.main.url(forResource: name, withExtension: ext) else { return }
        // Text files, whatever app is set for .md.
        NSWorkspace.shared.open([url], withApplicationAt: URL(fileURLWithPath: "/System/Applications/TextEdit.app"), configuration: NSWorkspace.OpenConfiguration())
    }
}

@main
struct AudioRouterLiteApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var model = AppModel.shared

    var body: some Scene {
        // Single main window; state restoration disabled so a crash/force-quit can never
        // leave the app relaunching with no window.
        Window("Live USB Audio", id: "main") {
            ContentView()
                .environment(model)
                .frame(minWidth: 980, minHeight: 640)
        }
        .restorationBehavior(.disabled)
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button("About Live USB Audio") { About.show() }
            }
            CommandGroup(replacing: .help) {
                Button("License") { About.open("LICENSE", "txt") }
                Button("Acknowledgements") { About.open("ACKNOWLEDGEMENTS", "md") }
            }
            CommandMenu("Audio") {
                Button(model.wantRunning ? "Stop Routing" : "Start Routing") { model.toggle() }
                    .keyboardShortcut("r", modifiers: [.command])
                Button("Add Route") { model.addRoute() }
                    .keyboardShortcut("n", modifiers: [.command, .shift])
                Divider()
                Button("Refresh Devices") { model.refreshDevices() }
            }
        }
    }
}
