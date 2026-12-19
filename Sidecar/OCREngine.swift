import AppKit
import CoreGraphics
import CoreText
import Foundation
import ImageIO
import CryptoKit
import Vision

enum LanguageChoice {
    static let catalog: [(id: String, label: String)] = [
        ("zh-Hans", "Simplified Chinese"),
        ("en-US", "English"),
    ]
    static let defaults = ["zh-Hans", "en-US"]

    static func ordered(_ selected: Set<String>) -> [String] {
        catalog.map(\.id).filter { selected.contains($0) }
    }

    static func label(for id: String) -> String {
        catalog.first { $0.id == id }?.label ?? id
    }
}

enum DirectoryPolicy {
    static func canonicalPath(_ url: URL) -> String {
        url.resolvingSymlinksInPath().standardizedFileURL.path.lowercased(with: Locale(identifier: "en_US_POSIX"))
    }

    static func same(_ a: URL, _ b: URL) -> Bool {
        canonicalPath(a) == canonicalPath(b)
    }

    static func sameFolderName(_ url: URL, _ name: String) -> Bool {
        url.lastPathComponent.compare(name, options: [.caseInsensitive, .diacriticInsensitive]) == .orderedSame
    }

    static func overlaps(_ a: URL, _ b: URL) -> Bool {
        let left = canonicalPath(a)
        let right = canonicalPath(b)
        if left == right { return true }
        return left == "/" || right == "/" || right.hasPrefix(left + "/") || left.hasPrefix(right + "/")
    }

    static func isStrictlyInside(_ child: URL, of parent: URL) -> Bool {
        canonicalPath(child).hasPrefix(canonicalPath(parent) + "/")
    }

    static func validate(sources: [URL], output: URL) -> String? {
        var seen: [String: String] = [:]
        for source in sources {
            let key = source.lastPathComponent.lowercased(with: Locale(identifier: "en_US_POSIX"))
            if let existing = seen[key] {
                return "Two sources are both named “\(existing)”. Rename one so their text does not mix."
            }
            seen[key] = source.lastPathComponent
        }
        for source in sources where overlaps(source, output) {
            return "Source “\(source.lastPathComponent)” overlaps the output folder, so it was rejected."
        }
        return nil
    }

    static func relativePath(of file: URL, under root: URL) -> String {
        let rootPath = root.standardizedFileURL.path
        let filePath = file.standardizedFileURL.path
        let prefix = rootPath.hasSuffix("/") ? rootPath : rootPath + "/"
        if filePath.hasPrefix(prefix) {
            return String(filePath.dropFirst(prefix.count))
        }
        return file.lastPathComponent
    }

    static func outputFileURL(outputRoot: URL, sourceRoot: URL, file: URL) -> URL {
        var url = outputRoot.appendingPathComponent(sourceRoot.standardizedFileURL.lastPathComponent, isDirectory: true)
        let parts = relativePath(of: file, under: sourceRoot).split(separator: "/", omittingEmptySubsequences: true)
        if parts.isEmpty {
            return url.appendingPathComponent(file.lastPathComponent).appendingPathExtension("txt")
        }
        for (index, part) in parts.enumerated() {
            if index == parts.count - 1 {
                url = url.appendingPathComponent(String(part)).appendingPathExtension("txt")
            } else {
                url = url.appendingPathComponent(String(part), isDirectory: true)
            }
        }
        return url
    }

    static func displayName(sourceRoot: URL, file: URL) -> String {
        sourceRoot.lastPathComponent + "/" + relativePath(of: file, under: sourceRoot)
    }

    static func milliseconds(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1000).rounded())
    }
}

enum FileOutcome: String, Codable {
    case pending, text, empty, oversized

    var ownsTextPath: Bool { self == .text || self == .pending }
}

struct FileRecord: Codable, Equatable {
    var source: String
    var mtimeMS: Int64
    var size: Int64
    var outcome: FileOutcome
}

struct SourceFile {
    var sourceRoot: URL
    var file: URL
    var mtimeMS: Int64
    var size: Int64
}

struct IndexInput: Sendable {
    var sources: [URL]
    var output: URL
    var languages: [String]
    var accurate: Bool
    var force: Bool
    var stateURL: URL
    var maxBytes: Int64 = 20 * 1024 * 1024

    var reportURL: URL { stateURL.deletingLastPathComponent().appendingPathComponent("Oversized Images.txt") }
}

