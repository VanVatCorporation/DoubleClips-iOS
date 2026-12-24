import SwiftUI

// MARK: - Search in the style pickers
//
// The search box of the transition, effect, in / out / combo and text animation pickers. Every word typed has to be somewhere in the
// tile's texts, in any order; upper case and accents don't matter ("chuyen" finds "Chuyển"). The same rules as StyleSearch.java.

enum StyleSearch {
    
    /// Lower case, without accents; dashes and underscores (in ids) read as spaces.
    static func fold(_ text: String) -> String {
        text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil).lowercased()
            .replacingOccurrences(of: "\u{0111}", with: "d")
            .replacingOccurrences(of: "-", with: " ")
            .replacingOccurrences(of: "_", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
    
    /// True when every word of `query` is in one of `texts` (as written or translated). An empty query matches everything.
    static func matches(_ query: String, _ texts: String...) -> Bool {
        let words = fold(query).split(whereSeparator: \.isWhitespace)
        guard !words.isEmpty else { return true }
        let all = texts.map { fold($0) + "\n" + fold(L($0)) }.joined(separator: "\n")
        return words.allSatisfy { all.contains($0) }
    }
}

struct StyleSearchField: View {
    @Binding var text: String
    
    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundColor(.white.opacity(0.5)).font(.system(size: 14))
            TextField("", text: $text, prompt: Text(L("Search")).foregroundColor(.white.opacity(0.5)))
                .font(.system(size: 14)).foregroundColor(.white)
                .submitLabel(.done)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            if !text.isEmpty {
                Button { text = "" } label: {
                    Image(systemName: "xmark.circle.fill").foregroundColor(.white.opacity(0.5))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text(L("Clear")))
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.white.opacity(0.08)))
    }
}

/// Shown under the box when no tile is left.
struct StyleSearchEmpty: View {
    var body: some View {
        Text(L("Nothing found"))
            .font(.system(size: 13)).foregroundColor(.white.opacity(0.6))
            .frame(maxWidth: .infinity).padding(.vertical, 24)
    }
}
