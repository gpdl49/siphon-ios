import SwiftUI

/// Video/Audio, format and quality pickers. Used by the add sheet (app and
/// Share Extension) and by Settings for the defaults.
struct DownloadOptionsSection: View {
    @Binding var preferences: DownloadPreferences
    var header: String? = "Options"

    var body: some View {
        Section {
            Picker("Type", selection: $preferences.type) {
                ForEach(DownloadType.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.segmented)
            .listRowSeparator(.hidden)

            Picker("Format", selection: $preferences.format) {
                ForEach(DownloadCatalog.formats(for: preferences.type)) { Text($0.label).tag($0.value) }
            }

            Picker("Quality", selection: $preferences.quality) {
                ForEach(DownloadCatalog.qualities(for: preferences.type, format: preferences.format)) {
                    Text($0.label).tag($0.value)
                }
            }
        } header: {
            if let header { Text(header) }
        } footer: {
            if preferences.type == .video, preferences.format == "ios" {
                Text("H.264/AAC MP4 that plays everywhere on iOS, including Photos.")
            }
        }
        .onChange(of: preferences) { _, newValue in
            // e.g. 320 kbps is valid for MP3 but not M4A.
            let normalized = newValue.normalized()
            if normalized != newValue { preferences = normalized }
        }
    }
}
