import AVFoundation
import CoreMedia
import Foundation
import ScreenCaptureKit

/// File time zero plus its offset is time on the shared recording timeline.
/// Missing tracks have a nil URL and an offset of zero.
struct CapturedAudio: Codable, Sendable {
    let systemURL: URL?
    let microphoneURL: URL?
    let systemOffset: TimeInterval
    let microphoneOffset: TimeInterval
    let duration: TimeInterval
}

private enum CaptureError: LocalizedError {
    case message(String)

    var errorDescription: String? {
        switch self {
        case .message(let text): return text
        }
    }
}

@MainActor
final class CaptureService: NSObject {
    /// Levels are ordered (microphone, system), in the range 0...1.
    var onLevel: ((Float, Float) -> Void)?
    var onError: ((String) -> Void)?
    private(set) var lastWarning: String?

    private enum State { case idle, starting, recording, stopping }
    private var state: State = .idle
    private var stream: SCStream?
    private var output: AudioCaptureOutput?
    private var generation = UUID()

    static var microphoneSettingsURL: URL {
        URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!
    }

    static var screenRecordingSettingsURL: URL {
        URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!
    }

    func start(directory: URL) async throws {
        guard state == .idle else {
            throw CaptureError.message("Запись уже запускается или идёт.")
        }
        state = .starting
        lastWarning = nil
        let currentGeneration = UUID()
        generation = currentGeneration

        do {
            switch AVCaptureDevice.authorizationStatus(for: .audio) {
            case .authorized: break
            case .notDetermined:
                guard await AVCaptureDevice.requestAccess(for: .audio) else {
                    throw CaptureError.message("Доступ к микрофону запрещён. Разрешите его для LocalScribe: Системные настройки → Конфиденциальность и безопасность → Микрофон.")
                }
            default:
                throw CaptureError.message("Микрофон недоступен. Разрешите доступ для LocalScribe: Системные настройки → Конфиденциальность и безопасность → Микрофон.")
            }
            try Task.checkCancellation()
            // This call is intentionally inside Start: macOS may request Screen &
            // System Audio Recording permission. No permission is requested at launch.
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            guard let display = content.displays.first else {
                throw CaptureError.message("Не найден экран для записи системного звука.")
            }
            try Task.checkCancellation()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let systemURL = directory.appendingPathComponent("system.caf")
            let microphoneURL = directory.appendingPathComponent("microphone.caf")
            guard !FileManager.default.fileExists(atPath: systemURL.path),
                  !FileManager.default.fileExists(atPath: microphoneURL.path) else {
                throw CaptureError.message("В этой папке уже есть аудиозапись. Выберите пустую папку для новой записи.")
            }

            let configuration = SCStreamConfiguration()
            configuration.width = 2
            configuration.height = 2
            configuration.minimumFrameInterval = CMTime(value: 1, timescale: 1)
            configuration.queueDepth = 3
            configuration.showsCursor = false
            configuration.capturesAudio = true
            configuration.excludesCurrentProcessAudio = true
            configuration.sampleRate = 48_000
            configuration.channelCount = 2
            configuration.captureMicrophone = true
            // Only audio outputs are attached; no screen frames or video files are saved.
            let filter = SCContentFilter(display: display, excludingWindows: [])
            let sink = AudioCaptureOutput(systemURL: systemURL, microphoneURL: microphoneURL, levelHandler: { [weak self] system, microphone in
                Task { @MainActor [weak self] in
                    guard let self, self.generation == currentGeneration,
                          self.state == .recording else { return }
                    self.onLevel?(microphone, system)
                }
            }, errorHandler: { [weak self] message in
                Task { @MainActor [weak self] in
                    guard let self, self.generation == currentGeneration,
                          self.state == .recording || self.state == .starting else { return }
                    self.onError?(message)
                }
            })
            let capture = SCStream(filter: filter, configuration: configuration, delegate: sink)
            try capture.addStreamOutput(sink, type: .audio, sampleHandlerQueue: sink.queue)
            try capture.addStreamOutput(sink, type: .microphone, sampleHandlerQueue: sink.queue)
            stream = capture
            output = sink
            try await capture.startCapture()
            try await sink.checkForFailure()
            try Task.checkCancellation()
            state = .recording
        } catch {
            if let capture = stream {
                try? await capture.stopCapture()
            }
            if let sink = output {
                _ = try? await sink.finish(stoppedAt: Self.hostTime())
            }
            stream = nil
            output = nil
            state = .idle
            generation = UUID()
            throw error
        }
    }