struct IndexStats: Sendable, Equatable {
    var written = 0
    var skipped = 0
    var empty = 0
    var failed = 0
    var oversized = 0
    var halted = false
    var refused: String?
}

enum IndexEvent: Sendable {
    case scanned(todo: Int, skipped: Int)
    case progress(done: Int, total: Int, name: String)
    case wrote(source: String, output: String)
    case empty(source: String)
    case failed(source: String, message: String)
    case refused(String)
    case finished(IndexStats)
    case halted
}

enum OCRError: LocalizedError {
    case unreadable
    case outputConflict
    case unsafeOutput

    var errorDescription: String? {
        switch self {
        case .unreadable: return "Can't read this file"
        case .outputConflict: return "The output path is occupied by another file."
        case .unsafeOutput: return "Refusing to write inside a source folder"
        }
    }
}

struct ResolvedLanguages {
    var codes: [String]
    var skipped: [String]
}

enum OCREngine {
    static let supportedExtensions: Set<String> = [
        "jpg", "jpeg", "png", "gif", "tif", "tiff", "bmp", "heic", "heif", "webp",
    ]

    static func isSupportedFile(_ url: URL) -> Bool {
        supportedExtensions.contains(url.pathExtension.lowercased())
    }

    static func resolveLanguages(_ selected: [String], accurate: Bool) -> ResolvedLanguages {
        let ordered = LanguageChoice.ordered(Set(selected))
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = accurate ? .accurate : .fast
        request.revision = VNRecognizeTextRequestRevision3
        let supported = (try? request.supportedRecognitionLanguages()) ?? ordered
        let supportedSet = Set(supported)
        let codes = ordered.filter { supportedSet.contains($0) }
        let skipped = ordered.filter { !supportedSet.contains($0) }.map { LanguageChoice.label(for: $0) }
        return ResolvedLanguages(codes: codes, skipped: skipped)
    }

    /// ImageIO bakes the EXIF orientation into the pixels, then Vision sees an upright image.
    static func uprightCGImage(at url: URL, maxPixel: Int = 4000) throws -> CGImage {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else {
            throw OCRError.unreadable
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: max(maxPixel, 1),
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            throw OCRError.unreadable
        }
        return image
    }

    static func recognize(url: URL, languages: [String], accurate: Bool, shouldStop: () -> Bool) throws -> String {
        if shouldStop() { throw CancellationError() }
        let image = try uprightCGImage(at: url)
        return try recognizeImage(image, languages: languages, accurate: accurate)
    }

    static func collect(sources: [URL], output: URL) -> (files: [SourceFile], problems: [(URL, String)]) {
        let bag = ProblemBag()
        var files: [SourceFile] = []
        let fileManager = FileManager.default
        let keys: [URLResourceKey] = [
            .isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey,
            .contentModificationDateKey, .fileSizeKey, .isHiddenKey,
        ]
        for source in sources {
            var isDirectory: ObjCBool = false
            if !fileManager.fileExists(atPath: source.path, isDirectory: &isDirectory) || !isDirectory.boolValue {
                bag.add(source, "Source folder not found")
                continue
            }
            guard let enumerator = fileManager.enumerator(
                at: source,
                includingPropertiesForKeys: keys,
                options: [.skipsHiddenFiles, .skipsPackageDescendants],
                errorHandler: { url, error in
                    bag.add(url, error.localizedDescription)
                    return true
                }
            ) else {
                bag.add(source, "Can't scan this folder")
                continue
            }
            while let url = enumerator.nextObject() as? URL {
                if DirectoryPolicy.same(url, output) || DirectoryPolicy.isStrictlyInside(url, of: output) {
                    enumerator.skipDescendants()
                    continue
                }
                guard let values = try? url.resourceValues(forKeys: Set(keys)) else {
                    bag.add(url, "Unable to inspect file")
                    continue
                }
                if values.isSymbolicLink == true {
                    if values.isDirectory == true { enumerator.skipDescendants() }
                    continue
                }
                if values.isDirectory == true || values.isRegularFile != true || values.isHidden == true {
                    continue
                }
                guard isSupportedFile(url) else { continue }
                guard fileManager.isReadableFile(atPath: url.path) else {
                    bag.add(url, "No permission to read this file")
                    continue
                }
                let date = values.contentModificationDate ?? Date()
                files.append(SourceFile(
                    sourceRoot: source,
                    file: url.standardizedFileURL,
                    mtimeMS: DirectoryPolicy.milliseconds(date),
                    size: Int64(values.fileSize ?? 0)
                ))
            }
        }
        files.sort { $0.file.path < $1.file.path }
        return (files, bag.items)
    }

