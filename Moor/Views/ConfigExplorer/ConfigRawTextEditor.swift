import SwiftUI

/// Plain text editor for files we can't parse structurally (exotic YAML,
/// unknown extensions) or for users who prefer editing whole files as
/// text. Monospaced font; surrounds the text in a bordered container
/// matching the rest of the sheet. No syntax highlighting — the parser
/// pass already tried to structure it, and a bespoke highlighter per
/// format is more surface than M8 needs.
struct ConfigRawTextEditor: View {
    @Binding var text: String
    let format: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "text.alignleft").font(.caption).foregroundStyle(.secondary)
                Text("Raw text (\(format))")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                Spacer()
            }
            TextEditor(text: $text)
                .font(.body.monospaced())
                .disableAutocorrection(true)
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.5)
                )
        }
    }
}
