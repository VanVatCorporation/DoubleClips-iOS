import SwiftUI
import AVKit
import Combine

// MARK: - Previewing an asset: play a video or audio with controls, look at an image, walk a folder's tree
//
// The file is streamed from the server with the user's login (the server answers Range requests, so seeking works) and nothing is
// saved. It isn't counted as a download; only the bytes that are played are charged to the viewer's daily allowance.

/// One thing to preview: a streamed request and what kind of media it is.
struct AssetPreviewTarget: Identifiable, Equatable {
    let id = UUID()
    let title: String
    let kind: MediaKind          // video, audio or image
    let request: URLRequest

    static func == (a: AssetPreviewTarget, b: AssetPreviewTarget) -> Bool { a.id == b.id }
}

// MARK: - The shape of the preview

private struct PreviewWidthKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

/// A box as wide as the screen allows and as tall as `ratio` (width / height) needs, at most 60% of the screen (`heightCap`): a 9:16 video gets tall,
/// a 16:9 one stays wide. It used to be a fixed 220 pt high, which squeezed a portrait video into a small strip.
struct ShapedBox<Content: View>: View {
    let ratio: CGFloat?
    /// The most of the screen's height the box may take (a preview pinned above a list takes less).
    var heightCap: CGFloat = 0.6
    @ViewBuilder var content: () -> Content
    @State private var width: CGFloat = 0

    var body: some View {
        let cap = UIScreen.main.bounds.height * heightCap
        let shape = max(ratio ?? 16.0 / 9.0, 0.2)
        let height = width > 0 ? min(width / shape, cap) : 220
        content()
            .frame(maxWidth: .infinity)
            .frame(height: height)
            .background(GeometryReader { g in Color.clear.preference(key: PreviewWidthKey.self, value: g.size.width) })
            .onPreferenceChange(PreviewWidthKey.self) { width = $0 }
    }
}

/// The system's player controls on a given player (SwiftUI's VideoPlayer, but it can be handed to a full-screen cover as well).
struct PlayerSurface: UIViewControllerRepresentable {
    let player: AVPlayer
    var showsControls = true

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        controller.player = player
        controller.showsPlaybackControls = showsControls
        controller.videoGravity = .resizeAspect
        controller.allowsPictureInPicturePlayback = true
        return controller
    }

    func updateUIViewController(_ controller: AVPlayerViewController, context: Context) {
        if controller.player !== player { controller.player = player }
    }
}

/// The small "full screen" button laid over a preview.
private struct FullScreenButton: View {
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: "arrow.up.left.and.arrow.down.right")
                .font(.system(size: 13, weight: .bold)).foregroundColor(.white)
                .padding(8).background(Color.black.opacity(0.55), in: Circle())
        }
        .buttonStyle(.plain)
        .padding(8)
        .accessibilityLabel(Text("Full screen"))
    }
}

/// A picture on black, filling the screen; a tap or the button closes it.
struct FullScreenPicture: View {
    let image: UIImage
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ZStack(alignment: .topTrailing) {
            Color.black.ignoresSafeArea()
            Image(uiImage: image).resizable().scaledToFit().ignoresSafeArea()
            Button { dismiss() } label: {
                Image(systemName: "xmark.circle.fill").font(.system(size: 28)).foregroundColor(.white.opacity(0.85)).padding(16)
            }
            .buttonStyle(.plain)
        }
        .contentShape(Rectangle())
        .onTapGesture { dismiss() }
    }
}

/// The cover picture of the detail page, in its own shape (a 9:16 video's cover is 9:16); an image asset can go full screen.
struct AssetCoverView: View {
    let url: URL?
    let kind: AssetKind
    var heightCap: CGFloat = 0.6
    @State private var image: UIImage?
    @State private var showFull = false

    var body: some View {
        ShapedBox(ratio: image.map { $0.size.width / max($0.size.height, 1) } ?? 16.0 / 10.0, heightCap: heightCap) {
            ZStack(alignment: .topTrailing) {
                Color.mdSurfaceContainerHigh
                if let image {
                    Image(uiImage: image).resizable().scaledToFit()
                } else {
                    Image(systemName: kind.icon).font(.system(size: 28)).foregroundColor(.secondary)
                }
                if kind == .image, image != nil { FullScreenButton { showFull = true } }
            }
        }
        .task(id: url) {
            image = nil
            guard let url, let (data, _) = try? await URLSession.shared.data(from: url) else { return }
            image = UIImage(data: data)
        }
        .fullScreenCover(isPresented: $showFull) { if let image { FullScreenPicture(image: image) } }
    }
}

