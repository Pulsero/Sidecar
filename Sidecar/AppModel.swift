import AppKit
import Combine
import Foundation

struct LogItem: Identifiable {
    let id = UUID()
    var title: String
    var subtitle: String
}

@MainActor
final class AppModel: ObservableObject {
    @Published var sources: [URL] = []
    @Published var output: URL? = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Sidecar", isDirectory: true)
    @Published private(set) var sizeLimitMiB = 20
    @Published private(set) var intervalSeconds = 300
    @Published var oversizedCount = 0
    @Published var watch = false

    @Published var phase = "Ready"
    @Published var currentFile = ""
    @Published var isRunning = false
    @Published var completed = 0
    @Published var total = 0
    @Published var writtenCount = 0
    @Published var skippedCount = 0
    @Published var emptyCount = 0
    @Published var failedCount = 0
    @Published var written: [LogItem] = []
    @Published var failures: [LogItem] = []
    @Published var alert: String?
    @Published var selectedSourcePath: String?

    var reportURL: URL { supportDirectory.appendingPathComponent("Oversized Images.txt") }
    private var watchIntervalNanoseconds: UInt64 { UInt64(intervalSeconds) * 1_000_000_000 }

    private let supportDirectory: URL
    private let generationBox = GenerationBox()
    private var pending: Job?
    private var ignoreEvents = false
    private var currentForce = false
    private var reconcileRemoval = false

    private struct Job {
        var force: Bool
        var generation: Int
        var resetLogs: Bool
    }

    init(supportDirectory: URL? = nil) {
        if let supportDirectory {
            self.supportDirectory = supportDirectory
        } else if let directory = try? Self.defaultSupportDirectory() {
            self.supportDirectory = directory
        } else {
            self.supportDirectory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
                .appendingPathComponent("Sidecar", isDirectory: true)
        }
        try? FileManager.default.createDirectory(at: self.supportDirectory, withIntermediateDirectories: true)
        loadSettings()
        Task { @MainActor [weak self] in
            await self?.loop()
        }
    }

    var cannotStartReason: String? {
        if sources.isEmpty && !reconcileRemoval { return "Add a source folder first." }
        if output == nil { return "Choose an output folder first." }
        if let output, DirectoryPolicy.overlaps(output, supportDirectory) { return "Choose an output separate from Sidecar’s settings folder." }
        if sources.contains(where: { DirectoryPolicy.overlaps($0, supportDirectory) }) { return "Source overlaps Sidecar’s settings folder." }
        if let output, let problem = DirectoryPolicy.validate(sources: sources, output: output) {
            return problem
        }
        return nil
    }

