import SwiftUI
import UIKit

private let flipperOrange = Color(red: 1.0, green: 0.51, blue: 0.0)
private let lcdBackground = Color(red: 1.0, green: 0.55, blue: 0.11)

@main
struct FlipperNowPlayingApp: App {
    @StateObject private var model = AppModel()
    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(model)
                .environmentObject(model.link)
                .onAppear { model.start() }
        }
    }
}

struct ContentView: View {
    @EnvironmentObject var model: AppModel
    @EnvironmentObject var link: BluetoothLink
    @State private var showLog = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    FlipperScreen(playback: model.current, artwork: model.artworkBits, connected: link.stage == .ready)
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                } footer: {
                    Text("Approximately what your Flipper is showing.")
                }

                Section("Flipper") {
                    HStack(spacing: 10) {
                        Circle().fill(dotColor).frame(width: 10, height: 10)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(stageTitle).font(.headline)
                            Text(link.detail).font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    if link.deviceName != nil {
                        Button("Forget this Flipper", role: .destructive) { link.forgetFlipper() }
                    }
                }

                Section {
                    LabeledContent("Up / Down", value: "Volume")
                    LabeledContent("Left / Right", value: "Previous / Next")
                    LabeledContent("OK", value: "Play / Pause")
                    LabeledContent("Hold Back", value: "Exit")
                } header: { Text("Flipper buttons") }

                Section {
                    if !model.musicAuthorized {
                        Button("Allow Apple Music access") {
                            if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                        }
                    }
                    Toggle("Keep running in background", isOn: $model.keepAlive)
                } header: { Text("Settings") } footer: {
                    Text("Shows and controls the Music app (Apple Music and your library). Background mode plays a silent, mixable loop so iOS doesn't suspend the app; without it the Flipper disconnects about 35 seconds after you leave the app.")
                }

                Section {
                    DisclosureGroup("Connection log", isExpanded: $showLog) {
                        ForEach(Array(link.log.reversed().enumerated()), id: \.offset) { _, line in
                            Text(line).font(.caption.monospaced())
                        }
                    }
                }
            }
            .navigationTitle("Flipper Now Playing")
            .background(VolumeHost(view: model.volume.view).frame(width: 1, height: 1).opacity(0.01))
        }
        .tint(flipperOrange)
    }

    private var stageTitle: String {
        switch link.stage {
        case .ready: return "Connected"
        case .off: return "Bluetooth unavailable"
        case .scanning: return "Looking for Flipper"
        case .connecting: return "Connecting"
        default: return "Setting up"
        }
    }
    private var dotColor: Color {
        switch link.stage {
        case .ready: return .green
        case .off: return .red
        default: return .yellow
        }
    }
}

/// Hosts the hidden MPVolumeView that makes volume control possible.
struct VolumeHost: UIViewRepresentable {
    let view: UIView
    func makeUIView(context: Context) -> UIView { view }
    func updateUIView(_ uiView: UIView, context: Context) {}
}

/// 128×64 mock of the Flipper screen, drawn from the same 1-bit artwork we send.
struct FlipperScreen: View {
    let playback: Playback?
    let artwork: [UInt8]?
    let connected: Bool

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            Canvas { ctx, size in
                let s = size.width / 128
                ctx.fill(Path(CGRect(origin: .zero, size: size)), with: .color(lcdBackground))
                let ink = GraphicsContext.Shading.color(.black)
                guard let p = playback else {
                    ctx.draw(Text(connected ? "Nothing playing" : "Waiting for iPhone")
                        .font(.system(size: 9 * s, weight: .bold, design: .monospaced)),
                             at: CGPoint(x: size.width / 2, y: size.height / 2))
                    return
                }
                if let bits = artwork {
                    for y in 0..<45 { for x in 0..<45 where bits[y * 6 + x / 8] & (1 << (x % 8)) != 0 {
                        ctx.fill(Path(CGRect(x: (2 + CGFloat(x)) * s, y: (2 + CGFloat(y)) * s, width: s, height: s)), with: ink)
                    } }
                }
                let left: CGFloat = (artwork == nil ? 3 : 51) * s
                func line(_ text: String, _ y: CGFloat, _ weight: Font.Weight) {
                    ctx.draw(Text(text).font(.system(size: 8 * s, weight: weight, design: .monospaced)),
                             at: CGPoint(x: left, y: y * s), anchor: .leading)
                }
                line(p.title, 9, .bold)
                line(p.artist, 21, .regular)
                line(p.album, 32, .regular)
                if !p.playing { line("❚❚ Paused", 43, .bold) }
                // Progress bar
                let barY = 54 * s
                ctx.stroke(Path(CGRect(x: 3 * s, y: barY, width: 122 * s, height: 4 * s)), with: ink, lineWidth: s)
                if let d = p.duration, let pos = p.position, d > 0 {
                    ctx.fill(Path(CGRect(x: 3 * s, y: barY, width: 122 * s * min(1, pos / d), height: 4 * s)), with: ink)
                }
            }
            .aspectRatio(2, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .padding(.vertical, 4)
        }
    }
}
