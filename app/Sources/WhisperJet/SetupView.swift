import SwiftUI

/// First-run (and on-demand) check that the engine and its models are ready, with fixes.
struct SetupView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: allGood ? "checkmark.seal.fill" : "wrench.and.screwdriver")
                    .font(.system(size: 30))
                    .foregroundStyle(allGood ? .green : .orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text(allGood ? "Ready to transcribe" : "Setup needed")
                        .font(.title2.weight(.semibold))
                    Text(allGood ? "Everything WhisperJet needs is in place." : "Fix the items marked below, then check again.")
                        .foregroundStyle(.secondary)
                }
            }
            .padding(20)
            Form {
                SetupChecks()
            }
            .formStyle(.grouped)
            .frame(minHeight: 300)
            HStack {
                Button("Show Log") { NSWorkspace.shared.open(AppModel.logURL) }
                Spacer()
                Button("Check Again") { Task { await model.checkSetup() } }
                    .disabled(model.checkingSetup)
                Button(allGood ? "Done" : "Continue Anyway") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(16)
        }
        .frame(width: 600)
    }

    private var allGood: Bool { model.setup?.ok == true }
}

struct SetupChecks: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Section {
            if model.checkingSetup && model.setup == nil {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Checking…").foregroundStyle(.secondary)
                }
            } else if let err = model.setupError {
                CheckRow(ok: false, required: true, title: "WhisperJet engine", detail: err,
                         fix: "Choose the WhisperJet folder in Settings › Engine. Set it up first as in the README.")
            } else if let s = model.setup {
                ForEach(s.checks) { c in
                    CheckRow(ok: c.ok, required: c.required, title: c.title, detail: c.detail, fix: c.fix)
                }
            }
        } header: {
            HStack {
                Text("Setup")
                Spacer()
                if model.checkingSetup { ProgressView().controlSize(.mini) }
                Button("Check Again") { Task { await model.checkSetup() } }
                    .controlSize(.small)
                    .disabled(model.checkingSetup)
            }
        }
    }
}

private struct CheckRow: View {
    let ok: Bool
    let required: Bool
    let title: String
    let detail: String
    let fix: String

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: ok ? "checkmark.circle.fill" : (required ? "xmark.octagon.fill" : "minus.circle"))
                .foregroundStyle(ok ? .green : (required ? .red : .secondary))
                .font(.title3)
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.body.weight(.medium))
                if !detail.isEmpty {
                    Text(detail).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                }
                if !ok && !fix.isEmpty {
                    Text(.init(linkify(fix)))
                        .font(.callout)
                        .textSelection(.enabled)
                        .padding(.top, 2)
                }
            }
        }
        .padding(.vertical, 2)
    }

    /// Make https:// addresses clickable in the fix text.
    private func linkify(_ s: String) -> String {
        s.split(separator: " ", omittingEmptySubsequences: false).map { word in
            let w = String(word)
            let trimmed = w.trimmingCharacters(in: CharacterSet(charactersIn: ",.)"))
            return trimmed.hasPrefix("https://") ? w.replacingOccurrences(of: trimmed, with: "[\(trimmed)](\(trimmed))") : w
        }.joined(separator: " ")
    }
}

struct LogView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        ForEach(Array(model.log.enumerated()), id: \.offset) { i, line in
                            Text(line)
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(color(line))
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .id(i)
                        }
                    }
                    .textSelection(.enabled)
                    .padding(8)
                }
                .onChange(of: model.log.count) { _, n in
                    proxy.scrollTo(n - 1, anchor: .bottom)
                }
            }
            Divider()
            HStack {
                Text("\(model.log.count) lines").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Copy All") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(model.log.joined(separator: "\n"), forType: .string)
                }
                Button("Open Log File") { NSWorkspace.shared.open(AppModel.logURL) }
            }
            .padding(8)
        }
    }

    private func color(_ line: String) -> Color {
        let l = line.lowercased()
        if l.contains("error") || l.contains("traceback") || l.contains("failed") { return .red }
        if l.contains("warning") { return .orange }
        if line.hasPrefix("──") { return .accentColor }
        return .primary
    }
}
