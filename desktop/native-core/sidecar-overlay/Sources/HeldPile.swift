import Cocoa
import SwiftUI

// Held transcriptions ("Drag to place"). When the setting is on, the core sends
// each finished dictation as a `held` message instead of pasting it. Every held
// text becomes a card that waits above the idle pill until it is dragged into a
// text field or discarded.
//
// Layout model: one pure function, `HeldPileModel.layout()`, turns the pile
// state (cards, fanned, tucked, lifted, in-flight gesture) into a slot per card
// in canvas coordinates. SwiftUI draws the slots and the hit panel uses the
// same slots for hit testing, so the click targets always match the picture.
// All motion is plain SwiftUI animation between slots.

enum HeldMetrics {
    static let maxCardWidth: CGFloat = 380
    static let maxLines = 2
    /// Keeps a one-word card grabbable; shorter text is centered in it. Same
    /// floor as the live transcript card.
    static var minTextWidth: CGFloat { TranscriptMetrics.minTextWidth }
    static var maxTextWidth: CGFloat { maxCardWidth - TranscriptMetrics.horizontalPadding * 2 }

    /// Bottom edge of the front card (canvas y) above the resting idle pill.
    static let restBottomY: CGFloat = 398
    /// Same, while the idle pill is open as the hover bar.
    static let liftedBottomY: CGFloat = 420
    /// Gap kept between the pile's click target and the front card's bottom edge.
    static let pillClearance: CGFloat = 4

    static let fanGap: CGFloat = 6
    /// Tallest the fanned list gets; older cards stay stacked behind its top card.
    static let fanBudget: CGFloat = 268
    static let deckPeek: CGFloat = 7
    static let deckScaleStep: CGFloat = 0.06
    /// Cards visible behind the front one.
    static let deckVisibleDepth = 2

    static let hitPadding: CGFloat = 6
    static let closeSize: CGFloat = 20
    /// Close button center, measured in from the card's top-leading corner.
    static let closeInset: CGFloat = 4
    static let closeHitRadius: CGFloat = 14

    static let arriveRise: CGFloat = 34
    static let dragThreshold: CGFloat = 5
    /// A downward pull only counts as a discard flick if released this soon;
    /// after that it turns into a normal drag.
    static let flickWindow: TimeInterval = 0.25
    static let flickDistance: CGFloat = 18
    static let dragImageMargin: CGFloat = 24

    /// Most lines an opened card shows at once; longer text scrolls inside it.
    static let maxExpandedLines: CGFloat = 7
    /// Line height SwiftUI really gives the transcript font: ascent and
    /// descent each rounded up. The open card's box is cut to its text, so it
    /// needs the exact figure.
    static let textLineHeight: CGFloat = {
        let font = TranscriptMetrics.nsFont
        return ceil(font.ascender) + ceil(-font.descender) + ceil(font.leading)
    }()
    static func textHeight(lines: CGFloat) -> CGFloat {
        textLineHeight * lines + TranscriptMetrics.lineSpacing * (lines - 1)
    }
    static var maxExpandedTextHeight: CGFloat { textHeight(lines: maxExpandedLines) }
    /// Depth of the soft edge where scrolled text runs out of an opened card.
    static let scrollFade: CGFloat = 18
    static let maxCards = 24
}

enum HeldMotion {
    static let settle = Animation.spring(response: 0.42, dampingFraction: 0.8)
    static let arrive = Animation.spring(response: 0.55, dampingFraction: 0.76)
    static let tuck = Animation.spring(response: 0.45, dampingFraction: 0.84)
    static let lift = Animation.spring(response: 0.3, dampingFraction: 0.7)
    static let hover = Animation.easeOut(duration: 0.16)
    static let discard = Animation.easeOut(duration: 0.24)
    static let fling = Animation.timingCurve(0.3, 0, 0.8, 0.6, duration: 0.26)
    /// A used card takes off: quick start, long glide.
    static let send = Animation.timingCurve(0.2, 0.7, 0.2, 1, duration: 0.34)
    static let sendRise: CGFloat = 56
    /// How long a leaving card stays in the tree for its exit animation.
    static let leaveDuration: TimeInterval = 0.45
}

/// Where one card is drawn. Canvas coordinates, y up (same space as the hit regions).
struct HeldSlot: Equatable {
    var center: CGPoint
    var size: CGSize
    var scale: CGFloat = 1
    var opacity: Double = 1
    var textOpacity: Double = 1
    var blur: CGFloat = 0
    var z: Double = 0

    var rect: NSRect {
        NSRect(
            x: center.x - size.width * scale / 2,
            y: center.y - size.height * scale / 2,
            width: size.width * scale,
            height: size.height * scale
        )
    }
}

/// The live transcript card a held card takes over from: its frame (canvas
/// coordinates, y up) and the text it was showing.
struct HeldOrigin: Equatable {
    var center: CGPoint
    var size: CGSize
    var text: String
}

struct HeldCard: Identifiable, Equatable {
    let id = UUID()
    /// Exactly what gets dropped.
    let text: String
    /// Single-paragraph version shown on the card.
    let preview: String
    let textSize: CGSize
    /// Height of the whole text at full width, however many lines that is.
    let fullTextHeight: CGFloat
    /// The preview cuts the text short; a click opens the card to show the rest.
    let expandable: Bool
    /// False until the arrival animation starts.
    var entered = false
    /// Set once the card is on its way out; the slot it animates to.
    var leaving: HeldSlot?
    var leaveAnimation: Animation?
    /// Set when the card continues from the live transcript card.
    let origin: HeldOrigin?
    private(set) var sameAsOrigin = false
    /// Live-card text to dissolve from, when it differs from this card's own.
    var ghostText: String? { sameAsOrigin ? nil : origin?.text }
    /// The ghost text runs past the live card's visible lines (so it is drawn
    /// bottom-aligned under a top fade). Measured once, here, not per frame.
    private(set) var ghostOverflows = false