    static func write(_ text: String, to url: URL, outputRoot: URL, sources: [URL]) throws {
        try ensureSafe(url, outputRoot: outputRoot, sources: sources)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let data = text.data(using: .utf8) else { throw OCRError.unreadable }
        try data.write(to: url, options: .atomic)
    }

    static func removeOutput(_ url: URL, outputRoot: URL, sources: [URL]) throws {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        try ensureSafe(url, outputRoot: outputRoot, sources: sources)
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true else { throw OCRError.outputConflict }
        try FileManager.default.removeItem(at: url)
    }

    private static func ensureSafe(_ url: URL, outputRoot: URL, sources: [URL]) throws {
        if !DirectoryPolicy.isStrictlyInside(url, of: outputRoot) {
            throw OCRError.unsafeOutput
        }
        for source in sources where DirectoryPolicy.overlaps(url, source) {
            throw OCRError.unsafeOutput
        }
    }

    private static func recognizeImage(_ image: CGImage, languages: [String], accurate: Bool) throws -> String {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = accurate ? .accurate : .fast
        request.usesLanguageCorrection = true
        request.recognitionLanguages = languages
        request.automaticallyDetectsLanguage = languages.count > 1
        request.revision = VNRecognizeTextRequestRevision3
        let handler = VNImageRequestHandler(cgImage: image, orientation: .up, options: [:])
        try handler.perform([request])
        let observations = request.results ?? []
        let sorted = observations.sorted { lhs, rhs in
            if abs(lhs.boundingBox.minY - rhs.boundingBox.minY) > 0.008 {
                return lhs.boundingBox.minY > rhs.boundingBox.minY
            }
            return lhs.boundingBox.minX < rhs.boundingBox.minX
        }
        return sorted.compactMap { $0.topCandidates(1).first?.string }.filter { !$0.isEmpty }.joined(separator: "\n")
    }
}

private final class ProblemBag {
    private(set) var items: [(URL, String)] = []
    func add(_ url: URL, _ message: String) {
        items.append((url, message))
    }
}

