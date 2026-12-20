import Cocoa
import SwiftUI

// Live transcript card shown above the pill while a streaming model is recording.
//
// Layout model: the full transcript is laid out once as a single Text (stable
// word wrapping, no per-word views). A TextRenderer then draws every word with
// its own reveal state (opacity, blur, rise, brightness). The visible window is
// driven by one analytic spring, `shownHeight`, that chases the laid-out text
// height. The card is `min(shownHeight, maxVisible)` tall and the text sits at
// `visibleHeight - shownHeight`, so line positions only ever depend on the
// spring: a new line slides in from the bottom while the card grows, and once
// the card is full the text scrolls up under a soft top fade.

enum TranscriptMetrics {
    static let cardWidth: CGFloat = 440
    static let horizontalPadding: CGFloat = 18
    static let verticalPadding: CGFloat = 11
    static let cornerRadius: CGFloat = 20
    static let fontSize: CGFloat = 15
    static let lineSpacing: CGFloat = 3
    static let maxVisibleLines: CGFloat = 3

    static var textWidth: CGFloat { cardWidth - horizontalPadding * 2 }
    /// Narrowest the text area gets, so a single short word still reads as a card.
    static let minTextWidth: CGFloat = 28

    /// AppKit twin of `font`, for measuring text outside SwiftUI.
    nonisolated(unsafe) static let nsFont = NSFont.systemFont(ofSize: fontSize, weight: .medium)

    /// Natural line height of the system font at `fontSize` (what SwiftUI Text uses).
    static let lineHeight: CGFloat = ceil(NSLayoutManager().defaultLineHeight(for: nsFont))

    static var maxVisibleHeight: CGFloat {
        lineHeight * maxVisibleLines + lineSpacing * (maxVisibleLines - 1)
    }

    static var font: Font { .system(size: fontSize, weight: .medium) }
}

// MARK: - Analytic spring

/// Closed-form damped spring. Sampling is a pure function of time, so it can be
/// evaluated from a TimelineView without integrating state, and retargeting
/// mid-flight keeps position and velocity continuous.
struct SpringTrack: Equatable {
    private(set) var target: Double
    private var origin: Double
    private var velocity: Double
    private var start: Double
    var response: Double = 0.46
    var dampingFraction: Double = 0.84

    init(_ value: Double) {
        target = value
        origin = value
        velocity = 0
        start = 0
    }

    func sample(at time: Double) -> (value: Double, velocity: Double) {
        let x0 = origin - target
        if abs(x0) < 0.0001 && abs(velocity) < 0.0001 { return (target, 0) }
        let t = max(0, time - start)
        if t > response * 6 { return (target, 0) }

        let w0 = 2 * Double.pi / response
        let z = dampingFraction
        if z < 1 {
            let wd = w0 * (1 - z * z).squareRoot()
            let a = x0
            let b = (velocity + z * w0 * x0) / wd
            let decay = exp(-z * w0 * t)
            let c = cos(wd * t)
            let s = sin(wd * t)
            let x = decay * (a * c + b * s)
            let v = decay * (-z * w0 * (a * c + b * s) + (-a * wd * s + b * wd * c))
            return (target + x, v)
        } else {
            let a = x0
            let b = velocity + w0 * x0
            let decay = exp(-w0 * t)
            let x = (a + b * t) * decay
            let v = (b - w0 * (a + b * t)) * decay
            return (target + x, v)
        }
    }

    func value(at time: Double) -> Double { sample(at: time).value }

    mutating func retarget(_ newTarget: Double, at time: Double) {
        guard newTarget != target else { return }
        let current = sample(at: time)
        origin = current.value
        velocity = current.velocity
        start = time
        target = newTarget
    }

    mutating func jump(to value: Double) {
        target = value
        origin = value
        velocity = 0
    }
}

// MARK: - Word model