/// Holds the player of a streamed video or audio and reports the real shape of the picture once it is known.
final class StreamPlayerModel: ObservableObject {
    @Published var player: AVPlayer?
    @Published var ratio: CGFloat?
    private var bag = Set<AnyCancellable>()

    func start(_ target: AssetPreviewTarget) {
        player?.pause()
        bag.removeAll()
        ratio = nil
        guard let url = target.request.url else { return }
        // The login goes along with every request the player makes (it asks for ranges of the file).
        let headers = target.request.allHTTPHeaderFields ?? [:]
        let item = AVPlayerItem(asset: AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": headers]))
        // presentationSize is the size as shown (the clip's rotation already applied): 1080 x 1920 for a portrait video
        item.publisher(for: \.presentationSize)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] size in
                if size.width > 0, size.height > 0 { self?.ratio = size.width / size.height }
            }
            .store(in: &bag)
        let next = AVPlayer(playerItem: item)
        player = next
        next.play()
    }

    func stop() {
        player?.pause()
        player = nil
        bag.removeAll()
    }
}

/// Plays a streamed video or audio with the system's controls; a video can go full screen (the same player carries on).
struct StreamPlayerView: View {
    let target: AssetPreviewTarget
    @Binding var ratio: CGFloat?
    @StateObject private var model = StreamPlayerModel()
    @State private var showFull = false

