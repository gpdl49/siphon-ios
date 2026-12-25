import AVFoundation
import SwiftUI

struct ClipEditorView: View {
    let source: ClipSource

    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var settings = ClipSettings()
    @State private var preview = ClipPreview()
    @State private var duration: Double?
    @State private var sourceAspect: CGFloat = 16 / 9
    @State private var hasVideo = false
    @State private var hasAudio = false
    @State private var overview = false
    @State private var window: ClosedRange<Double> = 0...1
    @State private var isScrubbing = false
    @State private var resumeAfterScrub = false
    @State private var loadAttempt = 0
    @State private var loadError: String?
    @State private var exportError: String?
    @State private var showsExportError = false
    @State private var showsCaptions = false
    @State private var exportTask: Task<Void, Never>?
    @State private var cancellingExport = false
    @State private var exportResult: ClipExportFile?
    @State private var presentedExport: ClipExportFile?
    @State private var startText = ""
    @State private var endText = ""
    @State private var invalidTimes: Set<TimeField> = []
    @FocusState private var focusedTime: TimeField?

    private enum TimeField: Hashable { case start, end }

    private var selection: ClosedRange<Double> { settings.start...settings.end }
    private var maximumLength: Double { settings.format == .gif ? 30 : 300 }
    private var formats: [ClipFormat] {
        if !hasVideo { return [.audio] }
        return hasAudio ? ClipFormat.allCases : ClipFormat.allCases.filter { $0 != .audio }
    }