    init(text: String, origin: HeldOrigin? = nil) {
        self.text = text
        self.origin = origin
        preview = Self.collapsed(text)
        let natural = ceil((preview as NSString).size(withAttributes: [.font: TranscriptMetrics.nsFont]).width) + 2
        // A one-line card showing the very words the live card showed is laid
        // out identically, so it needs no dissolve at all.
        if let origin {
            let same = Self.collapsed(origin.text) == preview && natural <= HeldMetrics.maxTextWidth
            sameAsOrigin = same
            if !same {
                let limit = Int(TranscriptMetrics.maxVisibleLines)
                ghostOverflows = Self.lineCount(origin.text, width: TranscriptMetrics.textWidth, limit: limit + 1) > limit
            }
        }
        let measured = Self.measure(preview, natural: natural)
        textSize = measured.size
        expandable = measured.truncated
        fullTextHeight = measured.fullHeight
    }

    /// Single paragraph: every whitespace run becomes one space.
    private static func collapsed(_ text: String) -> String {
        text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    var isMultiline: Bool { textSize.height > TranscriptMetrics.lineHeight + 1 }

    var size: CGSize {
        CGSize(
            width: textSize.width + TranscriptMetrics.horizontalPadding * 2,
            height: textSize.height + TranscriptMetrics.verticalPadding * 2
        )
    }

    /// Text box while the card is open: the whole text, up to `maxExpandedLines`.
    var expandedTextHeight: CGFloat { min(fullTextHeight, HeldMetrics.maxExpandedTextHeight) }

    var expandedSize: CGSize {
        CGSize(width: size.width, height: expandedTextHeight + TranscriptMetrics.verticalPadding * 2)
    }

    /// How far the open card's text can scroll.
    var maxScroll: CGFloat { max(0, fullTextHeight - expandedTextHeight) }

    /// Text box for the preview: hugs a short line, otherwise full width and up
    /// to `maxLines` tall. Computed up front so layout and hit testing never
    /// wait on a SwiftUI measurement pass. `natural` is the preview's one-line
    /// width.
    private static func measure(_ preview: String, natural: CGFloat)
        -> (size: CGSize, truncated: Bool, fullHeight: CGFloat)
    {
        let line = TranscriptMetrics.lineHeight
        func height(_ lines: Int) -> CGFloat {
            line * CGFloat(lines) + TranscriptMetrics.lineSpacing * CGFloat(lines - 1)
        }
        if natural <= HeldMetrics.maxTextWidth {
            return (CGSize(width: max(HeldMetrics.minTextWidth, natural), height: line), false, line)
        }
        // One pass over every line: the first `maxLines` size the preview,
        // the total sizes the opened card.
        let wrapped = wrappedLines(preview, width: HeldMetrics.maxTextWidth, widestOf: HeldMetrics.maxLines)
        let shown = min(wrapped.count, HeldMetrics.maxLines)
        let truncated = wrapped.count > HeldMetrics.maxLines
        // Hug the longest wrapped line so a short second line doesn't leave the
        // card wider than its text.
        let width = shown < HeldMetrics.maxLines || truncated
            ? HeldMetrics.maxTextWidth
            : min(HeldMetrics.maxTextWidth, ceil(wrapped.widest) + 2)
        let size = CGSize(width: max(HeldMetrics.minTextWidth, width), height: height(shown))
        guard truncated else { return (size, false, size.height) }
        return (size, true, HeldMetrics.textHeight(lines: CGFloat(wrapped.count)))
    }

    /// Lays `text` out in the transcript font at `width` and walks its lines,
    /// stopping after `limit`. Returns the line count (at least 1) and the
    /// widest of the first `widestOf` lines.
    private static func wrappedLines(_ text: String, width: CGFloat, limit: Int = .max, widestOf: Int = .max)
        -> (count: Int, widest: CGFloat)
    {
        let storage = NSTextStorage(string: text, attributes: [.font: TranscriptMetrics.nsFont])
        let container = NSTextContainer(size: CGSize(width: width, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        let manager = NSLayoutManager()
        manager.addTextContainer(container)
        storage.addLayoutManager(manager)

        var lines = 0
        var widest: CGFloat = 0
        var index = 0
        let glyphs = manager.numberOfGlyphs
        while index < glyphs, lines < limit {
            var range = NSRange()
            let used = manager.lineFragmentUsedRect(forGlyphAt: index, effectiveRange: &range)
            if lines < widestOf { widest = max(widest, used.width) }
            index = NSMaxRange(range)
            lines += 1
        }
        return (max(1, lines), widest)
    }

    /// Lines the transcript font needs for `text` at `width`, counted up to `limit`.
    static func lineCount(_ text: String, width: CGFloat, limit: Int) -> Int {
        wrappedLines(text, width: width, limit: limit).count
    }
}

struct HeldLayout {
    var slots: [UUID: HeldSlot] = [:]
    var badgeText: String?
    var badgeCenter: CGPoint = .zero
    /// Union of the grabbable card rects.
    var bounds: NSRect = .zero
}

/// Pile state. Its own object (like TranscriptModel) so hover and drag updates
/// only re-render the pile, not the whole overlay.
final class HeldPileModel: ObservableObject {
    /// Newest first: index 0 is the front card.
    @Published var cards: [HeldCard] = []
    /// Spread into a vertical list (pointer is over the pile).
    @Published var fanned = false
    /// Folded into the pill while the overlay is busy (recording, prompts).
    @Published var tucked = false
    /// Raised to clear the idle pill's hover bar.
    @Published var lifted = false
    @Published var hoveredID: UUID?
    /// Card currently represented by an AppKit drag image.
    @Published var draggingID: UUID?
    @Published var swipeID: UUID?
    @Published var swipeOffset: CGFloat = 0
    /// Distance from the pill center to the tucked count chip's leading edge.
    @Published var chipOffsetX: CGFloat = 40
    /// Card opened in place to show its whole text. One at a time.
    @Published var expandedID: UUID?
    /// How far the open card's text is scrolled.
    @Published var expandedScroll: CGFloat = 0

    /// The open card, while it is still part of the pile. A card on its way
    /// out keeps `expandedID` so it leaves looking the way it did.
    var openCard: HeldCard? {
        guard let expandedID else { return nil }
        return cards.first { $0.id == expandedID && $0.entered && $0.leaving == nil }
    }

    var count: Int { cards.reduce(0) { $0 + ($1.leaving == nil ? 1 : 0) } }
    var isEmpty: Bool { count == 0 }
    var baseY: CGFloat { lifted ? HeldMetrics.liftedBottomY : HeldMetrics.restBottomY }

    func layout() -> HeldLayout {
        var out = HeldLayout()
        let cx = OverlayLayout.panelWidth / 2
        let base = baseY
        let tuckY = OverlayLayout.activePillCenterY

        // An open card keeps the list spread, pointer or not, and always gets
        // a place in it: when the newer cards under it leave too little room,
        // the newest of them step down into the pill until it fits.
        let openID = openCard?.id
        let listed = fanned || openID != nil
        var skip = 0
        if let openID {
            var heights: [CGFloat] = []
            for card in cards where card.entered && card.leaving == nil {
                if card.id == openID {
                    heights.append(card.expandedSize.height)
                    break
                }
                heights.append(card.size.height + HeldMetrics.fanGap)
            }
            var total = heights.reduce(0, +)
            while skip < heights.count - 1, total > HeldMetrics.fanBudget {
                total -= heights[skip]
                skip += 1
            }
        }

        var cursor = base
        var anchor: (size: CGSize, bottom: CGFloat)?
        var depth = 0
        var settled = 0

        for card in cards {
            if let leaving = card.leaving {
                out.slots[card.id] = leaving
                continue
            }

            var slot: HeldSlot
            if !card.entered, let origin = card.origin {
                // Standing in for the live transcript card, frame for frame,
                // until it settles into the pile. Not tucked: it is the card
                // the user is looking at.
                out.slots[card.id] = HeldSlot(
                    center: origin.center, size: origin.size,
                    textOpacity: card.sameAsOrigin ? 1 : 0, z: 2
                )
                continue
            } else if !card.entered || settled < skip {
                // Inside the pill: waiting below its place, or (entered) stepped
                // down to make room for the open card.
                slot = HeldSlot(
                    center: CGPoint(x: cx, y: base + card.size.height / 2 - HeldMetrics.arriveRise),
                    size: card.size, scale: 0.6, opacity: 0, blur: 8, z: 1
                )
                if card.entered { settled += 1 }
            } else {
                let size = card.id == openID ? card.expandedSize : card.size
                let height = size.height
                let fits = anchor == nil
                    || (listed && depth == 0 && cursor + height - base <= HeldMetrics.fanBudget)
                if fits {
                    slot = HeldSlot(
                        center: CGPoint(x: cx, y: cursor + height / 2),
                        size: size, z: -Double(settled)
                    )
                    anchor = (size, cursor)
                    cursor += height + HeldMetrics.fanGap
                } else {
                    // Stacked behind the last listed card, peeking over its top edge.
                    let host = anchor!
                    depth += 1
                    let step = CGFloat(min(depth, HeldMetrics.deckVisibleDepth))
                    let scale = 1 - HeldMetrics.deckScaleStep * step
                    let top = host.bottom + host.size.height + HeldMetrics.deckPeek * step
                    slot = HeldSlot(
                        center: CGPoint(x: cx, y: top - host.size.height * scale / 2),
                        size: host.size, scale: scale,
                        opacity: depth <= HeldMetrics.deckVisibleDepth ? 1 : 0,
                        textOpacity: 0, z: -Double(settled)
                    )
                }
                settled += 1
                if slot.opacity > 0 {
                    out.bounds = out.bounds.isEmpty ? slot.rect : out.bounds.union(slot.rect)
                }

                if hoveredID == card.id, swipeID == nil { slot.scale *= 1.02 }
                if swipeID == card.id {
                    slot.center.y += swipeOffset
                    slot.opacity *= 1 - 0.6 * Double(min(1, max(0, -swipeOffset) / 140))
                }
                if draggingID == card.id { slot.opacity = 0 }
            }

            if tucked {
                slot.center.y = tuckY + (slot.center.y - tuckY) * 0.2
                slot.scale *= 0.45
                slot.opacity = 0
                slot.blur = 6
            }
            out.slots[card.id] = slot
        }

        if let anchor, !tucked {
            let total = count
            if depth > 0, listed {
                out.badgeText = "+\(depth)"
            } else if !listed, total > HeldMetrics.deckVisibleDepth + 1 {
                out.badgeText = "\(total)"
            }
            out.badgeCenter = CGPoint(
                x: cx + anchor.size.width / 2 - 16,
                y: anchor.bottom + anchor.size.height + 1
            )
        }
        return out
    }
}

// MARK: - Views

/// The card itself: text on glass. `solid` swaps the material for a flat fill
/// so the card can be rendered offscreen as a drag image.
struct HeldCardFace: View {
    let card: HeldCard
    var size: CGSize
    var textOpacity: Double = 1
    var solid = false
    /// Opened to show the whole text, scrolled by `scroll`.
    var expanded = false
    var scroll: CGFloat = 0
    /// Text of the live card this one continues from, and how much of it shows.
    var ghost: String?
    var ghostOpacity: Double = 0
    @Environment(\.colorScheme) private var colorScheme

    private var palette: OverlayPalette { OverlayPalette(colorScheme: colorScheme) }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: TranscriptMetrics.cornerRadius, style: .continuous)
        ZStack(alignment: .topLeading) {
            text
                .lineLimit(HeldMetrics.maxLines)
                .truncationMode(.tail)
                .frame(width: card.textSize.width, alignment: card.isMultiline ? .leading : .center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(height: card.textSize.height, alignment: .top)
                .opacity(expanded ? 0 : 1)
            if card.expandable {
                // The whole text sits under the preview, line for line, so
                // opening the card only reveals what was cut off.
                let window = max(0, size.height - TranscriptMetrics.verticalPadding * 2)
                text
                    .frame(width: card.textSize.width, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .offset(y: -scroll)
                    .frame(height: window, alignment: .top)
                    .mask(scrollMask(window: window))
                    .opacity(expanded ? 1 : 0)
            }
        }
            .padding(.horizontal, TranscriptMetrics.horizontalPadding)
            .padding(.vertical, TranscriptMetrics.verticalPadding)
            .opacity(textOpacity)
            // The text keeps its own layout; a card standing in as a deck edge
            // only changes the window it is seen through.
            .frame(width: size.width, height: size.height, alignment: .topLeading)
            .overlay {
                if let ghost {
                    // Wider and taller than the held card, so it gets its own
                    // clip a little inside the glass: while the card shrinks,
                    // the outgoing text is cut short of the border, never at it.
                    Color.clear
                        .overlay(alignment: .bottomLeading) {
                            ghostText(ghost).modifier(HeldGhostFade(progress: ghostOpacity))
                        }
                        .clipShape(shape.inset(by: 6))
                }
            }
            .clipShape(shape)
            .background(
                ZStack {
                    if solid {
                        shape.fill(palette.isDark ? Color(white: 0.13) : Color(white: 0.97))
                    } else {
                        shape.fill(palette.pillFill.opacity(palette.pillExpandedOpacity))
                        shape.fill(.thinMaterial)
                    }
                }
                .shadow(color: palette.shadow, radius: solid ? 12 : 16, y: 4)
            )
            .overlay(shape.strokeBorder(palette.border, lineWidth: 1))
    }

    private var text: some View {
        Text(verbatim: card.preview)
            .font(TranscriptMetrics.font)
            .lineSpacing(TranscriptMetrics.lineSpacing)
            .foregroundStyle(palette.text.opacity(palette.isDark ? 0.96 : 0.92))
            .multilineTextAlignment(.leading)
    }

    /// Clips the open card's text to its box, with a soft edge on whichever
    /// side still has text to scroll to.
    private func scrollMask(window: CGFloat) -> some View {
        let fade = HeldMetrics.scrollFade
        let depth = min(0.5, fade / max(1, window))
        let above = min(1, max(0, scroll) / fade)
        let below = min(1, max(0, card.maxScroll - scroll) / fade)
        return LinearGradient(
            stops: [
                .init(color: .black.opacity(1 - above), location: 0),
                .init(color: .black, location: depth),
                .init(color: .black, location: 1 - depth),
                .init(color: .black.opacity(1 - below), location: 1),
            ],
            startPoint: .top,
            endPoint: .bottom
        )
    }
}

/// Fades the outgoing live text well ahead of the card's own spring, so it is
/// gone before the shrinking card's edge reaches it.
struct HeldGhostFade: ViewModifier, @preconcurrency Animatable {
    var progress: Double
    var animatableData: Double {
        get { progress }
        set { progress = newValue }
    }

    func body(content: Content) -> some View {
        content.opacity(pow(min(1, max(0, progress)), 4))
    }
}

extension HeldCardFace {
    /// The live card's text, laid out exactly as that card drew it (same
    /// width, bottom lines showing, older lines fading at the top), so the
    /// takeover is invisible and the held text can dissolve in over it.
    private func ghostText(_ text: String) -> some View {
        let padV = TranscriptMetrics.verticalPadding
        let line = TranscriptMetrics.lineHeight
        let overflows = card.ghostOverflows
        let boxHeight = TranscriptMetrics.maxVisibleHeight + padV * 2
        return Text(verbatim: text)
            .font(TranscriptMetrics.font)
            .lineSpacing(TranscriptMetrics.lineSpacing)
            .foregroundStyle(palette.text.opacity(palette.isDark ? 0.96 : 0.92))
            .multilineTextAlignment(.leading)
            .frame(width: TranscriptMetrics.textWidth, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, TranscriptMetrics.horizontalPadding)
            .padding(.vertical, padV)
            .frame(height: overflows ? boxHeight : nil, alignment: .bottom)
            .mask(
                LinearGradient(
                    stops: overflows
                        ? [
                            .init(color: .clear, location: 0),
                            .init(color: .clear, location: padV * 0.8 / boxHeight),
                            .init(color: .black, location: (padV + line * 1.05) / boxHeight),
                            .init(color: .black, location: 1),
                        ]
                        : [.init(color: .black, location: 0), .init(color: .black, location: 1)],
                    startPoint: .top,
                    endPoint: .bottom
                )
            )
    }
}

struct HeldCardView: View {
    let card: HeldCard
    let slot: HeldSlot
    var showsClose: Bool
    var expanded = false
    var scroll: CGFloat = 0
    @Environment(\.colorScheme) private var colorScheme

    private var palette: OverlayPalette { OverlayPalette(colorScheme: colorScheme) }

    var body: some View {
        HeldCardFace(
            card: card, size: slot.size, textOpacity: slot.textOpacity,
            expanded: expanded, scroll: scroll,
            ghost: card.ghostText, ghostOpacity: card.entered ? 0 : 1
        )
            .overlay(alignment: .topLeading) {
                Image(systemName: "xmark")
                    .font(.system(size: 8.5, weight: .bold))
                    .foregroundStyle(palette.text.opacity(0.85))
                    .frame(width: HeldMetrics.closeSize, height: HeldMetrics.closeSize)
                    .background(
                        Circle()
                            .fill(palette.isDark ? Color(white: 0.24) : Color.white)
                            .shadow(color: palette.shadow, radius: 4, y: 1)
                    )
                    .overlay(Circle().strokeBorder(palette.border, lineWidth: 1))
                    .scaleEffect(showsClose ? 1 : 0.4)
                    .opacity(showsClose ? 1 : 0)
                    .offset(
                        x: HeldMetrics.closeInset - HeldMetrics.closeSize / 2,
                        y: HeldMetrics.closeInset - HeldMetrics.closeSize / 2
                    )
            }
            .scaleEffect(slot.scale)
            .blur(radius: slot.blur)
            .opacity(slot.opacity)
    }
}

struct HeldPileView: View {
    @ObservedObject var model: HeldPileModel
    @Environment(\.colorScheme) private var colorScheme

    private var palette: OverlayPalette { OverlayPalette(colorScheme: colorScheme) }

    var body: some View {
        let layout = model.layout()
        let height = OverlayLayout.panelHeight

        ZStack(alignment: .topLeading) {
            ForEach(Array(model.cards.enumerated()), id: \.element.id) { index, card in
                if let slot = layout.slots[card.id] {
                    HeldCardView(
                        card: card,
                        slot: slot,
                        showsClose: model.hoveredID == card.id
                            && model.swipeID == nil && model.draggingID == nil && card.leaving == nil,
                        expanded: model.expandedID == card.id,
                        scroll: model.expandedID == card.id ? model.expandedScroll : 0
                    )
                    .position(x: slot.center.x, y: height - slot.center.y)
                    .animation(card.leaveAnimation, value: card.leaving)
                    .zIndex(slot.z)
                    // Cards further back start a beat later, so the pile
                    // unfolds instead of moving as one block.
                    .transaction { transaction in
                        if let animation = transaction.animation, index > 0 {
                            transaction.animation = animation.delay(Double(min(index, 6)) * 0.018)
                        }
                    }
                }
            }

            badge(layout)
            chip
        }
        .frame(width: OverlayLayout.panelWidth, height: height)
        .allowsHitTesting(false)
    }

    /// Count on the deck when it holds more cards than it shows edges for.
    private func badge(_ layout: HeldLayout) -> some View {
        let shown = layout.badgeText != nil
        return Text(layout.badgeText ?? "")
            .font(.system(size: 10.5, weight: .bold, design: .rounded))
            .monospacedDigit()
            .foregroundStyle(palette.actionText)
            .padding(.horizontal, 6)
            .frame(minWidth: 18, minHeight: 18)
            .background(Capsule().fill(palette.actionFill).shadow(color: palette.shadow, radius: 4, y: 1))
            .fixedSize()
            .scaleEffect(shown ? 1 : 0.4)
            .opacity(shown ? 1 : 0)
            .position(x: layout.badgeCenter.x, y: OverlayLayout.panelHeight - layout.badgeCenter.y)
            .zIndex(10)
    }

    /// While the pile is tucked away, a small count stays beside the pill.
    private var chip: some View {
        // Only cards that have settled count: one still standing in for the
        // live card is not in the pile yet.
        let settled = model.cards.reduce(0) { $0 + ($1.entered && $1.leaving == nil ? 1 : 0) }
        let shown = model.tucked && settled > 0
        return HStack(spacing: 4) {
            Image(systemName: "square.stack.fill")
                .font(.system(size: 9.5, weight: .semibold))
            Text("\(max(1, settled))")
                .font(.system(size: 11, weight: .semibold, design: .rounded))
                .monospacedDigit()
        }
        .foregroundStyle(palette.secondaryText)
        .padding(.horizontal, 9)
        .frame(height: 24)
        .background(
            ZStack {
                Capsule().fill(palette.pillFill.opacity(palette.pillExpandedOpacity))
                Capsule().fill(.thinMaterial)
            }
            .shadow(color: palette.shadow, radius: 10, y: 3)
        )
        .overlay(Capsule().strokeBorder(palette.border, lineWidth: 1))
        .fixedSize()
        .scaleEffect(shown ? 1 : 0.4)
        .blur(radius: shown ? 0 : 5)
        .opacity(shown ? 1 : 0)
        // Leading edge sits `chipOffsetX` right of the pill center; hidden, it
        // rests inside the pill.
        .frame(width: 0, height: 0, alignment: .leading)
        .position(
            x: OverlayLayout.panelWidth / 2 + (shown ? model.chipOffsetX : 0),
            y: OverlayLayout.panelHeight - OverlayLayout.activePillCenterY
        )
        .zIndex(11)
    }
}

// MARK: - Controller

/// Owns the pile's click target and turns mouse input into pile changes:
/// hover fans the pile, a click opens a long card in place, a drag starts an
/// AppKit dragging session carrying the text, a quick downward flick or the
/// close button discards.
@MainActor
final class HeldPileController: NSObject, NSDraggingSource {
    let model: HeldPileModel
    /// Called when the pile gains or loses a card.
    var onChange: (() -> Void)?

    private let hitPanel = OverlayHitPanel()
    private weak var parent: NSWindow?
    private var canvasOriginY: CGFloat = 0
    private var hitEnabled = false
    /// Last `sync` arguments, to skip the ~30 Hz repeats during a recording.
    private var lastSync: (parent: ObjectIdentifier, canvasOriginY: CGFloat, enabled: Bool, tucked: Bool,
                           lifted: Bool, chipOffsetX: CGFloat)?
    private var pointerInside = false
    /// Largest click target since the pointer came in. Keeps the list open when
    /// it shrinks under the pointer (a card above the others was removed).
    private var stickyRegion: NSRect?
    /// Watch for a click anywhere else while a card is open.
    private var clickAwayMonitors: [Any] = []

    private enum Gesture {
        case none
        case pressed(id: UUID, start: NSPoint, onClose: Bool)
        case swiping(id: UUID, start: NSPoint, began: TimeInterval)
        case dragging(id: UUID)
    }
    private var gesture: Gesture = .none

    private enum Removal { case close, flick, dropped, used }

    init(model: HeldPileModel) {
        self.model = model
        super.init()
        let view = hitPanel.hitView
        view.onHover = { [weak self] _ in self?.reconcileHover() }
        view.onMoved = { [weak self] _ in self?.updateHoveredCard() }
        view.onDown = { [weak self] event in self?.mouseDown(event) }
        view.onDragged = { [weak self] event in self?.mouseDragged(event) }
        view.onUp = { [weak self] event in self?.mouseUp(event) }
        view.onScroll = { [weak self] event in self?.scrolled(event) }
    }

    var isEmpty: Bool { model.isEmpty }

    /// True while the overlay must stay on its display: a card is being
    /// handled, or the pointer is on the pile.
    var holdsScreen: Bool {
        guard !model.isEmpty else { return false }
        if case .none = gesture { return pointerInside || model.openCard != nil }
        return true
    }

    /// Top of the space the idle pill's click target may use (canvas y).
    func pillCeiling(lifted: Bool) -> CGFloat? {
        guard !model.isEmpty else { return nil }
        return (lifted ? HeldMetrics.liftedBottomY : HeldMetrics.restBottomY) - HeldMetrics.pillClearance
    }

    /// Adds a held card. `origin` is the live transcript card it continues
    /// from, if that card is still on screen. Returns false for empty text.
    @discardableResult
    func add(_ text: String, from origin: HeldOrigin? = nil) -> Bool {
        guard text.contains(where: { !$0.isWhitespace }) else { return false }
        model.cards.insert(HeldCard(text: text, origin: origin), at: 0)
        if model.count > HeldMetrics.maxCards,
           let oldest = model.cards.lastIndex(where: { $0.leaving == nil }) {
            model.cards.remove(at: oldest)
            // The core counts held cards; tell it this one is gone.
            sendEvent("held_discarded")
            watchClickAway()
        }
        enterPending()
        onChange?()
        return true
    }

    /// Uses the newest card (the paste shortcut): it lifts off the pile and its
    /// text goes back to the core as `held_paste`. Returns false when nothing
    /// is held.
    @discardableResult
    func popFront() -> Bool {
        guard let card = model.cards.first(where: { $0.leaving == nil && $0.id != model.draggingID }) else {
            return false
        }
        remove(card.id, as: .used)
        return true
    }

    /// Follows the overlay's own state. Called on every overlay update, so it
    /// only touches the model when something changed.
    func sync(parent: NSWindow, canvasOriginY: CGFloat, enabled: Bool, tucked: Bool, lifted: Bool, chipOffsetX: CGFloat) {
        let args = (ObjectIdentifier(parent), canvasOriginY, enabled, tucked, lifted, chipOffsetX)
        // Nothing changed and the pile takes no clicks: the hit panel is
        // already hidden, so there is nothing to redo.
        if let lastSync, lastSync == args, self.parent === parent,
           !hitEnabled || model.isEmpty || model.tucked {
            return
        }
        lastSync = args
        self.parent = parent
        self.canvasOriginY = canvasOriginY
        hitEnabled = enabled

        if model.chipOffsetX != chipOffsetX {
            withAnimation(HeldMotion.tuck) { model.chipOffsetX = chipOffsetX }
        }
        if model.tucked != tucked {
            if tucked {
                pointerInside = false
                stickyRegion = nil
                if case .swiping = gesture { gesture = .none }
            }
            withAnimation(HeldMotion.tuck) {
                model.tucked = tucked
                if tucked {
                    model.fanned = false
                    model.expandedID = nil
                    model.expandedScroll = 0
                    model.hoveredID = nil
                    model.swipeID = nil
                    model.swipeOffset = 0
                }
            }
            if tucked { watchClickAway() } else { enterPending() }
        }
        if model.lifted != lifted {
            withAnimation(HeldMotion.lift) { model.lifted = lifted }
        }
        refreshHitRegion()
    }

    /// Settles hover on where the pointer really is. The click target resizes
    /// as the pile fans, which can swallow or fake enter/exit events.
    func reconcileHover() {
        guard case .none = gesture, !model.isEmpty, !model.tucked else { return }
        let inside = hitPanel.isVisible && NSMouseInRect(NSEvent.mouseLocation, hitPanel.frame, false)
        if pointerInside != inside {
            pointerInside = inside
            if !inside { stickyRegion = nil }
            withAnimation(HeldMotion.settle) {
                model.fanned = inside
                if !inside { model.hoveredID = nil }
            }
            refreshHitRegion()
        }
        if inside { updateHoveredCard() }
    }

    // MARK: Opening a card

    /// Opens `id` in place to show its whole text, closing any other; nil closes.
    private func setExpanded(_ id: UUID?) {
        guard model.expandedID != id else { return }
        withAnimation(HeldMotion.settle) {
            model.expandedID = id
            model.expandedScroll = 0
        }
        watchClickAway()
        refreshHitRegion()
    }

    /// A click on a card: opens it if its text is cut short, closes it if it
    /// was the open one. A click on any other card closes the open one.
    private func clicked(_ id: UUID) {
        guard model.expandedID != id,
              let card = model.cards.first(where: { $0.id == id }), card.expandable else {
            setExpanded(nil)
            return
        }
        setExpanded(id)
    }

    /// While a card is open, a press anywhere outside the pile closes it. The
    /// press itself is only observed, never consumed.
    private func watchClickAway() {
        let open = model.openCard != nil
        if open, clickAwayMonitors.isEmpty {
            let mask: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
            if let monitor = NSEvent.addGlobalMonitorForEvents(matching: mask, handler: { [weak self] _ in
                DispatchQueue.main.async { self?.setExpanded(nil) }
            }) {
                clickAwayMonitors.append(monitor)
            }
            if let monitor = NSEvent.addLocalMonitorForEvents(matching: mask, handler: { [weak self] event in
                if let self, event.window !== self.hitPanel { self.setExpanded(nil) }
                return event
            }) {
                clickAwayMonitors.append(monitor)
            }
        } else if !open, !clickAwayMonitors.isEmpty {
            clickAwayMonitors.forEach(NSEvent.removeMonitor)
            clickAwayMonitors.removeAll()
        }
    }

    private func scrolled(_ event: NSEvent) {
        guard case .none = gesture, let card = model.openCard, card.maxScroll > 0,
              let point = canvasPoint(NSEvent.mouseLocation),
              let slot = model.layout().slots[card.id], slot.rect.contains(point) else { return }
        let delta = event.hasPreciseScrollingDeltas
            ? event.scrollingDeltaY
            : event.scrollingDeltaY * (HeldMetrics.textLineHeight + TranscriptMetrics.lineSpacing)
        let next = min(card.maxScroll, max(0, model.expandedScroll - delta))
        if next != model.expandedScroll { model.expandedScroll = next }
    }

    #if DEBUG
    /// Demo hook (scripts/held-demo.sh): opens the card `index` places from the
    /// front, scrolled by `scroll`; a nil or unknown index closes the open one.
    func debugExpand(index: Int?, scroll: CGFloat) {
        let settled = model.cards.filter { $0.entered && $0.leaving == nil }
        guard let index, settled.indices.contains(index), settled[index].expandable else {
            setExpanded(nil)
            return
        }
        let card = settled[index]
        setExpanded(card.id)
        withAnimation(HeldMotion.settle) {
            model.expandedScroll = min(card.maxScroll, max(0, scroll))
        }
    }
    #endif

    // MARK: Arrival and removal

    /// Starts the rise-out-of-the-pill animation for cards that have not shown
    /// yet. Waits while tucked so a new card arrives once the pile is back.
    private func enterPending() {
        guard !model.tucked, model.cards.contains(where: { !$0.entered }) else { return }
        // One beat later, so the card is drawn in its starting place first.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak self] in
            guard let self, !self.model.tucked else { return }
            withAnimation(HeldMotion.arrive) {
                for index in self.model.cards.indices where !self.model.cards[index].entered {
                    self.model.cards[index].entered = true
                }
            }
            self.refreshHitRegion()
            self.onChange?()
        }
    }

    private func remove(_ id: UUID, as removal: Removal) {
        guard let index = model.cards.firstIndex(where: { $0.id == id }),
              model.cards[index].leaving == nil,
              var slot = model.layout().slots[id] else { return }

        // Exactly one event per card that leaves (the core keeps a count),
        // and the exit that goes with it.
        let animation: Animation
        switch removal {
        case .used:
            sendEvent("held_paste", text: model.cards[index].text)
            // Up and out, toward where the text is going. Reads as "sent",
            // unlike a discard, which shrinks in place or drops off the bottom.
            slot.center.y += HeldMotion.sendRise
            slot.scale *= 0.9
            slot.opacity = 0
            slot.blur = 5
            animation = HeldMotion.send
        case .close:
            sendEvent("held_discarded")
            slot.scale *= 0.82
            slot.opacity = 0
            slot.blur = 8
            animation = HeldMotion.discard
        case .flick:
            sendEvent("held_discarded")
            slot.center.y -= 150
            slot.opacity = 0
            slot.blur = 3
            animation = HeldMotion.fling
        case .dropped:
            sendEvent("held_dropped")
            // Already hidden behind its drag image; the others just close the gap.
            slot.opacity = 0
            animation = HeldMotion.settle
        }
        slot.z = removal == .used ? 5 : -100

        // The exit runs on its own curve (see HeldPileView); the rest of the
        // pile closes the gap on the usual spring.
        withAnimation(HeldMotion.settle) {
            model.cards[index].leaveAnimation = animation
            model.cards[index].leaving = slot
            if model.hoveredID == id { model.hoveredID = nil }
            if model.swipeID == id {
                model.swipeID = nil
                model.swipeOffset = 0
            }
            if model.draggingID == id { model.draggingID = nil }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + HeldMotion.leaveDuration) { [weak self] in
            guard let self else { return }
            self.model.cards.removeAll { $0.id == id }
            if self.model.expandedID == id {
                self.model.expandedID = nil
                self.model.expandedScroll = 0
            }
        }
        watchClickAway()
        if model.isEmpty {
            pointerInside = false
            stickyRegion = nil
            model.fanned = false
        }
        refreshHitRegion()
        onChange?()
    }

    // MARK: Hit testing

    private func refreshHitRegion() {
        guard let parent else { return }
        guard hitEnabled, !model.isEmpty, !model.tucked else {
            stickyRegion = nil
            hitPanel.apply(parent: parent, region: .zero)
            return
        }
        let bounds = model.layout().bounds
        guard !bounds.isEmpty else {
            hitPanel.apply(parent: parent, region: .zero)
            return
        }
        var region = bounds.insetBy(dx: -HeldMetrics.hitPadding, dy: -HeldMetrics.hitPadding)
        if pointerInside, let stickyRegion { region = region.union(stickyRegion) }
        // Never reach down into the pill's own click target.
        let floor = model.baseY - HeldMetrics.pillClearance
        if region.minY < floor {
            region.size.height = max(0, region.maxY - floor)
            region.origin.y = floor
        }
        if pointerInside { stickyRegion = region }
        hitPanel.apply(parent: parent, region: region.offsetBy(dx: 0, dy: canvasOriginY))
    }

    private func canvasPoint(_ screenPoint: NSPoint) -> NSPoint? {
        guard let parent else { return nil }
        let point = parent.convertPoint(fromScreen: screenPoint)
        return NSPoint(x: point.x, y: point.y - canvasOriginY)
    }

    private func isOnClose(_ point: NSPoint, slot: HeldSlot) -> Bool {
        let rect = slot.rect
        let center = NSPoint(x: rect.minX + HeldMetrics.closeInset, y: rect.maxY - HeldMetrics.closeInset)
        return hypot(point.x - center.x, point.y - center.y) <= HeldMetrics.closeHitRadius
    }

    /// Front-most card under a canvas point, and whether the point is on its close button.
    private func target(at point: NSPoint) -> (id: UUID, onClose: Bool)? {
        let slots = model.layout().slots
        if let hovered = model.hoveredID, let slot = slots[hovered], isOnClose(point, slot: slot) {
            return (hovered, true)
        }
        for card in model.cards where card.entered && card.leaving == nil {
            guard let slot = slots[card.id], slot.opacity > 0.5 else { continue }
            if slot.rect.insetBy(dx: -2, dy: -2).contains(point) { return (card.id, false) }
        }
        return nil
    }

    private func updateHoveredCard() {
        guard case .none = gesture, let point = canvasPoint(NSEvent.mouseLocation) else { return }
        let id = target(at: point)?.id
        if model.hoveredID != id {
            withAnimation(HeldMotion.hover) { model.hoveredID = id }
        }
    }

    // MARK: Mouse

    private func mouseDown(_ event: NSEvent) {
        guard case .none = gesture else { return }
        guard let point = canvasPoint(NSEvent.mouseLocation), let hit = target(at: point) else {
            // On the pile's click target but on no card.
            setExpanded(nil)
            return
        }
        gesture = .pressed(id: hit.id, start: NSEvent.mouseLocation, onClose: hit.onClose)
    }

    private func mouseDragged(_ event: NSEvent) {
        let mouse = NSEvent.mouseLocation
        switch gesture {
        case .pressed(let id, let start, let onClose):
            guard !onClose else { return }
            let dx = mouse.x - start.x
            let dy = mouse.y - start.y
            guard hypot(dx, dy) > HeldMetrics.dragThreshold else { return }
            if dy < 0, -dy > abs(dx) {
                // Heading for the screen edge: follow the pointer and wait to
                // see whether this is a flick (discard) or a slow drag.
                gesture = .swiping(id: id, start: start, began: event.timestamp)
                model.hoveredID = nil
                model.swipeID = id
                model.swipeOffset = dy
            } else {
                beginDrag(id, event: event)
            }

        case .swiping(let id, let start, let began):
            let dx = mouse.x - start.x
            let dy = mouse.y - start.y
            if event.timestamp - began > HeldMetrics.flickWindow || abs(dx) > 36 || dy > 0 {
                // Not a flick after all. Hand the card to a real drag from
                // where it is now.
                beginDrag(id, event: event)
            } else {
                model.swipeOffset = dy
            }

        case .none, .dragging:
            break
        }
    }

    private func mouseUp(_ event: NSEvent) {
        let mouse = NSEvent.mouseLocation
        switch gesture {
        case .pressed(let id, _, let onClose):
            gesture = .none
            if !onClose {
                // Released without moving: a click.
                clicked(id)
            } else if let point = canvasPoint(mouse),
                      let slot = model.layout().slots[id], isOnClose(point, slot: slot) {
                remove(id, as: .close)
            }

        case .swiping(let id, let start, let began):
            gesture = .none
            let pulled = start.y - mouse.y
            if event.timestamp - began <= HeldMetrics.flickWindow, pulled >= HeldMetrics.flickDistance {
                remove(id, as: .flick)
            } else {
                withAnimation(HeldMotion.settle) {
                    model.swipeID = nil
                    model.swipeOffset = 0
                }
            }

        case .dragging:
            // The dragging session reports its own end.
            return

        case .none:
            break
        }
        reconcileHover()
    }

    // MARK: Drag out

    private func beginDrag(_ id: UUID, event: NSEvent) {
        guard let parent,
              let card = model.cards.first(where: { $0.id == id }),
              let slot = model.layout().slots[id],
              let image = dragImage(for: card, size: slot.size, in: parent) else {
            gesture = .none
            model.swipeID = nil
            model.swipeOffset = 0
            return
        }

        let item = NSPasteboardItem()
        item.setString(card.text, forType: .string)
        let draggingItem = NSDraggingItem(pasteboardWriter: item)

        // The image starts exactly over the card, shadow margin included.
        let view = hitPanel.hitView
        var frame = slot.rect.offsetBy(dx: 0, dy: canvasOriginY)
        frame = parent.convertToScreen(frame)
        frame = hitPanel.convertFromScreen(frame)
        frame = view.convert(frame, from: nil)
        let margin = HeldMetrics.dragImageMargin * slot.scale
        draggingItem.setDraggingFrame(frame.insetBy(dx: -margin, dy: -margin), contents: image)

        gesture = .dragging(id: id)
        // Hide the card in place (no animation); its slot stays reserved so a
        // cancelled drag can slide back into it.
        model.hoveredID = nil
        model.draggingID = id
        model.swipeID = nil
        model.swipeOffset = 0

        let session = view.beginDraggingSession(with: [draggingItem], event: event, source: self)
        session.animatesToStartingPositionsOnCancelOrFail = true
        session.draggingFormation = .none
        // The pile's click-catching window sits over whatever is just above the
        // pill (often a chat composer). Drops land on the top window under the
        // cursor, so let the drag see through it until the session ends.
        hitPanel.ignoresMouseEvents = true
    }

    private func dragImage(for card: HeldCard, size: CGSize, in window: NSWindow) -> NSImage? {
        let dark = window.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        // An open card is dragged as it looks: open, at its scroll position.
        let open = model.openCard?.id == card.id
        let content = HeldCardFace(
            card: card, size: open ? size : card.size, solid: true,
            expanded: open, scroll: open ? model.expandedScroll : 0
        )
            .padding(HeldMetrics.dragImageMargin)
            .environment(\.colorScheme, dark ? .dark : .light)
        let renderer = ImageRenderer(content: content)
        renderer.scale = window.backingScaleFactor
        return renderer.nsImage
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        context == .outsideApplication ? .copy : []
    }

    func draggingSession(_ session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        hitPanel.ignoresMouseEvents = false
        guard case .dragging(let id) = gesture else { return }
        gesture = .none
        if operation.isEmpty {
            // Cancelled: AppKit already slid the image back onto the slot.
            model.draggingID = nil
        } else {
            remove(id, as: .dropped)
        }
        reconcileHover()
    }
}