    func addSources(_ urls: [URL]) {
        var problems: [String] = []
        var changed = false
        for url in urls {
            let directory = url.standardizedFileURL
            var isDirectory: ObjCBool = false
            guard FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory), isDirectory.boolValue else {
                problems.append("“\(url.lastPathComponent)” is not a folder.")
                continue
            }
            if sources.contains(where: { DirectoryPolicy.same($0, directory) }) {
                continue
            }
            if let output, DirectoryPolicy.overlaps(directory, output) {
                problems.append("“\(directory.lastPathComponent)” overlaps the output folder, so it was rejected.")
                continue
            }
            if DirectoryPolicy.overlaps(directory, supportDirectory) || sources.contains(where: { DirectoryPolicy.overlaps($0, directory) }) {
                problems.append("Source overlaps an existing source or Sidecar’s settings folder.")
                continue
            }
            let name = directory.lastPathComponent
            if sources.contains(where: { DirectoryPolicy.sameFolderName($0, name) }) {
                problems.append("A source named “\(name)” is already listed, so it was rejected.")
                continue
            }
            sources.append(directory)
            changed = true
        }
        if changed { saveSettings() }
        if !problems.isEmpty {
            alert = problems.joined(separator: "\n")
        }
    }

    func setOutput(_ url: URL) {
        let directory = url.standardizedFileURL
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            alert = "The output location is not a folder."
            return
        }
        if let problem = DirectoryPolicy.validate(sources: sources, output: directory) {
            alert = problem
            return
        }
        guard !DirectoryPolicy.overlaps(directory, supportDirectory) else {
            alert = "Choose an output separate from Sidecar’s settings folder."
            return
        }
        output = directory
        saveSettings()
    }

    func removeSelected() {
        guard let selectedSourcePath else { return }
        removeSource(URL(fileURLWithPath: selectedSourcePath))
    }

    func removeSource(_ url: URL) {
        guard sources.contains(where: { DirectoryPolicy.same($0, url) }) else { return }
        sources.removeAll { DirectoryPolicy.same($0, url) }
        if let selectedSourcePath, DirectoryPolicy.same(URL(fileURLWithPath: selectedSourcePath), url) {
            self.selectedSourcePath = nil
        }
        if sources.isEmpty { watch = false }
        saveSettings()
        reconcileRemoval = true
        start(force: false)
    }

    func setSizeLimit(_ value: Int) {
        sizeLimitMiB = min(1024, max(1, value))
        saveSettings()
    }

    func setInterval(_ value: Int) {
        intervalSeconds = value
        saveSettings()
    }

    func setWatch(_ on: Bool) {
        if on, let reason = cannotStartReason {
            alert = reason
            watch = false
            saveSettings()
            return
        }
        watch = on
        if on {
            phase = "Watching"
        } else if !isRunning {
            phase = "Ready"
        }
        saveSettings()
    }

    func start(force: Bool) {
        if let reason = cannotStartReason {
            alert = reason
            return
        }
        ignoreEvents = true
        let generation = generationBox.bump()
        pending = Job(force: force, generation: generation, resetLogs: true)
        phase = force ? "Reindexing" : "Indexing"
        currentFile = "Scanning…"
        isRunning = true
    }

    func stop() {
        ignoreEvents = true
        _ = generationBox.bump()
        pending = nil
        reconcileRemoval = false
        let active = isRunning || watch
        watch = false
        saveSettings()
        if active {
            isRunning = false
            phase = "Stopped"
            currentFile = ""
        }
    }

    func revealOutput() {
        guard let output else { return }
        guard FileManager.default.fileExists(atPath: output.path) else {
            alert = "The output folder does not exist."
            return
        }
        NSWorkspace.shared.activateFileViewerSelecting([output])
    }

    func reveal(_ path: String) {
        let url = URL(fileURLWithPath: path)
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    func acceptDrop(_ providers: [NSItemProvider]) -> Bool {
        let targets = providers.filter { $0.canLoadObject(ofClass: URL.self) }
        guard !targets.isEmpty else { return false }
        let bag = URLBag()
        let group = DispatchGroup()
        for provider in targets {
            group.enter()
            _ = provider.loadObject(ofClass: URL.self) { object, _ in
                if let url = object {
                    bag.add(url)
                }
                group.leave()
            }
        }
        group.notify(queue: .main) { [weak self] in
            self?.addSources(bag.all())
        }
        return true
    }

    private func loop() async {
        while !Task.isCancelled {
            if let job = pending {
                pending = nil
                await run(job)
                continue
            }
            if watch {
                let interval = intervalSeconds
                if let reason = cannotStartReason {
                    phase = reason
                    await sleepChunks(watchIntervalNanoseconds) { self.watch && self.intervalSeconds == interval }
                    continue
                }
                let generation = generationBox.current
                await run(Job(force: false, generation: generation, resetLogs: false))
                if pending != nil { continue }
                await sleepChunks(watchIntervalNanoseconds) { self.watch && self.intervalSeconds == interval }
                continue
            }
            await sleepChunks(300_000_000) { !self.watch && self.pending == nil }
        }
    }

    private func sleepChunks(_ nanoseconds: UInt64, while condition: () -> Bool) async {
        var left = nanoseconds
        let slice: UInt64 = 200_000_000
        while left > 0 && pending == nil && condition() {
            let step = min(slice, left)
            try? await Task.sleep(nanoseconds: step)
            left -= step
        }
    }

    private func run(_ job: Job) async {
        guard generationBox.current == job.generation else { return }
        guard let output else { return }
        if let reason = cannotStartReason {
            phase = reason
            isRunning = false
            return
        }
        ignoreEvents = false
        currentForce = job.force
        if job.resetLogs {
            written = []
            failures = []
        }
        writtenCount = 0
        skippedCount = 0
        emptyCount = 0
        failedCount = 0
        completed = 0
        total = 0
        isRunning = true
        phase = job.force ? "Reindexing" : (watch ? "Watching" : "Indexing")
        currentFile = "Scanning…"

        let input = IndexInput(
            sources: sources,
            output: output,
            languages: LanguageChoice.defaults,
            accurate: true,
            force: job.force,
            stateURL: supportDirectory.appendingPathComponent("state.json"),
            maxBytes: Int64(sizeLimitMiB) * 1024 * 1024
        )
        reconcileRemoval = false
        let sink = MainSink(self)
        let box = generationBox
        let generation = job.generation
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.global(qos: .userInitiated).async {
                _ = Indexer.run(input: input, shouldStop: { box.current != generation }, emit: { sink.emit($0) })
                DispatchQueue.main.async {
                    continuation.resume()
                }
            }
        }
    }

    fileprivate func apply(_ event: IndexEvent) {
        if ignoreEvents { return }
        switch event {
        case .scanned(let todo, let skipped):
            total = todo
            completed = 0
            skippedCount = skipped
            if todo == 0 { currentFile = "" }
        case .progress(let done, let total, let name):
            completed = done
            self.total = total
            currentFile = name
        case .wrote(let source, let output):
            writtenCount += 1
            written.insert(LogItem(title: output, subtitle: "Source: \(source)"), at: 0)
            if written.count > 500 { written.removeLast() }
        case .empty:
            emptyCount += 1
        case .failed(let source, let message):
            failedCount += 1
            failures.insert(LogItem(title: source, subtitle: message), at: 0)
            if failures.count > 500 { failures.removeLast() }
        case .refused(let message):
            phase = message
            alert = message
            isRunning = false
            currentFile = ""
        case .finished(let stats):
            skippedCount = stats.skipped
            writtenCount = stats.written
            emptyCount = stats.empty
            oversizedCount = stats.oversized
            failedCount = stats.failed
            isRunning = false
            currentFile = ""
            if stats.halted {
                phase = "Stopped"
            } else if watch && !currentForce && stats.written == 0 && stats.empty == 0 && stats.failed == 0 {
                phase = "Watching · no changes"
            } else if watch && !currentForce {
                phase = "Watching"
            } else {
                phase = "Finished"
            }
        case .halted:
            isRunning = false
            currentFile = ""
            phase = "Stopped"
        }
    }

    private var settingsURL: URL {
        supportDirectory.appendingPathComponent("settings.json")
    }

    private func loadSettings() {
        guard let data = try? Data(contentsOf: settingsURL),
              let stored = try? JSONDecoder().decode(StoredSettings.self, from: data) else {
            return
        }
        sources = stored.sources.map { URL(fileURLWithPath: $0).standardizedFileURL }
        if let output = stored.output {
            self.output = URL(fileURLWithPath: output).standardizedFileURL
        }
        sizeLimitMiB = max(1, min(1024, stored.sizeLimitMiB ?? 20))
        if let interval = stored.intervalSeconds, [5, 60, 300, 900, 3600].contains(interval) { intervalSeconds = interval }
        watch = stored.watch
    }

    private func saveSettings() {
        let stored = StoredSettings(
            sources: sources.map(\.path),
            output: output?.path,
            sizeLimitMiB: sizeLimitMiB,
            intervalSeconds: intervalSeconds,
            watch: watch
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let data = try? encoder.encode(stored) else { return }
        try? FileManager.default.createDirectory(at: supportDirectory, withIntermediateDirectories: true)
        try? data.write(to: settingsURL, options: .atomic)
    }

    private static func defaultSupportDirectory() throws -> URL {
        let base = try FileManager.default.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        let directory = base.appendingPathComponent("Sidecar", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }
}

private struct StoredSettings: Codable {
    var sources: [String]
    var output: String?
    var sizeLimitMiB: Int?
    var intervalSeconds: Int?
    var watch: Bool
}

private final class GenerationBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    @discardableResult
    func bump() -> Int {
        lock.lock()
        value += 1
        let current = value
        lock.unlock()
        return current
    }

    var current: Int {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

private final class MainSink: @unchecked Sendable {
    private weak var model: AppModel?

    init(_ model: AppModel) {
        self.model = model
    }

    func emit(_ event: IndexEvent) {
        DispatchQueue.main.async {
            self.model?.apply(event)
        }
    }
}

private final class URLBag: @unchecked Sendable {
    private let lock = NSLock()
    private var urls: [URL] = []

    func add(_ url: URL) {
        lock.lock()
        urls.append(url)
        lock.unlock()
    }

    func all() -> [URL] {
        lock.lock()
        defer { lock.unlock() }
        return urls
    }
}