    var body: some View {
        NavigationStack {
            Group {
                if let loadError {
                    ContentUnavailableView {
                        Label("Couldn’t open media", systemImage: "exclamationmark.triangle")
                    } description: {
                        Text(loadError)
                    } actions: {
                        Button("Try Again") { loadAttempt += 1 }
                            .buttonStyle(.bordered)
                    }
                } else if let duration {
                    editor(duration: duration)
                } else {
                    ProgressView("Opening media…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .navigationTitle("Create Clip")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if exportTask == nil {
                        Button("Export", action: export)
                            .fontWeight(.semibold)
                            .disabled(duration == nil)
                    }
                }
                ToolbarItemGroup(placement: .keyboard) {
                    Spacer()
                    Button("Done") { focusedTime = nil }
                }
            }
        }
        .task(id: loadAttempt) { await loadMedia() }
        .onChange(of: focusedTime) { previous, _ in
            if let previous { commitTime(previous) }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active { preview.pause() }
        }
        .sheet(isPresented: $showsCaptions) {
            ClipCaptionView(source: source, settings: $settings)
        }
        .sheet(item: $presentedExport) { file in
            ClipExportSheet(file: file)
        }
        .alert("Couldn’t export clip", isPresented: $showsExportError) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(exportError ?? "An unknown error occurred.")
        }
        .onDisappear {
            exportTask?.cancel()
            exportTask = nil
            exportResult = nil
            presentedExport = nil
            preview.tearDown()
        }
    }

    private func editor(duration: Double) -> some View {
        ScrollView {
            VStack(spacing: 18) {
                previewPanel
                trimPanel(duration: duration)
                settingsPanel
            }
            .frame(maxWidth: 720)
            .padding(16)
            .frame(maxWidth: .infinity)
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .scrollDismissesKeyboard(.interactively)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if exportTask != nil {
                HStack {
                    ProgressView()
                    Text(cancellingExport ? "Cancelling export…" : "Exporting clip…")
                        .font(.subheadline.weight(.medium))
                    Spacer()
                    Button("Cancel Export") { cancelExport() }
                        .disabled(cancellingExport)
                }
                .padding()
                .background(.regularMaterial)
            }
        }
    }

    private var previewPanel: some View {
        VStack(spacing: 8) {
            ClipPreviewSurface(
                player: preview.player,
                settings: settings,
                time: preview.time,
                sourceAspect: sourceAspect,
                hasVideo: hasVideo
            )
            .frame(height: settings.crop == .portrait && settings.format != .audio ? 290 : 220)
            .overlay {
                if !preview.isReady && preview.error == nil {
                    ProgressView()
                        .tint(.white)
                        .accessibilityLabel("Loading preview")
                }
            }
            HStack {
                Button {
                    finishTimeEntry()
                    preview.togglePlayback()
                } label: {
                    Image(systemName: preview.isPlaying ? "pause.fill" : "play.fill")
                        .font(.body.weight(.semibold))
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(preview.isPlaying ? "Pause preview" : "Play preview")
                .disabled(!preview.isReady || exportTask != nil)
                Text(ClipEditorTime.clock(preview.time))
                    .font(.subheadline.monospacedDigit())
                    .accessibilityLabel("Preview time")
                Spacer()
                Label(
                    "\((settings.end - settings.start).formatted(.number.precision(.fractionLength(2)))) s",
                    systemImage: "repeat"
                )
                .font(.subheadline.monospacedDigit())
                .foregroundStyle(.secondary)
                .accessibilityLabel("Clip duration")
                .accessibilityValue("\((settings.end - settings.start).formatted(.number.precision(.fractionLength(2)))) seconds")
            }
            if let error = preview.error {
                HStack(alignment: .firstTextBaseline) {
                    Text(error)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Retry Preview", action: attachPreview)
                        .font(.footnote.weight(.semibold))
                }
            }
        }
    }

    private func trimPanel(duration: Double) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Trim").font(.headline)
                Spacer()
                if overview || window != 0...duration {
                    Button(overview ? "Zoom to Clip" : "Show Full Source") {
                        finishTimeEntry()
                        overview.toggle()
                        updateWindow(duration: duration)
                    }
                    .font(.subheadline)
                }
            }
            ClipTrimTimeline(
                asset: source.asset,
                window: window,
                selection: selection,
                time: preview.time,
                hasVideo: hasVideo,
                movesSelection: overview,
                onChange: adjustTimeline
            )
            let fieldLayout = dynamicTypeSize.isAccessibilitySize
                ? AnyLayout(VStackLayout(spacing: 8))
                : AnyLayout(HStackLayout(spacing: 12))
            fieldLayout {
                timeField("Start", field: .start, text: $startText)
                timeField("End", field: .end, text: $endText)
            }
            if !invalidTimes.isEmpty {
                Text("Enter a valid time in seconds.")
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
            Text(overview
                 ? "Tap or drag the strip to move the clip. Drag the handles to trim."
                 : "Enter a start time to jump anywhere in the source. Up to \(Int(maximumLength)) seconds per clip.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .padding(14)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: .rect(cornerRadius: 14))
        .disabled(exportTask != nil)
    }

    private func timeField(_ title: String, field: TimeField, text: Binding<String>) -> some View {
        HStack {
            Text(title)
                .font(.subheadline.weight(.medium))
            Spacer(minLength: 8)
            TextField(title, text: text)
                .keyboardType(.decimalPad)
                .focused($focusedTime, equals: field)
                .multilineTextAlignment(.trailing)
                .font(.body.monospacedDigit())
                .frame(minWidth: 72)
                .accessibilityLabel("\(title) time in seconds")
            Text("s").foregroundStyle(.secondary).accessibilityHidden(true)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Color(uiColor: .tertiarySystemFill), in: .rect(cornerRadius: 8))
    }

    private var settingsPanel: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Settings")
                .font(.headline)
                .padding(.bottom, 8)
            Picker("Format", selection: Binding(get: { settings.format }, set: setFormat)) {
                ForEach(formats, id: \.self) { format in
                    Text(format.rawValue).tag(format)
                }
            }
            .pickerStyle(.menu)
            .padding(.vertical, 5)
            if settings.format != .audio {
                Divider()
                Picker("Crop", selection: $settings.crop) {
                    ForEach(ClipCrop.allCases, id: \.self) { crop in
                        Text(crop.rawValue).tag(crop)
                    }
                }
                .pickerStyle(.menu)
                .padding(.vertical, 5)
                Divider()
                Button {
                    finishTimeEntry()
                    preview.pause()
                    showsCaptions = true
                } label: {
                    HStack {
                        Label("Captions", systemImage: "captions.bubble")
                        Spacer()
                        if !settings.captions.isEmpty {
                            Text(settings.captions.count.formatted())
                                .foregroundStyle(.secondary)
                        }
                        Image(systemName: "chevron.right")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.vertical, 11)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(14)
        .background(Color(uiColor: .secondarySystemGroupedBackground), in: .rect(cornerRadius: 14))
        .disabled(exportTask != nil)
    }

    private func loadMedia() async {
        loadError = nil
        do {
            let (length, tracks) = try await source.asset.load(.duration, .tracks)
            try Task.checkCancellation()
            let seconds = length.seconds
            guard seconds.isFinite, seconds > 0 else {
                loadError = "This media doesn’t have a finite duration."
                return
            }
            let video = tracks.first { $0.mediaType == .video }
            let audio = tracks.contains { $0.mediaType == .audio }
            guard video != nil || audio else {
                loadError = "The source has no video or audio tracks."
                return
            }
            if let video,
               let (size, transform) = try? await video.load(.naturalSize, .preferredTransform) {
                let displaySize = CGRect(origin: .zero, size: size).applying(transform).standardized.size
                if displaySize.width.isFinite, displaySize.height.isFinite,
                   displaySize.width > 0, displaySize.height > 0 {
                    sourceAspect = displaySize.width / displaySize.height
                }
            }
            try Task.checkCancellation()
            hasVideo = video != nil
            hasAudio = audio
            let initial = source.initialTime.isFinite ? source.initialTime : 0
            settings.start = min(max(0, initial), max(0, seconds - min(1, seconds)))
            settings.end = min(seconds, settings.start + 10)
            settings.format = hasVideo ? .video : .audio
            duration = seconds
            refreshTimeFields()
            updateWindow(duration: seconds)
            attachPreview()
        } catch {
            if !Task.isCancelled { loadError = error.localizedDescription }
        }
    }

    private func attachPreview() {
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        preview.attach(asset: source.asset, range: selection)
        updateMute()
    }

    private func updateMute() {
        preview.player.isMuted = settings.format == .silent || settings.format == .gif
    }

    private func setFormat(_ format: ClipFormat) {
        finishTimeEntry()
        settings.format = format
        updateMute()
        if settings.end - settings.start > maximumLength {
            settings.end = cappedEnd(from: settings.start, length: maximumLength, duration: duration ?? settings.end)
            refreshTimeFields()
            preview.setRange(selection)
            preview.seek(settings.start)
        }
        if let duration { updateWindow(duration: duration) }
    }

    private func updateWindow(duration: Double) {
        if overview {
            window = 0...duration
        } else {
            let length = min(duration, max(30, (settings.end - settings.start) * 1.5))
            let midpoint = (settings.start + settings.end) / 2
            let start = max(0, min(duration - length, midpoint - length / 2))
            window = start...min(duration, start + length)
        }
    }

    private func adjustTimeline(_ control: ClipTrimTimeline.Control, seconds: Double, finished: Bool) {
        guard let duration else { return }
        if !isScrubbing {
            finishTimeEntry()
            invalidTimes = []
            refreshTimeFields()
            resumeAfterScrub = preview.isPlaying
            preview.pause()
            isScrubbing = true
        }
        switch control {
        case .start:
            setTrim(.start, seconds: seconds, duration: duration, scrubbing: !finished)
        case .end:
            setTrim(.end, seconds: seconds, duration: duration, scrubbing: !finished)
        case .playhead:
            if overview {
                let length = settings.end - settings.start
                moveSelection(to: min(seconds, duration - length), duration: duration, scrubbing: !finished)
            } else {
                preview.seek(seconds, scrubbing: !finished)
            }
        }
        if finished {
            isScrubbing = false
            if resumeAfterScrub { preview.play() }
            if !window.contains(settings.start) || !window.contains(settings.end) {
                updateWindow(duration: duration)
            }
        }
    }

    private func moveSelection(to seconds: Double, duration: Double, scrubbing: Bool) {
        let length = min(maximumLength, settings.end - settings.start)
        settings.start = min(max(0, seconds), max(0, duration - min(0.1, duration)))
        settings.end = cappedEnd(from: settings.start, length: length, duration: duration)
        refreshTimeFields()
        preview.setRange(selection)
        preview.seek(settings.start, scrubbing: scrubbing)
    }

    // Addition and subtraction can round in opposite directions for offsets far into the source.
    private func cappedEnd(from start: Double, length: Double, duration: Double) -> Double {
        let end = min(duration, start + length)
        return end - start > maximumLength ? end.nextDown : end
    }

    private func setTrim(_ field: TimeField, seconds: Double, duration: Double, scrubbing: Bool) {
        let minimum = min(0.1, duration)
        switch field {
        case .start:
            let earliest = max(0, settings.end - maximumLength)
            let limitedStart = min(max(earliest, seconds), max(earliest, settings.end - minimum))
            settings.start = settings.end - limitedStart > maximumLength ? limitedStart.nextUp : limitedStart
        case .end:
            let latest = cappedEnd(from: settings.start, length: maximumLength, duration: duration)
            settings.end = min(latest, max(min(latest, settings.start + minimum), seconds))
        }
        refreshTimeFields()
        preview.setRange(selection)
        preview.seek(field == .start ? settings.start : settings.end, scrubbing: scrubbing)
    }

    private func refreshTimeFields() {
        if focusedTime != .start, !invalidTimes.contains(.start) {
            startText = settings.start.formatted(.number.grouping(.never).precision(.fractionLength(3)))
        }
        if focusedTime != .end, !invalidTimes.contains(.end) {
            endText = settings.end.formatted(.number.grouping(.never).precision(.fractionLength(3)))
        }
    }

    private func finishTimeEntry() {
        if let field = focusedTime {
            focusedTime = nil
            commitTime(field)
        }
    }

    private func commitTime(_ field: TimeField) {
        guard let duration else { return }
        let text = field == .start ? startText : endText
        let current = field == .start ? settings.start : settings.end
        let displayed = current.formatted(.number.grouping(.never).precision(.fractionLength(3)))
        guard text != displayed else {
            invalidTimes.remove(field)
            return
        }
        guard let seconds = try? Double(text.trimmingCharacters(in: .whitespaces), format: .number),
              seconds.isFinite else {
            invalidTimes.insert(field)
            return
        }
        invalidTimes.remove(field)
        preview.pause()
        if field == .start,
           seconds >= settings.end || seconds < settings.end - maximumLength {
            moveSelection(to: seconds, duration: duration, scrubbing: false)
        } else {
            setTrim(field, seconds: seconds, duration: duration, scrubbing: false)
        }
        if !window.contains(settings.start) || !window.contains(settings.end) {
            updateWindow(duration: duration)
        }
    }

    private func export() {
        finishTimeEntry()
        guard invalidTimes.isEmpty, duration != nil, exportTask == nil else { return }
        preview.pause()
        if let exportResult, exportResult.settings == settings {
            presentedExport = exportResult
            return
        }
        exportResult = nil
        let snapshot = settings
        exportTask = Task {
            defer {
                exportTask = nil
                cancellingExport = false
            }
            do {
                let url = try await source.export(snapshot)
                let output = ClipExportFile(url: url, settings: snapshot)
                try Task.checkCancellation()
                exportResult = output
                presentedExport = output
            } catch {
                guard !Task.isCancelled, !(error is CancellationError) else { return }
                exportError = error.localizedDescription
                showsExportError = true
            }
        }
    }

    private func cancelExport() {
        cancellingExport = true
        exportTask?.cancel()
    }
}