enum WordReveal {
    /// A word that did not exist before: rises in from a blur.
    case appear
    /// A tentative word replaced by a different one: dissolves in place.
    case revise
    /// A word that grew (subword streaming, "hel" -> "hello"): quick in-place settle.
    case extend

    var duration: Double {
        switch self {
        case .appear: return 0.58
        case .revise: return 0.34
        case .extend: return 0.24
        }
    }

    var startOpacity: Double {
        switch self {
        case .appear: return 0
        case .revise: return 0.18
        case .extend: return 0.6
        }
    }

    var startBlur: Double {
        switch self {
        case .appear: return 6
        case .revise: return 3.5
        case .extend: return 1.5
        }
    }

    var startRise: Double {
        switch self {
        case .appear: return 6
        case .revise, .extend: return 0
        }
    }
}

struct TranscriptWord: Equatable {
    /// Display text including one trailing space (except possibly the last word).
    var text: String
    /// Word without surrounding whitespace, used for diffing.
    var core: String
    var birth: Double
    var reveal: WordReveal
    /// Time the word became committed; `-infinity` when it arrived committed, nil while tentative.
    var committedAt: Double?
}

/// Live transcript state. Kept separate from OverlayState so ~15 Hz text
/// updates only re-render the card, not the whole overlay.
final class TranscriptModel: ObservableObject {
    @Published private(set) var words: [TranscriptWord] = []

    static let appearStagger: Double = 0.035
    static let maxStagger: Double = 0.28
    static let commitStagger: Double = 0.03

    var isEmpty: Bool { words.isEmpty }

    func reset() {
        if !words.isEmpty { words = [] }
    }

    func update(committed: String, tentative: String, now: Double) {
        let full = committed + tentative
        let leading = full.prefix(while: { $0.isWhitespace }).count
        let trimmed = String(full.dropFirst(leading))
        let committedCount = max(0, committed.count - leading)
        let tokens = Self.tokenize(trimmed)

        let old = words
        let newCores = tokens.map(\.core)

        // Longest common prefix, then an LCS over the (short) tails so a single
        // revised word does not re-animate the words after it.
        var prefix = 0
        while prefix < old.count, prefix < newCores.count, old[prefix].core == newCores[prefix] {
            prefix += 1
        }
        let matches = Self.matchTails(old: old, new: newCores, from: prefix)

        var result: [TranscriptWord] = []
        result.reserveCapacity(tokens.count)
        var appearIndex = 0
        var commitIndex = 0

        for (i, token) in tokens.enumerated() {
            let isCommitted = token.end <= committedCount
            let oldIndex: Int? = i < prefix ? i : matches[i]

            if let oldIndex {
                var word = old[oldIndex]
                word.text = token.text
                if isCommitted, word.committedAt == nil {
                    word.committedAt = now + Double(commitIndex) * Self.commitStagger
                    commitIndex += 1
                }
                result.append(word)
                continue
            }

            let reveal: WordReveal
            if i < old.count {
                let previous = old[i].core
                reveal = (!previous.isEmpty && token.core.hasPrefix(previous)) ? .extend : .revise
            } else {
                reveal = .appear
            }
            let stagger = min(Double(appearIndex) * Self.appearStagger, Self.maxStagger)
            appearIndex += 1
            result.append(TranscriptWord(
                text: token.text,
                core: token.core,
                birth: now + stagger,
                reveal: reveal,
                committedAt: isCommitted ? -.infinity : nil
            ))
        }

        if result != words { words = result }
    }

    private struct Token {
        let text: String
        let core: String
        /// Character offset (in the trimmed text) just past the word's last non-space character.
        let end: Int
    }

    private static func tokenize(_ text: String) -> [Token] {
        var tokens: [Token] = []
        var core = ""
        var trailingSpace = false
        var offset = 0
        var coreEnd = 0

        func flush() {
            guard !core.isEmpty else { return }
            tokens.append(Token(text: trailingSpace ? core + " " : core, core: core, end: coreEnd))
            core = ""
            trailingSpace = false
        }

        for ch in text {
            if ch.isWhitespace {
                if !core.isEmpty { trailingSpace = true }
            } else {
                if trailingSpace { flush() }
                core.append(ch)
                coreEnd = offset + 1
            }
            offset += 1
        }
        flush()
        return tokens
    }

