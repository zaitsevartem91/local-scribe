import AppKit
import AVFoundation
import SwiftUI
import LocalScribeCore

@main enum Launcher {
    @MainActor static func main() async {
        let arguments = CommandLine.arguments
        if arguments.contains("--prepare-models") {
            do {
                try await TranscriptionEngine().prepareModels { print($0) }
                guard TranscriptionEngine.modelsReady else { throw AppFailure("Модели загрузились, но проверка файлов не пройдена.") }
                print("MODELS_READY")
            } catch { fputs("\(error.localizedDescription)\n", stderr); exit(1) }
            return
        }
        if let position = arguments.firstIndex(of: "--smoke"), arguments.count > position + 1 {
            do {
                let source = URL(fileURLWithPath: arguments[position + 1])
                let directory = source.deletingLastPathComponent().appendingPathComponent("output", isDirectory: true)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                let audio = try AVAudioFile(forReading: source)
                let capture = CapturedAudio(systemURL: source, microphoneURL: nil, systemOffset: 0, microphoneOffset: 0, duration: Double(audio.length) / audio.processingFormat.sampleRate)
                let segments = try await TranscriptionEngine().transcribe(capture: capture, directory: directory, language: "auto") { print($0) }
                let data = try JSONEncoder().encode(segments)
                try data.write(to: directory.appendingPathComponent("result.json"), options: .atomic)
                for segment in segments { print("[\(TranscriptExporter.timestamp(segment.start))] \(segment.speakerID): \(segment.text)") }
                print("SMOKE_COMPLETE segments=\(segments.count) speakers=\(Set(segments.map(\.speakerID)).count)")
                if segments.isEmpty { exit(2) }
            } catch { fputs("\(error.localizedDescription)\n", stderr); exit(1) }
            return
        }
        LocalScribeApplication.main()
    }
}

@MainActor final class AppDelegate: NSObject, NSApplicationDelegate {
    weak var store: AppStore?
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApplication.shared.setActivationPolicy(.regular)
        NSApplication.shared.activate(ignoringOtherApps: true)
    }
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard store?.isBusy == true else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = store?.isRecording == true ? "Сначала завершите звонок" : "Обработка ещё идёт"
        alert.informativeText = store?.isRecording == true ? "Нажмите «Завершить» в приложении, чтобы сохранить звук и получить расшифровку." : "Дождитесь результата или отмените обработку в приложении."
        alert.addButton(withTitle: "Вернуться в приложение"); alert.runModal()
        return .terminateCancel
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }
}

struct LocalScribeApplication: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var store = AppStore()
    var body: some Scene {
        Window("LocalScribe", id: "main") {
            ContentView(store: store)
                .onAppear { appDelegate.store = store }
                .frame(minWidth: 920, minHeight: 650)
        }
        .defaultSize(width: 1080, height: 740)
        .windowStyle(.hiddenTitleBar)
        .commands {
            CommandGroup(replacing: .newItem) { Button("Новый звонок", action: store.newCall).keyboardShortcut("n").disabled(store.isBusy) }
            CommandGroup(after: .pasteboard) { Button("Копировать расшифровку", action: store.copyTranscript).keyboardShortcut("c", modifiers: [.command, .shift]).disabled(store.selected?.segments.isEmpty != false) }
        }
        MenuBarExtra("LocalScribe", systemImage: store.isRecording ? "record.circle.fill" : "waveform") {
            MenuBarView(store: store)
        }
    }
}

struct MenuBarView: View {
    @ObservedObject var store: AppStore
    @Environment(\.openWindow) private var openWindow
    var body: some View {
        Text(store.isRecording ? "Запись · \(TranscriptExporter.timestamp(store.elapsed))" : "LocalScribe · локальная расшифровка")
        Button("Открыть LocalScribe") { openWindow(id: "main"); NSApp.activate(ignoringOtherApps: true) }
        if store.isRecording { Button("Завершить звонок", action: { store.finishRecording() }) }
        Divider()
        Button("Выход") { NSApplication.shared.terminate(nil) }
    }
}