    func stop() async throws -> CapturedAudio {
        guard state == .recording, let capture = stream, let sink = output else {
            throw CaptureError.message("Нет активной записи для остановки.")
        }
        state = .stopping
        let stoppedAt = Self.hostTime()
        var stopError: Error?
        do {
            try await capture.stopCapture()
        } catch {
            stopError = error
        }
        // Remove the producers before enqueuing the barrier that closes both files.
        try? capture.removeStreamOutput(sink, type: .audio)
        try? capture.removeStreamOutput(sink, type: .microphone)
        defer {
            stream = nil
            output = nil
            state = .idle
            generation = UUID()
            onLevel?(0, 0)
        }
        let result = try await sink.finish(stoppedAt: stoppedAt)
        let warnings = [result.warning, stopError?.localizedDescription].compactMap { $0 }
        if !warnings.isEmpty {
            let warning = Array(Set(warnings)).sorted().joined(separator: " ")
            lastWarning = warning
            onError?(warning)
        }
        return result.audio
    }

    private static func hostTime() -> TimeInterval {
        CMTimeGetSeconds(CMClockGetTime(CMClockGetHostTimeClock()))
    }
}

private struct FinishedCapture: Sendable {
    let audio: CapturedAudio
    let warning: String?
}

/// All mutable audio state and disk I/O are confined to this serial queue.
/// ScreenCaptureKit's delegate may use another queue, so failures are enqueued too.
private final class AudioCaptureOutput: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    let queue = DispatchQueue(label: "LocalScribe.audio-capture", qos: .userInitiated)
    private let levelHandler: (Float, Float) -> Void
    private let errorHandler: (String) -> Void

    private let startedAt = CMTimeGetSeconds(CMClockGetTime(CMClockGetHostTimeClock()))
    private let system: AudioTrackWriter
    private let microphone: AudioTrackWriter
    private var firstError: Error?
    private var finished = false
    private var lastMeterTime: TimeInterval = 0
    private var lastSystemTime: TimeInterval = 0
    private var lastMicrophoneTime: TimeInterval = 0
    private var systemLevel: Float = 0
    private var microphoneLevel: Float = 0

    init(systemURL: URL, microphoneURL: URL,
         levelHandler: @escaping (Float, Float) -> Void,
         errorHandler: @escaping (String) -> Void) {
        system = AudioTrackWriter(url: systemURL, name: "Системный звук")
        microphone = AudioTrackWriter(url: microphoneURL, name: "Микрофон")
        self.levelHandler = levelHandler
        self.errorHandler = errorHandler
        super.init()
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard !finished, firstError == nil,
              type == .audio || type == .microphone,
              CMSampleBufferIsValid(sampleBuffer),
              CMSampleBufferDataIsReady(sampleBuffer),
              CMSampleBufferGetNumSamples(sampleBuffer) > 0 else { return }
        do {
            let timestamp = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            guard timestamp.isValid, !timestamp.isIndefinite else {
                throw CaptureError.message("Получена некорректная временная метка аудио. Остановите запись и начните новую.")
            }
            let hostTimestamp: CMTime
            if let clock = stream.synchronizationClock {
                hostTimestamp = CMSyncConvertTime(timestamp, from: clock, to: CMClockGetHostTimeClock())
            } else {
                // ScreenCaptureKit normally supplies a synchronization clock. Its
                // host-clock timestamps are usable without it only if plausible.
                hostTimestamp = timestamp
            }
            let seconds = CMTimeGetSeconds(hostTimestamp)
            let now = CMTimeGetSeconds(CMClockGetTime(CMClockGetHostTimeClock()))
            guard seconds.isFinite, seconds >= startedAt - 5, seconds <= now + 5 else {
                throw CaptureError.message("Нарушена синхронизация аудио. Остановите запись и начните новую.")
            }
            if type == .audio {
                systemLevel = try system.append(sampleBuffer, at: seconds)
                lastSystemTime = now
            } else {
                microphoneLevel = try microphone.append(sampleBuffer, at: seconds)
                lastMicrophoneTime = now
            }
            if now - lastMeterTime >= 0.1 {
                lastMeterTime = now
                levelHandler(now - lastSystemTime < 0.5 ? systemLevel : 0,
                              now - lastMicrophoneTime < 0.5 ? microphoneLevel : 0)
            }
        } catch {
            record(error)
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        queue.async { [weak self] in self?.record(error) }
    }

    private func record(_ error: Error) {
        guard !finished, firstError == nil else { return }
        firstError = error
        errorHandler(error.localizedDescription)
    }

    func checkForFailure() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                if let error = self.firstError {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume(returning: ())
                }
            }
        }
    }

    func finish(stoppedAt: TimeInterval) async throws -> FinishedCapture {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                self.finished = true
                self.system.close()
                self.microphone.close()
                var warnings = self.firstError.map { [$0.localizedDescription] } ?? []
                var validSystem = false
                var validMicrophone = false
                do { validSystem = try self.system.validateFile() }
                catch { warnings.append(error.localizedDescription) }
                do { validMicrophone = try self.microphone.validateFile() }
                catch { warnings.append(error.localizedDescription) }
                guard validSystem || validMicrophone else {
                    let error = self.firstError ?? CaptureError.message(warnings.isEmpty
                        ? "Не удалось записать звук. Проверьте разрешения и микрофон, затем повторите запись."
                        : warnings.joined(separator: " "))
                    continuation.resume(throwing: error)
                    return
                }
                if !validSystem {
                    warnings.append("Системный звук не записан. Запись микрофона сохранена.")
                }
                if !validMicrophone {
                    warnings.append("Звук с микрофона не записан. Запись системного звука сохранена.")
                }
                // Include any preroll shared by both tracks, without shifting one
                // independently. Leading silence is represented by the offsets.
                let origin = min(self.startedAt,
                                 self.system.firstTimestamp ?? self.startedAt,
                                 self.microphone.firstTimestamp ?? self.startedAt)
                let end = max(stoppedAt, self.system.endTimestamp ?? stoppedAt,
                              self.microphone.endTimestamp ?? stoppedAt)
                let audio = CapturedAudio(
                    systemURL: validSystem ? self.system.url : nil,
                    microphoneURL: validMicrophone ? self.microphone.url : nil,
                    systemOffset: validSystem ? self.system.firstTimestamp.map { max(0, $0 - origin) } ?? 0 : 0,
                    microphoneOffset: validMicrophone ? self.microphone.firstTimestamp.map { max(0, $0 - origin) } ?? 0 : 0,
                    duration: max(0, end - origin))
                continuation.resume(returning: FinishedCapture(audio: audio,
                    warning: warnings.isEmpty ? nil : warnings.joined(separator: " ")))
            }
        }
    }
}

