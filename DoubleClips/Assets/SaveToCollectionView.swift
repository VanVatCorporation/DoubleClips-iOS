import SwiftUI

/// "Save to collection" of one asset, like saving a video to a playlist: my collections with a tick on those that hold it. A tick is
/// saved at once. "New collection" asks for a name and who can see it, and makes it with the asset already in.
struct SaveToCollectionView: View {
    let asset: CommunityAsset
    @Environment(\.dismiss) private var dismiss
    @State private var packs: [CommunityPack]?
    @State private var busy: Set<String> = []
    @State private var status: String?
    @State private var errorText: String?
    @State private var making = false
    @State private var creating = false
    @State private var name = ""
    @State private var visibility: PackVisibility = .onlyMe

    private var cleanName: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if let packs {
                        ForEach(packs) { row($0) }
                        if packs.isEmpty { Text("You have no collections yet. Make your first one.").foregroundColor(.secondary) }
                    } else if errorText == nil {
                        HStack { Spacer(); ProgressView(); Spacer() }
                    }
                } header: {
                    Text(asset.title)
                } footer: {
                    if let errorText { Text(errorText).foregroundColor(.red) } else if let status { Text(status) }
                }
                if packs != nil {
                    Section {
                        if making {
                            TextField("Collection name", text: $name).submitLabel(.done).onSubmit { create() }
                            PackVisibilityPicker(selection: $visibility)
                            Button { create() } label: { if creating { ProgressView() } else { Text("Create") } }
                                .disabled(creating || cleanName.count < 2)
                            Button("Cancel", role: .cancel) { making = false }
                        } else {
                            Button { making = true } label: { Label("New collection", systemImage: "plus") }
                        }
                    }
                    .buttonStyle(.borderless)
                }
            }
            .navigationTitle("Save to collection")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .task {
                do { packs = try await AssetsClient.shared.minePacks() } catch { show(error) }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func row(_ pack: CommunityPack) -> some View {
        let isIn = pack.assetIds?.contains(asset.id) == true
        return Button { toggle(pack, !isIn) } label: {
            HStack(spacing: 12) {
                Image(systemName: isIn ? "checkmark.square.fill" : "square").foregroundColor(isIn ? .accentColor : .secondary).font(.title3)
                Text(pack.title).foregroundColor(.primary).lineLimit(2)
                Spacer()
                if busy.contains(pack.id) { ProgressView() } else {
                    Label("\(pack.assetIds?.count ?? 0)", systemImage: pack.visibilityValue.icon).font(.footnote).foregroundColor(.secondary)
                }
            }
        }
        .disabled(busy.contains(pack.id))
        .accessibilityAddTraits(isIn ? .isSelected : [])
    }

    private func toggle(_ pack: CommunityPack, _ isIn: Bool) {
        busy.insert(pack.id)
        errorText = nil
        status = nil
        Task {
            do {
                _ = try await AssetsClient.shared.setInPack(id: pack.id, asset: asset.id, isIn)
                if let at = packs?.firstIndex(where: { $0.id == pack.id }) {
                    var ids = (packs?[at].assetIds ?? []).filter { $0 != asset.id }
                    if isIn { ids.append(asset.id) }
                    packs?[at].assetIds = ids
                }
                status = Lf(isIn ? "Saved to “%@”." : "Removed from “%@”.", pack.title)
            } catch { show(error) }
            busy.remove(pack.id)
        }
    }

    private func create() {
        let title = cleanName
        guard title.count >= 2, !creating else { return }
        creating = true
        errorText = nil
        status = nil
        Task {
            do {
                try await AssetsClient.shared.createPack(title: title, description: "", tags: [], assetIds: [asset.id], commentsEnabled: true,
                                                         visibility: visibility)
                packs = try await AssetsClient.shared.minePacks()
                name = ""
                making = false
                status = Lf("Saved to “%@”.", title)
            } catch { show(error) }
            creating = false
        }
    }

    private func show(_ error: Error) {
        errorText = (error as? DriveError)?.message ?? error.localizedDescription
    }
}
