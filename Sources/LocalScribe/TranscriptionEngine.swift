import CryptoKit
// FluidAudio 0.14 predates Sendable annotations; access is serialized by this engine
// and the app's single-operation state machine.
@preconcurrency import FluidAudio
import Foundation
import LocalScribeCore

enum TranscriptionError: LocalizedError {
    case message(String)
    var errorDescription: String? {
        switch self { case .message(let text): return text }
    }
}

actor TranscriptionEngine {
    private struct ModelAsset: Sendable {
        let filename: String
        let repository: String
        let bytes: Int64
        let sha256: String
        let title: String
    }

    // Hashes are the LFS SHA-256 values published by the model repositories.
    private static let whisper = ModelAsset(
        filename: "ggml-small.bin", repository: "ggerganov/whisper.cpp", bytes: 487_601_967,
        sha256: "1be3a9b2063867b937e64e2ec7483364a79917e157fa98c5d94b5c1fffea987b",
        title: "Whisper Small · 465 МБ")
    private static let vad = ModelAsset(
        filename: "ggml-silero-v6.2.0.bin", repository: "ggml-org/whisper-vad", bytes: 885_098,
        sha256: "2aa269b785eeb53a82983a20501ddf7c1d9c48e33ab63a41391ac6c9f7fb6987",
        title: "Silero · определение речи")

    static var modelsDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("LocalScribe/Models", isDirectory: true)
    }
    private static var diarizationDirectory: URL {
        modelsDirectory.appendingPathComponent("diarization", isDirectory: true)
    }

    static var modelsReady: Bool {
        let fm = FileManager.default
        let assetsPresent = [whisper, vad].allSatisfy { asset in
            let attributes = try? fm.attributesOfItem(atPath: modelsDirectory.appendingPathComponent(asset.filename).path)
            return (attributes?[.size] as? NSNumber)?.int64Value == asset.bytes
        }
        let root = diarizationDirectory.appendingPathComponent(Repo.diarizer.folderName)
        let files = ["Segmentation", "FBank", "Embedding", "PldaRho"].flatMap { model in
            ["weights/weight.bin", "coremldata.bin", "model.mil"].map { "\(model).mlmodelc/\($0)" }
        } + ["plda-parameters.json"]
        return assetsPresent && files.allSatisfy { fm.isReadableFile(atPath: root.appendingPathComponent($0).path) }
    }

    private var diarizer: SerializedDiarizer?
    private var assetsVerified = false
    private var transcribing = false

    func prepareModels(progress: @escaping @Sendable (String) -> Void) async throws {
        try FileManager.default.createDirectory(at: Self.modelsDirectory, withIntermediateDirectories: true)
        if !assetsVerified {
            try await ensureAsset(Self.whisper, progress: progress)
            try await ensureAsset(Self.vad, progress: progress)
            assetsVerified = true
        }
        try Task.checkCancellation()
        if diarizer == nil {
            progress("Подготовка локальной модели голосов · около 22 МБ при первой загрузке…")
            let manager = SerializedDiarizer()
            try await manager.prepareModels(directory: Self.diarizationDirectory)
            try Task.checkCancellation()
            diarizer = manager
        }
        progress("Локальные модели готовы")
    }

    func transcribe(capture: CapturedAudio, directory: URL, language: String,
                    progress: @escaping @Sendable (String) -> Void) async throws -> [TranscriptSegment] {
        guard !transcribing else { throw TranscriptionError.message("Уже выполняется другая расшифровка.") }
        transcribing = true
        defer { transcribing = false }
        try await prepareModels(progress: progress)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var result: [TranscriptSegment] = []

        // Channels deliberately run sequentially, keeping GPU and RAM demand bounded.
        if let source = capture.systemURL {
            progress("Подготовка звука собеседников…")
            let prepared = try await convert(source, to: directory.appendingPathComponent("system-16k.wav"))
            if !prepared.isSilent {
                progress("Распознавание речи собеседников на Mac…")
                let words = try await recognize(prepared, name: "system", directory: directory, language: language)
                try Task.checkCancellation()
                if !words.isEmpty, let diarizer {
                    progress("Разделение собеседников по голосам…")
                    let turns: [SpeakerTurn]
                    do {
                        let diarization = try await diarizer.process(prepared.url)
                        // Keep the unmodified model timeline for diagnosing boundary alignment.
                        let speakerDiagnostics: [[String: Any]] = diarization.segments.map { segment in
                            ["speakerID": segment.speakerId,
                             "start": Double(segment.startTimeSeconds),
                             "end": Double(segment.endTimeSeconds),
                             "quality": Double(segment.qualityScore)]
                        }
                        if let diagnosticData = try? JSONSerialization.data(
                            withJSONObject: ["audioDuration": prepared.duration, "segments": speakerDiagnostics],
                            options: [.prettyPrinted, .sortedKeys]) {
                            try? diagnosticData.write(to: directory.appendingPathComponent("system-speakers.json"),
                                                      options: .atomic)
                        }
                        var speakerIDs: [String: String] = [:]
                        turns = diarization.segments.sorted { $0.startTimeSeconds < $1.startTimeSeconds }.map { segment in
                            let id: String
                            if let existing = speakerIDs[segment.speakerId] {
                                id = existing
                            } else {
                                id = "remote-\(speakerIDs.count + 1)"
                                speakerIDs[segment.speakerId] = id
                            }
                            return SpeakerTurn(start: Double(segment.startTimeSeconds),
                                               end: Double(segment.endTimeSeconds), speakerID: id)
                        }
                    } catch OfflineDiarizationError.noSpeechDetected {
                        // Keep recognized text explicitly unattributed instead of inventing a speaker.
                        turns = []
                    }
                    try Task.checkCancellation()
                    result += SpeakerMapper.assign(words: words, turns: turns, offset: capture.systemOffset)
                }
            }
        }

        if let source = capture.microphoneURL {
            progress("Подготовка записи микрофона…")
            let prepared = try await convert(source, to: directory.appendingPathComponent("microphone-16k.wav"))
            if !prepared.isSilent {
                progress("Распознавание вашей речи на Mac…")
                let words = try await recognize(prepared, name: "microphone", directory: directory, language: language)
                result += SpeakerMapper.assign(
                    words: words,
                    turns: [SpeakerTurn(start: 0, end: prepared.duration, speakerID: "me")],
                    offset: capture.microphoneOffset)
            }
        }
        try Task.checkCancellation()
        progress(result.isEmpty ? "Речь в записи не обнаружена" : "Расшифровка готова")
        return result.sorted { $0.start == $1.start ? $0.speakerID < $1.speakerID : $0.start < $1.start }
    }

    private func convert(_ source: URL, to destination: URL) async throws -> PreparedAudio {
        let task = Task.detached(priority: .userInitiated) {
            try AudioPreprocessor.convert(source: source, destination: destination)
        }
        return try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() })
    }

    private func recognize(_ audio: PreparedAudio, name: String, directory: URL,
                           language: String) async throws -> [WordSpan] {
        guard let executable = Bundle.main.resourceURL?.appendingPathComponent("whisper-cli"),
              FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw TranscriptionError.message("В приложении отсутствует whisper-cli. Пересоберите LocalScribe через scripts/build-app.sh.")
        }
        let outputBase = directory.appendingPathComponent("\(name)-whisper")
        let jsonURL = outputBase.appendingPathExtension("json")
        // A retry must never mistake an old successful result for a new one.
        if FileManager.default.fileExists(atPath: jsonURL.path) { try FileManager.default.removeItem(at: jsonURL) }
        let logURL = outputBase.appendingPathExtension("log")
        let arguments = [
            "-m", Self.modelsDirectory.appendingPathComponent(Self.whisper.filename).path,
            "-f", audio.url.path, "-l", language.isEmpty ? "auto" : language,
            "-of", outputBase.path, "-oj", "-ml", "1", "-sow", "-sns",
            "-t", String(max(1, min(6, ProcessInfo.processInfo.activeProcessorCount / 2))),
            "--vad", "--vad-model", Self.modelsDirectory.appendingPathComponent(Self.vad.filename).path,
            "--vad-min-silence-duration-ms", "350", "--vad-speech-pad-ms", "120"
        ]
        let runner = CancellableWhisperProcess()
        let task = Task.detached(priority: .userInitiated) {
            try runner.run(executable: executable, arguments: arguments, logURL: logURL)
        }
        try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: {
            runner.cancel()
            task.cancel()
        })
        try Task.checkCancellation()
        let payload = try JSONDecoder().decode(WhisperPayload.self, from: Data(contentsOf: jsonURL))
        return payload.transcription.compactMap { segment in
            let text = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, !text.hasPrefix("[_"), text != "[BLANK_AUDIO]" else { return nil }
            // Silero has already removed silence. Do not reject individual words
            // by amplitude at their approximate timestamps: that drops real speech.
            return WhisperWordNormalizer.normalize(startMilliseconds: segment.offsets.from,
                endMilliseconds: segment.offsets.to, text: segment.text, duration: audio.duration)
        }
    }

    private func ensureAsset(_ asset: ModelAsset, progress: @escaping @Sendable (String) -> Void) async throws {
        let destination = Self.modelsDirectory.appendingPathComponent(asset.filename)
        if FileManager.default.fileExists(atPath: destination.path) {
            progress("Проверка модели \(asset.title)…")
            let valid = try await checksumMatches(destination, asset: asset)
            if valid { return }
            // Only this app-owned, known model filename can be replaced.
            try FileManager.default.removeItem(at: destination)
        }
        try Task.checkCancellation()
        progress("Загрузка \(asset.title)…")
        let delegate = ModelDownloadProgress(title: asset.title, progress: progress)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForResource = 3_600
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let url = URL(string: "https://huggingface.co/\(asset.repository)/resolve/main/\(asset.filename)")!
        let temporary: URL
        let response: URLResponse
        do { (temporary, response) = try await session.download(from: url) }
        catch {
            if Task.isCancelled { throw CancellationError() }
            throw error
        }
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw TranscriptionError.message("Не удалось скачать \(asset.title). Проверьте подключение и повторите подготовку.")
        }
        let partial = destination.appendingPathExtension("partial")
        if FileManager.default.fileExists(atPath: partial.path) { try FileManager.default.removeItem(at: partial) }
        try FileManager.default.moveItem(at: temporary, to: partial)
        defer { try? FileManager.default.removeItem(at: partial) }
        progress("Проверка целостности \(asset.title)…")
        guard try await checksumMatches(partial, asset: asset) else {
            throw TranscriptionError.message("Контрольная сумма \(asset.title) не совпала. Повторите загрузку.")
        }
        try Task.checkCancellation()
        try FileManager.default.moveItem(at: partial, to: destination)
    }

    private func checksumMatches(_ url: URL, asset: ModelAsset) async throws -> Bool {
        let task = Task.detached(priority: .utility) { () throws -> Bool in
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard (attributes[.size] as? NSNumber)?.int64Value == asset.bytes else { return false }
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            var hash = SHA256()
            while let chunk = try handle.read(upToCount: 1_048_576), !chunk.isEmpty {
                try Task.checkCancellation()
                hash.update(data: chunk)
            }
            return hash.finalize().map { String(format: "%02x", $0) }.joined() == asset.sha256
        }
        return try await withTaskCancellationHandler(operation: { try await task.value }, onCancel: { task.cancel() })
    }
}

