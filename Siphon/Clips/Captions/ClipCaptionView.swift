import SwiftUI

struct ClipCaptionView: View {
    let source: ClipSource
    @Binding var settings: ClipSettings

    @Environment(\.dismiss) private var dismiss
    @State private var operation: Operation?
    @State private var message: String?

    init(source: ClipSource, settings: Binding<ClipSettings>) {
        self.source = source
        self._settings = settings
    }

    var body: some View {
        NavigationStack {
            List {
                Section("Captions") {
                    ForEach(settings.captions.sorted { $0.start < $1.start }) { caption in
                        NavigationLink {
                            CaptionEditor(title: "Edit Caption", caption: caption, save: save)
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(caption.text).lineLimit(2)
                                Text("\(caption.start, format: .number.precision(.fractionLength(0...3)))–\(caption.end, format: .number.precision(.fractionLength(0...3))) s")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .swipeActions {
                            Button("Delete", systemImage: "trash", role: .destructive) {
                                settings.captions.removeAll { $0.id == caption.id }
                            }
                        }
                    }

                    NavigationLink {
                        CaptionEditor(
                            title: "Add Caption",
                            caption: ClipCaption(text: "", start: settings.start, end: min(settings.start + 2, settings.end)),
                            save: save
                        )
                    } label: {
                        Label("Add Caption", systemImage: "plus")
                    }
                }

                Section("Import") {
                    Button("Import Subtitles", systemImage: "captions.bubble") {
                        operation = .subtitles
                    }
                    .disabled(operation != nil)

                    Button("Generate Captions on Device", systemImage: "waveform") {
                        operation = .speech
                    }
                    .disabled(operation != nil || settings.end <= settings.start)

                    if let operation {
                        ProgressView(operation == .speech ? "Recognizing Speech…" : "Importing Subtitles…")
                    }
                }

                Section("Style") {
                    Picker("Position", selection: $settings.position) {
                        ForEach(ClipPosition.allCases, id: \.self) { position in
                            Text(position.rawValue).tag(position)
                        }
                    }
                    VStack(alignment: .leading) {
                        LabeledContent("Size", value: settings.size.formatted(.percent.precision(.fractionLength(0...1))))
                        Slider(value: $settings.size, in: 0.03...0.12, step: 0.005) {
                            Text("Caption Size")
                        } minimumValueLabel: {
                            Text("3%")
                        } maximumValueLabel: {
                            Text("12%")
                        }
                        .accessibilityValue(settings.size.formatted(.percent.precision(.fractionLength(0...1))))
                    }
                    Toggle("Yellow Text", isOn: $settings.yellow)
                }
            }
            .navigationTitle("Captions")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .alert("Captions", isPresented: Binding(
                get: { message != nil },
                set: { if !$0 { message = nil } }
            )) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(message ?? "")
            }
        }
        .task(id: operation) {
            guard let operation else { return }
            await load(operation)
        }
    }

    private func save(_ caption: ClipCaption) {
        if let index = settings.captions.firstIndex(where: { $0.id == caption.id }) {
            settings.captions[index] = caption
        } else {
            settings.captions.append(caption)
        }
    }

    private func load(_ operation: Operation) async {
        defer { self.operation = nil }
        let start = settings.start
        let end = settings.end
        do {
            let captions: [ClipCaption]
            switch operation {
            case .subtitles:
                captions = try await source.subtitles()
            case .speech:
                captions = try await source.transcribe(start: start, end: end)
            }
            try Task.checkCancellation()
            let overlapping = captions.filter { $0.start < $0.end && $0.start < end && $0.end > start }
            guard !overlapping.isEmpty else {
                message = operation == .speech
                    ? "No speech was recognized in this clip."
                    : "No subtitles overlap this clip."
                return
            }
            for caption in overlapping where !settings.captions.contains(where: {
                $0.start == caption.start && $0.end == caption.end && $0.text == caption.text
            }) {
                settings.captions.append(caption)
            }
        } catch is CancellationError {
            return
        } catch {
            if !Task.isCancelled { message = error.localizedDescription }
        }
    }

    private enum Operation {
        case subtitles, speech
    }
}

private struct CaptionEditor: View {
    let title: String
    let caption: ClipCaption
    let save: (ClipCaption) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.locale) private var locale
    @State private var text = ""
    @State private var start = ""
    @State private var end = ""

    private var editedCaption: ClipCaption? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let format = FloatingPointFormatStyle<Double>.number.locale(locale)
        guard !text.isEmpty,
              let start = try? Double(start, format: format, lenient: false), start.isFinite, start >= 0,
              let end = try? Double(end, format: format, lenient: false), end.isFinite, end > start else {
            return nil
        }
        var edited = caption
        edited.text = text
        edited.start = start
        edited.end = end
        return edited
    }

    var body: some View {
        Form {
            Section("Text") {
                TextField("Caption text", text: $text, axis: .vertical)
                    .lineLimit(3...8)
            }
            Section {
                LabeledContent("Start") {
                    TextField("Seconds", text: $start)
                        .keyboardType(.decimalPad)
                        .multilineTextAlignment(.trailing)
                        .accessibilityLabel("Start time in seconds")
                }
                LabeledContent("End") {
                    TextField("Seconds", text: $end)
                        .keyboardType(.decimalPad)
                        .multilineTextAlignment(.trailing)
                        .accessibilityLabel("End time in seconds")
                }
            } header: {
                Text("Source Time")
            } footer: {
                Text("Enter seconds from the beginning of the source. End must be later than start.")
            }
        }
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            let format = FloatingPointFormatStyle<Double>.number.locale(locale)
                .grouping(.never).precision(.fractionLength(0...9))
            text = caption.text
            start = caption.start.formatted(format)
            end = caption.end.formatted(format)
        }
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") {
                    guard let editedCaption else { return }
                    save(editedCaption)
                    dismiss()
                }
                .disabled(editedCaption == nil)
            }
        }
    }
}
