import AppKit
import Combine
import Foundation
import LocalScribeCore
import UniformTypeIdentifiers

struct CallSession: Identifiable, Codable {
    var id = UUID()
    var title: String
    var createdAt = Date()
    var duration: TimeInterval = 0
    var segments: [TranscriptSegment] = []
    var speakerNames: [String: String] = [:]
    var capture: CapturedAudio?
    var note: String?
}

@MainActor final class AppStore: ObservableObject {
    enum Phase { case idle, preparing, starting, recording, stopping, transcribing }
    @Published var sessions: [CallSession] = []
    @Published var selectedID: UUID?
    @Published var phase: Phase = .idle
    @Published var status = "Готов к звонку"
    @Published var errorMessage: String?
    @Published var modelsReady = TranscriptionEngine.modelsReady
    @Published var elapsed: TimeInterval = 0
    @Published var microphoneLevel: Float = 0
    @Published var systemLevel: Float = 0
    @Published var language = UserDefaults.standard.string(forKey: "language") ?? "ru" {
        didSet { UserDefaults.standard.set(language, forKey: "language") }
    }
    private let captureService = CaptureService()
    private let engine = TranscriptionEngine()
    private var operation: Task<Void, Never>?
    private var timer: Timer?
    private var recordingID: UUID?
    private var startDate: Date?
    static let dataURL: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("LocalScribe", isDirectory: true)
    static var sessionsURL: URL { dataURL.appendingPathComponent("Sessions", isDirectory: true) }
    var isBusy: Bool { phase != .idle }
    var isRecording: Bool { phase == .recording }
    var selected: CallSession? { sessions.first { $0.id == selectedID } }
    var canCancel: Bool { phase == .preparing || phase == .transcribing }

    init() {
        do {
            try FileManager.default.createDirectory(at: Self.sessionsURL, withIntermediateDirectories: true)
            let files = try FileManager.default.contentsOfDirectory(at: Self.sessionsURL, includingPropertiesForKeys: nil)
            var unreadable = 0
            for directory in files {
                let manifest = directory.appendingPathComponent("session.json")
                guard FileManager.default.fileExists(atPath: manifest.path) else { continue }
                do {
                    var session = try JSONDecoder().decode(CallSession.self, from: Data(contentsOf: manifest))
                    if session.capture == nil {
                        let hasAudio = ["system.caf", "microphone.caf"].contains {
                            FileManager.default.fileExists(atPath: directory.appendingPathComponent($0).path)
                        }
                        session.note = hasAudio
                            ? "Запись прервалась до завершения. Исходные аудиофайлы сохранены; автоматическая расшифровка этой незавершённой сессии недоступна. Откройте папку файлов."
                            : "Запись не была начата. Создайте новый звонок и проверьте разрешения macOS."
                    }
                    sessions.append(session)
                }
                catch { unreadable += 1 }
            }
            sessions.sort { $0.createdAt > $1.createdAt }
            if unreadable > 0 { errorMessage = "Не удалось прочитать некоторые сохранённые звонки. Файлы остались в папке приложения." }
        } catch { errorMessage = "Не удалось открыть историю: \(error.localizedDescription)" }
        captureService.onLevel = { [weak self] mic, system in
            self?.microphoneLevel = mic; self?.systemLevel = system
        }
        captureService.onError = { [weak self] message in
            guard let self, self.phase == .recording else { return }
            self.finishRecording(captureWarning: message)
        }
    }

    func directory(for id: UUID) -> URL { Self.sessionsURL.appendingPathComponent(id.uuidString, isDirectory: true) }
    private func persist(_ session: CallSession) throws {
        let folder = directory(for: session.id)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(session).write(to: folder.appendingPathComponent("session.json"), options: .atomic)
    }
    private func save(_ session: CallSession) throws {
        try persist(session)
        if let index = sessions.firstIndex(where: { $0.id == session.id }) { sessions[index] = session }
        else { sessions.insert(session, at: 0) }
    }
    private func progress(_ message: String) { status = message }

