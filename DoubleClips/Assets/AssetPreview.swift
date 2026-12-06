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

/// Plays a streamed video or audio with the system's controls.
struct StreamPlayerView: View {
    let target: AssetPreviewTarget
    @State private var player: AVPlayer?

    var body: some View {
        ZStack {
            if let player {
                VideoPlayer(player: player)
                if target.kind == .audio {
                    // an audio file has no picture: a note behind the controls
                    Image(systemName: "waveform").font(.system(size: 44)).foregroundColor(.secondary).allowsHitTesting(false)
                }
            } else {
                ProgressView()
            }
        }
        .onAppear { start() }
        .onChange(of: target) { _ in start() }
        .onDisappear { player?.pause(); player = nil }
    }

    private func start() {
        player?.pause()
        guard let url = target.request.url else { return }
        // The login goes along with every request the player makes (it asks for ranges of the file).
        let headers = target.request.allHTTPHeaderFields ?? [:]
        let asset = AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
        let next = AVPlayer(playerItem: AVPlayerItem(asset: asset))
        player = next
        next.play()
    }
}

/// Shows a streamed image (the request carries the login, so AsyncImage can't be used).
struct StreamImageView: View {
    let target: AssetPreviewTarget
    @State private var image: UIImage?
    @State private var failed = false

    var body: some View {
        ZStack {
            if let image {
                Image(uiImage: image).resizable().scaledToFit()
            } else if failed {
                Image(systemName: "photo").font(.system(size: 30)).foregroundColor(.secondary)
            } else {
                ProgressView()
            }
        }
        .task(id: target.id) {
            image = nil; failed = false
            do {
                let (data, _) = try await URLSession.shared.data(for: target.request)
                if let loaded = UIImage(data: data) { image = loaded } else { failed = true }
            } catch { failed = true }
        }
    }
}

/// The preview area: the player or image of `target`, with a title bar and a close button.
struct AssetPreviewPane: View {
    let target: AssetPreviewTarget
    let onClose: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(target.title).font(.system(size: 13, weight: .medium)).lineLimit(1)
                Spacer()
                Button(action: onClose) { Image(systemName: "xmark.circle.fill").foregroundColor(.secondary) }
                    .buttonStyle(.plain)
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            Group {
                switch target.kind {
                case .image: StreamImageView(target: target)
                default: StreamPlayerView(target: target)
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: target.kind == .audio ? 120 : 220)
            .background(Color.black.opacity(target.kind == .audio ? 0 : 0.85))
        }
        .background(Color.mdSurfaceContainerHigh)
        .clipShape(RoundedRectangle(cornerRadius: 16))
    }
}

// MARK: - A folder asset's tree

/// The folder's files and sub-folders as an outline: a folder opens and closes, a media file is previewed when tapped.
struct FolderTreeView: View {
    let tree: AssetsClient.FolderTree
    let selectedID: String?
    let onSelect: (AssetsClient.FolderEntry) -> Void

    @State private var collapsed: Set<String> = []      // paths of folders that are closed (everything starts open)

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
                if entry.isFolder && !collapsed.contains(entry.path) { walk(entry.path, depth + 1) }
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
                if collapsed.contains(entry.path) { collapsed.remove(entry.path) } else { collapsed.insert(entry.path) }
            } else {
                onSelect(entry)
            }
        } label: {
            HStack(spacing: 8) {
                if entry.isFolder {
                    Image(systemName: collapsed.contains(entry.path) ? "chevron.right" : "chevron.down")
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
                    Text(ByteCountFormatter.string(fromByteCount: entry.size, countStyle: .file))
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