/// Only used by the engine's single operation at a time. FluidAudio 0.14's manager
/// lacks Sendable annotations; after preparation its models are read-only.
private final class SerializedDiarizer: @unchecked Sendable {
    // The upstream 1 s cutoff removes short acknowledgements and greetings from
    // final turns. Preserve quarter-second speech instead of guessing its speaker.
    private let manager = OfflineDiarizerManager(config: OfflineDiarizerConfig(minSegmentDuration: 0.25))
    func prepareModels(directory: URL) async throws { try await manager.prepareModels(directory: directory) }
    func process(_ url: URL) async throws -> DiarizationResult { try await manager.process(url) }
}

private struct WhisperPayload: Decodable {
    let transcription: [Segment]
    struct Segment: Decodable {
        let text: String
        let offsets: Offsets
    }
    struct Offsets: Decodable { let from: Int; let to: Int }
}

private final class ModelDownloadProgress: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let title: String
    private let progress: @Sendable (String) -> Void
    private let lock = NSLock()
    private var previousPercent = -5

    init(title: String, progress: @escaping @Sendable (String) -> Void) {
        self.title = title
        self.progress = progress
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        guard totalBytesExpectedToWrite > 0 else { return }
        let percent = Int(totalBytesWritten * 100 / totalBytesExpectedToWrite)
        lock.lock()
        let shouldReport = percent >= previousPercent + 5
        if shouldReport { previousPercent = percent }
        lock.unlock()
        if shouldReport { progress("Загрузка \(title) · \(percent)%") }
    }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {}
}