    /// Maps new-word index -> old-word index for words kept by an LCS over the tails.
    private static func matchTails(old: [TranscriptWord], new: [String], from prefix: Int) -> [Int: Int] {
        let a = old.count - prefix
        let b = new.count - prefix
        guard a > 0, b > 0, a * b <= 4096 else { return [:] }

        var table = Array(repeating: Array(repeating: 0, count: b + 1), count: a + 1)
        for i in stride(from: a - 1, through: 0, by: -1) {
            for j in stride(from: b - 1, through: 0, by: -1) {
                table[i][j] = old[prefix + i].core == new[prefix + j]
                    ? table[i + 1][j + 1] + 1
                    : max(table[i + 1][j], table[i][j + 1])
            }
        }

        var matches: [Int: Int] = [:]
        var i = 0
        var j = 0
        while i < a, j < b {
            if old[prefix + i].core == new[prefix + j] {
                matches[prefix + j] = prefix + i
                i += 1
                j += 1
            } else if table[i + 1][j] >= table[i][j + 1] {
                i += 1
            } else {
                j += 1
            }
        }
        return matches
    }
}

// MARK: - Renderer

struct TranscriptWordIndex: TextAttribute {
    let index: Int
}

struct TranscriptTextRenderer: TextRenderer {
    var words: [TranscriptWord]
    var time: Double
    var tentativeLevel: Double
    var committedLevel: Double
    /// Lines whose bottom is above this y (in text coordinates) are fully hidden; skip them.
    var cullAbove: CGFloat
    /// When set, the text is being finalized: a soft highlight sweeps across it.
    var shimmerStart: Double?
    var width: CGFloat

    static let commitDuration: Double = 0.5
    static let shimmerDelay: Double = 0.12
    static let shimmerFadeIn: Double = 0.4
    static let shimmerPeriod: Double = 1.6
    static let shimmerBand: Double = 64
    static let shimmerFloor: Double = 0.68

    func draw(layout: Text.Layout, in context: inout GraphicsContext) {
        for line in layout {
            if line.typographicBounds.rect.maxY < cullAbove { continue }
            for run in line {
                guard let index = run[TranscriptWordIndex.self]?.index, index < words.count else {
                    context.draw(run)
                    continue
                }
                drawWord(run, word: words[index], in: context)
            }
        }
    }

    private func drawWord(_ run: Text.Layout.Run, word: TranscriptWord, in base: GraphicsContext) {
        let reveal = word.reveal
        let progress = min(1, max(0, (time - word.birth) / reveal.duration))
        let eased = 1 - pow(1 - progress, 3)
        let settle = 1 - pow(1 - progress, 4)

        let level: Double
        if let committedAt = word.committedAt {
            let q = min(1, max(0, (time - committedAt) / Self.commitDuration))
            let smooth = q * q * (3 - 2 * q)
            level = tentativeLevel + (committedLevel - tentativeLevel) * smooth
        } else {
            level = tentativeLevel
        }

        let opacity = (reveal.startOpacity + (1 - reveal.startOpacity) * eased) * level
        guard opacity > 0.002 else { return }
        let blur = reveal.startBlur * (1 - eased)
        let rise = reveal.startRise * (1 - settle)

        var context = base
        if blur > 0.05 { context.addFilter(.blur(radius: blur)) }
        if rise > 0.01 { context.translateBy(x: 0, y: rise) }

        guard let shimmer = shimmerState() else {
            context.opacity = opacity
            context.draw(run)
            return
        }

        // Per-glyph highlight: a soft diagonal band sweeping left to right.
        for slice in run {
            let rect = slice.typographicBounds.rect
            let position = Double(rect.midX) + Double(rect.midY) * 0.6
            let distance = (position - shimmer.center) / Self.shimmerBand
            let highlight = exp(-distance * distance)
            let floor = 1 - (1 - Self.shimmerFloor) * shimmer.strength
            var glyph = context
            glyph.opacity = opacity * (floor + (1 - floor) * highlight)
            glyph.draw(slice)
        }
    }

