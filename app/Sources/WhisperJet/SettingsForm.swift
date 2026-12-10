import SwiftUI

/// Processing options for one file or for the defaults.
struct JobSettingsForm: View {
    @Environment(AppModel.self) private var model
    @Binding var settings: JobSettings
    var showPrompt = true

    var body: some View {
        Section {
            Picker("Spoken language", selection: $settings.language) {
                Text("Detect automatically").tag("auto")
                Divider()
                ForEach(Languages.byName, id: \.self) { Text(Languages.name($0)).tag($0) }
            }
        } header: {
            Text("Language")
        } footer: {
            FormFooter(
                settings.language == "auto"
                    ? "Detected from the speech. Choosing it is safer for short recordings or ones that mix languages."
                    : "Transcribed as \(Languages.name(settings.language)), without detecting the language."
            )
        }

        Section {
            Picker("Speakers", selection: $settings.speakerMode) {
                ForEach(JobSettings.SpeakerMode.allCases) { Text($0.title).tag($0) }
            }
            switch settings.speakerMode {
            case .exact:
                Stepper(value: $settings.speakers, in: 1...99) {
                    LabeledContent("Number of speakers", value: "\(settings.speakers)")
                }
            case .range:
                Stepper(value: $settings.minSpeakers, in: 1...99) {
                    LabeledContent("At least", value: "\(settings.minSpeakers)")
                }
                Stepper(value: $settings.maxSpeakers, in: 1...99) {
                    LabeledContent("At most", value: "\(settings.maxSpeakers)")
                }
            case .auto:
                EmptyView()
            }
            if settings.speakerMode != .exact {
                Picker("Speaker separation", selection: $settings.sensitivity) {
                    Text("Fewer speakers").tag("low")
                    Text("Normal").tag("normal")
                    Text("More speakers").tag("high")
                }
                .help("If it merges two people into one, choose More speakers. If it splits one person in two, choose Fewer speakers.")
            }
        } header: {
            Text("Speakers")
        } footer: {
            FormFooter(speakerFooter)
        }

        if showPrompt {
            Section {
                TextField("Names and places", text: $settings.prompt, prompt: Text("Interview with Ana Gómez in Mérida, Yucatán."), axis: .vertical)
                    .lineLimit(2...4)
                    .labelsHidden()
            } header: {
                Text("Names and places")
            } footer: {
                FormFooter("Helps spell names, places and terms correctly. A short sentence in the recording's language works best.")
            }
        }

        Section("Engine") {
            Picker("Recognizer", selection: engineChoice) {
                Text("Whisper large-v3 (most accurate)").tag("whisper/large-v3")
                Text("Whisper large-v3 turbo (faster)").tag("whisper/large-v3-turbo")
                Text(model.nemotronAvailable ? "Nemotron 3.5 (verbatim, uses ~42 GB)" : "Nemotron 3.5 (not installed)")
                    .tag("nemotron/large-v3")
                    .selectionDisabled(!model.nemotronAvailable)
            }
        }

        Section("Files to write") {
            Toggle("Transcript (.txt)", isOn: format("txt"))
            Toggle("Subtitles (.srt)", isOn: format("srt"))
            Toggle("Web subtitles (.vtt)", isOn: format("vtt"))
            Toggle("Speaker timeline (.rttm)", isOn: format("rttm"))
            LabeledContent("Full data (.json)") {
                Text("Always").foregroundStyle(.secondary)
            }
        }

        Section("Difficult audio") {
            Toggle("Remove music and background noise first (slower)", isOn: $settings.separateVocals)
            Toggle("Also catch very quiet speech", isOn: $settings.sileroVAD)
            Toggle("Write numbers as words (thirty, not 30)", isOn: $settings.numbersAsWords)
        }
    }

    private var speakerFooter: String {
        switch settings.speakerMode {
        case .auto: "Counts the speakers by itself. Giving the exact number, when you know it, is the most accurate."
        case .exact: "The most accurate choice when you know who is in the recording."
        case .range: "Use when you know roughly how many people speak."
        }
    }

    private var engineChoice: Binding<String> {
        Binding(
            get: { settings.engine == "nemotron" ? "nemotron/large-v3" : "whisper/\(settings.model)" },
            set: { value in
                let parts = value.split(separator: "/").map(String.init)
                settings.engine = parts[0]
                settings.model = parts[1]
            }
        )
    }

    private func format(_ f: String) -> Binding<Bool> {
        Binding(
            get: { settings.formats.contains(f) },
            set: { on in
                if on {
                    if !settings.formats.contains(f) { settings.formats.append(f) }
                } else {
                    settings.formats.removeAll { $0 == f }
                }
            }
        )
    }
}

struct SettingsView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        TabView {
            DefaultsTab()
                .tabItem { Label("Defaults", systemImage: "slider.horizontal.3") }
            EngineTab()
                .tabItem { Label("Engine", systemImage: "cpu") }
        }
        .frame(width: 560)
        .frame(minHeight: 520)
    }
}

private struct DefaultsTab: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        Form {
            Section {
                Text("New files use these settings. Any file can have its own settings in its detail view.")
                    .foregroundStyle(.secondary)
            }
            JobSettingsForm(settings: $model.defaults)
            Section("When done") {
                Toggle("Notify me when the queue finishes", isOn: $model.notifyWhenDone)
            }
        }
        .formStyle(.grouped)
    }
}

private struct EngineTab: View {
    @Environment(AppModel.self) private var model
    @State private var rootPath = Engine.root?.path ?? ""

    var body: some View {
        Form {
            Section {
                LabeledContent("Folder") {
                    HStack {
                        Text(rootPath.isEmpty ? "Not found" : (rootPath as NSString).abbreviatingWithTildeInPath)
                            .lineLimit(1)
                            .truncationMode(.head)
                            .foregroundStyle(rootPath.isEmpty ? .red : .primary)
                        Button("Choose…", action: choose)
                    }
                }
            } header: {
                Text("WhisperJet engine")
            } footer: {
                FormFooter("The WhisperJet folder with its .venv (set up as in the README).")
            }
            SetupChecks()
        }
        .formStyle(.grouped)
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.message = "Choose the WhisperJet folder (the one that contains .venv)"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        guard Engine.isValidRoot(url) else {
            let alert = NSAlert()
            alert.messageText = "No WhisperJet engine in that folder"
            alert.informativeText = "Expected \(Engine.executable(in: url).path). Set it up as described in the README."
            alert.runModal()
            return
        }
        UserDefaults.standard.set(url.path, forKey: Engine.rootDefaultsKey)
        rootPath = url.path
        Task { await model.checkSetup() }
    }
}

/// Leading-aligned caption under a grouped form section.
struct FormFooter: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
    }
}