/// The cancellation flag and Process launch share a lock, covering cancellation-before-launch.
private final class CancellableWhisperProcess: @unchecked Sendable {
    private let lock = NSLock()
    private var process: Process?
    private var cancelled = false

    func cancel() {
        lock.lock()
        cancelled = true
        let running = process
        lock.unlock()
        if let running, running.isRunning { running.terminate() }
    }

    func run(executable: URL, arguments: [String], logURL: URL) throws {
        try Task.checkCancellation()
        FileManager.default.createFile(atPath: logURL.path, contents: nil)
        let log = try FileHandle(forWritingTo: logURL)
        try log.truncate(atOffset: 0)
        defer { try? log.close() }
        let child = Process()
        child.executableURL = executable
        child.arguments = arguments
        child.standardOutput = log
        child.standardError = log
        child.standardInput = FileHandle.nullDevice
        child.currentDirectoryURL = executable.deletingLastPathComponent()
        lock.lock()
        if cancelled {
            lock.unlock()
            throw CancellationError()
        }
        process = child
        do { try child.run() } catch {
            process = nil
            lock.unlock()
            throw error
        }
        lock.unlock()
        // Output goes to a file, so a verbose child can never deadlock on a full pipe.
        child.waitUntilExit()
        lock.lock()
        process = nil
        let wasCancelled = cancelled
        lock.unlock()
        if wasCancelled { throw CancellationError() }
        guard child.terminationStatus == 0 else {
            let details = (try? String(contentsOf: logURL, encoding: .utf8))?.suffix(1_600) ?? ""
            throw TranscriptionError.message("Whisper завершился с ошибкой \(child.terminationStatus).\n\(details)")
        }
    }
}
