//
//  PDFTextBlockModel.swift
//  ExtractInteract
//
//  Works out which visual lines belong to the same paragraph, so a paragraph can be edited as
//  one piece instead of a line at a time.
//

import AppKit
import Foundation

/// Groups a page's visual lines into paragraphs.
///
/// A PDF has no paragraphs. It has glyphs at positions, and whatever structure a reader perceives
/// has to be inferred from geometry. That inference is where the "feels like a document" quality
/// comes from — a caret that moves between lines, selection that spans them, `Return` that works —
/// and it is also where things go wrong: merge two table columns into one paragraph and editing
/// scrambles the table.
///
/// So the rules here are deliberately strict, and the fallback is always a single line. A block of
/// one line behaves exactly as Milestone 2 did, which means a wrong *refusal* to group costs the
/// user nothing but a wrong *grouping* could cost them their table. When the evidence is
/// ambiguous, this refuses.
nonisolated public enum PDFTextBlockModel {

    /// One visual line, reduced to what grouping needs to decide.
    public struct Line: Sendable, Equatable, Hashable {
        public let text: String
        /// Tight bounds in page space.
        public let rect: CGRect
        /// Where the line's first glyph sits, in page space.
        public let baseline: CGPoint
        public let fontSize: CGFloat
        /// The `/Font` resource that drew it. Two lines in different fonts are not one paragraph.
        public let resourceName: String?
        public let angleRadians: CGFloat
        /// False for text the engine cannot read back, which must never be grouped or edited.
        public let isDecodable: Bool
        /// False for rendering mode 3 or 7, which paint nothing — a scanned page's OCR layer.
        public let paintsInk: Bool

        public init(
            text: String,
            rect: CGRect,
            baseline: CGPoint,
            fontSize: CGFloat,
            resourceName: String? = nil,
            angleRadians: CGFloat = 0,
            isDecodable: Bool = true,
            paintsInk: Bool = true
        ) {
            self.text = text
            self.rect = rect
            self.baseline = baseline
            self.fontSize = fontSize
            self.resourceName = resourceName
            self.angleRadians = angleRadians
            self.isDecodable = isDecodable
            self.paintsInk = paintsInk
        }
    }

    /// Lines that will be edited together.
    public struct Block: Sendable, Equatable {
        public let lines: [Line]
        /// The union of the lines' own bounds.
        public let rect: CGRect
        /// The baseline-to-baseline distance the paragraph was set at, when it has more than one
        /// line. Re-emitting a changed line uses this rather than guessing from the font size.
        public let leading: CGFloat?
        /// True when the lines' left *and* right edges both line up, which is how a justified
        /// paragraph looks and means re-breaking it has to re-justify.
        public let isJustified: Bool

        /// The width a justified line of this paragraph has to reach, measured along its lines —
        /// which on a rotated page is not the page-space width of `rect`.
        public let measure: CGFloat

        public init(lines: [Line], rect: CGRect, leading: CGFloat?, isJustified: Bool, measure: CGFloat? = nil) {
            self.lines = lines
            self.rect = rect
            self.leading = leading
            self.isJustified = isJustified
            self.measure = measure ?? rect.width
        }

        public var isSingleLine: Bool { lines.count == 1 }
        public var text: String { lines.map(\.text).joined(separator: "\n") }
    }

    /// The tolerances grouping allows. Tight on purpose.
    public struct Rules: Sendable {
        /// Font size may differ by this fraction. A caption or heading differs by far more.
        public var sizeTolerance: CGFloat = 0.02
        /// Baseline spacing may differ from the paragraph's established leading by this fraction.
        public var leadingTolerance: CGFloat = 0.15
        /// Left edges must agree within this many points.
        public var edgeTolerance: CGFloat = 1.0
        /// A gap wider than this multiple of the leading ends the paragraph.
        public var maximumLeadingMultiple: CGFloat = 1.6
        /// Lines must share at least this fraction of their horizontal extent, which is what keeps
        /// two columns apart.
        public var minimumHorizontalOverlap: CGFloat = 0.5
        /// Rotation may differ by this many radians.
        public var angleTolerance: CGFloat = 0.02
        /// A line sharing a row with a neighbour must use at least this fraction of the space up to
        /// that neighbour to read as prose in a column rather than a table cell.
        public var minimumColumnFill: CGFloat = 0.65

        public init() {}
    }

    /// Groups `lines` into paragraphs.
    ///
    /// `obstacles` are the page's non-text ink — figures, rules, vector art. Ink lying between two
    /// lines means they are not one paragraph, however well their metrics agree.
    public static func blocks(
        from lines: [Line],
        obstacles: [CGRect] = [],
        rules: Rules = Rules()
    ) -> [Block] {
        // Invisible OCR text and anything unreadable is excluded outright: it is not editable, so
        // it must not join a paragraph or split one.
        let usable = lines.filter { $0.paintsInk && $0.isDecodable && !$0.text.isEmpty }
        guard !usable.isEmpty else { return [] }

        // Every rule below is written for text that runs left to right and stacks downwards. A
        // slide exported with `/Rotate 90` draws its text at a quarter turn in page space, where
        // "below" is "to the left" and a line's height is its length. Rather than teach each rule
        // about angles, each direction's lines are turned upright, grouped, and turned back.
        var byAngle: [(angle: CGFloat, lines: [Line])] = []
        for line in usable {
            if let index = byAngle.firstIndex(where: { abs(angleDifference($0.angle, line.angleRadians)) <= rules.angleTolerance }) {
                byAngle[index].lines.append(line)
            } else {
                byAngle.append((line.angleRadians, [line]))
            }
        }
        if byAngle.count == 1, abs(byAngle[0].angle) <= rules.angleTolerance {
            return uprightBlocks(from: usable, obstacles: obstacles, rules: rules)
        }
        var result: [Block] = []
        for group in byAngle {
            if abs(group.angle) <= rules.angleTolerance {
                result += uprightBlocks(from: group.lines, obstacles: obstacles, rules: rules)
                continue
            }
            let toUpright = CGAffineTransform(rotationAngle: -group.angle)
            let fromUpright = toUpright.inverted()
            let turned = group.lines.map { line in
                Line(
                    text: line.text,
                    rect: line.rect.applying(toUpright).standardized,
                    baseline: line.baseline.applying(toUpright),
                    fontSize: line.fontSize,
                    resourceName: line.resourceName,
                    angleRadians: 0,
                    isDecodable: line.isDecodable,
                    paintsInk: line.paintsInk
                )
            }
            // Map each turned line back to the one it came from, by position in the group.
            var original: [Line: Line] = [:]
            for (turnedLine, line) in zip(turned, group.lines) { original[turnedLine] = line }
            let uprightResult = uprightBlocks(
                from: turned,
                obstacles: obstacles.map { $0.applying(toUpright).standardized },
                rules: rules
            )
            for block in uprightResult {
                let lines = block.lines.compactMap { original[$0] }
                guard !lines.isEmpty else { continue }
                result.append(Block(
                    lines: lines,
                    rect: block.rect.applying(fromUpright).standardized,
                    leading: block.leading,
                    isJustified: block.isJustified,
                    measure: block.measure
                ))
            }
        }
        return result
    }

    /// The smallest signed difference between two angles, in radians.
    static func angleDifference(_ a: CGFloat, _ b: CGFloat) -> CGFloat {
        var d = (a - b).truncatingRemainder(dividingBy: 2 * .pi)
        if d > .pi { d -= 2 * .pi }
        if d < -.pi { d += 2 * .pi }
        return d
    }

    /// Groups lines that already run left to right on the page.
    private static func uprightBlocks(
        from usable: [Line],
        obstacles: [CGRect],
        rules: Rules
    ) -> [Block] {
        guard !usable.isEmpty else { return [] }

        // Reading order for horizontal text: top to bottom, then left to right.
        let ordered = usable.sorted { lhs, rhs in
            if abs(lhs.baseline.y - rhs.baseline.y) > max(1.0, min(lhs.fontSize, rhs.fontSize) * 0.3) {
                return lhs.baseline.y > rhs.baseline.y
            }
            return lhs.baseline.x < rhs.baseline.x
        }

        // A two-row table column and a two-line paragraph have the same geometry: same font, same
        // size, left edges aligned, consistent spacing. Nothing about either line alone tells them
        // apart. What does is how the line sits against its neighbours on the same row — a table
        // cell leaves most of the space before the next column empty, while a line of prose in a
        // column fills its measure. Lines that look like cells are refused vertical grouping.
        let tabular = tabularLines(in: ordered, rules: rules)

        // Grouping cannot simply walk the reading order and extend the previous block. In two
        // columns the order interleaves them — left line 1, right line 1, left line 2 — so a
        // sequential walk would break every column into single lines. Instead each line looks for
        // an *open* block that can accept it, which keeps the columns separate and intact.
        struct Partial {
            var lines: [Line]
            var leading: CGFloat?
        }
        var partials: [Partial] = []

        for line in ordered {
            var bestIndex: Int?
            var bestGap = CGFloat.greatestFiniteMagnitude

            for (index, partial) in partials.enumerated() {
                guard let last = partial.lines.last else { continue }
                let gap = last.baseline.y - line.baseline.y
                guard !tabular.contains(line) && !tabular.contains(last) else { continue }
                guard refusalReason(
                    joining: line,
                    to: last,
                    gap: gap,
                    establishedLeading: partial.leading,
                    obstacles: obstacles,
                    rules: rules
                ) == nil else { continue }
                // The nearest acceptable block wins, so a line joins the column it sits under.
                if gap < bestGap {
                    bestGap = gap
                    bestIndex = index
                }
            }

            if let bestIndex {
                if partials[bestIndex].leading == nil { partials[bestIndex].leading = bestGap }
                partials[bestIndex].lines.append(line)
            } else {
                partials.append(Partial(lines: [line], leading: nil))
            }
        }

        return partials.map { finish($0.lines, leading: $0.leading, rules: rules) }
    }

    /// Lines that read as table cells rather than lines of prose.
    ///
    /// The test is how much of the space up to the next line on the same row a line actually uses.
    /// A cell such as "Dose" occupies a fraction of its column and leaves the rest empty; a line of
    /// prose set in a column runs close to the next column's edge. A line that does not fill its
    /// measure, while sharing a row with something to its right, is treated as tabular and never
    /// grouped vertically — merging table rows into a paragraph would scramble the table, whereas
    /// refusing merely leaves each cell editable on its own.
    ///
    /// This is a judgement about layout, not a certainty. It is set to err toward refusing.
    static func tabularLines(in ordered: [Line], rules: Rules) -> Set<Line> {
        var tabular: Set<Line> = []

        // Lines sharing a baseline form a visual row.
        var rows: [[Line]] = []
        for line in ordered {
            if let index = rows.indices.first(where: { row in
                guard let first = rows[row].first else { return false }
                return abs(first.baseline.y - line.baseline.y)
                    <= max(0.5, min(first.fontSize, line.fontSize) * 0.3)
            }) {
                rows[index].append(line)
            } else {
                rows.append([line])
            }
        }

        for row in rows where row.count >= 2 {
            let sorted = row.sorted { $0.rect.minX < $1.rect.minX }
            for (index, line) in sorted.enumerated() {
                // The last line on a row has no neighbour to measure against.
                guard index + 1 < sorted.count else { continue }
                let available = sorted[index + 1].rect.minX - line.rect.minX
                guard available > 0.5 else { continue }
                if line.rect.width / available < rules.minimumColumnFill {
                    tabular.insert(line)
                    // Its partner on the row is part of the same structure.
                    tabular.insert(sorted[index + 1])
                }
            }
        }
        return tabular
    }

    /// Why two lines are not the same paragraph, or `nil` if they are.
    ///
    /// Written as a list of refusals rather than a score so each rule can be read, reasoned about
    /// and tested on its own.
    static func refusalReason(
        joining line: Line,
        to previous: Line,
        gap: CGFloat,
        establishedLeading: CGFloat?,
        obstacles: [CGRect],
        rules: Rules
    ) -> String? {
        // Same visual row: these are columns side by side, not consecutive lines.
        if gap <= max(0.5, min(previous.fontSize, line.fontSize) * 0.3) {
            return "same row, so these are columns"
        }
        // Text must flow downward. Anything else is not a following line.
        if gap <= 0 { return "not below the previous line" }

        if abs(line.angleRadians - previous.angleRadians) > rules.angleTolerance {
            return "different rotation"
        }
        if line.resourceName != previous.resourceName {
            return "different /Font resource"
        }

        let sizeBase = max(0.1, previous.fontSize)
        if abs(line.fontSize - previous.fontSize) / sizeBase > rules.sizeTolerance {
            return "different size, so a heading or caption"
        }

        // A gap far wider than the paragraph's own leading is a paragraph break.
        if let leading = establishedLeading, leading > 0.1 {
            if gap > leading * (1 + rules.leadingTolerance) * rules.maximumLeadingMultiple {
                return "gap too wide for this paragraph's leading"
            }
            if abs(gap - leading) / leading > rules.leadingTolerance {
                return "inconsistent leading"
            }
        } else if gap > previous.fontSize * 2.4 {
            // No leading established yet, so judge the first gap against the font size.
            return "first gap too wide to be consecutive lines"
        }

        // Columns: consecutive lines of one paragraph sit above one another.
        if horizontalOverlapFraction(previous.rect, line.rect) < rules.minimumHorizontalOverlap {
            return "too little horizontal overlap, so a separate column"
        }

        // Left edges line up, or the paragraph is justified on both edges. A line that starts
        // somewhere else is a list item, an indent, or another block.
        let leftAligned = abs(line.rect.minX - previous.rect.minX) <= rules.edgeTolerance
        let rightAligned = abs(line.rect.maxX - previous.rect.maxX) <= rules.edgeTolerance
        if !leftAligned && !(rightAligned && abs(line.rect.minX - previous.rect.minX) <= rules.edgeTolerance * 4) {
            return "edges do not line up"
        }

        // A list item is its own paragraph: joining them would renumber or reflow the list.
        if startsListItem(line.text) { return "starts a list item" }

        // Ink between the two lines means they are separated by something, whatever the metrics say.
        let band = CGRect(
            x: min(previous.rect.minX, line.rect.minX),
            y: line.rect.maxY,
            width: max(previous.rect.maxX, line.rect.maxX) - min(previous.rect.minX, line.rect.minX),
            height: max(0, previous.rect.minY - line.rect.maxY)
        )
        if band.height > 0.5 {
            for obstacle in obstacles where obstacle.intersects(band.insetBy(dx: 0.5, dy: 0)) {
                return "non-text ink between the lines"
            }
        }

        return nil
    }

    /// Whether a line opens a bullet or numbered item.
    static func startsListItem(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard let first = trimmed.first else { return false }

        if "•◦‣▪·–—*".contains(first) { return true }
        // A hyphen only counts as a bullet when a space follows, so a hyphenated word is not one.
        if first == "-" {
            return trimmed.dropFirst().first == " "
        }

        // "1." / "1)" / "a." / "iv)" — a short label followed by a separator and a space.
        let head = trimmed.prefix(5)
        if let separatorIndex = head.firstIndex(where: { $0 == "." || $0 == ")" }) {
            let label = head[head.startIndex..<separatorIndex]
            guard !label.isEmpty, label.count <= 4 else { return false }
            let isNumber = label.allSatisfy { $0.isNumber }
            let isRomanOrLetter = label.allSatisfy { "ivxlcIVXLCabcdefghABCDEFGH".contains($0) }
            let afterSeparator = trimmed[trimmed.index(after: separatorIndex)...]
            if (isNumber || isRomanOrLetter), afterSeparator.first == " " { return true }
        }
        return false
    }

    /// Fraction of the narrower rect's width that the two rects share horizontally.
    static func horizontalOverlapFraction(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let overlap = min(a.maxX, b.maxX) - max(a.minX, b.minX)
        guard overlap > 0 else { return 0 }
        let narrower = max(1, min(a.width, b.width))
        return overlap / narrower
    }

    private static func finish(_ lines: [Line], leading: CGFloat?, rules: Rules) -> Block {
        let rect = lines.dropFirst().reduce(lines[0].rect) { $0.union($1.rect) }

        // Justified: both edges line up across every line except the last, which is free to be short.
        var justified = false
        if lines.count >= 3 {
            let bodyLines = lines.dropLast()
            let leftEdges = bodyLines.map(\.rect.minX)
            let rightEdges = bodyLines.map(\.rect.maxX)
            let leftSpread = (leftEdges.max() ?? 0) - (leftEdges.min() ?? 0)
            let rightSpread = (rightEdges.max() ?? 0) - (rightEdges.min() ?? 0)
            justified = leftSpread <= rules.edgeTolerance && rightSpread <= rules.edgeTolerance
        }

        return Block(
            lines: lines,
            rect: rect,
            leading: lines.count > 1 ? leading : nil,
            isJustified: justified
        )
    }

    /// The block containing a page point, for a click.
    public static func block(at pagePoint: CGPoint, in blocks: [Block]) -> Block? {
        // Prefer a line's own tight bounds, so clicking between paragraphs selects neither.
        for block in blocks {
            if block.lines.contains(where: { $0.rect.contains(pagePoint) }) { return block }
        }
        return blocks.first { $0.rect.contains(pagePoint) }
    }
    // MARK: - Re-justification

    /// Re-justifies a paragraph whose line breaks moved.
    ///
    /// Inter-word spacing in a justified paragraph is not a property of the words. It is whatever
    /// was needed to make that particular set of words reach the right margin, so the moment an
    /// edit re-breaks the lines, the spacing the document stored is wrong for every line that
    /// changed.
    ///
    /// Two rules keep this from making a document look worse rather than better:
    ///
    /// * **The last line is never stretched.** The final line of a justified paragraph is
    ///   deliberately short; spreading its few words across the full measure is the most
    ///   recognisable way to make a page look broken.
    /// * **A line whose text did not change is never touched**, so it keeps its original bytes.
    ///   Only the lines the edit actually re-broke are rewritten.
    public enum Justifier {

        /// One line of the paragraph as the commit path knows it.
        public struct LineInput: Sendable, Equatable {
            /// The line's text after the edit.
            public let text: String
            /// The line's advance width with no word spacing applied at all.
            public let naturalWidth: CGFloat
            /// How many spaces are available to absorb the difference.
            public let spaceCount: Int
            public let fontSize: CGFloat
            /// 1 for a simple font, 2 for `Identity-H`. Decides `Tw` against a `TJ` array.
            public let codeByteLength: Int
            /// False when the line reads exactly as the document had it.
            public let isChanged: Bool

            public init(
                text: String,
                naturalWidth: CGFloat,
                spaceCount: Int? = nil,
                fontSize: CGFloat,
                codeByteLength: Int = 1,
                isChanged: Bool
            ) {
                self.text = text
                self.naturalWidth = naturalWidth
                self.spaceCount = spaceCount ?? Justifier.spaceCount(in: text)
                self.fontSize = fontSize
                self.codeByteLength = codeByteLength
                self.isChanged = isChanged
            }
        }

        /// The spaces a line can stretch at. Only an interior space counts: padding the start or
        /// the end of a line moves the text off its margin instead of filling the line.
        public static func spaceCount(in text: String) -> Int {
            let trimmed = text.trimmingCharacters(in: .whitespaces)
            return trimmed.filter { $0 == " " }.count
        }

        /// The spacing to write for each line, in the order given.
        ///
        /// `measure` is the width the paragraph was justified to — the block's own width. A line
        /// that must not be touched comes back as `.none`, which the caller writes as no change
        /// at all rather than as an explicit zero.
        public static func spacing(
            for lines: [LineInput],
            measure: CGFloat
        ) -> [PDFFontEncoder.JustificationSpacing] {
            let lastIndex = lines.indices.last
            return lines.enumerated().map { index, line in
                guard line.isChanged, index != lastIndex, !line.text.isEmpty else { return .none }
                return PDFFontEncoder.justification(
                    naturalWidth: line.naturalWidth,
                    measure: measure,
                    spaceCount: line.spaceCount,
                    fontSize: line.fontSize,
                    codeByteLength: line.codeByteLength
                )
            }
        }
    }

    // MARK: - Reading order

    /// Puts blocks in the order a reader would meet them.
    ///
    /// Single-column text is simply top to bottom. A page whose blocks fall into columns that do
    /// not overlap horizontally is read column by column instead, which is what stops arrowing
    /// down the left column of a two-column page from jumping across to the right one halfway.
    ///
    /// A block spanning the full width — a heading over both columns — overlaps every column and
    /// so collapses the page back to one, which is the right answer: there is no column structure
    /// a caret can follow through a page laid out that way.
    public static func readingOrder(of blocks: [Block]) -> [Block] {
        guard blocks.count > 1 else { return blocks }

        func topToBottom(_ group: [Block]) -> [Block] {
            group.sorted { lhs, rhs in
                if abs(lhs.rect.maxY - rhs.rect.maxY) > 2.0 { return lhs.rect.maxY > rhs.rect.maxY }
                return lhs.rect.minX < rhs.rect.minX
            }
        }

        // Grow columns left to right: a block overlapping the column being built joins it, and
        // one clear of it starts the next.
        let byLeftEdge = blocks.sorted { $0.rect.minX < $1.rect.minX }
        var columns: [(span: ClosedRange<CGFloat>, blocks: [Block])] = []
        for block in byLeftEdge {
            let minX = block.rect.minX
            let maxX = max(block.rect.maxX, minX)
            if let last = columns.indices.last, columns[last].span.overlaps(minX...maxX) {
                columns[last].span = min(columns[last].span.lowerBound, minX)...max(columns[last].span.upperBound, maxX)
                columns[last].blocks.append(block)
            } else {
                columns.append((span: minX...maxX, blocks: [block]))
            }
        }

        guard columns.count > 1 else { return topToBottom(blocks) }
        return columns.flatMap { topToBottom($0.blocks) }
    }

    // MARK: - Caret landing

    /// The direction a caret was heading when it reached the edge of the block it was in.
    public enum CaretExit: Sendable, Equatable {
        case up, down, pageStart, pageEnd
    }

    /// Where a caret lands when it walks out of one block and into another.
    public struct Landing: Sendable, Equatable {
        public let blockIndex: Int
        public let lineIndex: Int
        public let line: Line
        /// The x the caret takes, in page space, clamped inside the landing line.
        public let x: CGFloat
    }

    /// Works out which block and line a caret moves into, and where along it.
    ///
    /// `blocks` must already be in reading order. `column` is the caret's x in page space: keeping
    /// it is what makes arrowing down a page feel like a document, because the caret stays in the
    /// column it was in instead of snapping to the start of each line. It is clamped into the
    /// landing line, since that line may be shorter than the one the caret left.
    ///
    /// Returns `nil` when there is nowhere to go, which is how the caller knows to let the text
    /// view handle the key itself.
    public static func landing(
        in blocks: [Block],
        from currentIndex: Int,
        going direction: CaretExit,
        column: CGFloat
    ) -> Landing? {
        guard blocks.indices.contains(currentIndex) else { return nil }

        let targetIndex: Int
        switch direction {
        case .up: targetIndex = currentIndex - 1
        case .down: targetIndex = currentIndex + 1
        case .pageStart: targetIndex = 0
        case .pageEnd: targetIndex = blocks.count - 1
        }
        guard blocks.indices.contains(targetIndex), targetIndex != currentIndex else { return nil }

        let target = blocks[targetIndex]
        guard !target.lines.isEmpty else { return nil }

        // Coming from above, the caret meets the target's last line; coming from below, its first.
        let lineIndex: Int
        switch direction {
        case .up, .pageEnd: lineIndex = target.lines.count - 1
        case .down, .pageStart: lineIndex = 0
        }
        let line = target.lines[lineIndex]

        let x: CGFloat
        switch direction {
        case .pageStart: x = line.rect.minX
        case .pageEnd: x = line.rect.maxX
        case .up, .down: x = min(max(column, line.rect.minX), line.rect.maxX)
        }
        return Landing(blockIndex: targetIndex, lineIndex: lineIndex, line: line, x: x)
    }

}