enum Indexer {
    static func run(input: IndexInput, shouldStop: () -> Bool, emit: (IndexEvent) -> Void) -> IndexStats {
        var stats = IndexStats()
        if let problem = DirectoryPolicy.validate(sources: input.sources, output: input.output) {
            stats.refused = problem
            emit(.refused(problem))
            return stats
        }
        let resolved = OCREngine.resolveLanguages(input.languages, accurate: input.accurate)
        if resolved.codes.isEmpty {
            let message = "English is not available in this recognition mode."
            stats.refused = message
            emit(.refused(message))
            return stats
        }
        do {
            try FileManager.default.createDirectory(at: input.output, withIntermediateDirectories: true)
        } catch {
            let message = "Can't create the output folder."
            stats.refused = message
            emit(.refused(message))
            return stats
        }

        let scan = OCREngine.collect(sources: input.sources, output: input.output)
        for problem in scan.problems {
            stats.failed += 1
            emit(.failed(source: problem.0.path, message: problem.1))
        }

        let fm = FileManager.default
        var records: [String: FileRecord] = [:]
        // One manifest per destination keeps ownership intact when the output folder changes.
        let digest = SHA256.hash(data: Data(input.output.resolvingSymlinksInPath().path.utf8))
        let identifier = digest.map { String(format: "%02x", $0) }.joined()
        let manifest = input.stateURL.deletingLastPathComponent().appendingPathComponent("index-" + identifier + ".json")
        func fail(_ url: URL, _ error: Error) {
            stats.failed += 1
            emit(.failed(source: url.path, message: error.localizedDescription))
        }
        do {
            if fm.fileExists(atPath: manifest.path) {
                records = try JSONDecoder().decode([String: FileRecord].self, from: Data(contentsOf: manifest))
            } else if fm.fileExists(atPath: input.stateURL.path) {
                // Identify legacy output (including PDFs) by its exact source header and mirror path.
                for root in input.sources {
                    let mirror = input.output.appendingPathComponent(root.lastPathComponent)
                    guard let entries = fm.enumerator(at: mirror, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else { continue }
                    for case let url as URL in entries where url.pathExtension == "txt" {
                        let path = root.appendingPathComponent(DirectoryPolicy.relativePath(of: url.deletingPathExtension(), under: mirror)).path
                        if Self.hasLegacyHeader(url, source: path) {
                            records[DirectoryPolicy.relativePath(of: url, under: input.output)] = FileRecord(source: path, mtimeMS: -1, size: -1, outcome: .text)
                        }
                    }
                }
            }
        } catch {
            let message = "Unable to read index records: " + error.localizedDescription
            stats.refused = message
            emit(.refused(message))
            return stats
        }
        let files = scan.files.map { file in
            (file, DirectoryPolicy.outputFileURL(outputRoot: input.output, sourceRoot: file.sourceRoot, file: file.file))
        }
        var saved = records
        func checkpoint() throws {
            guard saved != records || !fm.fileExists(atPath: manifest.path) else { return }
            try fm.createDirectory(at: manifest.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(records).write(to: manifest, options: .atomic)
            saved = records
        }
        // Reserve new output names before writing. A quit mid-scan can then resume
        // without treating the text it just generated as an unrelated user's file.
        for (file, url) in files where file.size <= input.maxBytes {
            let key = DirectoryPolicy.relativePath(of: url, under: input.output)
            let old = records[key]
            if old?.outcome.ownsTextPath == true || fm.fileExists(atPath: url.path) { continue }
            if !input.force, old?.outcome == .empty, old?.mtimeMS == file.mtimeMS,
               old?.source == file.file.path, old?.size == file.size { continue }
            records[key] = FileRecord(source: file.file.path, mtimeMS: file.mtimeMS, size: file.size, outcome: .pending)
        }
        do { try checkpoint() } catch {
            let message = "Unable to save index records: " + error.localizedDescription
            stats.refused = message
            emit(.refused(message))
            return stats
        }
        var lastProgress = Date.distantPast
        let live = Set(files.map { DirectoryPolicy.relativePath(of: $0.1, under: input.output) })
        if scan.problems.isEmpty {
            for (key, record) in saved where !live.contains(key) {
                if shouldStop() { break }
                let url = input.output.appendingPathComponent(key)
                do {
                    if record.outcome.ownsTextPath { try OCREngine.removeOutput(url, outputRoot: input.output, sources: input.sources) }
                    records.removeValue(forKey: key)
                } catch { fail(url, error) }
            }
        }

        emit(.scanned(todo: files.count, skipped: 0))
        for (index, pair) in files.enumerated() {
            if shouldStop() { break }
            let (file, url) = pair
            let key = DirectoryPolicy.relativePath(of: url, under: input.output)
            let old = records[key]
            let path = file.file.path
            let exists = fm.fileExists(atPath: url.path)
            let tooLarge = file.size > input.maxBytes
            var record = FileRecord(source: path, mtimeMS: file.mtimeMS, size: file.size, outcome: .empty)
            if Date().timeIntervalSince(lastProgress) >= 0.15 {
                emit(.progress(done: index, total: files.count, name: DirectoryPolicy.displayName(sourceRoot: file.sourceRoot, file: file.file)))
                lastProgress = Date()
            }
            do {
                if exists && old?.outcome.ownsTextPath != true && !Self.hasLegacyHeader(url, source: path) {
                    throw OCRError.outputConflict
                }
                if tooLarge {
                    if exists { try OCREngine.removeOutput(url, outputRoot: input.output, sources: input.sources) }
                    record.outcome = .oversized
                } else if !input.force, let old, old.source == path, old.mtimeMS == file.mtimeMS,
                          old.size == file.size, old.outcome != .oversized, old.outcome != .pending, (old.outcome == .text) == exists {
                    stats.skipped += 1
                    continue
                } else {
                    let body: String
                    do {
                        body = try OCREngine.recognize(url: file.file, languages: resolved.codes, accurate: input.accurate, shouldStop: shouldStop)
                            .trimmingCharacters(in: .whitespacesAndNewlines)
                    } catch {
                        if !(error is CancellationError), exists, old?.outcome.ownsTextPath == true {
                            try OCREngine.removeOutput(url, outputRoot: input.output, sources: input.sources)
                        }
                        throw error
                    }
                    if body.isEmpty {
                        if exists { try OCREngine.removeOutput(url, outputRoot: input.output, sources: input.sources) }
                        stats.empty += 1
                        emit(.empty(source: path))
                    } else {
                        try OCREngine.write(body + "\n", to: url, outputRoot: input.output, sources: input.sources)
                        record.outcome = .text
                        stats.written += 1
                        emit(.wrote(source: path, output: url.path))
                    }
                }
                records[key] = record
            } catch is CancellationError {
                break
            } catch {
                fail(file.file, error)
            }
        }
        do {
            try checkpoint()
            if !shouldStop() {
                let large = records.values.filter { $0.outcome == .oversized }.map(\.source).sorted()
                stats.oversized = large.count
                let report = large.isEmpty ? "" : large.joined(separator: "\n") + "\n"
                if (try? String(contentsOf: input.reportURL, encoding: .utf8)) != report {
                    try report.write(to: input.reportURL, atomically: true, encoding: .utf8)
                }
            }
        } catch { fail(manifest.deletingLastPathComponent(), error) }
        if shouldStop() {
            stats.halted = true
            emit(.halted)
            return stats
        }
        emit(.progress(done: files.count, total: files.count, name: ""))
        emit(.finished(stats))
        return stats
    }

    private static func hasLegacyHeader(_ url: URL, source: String) -> Bool {
        let header = Data("Source: \(source)\n\n".utf8)
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        return (try? handle.read(upToCount: header.count)) == header
    }

}

enum AcceptanceCheck {
    @MainActor
    static func run() async -> Int32 {
        let check = Check()
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("sidecar-check-\(UUID().uuidString)", isDirectory: true)
        defer {
            if check.failed == 0 {
                try? FileManager.default.removeItem(at: root)
            } else {
                print("保留现场 \(root.path)")
            }
        }
        do {
            try runAll(check: check, root: root)
            try await checkUpdates(check: check, root: root)
        } catch {
            check.fail("测试中断：\(error)")
        }
        return check.finish()
    }

    @MainActor
    private static func runAll(check: Check, root: URL) throws {
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: root, withIntermediateDirectories: true)

        check.expect(OCREngine.isSupportedFile(URL(fileURLWithPath: "/x/A.JPG")), "接受 JPG")
        check.expect(OCREngine.isSupportedFile(URL(fileURLWithPath: "/x/a.jpeg")), "接受 jpeg")
        check.expect(OCREngine.isSupportedFile(URL(fileURLWithPath: "/x/a.png")), "接受 png")
        check.expect(OCREngine.isSupportedFile(URL(fileURLWithPath: "/x/a.gif")), "接受 gif")
        check.expect(OCREngine.isSupportedFile(URL(fileURLWithPath: "/x/a.tif")), "接受 tif")
        check.expect(OCREngine.isSupportedFile(URL(fileURLWithPath: "/x/a.tiff")), "接受 tiff")
        check.expect(OCREngine.isSupportedFile(URL(fileURLWithPath: "/x/a.bmp")), "接受 bmp")
        check.expect(OCREngine.isSupportedFile(URL(fileURLWithPath: "/x/a.heic")), "接受 heic")
        check.expect(OCREngine.isSupportedFile(URL(fileURLWithPath: "/x/a.heif")), "接受 heif")
        check.expect(OCREngine.isSupportedFile(URL(fileURLWithPath: "/x/a.webp")), "接受 webp")
        check.expect(!OCREngine.isSupportedFile(URL(fileURLWithPath: "/x/a.pdf")), "忽略 PDF")
        check.expect(!OCREngine.isSupportedFile(URL(fileURLWithPath: "/x/a.txt")), "不索引 txt")

        let source = root.appendingPathComponent("发票", isDirectory: true)
        let nested = source.appendingPathComponent("2024", isDirectory: true)
        let output = root.appendingPathComponent("输出", isDirectory: true)
        let inside = source.appendingPathComponent("输出夹", isDirectory: true)
        try fileManager.createDirectory(at: nested, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: output, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: inside, withIntermediateDirectories: true)

        let image = source.appendingPathComponent("2024").appendingPathComponent("a.jpg")
        let outputURL = DirectoryPolicy.outputFileURL(outputRoot: output, sourceRoot: source, file: image)
        check.expect(
            outputURL.path.hasSuffix("/输出/发票/2024/a.jpg.txt"),
            "输出路径是 输出/来源文件夹名/相对路径.txt"
        )
        check.expect(DirectoryPolicy.overlaps(source, source), "同一路径算重叠")
        check.expect(DirectoryPolicy.overlaps(source, inside), "子目录算互相包含")
        check.expect(DirectoryPolicy.overlaps(inside, source), "父目录算互相包含")
        check.expect(!DirectoryPolicy.overlaps(source, output), "并列目录不重叠")
        check.expect(!DirectoryPolicy.overlaps(URL(fileURLWithPath: "/tmp/foo"), URL(fileURLWithPath: "/tmp/foobar")), "前缀相似但不包含")

        let accurate = OCREngine.resolveLanguages(LanguageChoice.defaults, accurate: true)
        check.expect(accurate.codes == ["zh-Hans", "en-US"], "Accurate mode keeps Chinese and English")

        let wide = try renderFixture("TOKENONE", width: 80, height: 20, marker: true)
        let uprightURL = root.appendingPathComponent("up.jpg")
        let turnedURL = root.appendingPathComponent("turned.jpg")
        try writeJPEG(wide, to: uprightURL, orientation: 1)
        try writeJPEG(wide, to: turnedURL, orientation: 6)
        let upright = try OCREngine.uprightCGImage(at: uprightURL)
        let turned = try OCREngine.uprightCGImage(at: turnedURL)
        check.expect(upright.width > upright.height, "无旋转的图保持横向")
        check.expect(turned.height > turned.width, "EXIF 旋转会被摆正")

        let support = root.appendingPathComponent("support-ui", isDirectory: true)
        let model = AppModel(supportDirectory: support)
        check.expect(model.output?.path == FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Sidecar").path, "默认输出到 ~/Sidecar")
        model.setInterval(60)
        model.setSizeLimit(8)
        model.setOutput(output)
        let saved = AppModel(supportDirectory: support)
        check.expect(saved.intervalSeconds == 60 && saved.sizeLimitMiB == 8 && saved.output == model.output, "记住间隔、大小上限与输出目录")
        check.expect(DirectoryPolicy.same(model.output ?? URL(fileURLWithPath: "/"), output), "可以选择并列的输出目录")
        model.addSources([output])
        check.expect(model.sources.isEmpty, "把输出目录选进来源里面会被拒绝")
        check.expect(model.alert?.contains("rejected") == true, "拒绝时会说明原因")
        model.alert = nil
        model.addSources([source])
        check.expect(model.sources.count == 1, "不重叠的来源可以添加")
        model.setOutput(inside)
        check.expect(model.output.map { DirectoryPolicy.same($0, output) } == true, "输出目录选进来源里面会被拒绝")
        check.expect(model.alert?.contains("rejected") == true, "拒绝输出目录时不改原来的选择")
        model.alert = nil
        let sibling = root.appendingPathComponent("合同", isDirectory: true)
        try fileManager.createDirectory(at: sibling, withIntermediateDirectories: true)
        let sameName = root.appendingPathComponent("别的", isDirectory: true).appendingPathComponent("发票", isDirectory: true)
        try fileManager.createDirectory(at: sameName, withIntermediateDirectories: true)
        model.addSources([sameName])
        check.expect(model.sources.count == 1, "同名来源会被拒绝")

        let hiddenDir = source.appendingPathComponent(".hidden", isDirectory: true)
        try fileManager.createDirectory(at: hiddenDir, withIntermediateDirectories: true)
        try writeJPEG(try renderFixture("TOKENHIDE"), to: hiddenDir.appendingPathComponent("secret.jpg"), orientation: 1)
        try "DO_NOT_INDEX".write(to: source.appendingPathComponent("note.txt"), atomically: true, encoding: .utf8)

        let photo = try renderFixture("TOKENONE 测试")

        try writeJPEG(photo, to: image, orientation: 1)
        try writeJPEG(try renderFixture(""), to: nested.appendingPathComponent("blank.jpg"), orientation: 1)
        try Data("%PDF-1.7".utf8).write(to: nested.appendingPathComponent("scan.pdf"))

        let before = try signature(source)
        let stateURL = root.appendingPathComponent("state.json")
        let input = IndexInput(
            sources: [source],
            output: output,
            languages: LanguageChoice.defaults,
            accurate: true,
            force: false,
            stateURL: stateURL
        )
        let first = Indexer.run(input: input, shouldStop: { false }, emit: { _ in })
        let after = try signature(source)
        check.expect(before == after, "来源目录一个字节都不增加")
        check.expect(first.refused == nil, "合法目录不会被拒绝")
        check.expect(first.failed == 0, "样例文件都能读：\(first)")

        let textURL = output.appendingPathComponent("发票").appendingPathComponent("2024").appendingPathComponent("a.jpg.txt")
        let pdfURL = output.appendingPathComponent("发票").appendingPathComponent("2024").appendingPathComponent("scan.pdf.txt")
        let text = (try? String(contentsOf: textURL, encoding: .utf8)) ?? ""
        if !text.contains("TOKENONE") || !text.contains("测试") {
            print("实际文本:\n\(text)")
        }
        check.expect(!text.contains("Source:") && !text.contains(image.path), "正文不含来源路径")
        check.expect(text.contains("TOKENONE") && text.contains("测试"), "中文和英文都被写入")
        check.expect(!fileManager.fileExists(atPath: pdfURL.path), "没有 PDF 文本")
        let blankURL = output.appendingPathComponent("发票").appendingPathComponent("2024").appendingPathComponent("blank.jpg.txt")
        check.expect(!fileManager.fileExists(atPath: blankURL.path), "没认出文字的图不写空 txt")
        let leakedHide = try outputContains("TOKENHIDE", under: output)
        let leakedNote = try outputContains("DO_NOT_INDEX", under: output)
        let leaked = leakedHide || leakedNote
        check.expect(!leaked, "隐藏文件和 txt 不会被索引")

        let textBytes = try Data(contentsOf: textURL)
        let second = Indexer.run(input: input, shouldStop: { false }, emit: { _ in })
        let textBytesAfter = try Data(contentsOf: textURL)
        check.expect(second.written == 0 && second.failed == 0, "第二次索引跳过未修改文件")
        check.expect(textBytes == textBytesAfter, "跳过时不改写已有文本")
        check.expect(try signature(source) == before, "第二次索引也不动来源")

        let updated = try renderFixture("TOKENTWO")
        try writeJPEG(updated, to: image, orientation: 1)
        var thirdInput = input
        thirdInput.force = false
        let third = Indexer.run(input: thirdInput, shouldStop: { false }, emit: { _ in })
        let rewritten = (try? String(contentsOf: textURL, encoding: .utf8)) ?? ""
        if !rewritten.contains("TOKENTWO") {
            print("改写后的文本:\n\(rewritten)")
        }
        check.expect(third.written >= 1 && rewritten.contains("TOKENTWO") && !rewritten.contains("TOKENONE"), "改过的图会重写")

        let beforeRefuse = try signature(source)
        var overlap = input
        overlap.output = inside
        let refused = Indexer.run(input: overlap, shouldStop: { false }, emit: { _ in })
        check.expect(refused.refused?.contains("rejected") == true, "索引时发现互相包含会拒绝")
        check.expect(try signature(source) == beforeRefuse, "拒绝时不写来源")
        let insideItems = try fileManager.contentsOfDirectory(at: inside, includingPropertiesForKeys: nil)
        check.expect(insideItems.isEmpty, "拒绝时不往重叠目录写文件")

        let beforeForce = try signature(source)
        var forced = thirdInput
        forced.force = true
        let fourth = Indexer.run(input: forced, shouldStop: { false }, emit: { _ in })
        check.expect(fourth.written >= 1, "强制重做会再次识别")
        check.expect(try signature(source) == beforeForce, "强制重做不改来源")

        var limited = input
        limited.maxBytes = 1
        let large = Indexer.run(input: limited, shouldStop: { false }, emit: { _ in })
        let list = try String(contentsOf: input.reportURL, encoding: .utf8)
        check.expect(large.oversized == 2 && list.contains(image.path) && !fileManager.fileExists(atPath: textURL.path), "超限列入单独清单并撤下旧正文")
        let restored = Indexer.run(input: input, shouldStop: { false }, emit: { _ in })
        check.expect(restored.written == 1 && restored.oversized == 0, "提高上限后重新识别")
        let moved = nested.appendingPathComponent("b.jpg")
        try fileManager.moveItem(at: image, to: moved)
        _ = Indexer.run(input: input, shouldStop: { false }, emit: { _ in })
        let newText = textURL.deletingLastPathComponent().appendingPathComponent("b.jpg.txt")
        check.expect(fileManager.fileExists(atPath: newText.path) && !fileManager.fileExists(atPath: textURL.path), "改名后只保留新名称")
        try fileManager.removeItem(at: moved)
        _ = Indexer.run(input: input, shouldStop: { false }, emit: { _ in })
        check.expect(!fileManager.fileExists(atPath: newText.path), "删除图片后清理对应文本")

    }

    @MainActor
    private static func checkUpdates(check: Check, root: URL) async throws {
        let fm = FileManager.default
        let source = root.appendingPathComponent("WatchSource")
        let output = root.appendingPathComponent("WatchOutput")
        let support = root.appendingPathComponent("WatchSettings")
        try fm.createDirectory(at: source, withIntermediateDirectories: true)
        try fm.createDirectory(at: output, withIntermediateDirectories: true)
        let model = AppModel(supportDirectory: support)
        defer { model.stop() }
        model.addSources([source])
        model.setOutput(output)
        model.setInterval(5)
        let photo = try renderFixture("Scheduled 更新")
        let image = source.appendingPathComponent("watch.jpg")
        let txt = DirectoryPolicy.outputFileURL(outputRoot: output, sourceRoot: source, file: image)
        try writeJPEG(photo, to: image, orientation: 1)
        model.start(force: false)

        func waitFor(_ condition: () -> Bool) async throws -> Bool {
            for _ in 0..<150 {
                if condition() { return true }
                try await Task.sleep(nanoseconds: 100_000_000)
            }
            return condition()
        }
        let manual = try await waitFor { !model.isRunning && fm.fileExists(atPath: txt.path) }
        check.expect(manual && model.writtenCount == 1, "手动更新建立文字索引")
        model.setWatch(true)
        let watching = try await waitFor { model.phase == "Watching · no changes" }
        check.expect(watching, "自动更新跳过未变化图片")
        let next = source.appendingPathComponent("next.jpg")
        let nextText = DirectoryPolicy.outputFileURL(outputRoot: output, sourceRoot: source, file: next)
        try fm.moveItem(at: image, to: next)
        let updated = try await waitFor { fm.fileExists(atPath: nextText.path) && !fm.fileExists(atPath: txt.path) }
        check.expect(updated, "下一次定时更新识别移动后的图片并清理旧文件")
        model.removeSource(source)
        let removed = try await waitFor { !model.isRunning && !fm.fileExists(atPath: nextText.path) }
        check.expect(removed, "移除最后一个来源也会撤下该来源的索引")
    }

    private static func renderFixture(_ text: String, width: Int = 1600, height: Int = 360, marker: Bool = false) throws -> CGImage {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { throw OCRError.unreadable }
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        if marker {
            context.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: 8, height: height))
        }
        if !text.isEmpty {
            let font = CTFontCreateWithName("PingFangSC-Semibold" as CFString, 92, nil)
            let attributes: [CFString: Any] = [
                kCTFontAttributeName: font,
                kCTForegroundColorAttributeName: CGColor(red: 0, green: 0, blue: 0, alpha: 1),
            ]
            let line = CTLineCreateWithAttributedString(CFAttributedStringCreate(nil, text as CFString, attributes as CFDictionary))
            context.textPosition = CGPoint(x: 80, y: 130)
            CTLineDraw(line, context)
        }
        guard let image = context.makeImage() else { throw OCRError.unreadable }
        return image
    }

