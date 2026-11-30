import Foundation
import Prism
import SwiftUI
#if os(macOS)
import AppKit
#endif

/// Foundation parses Markdown into attributed text; no HTML view or code execution is involved.
struct MarkdownDocument {
    struct ListItem {
        let id: Int
        let ordinal: Int?
        let depth: Int
    }

    struct Part {
        var text: AttributedString
        let intent: PresentationIntent?
        let listItem: ListItem?
        var showsListMarker = false

        init(text: AttributedString, intent: PresentationIntent?) {
            self.text = text
            self.intent = intent
            var item: (id: Int, ordinal: Int)?
            var ordered: Bool?
            var depth = 0
            // Components run from the innermost block to its ancestors.
            for component in intent?.components ?? [] {
                switch component.kind {
                case .listItem(let ordinal):
                    if item == nil { item = (component.identity, ordinal) }
                case .orderedList, .unorderedList:
                    depth += 1
                    if ordered == nil { ordered = component.kind == .orderedList }
                default: break
                }
            }
            if let item, let ordered {
                listItem = ListItem(id: item.id, ordinal: ordered ? item.ordinal : nil, depth: depth)
            } else {
                listItem = nil
            }
        }

        var headingLevel: Int? {
            intent?.components.compactMap { component in
                if case .header(let level) = component.kind { return level }
                return nil
            }.first
        }

        var isCode: Bool {
            intent?.components.contains { if case .codeBlock = $0.kind { return true }; return false } ?? false
        }

        var quotePrefix: String {
            intent?.components.contains { if case .blockQuote = $0.kind { return true }; return false } == true ? "▎ " : ""
        }
    }

    let parts: [Part]
    static func isMarkdown(_ syntax: String?) -> Bool { syntax == "markdown" }


    init(_ source: String) {
        guard let parsed = try? AttributedString(markdown: source), !parsed.characters.isEmpty else {
            parts = [Part(text: AttributedString(source), intent: nil)]
            return
        }
        var result: [Part] = []
        var markedItems: Set<Int> = []
        for run in parsed.runs {
            let fragment = AttributedString(parsed[run.range])
            let intent = run.presentationIntent
            if let last = result.indices.last, result[last].intent == intent {
                result[last].text.append(fragment)
            } else {
                var part = Part(text: fragment, intent: intent)
                if let item = part.listItem {
                    part.showsListMarker = markedItems.insert(item.id).inserted
                }
                result.append(part)
            }
        }
        parts = result
    }

    static func allows(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = url.host, !host.isEmpty else { return false }
        return true
    }
}

struct FormattedText: View {
    let text: String
    let syntax: String?

    var body: some View {
        Group {
            if MarkdownDocument.isMarkdown(syntax) {
                MarkdownText(source: text)
            } else {
                Text(text)
            }
        }
    }
}

#if os(macOS)
private struct LinkText: TextAttribute {}
#endif

struct MarkdownText: View {
    @Environment(\.colorScheme) private var scheme
    let source: String
    var openLink: (URL) -> OpenURLAction.Result = { _ in .systemAction }

