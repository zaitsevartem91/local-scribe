import AppKit
import SwiftUI
import LocalScribeCore

private let ink = Color(red: 0.12, green: 0.22, blue: 0.25)
private let accent = Color(red: 0.12, green: 0.46, blue: 0.43)
private let speakerColors: [Color] = [.teal, .indigo, .orange, .purple, .blue, .pink]

struct ContentView: View {
    @ObservedObject var store: AppStore
    @State private var showSpeakers = false
    @State private var showAbout = false
    @State private var editedTitle = ""
    @State private var showRename = false
    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Divider()
            VStack(spacing: 0) {
                header
                Divider().opacity(0.5)
                if store.isRecording {
                    recordingView
                } else if let session = store.selected, !session.segments.isEmpty {
                    transcriptView(session)
                } else {
                    welcomeView
                }
                footer
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(nsColor: .textBackgroundColor))
        }
        .tint(accent)
        .alert("Не удалось завершить действие", isPresented: Binding(get: { store.errorMessage != nil }, set: { if !$0 { store.errorMessage = nil } })) {
            Button("Открыть настройки доступа") {
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") { NSWorkspace.shared.open(url) }
            }
            Button("Понятно", role: .cancel) { store.errorMessage = nil }
        } message: { Text(store.errorMessage ?? "") }
        .sheet(isPresented: $showSpeakers) { SpeakerSheet(store: store) }
        .sheet(isPresented: $showAbout) { aboutView }
        .alert("Название звонка", isPresented: $showRename) {
            TextField("Название", text: $editedTitle)
            Button("Сохранить") { store.renameSession(editedTitle) }
            Button("Отмена", role: .cancel) {}
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "waveform").font(.title2.weight(.semibold)).foregroundStyle(accent)
                    .frame(width: 36, height: 36).background(accent.opacity(0.1), in: RoundedRectangle(cornerRadius: 11))
                VStack(alignment: .leading, spacing: 1) {
                    Text("LocalScribe").font(.system(size: 17, weight: .semibold))
                    Text("Слова остаются с вами").font(.system(size: 10)).foregroundStyle(.secondary)
                }
            }.padding(.top, 36).padding(.horizontal, 22).padding(.bottom, 28)
            Button(action: store.newCall) { Label("Новый звонок", systemImage: "plus").frame(maxWidth: .infinity).padding(.vertical, 7) }
                .buttonStyle(.borderedProminent).controlSize(.large).disabled(store.isBusy)
                .padding(.horizontal, 18)
            HStack { Text("ИСТОРИЯ").font(.system(size: 10, weight: .semibold)).tracking(1.4); Spacer(); Text("\(store.sessions.count)").font(.caption) }
                .foregroundStyle(.secondary).padding(.horizontal, 22).padding(.top, 28).padding(.bottom, 12)
            ScrollView {
                LazyVStack(spacing: 4) {
                    ForEach(store.sessions) { session in
                        Button { if !store.isBusy { store.selectedID = session.id } } label: {
                            VStack(alignment: .leading, spacing: 6) {
                                Text(session.title).font(.system(size: 12, weight: .medium)).lineLimit(1)
                                HStack(spacing: 5) {
                                    Image(systemName: session.segments.isEmpty ? "waveform" : "text.alignleft")
                                    Text(session.duration > 0 ? TranscriptExporter.timestamp(session.duration) : "Новый звонок")
                                    Spacer()
                                    if !session.segments.isEmpty { Text("\(Set(session.segments.map(\.speakerID).filter { $0 != "unknown" }).count) гол.") }
                                }.font(.system(size: 10)).foregroundStyle(.secondary)
                            }.padding(12).frame(maxWidth: .infinity, alignment: .leading)
                                .background(store.selectedID == session.id ? accent.opacity(0.1) : Color.clear, in: RoundedRectangle(cornerRadius: 10))
                                .contentShape(Rectangle())
                        }.buttonStyle(.plain)
                    }
                }.padding(.horizontal, 10)
                if store.sessions.isEmpty { Text("Здесь появятся\nваши разговоры").font(.system(size: 12)).foregroundStyle(.tertiary).multilineTextAlignment(.center).padding(.top, 36) }
            }
            Spacer(minLength: 0)
            Button { showAbout = true } label: {
                HStack(spacing: 7) { Image(systemName: "lock.shield"); Text("Только на этом Mac"); Spacer(); Image(systemName: "info.circle") }.font(.system(size: 11)).foregroundStyle(.secondary)
            }.buttonStyle(.plain).padding(20)
        }
        .frame(width: 240)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private var header: some View {
        HStack {
            VStack(alignment: .leading, spacing: 4) {
                Text(store.selected?.title ?? "Новый разговор").font(.system(size: 19, weight: .semibold))
                Text(store.selected.map { $0.createdAt.formatted(date: .abbreviated, time: .shortened) } ?? "Звонок → текст → отдельные голоса")
                    .font(.system(size: 11)).foregroundStyle(.secondary)
            }
            Spacer()
            if store.selected != nil && !store.isBusy {
                Menu {
                    Button("Переименовать") { editedTitle = store.selected?.title ?? ""; showRename = true }
                    Button("Показать файлы", action: store.showFiles)
                    if store.selected?.capture != nil { Button("Распознать заново", action: store.retrySelected) }
                    Divider()
                    Button("Удалить звонок…", role: .destructive, action: store.deleteSelected)
                } label: { Image(systemName: "ellipsis").frame(width: 24, height: 24) }.menuStyle(.borderlessButton).frame(width: 30)
            }
            HStack(spacing: 6) {
                Circle().fill(store.modelsReady ? accent : Color.orange).frame(width: 6, height: 6)
                Text(store.modelsReady ? "Модели на Mac" : "Нужны модели").font(.system(size: 10, weight: .medium))
            }.padding(.horizontal, 11).padding(.vertical, 7).background(accent.opacity(0.07), in: Capsule())
        }.padding(.horizontal, 30).padding(.top, 34).padding(.bottom, 20)
    }

    private var welcomeView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                Spacer().frame(height: 18)
                Image(systemName: "quote.bubble.fill").font(.system(size: 30)).foregroundStyle(accent)
                    .frame(width: 68, height: 68).background(accent.opacity(0.08), in: RoundedRectangle(cornerRadius: 21))
                VStack(alignment: .leading, spacing: 12) {
                    Text(store.selected?.capture != nil ? "Звонок сохранён." : "Слушайте разговор.\nТекст будет здесь.")
                        .font(.system(size: 32, weight: .semibold, design: .rounded)).tracking(-0.7)
                    Text("Микрофон и звук звонка. После завершения —\nрасшифровка с таймкодами и отдельными участниками.")
                        .font(.system(size: 13)).lineSpacing(5).foregroundStyle(.secondary)
                }
                if let note = store.selected?.note { Text(note).font(.callout).foregroundStyle(.secondary) }
                if store.selected?.capture == nil && store.selected?.note != nil {
                    Button("Показать сохранённые файлы", action: store.showFiles)
                }
                HStack(spacing: 24) {
                    feature("Русский и другие языки", icon: "character.bubble")
                    feature("Без облака", icon: "externaldrive")
                }
                Divider()
                HStack {
                    Text("Язык разговора").font(.system(size: 12)).foregroundStyle(.secondary)
                    Spacer()
                    Picker("Язык разговора", selection: $store.language) {
                        Text("Русский").tag("ru")
                        Text("Определить автоматически").tag("auto")
                        Text("English").tag("en")
                        Text("Українська").tag("uk")
                        Text("Polski").tag("pl")
                    }.labelsHidden().frame(width: 215).disabled(store.isBusy)
                }
                if store.isBusy {
                    processingCard
                } else if !store.modelsReady {
                    VStack(alignment: .leading, spacing: 10) {
                        Button(action: store.prepareModels) { Label("Подготовить локальные модели", systemImage: "arrow.down.circle").padding(.horizontal, 12).padding(.vertical, 8) }.buttonStyle(.borderedProminent).controlSize(.large)
                        Text("Однократная загрузка около 510 МБ. Затем интернет не нужен.").font(.system(size: 11)).foregroundStyle(.secondary)
                    }
                } else if store.selected?.capture != nil {
                    Button(action: store.retrySelected) { Label("Получить расшифровку", systemImage: "text.bubble").padding(.horizontal, 12).padding(.vertical, 8) }.buttonStyle(.borderedProminent).controlSize(.large)
                } else {
                    Button(action: store.startRecording) { Label("Начать звонок", systemImage: "record.circle").padding(.horizontal, 16).padding(.vertical, 8) }.buttonStyle(.borderedProminent).controlSize(.large)
                }
                HStack(alignment: .top, spacing: 9) {
                    Image(systemName: "headphones")
                    Text("Лучше в наушниках: так голоса собеседников не попадут в ваш микрофон. Захватывается весь звук Mac — отключите уведомления. Предупредите участников о записи.")
                        .lineSpacing(3)
                }.font(.system(size: 11)).foregroundStyle(.secondary).padding(14).frame(maxWidth: .infinity, alignment: .leading).background(Color.primary.opacity(0.035), in: RoundedRectangle(cornerRadius: 12))
            }.frame(maxWidth: 550, alignment: .leading).padding(.horizontal, 38).padding(.bottom, 30).frame(maxWidth: .infinity)
        }
    }

    private func feature(_ text: String, icon: String) -> some View {
        Label(text, systemImage: icon).font(.system(size: 11, weight: .medium)).foregroundStyle(accent)
    }
    private var recordingView: some View {
        VStack(spacing: 26) {
            Spacer()
            HStack(spacing: 8) { Circle().fill(.red).frame(width: 8, height: 8); Text("ИДЁТ ЗАПИСЬ").font(.system(size: 11, weight: .semibold)).tracking(1.8) }
            Text(TranscriptExporter.timestamp(store.elapsed)).font(.system(size: 68, weight: .light, design: .monospaced)).contentTransition(.numericText())
            Text("Говорите как обычно.").font(.system(size: 23, weight: .medium, design: .rounded))
            Text("После завершения соберём разговор по голосам.").font(.system(size: 13)).foregroundStyle(.secondary)
            VStack(spacing: 16) {
                LevelMeter(title: "Ваш микрофон", icon: "mic", value: store.microphoneLevel)
                LevelMeter(title: "Звук собеседников", icon: "speaker.wave.2", value: store.systemLevel)
            }.frame(width: 340).padding(22).background(accent.opacity(0.04), in: RoundedRectangle(cornerRadius: 16))
            Button(action: { store.finishRecording() }) { Label("Завершить и расшифровать", systemImage: "stop.fill").padding(.vertical, 8).padding(.horizontal, 14) }
                .buttonStyle(.borderedProminent).controlSize(.large).tint(.red).disabled(!store.isRecording)
            Text("Звук сохраняется только на вашем Mac").font(.system(size: 11)).foregroundStyle(.secondary)
            Spacer()
        }.frame(maxWidth: .infinity)
    }
    private var processingCard: some View {
        HStack(spacing: 14) {
            ProgressView().controlSize(.small)
            VStack(alignment: .leading, spacing: 4) {
                Text(store.status).font(.system(size: 12, weight: .medium))
                Text("Обработка на этом Mac").font(.system(size: 10)).foregroundStyle(.secondary)
            }
            Spacer()
            if store.canCancel { Button("Отмена", action: store.cancel).buttonStyle(.borderless) }
        }.padding(18).background(accent.opacity(0.06), in: RoundedRectangle(cornerRadius: 12))
    }
    private func transcriptView(_ session: CallSession) -> some View {
        VStack(spacing: 0) {
            HStack {
                Label("\(Set(session.segments.map(\.speakerID).filter { $0 != "unknown" }).count) участников", systemImage: "person.2").font(.system(size: 12)).foregroundStyle(.secondary)
                Button("Имена", action: { showSpeakers = true }).buttonStyle(.borderless).font(.system(size: 12))
                Spacer()
                Button(action: store.copyTranscript) { Label("Копировать", systemImage: "doc.on.doc") }.buttonStyle(.borderless)
                Menu { Button("Markdown (.md)") { store.exportTranscript(markdown: true) }; Button("Текст (.txt)") { store.exportTranscript(markdown: false) } } label: { Label("Экспорт", systemImage: "square.and.arrow.up") }.menuStyle(.borderlessButton).fixedSize()
            }.padding(.horizontal, 30).padding(.vertical, 18).disabled(store.isBusy)
            if let note = session.note {
                Label(note, systemImage: "exclamationmark.triangle").font(.callout).foregroundStyle(.orange)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 30).padding(.bottom, 12)
            }
            if store.isBusy { processingCard.padding(.horizontal, 30).padding(.bottom, 14) }
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 24) {
                    ForEach(session.segments) { segment in
                        HStack(alignment: .top, spacing: 18) {
                            Text(TranscriptExporter.timestamp(segment.start)).font(.system(size: 11, design: .monospaced)).foregroundStyle(.tertiary).frame(width: 56, alignment: .leading).padding(.top, 7)
                            VStack(alignment: .leading, spacing: 9) {
                                Menu {
                                    ForEach(session.speakerNames.keys.sorted(), id: \.self) { id in
                                        Button(session.speakerNames[id] ?? id) { store.changeSpeaker(segmentID: segment.id, speakerID: id) }
                                    }
                                    Divider()
                                    Button("Новый участник…") { store.addSpeaker(segmentID: segment.id); showSpeakers = true }
                                } label: {
                                    Text(session.speakerNames[segment.speakerID] ?? "Не определён").font(.system(size: 11, weight: .semibold)).foregroundStyle(color(for: segment.speakerID, in: session))
                                        .padding(.horizontal, 9).padding(.vertical, 5).background(color(for: segment.speakerID, in: session).opacity(0.09), in: Capsule())
                                }.menuStyle(.borderlessButton).fixedSize().disabled(store.isBusy).help("Исправить говорящего")
                                Text(segment.text).font(.system(size: 14)).lineSpacing(5).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                            }
                        }
                    }
                }.padding(.horizontal, 30).padding(.vertical, 15)
            }
            Text("Метки голосов определены автоматически. Их можно исправить нажатием на имя.").font(.system(size: 10)).foregroundStyle(.tertiary).padding(12)
        }
    }
    private func color(for id: String, in session: CallSession) -> Color {
        let ids = session.speakerNames.keys.sorted()
        return id == "unknown" ? .secondary : speakerColors[(ids.firstIndex(of: id) ?? 0) % speakerColors.count]
    }
    private var footer: some View {
        HStack(spacing: 7) {
            Image(systemName: store.isRecording ? "record.circle" : "lock.fill").foregroundStyle(store.isRecording ? .red : accent)
            Text(store.status).lineLimit(1)
            Spacer()
            Button(action: { showAbout = true }) { Image(systemName: "gearshape") }.buttonStyle(.plain).help("О приложении и доступе")
        }.font(.system(size: 10)).foregroundStyle(.secondary).padding(.horizontal, 24).padding(.vertical, 13).background(Color(nsColor: .windowBackgroundColor).opacity(0.5))
    }
    private var aboutView: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack { Text("На вашем Mac").font(.title2.weight(.semibold)); Spacer(); Button("Готово") { showAbout = false }.keyboardShortcut(.defaultAction) }
            Text("Whisper small распознаёт речь. Локальная модель Core ML разделяет голоса. Имена участников можно задать вручную. Перебивания и очень короткие реплики иногда требуют исправления.").font(.callout).lineSpacing(4)
            Label("Аудио и текст не отправляются на серверы", systemImage: "lock.shield")
            Label("Интернет нужен только для первой загрузки моделей", systemImage: "arrow.down.circle")
            Text("Аудио хранится вместе с текстом для повторного распознавания. Удалить звонок можно через меню ⋯.").font(.caption).foregroundStyle(.secondary)
            Divider()
            Text("Доступ macOS").font(.headline)
            Text("При первом звонке разрешите доступ к микрофону и запись экрана/системного аудио. Видео не сохраняется. После смены разрешений может потребоваться перезапуск.").font(.callout).foregroundStyle(.secondary)
            HStack {
                Button("Микрофон") { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!) }
                Button("Системный звук") { NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!) }
            }
            Divider()
            HStack { Button("Папка данных", action: store.showFiles); Spacer(); Text("LocalScribe 1.0 · Apple Silicon").font(.caption).foregroundStyle(.secondary) }
        }.padding(28).frame(width: 510)
    }
}

