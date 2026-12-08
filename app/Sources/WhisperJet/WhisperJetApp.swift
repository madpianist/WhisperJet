import AppKit
import SwiftUI
import UniformTypeIdentifiers

@main
struct WhisperJetApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var model = AppModel.shared

    var body: some Scene {
        Window("WhisperJet", id: "main") {
            ContentView()
                .environment(model)
                .frame(minWidth: 860, minHeight: 540)
        }
        .defaultSize(width: 1100, height: 720)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Add Files…") { model.presentAddFiles() }
                    .keyboardShortcut("o")
            }
            CommandMenu("Queue") {
                Button(model.queueRunning ? "Stop" : "Start") {
                    model.queueRunning ? model.stopQueue() : model.startQueue()
                }
                .keyboardShortcut("r")
                .disabled(!model.queueRunning && model.pendingCount == 0)
                Divider()
                Button("Remove Finished Files") { model.removeFinished() }
                Button("Check Setup…") { Task { await model.checkSetup(); model.showSetup = true } }
            }
            CommandGroup(after: .windowArrangement) {
                OpenLogButton()
            }
        }

        Window("Log", id: "log") {
            LogView().environment(model)
        }
        .defaultSize(width: 820, height: 480)

        Settings {
            SettingsView().environment(model)
        }
    }
}

private struct OpenLogButton: View {
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Button("Log") { openWindow(id: "log") }
            .keyboardShortcut("l", modifiers: [.command, .option])
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func application(_ application: NSApplication, open urls: [URL]) {
        MainActor.assumeIsolated { AppModel.shared.add(urls) }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        MainActor.assumeIsolated {
            let model = AppModel.shared
            if model.queueRunning {
                let alert = NSAlert()
                alert.messageText = "Stop transcribing and quit?"
                alert.informativeText = "The file in progress will be cancelled. Files not yet started stay in the queue for next time."
                alert.addButton(withTitle: "Quit")
                alert.addButton(withTitle: "Cancel")
                if alert.runModal() != .alertFirstButtonReturn { return .terminateCancel }
            }
            model.shutdown()
            return .terminateNow
        }
    }
}

extension AppModel {
    func presentAddFiles() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowedContentTypes = [.audio, .movie, .audiovisualContent, .folder]
        panel.message = "Choose audio or video files, or folders that contain them"
        if panel.runModal() == .OK { add(panel.urls) }
    }

    func presentChooseOutputFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "Use Folder"
        panel.message = "Each audio file gets its own subfolder here"
        panel.directoryURL = outputFolder
        if panel.runModal() == .OK, let url = panel.url { outputFolder = url }
    }
}