    private func shimmerState() -> (center: Double, strength: Double)? {
        guard let shimmerStart else { return nil }
        let elapsed = time - shimmerStart - Self.shimmerDelay
        guard elapsed > 0 else { return nil }
        let strength = min(1, elapsed / Self.shimmerFadeIn)
        let span = Double(width) * 1.3 + Self.shimmerBand * 4
        let phase = elapsed.truncatingRemainder(dividingBy: Self.shimmerPeriod) / Self.shimmerPeriod
        let eased = phase * phase * (3 - 2 * phase)
        return (center: -Self.shimmerBand * 2 + span * eased, strength: strength)
    }
}

// MARK: - Card

struct TranscriptCardView: View {
    @ObservedObject var model: TranscriptModel
    /// True while the final text is being processed (formatting, paste).
    var isProcessing: Bool = false
    @Environment(\.colorScheme) private var colorScheme
    @State private var shownHeight = SpringTrack(Double(TranscriptMetrics.lineHeight))
    @State private var measured = false
    /// Card text-area width: hugs a short first line, grows to the max as it fills.
    @State private var shownWidth = SpringTrack(Double(TranscriptMetrics.minTextWidth))
    @State private var measuredWidth = false
    @State private var processingStart: Double?

    private var palette: OverlayPalette { OverlayPalette(colorScheme: colorScheme) }

    var body: some View {
        let text = model.words.enumerated().reduce(Text(verbatim: "")) { partial, item in
            partial + Text(verbatim: item.element.text)
                .customAttribute(TranscriptWordIndex(index: item.offset))
        }
        let words = model.words

        TimelineView(.animation) { timeline in
            let now = timeline.date.timeIntervalSinceReferenceDate
            card(text: text, words: words, now: now)
        }
        .onChange(of: isProcessing, initial: true) { _, processing in
            processingStart = processing ? Date().timeIntervalSinceReferenceDate : nil
        }
    }

    private func card(text: Text, words: [TranscriptWord], now: Double) -> some View {
        let lineHeight = TranscriptMetrics.lineHeight
        let maxVisible = TranscriptMetrics.maxVisibleHeight
        let padV = TranscriptMetrics.verticalPadding
        let shown = max(lineHeight, CGFloat(shownHeight.value(at: now)))
        let visible = min(shown, maxVisible)
        let scroll = shown - visible
        let overflow = min(1, max(0, scroll / (lineHeight * 0.6)))
        let boxHeight = visible + padV * 2
        let width = min(TranscriptMetrics.textWidth,
                        max(TranscriptMetrics.minTextWidth, CGFloat(shownWidth.value(at: now))))

        return text
            .font(TranscriptMetrics.font)
            .lineSpacing(TranscriptMetrics.lineSpacing)
            .foregroundStyle(palette.text)
            .multilineTextAlignment(.leading)
            .textRenderer(TranscriptTextRenderer(
                words: words,
                time: now,
                tentativeLevel: palette.isDark ? 0.5 : 0.46,
                committedLevel: palette.isDark ? 0.96 : 0.92,
                cullAbove: scroll - padV - 2,
                shimmerStart: processingStart,
                width: TranscriptMetrics.textWidth
            ))
            .frame(width: TranscriptMetrics.textWidth, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.size.height
            } action: { height in
                let target = Double(max(lineHeight, height))
                if measured {
                    shownHeight.retarget(target, at: Date().timeIntervalSinceReferenceDate)
                } else {
                    measured = true
                    shownHeight.jump(to: target)
                }
            }
            .background(alignment: .topLeading) {
                // Unwrapped width of the whole transcript; once it passes the
                // max the text wraps and the card stays at full width.
                text
                    .font(TranscriptMetrics.font)
                    .fixedSize()
                    .hidden()
                    .onGeometryChange(for: CGFloat.self) { proxy in
                        proxy.size.width
                    } action: { natural in
                        let target = Double(min(TranscriptMetrics.textWidth,
                                                max(TranscriptMetrics.minTextWidth, ceil(natural) + 2)))
                        if measuredWidth {
                            shownWidth.retarget(target, at: Date().timeIntervalSinceReferenceDate)
                        } else {
                            measuredWidth = true
                            shownWidth.jump(to: target)
                        }
                    }
            }
            .offset(y: -scroll)
            .frame(width: width, height: visible, alignment: .topLeading)
            .padding(.horizontal, TranscriptMetrics.horizontalPadding)
            .padding(.vertical, padV)
            .mask(fadeMask(height: boxHeight, overflow: overflow))
            .background(cardBackground)
            .overlay(
                RoundedRectangle(cornerRadius: TranscriptMetrics.cornerRadius, style: .continuous)
                    .strokeBorder(palette.border, lineWidth: 1)
            )
            .allowsHitTesting(false)
    }