    var body: some View {
        let document = MarkdownDocument(source)
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(document.parts.enumerated()), id: \.offset) { index, part in
                HStack(alignment: .top, spacing: Prism.Spacing.px9) {
                    if let item = part.listItem {
                        marker(item, visible: part.showsListMarker)
                    }
                    partContent(part)
                }
                .padding(.leading, CGFloat(max((part.listItem?.depth ?? 1) - 1, 0)) * (Prism.Spacing.px15 + Prism.Spacing.px9))
                .padding(.top, gap(before: part, after: index > 0 ? document.parts[index - 1] : nil))
                .accessibilityElement(children: .combine)
            }
        }
        .environment(\.openURL, OpenURLAction { url in
            MarkdownDocument.allows(url) ? openLink(url) : .discarded
        })
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // Prism 0.8 supplies the type/spacing tokens, but no SwiftUI list component.
    // A separate gutter keeps wrapped lines and continuation paragraphs under the text.
    @ViewBuilder
    private func marker(_ item: MarkdownDocument.ListItem, visible: Bool) -> some View {
        Group {
            if let ordinal = item.ordinal {
                Text("\(ordinal).").prism(Prism.Typography.bodysmall)
            } else {
                Circle()
                    .fill(PrismDarkGap.icon(scheme))
                    .frame(width: Prism.Spacing.px6, height: Prism.Spacing.px6)
                    .frame(height: Prism.Typography.bodysmall.lineHeight)
                    .accessibilityLabel("Bullet")
            }
        }
        .frame(minWidth: Prism.Spacing.px15, alignment: .trailing)
        .opacity(visible ? 1 : 0)
        .accessibilityHidden(!visible)
    }

    @ViewBuilder
    private func partContent(_ part: MarkdownDocument.Part) -> some View {
        if let level = part.headingLevel {
            Self.text(part, typography: Self.headingTypography(level))
                .prism(Self.headingTypography(level))
                .linkPointer(part)
                .accessibilityAddTraits(.isHeader)
        } else {
            Self.text(part, typography: part.isCode ? Prism.Typography.monosmall : Prism.Typography.bodysmall)
                .prism(part.isCode ? Prism.Typography.monosmall : Prism.Typography.bodysmall)
                .linkPointer(part)
        }
    }

    private func gap(before part: MarkdownDocument.Part, after previous: MarkdownDocument.Part?) -> CGFloat {
        guard let previous else { return 0 }
        if part.headingLevel != nil { return Prism.Spacing.px22 }
        if previous.headingLevel != nil { return Prism.Spacing.px13 }
        if let item = part.listItem, let prior = previous.listItem, item.id != prior.id {
            return Prism.Spacing.px9
        }
        return Prism.Spacing.px15
    }

    private static func text(_ part: MarkdownDocument.Part, typography: PrismTypography) -> Text {
        part.text.runs.reduce(Text(part.quotePrefix)) { result, run in
            var fragment = Text(AttributedString(part.text[run.range]))
            #if os(macOS)
            if let url = run.link, MarkdownDocument.allows(url) {
                fragment = fragment.customAttribute(LinkText())
            }
            #endif
            let intent = run.inlinePresentationIntent
            if intent?.contains(.stronglyEmphasized) == true {
                let strong = typography.emphasis(.strong)
                fragment = fragment.font((strong.weight > typography.weight ? strong : typography).font)
            }
            if intent?.contains(.emphasized) == true { fragment = fragment.italic() }
            if intent?.contains(.code) == true { fragment = fragment.monospaced() }
            return Text("\(result)\(fragment)")
        }
    }

    // The page title is title3; Prism has four smaller title levels.
    nonisolated static func headingTypography(_ level: Int) -> PrismTypography {
        switch level {
        case 1: Prism.Typography.title4
        case 2: Prism.Typography.title5
        case 3: Prism.Typography.title6
        default: Prism.Typography.title7
        }
    }
}

#if os(macOS)
/// Track link glyphs without intercepting selection or clicks on the text.
private final class LinkCursorView: NSView {
    var regions: [CGRect] = []
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        trackingAreas.forEach(removeTrackingArea)
        for rect in regions {
            let visible = rect.intersection(visibleRect).intersection(bounds)
            if !visible.isEmpty {
                addTrackingArea(NSTrackingArea(rect: visible, options: [.activeInKeyWindow, .mouseEnteredAndExited, .mouseMoved], owner: self))
            }
        }
    }
    override func mouseEntered(with event: NSEvent) { NSCursor.pointingHand.set() }
    override func mouseMoved(with event: NSEvent) { NSCursor.pointingHand.set() }
    override func resetCursorRects() {
        for rect in regions { addCursorRect(rect, cursor: .pointingHand) }
    }
}

private struct LinkCursorRegion: NSViewRepresentable {
    let regions: [CGRect]
    func makeNSView(context: Context) -> LinkCursorView { LinkCursorView() }
    func updateNSView(_ view: LinkCursorView, context: Context) {
        if view.regions != regions {
            view.regions = regions
            view.needsLayout = true
            view.updateTrackingAreas()
        }
        view.window?.invalidateCursorRects(for: view)
    }
}

private struct LinkPointer: ViewModifier {
    @Environment(\.isEnabled) private var isEnabled

    func body(content: Content) -> some View {
        content.overlayPreferenceValue(Text.LayoutKey.self) { layouts in
            GeometryReader { geometry in
                if isEnabled {
                    let bounds = layouts.flatMap { anchored in
                        let origin = geometry[anchored.origin]
                        return anchored.layout.flatMap { line in
                            line.compactMap { run -> CGRect? in
                                guard run[LinkText.self] != nil else { return nil }
                                return run.typographicBounds.rect.offsetBy(dx: origin.x, dy: origin.y)
                            }
                        }
                    }
                    LinkCursorRegion(regions: bounds)
                }
            }
            .allowsHitTesting(false)
        }
    }
}

private extension View {
    @ViewBuilder func linkPointer(_ part: MarkdownDocument.Part) -> some View {
        if part.text.runs.contains(where: { $0.link.map(MarkdownDocument.allows) == true }) {
            modifier(LinkPointer())
        } else {
            self
        }
    }
}
#else
private extension View {
    func linkPointer(_ part: MarkdownDocument.Part) -> some View { self }
}
#endif