private struct LevelMeter: View {
    let title: String; let icon: String; let value: Float
    var body: some View {
        HStack(spacing: 14) {
            Label(title, systemImage: icon).font(.system(size: 11)).frame(width: 155, alignment: .leading)
            GeometryReader { proxy in
                Capsule().fill(accent.opacity(0.12)).overlay(alignment: .leading) {
                    Capsule().fill(accent).frame(width: max(2, proxy.size.width * CGFloat(min(1, max(0, value)))))
                }
            }.frame(height: 5)
        }
    }
}

private struct SpeakerSheet: View {
    @ObservedObject var store: AppStore
    @Environment(\.dismiss) private var dismiss
    @State private var names: [String: String] = [:]
    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text("Кто говорил").font(.title2.weight(.semibold))
            Text("Замените номера участников именами. Изменения попадут в текст и экспорт.").font(.callout).foregroundStyle(.secondary)
            ForEach(names.keys.filter { $0 != "unknown" }.sorted(), id: \.self) { id in
                HStack { Image(systemName: id == "me" ? "mic" : "person").frame(width: 24); TextField("Имя участника", text: Binding(get: { names[id] ?? "" }, set: { names[id] = $0 })).textFieldStyle(.roundedBorder) }
            }
            HStack { Spacer(); Button("Отмена") { dismiss() }; Button("Сохранить") { for (id, name) in names { store.renameSpeaker(id, name: name) }; dismiss() }.keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent) }
        }.padding(28).frame(width: 410).onAppear { names = store.selected?.speakerNames ?? [:] }
    }
}
