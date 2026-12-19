import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @ObservedObject var model: AppModel
    @State private var dropTargeted = false
    @State private var logTab = 1

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            HSplitView {
                sidebar
                    .frame(minWidth: 280, idealWidth: 320, maxWidth: 420)
                detail
                    .frame(minWidth: 460)
            }
        }
        .frame(minWidth: 860, minHeight: 560)
        .background(Color(nsColor: .windowBackgroundColor))
        .onDrop(of: [.fileURL], isTargeted: $dropTargeted) { providers in
            model.acceptDrop(providers)
        }
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color.accentColor, lineWidth: dropTargeted ? 3 : 0)
                .padding(6)
                .allowsHitTesting(false)
        )
        .alert("Sidecar", isPresented: alertPresented) {
            Button("OK") { model.alert = nil }
        } message: {
            Text(model.alert ?? "")
        }
    }

    private var alertPresented: Binding<Bool> {
        Binding(
            get: { model.alert != nil },
            set: { if !$0 { model.alert = nil } }
        )
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text("Sidecar")
                    .font(.title2.bold())
                Text(model.phase)
                    .foregroundColor(.secondary)
                Spacer()
                if model.total > 0 {
                    Text("\(model.completed) / \(model.total)")
                        .font(.body.monospacedDigit())
                        .foregroundColor(.secondary)
                }
            }
            Text("Index the output folder in FoxTrot to search text from your images in Simplified Chinese and English.")
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Button(action: { model.start(force: false) }) {
                    Label("Update Index", systemImage: "play.fill")
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut("r", modifiers: .command)
                .disabled(model.cannotStartReason != nil)

                Button(action: { model.start(force: true) }) {
                    Label("Reindex", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.bordered)
                .keyboardShortcut("r", modifiers: [.command, .shift])
                .disabled(model.cannotStartReason != nil)
                .help("Read every file again, even if it has not changed")

                Button(action: model.stop) {
                    Label("Stop", systemImage: "stop.fill")
                }
                .buttonStyle(.bordered)
                .keyboardShortcut(".", modifiers: .command)
                .disabled(!model.isRunning && !model.watch)

                Spacer()

                Button(action: model.revealOutput) {
                    Label("Show Output", systemImage: "folder")
                }
                .buttonStyle(.bordered)
                .disabled(model.output == nil)
                .help("Open the folder FoxTrot should index")
            }
            if model.isRunning && model.total == 0 {
                ProgressView()
                    .controlSize(.small)
            } else if model.total > 0 {
                ProgressView(value: Double(min(model.completed, model.total)), total: Double(model.total))
            }
            if !model.currentFile.isEmpty {
                Text(model.currentFile)
                    .font(.callout)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var sidebar: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Indexed folders")
                            .font(.headline)
                        Spacer()
                        Button(action: pickSources) {
                            Image(systemName: "plus")
                        }
                        .help("Add a folder")
                        Button(action: model.removeSelected) {
                            Image(systemName: "minus")
                        }
                        .disabled(model.selectedSourcePath == nil)
                        .help("Remove the selected folder")
                    }
                    if model.sources.isEmpty {
                        Text("Drop folders here. Sidecar only reads them.")
                            .font(.callout)
                            .foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    ForEach(model.sources, id: \.path) { url in
                        sourceRow(url)
                    }
                }

                VStack(alignment: .leading, spacing: 8) {
                    Text("Output")
                        .font(.headline)
                    Text(model.output?.path ?? "Not chosen")
                        .font(.callout)
                        .foregroundColor(model.output == nil ? .secondary : .primary)
                        .lineLimit(3)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                    HStack {
                        Button(model.output == nil ? "Choose Folder" : "Change Folder", action: pickOutput)
                        Button("Show in Finder", action: model.revealOutput)
                            .disabled(model.output == nil)
                    }
                    Text("Point FoxTrot Professional Search at this folder. It must not contain, or sit inside, a source.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                VStack(alignment: .leading, spacing: 8) {
                    Text("Image file size limit")
                        .font(.headline)
                    Stepper("\(model.sizeLimitMiB) MiB", value: Binding(
                        get: { model.sizeLimitMiB },
                        set: { model.setSizeLimit($0) }
                    ), in: 1...1024)
                    Button("Show oversized file list") { model.reveal(model.reportURL.path) }
                        .disabled(!FileManager.default.fileExists(atPath: model.reportURL.path))
                }

                VStack(alignment: .leading, spacing: 8) {
                    Text("Watch")
                        .font(.headline)
                    Toggle("Update automatically", isOn: Binding(
                        get: { model.watch },
                        set: { model.setWatch($0) }
                    ))
                    Picker("Interval", selection: Binding(get: { model.intervalSeconds }, set: model.setInterval)) {
                        Text("5 seconds").tag(5)
                        Text("1 minute").tag(60)
                        Text("5 minutes").tag(300)
                        Text("15 minutes").tag(900)
                        Text("1 hour").tag(3600)
                    }
                    Text("Checks while Sidecar is running.")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .onDeleteCommand(perform: model.removeSelected)
    }

    private func sourceRow(_ url: URL) -> some View {
        let selected = model.selectedSourcePath == url.path
        return HStack(spacing: 8) {
            Image(systemName: "folder")
                .foregroundColor(.secondary)
            Text(url.lastPathComponent)
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(selected ? Color.accentColor.opacity(0.18) : Color.clear)
        .cornerRadius(6)
        .contentShape(Rectangle())
        .onTapGesture { model.selectedSourcePath = url.path }
        .help(url.path)
        .contextMenu {
            Button("Show in Finder") {
                NSWorkspace.shared.activateFileViewerSelecting([url])
            }
            Button("Remove") { model.removeSource(url) }
        }
    }

    private var detail: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 20) {
                stat("Written", model.writtenCount)
                stat("Skipped", model.skippedCount)
                stat("No text", model.emptyCount)
                stat("Oversized", model.oversizedCount)
                stat("Failed", model.failedCount)
            }
            if let hint = model.cannotStartReason, !model.isRunning {
                Text(hint)
                    .foregroundColor(hint.contains("rejected") ? .red : .secondary)
            }
            Picker("Results", selection: $logTab) {
                Text("Written").tag(1)
                Text("Failed").tag(2)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(maxWidth: 280)

            Group {
                if logTab == 2 {
                    logList(model.failures, empty: "No failures.")
                } else {
                    logList(model.written, empty: "Nothing written yet.")
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }

    private func stat(_ title: String, _ value: Int) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("\(value)")
                .font(.title3.monospacedDigit().weight(.semibold))
            Text(title)
                .font(.caption)
                .foregroundColor(.secondary)
        }
        .frame(minWidth: 72, alignment: .leading)
    }

    private func logList(_ items: [LogItem], empty: String) -> some View {
        Group {
            if items.isEmpty {
                Text(empty)
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                List(items) { item in
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.title)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                        Text(item.subtitle)
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .textSelection(.enabled)
                    }
                    .contextMenu {
                        Button("Show in Finder") { model.reveal(item.title) }
                    }
                }
                .listStyle(.inset)
            }
        }
    }

    private func pickSources() {
        let panel = NSOpenPanel()
        panel.prompt = "Add"
        panel.message = "Choose folders to scan. Files in them are not modified."
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.canCreateDirectories = false
        panel.begin { response in
            if response == .OK {
                model.addSources(panel.urls)
            }
        }
    }

    private func pickOutput() {
        let panel = NSOpenPanel()
        panel.prompt = "Choose"
        panel.message = "Choose where text files go. This folder cannot overlap a source."
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.begin { response in
            if response == .OK, let url = panel.url {
                model.setOutput(url)
            }
        }
    }
}