/// Each file is mono Float32 PCM at the track's native rate. Timestamp gaps are
/// written as silence, and overlapping samples are trimmed instead of duplicated.
private final class AudioTrackWriter {
    let url: URL
    let name: String
    private(set) var firstTimestamp: TimeInterval?
    private var file: AVAudioFile?
    private var format: AVAudioFormat?
    private var converter: AVAudioConverter?
    private var writtenFrames: AVAudioFramePosition = 0
    private var audioFramesWritten: AVAudioFramePosition = 0

    var endTimestamp: TimeInterval? {
        guard let firstTimestamp, let format else { return nil }
        return firstTimestamp + Double(writtenFrames) / format.sampleRate
    }

    init(url: URL, name: String) {
        self.url = url
        self.name = name
    }

    func append(_ sample: CMSampleBuffer, at timestamp: TimeInterval) throws -> Float {
        guard let description = CMSampleBufferGetFormatDescription(sample) else {
            throw CaptureError.message("\(name): неподдерживаемый формат аудио.")
        }
        let inputFormat = AVAudioFormat(cmAudioFormatDescription: description)
        let count = CMSampleBufferGetNumSamples(sample)
        guard count > 0, count <= Int(Int32.max), inputFormat.sampleRate > 0,
              inputFormat.channelCount > 0,
              let input = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: AVAudioFrameCount(count)) else {
            throw CaptureError.message("\(name): получены некорректные аудиоданные.")
        }
        input.frameLength = AVAudioFrameCount(count)
        let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(sample, at: 0, frameCount: Int32(count), into: input.mutableAudioBufferList)
        guard status == noErr else {
            throw CaptureError.message("Не удалось прочитать аудиоданные: \(name.lowercased()) (код \(status)).")
        }
        if format == nil {
            guard let mono = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                           sampleRate: inputFormat.sampleRate,
                                           channels: 1, interleaved: false) else {
                throw CaptureError.message("Не удалось настроить формат записи: \(name.lowercased()).")
            }
            format = mono
            file = try AVAudioFile(forWriting: url, settings: mono.settings,
                                   commonFormat: .pcmFormatFloat32, interleaved: false)
            firstTimestamp = timestamp
        }
        guard let format, let file, let firstTimestamp else {
            throw CaptureError.message("Не удалось открыть файл записи: \(name.lowercased()).")
        }
        guard inputFormat.sampleRate == format.sampleRate else {
            throw CaptureError.message("Изменилась частота аудио: \(name.lowercased()). Начните новую запись и не переключайте аудиоустройство во время записи.")
        }
        if converter?.inputFormat != inputFormat {
            converter = AVAudioConverter(from: inputFormat, to: format)
            converter?.downmix = true
        }
        guard let converter,
              let pcm = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: input.frameLength) else {
            throw CaptureError.message("Не удалось преобразовать аудио для записи: \(name.lowercased()).")
        }
        try converter.convert(to: pcm, from: input)
        guard let samples = pcm.floatChannelData?[0] else {
            throw CaptureError.message("Не удалось прочитать преобразованное аудио: \(name.lowercased()).")
        }
        let intendedFrame = (timestamp - firstTimestamp) * format.sampleRate
        guard intendedFrame.isFinite, intendedFrame >= -format.sampleRate,
              intendedFrame < Double(Int64.max) else {
            throw CaptureError.message("Нарушена последовательность временных меток: \(name.lowercased()).")
        }
        let destination = AVAudioFramePosition(intendedFrame.rounded())
        let gap = destination - writtenFrames
        // One frame of rounding error is harmless; larger discontinuities must
        // remain present so that the two transcripts share the same timeline.
        if gap > 1 { try writeSilence(frames: gap, format: format, file: file) }
        let overlap = gap < -1 ? min(Int64(pcm.frameLength), -gap) : 0
        let available = Int(pcm.frameLength) - Int(overlap)
        guard available > 0 else { return 0 }
        if overlap > 0 {
            memmove(samples, samples.advanced(by: Int(overlap)), available * MemoryLayout<Float>.stride)
            pcm.frameLength = AVAudioFrameCount(available)
        }
        var sum: Float = 0
        for index in 0..<available { sum += samples[index] * samples[index] }
        try file.write(from: pcm)
        writtenFrames += Int64(pcm.frameLength)
        audioFramesWritten += Int64(pcm.frameLength)
        return min(1, sqrt(sum / Float(available)))
    }

    private func writeSilence(frames: Int64, format: AVAudioFormat, file: AVAudioFile) throws {
        guard let silence = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8_192),
              let samples = silence.floatChannelData?[0] else {
            throw CaptureError.message("Не удалось сохранить паузу в записи: \(name.lowercased()).")
        }
        memset(samples, 0, Int(silence.frameCapacity) * MemoryLayout<Float>.stride)
        var remaining = frames
        while remaining > 0 {
            silence.frameLength = AVAudioFrameCount(min(remaining, Int64(silence.frameCapacity)))
            try file.write(from: silence)
            writtenFrames += Int64(silence.frameLength)
            remaining -= Int64(silence.frameLength)
        }
    }

    func close() {
        // Releasing AVAudioFile finalizes the CAF header before the caller reads it.
        file = nil
        converter = nil
    }

    func validateFile() throws -> Bool {
        guard audioFramesWritten > 0 else { return false }
        let readable = try AVAudioFile(forReading: url)
        guard readable.length > 0 else {
            throw CaptureError.message("В файле нет доступных аудиоданных: \(name.lowercased()).")
        }
        return true
    }
}
