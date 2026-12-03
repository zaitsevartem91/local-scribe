import Foundation

public struct TranscriptSegment: Identifiable, Codable, Equatable, Sendable {
    public var id: UUID
    public var start: Double
    public var end: Double
    public var speakerID: String
    public var text: String
    public init(id: UUID = UUID(), start: Double, end: Double, speakerID: String, text: String) {
        self.id = id; self.start = start; self.end = end; self.speakerID = speakerID; self.text = text
    }
}
public struct WordSpan: Sendable {
    public var start: Double; public var end: Double; public var text: String
    public init(start: Double, end: Double, text: String) { self.start = start; self.end = end; self.text = text }
}
public struct SpeakerTurn: Sendable {
    public var start: Double; public var end: Double; public var speakerID: String
    public init(start: Double, end: Double, speakerID: String) { self.start = start; self.end = end; self.speakerID = speakerID }
}
public enum WhisperWordNormalizer {
    public static func normalize(startMilliseconds: Int, endMilliseconds: Int, text: String, duration: Double) -> WordSpan? {
        guard duration.isFinite, duration > 0 else { return nil }
        let approximateStart = max(0, Double(startMilliseconds) / 1000)
        // Whisper word timestamps are estimates on a 10 ms grid. A final word
        // may start slightly beyond the actual file; keep its text and clamp time.
        guard approximateStart <= duration + 0.5 else { return nil }
        let start = min(duration, approximateStart)
        let end = min(duration, max(start, Double(endMilliseconds) / 1000))
        return WordSpan(start: start, end: end, text: text)
    }
}
public enum SpeakerMapper {
    public static func assign(words: [WordSpan], turns: [SpeakerTurn], offset: Double = 0) -> [TranscriptSegment] {
        let validTurns = turns.filter { $0.start.isFinite && $0.end.isFinite && $0.end >= $0.start }
        var result: [TranscriptSegment] = []
        for word in words.sorted(by: { $0.start < $1.start }) {
            let text = word.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard word.start.isFinite, word.end.isFinite, word.end >= word.start, !text.isEmpty else { continue }
            var speaker = "unknown"
            var bestOverlap = 0.0
            for turn in validTurns {
                let overlap = max(0, min(word.end, turn.end) - max(word.start, turn.start))
                if overlap > bestOverlap { bestOverlap = overlap; speaker = turn.speakerID }
            }
            if bestOverlap == 0 {
                let midpoint = (word.start + word.end) / 2
                if let nearest = validTurns.min(by: { distance(midpoint, $0) < distance(midpoint, $1) }), distance(midpoint, nearest) <= 0.5 {
                    speaker = nearest.speakerID
                }
            }
            let start = max(0, word.start + offset), end = max(0, word.end + offset)
            if let last = result.last, last.speakerID == speaker, start - last.end <= 1.2, end - last.start < 35 {
                let punctuation = ",.!?:;…)]}»".contains(text.first!)
                result[result.count - 1].text += (punctuation ? "" : " ") + text
                result[result.count - 1].end = max(last.end, end)
            } else {
                result.append(TranscriptSegment(start: start, end: end, speakerID: speaker, text: text))
            }
        }
        return result
    }
    private static func distance(_ time: Double, _ turn: SpeakerTurn) -> Double {
        max(turn.start - time, time - turn.end, 0)
    }
}
public enum TranscriptExporter {
    public static func timestamp(_ seconds: Double) -> String {
        let value = Int(min(31_536_000, max(0, seconds.isFinite ? seconds : 0)))
        if value >= 3600 { return String(format: "%02d:%02d:%02d", value / 3600, value / 60 % 60, value % 60) }
        return String(format: "%02d:%02d", value / 60, value % 60)
    }
    public static func text(title: String, date: Date, segments: [TranscriptSegment], names: [String: String], markdown: Bool) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ru_RU")
        formatter.dateStyle = .long; formatter.timeStyle = .short
        var lines = [markdown ? "# \(title)" : title, formatter.string(from: date), ""]
        for segment in segments.sorted(by: { $0.start < $1.start }) {
            let name = names[segment.speakerID] ?? (segment.speakerID == "unknown" ? "Не определён" : segment.speakerID)
            let label = markdown ? "**\(name)**" : name
            lines.append("[\(timestamp(segment.start))] \(label): \(segment.text)")
            if markdown { lines.append("") }
        }
        return lines.joined(separator: "\n") + "\n"
    }
}