    /// Top fade only engages once older lines scroll out of view, so a resting
    /// first line is never dimmed. The bottom edge always softens slightly so a
    /// new line emerges instead of being cut by the card edge.
    private func fadeMask(height: CGFloat, overflow: CGFloat) -> some View {
        let padV = TranscriptMetrics.verticalPadding
        let line = TranscriptMetrics.lineHeight
        let clearEnd = padV * 0.35 + padV * 0.45 * overflow
        let solidStart = padV * 0.6 + (padV * 0.4 + line * 1.05) * overflow
        let bottomStart = height - padV * 0.7
        return LinearGradient(
            stops: [
                .init(color: .clear, location: 0),
                .init(color: .clear, location: clearEnd / height),
                .init(color: .black.opacity(0.55), location: (clearEnd + (solidStart - clearEnd) * 0.45) / height),
                .init(color: .black, location: min(0.9, solidStart / height)),
                .init(color: .black, location: max(0.1, bottomStart / height)),
                .init(color: .clear, location: 1),
            ],
            startPoint: .top,
            endPoint: .bottom
        )
    }

    private var cardBackground: some View {
        let shape = RoundedRectangle(cornerRadius: TranscriptMetrics.cornerRadius, style: .continuous)
        return ZStack {
            shape.fill(palette.pillFill.opacity(palette.pillExpandedOpacity))
            shape.fill(.thinMaterial)
        }
        .shadow(color: palette.shadow, radius: 16, y: 4)
    }
}

// MARK: - Transitions

struct TranscriptCardEffect: ViewModifier {
    var scaleX: CGFloat
    var scaleY: CGFloat
    var blur: CGFloat
    var opacity: Double
    var y: CGFloat

    static let identity = TranscriptCardEffect(scaleX: 1, scaleY: 1, blur: 0, opacity: 1, y: 0)
    /// Rises out of the pill.
    static let appear = TranscriptCardEffect(scaleX: 0.9, scaleY: 0.82, blur: 8, opacity: 0, y: 14)
    /// Sinks and folds down into the pill.
    static let collapse = TranscriptCardEffect(scaleX: 0.55, scaleY: 0.35, blur: 10, opacity: 0, y: 30)

    func body(content: Content) -> some View {
        content
            .scaleEffect(x: scaleX, y: scaleY, anchor: .bottom)
            .blur(radius: blur)
            .opacity(opacity)
            .offset(y: y)
    }
}

extension AnyTransition {
    static var transcriptCard: AnyTransition {
        .asymmetric(
            insertion: .modifier(active: TranscriptCardEffect.appear, identity: .identity),
            removal: .modifier(active: TranscriptCardEffect.collapse, identity: .identity)
        )
    }
}
