import AVFoundation
import Foundation

/// A bounded-memory conversion. Original recordings are never loaded as one giant buffer.
struct PreparedAudio: Sendable {
    let url: URL
    let duration: Double
    let audibleWindows: [Bool]

    var isSilent: Bool { duration < 0.25 || !audibleWindows.contains(true) }

    func isAudible(from start: Double, to end: Double) -> Bool {
        guard !audibleWindows.isEmpty else { return false }
        let lower = max(0, min(audibleWindows.count - 1, Int(max(0, start - 0.15) / 0.05)))
        let upper = max(lower, min(audibleWindows.count - 1, Int(max(0, end + 0.15) / 0.05)))
        return audibleWindows[lower...upper].contains(true)
    }
}

enum AudioPreprocessor {
    static func convert(source: URL, destination: URL) throws -> PreparedAudio {
        let sourceFile = try AVAudioFile(forReading: source)
        let inputFormat = sourceFile.processingFormat
        guard inputFormat.sampleRate > 0, inputFormat.channelCount > 0,
              let outputFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32,
                                              sampleRate: 16_000, channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: inputFormat, to: outputFormat),
              let output = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: 16_000) else {
            throw TranscriptionError.message("Не удалось преобразовать аудиодорожку в формат для распознавания.")
        }
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: 16_000,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false
        ]
        let outputFile = try AVAudioFile(forWriting: destination, settings: settings,
                                        commonFormat: .pcmFormatFloat32, interleaved: false)
        var readError: Error?
        var totalFrames: Int64 = 0
        var windowFrames = 0
        var windowSquares: Double = 0
        var windowPeak: Float = 0
        var audibleWindows: [Bool] = []
        var stalledConversions = 0

        func finishWindow() {
            guard windowFrames > 0 else { return }
            // This only rejects near-digital silence. Silero performs actual speech detection.
            let rms = sqrt(windowSquares / Double(windowFrames))
            audibleWindows.append(rms > 0.0005 && windowPeak > 0.001)
            windowFrames = 0
            windowSquares = 0
            windowPeak = 0
        }

        while true {
            try Task.checkCancellation()
            output.frameLength = 0
            var conversionError: NSError?
            let status = converter.convert(to: output, error: &conversionError) { requested, state in
                if sourceFile.framePosition >= sourceFile.length {
                    state.pointee = .endOfStream
                    return nil
                }
                guard let input = AVAudioPCMBuffer(pcmFormat: inputFormat,
                                                   frameCapacity: max(1, requested)) else {
                    readError = TranscriptionError.message("Недостаточно памяти для чтения аудио.")
                    state.pointee = .endOfStream
                    return nil
                }
                do {
                    try sourceFile.read(into: input, frameCount: requested)
                    state.pointee = input.frameLength > 0 ? .haveData : .endOfStream
                    return input.frameLength > 0 ? input : nil
                } catch {
                    readError = error
                    state.pointee = .endOfStream
                    return nil
                }
            }
            if let readError { throw readError }
            if let conversionError { throw conversionError }
            if status == .error {
                throw TranscriptionError.message("Ошибка преобразования аудиодорожки.")
            }
            if output.frameLength > 0 {
                try outputFile.write(from: output)
                totalFrames += Int64(output.frameLength)
                if let samples = output.floatChannelData?[0] {
                    for index in 0..<Int(output.frameLength) {
                        let sample = samples[index].isFinite ? samples[index] : 0
                        windowSquares += Double(sample) * Double(sample)
                        windowPeak = max(windowPeak, abs(sample))
                        windowFrames += 1
                        if windowFrames == 800 { finishWindow() }
                    }
                }
                stalledConversions = 0
            } else {
                stalledConversions += 1
            }
            if status == .endOfStream { break }
            if stalledConversions > 8 {
                throw TranscriptionError.message("Чтение аудиодорожки остановилось до конца файла.")
            }
        }
        finishWindow()
        return PreparedAudio(url: destination, duration: Double(totalFrames) / 16_000,
                             audibleWindows: audibleWindows)
    }
}
