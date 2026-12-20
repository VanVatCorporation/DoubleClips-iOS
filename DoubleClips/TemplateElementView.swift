import SwiftUI

struct TemplateElementView: View {
    let template: TemplateData
    let itemWidth: CGFloat // Passed from parent
    /// Opens the template (the same as tapping the card); offered in the long-press menu.
    var onOpen: (() -> Void)? = nil
    /// "Hide this template" (leaves the Templates tab and the search; Settings > Hidden content shows it again). nil = not offered.
    var onHide: (() -> Void)? = nil
    
    var body: some View {
        VStack(spacing: 0) {
            // Preview Image Container
            ZStack(alignment: .bottomLeading) {
                // Async Loading for Preview
                AsyncImage(url: URL(string: template.templateSnapshotLink)) { phase in
                    if let image = phase.image {
                        image
                            .resizable()
                            .scaledToFill() // Fill the width
                            .frame(width: max(0, itemWidth - (Dimens.spacingXs * 2))) // Adjust width for inner padding
                            .frame(maxHeight: (itemWidth - (Dimens.spacingXs * 2)) * 16 / 9) // Cap height
                            .clipped()
                    } else if phase.error != nil {
                        Color.mdSurfaceContainer
                   
                    } else {
                        Color.mdSurfaceContainer
                    }
                }
                .background(Color.mdSurfaceContainer)
                .clipShape(RoundedRectangle(cornerRadius: Dimens.cornerMd))
                .overlay(
                    RoundedRectangle(cornerRadius: Dimens.cornerMd)
                        .stroke(Color.mdOutlineVariant, lineWidth: 0.5)
                )
                
                // Stats Overlay
                HStack(spacing: Dimens.spacingSm) {
                    StatItem(icon: "eye.fill", count: formatCount(template.viewCount))
                    StatItem(icon: "heart.fill", count: formatCount(template.heartCount))
                    StatItem(icon: "square.on.square.fill", count: formatCount(template.useCount))
                }
                .padding(.horizontal, Dimens.spacingSm)
                .padding(.vertical, Dimens.spacingXs)
                .background(Color.black.opacity(0.6))
                .cornerRadius(Dimens.cornerSm)
                .padding(Dimens.spacingSm)
            }
            .padding(Dimens.spacingXs) // Inner padding like Android margin=5dp
            
            // Template Info
            VStack(alignment: .leading, spacing: Dimens.spacingXs) {
                Text(template.templateTitle)
                    .font(.mdBodyLarge)
                    .fontWeight(.bold)
                    .foregroundColor(.mdOnSurface)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                
                HStack(spacing: Dimens.spacingSm) {
                    // Avatar
                    AsyncImage(url: URL(string: "https://account.vanvatcorp.com/api/avatar/9da1e7af-25f8-5543-8a56-5c69f8143e0f")) { phase in
                         if let image = phase.image {
                             image.resizable().aspectRatio(contentMode: .fill)
                         } else {
                             Color.mdSecondaryContainer
                         }
                    }
                    .frame(width: 20, height: 20) // Match Android 20dp
                    .clipShape(Circle())
                    .overlay(Circle().stroke(Color.mdOutline, lineWidth: 0.5))
                    
                    Text("@" + template.templateAuthor)
                        .font(.mdBodySmall)
                        .foregroundColor(.mdOnSurfaceVariant)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, Dimens.spacingXs) // Match Android margin=5dp
            .padding(.bottom, Dimens.spacingXs)
        }
        .background(Color.mdSurfaceContainerHigh) // The Card Background
        .cornerRadius(Dimens.cornerBase)
        .shadow(color: Color.black.opacity(0.1), radius: 1, x: 0, y: 1)
        .overlay(
            RoundedRectangle(cornerRadius: Dimens.cornerBase)
                .stroke(Color.mdOutlineVariant, lineWidth: 0.5)
        )
        // Removed external padding to let Grid handle spacing
        // Long press: the video (muted), title, author and the like / bookmark / use counts float up, like a project on Home.
        .contextMenu {
            if let onOpen {
                Button(action: onOpen) { Label("Open", systemImage: "play.rectangle") }
            }
            if let onHide {
                Button(role: .destructive, action: onHide) { Label("Hide this template", systemImage: "eye.slash") }
            }
        } preview: {
            TemplateHoldPreview(template: template)
        }
    }
    
    // Helper to format large numbers (e.g. 1.2k)
    func formatCount(_ count: Int) -> String {
        if count >= 1000000 {
            return String(format: "%.1fM", Double(count) / 1000000)
        } else if count >= 1000 {
            return String(format: "%.1fk", Double(count) / 1000)
        }
        return "\(count)"
    }
}

// Helper view for stats
private struct StatItem: View {
    var icon: String
    var count: String
    
    var body: some View {
        HStack(spacing: 2) {
            Image(systemName: icon)
                .resizable()
                .frame(width: Dimens.iconSizeXs, height: Dimens.iconSizeXs)
                .foregroundColor(.white)
            
            Text(count)
                .font(.mdLabelSmall)
                .foregroundColor(.white)
        }
    }
}

// MARK: - The popup asked before a template is hidden

extension View {
    /// "Hide this template?" with the same words wherever a template can be hidden (the long-press menu on the Templates tab and in the
    /// search, and the ... menu in the preview). Set `template` to ask; `onConfirm` gets the template that was asked about.
    func hideTemplateConfirmation(_ template: Binding<TemplateData?>, onConfirm: @escaping (TemplateData) -> Void) -> some View {
        confirmationDialog("Hide this template?",
                           isPresented: Binding(get: { template.wrappedValue != nil },
                                                set: { if !$0 { template.wrappedValue = nil } }),
                           titleVisibility: .visible,
                           presenting: template.wrappedValue) { asked in
            Button("Hide this template", role: .destructive) { onConfirm(asked) }
            Button("Cancel", role: .cancel) { }
        } message: { _ in
            Text("It will leave the Templates tab and the search. You can show it again in Settings > Hidden content.")
        }
    }

    /// Asks before everything a person posted is hidden on this phone.
    func hidePersonConfirmation(_ name: Binding<String?>, onConfirm: @escaping (String) -> Void) -> some View {
        confirmationDialog(Lf("Hide @%@?", name.wrappedValue ?? ""),
                           isPresented: Binding(get: { name.wrappedValue != nil }, set: { if !$0 { name.wrappedValue = nil } }),
                           titleVisibility: .visible,
                           presenting: name.wrappedValue) { asked in
            Button("Hide this person", role: .destructive) { onConfirm(asked) }
            Button("Cancel", role: .cancel) { }
        } message: { _ in
            Text("Their assets, templates and comments won't show on this phone. You can undo it in Settings > Hidden content. If you are signed in, we are told too, so we can check what they post.")
        }
    }

    /// A report could not open the mail app: says that the address was copied.
    func reportNote(_ note: Binding<String?>) -> some View {
        alert("Report", isPresented: Binding(get: { note.wrappedValue != nil }, set: { if !$0 { note.wrappedValue = nil } })) {
            Button("OK", role: .cancel) { }
        } message: { Text(note.wrappedValue ?? "") }
    }
}
