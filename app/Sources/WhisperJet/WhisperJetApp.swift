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
                OpenForReviewButton()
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

        WindowGroup("Review", id: "review", for: ReviewTarget.self) { $target in
            if let target {
                ReviewWindow(target: target)
            }
        }
        .defaultSize(width: 1180, height: 780)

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

private struct OpenForReviewButton: View {
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Button("Open for Review…") {
            if let target = AppModel.shared.presentOpenForReview() { openWindow(id: "review", value: target) }
        }
        .keyboardShortcut("o", modifiers: [.command, .shift])
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func application(_ application: NSApplication, open urls: [URL]) {
        MainActor.assumeIsolated {
            // Subtitles (opened with WhisperJet from Finder) open for review with their video.
            let subs = urls.filter { Subtitles.extensions.contains($0.pathExtension.lowercased()) }
            for s in subs {
                if let t = ReviewTarget.from([s]) {
                    AppModel.shared.reviewRequests.append(t)
                } else {
                    AppModel.alertNoMediaForSubtitles()
                }
            }
            AppModel.shared.add(urls.filter { !subs.contains($0) })
        }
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

    /// Pick a video or audio file (and, optionally, its SRT or VTT) to check in the review window.
    func presentOpenForReview() -> ReviewTarget? {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseFiles = true
        panel.allowedContentTypes = [.audio, .movie, .audiovisualContent]
            + Subtitles.extensions.compactMap { UTType(filenameExtension: $0) }
        panel.message = "Choose a video or audio file to review. Its subtitles are found by name, or choose both."
        guard panel.runModal() == .OK else { return nil }
        if let target = ReviewTarget.from(panel.urls) { return target }
        Self.alertNoMediaForSubtitles()
        return nil
    }

    static func alertNoMediaForSubtitles() {
        let alert = NSAlert()
        alert.messageText = "No video or audio file found for these subtitles"
        alert.informativeText = "Use File › Open for Review… and select the video or audio file too, or put the subtitles next to it with the same name."
        alert.runModal()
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