    var body: some View {
        ZStack(alignment: .topTrailing) {
            if let player = model.player {
                PlayerSurface(player: player)
                if target.kind == .audio {
                    // an audio file has no picture: a note behind the controls
                    Image(systemName: "waveform").font(.system(size: 44)).foregroundColor(.secondary).allowsHitTesting(false)
                } else {
                    FullScreenButton { showFull = true }
                }
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        // coming back from full screen must not restart the video (and going to it must not stop it)
        .onAppear { if model.player == nil { model.start(target) } }
        // use the NEW target the closure is handed: `target` captured here is still the previous one (the picture lagged one item behind its title)
        .onChange(of: target) { newTarget in model.start(newTarget) }
        .onReceive(model.$ratio) { if target.kind != .audio { ratio = $0 } }
        .onDisappear { if !showFull { model.stop() } }
        .fullScreenCover(isPresented: $showFull) {
            if let player = model.player {
                ZStack(alignment: .topTrailing) {
                    Color.black.ignoresSafeArea()
                    PlayerSurface(player: player).ignoresSafeArea()
                    Button { showFull = false } label: {
                        Image(systemName: "xmark.circle.fill").font(.system(size: 28)).foregroundColor(.white.opacity(0.85)).padding(16)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }
}

/// Shows a streamed image (the request carries the login, so AsyncImage can't be used); it can go full screen.
struct StreamImageView: View {
    let target: AssetPreviewTarget
    @Binding var ratio: CGFloat?
    @State private var image: UIImage?
    @State private var failed = false
    @State private var showFull = false

    var body: some View {
        ZStack(alignment: .topTrailing) {
            if let image {
                Image(uiImage: image).resizable().scaledToFit().frame(maxWidth: .infinity, maxHeight: .infinity)
                FullScreenButton { showFull = true }
            } else if failed {
                Image(systemName: "photo").font(.system(size: 30)).foregroundColor(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .task(id: target.id) {
            image = nil; failed = false
            do {
                let (data, _) = try await URLSession.shared.data(for: target.request)
                if let loaded = UIImage(data: data) {
                    image = loaded
                    ratio = loaded.size.width / max(loaded.size.height, 1)
                } else { failed = true }
            } catch { failed = true }
        }
        .fullScreenCover(isPresented: $showFull) { if let image { FullScreenPicture(image: image) } }
    }
}

/// The preview area: the player or image of `target`, with a title bar and a close button.
struct AssetPreviewPane: View {
    let target: AssetPreviewTarget
    var heightCap: CGFloat = 0.6
    let onClose: () -> Void
    @State private var ratio: CGFloat?

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(target.title).font(.system(size: 13, weight: .medium)).lineLimit(1)
                Spacer()
                Button(action: onClose) { Image(systemName: "xmark.circle.fill").foregroundColor(.secondary) }
                    .buttonStyle(.plain)
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            if target.kind == .audio {
                StreamPlayerView(target: target, ratio: $ratio).frame(maxWidth: .infinity).frame(height: 120)
            } else {
                ShapedBox(ratio: ratio, heightCap: heightCap) {
                    Group {
                        if target.kind == .image { StreamImageView(target: target, ratio: $ratio) }
                        else { StreamPlayerView(target: target, ratio: $ratio) }
                    }
                    .background(Color.black.opacity(0.85))
                }
            }
        }
        .background(Color.mdSurfaceContainerHigh)
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .onChange(of: target) { _ in ratio = nil }
    }
}

// MARK: - A folder asset's tree

/// The folder's files and sub-folders as an outline: a folder opens and closes (all closed at first, two buttons open or close them all), a media file is previewed when tapped.
struct FolderTreeView: View {
    let tree: AssetsClient.FolderTree
    let selectedID: String?
    let onSelect: (AssetsClient.FolderEntry) -> Void

    @State private var expanded: Set<String> = []       // paths of folders that are open (everything starts closed)

    private struct Row: Identifiable {
        let entry: AssetsClient.FolderEntry
        let depth: Int
        var id: String { entry.id }
    }

    /// The entries in outline order (a folder, then what is in it), minus what is inside a closed folder.
    private var rows: [Row] {
        let byParent = Dictionary(grouping: tree.items) { ($0.path as NSString).deletingLastPathComponent }
        func children(of folder: String) -> [AssetsClient.FolderEntry] {
            (byParent[folder] ?? []).sorted {
                $0.isFolder != $1.isFolder ? $0.isFolder
                    : ($0.path as NSString).lastPathComponent.localizedStandardCompare(($1.path as NSString).lastPathComponent) == .orderedAscending
            }
        }
        var out: [Row] = []
        func walk(_ folder: String, _ depth: Int) {
            for entry in children(of: folder) {
                out.append(Row(entry: entry, depth: depth))
                if entry.isFolder && expanded.contains(entry.path) { walk(entry.path, depth + 1) }
            }
        }
        walk("", 0)
        return out
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "folder.fill").foregroundColor(.secondary)
                Text(tree.root).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                Spacer()
                // open every folder / close every folder
                Button { expanded = Set(tree.items.filter { $0.isFolder }.map { $0.path }) } label: {
                    Image(systemName: "rectangle.expand.vertical").font(.system(size: 15)).frame(width: 32, height: 28)
                }
                .buttonStyle(.plain).accessibilityLabel(Text("Expand all"))
                Button { expanded = [] } label: {
                    Image(systemName: "rectangle.compress.vertical").font(.system(size: 15)).frame(width: 32, height: 28)
                }
                .buttonStyle(.plain).accessibilityLabel(Text("Collapse all"))
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            ForEach(rows) { row in
                rowView(row)
            }
            if tree.truncated {
                Text("The folder is bigger than the app takes in one go, so only the first part was added.")
                    .font(.system(size: 11)).foregroundColor(.secondary).padding(12)
            }
        }
        .background(Color.mdSurfaceContainerHigh)
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }

    @ViewBuilder private func rowView(_ row: Row) -> some View {
        let entry = row.entry
        let name = (entry.path as NSString).lastPathComponent
        let media = MediaKind(pathExtension: (entry.path as NSString).pathExtension)
        Button {
            if entry.isFolder {
                if expanded.contains(entry.path) { expanded.remove(entry.path) } else { expanded.insert(entry.path) }
            } else {
                onSelect(entry)
            }
        } label: {
            HStack(spacing: 8) {
                if entry.isFolder {
                    Image(systemName: expanded.contains(entry.path) ? "chevron.down" : "chevron.right")
                        .font(.system(size: 11, weight: .bold)).frame(width: 14)
                    Image(systemName: "folder").foregroundColor(.accentColor)
                } else {
                    Spacer().frame(width: 14)
                    Image(systemName: media == .video ? "play.rectangle" : media == .audio ? "music.note" : "photo")
                        .foregroundColor(.secondary)
                }
                Text(name).font(.system(size: 14)).lineLimit(1)
                Spacer()
                if !entry.isFolder {
                    Text(ByteCountFormatter.string(fromByteCount: entry.size, countStyle: .binary))
                        .font(.system(size: 11)).foregroundColor(.secondary)
                }
            }
            .padding(.leading, 12 + CGFloat(row.depth) * 18).padding(.trailing, 12).padding(.vertical, 8)
            .background(selectedID == entry.id ? Color.accentColor.opacity(0.15) : Color.clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