    func prepareModels() {
        guard !isBusy else { return }
        phase = .preparing; errorMessage = nil; status = "Подготовка локальных моделей…"
        operation = Task { [weak self] in
            guard let self else { return }
            defer { self.phase = .idle; self.operation = nil; self.modelsReady = TranscriptionEngine.modelsReady }
            do {
                try await self.engine.prepareModels { [weak self] message in Task { @MainActor in self?.progress(message) } }
                try Task.checkCancellation()
                self.status = "Модели готовы. Можно работать без интернета."
            } catch is CancellationError { self.status = "Загрузка остановлена. Можно повторить." }
            catch { self.errorMessage = error.localizedDescription; self.status = "Подготовка не завершена" }
        }
    }

    func startRecording() {
        guard !isBusy else { return }
        guard modelsReady else { prepareModels(); return }
        phase = .starting; errorMessage = nil; status = "Подключаю микрофон и звук Mac…"
        operation = Task { [weak self] in
            guard let self else { return }
            let formatter = DateFormatter(); formatter.locale = Locale(identifier: "ru_RU"); formatter.dateFormat = "d MMM, HH:mm"
            let session = CallSession(title: "Звонок · \(formatter.string(from: Date()))")
            do {
                try self.persist(session)
                try await self.captureService.start(directory: self.directory(for: session.id))
                try self.save(session)
                self.selectedID = session.id; self.recordingID = session.id
                self.elapsed = 0; self.startDate = Date(); self.phase = .recording
                self.status = "Звонок записывается локально"
                self.timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
                    Task { @MainActor in
                        guard let self, let start = self.startDate else { return }
                        self.elapsed = Date().timeIntervalSince(start)
                    }
                }
            } catch {
                _ = try? await self.captureService.stop()
                self.phase = .idle; self.status = "Не удалось начать запись"
                self.errorMessage = error.localizedDescription
            }
            self.operation = nil
        }
    }

    func finishRecording(captureWarning: String? = nil) {
        guard phase == .recording, let id = recordingID else { return }
        phase = .stopping; status = "Сохраняю звук…"; timer?.invalidate(); timer = nil
        operation = Task { [weak self] in
            guard let self else { return }
            do {
                let captured = try await self.captureService.stop()
                let warning = captureWarning ?? self.captureService.lastWarning
                guard var session = self.sessions.first(where: { $0.id == id }) else { throw AppFailure("Не найдена текущая сессия.") }
                session.capture = captured; session.duration = captured.duration; session.note = warning
                try self.save(session)
                self.recordingID = nil; self.microphoneLevel = 0; self.systemLevel = 0
                try await self.process(session)
                if let warning { self.errorMessage = "Запись прервалась: \(warning). Доступная часть сохранена." }
            } catch is CancellationError { self.status = "Обработка отменена. Запись сохранена." }
            catch { self.errorMessage = error.localizedDescription; self.status = "Обработка не завершена. Аудио осталось на Mac." }
            self.phase = .idle; self.operation = nil; self.recordingID = nil
        }
    }

    func retrySelected() {
        guard !isBusy, let session = selected, session.capture != nil else { return }
        if !session.segments.isEmpty {
            let alert = NSAlert()
            alert.messageText = "Распознать звонок заново?"
            alert.informativeText = "Текст и метки голосов будут заменены после успешной обработки. Имена собеседников нужно будет задать заново."
            alert.addButton(withTitle: "Отмена"); alert.addButton(withTitle: "Распознать")
            guard alert.runModal() == .alertSecondButtonReturn else { return }
        }
        errorMessage = nil; phase = .transcribing
        operation = Task { [weak self] in
            guard let self else { return }
            do { try await self.process(session) }
            catch is CancellationError { self.status = "Обработка отменена. Запись сохранена." }
            catch { self.errorMessage = error.localizedDescription; self.status = "Не удалось обработать запись" }
            self.phase = .idle; self.operation = nil
        }
    }

    private func process(_ session: CallSession) async throws {
        guard let captured = session.capture else { return }
        phase = .transcribing; status = "Распознаю речь на этом Mac…"
        let segments = try await engine.transcribe(capture: captured, directory: directory(for: session.id), language: language) { [weak self] message in
            Task { @MainActor in self?.progress(message) }
        }
        try Task.checkCancellation()
        var updated = sessions.first(where: { $0.id == session.id }) ?? session
        updated.segments = segments
        // Cluster IDs are local to a diarization run, not stable voice identities.
        updated.speakerNames = updated.speakerNames.filter { $0.key == "me" || $0.key == "unknown" }
        let ids = segments.sorted(by: { $0.start < $1.start }).map(\.speakerID).reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
        var next = 1
        for id in ids where id != "unknown" {
            updated.speakerNames[id] = updated.speakerNames[id] ?? "Спикер \(next)\(id == "me" ? " · Я" : "")"
            next += 1
        }
        updated.speakerNames["unknown"] = updated.speakerNames["unknown"] ?? "Не определён"
        try save(updated)
        status = segments.isEmpty ? "Речь не обнаружена. Проверьте уровни звука и разрешения." : "Расшифровка готова · всё осталось на Mac"
        if segments.isEmpty { updated.note = "Речь не обнаружена. Проверьте микрофон и разрешение на запись системного звука."; try save(updated) }
    }

    func cancel() { operation?.cancel(); status = "Отмена · ожидаю завершения текущего этапа…" }
    func newCall() { guard !isBusy else { return }; selectedID = nil; status = "Готов к звонку" }
    func renameSpeaker(_ id: String, name: String) {
        guard var session = selected else { return }
        let clean = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80))
        guard !clean.isEmpty else { return }
        session.speakerNames[id] = clean
        do { try save(session) } catch { errorMessage = error.localizedDescription }
    }
    func changeSpeaker(segmentID: UUID, speakerID: String) {
        guard !isBusy else { return }
        guard var session = selected, let index = session.segments.firstIndex(where: { $0.id == segmentID }) else { return }
        session.segments[index].speakerID = speakerID
        do { try save(session) } catch { errorMessage = error.localizedDescription }
    }
    func addSpeaker(segmentID: UUID) {
        guard !isBusy, var session = selected, let index = session.segments.firstIndex(where: { $0.id == segmentID }) else { return }
        let id = "manual-\(UUID().uuidString)"
        session.speakerNames[id] = "Новый участник"
        session.segments[index].speakerID = id
        do { try save(session) } catch { errorMessage = error.localizedDescription }
    }
    func renameSession(_ title: String) {
        guard var session = selected else { return }
        let clean = String(title.trimmingCharacters(in: .whitespacesAndNewlines).prefix(160))
        guard !clean.isEmpty else { return }
        session.title = clean
        do { try save(session) } catch { errorMessage = error.localizedDescription }
    }
    func copyTranscript() {
        guard let session = selected else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(TranscriptExporter.text(title: session.title, date: session.createdAt, segments: session.segments, names: session.speakerNames, markdown: false), forType: .string)
        status = "Текст скопирован"
    }
    func exportTranscript(markdown: Bool) {
        guard let session = selected else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = markdown ? [UTType(filenameExtension: "md") ?? .plainText] : [.plainText]
        panel.nameFieldStringValue = session.title.replacingOccurrences(of: "/", with: "-") + (markdown ? ".md" : ".txt")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try TranscriptExporter.text(title: session.title, date: session.createdAt, segments: session.segments, names: session.speakerNames, markdown: markdown).write(to: url, atomically: true, encoding: .utf8)
            status = "Файл сохранён"
        } catch { errorMessage = error.localizedDescription }
    }
    func showFiles() {
        let url = selected.map { directory(for: $0.id) } ?? Self.dataURL
        NSWorkspace.shared.open(url)
    }
    func deleteSelected() {
        guard !isBusy, let session = selected else { return }
        let alert = NSAlert(); alert.messageText = "Удалить этот звонок?"
        alert.informativeText = "Аудио и расшифровка будут перемещены в Корзину."
        alert.addButton(withTitle: "Отмена"); alert.addButton(withTitle: "В Корзину")
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        do {
            try FileManager.default.trashItem(at: directory(for: session.id), resultingItemURL: nil)
            sessions.removeAll { $0.id == session.id }; selectedID = nil
        } catch { errorMessage = error.localizedDescription }
    }
}
struct AppFailure: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}