    private static func writeJPEG(_ image: CGImage, to url: URL, orientation: UInt32) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, "public.jpeg" as CFString, 1, nil) else {
            throw OCRError.unreadable
        }
        CGImageDestinationAddImage(destination, image, [kCGImagePropertyOrientation: orientation] as CFDictionary)
        if !CGImageDestinationFinalize(destination) { throw OCRError.unreadable }
    }

    private static func signature(_ root: URL) throws -> [String] {
        var lines: [String] = []
        let keys: [URLResourceKey] = [.isDirectoryKey, .fileSizeKey]
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys) else {
            return []
        }
        while let url = enumerator.nextObject() as? URL {
            let values = try url.resourceValues(forKeys: Set(keys))
            if values.isDirectory == true { continue }
            let data = try Data(contentsOf: url)
            var hash: UInt64 = 14_695_981_039_346_656_037
            for byte in data {
                hash ^= UInt64(byte)
                hash &*= 1_099_511_628_211
            }
            let relative = String(url.path.dropFirst(root.path.count))
            lines.append("\(relative) \(data.count) \(hash)")
        }
        return lines.sorted()
    }

    private static func outputContains(_ needle: String, under root: URL) throws -> Bool {
        guard let enumerator = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey]) else {
            return false
        }
        while let url = enumerator.nextObject() as? URL {
            if url.pathExtension.lowercased() != "txt" { continue }
            let text = try String(contentsOf: url, encoding: .utf8)
            if text.contains(needle) { return true }
        }
        return false
    }
}

private final class Check {
    var failed = 0

    func expect(_ condition: Bool, _ message: String) {
        if condition {
            print("PASS  \(message)")
        } else {
            failed += 1
            print("FAIL  \(message)")
        }
    }

    func fail(_ message: String) {
        expect(false, message)
    }

    func finish() -> Int32 {
        if failed == 0 {
            print("全部通过")
            return 0
        }
        print("\(failed) 项失败")
        return 1
    }
}
