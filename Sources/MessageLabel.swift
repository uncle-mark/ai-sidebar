import AppKit

final class MessageLabel: NSTextField {
    var markdown = "" {
        didSet { attributedStringValue = Self.render(markdown) }
    }

    private static func render(_ source: String) -> NSAttributedString {
        let base: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 14),
            .foregroundColor: NSColor(srgbRed: 245/255, green: 247/255, blue: 1, alpha: 1)
        ]
        guard let parsed = try? AttributedString(markdown: source), !parsed.characters.isEmpty else {
            return NSAttributedString(string: source, attributes: base)
        }
        let output = NSMutableAttributedString()
        var lastBlock: Int?
        var lastListItem: Int?
        var lastTableRow: Int?
        for run in parsed.runs {
            let components = run.presentationIntent?.components ?? []
            let inline = run.inlinePresentationIntent ?? []
            var size: CGFloat = 14
            var bold = inline.contains(.stronglyEmphasized)
            var code = inline.contains(.code)
            var prefix = ""
            var listItem: Int?
            var tableRow: Int?
            var ordered = false
            for component in components.reversed() {
                switch component.kind {
                case let .header(level):
                    size = CGFloat(max(15, 23 - level * 2))
                    bold = true
                case .codeBlock: code = true
                case .orderedList: ordered = true
                case .unorderedList: ordered = false
                case let .listItem(ordinal):
                    if listItem != nil { prefix = "    " }
                    listItem = component.identity
                    prefix += ordered ? "\(ordinal). " : "• "
                case .blockQuote: prefix += "│ "
                case .tableHeaderRow:
                    bold = true
                    tableRow = component.identity
                case .tableRow: tableRow = component.identity
                default: break
                }
            }
            if let block = components.first?.identity, block != lastBlock {
                if output.length > 0 {
                    let separator = tableRow != nil && tableRow == lastTableRow ? "  │  " :
                        (listItem != nil || tableRow != nil || output.string.hasSuffix("\n") ? "\n" : "\n\n")
                    output.append(NSAttributedString(string: separator, attributes: base))
                }
                if listItem == nil || listItem != lastListItem {
                    output.append(NSAttributedString(string: prefix, attributes: base))
                }
                lastBlock = block
                lastListItem = listItem
                lastTableRow = tableRow
            }
            var attributes = base
            let weight: NSFont.Weight = bold ? .bold : .regular
            var font = code ? NSFont.monospacedSystemFont(ofSize: 13, weight: weight) : .systemFont(ofSize: size, weight: weight)
            if inline.contains(.emphasized) { font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask) }
            attributes[.font] = font
            if code { attributes[.backgroundColor] = NSColor.black.withAlphaComponent(0.20) }
            if inline.contains(.strikethrough) { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            if let url = run.link {
                attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue
                if ["http", "https", "mailto"].contains(url.scheme?.lowercased() ?? "") { attributes[.link] = url }
            }
            let lineBreak = inline.contains(.softBreak) || inline.contains(.lineBreak)
            let text = lineBreak ? "\n" : String(parsed[run.range].characters)
            output.append(NSAttributedString(string: text, attributes: attributes))
        }
        return output
    }
}
