import SwiftUI

struct MixerView: View {
    @ObservedObject var model: MixerModel
    @Environment(\.openURL) private var openURL

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()

            if let message = model.errorMessage {
                errorBanner(message)
                Divider()
            }

            if model.entries.isEmpty {
                emptyState
            } else {
                ScrollView {
                    VStack(spacing: 2) {
                        ForEach(model.entries) { entry in
                            AppRow(entry: entry, model: model, level: model.levels[entry.id] ?? 0)
                        }
                    }
                    .padding(.vertical, 6)
                }
                .frame(maxHeight: 420)
            }

            Divider()
            footer
        }
        .frame(width: 340)
        .onAppear { model.startMetering() }
        .onDisappear { model.stopMetering() }
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 1) {
                Text("smixer").font(.headline)
                Text(model.outputDeviceName)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            if model.hasAdjustments {
                Button("Reset All") { model.resetAll() }
                    .buttonStyle(.link)
                    .font(.caption)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private func errorBanner(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(message, systemImage: "exclamationmark.triangle.fill")
                .font(.caption)
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
            Button("Open Privacy Settings") {
                // Per-app volume needs the system-audio recording grant; taps fail without it.
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                    openURL(url)
                }
            }
            .buttonStyle(.link)
            .font(.caption)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    private var emptyState: some View {
        VStack(spacing: 6) {
            Image(systemName: "speaker.slash")
                .font(.title2)
                .foregroundStyle(.tertiary)
            Text("No apps open")
                .font(.callout)
                .foregroundStyle(.secondary)
            Text("Open an app and it'll show up here.")
                .font(.caption)
                .foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 28)
    }

    private var footer: some View {
        HStack {
            Text("Set any app now; it applies when it plays")
                .font(.caption2)
                .foregroundStyle(.tertiary)
            Spacer()
            Button("Quit") { NSApplication.shared.terminate(nil) }
                .buttonStyle(.link)
                .font(.caption)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }
}

private struct AppRow: View {
    let entry: MixerModel.Entry
    @ObservedObject var model: MixerModel
    let level: Float

    private var percentage: Int { Int((entry.volume * 100).rounded()) }

    var body: some View {
        HStack(spacing: 10) {
            icon

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    Text(entry.name)
                        .font(.system(size: 12, weight: .medium))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    if entry.isPlayingOutput {
                        Image(systemName: "waveform")
                            .font(.system(size: 9))
                            .foregroundStyle(.tint)
                    } else if entry.isPending {
                        Image(systemName: "clock")
                            .font(.system(size: 9))
                            .foregroundStyle(.secondary)
                            .help("Applies as soon as this app starts playing")
                    }
                    Spacer(minLength: 0)
                    Button {
                        model.reset(entry)
                    } label: {
                        Text("\(percentage)%")
                            .font(.system(size: 10, weight: .regular).monospacedDigit())
                            .foregroundStyle(entry.isControlled ? AnyShapeStyle(.tint) : AnyShapeStyle(.tertiary))
                    }
                    .buttonStyle(.plain)
                    .help(entry.isControlled ? "Reset to 100%" : "Already at 100%")
                }

                HStack(spacing: 8) {
                    Button {
                        model.toggleMute(entry)
                    } label: {
                        Image(systemName: entry.isMuted ? "speaker.slash.fill" : "speaker.fill")
                            .font(.system(size: 10))
                            .frame(width: 14)
                            .foregroundStyle(entry.isMuted ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
                    }
                    .buttonStyle(.plain)
                    .help(entry.isMuted ? "Unmute" : "Mute")

                    Slider(value: Binding(
                        get: { Double(entry.volume) },
                        set: { model.setVolume(Float($0), for: entry) }
                    ), in: 0...Double(model.maximumVolume))
                    .controlSize(.mini)
                    .disabled(entry.isMuted)
                }

                // Only tapped apps route through our mixer, so only they have a level.
                if entry.isControlled {
                    LevelMeter(level: level)
                        .padding(.leading, 22)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 5)
        // Most rows are idle apps now, so distinguish playback with the waveform glyph
        // and the meter rather than by dimming almost the whole list.
        .opacity(entry.isPlayingOutput || entry.isControlled ? 1 : 0.8)
    }

    @ViewBuilder private var icon: some View {
        if let image = entry.icon {
            Image(nsImage: image)
                .resizable()
                .frame(width: 26, height: 26)
        } else {
            Image(systemName: "app.dashed")
                .font(.system(size: 18))
                .foregroundStyle(.tertiary)
                .frame(width: 26, height: 26)
        }
    }
}

/// Thin peak meter shown under a controlled app's slider.
private struct LevelMeter: View {
    let level: Float

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(.quaternary)
                Capsule()
                    .fill(.tint)
                    .frame(width: geometry.size.width * CGFloat(min(max(level, 0), 1)))
            }
        }
        .frame(height: 2.5)
        .animation(.linear(duration: 0.05), value: level)
    }
}
