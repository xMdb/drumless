import SwiftUI

@MainActor
struct WelcomeView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        FillScroll { content }
    }

    private var content: some View {
        VStack(spacing: 26) {
            Spacer(minLength: 0)
            ZStack {
                Circle().fill(Theme.accent.opacity(0.14)).frame(width: 120, height: 120)
                Image(systemName: "music.quarternote.3")
                    .font(.system(size: 50, weight: .semibold))
                    .foregroundStyle(Theme.accent)
            }
            VStack(spacing: 8) {
                Text("Drumless").font(.system(size: 34, weight: .bold))
                Text("Pick a song. Drumless removes the drums and locks a click to the song's beat.")
                    .font(.title3).foregroundStyle(.secondary)
            }
            HStack(spacing: 14) {
                Button { model.useNowPlaying() } label: {
                    Label("Practice the song playing in Music", systemImage: "play.circle.fill").padding(.horizontal, 8).padding(.vertical, 4)
                }
                .buttonStyle(.borderedProminent)
                .tint(Theme.accent)
                .controlSize(.large)
                Button { OpenPanel.chooseAudioFile { model.openFile($0) } } label: {
                    Label("Open an audio file…", systemImage: "folder").padding(.horizontal, 8).padding(.vertical, 4)
                }
                .controlSize(.large)
            }
            HStack(alignment: .top, spacing: 18) {
                InfoTile(icon: "waveform", color: Theme.music, title: "Songs on your Mac",
                    text: "Downloaded purchases, imports and MP3, AAC, WAV or FLAC files. Drumless separates a song in seconds and saves the result, so replays open at once. You get speed control, looping and WAV export.")
                InfoTile(icon: "dot.radiowaves.left.and.right", color: Theme.accent, title: "Apple Music streaming",
                    text: "Drumless removes the drums live while Music plays a protected song. It mutes Music and plays the drumless version about a second behind.")
                InfoTile(icon: "metronome", color: .green, title: "Song-locked click",
                    text: "Drumless finds the tempo within a few bars and locks the click to it. Adjust it with ½×, 2×, Tap or \"Beat 1 here\". Space plays and pauses.")
            }
            .frame(maxWidth: 900)
            ModelStatusLine()
            Spacer(minLength: 0)
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

@MainActor
struct InfoTile: View {
    let icon: String
    let color: Color
    let title: String
    let text: String
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Image(systemName: icon).font(.system(size: 20)).foregroundStyle(color)
            Text(title).font(.headline)
            Text(text).font(.callout).foregroundStyle(.secondary).lineLimit(6)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 12).fill(Theme.panel))
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Theme.panelStroke))
    }
}

@MainActor
struct ModelStatusLine: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        HStack(spacing: 6) {
            switch model.modelState {
            case .loading:
                ProgressView().controlSize(.small)
                Text("Preparing the drum-separation model (first launch takes a moment)…")
            case .ready:
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                Text("Drum separation ready (on-device, nothing leaves your Mac)")
            case .failed(let e):
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
                Text(e)
                Button("Retry") { model.reloadModel() }
            }
        }
        .font(.callout)
        .foregroundStyle(.secondary)
    }
}

@MainActor
struct ProcessingView: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        VStack(spacing: 22) {
            Spacer()
            ArtworkView(image: model.artwork, size: 150)
            VStack(spacing: 4) {
                Text(model.title.isEmpty ? "Preparing…" : model.title).font(.title2.bold()).lineLimit(1)
                if !model.artist.isEmpty { Text(model.artist).foregroundStyle(.secondary) }
            }
            VStack(spacing: 8) {
                ProgressView(value: min(max(model.progress, 0), 1))
                    .progressViewStyle(.linear)
                    .tint(Theme.accent)
                    .frame(width: 380)
                Text(model.progressStage).font(.callout).foregroundStyle(.secondary)
            }
            Button("Cancel") { model.stopAndDeselect() }
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

@MainActor
struct ArtworkView: View {
    let image: NSImage?
    let size: CGFloat
    var body: some View {
        Group {
            if let img = image {
                Image(nsImage: img).resizable().aspectRatio(contentMode: .fill)
            } else {
                ZStack {
                    LinearGradient(colors: [Theme.accent.opacity(0.5), Theme.music.opacity(0.4)], startPoint: .topLeading, endPoint: .bottomTrailing)
                    Image(systemName: "music.note").font(.system(size: size * 0.38, weight: .semibold)).foregroundStyle(.white.opacity(0.85))
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: size * 0.08))
        .shadow(color: .black.opacity(0.35), radius: 10, y: 4)
    }
}
