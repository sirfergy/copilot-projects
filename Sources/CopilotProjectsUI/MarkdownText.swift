import CopilotProjectsProtocol
import Foundation
import SwiftUI
#if canImport(UIKit) && !os(watchOS)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

/// One item within a Markdown list, preserving its authored marker (so ordered
/// lists keep their real numbers) and indentation depth (so nested items stay
/// nested).
public struct MarkdownListItem: Equatable, Sendable {
    public let marker: String
    public let text: String
    public let depth: Int

    public init(marker: String, text: String, depth: Int) {
        self.marker = marker
        self.text = text
        self.depth = depth
    }
}

/// Per-column alignment for a table, parsed from the colons in the delimiter row.
public enum MarkdownColumnAlignment: Equatable, Sendable {
    case leading
    case center
    case trailing
}

/// A GitHub-flavored table: a header row, per-column alignment, and body rows.
/// Rows are stored as raw cell strings so each cell can still render inline
/// Markdown.
public struct MarkdownTable: Equatable, Sendable {
    public let header: [String]
    public let alignments: [MarkdownColumnAlignment]
    public let rows: [[String]]

    public init(
        header: [String],
        alignments: [MarkdownColumnAlignment],
        rows: [[String]]
    ) {
        self.header = header
        self.alignments = alignments
        self.rows = rows
    }
}

/// A collapsible HTML `<details>` / `<summary>` disclosure block.
public struct MarkdownDetails: Equatable, Sendable {
    public let summary: String
    public let body: String
    public let isOpen: Bool

    public init(summary: String, body: String, isOpen: Bool = false) {
        self.summary = summary
        self.body = body
        self.isOpen = isOpen
    }
}

/// A single block-level element parsed from Markdown.
public enum MarkdownBlock: Equatable, Sendable {
    case heading(level: Int, text: String)
    case paragraph(String)
    case plainText(String)
    case codeBlock(String)
    case quote(String)
    case list([MarkdownListItem])
    case table(MarkdownTable)
    case details(MarkdownDetails)

    fileprivate var startsNewSegment: Bool {
        switch self {
        case .plainText, .codeBlock, .table, .details: true
        case let .paragraph(text): MarkdownParser.isThematicBreak(text)
        case .heading, .list, .quote: false
        }
    }
}

/// Bounded, thread-safe LRU cache keyed by raw Markdown text so repeated view
/// evaluations during streaming or scrolling reuse parsed block structures and
/// inline `AttributedString` values without re-parsing on `@MainActor`.
public final class MarkdownLRUCache<Value: Sendable>: @unchecked Sendable {
    private final class Node {
        let key: String
        var value: Value
        var cost: Int
        weak var prev: Node?
        var next: Node?

        init(key: String, value: Value, cost: Int) {
            self.key = key
            self.value = value
            self.cost = cost
        }
    }

    public let maxEntries: Int
    public let maxCostBytes: Int
    private let lock = NSLock()
    private var nodes: [String: Node] = [:]
    private var head: Node?
    private var tail: Node?
    private var totalCostBytes = 0
    private var hits = 0
    private var misses = 0

    public init(maxEntries: Int, maxCostBytes: Int = 4 * 1_024 * 1_024) {
        self.maxEntries = max(1, maxEntries)
        self.maxCostBytes = max(1, maxCostBytes)
    }

    public func value(for key: String, compute: (String) -> Value) -> Value {
        lock.lock()
        if let existing = nodes[key] {
            moveToHead(existing)
            hits += 1
            let cached = existing.value
            lock.unlock()
            return cached
        }
        misses += 1
        lock.unlock()

        let computed = compute(key)
        let cost = max(1, key.utf8.count)
        guard cost <= maxCostBytes else {
            return computed
        }

        lock.lock()
        defer { lock.unlock() }
        if let raced = nodes[key] {
            totalCostBytes += cost - raced.cost
            raced.value = computed
            raced.cost = cost
            moveToHead(raced)
            evictIfNeeded()
            return computed
        }
        let node = Node(key: key, value: computed, cost: cost)
        nodes[key] = node
        insertAtHead(node)
        totalCostBytes += cost
        evictIfNeeded()
        return computed
    }

    public func contains(_ key: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return nodes[key] != nil
    }

    public var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return nodes.count
    }

    public var totalCost: Int {
        lock.lock()
        defer { lock.unlock() }
        return totalCostBytes
    }

    public var stats: (hits: Int, misses: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (hits, misses)
    }

    public func removeAll() {
        lock.lock()
        var current = head
        while let node = current {
            let next = node.next
            node.prev = nil
            node.next = nil
            current = next
        }
        nodes.removeAll()
        head = nil
        tail = nil
        totalCostBytes = 0
        hits = 0
        misses = 0
        lock.unlock()
    }

    private func insertAtHead(_ node: Node) {
        node.prev = nil
        node.next = head
        head?.prev = node
        head = node
        if tail == nil {
            tail = node
        }
    }

    private func moveToHead(_ node: Node) {
        guard head !== node else { return }
        detach(node)
        insertAtHead(node)
    }

    private func detach(_ node: Node) {
        let prev = node.prev
        let next = node.next
        if let prev {
            prev.next = next
        } else {
            head = next
        }
        if let next {
            next.prev = prev
        } else {
            tail = prev
        }
        node.prev = nil
        node.next = nil
    }

    private func evictIfNeeded() {
        while (nodes.count > maxEntries || totalCostBytes > maxCostBytes),
              let oldest = tail {
            detach(oldest)
            nodes.removeValue(forKey: oldest.key)
            totalCostBytes -= oldest.cost
        }
    }
}

/// Splits Markdown into block-level elements. Kept dependency-free and pure so
/// it can be unit tested without a view host.
public enum MarkdownParser {
    private static let maximumRenderedBytes = 256 * 1_024
    private static let maximumRenderedLines = 500
    private static let maximumDocumentLines = 2_000
    private static let maximumRenderedPipes = 1_000
    private static let maximumInlineMarkers = 3_800
    fileprivate static let maximumDocumentInlineMarkers = 15_200
    public static let maximumRenderedTableCells = 1_000
    fileprivate static let maximumDocumentTableCells = 4_000
    public static let maximumDetailsNestingDepth = 4
    fileprivate static let maximumRenderedSegments = 256

    public static let maxBlockCacheEntries = 256
    public static let maxInlineCacheEntries = 4_096
    public static let maxCacheCostBytes = 4 * 1_024 * 1_024

    public static let blockCache = MarkdownLRUCache<[MarkdownBlock]>(
        maxEntries: maxBlockCacheEntries,
        maxCostBytes: maxCacheCostBytes
    )
    public static let inlineCache = MarkdownLRUCache<AttributedString>(
        maxEntries: maxInlineCacheEntries,
        maxCostBytes: maxCacheCostBytes
    )

    fileprivate struct TextCounts {
        var lines = 1, pipes = 0, inlineMarkers = 0
    }

    fileprivate static func scanCounts(_ text: String) -> TextCounts {
        var counts = TextCounts()
        var previousWasCR = false
        for byte in text.utf8 {
            if byte == 0x0D || byte == 0x0A {
                if byte == 0x0D || !previousWasCR { counts.lines += 1 }
                previousWasCR = (byte == 0x0D)
            } else {
                previousWasCR = false
                if byte == 0x7C {
                    counts.pipes += 1
                } else if byte == 0x2A || byte == 0x5F || byte == 0x7E
                            || byte == 0x60 || byte == 0x5B || byte == 0x3C {
                    counts.inlineMarkers += 1
                }
            }
        }
        return counts
    }

    fileprivate struct RenderBudget: Equatable, Sendable {
        var inlineMarkersRemaining = MarkdownParser.maximumDocumentInlineMarkers
        var tableCellsRemaining = MarkdownParser.maximumDocumentTableCells
        var segmentsRemaining = MarkdownParser.maximumRenderedSegments

        mutating func consumeInline(_ text: String) -> Bool {
            consumeInline(MarkdownParser.scanCounts(text).inlineMarkers)
        }

        mutating func consumeInline(_ markers: Int) -> Bool {
            guard markers <= MarkdownParser.maximumInlineMarkers,
                  markers <= inlineMarkersRemaining else { return false }
            inlineMarkersRemaining -= markers
            return true
        }

        mutating func consumeTable(_ table: MarkdownTable) -> Bool {
            guard let cells = MarkdownParser.estimatedTableVisualCells(table),
                  cells <= MarkdownParser.maximumRenderedTableCells,
                  cells <= tableCellsRemaining else {
                return false
            }
            let markers = ([table.header] + table.rows).reduce(0) { total, row in
                total + row.reduce(0) { $0 + MarkdownParser.scanCounts($1).inlineMarkers }
            }
            guard consumeInline(markers) else { return false }
            tableCellsRemaining -= cells
            return true
        }
    }

    public static func clearCache() {
        blockCache.removeAll()
        inlineCache.removeAll()
    }

    fileprivate static func isWithinDocumentLimits(_ text: String) -> Bool {
        text.utf8.count <= maximumRenderedBytes && scanCounts(text).lines <= maximumDocumentLines
    }

    public static func isWithinRenderingLimits(_ text: String) -> Bool {
        guard text.utf8.count <= maximumRenderedBytes else { return false }
        let counts = scanCounts(text)
        guard counts.lines <= maximumRenderedLines,
              counts.pipes <= maximumRenderedPipes,
              counts.inlineMarkers <= maximumInlineMarkers else {
            return false
        }
        return isWithinTableCellLimits(blocks(from: text))
    }

    fileprivate static func estimatedTableVisualCells(_ table: MarkdownTable) -> Int? {
        let columns = max(table.header.count, 1)
        var total = 0
        for row in [table.header] + table.rows {
            let extraLines = row.prefix(columns).reduce(0) { $0 + max(0, $1.count - 1) / 32 }
            let (rowCells, overflow) = columns.addingReportingOverflow(extraLines)
            let (nextTotal, sumOverflow) = total.addingReportingOverflow(rowCells)
            if overflow || sumOverflow { return nil }
            total = nextTotal
        }
        return total
    }

    public static func isWithinTableCellLimits(_ blocks: [MarkdownBlock], depth: Int = 0) -> Bool {
        var budget = RenderBudget(
            inlineMarkersRemaining: maximumInlineMarkers,
            tableCellsRemaining: maximumRenderedTableCells
        )
        return isWithinTableCellLimits(blocks, depth: depth, budget: &budget)
    }

    private static func isWithinTableCellLimits(
        _ blocks: [MarkdownBlock], depth: Int, budget: inout RenderBudget
    ) -> Bool {
        var inProse = false
        for block in blocks {
            if block.startsNewSegment || !inProse {
                guard budget.segmentsRemaining > 0 else { return false }
                budget.segmentsRemaining -= 1
            }
            inProse = !block.startsNewSegment
            switch block {
            case let .paragraph(text) where isThematicBreak(text):
                break
            case let .heading(_, text), let .paragraph(text), let .quote(text):
                guard budget.consumeInline(text) else { return false }
            case let .list(items):
                guard budget.consumeInline(items.reduce(0) { $0 + scanCounts($1.text).inlineMarkers }) else { return false }
            case let .details(details):
                guard depth + 1 <= maximumDetailsNestingDepth,
                      budget.consumeInline(details.summary.isEmpty ? "Details" : details.summary),
                      isWithinTableCellLimits(self.blocks(from: details.body), depth: depth + 1, budget: &budget)
                else { return false }
            case .plainText:
                return false
            case let .table(table):
                guard budget.consumeTable(table) else { return false }
            case .codeBlock:
                break
            }
        }
        return true
    }

    public static func blocks(from text: String) -> [MarkdownBlock] {
        blockCache.value(for: text, compute: parseBlocks(from:))
    }

    public static func inline(_ string: String) -> AttributedString {
        guard scanCounts(string).inlineMarkers <= maximumInlineMarkers else {
            return AttributedString(string)
        }
        return inlineCache.value(for: string, compute: parseInline(_:))
    }

    private static func parseInline(_ string: String) -> AttributedString {
        (try? AttributedString(
            markdown: string,
            options: .init(
                interpretedSyntax: .inlineOnlyPreservingWhitespace,
                failurePolicy: .returnPartiallyParsedIfPossible
            )
        )) ?? AttributedString(string)
    }

    private static func normalizeLineEndings(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
    }

    private static func parseBlocks(from text: String) -> [MarkdownBlock] {
        var blocks: [MarkdownBlock] = []
        let normalized = normalizeLineEndings(text)
        let lines = normalized.components(separatedBy: "\n")
        var index = 0
        var paragraph: [String] = []

        func flushParagraph() {
            guard !paragraph.isEmpty else { return }
            blocks.append(.paragraph(paragraph.joined(separator: "\n")))
            paragraph = []
        }

        while index < lines.count {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if let fence = fenceLength(trimmed) {
                flushParagraph()
                var code: [String] = []
                index += 1
                while index < lines.count,
                      !isClosingFence(lines[index].trimmingCharacters(in: .whitespaces), fence) {
                    code.append(lines[index])
                    index += 1
                }
                if index < lines.count {
                    index += 1
                }
                blocks.append(.codeBlock(code.joined(separator: "\n")))
                continue
            }

            if trimmed.isEmpty {
                flushParagraph()
                index += 1
                continue
            }

            if let openTag = parseDetailsOpenTag(trimmed) {
                flushParagraph()
                index += 1
                var summaryText = openTag.inlineSummary
                if summaryText == nil {
                    var lookahead = index
                    while lookahead < lines.count, lines[lookahead].trimmingCharacters(in: .whitespaces).isEmpty { lookahead += 1 }
                    if lookahead < lines.count,
                       lines[lookahead].trimmingCharacters(in: .whitespaces).lowercased().hasPrefix("<summary>") {
                        for endIdx in lookahead..<lines.count {
                            let candidate = lines[endIdx].trimmingCharacters(in: .whitespaces)
                            let candidateLower = candidate.lowercased()
                            if candidateLower.hasSuffix("</summary>"),
                               !(endIdx == lookahead && candidate.count < "<summary></summary>".count) {
                                let joined = lines[lookahead...endIdx].map { $0.trimmingCharacters(in: .whitespaces) }.joined(separator: " ")
                                summaryText = String(joined.dropFirst("<summary>".count).dropLast("</summary>".count))
                                    .trimmingCharacters(in: .whitespacesAndNewlines)
                                index = endIdx + 1
                                break
                            }
                            if candidateLower == "</details>" || parseDetailsOpenTag(candidate) != nil || fenceLength(candidate) != nil { break }
                        }
                    }
                }
                var bodyLines: [String] = []
                var depth = 1
                var innerFence: Int?
                while index < lines.count {
                    let currentLine = lines[index]
                    let currentTrimmed = currentLine.trimmingCharacters(in: .whitespaces)
                    index += 1
                    if let activeFence = innerFence {
                        if isClosingFence(currentTrimmed, activeFence) { innerFence = nil }
                        bodyLines.append(currentLine)
                        continue
                    }
                    if let fence = fenceLength(currentTrimmed) {
                        innerFence = fence
                        bodyLines.append(currentLine)
                        continue
                    }
                    let lowerCurrent = currentTrimmed.lowercased()
                    if parseDetailsOpenTag(currentTrimmed) != nil, !lowerCurrent.hasSuffix("</details>") {
                        depth += 1
                    } else if lowerCurrent.hasSuffix("</details>"),
                              let closeRange = currentLine.range(of: "</details>", options: [.caseInsensitive, .backwards]) {
                        depth -= 1
                        if depth == 0 {
                            let prefix = String(currentLine[..<closeRange.lowerBound])
                            if !prefix.trimmingCharacters(in: .whitespaces).isEmpty { bodyLines.append(prefix) }
                            break
                        }
                    }
                    bodyLines.append(currentLine)
                }
                while bodyLines.first?.trimmingCharacters(in: .whitespaces).isEmpty == true { bodyLines.removeFirst() }
                while bodyLines.last?.trimmingCharacters(in: .whitespaces).isEmpty == true { bodyLines.removeLast() }
                let resolved = (summaryText ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                blocks.append(.details(MarkdownDetails(
                    summary: resolved.isEmpty ? "Details" : resolved,
                    body: bodyLines.joined(separator: "\n"),
                    isOpen: openTag.isOpen
                )))
                continue
            }

            if let level = headingLevel(trimmed) {
                flushParagraph()
                let content = trimmed
                    .drop { $0 == "#" }
                    .trimmingCharacters(in: .whitespaces)
                blocks.append(.heading(level: level, text: content))
                index += 1
                continue
            }

            if trimmed.hasPrefix(">") {
                flushParagraph()
                var quote: [String] = []
                while index < lines.count {
                    let candidate = lines[index].trimmingCharacters(in: .whitespaces)
                    guard candidate.hasPrefix(">") else { break }
                    quote.append(
                        String(candidate.dropFirst()).trimmingCharacters(in: .whitespaces)
                    )
                    index += 1
                }
                blocks.append(.quote(quote.joined(separator: "\n")))
                continue
            }

            if isThematicBreak(trimmed),
               paragraph.isEmpty || !trimmed.allSatisfy({ $0 == "-" }) {
                flushParagraph()
                blocks.append(.paragraph(trimmed))
                index += 1
                continue
            }

            if listItem(from: line) != nil {
                flushParagraph()
                var items: [MarkdownListItem] = []
                while index < lines.count {
                    let current = lines[index]
                    if let item = listItem(from: current) {
                        items.append(item)
                        index += 1
                    } else if !items.isEmpty,
                              !current.trimmingCharacters(in: .whitespaces).isEmpty,
                              !isBlockStart(current.trimmingCharacters(in: .whitespaces)),
                              tableAlignments(lines, at: index) == nil {
                        let last = items.removeLast()
                        let continued = current.trimmingCharacters(in: .whitespaces)
                        items.append(MarkdownListItem(
                            marker: last.marker,
                            text: last.text + " " + continued,
                            depth: last.depth
                        ))
                        index += 1
                    } else {
                        break
                    }
                }
                blocks.append(.list(items))
                continue
            }

            if let alignments = tableAlignments(lines, at: index) {
                flushParagraph()
                let tableStart = index
                let withinHeaderCap = !alignments.isEmpty && scanCounts(trimmed).pipes <= maximumRenderedPipes
                let header = withinHeaderCap ? splitTableRow(trimmed) : []
                var tableCells = header.count
                index += 2
                var rows: [[String]] = []
                var withinCellCap = withinHeaderCap && tableCells <= maximumRenderedTableCells
                while index < lines.count {
                    let rowLine = lines[index].trimmingCharacters(in: .whitespaces)
                    guard !rowLine.isEmpty,
                          rowContainsUnescapedPipe(rowLine) else {
                        break
                    }
                    if !rowLine.hasPrefix("|") {
                        if isBlockStart(rowLine) { break }
                        if let item = listItem(from: lines[index]),
                           !item.text.hasPrefix("|") {
                            break
                        }
                    }
                    if withinCellCap {
                        let rowPipes = scanCounts(rowLine).pipes
                        let row = rowPipes <= maximumRenderedPipes
                            ? Array(splitTableRow(rowLine).prefix(header.count))
                            : []
                        tableCells += row.count
                        if rowPipes <= maximumRenderedPipes, tableCells <= maximumRenderedTableCells {
                            rows.append(row)
                        } else {
                            withinCellCap = false
                            rows.removeAll()
                        }
                    }
                    index += 1
                }
                if withinCellCap {
                    blocks.append(.table(MarkdownTable(header: header, alignments: alignments, rows: rows)))
                } else {
                    blocks.append(.plainText(lines[tableStart..<index].joined(separator: "\n")))
                }
                continue
            }

            paragraph.append(line)
            index += 1
        }

        flushParagraph()
        return blocks
    }

    private static func fenceLength(_ line: String) -> Int? {
        let ticks = line.prefix { $0 == "`" }.count
        guard ticks >= 3, !line.dropFirst(ticks).contains("`") else { return nil }
        return ticks
    }

    private static func isClosingFence(_ line: String, _ openLength: Int) -> Bool {
        guard !line.isEmpty, line.allSatisfy({ $0 == "`" }) else { return false }
        return line.count >= openLength
    }

    private static func headingLevel(_ line: String) -> Int? {
        var hashes = 0
        for character in line {
            if character == "#" { hashes += 1 } else { break }
        }
        guard hashes >= 1, hashes <= 6 else { return nil }
        let rest = line.dropFirst(hashes)
        guard rest.first == " " else { return nil }
        return hashes
    }

    private static func isBlockStart(_ trimmed: String) -> Bool {
        fenceLength(trimmed) != nil
            || headingLevel(trimmed) != nil
            || trimmed.hasPrefix(">")
            || parseDetailsOpenTag(trimmed) != nil
            || isThematicBreak(trimmed)
    }

    public static func isThematicBreak(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard let first = trimmed.first, first == "-" || first == "*" || first == "_",
              trimmed.allSatisfy({ $0 == first || $0 == " " || $0 == "\t" }) else {
            return false
        }
        return trimmed.filter { $0 == first }.count >= 3
    }

    private static func tableAlignments(_ lines: [String], at index: Int) -> [MarkdownColumnAlignment]? {
        guard index + 1 < lines.count else { return nil }
        let headerLine = lines[index].trimmingCharacters(in: .whitespaces)
        let delimiterLine = lines[index + 1].trimmingCharacters(in: .whitespaces)
        guard rowContainsUnescapedPipe(headerLine) else { return nil }
        if scanCounts(delimiterLine).pipes > maximumRenderedPipes {
            let inner = delimiterLine.dropFirst(delimiterLine.first == "|" ? 1 : 0)
                .dropLast(delimiterLine.last == "|" ? 1 : 0)
            let cells = inner.split(separator: "|", omittingEmptySubsequences: false)
            let valid = !inner.isEmpty && scanCounts(headerLine).pipes + 1 >= cells.count && cells.allSatisfy { raw in
                let cell = raw.trimmingCharacters(in: .whitespaces)
                let dashes = cell.dropFirst(cell.first == ":" ? 1 : 0).dropLast(cell.last == ":" ? 1 : 0)
                return dashes.count >= 3 && dashes.allSatisfy { $0 == "-" }
            }
            return valid ? [] : nil
        }
        guard let alignments = tableDelimiterAlignments(delimiterLine),
              scanCounts(headerLine).pipes > maximumRenderedPipes
                  || splitTableRow(headerLine).count == alignments.count else {
            return nil
        }
        return alignments
    }

    private static func parseDetailsOpenTag(_ trimmed: String) -> (isOpen: Bool, inlineSummary: String?)? {
        let lower = trimmed.lowercased()
        guard lower.hasPrefix("<details") else { return nil }
        let afterKeyword = trimmed.dropFirst("<details".count)
        guard let next = afterKeyword.first, next == ">" || next.isWhitespace,
              let closeBracket = afterKeyword.firstIndex(of: ">") else { return nil }
        let attr = afterKeyword[..<closeBracket].trimmingCharacters(in: .whitespaces).lowercased()
        guard attr.isEmpty || attr == "open" || attr == #"open="""# || attr == "open=''"
                || attr == #"open="open""# || attr == "open='open'" else { return nil }
        let remainder = String(afterKeyword[afterKeyword.index(after: closeBracket)...])
            .trimmingCharacters(in: .whitespaces)
        if remainder.isEmpty { return (!attr.isEmpty, nil) }
        let remLower = remainder.lowercased()
        guard remLower.hasPrefix("<summary>"), remLower.hasSuffix("</summary>"),
              remainder.count >= "<summary></summary>".count else { return nil }
        let summary = String(remainder.dropFirst("<summary>".count).dropLast("</summary>".count))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return (!attr.isEmpty, summary)
    }

    private static func listItem(from line: String) -> MarkdownListItem? {
        guard !isThematicBreak(line) else { return nil }
        let leading = line.prefix { $0 == " " || $0 == "\t" }
        let depth = leading.reduce(0) { $0 + ($1 == "\t" ? 4 : 1) } / 2
        let body = line.dropFirst(leading.count)

        if let first = body.first, "-*+".contains(first) {
            let rest = body.dropFirst()
            guard rest.first == " " else { return nil }
            return MarkdownListItem(
                marker: "\u{2022}",
                text: rest.trimmingCharacters(in: .whitespaces),
                depth: depth
            )
        }

        let digits = body.prefix { $0.isNumber }
        if !digits.isEmpty {
            let afterDigits = body.dropFirst(digits.count)
            guard afterDigits.first == ".", afterDigits.dropFirst().first == " " else {
                return nil
            }
            return MarkdownListItem(
                marker: "\(digits).",
                text: afterDigits.dropFirst().trimmingCharacters(in: .whitespaces),
                depth: depth
            )
        }

        return nil
    }

    private static func rowContainsUnescapedPipe(_ line: String) -> Bool {
        var backslashes = 0
        for character in line {
            if character == "|", backslashes % 2 == 0 { return true }
            backslashes = character == "\\" ? backslashes + 1 : 0
        }
        return false
    }

    public static func splitTableRow(_ line: String) -> [String] {
        var cells: [String] = []
        var current = ""
        var backslashes = 0
        for character in line {
            if character == "|" {
                if backslashes % 2 == 0 {
                    cells.append(current)
                    current = ""
                } else {
                    current.removeLast()
                    current.append("|")
                }
            } else {
                current.append(character)
            }
            backslashes = character == "\\" ? backslashes + 1 : 0
        }
        cells.append(current)
        var trimmed = cells.map { $0.trimmingCharacters(in: .whitespaces) }
        if trimmed.first == "" { trimmed.removeFirst() }
        if trimmed.last == "" { trimmed.removeLast() }
        return trimmed
    }

    public static func tableDelimiterAlignments(_ line: String) -> [MarkdownColumnAlignment]? {
        guard rowContainsUnescapedPipe(line) else { return nil }
        let cells = splitTableRow(line)
        guard !cells.isEmpty else { return nil }
        var alignments: [MarkdownColumnAlignment] = []
        for cell in cells {
            let leadingColon = cell.hasPrefix(":")
            let trailingColon = cell.hasSuffix(":")
            let dashes = cell.dropFirst(leadingColon ? 1 : 0)
                .dropLast(trailingColon ? 1 : 0)
            guard dashes.count >= 3, dashes.allSatisfy({ $0 == "-" }) else {
                return nil
            }
            switch (leadingColon, trailingColon) {
            case (true, true): alignments.append(.center)
            case (false, true): alignments.append(.trailing)
            default: alignments.append(.leading)
            }
        }
        return alignments
    }
}

#if (canImport(UIKit) && !os(watchOS)) || canImport(AppKit)

#if canImport(UIKit) && !os(watchOS)
private typealias PlatformFont = UIFont
private typealias PlatformFontDescriptor = UIFontDescriptor
private typealias PlatformColor = UIColor
#elseif canImport(AppKit)
private typealias PlatformFont = NSFont
private typealias PlatformFontDescriptor = NSFontDescriptor
private typealias PlatformColor = NSColor
#endif

/// Renders a practical subset of Markdown (headings, ordered/unordered lists,
/// fenced code blocks, blockquotes, tables, plus inline emphasis, links, and
/// inline code) as native views with standard platform text selection controls.
public struct MarkdownText: View, Equatable {
    public let text: String
    private var nestingDepth = 0
    private var initialBudget = MarkdownParser.RenderBudget()

    public init(text: String) { self.text = text }
    fileprivate init(text: String, nestingDepth: Int, budget: MarkdownParser.RenderBudget) {
        self.text = text; self.nestingDepth = nestingDepth; self.initialBudget = budget
    }

    public static let quoteBarAttribute = NSAttributedString.Key(
        "CopilotProjects.MarkdownQuoteBar"
    )
    public static let tableHeaderDividerAttribute = NSAttributedString.Key(
        "CopilotProjects.MarkdownTableHeaderDivider"
    )
    fileprivate static let tableCellFragmentAttribute = NSAttributedString.Key(
        "CopilotProjects.MarkdownTableCellFragment"
    )
    fileprivate static let tableSeparatorPositionAttribute = NSAttributedString.Key(
        "CopilotProjects.MarkdownTableSeparatorPosition"
    )
    fileprivate static let tableRowBreakAttribute = NSAttributedString.Key("CopilotProjects.MarkdownTableRowBreak")
    fileprivate static let tableAccessibilityLabelAttribute = NSAttributedString.Key(
        "CopilotProjects.MarkdownTableAccessibilityLabel"
    )

    fileprivate struct TableCellFragment: Hashable {
        let row: Int
        let column: Int
        let fullCellText: String
        let rangeInCell: NSRange
    }

    fileprivate struct TableSeparatorPosition: Hashable {
        let row: Int
        let leftColumn: Int
        let rightColumn: Int
    }

    fileprivate struct TableHeaderDividerInfo: Hashable {
        let tableWidth: CGFloat
        let firstBodyRowCharacterIndex: Int
    }

    #if canImport(UIKit) && !os(watchOS)
    public static let headingLevelAttribute = NSAttributedString.Key.accessibilityTextHeadingLevel
    #else
    public static let headingLevelAttribute = NSAttributedString.Key("AXHeadingLevel")
    #endif

    private enum TextRole {
        case heading(Int)
        case body
        case footnote
    }

    fileprivate enum ProsePart: Equatable {
        case heading(level: Int, text: String)
        case paragraph(String)
        case list([MarkdownListItem])
        case quote(String)
    }

    fileprivate enum RenderSegment: Equatable {
        case plain(String)
        case prose([ProsePart])
        case thematicBreak
        case codeBlock(String)
        case table(MarkdownTable)
        case details(MarkdownDetails, parseSummaryInline: Bool, budget: MarkdownParser.RenderBudget)
    }

    fileprivate struct RenderKey: Equatable {
        let segment: RenderSegment
        let styleContext: StyleContext
        let layoutDirection: LayoutDirection
    }

    fileprivate static func makeSegmentAttributedText(_ key: RenderKey) -> NSAttributedString {
        switch key.segment {
        case let .plain(text):
            makePlainAttributedText(text, styleContext: key.styleContext)
        case let .prose(parts):
            makeProseAttributedText(parts, styleContext: key.styleContext)
        case let .codeBlock(code):
            makeCodeBlockAttributedText(code, styleContext: key.styleContext)
        case let .table(table):
            makeTableAttributedText(table, styleContext: key.styleContext, layoutDirection: key.layoutDirection)
        case .thematicBreak, .details:
            NSAttributedString()
        }
    }

    public var body: some View {
        if !MarkdownParser.isWithinDocumentLimits(text) {
            SelectableMarkdownText(wraps: true, segment: .plain(text))
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            VStack(alignment: .leading, spacing: 8) {
                var budget = initialBudget
                let segments = Self.segments(from: MarkdownParser.blocks(from: text), nestingDepth: nestingDepth, budget: &budget)
                ForEach(Array(segments.enumerated()), id: \.offset) { _, segment in
                    view(for: segment)
                }
            }
        }
    }

    fileprivate static func plainTableText(_ table: MarkdownTable) -> String {
        let columns = max(table.header.count, 1)
        return ([table.header] + table.rows).map {
            $0.prefix(columns).map { $0.replacingOccurrences(of: "\t", with: "    ") }.joined(separator: "\t")
        }.joined(separator: "\n")
    }

    private static func plainBlockText(_ block: MarkdownBlock) -> String {
        switch block {
        case let .heading(_, text), let .paragraph(text), let .plainText(text), let .codeBlock(text), let .quote(text):
            return text
        case let .list(items):
            return items.map { item in
                String(repeating: "  ", count: max(0, item.depth)) + "\(item.marker) \(item.text)"
            }.joined(separator: "\n")
        case let .table(table):
            return plainTableText(table)
        case let .details(details):
            let summary = details.summary.isEmpty ? "Details" : details.summary
            return details.body.isEmpty ? summary : "\(summary)\n\(details.body)"
        }
    }

    private static func segments(
        from blocks: [MarkdownBlock],
        nestingDepth: Int,
        budget: inout MarkdownParser.RenderBudget
    ) -> [RenderSegment] {
        var result: [RenderSegment] = []
        var currentProse: [ProsePart] = []
        var proseStartBudget = budget

        func appendSegment(_ segment: RenderSegment) {
            result.append(segment)
            budget.segmentsRemaining = max(0, budget.segmentsRemaining - 1)
        }

        func flushProse() {
            guard !currentProse.isEmpty else { return }
            appendSegment(.prose(currentProse))
            currentProse = []
        }

        func appendProse(_ part: ProsePart, inlineOk: Bool, at index: Int) -> Bool {
            if inlineOk {
                currentProse.append(part)
                return true
            }
            if budget.segmentsRemaining <= 1, !currentProse.isEmpty {
                let startIndex = index - currentProse.count
                budget = proseStartBudget
                currentProse = []
                appendSegment(.plain(blocks[startIndex...].map(plainBlockText(_:)).joined(separator: "\n\n")))
                return false
            }
            flushProse()
            if budget.segmentsRemaining <= 1, index < blocks.count - 1 {
                appendSegment(.plain(blocks[index...].map(plainBlockText(_:)).joined(separator: "\n\n")))
                return false
            }
            appendSegment(.plain(plainBlockText(blocks[index])))
            return true
        }

        let lastSegmentStartIndex = blocks.lastIndex(where: \.startsNewSegment) ?? -1
        for (index, block) in blocks.enumerated() {
            if currentProse.isEmpty { proseStartBudget = budget }
            let remainingAfterProse = budget.segmentsRemaining - (currentProse.isEmpty ? 0 : 1)
            let needsMultipleSegments = index < blocks.count - 1
                && (block.startsNewSegment || lastSegmentStartIndex > index)
            if (block.startsNewSegment || currentProse.isEmpty),
               remainingAfterProse <= 0 || (remainingAfterProse == 1 && needsMultipleSegments) {
                flushProse()
                let tail = blocks[index...].map(plainBlockText(_:)).joined(separator: "\n\n")
                appendSegment(.plain(tail))
                break
            }
            switch block {
            case let .heading(level, text):
                if !appendProse(.heading(level: level, text: text), inlineOk: budget.consumeInline(text), at: index) { return result }
            case let .paragraph(text):
                if MarkdownParser.isThematicBreak(text) {
                    flushProse()
                    appendSegment(.thematicBreak)
                } else if !appendProse(.paragraph(text), inlineOk: budget.consumeInline(text), at: index) {
                    return result
                }
            case let .plainText(text):
                flushProse()
                appendSegment(.plain(text))
            case let .list(items):
                let markers = items.reduce(0) { $0 + MarkdownParser.scanCounts($1.text).inlineMarkers }
                if !appendProse(.list(items), inlineOk: budget.consumeInline(markers), at: index) { return result }
            case let .quote(text):
                if !appendProse(.quote(text), inlineOk: budget.consumeInline(text), at: index) { return result }
            case let .codeBlock(code):
                flushProse()
                appendSegment(.codeBlock(code))
            case let .table(table):
                flushProse()
                if budget.consumeTable(table) {
                    appendSegment(.table(table))
                } else {
                    appendSegment(.plain(plainTableText(table)))
                }
            case let .details(details):
                flushProse()
                let outerReserve = index < blocks.count - 1 ? 1 : 0
                guard nestingDepth + 1 <= MarkdownParser.maximumDetailsNestingDepth,
                      budget.segmentsRemaining >= 1 + (details.body.isEmpty ? 0 : 1) + outerReserve else {
                    appendSegment(.plain(plainBlockText(.details(details))))
                    continue
                }
                let parseSummaryInline = budget.consumeInline(details.summary.isEmpty ? "Details" : details.summary)
                budget.segmentsRemaining -= 1 + outerReserve
                let childBudget = budget
                if !details.body.isEmpty {
                    _ = Self.segments(from: MarkdownParser.blocks(from: details.body), nestingDepth: nestingDepth + 1, budget: &budget)
                }
                budget.segmentsRemaining += outerReserve
                result.append(.details(details, parseSummaryInline: parseSummaryInline, budget: childBudget))
            }
        }
        flushProse()
        return result
    }

    @ViewBuilder
    private func view(for segment: RenderSegment) -> some View {
        switch segment {
        case .plain, .prose:
            SelectableMarkdownText(wraps: true, segment: segment)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        case .thematicBreak:
            Divider()
                .padding(.vertical, 2)
        case let .codeBlock(code):
            MarkdownCodeBlockView(code: code)
        case .table:
            ScrollView(.horizontal, showsIndicators: false) {
                SelectableMarkdownText(wraps: false, segment: segment)
                    .padding(10)
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                Self.containerBackgroundColor,
                in: RoundedRectangle(cornerRadius: 8)
            )
        case let .details(details, parseSummaryInline, budget):
            MarkdownDetailsView(details: details, parseSummaryInline: parseSummaryInline, nestingDepth: nestingDepth + 1, budget: budget)
        }
    }

    private static let cellWidth: CGFloat = 280
    private static let minCellWidth: CGFloat = 36
    private static let tableColumnSpacing: CGFloat = 14

    fileprivate static var containerBackgroundColor: Color {
        #if canImport(UIKit) && !os(watchOS)
        Color(uiColor: .tertiarySystemBackground)
        #else
        Color.primary.opacity(0.06)
        #endif
    }

    fileprivate static var primaryLabelColor: PlatformColor {
        #if canImport(UIKit) && !os(watchOS)
        .label
        #else
        .labelColor
        #endif
    }

    fileprivate static var secondaryLabelColor: PlatformColor {
        #if canImport(UIKit) && !os(watchOS)
        .secondaryLabel
        #else
        .secondaryLabelColor
        #endif
    }

    public static func resolvedTableTextAlignment(
        _ alignments: [MarkdownColumnAlignment],
        column: Int,
        layoutDirection: LayoutDirection
    ) -> NSTextAlignment {
        let isRTL = layoutDirection == .rightToLeft
        let columnAlignment = column < alignments.count ? alignments[column] : .leading
        switch columnAlignment {
        case .leading: return isRTL ? .right : .left
        case .center: return .center
        case .trailing: return isRTL ? .left : .right
        }
    }

    fileprivate static func copyToPasteboard(_ string: String) {
        #if canImport(UIKit) && !os(watchOS)
        UIPasteboard.general.string = string
        #elseif canImport(AppKit)
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(string, forType: .string)
        #endif
    }
}

private struct MarkdownCodeBlockView: View {
    let code: String
    @State private var didCopy = false
    @State private var isHoveringButton = false
    @State private var resetTask: Task<Void, Never>?

    var body: some View {
        SelectableMarkdownText(wraps: true, segment: .codeBlock(code))
            .fixedSize(horizontal: false, vertical: true)
            .padding(.leading, 10)
            .padding(.vertical, 10)
            #if canImport(UIKit)
            .padding(.trailing, 54)
            .frame(maxWidth: .infinity, minHeight: 54, alignment: .leading)
            // A minimum height with no maximum takes a smaller height proposal, so a code block
            // taller than 54 pt shrank to it and was clipped.
            .fixedSize(horizontal: false, vertical: true)
            #else
            .padding(.trailing, 34)
            .frame(maxWidth: .infinity, minHeight: 34, alignment: .leading)
            #endif
            .overlay(alignment: .topTrailing) {
                Button {
                    MarkdownText.copyToPasteboard(code)
                    didCopy = true
                    resetTask?.cancel()
                    resetTask = Task { @MainActor in
                        try? await ContinuousClock().sleep(until: .now.advanced(by: .milliseconds(1_500)))
                        guard !Task.isCancelled else { return }
                        didCopy = false
                    }
                } label: {
                    Image(systemName: didCopy ? "checkmark" : "doc.on.doc")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(didCopy ? Color.green : .secondary)
                        #if canImport(UIKit)
                        .frame(width: 44, height: 44)
                        #else
                        .frame(width: 24, height: 24)
                        #endif
                        .background(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(Color.primary.opacity(isHoveringButton ? 0.08 : 0))
                        )
                        .contentShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                }
                .buttonStyle(.plain)
                .onHover { isHoveringButton = $0 }
                .padding(5)
                .help(didCopy ? "Copied" : "Copy code")
                .accessibilityLabel(didCopy ? "Copied" : "Copy code")
                .accessibilityIdentifier("markdown-code-copy-button")
            }
            .background(
                MarkdownText.containerBackgroundColor,
                in: RoundedRectangle(cornerRadius: 8)
            )
            .onChange(of: code) { _, _ in
                resetTask?.cancel()
                didCopy = false
            }
            .onDisappear {
                resetTask?.cancel()
                didCopy = false
            }
    }
}

private struct MarkdownDetailsView: View {
    let details: MarkdownDetails
    let parseSummaryInline: Bool
    let nestingDepth: Int
    let budget: MarkdownParser.RenderBudget
    @State private var isExpanded: Bool

    init(details: MarkdownDetails, parseSummaryInline: Bool, nestingDepth: Int, budget: MarkdownParser.RenderBudget) {
        self.details = details; self.parseSummaryInline = parseSummaryInline; self.nestingDepth = nestingDepth; self.budget = budget
        _isExpanded = State(initialValue: details.isOpen)
    }

    var body: some View {
        let summaryText = details.summary.isEmpty ? "Details" : details.summary
        let attributedSummary = parseSummaryInline ? MarkdownParser.inline(summaryText) : AttributedString(summaryText)
        VStack(alignment: .leading, spacing: 6) {
            Button { isExpanded.toggle() } label: {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Image(systemName: "chevron.right").font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary).rotationEffect(.degrees(isExpanded ? 90 : 0))
                    Text(attributedSummary).font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary).multilineTextAlignment(.leading)
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity, alignment: .leading).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(String(attributedSummary.characters))
            .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")
            .accessibilityHint(isExpanded ? "Double-tap to collapse" : "Double-tap to expand")

            if isExpanded, !details.body.isEmpty {
                MarkdownText(text: details.body, nestingDepth: nestingDepth, budget: budget)
                    .padding(.leading, 10).padding(.vertical, 2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .overlay(alignment: .leading) {
                        RoundedRectangle(cornerRadius: 1.5).fill(Color.secondary.opacity(0.35)).frame(width: 2)
                    }
            }
        }
        .padding(10).frame(maxWidth: .infinity, alignment: .leading)
        .background(MarkdownText.containerBackgroundColor, in: RoundedRectangle(cornerRadius: 8))
        .onChange(of: details.isOpen) { _, newValue in isExpanded = newValue }
    }
}

extension MarkdownText {

    fileprivate struct StyleContext: Equatable {
        let dynamicTypeSize: DynamicTypeSize
        let legibilityWeight: LegibilityWeight?

        #if canImport(UIKit) && !os(watchOS)
        var traitCollection: UITraitCollection {
            var traits: [UITraitCollection] = [
                UITraitCollection(
                    preferredContentSizeCategory: UIContentSizeCategory(dynamicTypeSize)
                ),
            ]
            if let legibilityWeight {
                traits.append(
                    UITraitCollection(
                        legibilityWeight: legibilityWeight == .bold ? .bold : .regular
                    )
                )
            }
            return UITraitCollection(traitsFrom: traits)
        }
        #endif
    }

    private static func makePlainAttributedText(
        _ string: String,
        styleContext: StyleContext
    ) -> NSAttributedString {
        let font = scaledSystemFont(
            role: .body,
            weight: .regular,
            styleContext: styleContext
        )
        let paragraphStyle = defaultParagraphStyle(
            alignment: .natural,
            wraps: true,
            firstLineHeadIndent: 0,
            headIndent: 0,
            tabStopLocation: nil,
            paragraphSpacing: 0
        )
        return NSAttributedString(
            string: string,
            attributes: [
                .font: font,
                .foregroundColor: primaryLabelColor,
                .paragraphStyle: paragraphStyle,
            ]
        )
    }

    private static func makeProseAttributedText(
        _ parts: [ProsePart],
        styleContext: StyleContext
    ) -> NSAttributedString {
        let result = NSMutableAttributedString()
        for (partIndex, part) in parts.enumerated() {
            let isLastPart = partIndex == parts.count - 1
            switch part {
            case let .heading(level, text):
                let attributed = NSMutableAttributedString(
                    attributedString: makeAttributedText(
                        MarkdownParser.inline(text),
                        role: .heading(level),
                        weight: .semibold,
                        foregroundColor: primaryLabelColor,
                        alignment: .natural,
                        wraps: true,
                        trailingParagraphSpacing: isLastPart ? 0 : 8,
                        styleContext: styleContext
                    )
                )
                if attributed.length > 0 {
                    attributed.addAttribute(
                        headingLevelAttribute,
                        value: NSNumber(value: min(max(level, 1), 6)),
                        range: NSRange(location: 0, length: attributed.length)
                    )
                }
                result.append(attributed)
                if !isLastPart {
                    result.append(NSAttributedString(string: "\n"))
                }
            case let .paragraph(text):
                let attributed = makeAttributedText(
                    MarkdownParser.inline(text),
                    role: .body,
                    weight: .regular,
                    foregroundColor: primaryLabelColor,
                    alignment: .natural,
                    wraps: true,
                    trailingParagraphSpacing: isLastPart ? 0 : 8,
                    styleContext: styleContext
                )
                result.append(attributed)
                if !isLastPart {
                    result.append(NSAttributedString(string: "\n"))
                }
            case let .quote(text):
                let attributed = NSMutableAttributedString(
                    attributedString: makeAttributedText(
                        MarkdownParser.inline(text),
                        role: .body,
                        weight: .regular,
                        foregroundColor: secondaryLabelColor,
                        alignment: .natural,
                        wraps: true,
                        firstLineHeadIndent: 11,
                        headIndent: 11,
                        trailingParagraphSpacing: isLastPart ? 0 : 8,
                        styleContext: styleContext
                    )
                )
                if attributed.length > 0 {
                    attributed.addAttribute(
                        quoteBarAttribute,
                        value: partIndex + 1,
                        range: NSRange(location: 0, length: attributed.length)
                    )
                }
                result.append(attributed)
                if !isLastPart {
                    result.append(NSAttributedString(string: "\n"))
                }
            case let .list(items):
                for (itemIndex, item) in items.enumerated() {
                    let isLastItem = itemIndex == items.count - 1
                    let spacing: CGFloat = isLastItem ? (isLastPart ? 0 : 8) : 4
                    let attributedItem = makeListItemAttributedText(
                        item,
                        trailingParagraphSpacing: spacing,
                        styleContext: styleContext
                    )
                    result.append(attributedItem)
                    if !(isLastPart && isLastItem) {
                        result.append(NSAttributedString(string: "\n"))
                    }
                }
            }
        }
        return result
    }

    private static func makeListItemAttributedText(
        _ item: MarkdownListItem,
        trailingParagraphSpacing: CGFloat,
        styleContext: StyleContext
    ) -> NSAttributedString {
        let baseFont = scaledSystemFont(
            role: .body,
            weight: .regular,
            monospacedDigits: true,
            styleContext: styleContext
        )
        let baseIndent = CGFloat(min(item.depth, 6)) * 14
        let markerWidth = ceil(
            (item.marker as NSString).size(withAttributes: [.font: baseFont]).width
        )
        let textIndent = baseIndent + markerWidth + 8

        let bodyAttributed = makeAttributedText(
            MarkdownParser.inline(item.text),
            role: .body,
            weight: .regular,
            foregroundColor: primaryLabelColor,
            alignment: .natural,
            wraps: true,
            firstLineHeadIndent: baseIndent,
            headIndent: textIndent,
            tabStopLocation: textIndent,
            trailingParagraphSpacing: trailingParagraphSpacing,
            styleContext: styleContext
        )
        let itemParagraphStyle = (bodyAttributed.length > 0
            ? bodyAttributed.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle
            : nil) ?? defaultParagraphStyle(
                alignment: .natural,
                wraps: true,
                firstLineHeadIndent: baseIndent,
                headIndent: textIndent,
                tabStopLocation: textIndent,
                paragraphSpacing: trailingParagraphSpacing
            )

        let prefix = NSMutableAttributedString(
            string: "\(item.marker)\t",
            attributes: [
                .font: baseFont,
                .foregroundColor: secondaryLabelColor,
                .paragraphStyle: itemParagraphStyle,
            ]
        )
        prefix.append(bodyAttributed)
        return prefix
    }

    private static func makeCodeBlockAttributedText(
        _ code: String,
        styleContext: StyleContext
    ) -> NSAttributedString {
        let font = scaledMonospacedFont(
            role: .footnote,
            weight: .regular,
            styleContext: styleContext
        )
        let paragraphStyle = defaultParagraphStyle(
            alignment: .natural,
            wraps: true,
            firstLineHeadIndent: 0,
            headIndent: 0,
            tabStopLocation: nil,
            paragraphSpacing: 0
        )
        return NSAttributedString(
            string: code,
            attributes: [
                .font: font,
                .foregroundColor: primaryLabelColor,
                .paragraphStyle: paragraphStyle,
            ]
        )
    }

    private static func makeTableAttributedText(
        _ table: MarkdownTable,
        styleContext: StyleContext,
        layoutDirection: LayoutDirection
    ) -> NSAttributedString {
        let columns = max(table.header.count, 1)
        let headerCells: [NSAttributedString] = (0..<columns).map { column in
            let text = column < table.header.count ? table.header[column] : ""
            return makeAttributedText(
                MarkdownParser.inline(text.replacingOccurrences(of: "\t", with: "    ")),
                role: .body,
                weight: .semibold,
                foregroundColor: primaryLabelColor,
                alignment: .natural,
                wraps: true,
                styleContext: styleContext
            )
        }
        let bodyRows: [[NSAttributedString]] = table.rows.map { row in
            (0..<columns).map { column in
                let text = column < row.count ? row[column] : ""
                return makeAttributedText(
                    MarkdownParser.inline(text.replacingOccurrences(of: "\t", with: "    ")),
                    role: .body,
                    weight: .regular,
                    foregroundColor: primaryLabelColor,
                    alignment: .natural,
                    wraps: true,
                    styleContext: styleContext
                )
            }
        }

        let columnWidths: [CGFloat] = (0..<columns).map { column in
            var widest = minCellWidth
            for cell in [headerCells[column]] + bodyRows.map({ $0[column] }) where cell.length > 0 {
                let measured = ceil(
                    cell.boundingRect(
                        with: CGSize(
                            width: CGFloat.greatestFiniteMagnitude,
                            height: CGFloat.greatestFiniteMagnitude
                        ),
                        options: [.usesLineFragmentOrigin, .usesFontLeading],
                        context: nil
                    ).width
                )
                widest = max(widest, min(cellWidth, measured))
            }
            return widest
        }

        var columnOrigins: [CGFloat] = []
        var runningX: CGFloat = 0
        for (column, width) in columnWidths.enumerated() {
            columnOrigins.append(runningX)
            runningX += width + (column < columns - 1 ? tableColumnSpacing : 0)
        }

        let firstColumnResolvedAlignment = resolvedTableTextAlignment(
            table.alignments,
            column: 0,
            layoutDirection: layoutDirection
        )
        let usesLeadingTabForFirstColumn = columns > 1 && firstColumnResolvedAlignment != .left
        let tabStopColumns = usesLeadingTabForFirstColumn ? Array(0..<columns) : Array(1..<columns)
        let tabStops: [NSTextTab] = tabStopColumns.map { column in
            let alignment = resolvedTableTextAlignment(
                table.alignments,
                column: column,
                layoutDirection: layoutDirection
            )
            let location: CGFloat = switch alignment {
            case .center:
                columnOrigins[column] + columnWidths[column] / 2
            case .right:
                columnOrigins[column] + columnWidths[column]
            default:
                columnOrigins[column]
            }
            return NSTextTab(textAlignment: alignment, location: location)
        }
        let paragraphAlignment: NSTextAlignment = columns == 1 ? firstColumnResolvedAlignment : .left

        let allRows = [headerCells] + bodyRows
        let logicalAccessibilityText = allRows.map { rowCells in
            rowCells.map(\.string).joined(separator: "\t")
        }.joined(separator: "\n")
        let result = NSMutableAttributedString()
        let fallbackFont = scaledSystemFont(
            role: .body,
            weight: .regular,
            styleContext: styleContext
        )
        var firstBodyRowCharIndex: Int?
        var totalVisualCells = 0
        var totalGridSlots = 0

        for (rowIndex, rowCells) in allRows.enumerated() {
            let isHeader = rowIndex == 0
            let isLastRow = rowIndex == allRows.count - 1
            if rowIndex == 1 {
                firstBodyRowCharIndex = result.length
            }
            let maxCellLines = min(
                MarkdownParser.maximumRenderedTableCells - totalVisualCells - columns + 1,
                (MarkdownParser.maximumDocumentTableCells * 2 - totalGridSlots) / columns
            )
            let wrappedColumns: [[NSAttributedString]] = maxCellLines < 1 ? [] : (0..<columns).map { column in
                wrapCellIntoLines(
                    rowCells[column],
                    width: columnWidths[column],
                    row: rowIndex,
                    column: column,
                    maxLines: maxCellLines
                )
            }
            let visualLineCount = max(1, wrappedColumns.map(\.count).max() ?? 1)
            totalVisualCells += maxCellLines < 1 ? columns : wrappedColumns.reduce(0) { $0 + $1.count }
            totalGridSlots += columns * visualLineCount
            guard visualLineCount <= maxCellLines,
                  totalVisualCells <= MarkdownParser.maximumRenderedTableCells else {
                return makePlainAttributedText(logicalAccessibilityText, styleContext: styleContext)
            }

            for lineIndex in 0..<visualLineCount {
                let isLastVisualLine = lineIndex == visualLineCount - 1
                let spacingAfterLine: CGFloat = if !isLastVisualLine {
                    0
                } else if isLastRow {
                    0
                } else if isHeader {
                    12
                } else {
                    6
                }
                let lineStyle = NSMutableParagraphStyle()
                lineStyle.alignment = paragraphAlignment
                lineStyle.baseWritingDirection = .leftToRight
                lineStyle.lineBreakMode = .byClipping
                lineStyle.paragraphSpacing = spacingAfterLine
                lineStyle.tabStops = tabStops

                let lineAttributed = NSMutableAttributedString()
                if usesLeadingTabForFirstColumn {
                    lineAttributed.append(
                        NSAttributedString(
                            string: "\t",
                            attributes: [
                                .font: fallbackFont,
                                .foregroundColor: primaryLabelColor,
                            ]
                        )
                    )
                }
                for column in 0..<columns {
                    if column > 0 {
                        lineAttributed.append(
                            NSAttributedString(
                                string: "\t",
                                attributes: [
                                    .font: fallbackFont,
                                    .foregroundColor: primaryLabelColor,
                                    tableSeparatorPositionAttribute: TableSeparatorPosition(
                                        row: rowIndex,
                                        leftColumn: column - 1,
                                        rightColumn: column
                                    ),
                                ]
                            )
                        )
                    }
                    let columnLines = wrappedColumns[column]
                    if lineIndex < columnLines.count {
                        lineAttributed.append(columnLines[lineIndex])
                    }
                }
                if lineAttributed.length == 0 {
                    lineAttributed.append(
                        NSAttributedString(
                            string: " ",
                            attributes: [
                                .font: fallbackFont,
                                .foregroundColor: primaryLabelColor,
                                tableSeparatorPositionAttribute: TableSeparatorPosition(
                                    row: rowIndex,
                                    leftColumn: 0,
                                    rightColumn: 0
                                ),
                            ]
                        )
                    )
                }
                lineAttributed.addAttribute(
                    .paragraphStyle,
                    value: lineStyle,
                    range: NSRange(location: 0, length: lineAttributed.length)
                )
                result.append(lineAttributed)
                if !(isLastRow && isLastVisualLine) {
                    var breakAttributes: [NSAttributedString.Key: Any] = [
                        .font: fallbackFont,
                        .foregroundColor: primaryLabelColor,
                        .paragraphStyle: lineStyle,
                    ]
                    if isLastVisualLine {
                        breakAttributes[tableRowBreakAttribute] = rowIndex
                    }
                    result.append(
                        NSAttributedString(
                            string: "\n",
                            attributes: breakAttributes
                        )
                    )
                }
            }
        }

        if result.length > 0 {
            let fullRange = NSRange(location: 0, length: result.length)
            result.addAttribute(
                tableAccessibilityLabelAttribute,
                value: logicalAccessibilityText,
                range: fullRange
            )
            result.addAttribute(
                tableHeaderDividerAttribute,
                value: TableHeaderDividerInfo(
                    tableWidth: max(runningX, 1),
                    firstBodyRowCharacterIndex: firstBodyRowCharIndex ?? -1
                ),
                range: NSRange(location: 0, length: 1)
            )
        }

        return result
    }

    private static func wrapCellIntoLines(
        _ cell: NSAttributedString,
        width: CGFloat,
        row: Int,
        column: Int,
        maxLines: Int
    ) -> [NSAttributedString] {
        let fullText = cell.string
        guard cell.length > 0 else { return [NSAttributedString()] }
        let singleLineWidth = ceil(
            cell.boundingRect(
                with: CGSize(
                    width: CGFloat.greatestFiniteMagnitude,
                    height: CGFloat.greatestFiniteMagnitude
                ),
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                context: nil
            ).width
        )
        if singleLineWidth <= width && !fullText.contains("\n") {
            let annotated = NSMutableAttributedString(attributedString: cell)
            annotated.addAttribute(
                tableCellFragmentAttribute,
                value: TableCellFragment(
                    row: row,
                    column: column,
                    fullCellText: fullText,
                    rangeInCell: NSRange(location: 0, length: cell.length)
                ),
                range: NSRange(location: 0, length: annotated.length)
            )
            return [annotated]
        }

        let storage = NSTextStorage(attributedString: cell)
        let layoutManager = NSLayoutManager()
        let container = NSTextContainer(
            size: CGSize(width: max(1, width), height: CGFloat.greatestFiniteMagnitude)
        )
        container.lineFragmentPadding = 0
        container.lineBreakMode = .byWordWrapping
        layoutManager.addTextContainer(container)
        storage.addLayoutManager(layoutManager)

        var lines: [NSAttributedString] = []
        let totalGlyphs = layoutManager.numberOfGlyphs
        var glyphIndex = 0
        let nsString = storage.string as NSString
        while glyphIndex < totalGlyphs {
            var lineGlyphRange = NSRange(location: 0, length: 0)
            _ = layoutManager.lineFragmentRect(
                forGlyphAt: glyphIndex,
                effectiveRange: &lineGlyphRange
            )
            guard lineGlyphRange.length > 0 else { break }
            var charRange = layoutManager.characterRange(
                forGlyphRange: lineGlyphRange,
                actualGlyphRange: nil
            )
            while charRange.length > 0 {
                let lastChar = nsString.character(at: NSMaxRange(charRange) - 1)
                if lastChar == 0x0A || lastChar == 0x0D
                    || ((lastChar == 0x20 || lastChar == 0x09)
                        && charRange.length > 1
                        && NSMaxRange(lineGlyphRange) < totalGlyphs) {
                    charRange.length -= 1
                } else {
                    break
                }
            }
            let slice = NSMutableAttributedString(
                attributedString: storage.attributedSubstring(from: charRange)
            )
            if slice.length > 0 {
                slice.addAttribute(
                    tableCellFragmentAttribute,
                    value: TableCellFragment(
                        row: row,
                        column: column,
                        fullCellText: fullText,
                        rangeInCell: charRange
                    ),
                    range: NSRange(location: 0, length: slice.length)
                )
            }
            lines.append(slice)
            if lines.count > maxLines {
                break
            }
            glyphIndex = NSMaxRange(lineGlyphRange)
        }
        return lines.isEmpty ? [NSAttributedString()] : lines
    }

    fileprivate static func accessibilityText(for attributedText: NSAttributedString) -> String {
        if attributedText.length > 0,
           let tableLabel = attributedText.attribute(
               tableAccessibilityLabelAttribute,
               at: 0,
               effectiveRange: nil
           ) as? String {
            return tableLabel
        }
        return attributedText.string
    }

    fileprivate static func tableCopiedText(
        from attributedText: NSAttributedString,
        in selectedRange: NSRange
    ) -> String? {
        guard selectedRange.length > 0,
              NSMaxRange(selectedRange) <= attributedText.length else {
            return nil
        }
        let fullRange = NSRange(location: 0, length: attributedText.length)
        struct CellSpan {
            let fullCellText: String
            var start: Int
            var end: Int
        }
        var rows: [Int: [Int: CellSpan]] = [:]
        var rowCharSpans: [Int: (start: Int, end: Int)] = [:]

        attributedText.enumerateAttribute(
            tableCellFragmentAttribute,
            in: fullRange
        ) { value, attrRange, _ in
            guard let fragment = value as? TableCellFragment else { return }
            let overlap = NSIntersectionRange(selectedRange, attrRange)
            guard overlap.length > 0 else { return }
            if let existingSpan = rowCharSpans[fragment.row] {
                rowCharSpans[fragment.row] = (
                    start: min(existingSpan.start, overlap.location),
                    end: max(existingSpan.end, NSMaxRange(overlap))
                )
            } else {
                rowCharSpans[fragment.row] = (
                    start: overlap.location,
                    end: NSMaxRange(overlap)
                )
            }
            let cellLength = (fragment.fullCellText as NSString).length
            let startOffset = overlap.location - attrRange.location
            let endOffset = startOffset + overlap.length
            let startInCell = min(max(0, fragment.rangeInCell.location + startOffset), cellLength)
            let endInCell = min(
                max(startInCell, fragment.rangeInCell.location + min(endOffset, fragment.rangeInCell.length)),
                cellLength
            )
            if var existing = rows[fragment.row]?[fragment.column] {
                existing.start = min(existing.start, startInCell)
                existing.end = max(existing.end, endInCell)
                rows[fragment.row]?[fragment.column] = existing
            } else {
                rows[fragment.row, default: [:]][fragment.column] = CellSpan(
                    fullCellText: fragment.fullCellText,
                    start: startInCell,
                    end: endInCell
                )
            }
        }

        attributedText.enumerateAttribute(
            tableSeparatorPositionAttribute,
            in: selectedRange
        ) { value, attrRange, _ in
            guard let separator = value as? TableSeparatorPosition else { return }
            if let charSpan = rowCharSpans[separator.row],
               attrRange.location >= charSpan.start,
               NSMaxRange(attrRange) <= charSpan.end {
                return
            }
            if rows[separator.row]?[separator.leftColumn] == nil {
                rows[separator.row, default: [:]][separator.leftColumn] = CellSpan(
                    fullCellText: "",
                    start: 0,
                    end: 0
                )
            }
            if rows[separator.row]?[separator.rightColumn] == nil {
                rows[separator.row, default: [:]][separator.rightColumn] = CellSpan(
                    fullCellText: "",
                    start: 0,
                    end: 0
                )
            }
        }

        let sortedRows = rows.keys.sorted()
        guard let minRow = sortedRows.first, let maxRow = sortedRows.last else {
            return nil
        }

        var hasLeadingRowBreak = false
        var hasTrailingRowBreak = false
        attributedText.enumerateAttribute(tableRowBreakAttribute, in: selectedRange) { value, _, _ in
            guard let breakRow = value as? Int else { return }
            if breakRow < minRow { hasLeadingRowBreak = true }
            if breakRow >= maxRow { hasTrailingRowBreak = true }
        }

        let body = sortedRows.map { rowIndex in
            let rowCells = rows[rowIndex] ?? [:]
            guard let minCol = rowCells.keys.min(),
                  let maxCol = rowCells.keys.max() else {
                return ""
            }
            return (minCol...maxCol).map { columnIndex in
                guard let span = rowCells[columnIndex] else { return "" }
                let cellNS = span.fullCellText as NSString
                let safeStart = min(max(0, span.start), cellNS.length)
                let safeEnd = min(max(safeStart, span.end), cellNS.length)
                return cellNS.substring(with: NSRange(location: safeStart, length: safeEnd - safeStart))
            }.joined(separator: "\t")
        }.joined(separator: "\n")
        return (hasLeadingRowBreak ? "\n" : "") + body + (hasTrailingRowBreak ? "\n" : "")
    }

    fileprivate static func copiedText(
        from attributedText: NSAttributedString,
        in selectedRange: NSRange
    ) -> String {
        guard selectedRange.length > 0,
              NSMaxRange(selectedRange) <= attributedText.length else {
            return ""
        }
        return tableCopiedText(from: attributedText, in: selectedRange)
            ?? (attributedText.string as NSString).substring(with: selectedRange)
    }

    private static func makeAttributedText(
        _ content: AttributedString,
        role: TextRole,
        weight: PlatformFont.Weight,
        foregroundColor: PlatformColor,
        alignment: NSTextAlignment,
        wraps: Bool,
        firstLineHeadIndent: CGFloat = 0,
        headIndent: CGFloat = 0,
        tabStopLocation: CGFloat? = nil,
        trailingParagraphSpacing: CGFloat = 0,
        styleContext: StyleContext
    ) -> NSAttributedString {
        let result = NSMutableAttributedString()
        let baseParagraphStyle = defaultParagraphStyle(
            alignment: alignment,
            wraps: wraps,
            firstLineHeadIndent: firstLineHeadIndent,
            headIndent: headIndent,
            tabStopLocation: tabStopLocation,
            paragraphSpacing: 0
        )

        for run in content.runs {
            let substring = String(content[run.range].characters)
            let intent = run.inlinePresentationIntent ?? []
            var font: PlatformFont
            if intent.contains(.code) {
                font = scaledMonospacedFont(
                    role: role,
                    weight: intent.contains(.stronglyEmphasized) ? .bold : weight,
                    styleContext: styleContext
                )
            } else {
                font = scaledSystemFont(
                    role: role,
                    weight: weight,
                    bold: intent.contains(.stronglyEmphasized),
                    styleContext: styleContext
                )
            }
            if intent.contains(.emphasized) {
                font = applyingItalicTrait(to: font)
            }

            var attributes: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: foregroundColor,
                .paragraphStyle: baseParagraphStyle,
            ]
            if intent.contains(.strikethrough) {
                attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
            }
            if let link = run.link {
                attributes[.link] = link
            }
            result.append(NSAttributedString(string: substring, attributes: attributes))
        }

        if result.length > 0 {
            let nsString = result.string as NSString
            let lastBreak = nsString.range(of: "\n", options: .backwards)
            let lastParagraphStart = lastBreak.location == NSNotFound ? 0 : lastBreak.location + 1
            let lastParagraphRange = NSRange(
                location: lastParagraphStart,
                length: nsString.length - lastParagraphStart
            )
            let trailingStyle = defaultParagraphStyle(
                alignment: alignment,
                wraps: wraps,
                firstLineHeadIndent: lastParagraphStart == 0 ? firstLineHeadIndent : headIndent,
                headIndent: headIndent,
                tabStopLocation: tabStopLocation,
                paragraphSpacing: trailingParagraphSpacing
            )
            result.addAttribute(.paragraphStyle, value: trailingStyle, range: lastParagraphRange)

            if lastParagraphStart > 0 && firstLineHeadIndent != headIndent {
                let firstBreak = nsString.range(of: "\n")
                if firstBreak.location != NSNotFound && firstBreak.location + 1 < lastParagraphStart {
                    let middleRange = NSRange(
                        location: firstBreak.location + 1,
                        length: lastParagraphStart - (firstBreak.location + 1)
                    )
                    let middleStyle = defaultParagraphStyle(
                        alignment: alignment,
                        wraps: wraps,
                        firstLineHeadIndent: headIndent,
                        headIndent: headIndent,
                        tabStopLocation: tabStopLocation,
                        paragraphSpacing: 0
                    )
                    result.addAttribute(.paragraphStyle, value: middleStyle, range: middleRange)
                }
            }
        }

        return result
    }

    private static func defaultParagraphStyle(
        alignment: NSTextAlignment,
        wraps: Bool,
        firstLineHeadIndent: CGFloat,
        headIndent: CGFloat,
        tabStopLocation: CGFloat?,
        paragraphSpacing: CGFloat
    ) -> NSParagraphStyle {
        let style = NSMutableParagraphStyle()
        style.alignment = alignment
        style.lineBreakMode = wraps ? .byWordWrapping : .byClipping
        style.firstLineHeadIndent = firstLineHeadIndent
        style.headIndent = headIndent
        style.paragraphSpacing = paragraphSpacing
        if let tabStopLocation {
            style.tabStops = [NSTextTab(textAlignment: .left, location: tabStopLocation)]
        }
        return style
    }

    private static func effectiveFontWeight(
        _ weight: PlatformFont.Weight,
        bold: Bool = false,
        styleContext: StyleContext
    ) -> PlatformFont.Weight {
        let baseWeight: PlatformFont.Weight = bold ? .bold : weight
        guard styleContext.legibilityWeight == .bold else {
            return baseWeight
        }
        switch baseWeight {
        case .regular: return .semibold
        case .medium, .semibold: return .bold
        default: return .heavy
        }
    }

    private static func pointSize(
        for role: TextRole,
        styleContext: StyleContext
    ) -> CGFloat {
        #if canImport(UIKit) && !os(watchOS)
        let textStyle: UIFont.TextStyle = switch role {
        case .heading(1): .title2
        case .heading(2): .title3
        case .heading(3): .headline
        case .heading: .subheadline
        case .body: .body
        case .footnote: .footnote
        }
        return UIFontDescriptor.preferredFontDescriptor(
            withTextStyle: textStyle,
            compatibleWith: styleContext.traitCollection
        ).pointSize
        #else
        let textStyle: NSFont.TextStyle = switch role {
        case .heading(1): .title2
        case .heading(2): .title3
        case .heading(3): .headline
        case .heading: .subheadline
        case .body: .body
        case .footnote: .footnote
        }
        return NSFont.preferredFont(forTextStyle: textStyle).pointSize
        #endif
    }

    private static func scaledSystemFont(
        role: TextRole,
        weight: PlatformFont.Weight,
        bold: Bool = false,
        monospacedDigits: Bool = false,
        styleContext: StyleContext
    ) -> PlatformFont {
        let size = pointSize(for: role, styleContext: styleContext)
        let effectiveWeight = effectiveFontWeight(
            weight,
            bold: bold,
            styleContext: styleContext
        )
        return monospacedDigits
            ? PlatformFont.monospacedDigitSystemFont(ofSize: size, weight: effectiveWeight)
            : PlatformFont.systemFont(ofSize: size, weight: effectiveWeight)
    }

    private static func scaledMonospacedFont(
        role: TextRole,
        weight: PlatformFont.Weight,
        styleContext: StyleContext
    ) -> PlatformFont {
        let size = pointSize(for: role, styleContext: styleContext)
        return PlatformFont.monospacedSystemFont(
            ofSize: size,
            weight: effectiveFontWeight(weight, styleContext: styleContext)
        )
    }

    private static func applyingItalicTrait(to font: PlatformFont) -> PlatformFont {
        #if canImport(UIKit) && !os(watchOS)
        guard let descriptor = font.fontDescriptor.withSymbolicTraits(
            font.fontDescriptor.symbolicTraits.union(.traitItalic)
        ) else {
            return font
        }
        return UIFont(descriptor: descriptor, size: font.pointSize)
        #else
        let descriptor = font.fontDescriptor.withSymbolicTraits(
            font.fontDescriptor.symbolicTraits.union(.italic)
        )
        return NSFont(descriptor: descriptor, size: font.pointSize) ?? font
        #endif
    }
}

#if canImport(UIKit) && !os(watchOS)
/// A read-only `UITextView` that provides the system's standard text selection controls
/// (word/range highlighting, draggable grabber handles, and the system edit menu)
/// without scrolling independently or clipping selection handles.
public final class MarkdownSelectableTextView: UITextView {
    public var wrapsText = true
    fileprivate var renderKey: MarkdownText.RenderKey?
    public var preferredMaxLayoutWidth: CGFloat = 0 {
        didSet {
            if abs(oldValue - preferredMaxLayoutWidth) > 0.5 {
                invalidateIntrinsicContentSize()
            }
        }
    }

    fileprivate var minimumTableWidth: CGFloat {
        guard let attributedText, attributedText.length > 0,
              let info = attributedText.attribute(
                  MarkdownText.tableHeaderDividerAttribute,
                  at: 0,
                  effectiveRange: nil
              ) as? MarkdownText.TableHeaderDividerInfo else { return 0 }
        return ceil(info.tableWidth)
    }

    public func selectedCopiedText() -> String {
        guard let attributedText else { return "" }
        return MarkdownText.copiedText(from: attributedText, in: selectedRange)
    }

    public func headerDividerY() -> CGFloat? {
        guard let attributedText, attributedText.length > 0,
              let info = attributedText.attribute(
                  MarkdownText.tableHeaderDividerAttribute,
                  at: 0,
                  effectiveRange: nil
              ) as? MarkdownText.TableHeaderDividerInfo,
              info.firstBodyRowCharacterIndex > 0,
              info.firstBodyRowCharacterIndex < attributedText.length,
              let bodyStart = position(
                  from: beginningOfDocument,
                  offset: info.firstBodyRowCharacterIndex
              ) else { return nil }
        let bodyRect = caretRect(for: bodyStart)
        guard bodyRect.minY.isFinite, bodyRect.minY > 6 else { return nil }
        return bodyRect.minY - 6
    }

    public override func copy(_ sender: Any?) {
        if let attributedText,
           let tableCopied = MarkdownText.tableCopiedText(from: attributedText, in: selectedRange) {
            UIPasteboard.general.string = tableCopied
        } else {
            super.copy(sender)
        }
    }

    public override var intrinsicContentSize: CGSize {
        let targetWidth = wrapsText && preferredMaxLayoutWidth > 0
            ? preferredMaxLayoutWidth
            : CGFloat.greatestFiniteMagnitude
        return measuredSize(forWidth: targetWidth)
    }

    func measuredSize(forWidth width: CGFloat) -> CGSize {
        let finiteWidth = wrapsText && width.isFinite && width > 0
            && width < CGFloat.greatestFiniteMagnitude
        let naturalWidth: CGFloat
        if finiteWidth {
            naturalWidth = width
        } else {
            let bounded = (attributedText ?? NSAttributedString()).boundingRect(
                with: CGSize(
                    width: CGFloat.greatestFiniteMagnitude,
                    height: CGFloat.greatestFiniteMagnitude
                ),
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                context: nil
            ).width
            naturalWidth = max(ceil(bounded), minimumTableWidth)
        }
        let measured = sizeThatFits(
            CGSize(width: max(1, naturalWidth), height: .greatestFiniteMagnitude)
        )
        return CGSize(width: naturalWidth, height: ceil(measured.height))
    }

    public override func draw(_ rect: CGRect) {
        super.draw(rect)
        guard let attributedText, attributedText.length > 0 else { return }
        let fullRange = NSRange(location: 0, length: attributedText.length)
        attributedText.enumerateAttribute(
            MarkdownText.quoteBarAttribute,
            in: fullRange
        ) { value, range, _ in
            guard value != nil,
                  let start = position(from: beginningOfDocument, offset: range.location),
                  let end = position(from: start, offset: range.length),
                  let textRange = textRange(from: start, to: end) else { return }
            let rects = selectionRects(for: textRange)
                .map(\.rect)
                .filter { !$0.height.isZero && !$0.height.isInfinite }
            guard let minY = rects.map(\.minY).min(),
                  let maxY = rects.map(\.maxY).max(),
                  maxY > minY else { return }
            let barX = effectiveUserInterfaceLayoutDirection == .rightToLeft
                ? bounds.maxX - 3
                : 0
            let barRect = CGRect(x: barX, y: minY, width: 3, height: maxY - minY)
            UIColor.secondaryLabel.setFill()
            UIBezierPath(roundedRect: barRect, cornerRadius: 2).fill()
        }
        if let dividerY = headerDividerY() {
            let scale = window?.screen.scale ?? traitCollection.displayScale
            let thickness = 1 / max(scale, 1)
            let lineRect = CGRect(
                x: 0,
                y: dividerY,
                width: max(bounds.width, minimumTableWidth),
                height: thickness
            )
            UIColor.separator.setFill()
            UIRectFill(lineRect)
        }
    }

    public override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned, selectedRange.length > 0 {
            selectedRange = NSRange(location: 0, length: 0)
        }
        return resigned
    }
}

private struct SelectableMarkdownText: UIViewRepresentable {
    let wraps: Bool
    let segment: MarkdownText.RenderSegment

    private func renderKey(context: Context) -> MarkdownText.RenderKey {
        MarkdownText.RenderKey(
            segment: segment,
            styleContext: MarkdownText.StyleContext(
                dynamicTypeSize: context.environment.dynamicTypeSize,
                legibilityWeight: context.environment.legibilityWeight
            ),
            layoutDirection: context.environment.layoutDirection
        )
    }

    func makeUIView(context: Context) -> MarkdownSelectableTextView {
        let key = renderKey(context: context)
        let attributedText = MarkdownText.makeSegmentAttributedText(key)
        let textView = MarkdownSelectableTextView()
        textView.renderKey = key
        textView.wrapsText = wraps
        textView.isEditable = false
        textView.isSelectable = true
        textView.isScrollEnabled = false
        textView.backgroundColor = .clear
        textView.contentMode = .redraw
        textView.textContainerInset = .zero
        textView.textContainer.lineFragmentPadding = 0
        textView.textContainer.lineBreakMode = wraps ? .byWordWrapping : .byClipping
        textView.clipsToBounds = false
        textView.adjustsFontForContentSizeCategory = true
        textView.dataDetectorTypes = []
        textView.textDragInteraction?.isEnabled = false
        textView.setContentCompressionResistancePriority(.required, for: .vertical)
        textView.setContentHuggingPriority(.required, for: .vertical)
        textView.setContentCompressionResistancePriority(
            wraps ? .defaultLow : .required,
            for: .horizontal
        )
        textView.attributedText = attributedText
        textView.accessibilityLabel = MarkdownText.accessibilityText(for: attributedText)
        return textView
    }

    func updateUIView(_ uiView: MarkdownSelectableTextView, context: Context) {
        let key = renderKey(context: context)
        uiView.wrapsText = wraps
        uiView.textContainer.lineBreakMode = wraps ? .byWordWrapping : .byClipping
        guard uiView.renderKey != key else { return }
        uiView.renderKey = key
        let attributedText = MarkdownText.makeSegmentAttributedText(key)
        if uiView.attributedText != attributedText {
            let previousSelection = uiView.selectedRange
            let previousString = uiView.attributedText.string as NSString
            let nextString = attributedText.string as NSString
            uiView.attributedText = attributedText
            uiView.accessibilityLabel = MarkdownText.accessibilityText(for: attributedText)
            if previousSelection.length > 0,
               NSMaxRange(previousSelection) <= nextString.length,
               previousString.substring(with: previousSelection) == nextString.substring(with: previousSelection) {
                uiView.selectedRange = previousSelection
            } else if uiView.selectedRange.location != 0 || uiView.selectedRange.length != 0 {
                uiView.selectedRange = NSRange(location: 0, length: 0)
            }
            uiView.invalidateIntrinsicContentSize()
            uiView.setNeedsDisplay()
        }
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize,
        uiView: MarkdownSelectableTextView,
        context: Context
    ) -> CGSize? {
        if wraps {
            if let proposedWidth = proposal.width, proposedWidth.isFinite, proposedWidth > 0 {
                uiView.preferredMaxLayoutWidth = proposedWidth
                return uiView.measuredSize(forWidth: proposedWidth)
            }
            let fallbackWidth = uiView.preferredMaxLayoutWidth > 0
                ? uiView.preferredMaxLayoutWidth
                : CGFloat.greatestFiniteMagnitude
            let measured = uiView.measuredSize(forWidth: fallbackWidth)
            return CGSize(
                width: uiView.preferredMaxLayoutWidth > 0 ? fallbackWidth : measured.width,
                height: measured.height
            )
        } else {
            return uiView.measuredSize(forWidth: CGFloat.greatestFiniteMagnitude)
        }
    }
}

#elseif canImport(AppKit)

private final class MarkdownLayoutManager: NSLayoutManager {
    override func fillBackgroundRectArray(
        _ rectArray: UnsafePointer<NSRect>,
        count rectCount: Int,
        forCharacterRange charRange: NSRange,
        color: NSColor
    ) {
        let isUnemphasizedSelection = color == .unemphasizedSelectedContentBackgroundColor
            || color == .unemphasizedSelectedTextBackgroundColor
        let windowIsKey = firstTextView?.window?.isKeyWindow ?? true
        if isUnemphasizedSelection, windowIsKey {
            let activeColor = NSColor.selectedTextBackgroundColor
            activeColor.set()
            super.fillBackgroundRectArray(
                rectArray,
                count: rectCount,
                forCharacterRange: charRange,
                color: activeColor
            )
        } else {
            super.fillBackgroundRectArray(
                rectArray,
                count: rectCount,
                forCharacterRange: charRange,
                color: color
            )
        }
    }
}

/// A read-only `NSTextView` that provides standard macOS text selection controls
/// across contiguous Markdown blocks and peer transcript text views without scrolling independently.
public final class MarkdownSelectableTextView: NSTextView {
    private struct SelectionPosition: Comparable {
        let viewIndex: Int
        let charIndex: Int

        static func < (lhs: Self, rhs: Self) -> Bool {
            if lhs.viewIndex != rhs.viewIndex {
                return lhs.viewIndex < rhs.viewIndex
            }
            return lhs.charIndex < rhs.charIndex
        }
    }

    private struct SelectionAnchor {
        weak var scopeRoot: NSView?
        weak var view: MarkdownSelectableTextView?
        let range: NSRange
    }

    @MainActor private static var isPreservingCrossViewSelection = false
    @MainActor private static var lastSelectionAnchor: SelectionAnchor?
    @MainActor public static var defaultDeepLinkHandler: ((AppDeepLink) -> Bool)?

    public var wrapsText = true
    fileprivate var renderKey: MarkdownText.RenderKey?
    public var preferredMaxLayoutWidth: CGFloat = 0 {
        didSet {
            if abs(oldValue - preferredMaxLayoutWidth) > 0.5 {
                invalidateIntrinsicContentSize()
            }
        }
    }

    public override init(frame frameRect: NSRect, textContainer container: NSTextContainer?) {
        super.init(frame: frameRect, textContainer: container)
        installMarkdownLayoutManagerIfNeeded()
    }

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        installMarkdownLayoutManagerIfNeeded()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private func installMarkdownLayoutManagerIfNeeded() {
        if !(layoutManager is MarkdownLayoutManager) {
            textContainer?.replaceLayoutManager(MarkdownLayoutManager())
        }
    }

    public var attributedText: NSAttributedString {
        get { textStorage ?? NSAttributedString() }
        set {
            textStorage?.setAttributedString(newValue)
            needsDisplay = true
            invalidateIntrinsicContentSize()
        }
    }

    fileprivate var hasActiveSelection: Bool {
        selectedRanges.contains(where: { $0.rangeValue.length > 0 })
    }

    fileprivate var selectionScopeRoot: NSView {
        let skippedHorizontalScrollView = wrapsText ? nil : enclosingScrollView
        var current: NSView? = self
        var outermostScrollView: NSScrollView?
        var topView: NSView = self
        while let view = current {
            if let scrollView = view as? NSScrollView, scrollView !== skippedHorizontalScrollView {
                outermostScrollView = scrollView
            }
            topView = view
            current = view.superview
        }
        return outermostScrollView?.documentView ?? outermostScrollView ?? window?.contentView ?? topView
    }

    public static func peerSelectableTextViews(in root: NSView) -> [MarkdownSelectableTextView] {
        var collected: [MarkdownSelectableTextView] = []
        func walk(_ view: NSView) {
            guard !view.isHidden else { return }
            if let selectable = view as? MarkdownSelectableTextView {
                if selectable.attributedText.length > 0 {
                    collected.append(selectable)
                }
                return
            }
            for subview in view.subviews {
                walk(subview)
            }
        }
        walk(root)
        return collected.sorted { lhs, rhs in
            let lhsRect = topDownRect(root.convert(lhs.bounds, from: lhs), in: root)
            let rhsRect = topDownRect(root.convert(rhs.bounds, from: rhs), in: root)
            if abs(lhsRect.minY - rhsRect.minY) > 0.5 {
                return lhsRect.minY < rhsRect.minY
            }
            return lhsRect.minX < rhsRect.minX
        }
    }

    private static func topDownRect(_ rectInRoot: NSRect, in root: NSView) -> NSRect {
        guard !root.isFlipped else { return rectInRoot }
        return NSRect(
            x: rectInRoot.minX,
            y: -rectInRoot.maxY,
            width: rectInRoot.width,
            height: rectInRoot.height
        )
    }

    private static func topDownPoint(_ pointInRoot: NSPoint, in root: NSView) -> NSPoint {
        guard !root.isFlipped else { return pointInRoot }
        return NSPoint(x: pointInRoot.x, y: -pointInRoot.y)
    }

    private static func selectionPosition(
        at pointInRoot: NSPoint,
        in views: [MarkdownSelectableTextView],
        scopeRoot: NSView
    ) -> SelectionPosition {
        guard !views.isEmpty else {
            return SelectionPosition(viewIndex: 0, charIndex: 0)
        }
        let cursorY = topDownPoint(pointInRoot, in: scopeRoot).y
        for (index, view) in views.enumerated() {
            let rect = topDownRect(scopeRoot.convert(view.bounds, from: view), in: scopeRoot)
            if cursorY <= rect.maxY {
                if cursorY < rect.minY {
                    return SelectionPosition(viewIndex: index, charIndex: 0)
                }
                if let textContainer = view.textContainer {
                    view.layoutManager?.ensureLayout(for: textContainer)
                }
                let localPoint = view.convert(pointInRoot, from: scopeRoot)
                let charIndex = min(
                    max(0, view.characterIndexForInsertion(at: localPoint)),
                    view.attributedText.length
                )
                return SelectionPosition(viewIndex: index, charIndex: charIndex)
            }
        }
        let lastIndex = views.count - 1
        return SelectionPosition(
            viewIndex: lastIndex,
            charIndex: views[lastIndex].attributedText.length
        )
    }

    private func resolvedAnchorRange(
        at charIndex: Int,
        granularity: NSSelectionGranularity
    ) -> NSRange {
        let clamped = min(max(0, charIndex), attributedText.length)
        let proposed = NSRange(location: clamped, length: 0)
        guard granularity != .selectByCharacter else { return proposed }
        return selectionRange(forProposedRange: proposed, granularity: granularity)
    }

    private static func updateCrossViewSelection(
        anchor: SelectionAnchor,
        pointInRoot: NSPoint,
        granularity: NSSelectionGranularity,
        in scopeRoot: NSView
    ) {
        let views = peerSelectableTextViews(in: scopeRoot)
        guard let anchorView = anchor.view,
              let anchorViewIndex = views.firstIndex(where: { $0 === anchorView }) else {
            return
        }
        let targetPos = selectionPosition(at: pointInRoot, in: views, scopeRoot: scopeRoot)
        let targetView = views[targetPos.viewIndex]
        let targetRange = targetView.resolvedAnchorRange(
            at: targetPos.charIndex,
            granularity: granularity
        )

        let anchorLength = anchorView.attributedText.length
        let safeAnchorStart = min(max(0, anchor.range.location), anchorLength)
        let safeAnchorEnd = min(max(safeAnchorStart, NSMaxRange(anchor.range)), anchorLength)
        let anchorStart = SelectionPosition(viewIndex: anchorViewIndex, charIndex: safeAnchorStart)
        let anchorEnd = SelectionPosition(viewIndex: anchorViewIndex, charIndex: safeAnchorEnd)
        let targetStart = SelectionPosition(viewIndex: targetPos.viewIndex, charIndex: targetRange.location)
        let targetEnd = SelectionPosition(viewIndex: targetPos.viewIndex, charIndex: NSMaxRange(targetRange))

        let lower: SelectionPosition
        let upper: SelectionPosition
        if targetStart < anchorStart {
            lower = targetStart
            upper = anchorEnd
        } else {
            lower = anchorStart
            upper = targetEnd
        }

        for (index, view) in views.enumerated() {
            let length = view.attributedText.length
            let range: NSRange
            if index < lower.viewIndex || index > upper.viewIndex {
                range = NSRange(location: 0, length: 0)
            } else if lower.viewIndex == upper.viewIndex {
                let start = min(max(0, lower.charIndex), length)
                let end = min(max(start, upper.charIndex), length)
                range = NSRange(location: start, length: end - start)
            } else if index == lower.viewIndex {
                let start = min(max(0, lower.charIndex), length)
                range = NSRange(location: start, length: length - start)
            } else if index == upper.viewIndex {
                let end = min(max(0, upper.charIndex), length)
                range = NSRange(location: 0, length: end)
            } else {
                range = NSRange(location: 0, length: length)
            }
            let targetRanges = [NSValue(range: range)]
            if view.selectedRanges != targetRanges {
                view.setSelectedRange(range)
                view.needsDisplay = true
            }
        }
    }

    fileprivate var minimumTableWidth: CGFloat {
        guard let textStorage, textStorage.length > 0,
              let info = textStorage.attribute(
                  MarkdownText.tableHeaderDividerAttribute,
                  at: 0,
                  effectiveRange: nil
              ) as? MarkdownText.TableHeaderDividerInfo else { return 0 }
        return ceil(info.tableWidth)
    }

    public func selectedCopiedText() -> String {
        let ranges = selectedRanges.map(\.rangeValue).filter { $0.length > 0 }
        guard !ranges.isEmpty else {
            return MarkdownText.copiedText(from: attributedText, in: selectedRange())
        }
        return ranges.map { MarkdownText.copiedText(from: attributedText, in: $0) }.joined(separator: "\n")
    }

    public func selectedTranscriptCopiedText() -> String {
        let peers = Self.peerSelectableTextViews(in: selectionScopeRoot)
        let selectedPeers = peers.filter(\.hasActiveSelection)
        guard !selectedPeers.isEmpty else {
            return selectedCopiedText()
        }
        if selectedPeers.count == 1, let only = selectedPeers.first {
            return only.selectedCopiedText()
        }
        return selectedPeers
            .map { $0.selectedCopiedText() }
            .filter { !$0.isEmpty }
            .joined(separator: "\n\n")
    }

    public func headerDividerY() -> CGFloat? {
        guard let textStorage,
              let layoutManager,
              let textContainer,
              textStorage.length > 0,
              let info = textStorage.attribute(
                  MarkdownText.tableHeaderDividerAttribute,
                  at: 0,
                  effectiveRange: nil
              ) as? MarkdownText.TableHeaderDividerInfo,
              info.firstBodyRowCharacterIndex > 0,
              info.firstBodyRowCharacterIndex < textStorage.length else { return nil }
        let bodyCharRange = NSRange(location: info.firstBodyRowCharacterIndex, length: 1)
        let bodyGlyphRange = layoutManager.glyphRange(
            forCharacterRange: bodyCharRange,
            actualCharacterRange: nil
        )
        let bodyRect = layoutManager.boundingRect(
            forGlyphRange: bodyGlyphRange,
            in: textContainer
        )
        guard bodyRect.minY.isFinite, bodyRect.minY > 6 else { return nil }
        return bodyRect.minY - 6
    }

    public override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(copy(_:)) {
            return Self.peerSelectableTextViews(in: selectionScopeRoot).contains(where: \.hasActiveSelection)
        }
        return super.validateUserInterfaceItem(item)
    }

    public override func copy(_ sender: Any?) {
        let peers = Self.peerSelectableTextViews(in: selectionScopeRoot)
        let selectedPeers = peers.filter(\.hasActiveSelection)
        if selectedPeers.count > 1 || (selectedPeers.count == 1 && selectedPeers.first !== self) {
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.setString(selectedTranscriptCopiedText(), forType: .string)
            return
        }
        let ranges = selectedRanges.map(\.rangeValue).filter { $0.length > 0 }
        if ranges.contains(where: { MarkdownText.tableCopiedText(from: attributedText, in: $0) != nil }) {
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            pasteboard.setString(selectedCopiedText(), forType: .string)
        } else {
            super.copy(sender)
        }
    }

    private func clearPeerSelectionsExcludingSelf() {
        for peer in Self.peerSelectableTextViews(in: selectionScopeRoot) where peer !== self && peer.hasActiveSelection {
            peer.setSelectedRange(NSRange(location: 0, length: 0))
            peer.needsDisplay = true
        }
    }

    private func clearSelectionInScope() {
        let scope = selectionScopeRoot
        clearPeerSelectionsExcludingSelf()
        if hasActiveSelection {
            setSelectedRange(NSRange(location: 0, length: 0))
            needsDisplay = true
        }
        if Self.lastSelectionAnchor?.scopeRoot == nil || Self.lastSelectionAnchor?.scopeRoot === scope {
            Self.lastSelectionAnchor = nil
        }
    }

    public override func selectAll(_ sender: Any?) {
        clearPeerSelectionsExcludingSelf()
        super.selectAll(sender)
        Self.lastSelectionAnchor = SelectionAnchor(
            scopeRoot: selectionScopeRoot,
            view: self,
            range: selectedRange()
        )
    }

    public override func doCommand(by selector: Selector) {
        let beforeRanges = selectedRanges
        let name = NSStringFromSelector(selector)
        let isSelectionCommand = name.hasPrefix("move")
            || name.hasPrefix("select")
            || name.hasPrefix("cancel")
        super.doCommand(by: selector)
        if isSelectionCommand || selectedRanges != beforeRanges {
            clearPeerSelectionsExcludingSelf()
            Self.lastSelectionAnchor = SelectionAnchor(
                scopeRoot: selectionScopeRoot,
                view: self,
                range: selectedRange()
            )
        }
    }

    private func autoscrollEnclosingScrollViews(with event: NSEvent) {
        var current: NSView? = superview
        while let view = current {
            if let clipView = view as? NSClipView {
                clipView.autoscroll(with: event)
            }
            current = view.superview
        }
    }

    private func linkTarget(at localPoint: NSPoint) -> (url: Any, charIndex: Int)? {
        guard let textStorage,
              let layoutManager,
              let textContainer,
              textStorage.length > 0 else {
            return nil
        }
        layoutManager.ensureLayout(for: textContainer)
        let containerPoint = NSPoint(
            x: localPoint.x - textContainerOrigin.x,
            y: localPoint.y - textContainerOrigin.y
        )
        let glyphIndex = layoutManager.glyphIndex(for: containerPoint, in: textContainer)
        guard glyphIndex < layoutManager.numberOfGlyphs else { return nil }
        let glyphRect = layoutManager.boundingRect(
            forGlyphRange: NSRange(location: glyphIndex, length: 1),
            in: textContainer
        )
        guard glyphRect.insetBy(dx: -2, dy: -2).contains(containerPoint) else { return nil }
        let charIndex = layoutManager.characterIndexForGlyph(at: glyphIndex)
        guard charIndex < textStorage.length,
              let linkValue = textStorage.attribute(.link, at: charIndex, effectiveRange: nil) else {
            return nil
        }
        return (linkValue, charIndex)
    }

    public func hasLink(at localPoint: NSPoint) -> Bool {
        linkTarget(at: localPoint) != nil
    }

    private static func resolvedLinkURL(_ link: Any) -> URL? {
        if let url = link as? URL {
            return url
        }
        if let string = link as? String {
            return URL(string: string)
        }
        return nil
    }

    @discardableResult
    public func routeDeepLinkIfPossible(_ link: Any) -> Bool {
        guard let url = Self.resolvedLinkURL(link),
              let deepLink = AppDeepLink(url: url) else {
            return false
        }
        return Self.defaultDeepLinkHandler?(deepLink) == true
    }

    public override func clicked(onLink link: Any, at charIndex: Int) {
        if routeDeepLinkIfPossible(link) {
            return
        }
        super.clicked(onLink: link, at: charIndex)
    }

    public override func mouseDown(with event: NSEvent) {
        guard let window else {
            super.mouseDown(with: event)
            return
        }
        if event.modifierFlags.contains(.control) {
            let previousPreserving = Self.isPreservingCrossViewSelection
            Self.isPreservingCrossViewSelection = true
            defer { Self.isPreservingCrossViewSelection = previousPreserving }
            super.mouseDown(with: event)
            return
        }
        if event.modifierFlags.contains(.command) || event.modifierFlags.contains(.option) {
            clearPeerSelectionsExcludingSelf()
            super.mouseDown(with: event)
            Self.lastSelectionAnchor = SelectionAnchor(
                scopeRoot: selectionScopeRoot,
                view: self,
                range: selectedRange()
            )
            return
        }
        if let textContainer {
            layoutManager?.ensureLayout(for: textContainer)
        }
        let scopeRoot = selectionScopeRoot
        let initialWindowPoint = event.locationInWindow
        let initialLocalPoint = convert(initialWindowPoint, from: nil)
        let clickedCharIndex = min(
            max(0, characterIndexForInsertion(at: initialLocalPoint)),
            attributedText.length
        )
        let granularity: NSSelectionGranularity = switch event.clickCount {
        case 2: .selectByWord
        case let count where count >= 3: .selectByParagraph
        default: .selectByCharacter
        }

        if granularity == .selectByCharacter,
           !event.modifierFlags.contains(.shift),
           Self.peerSelectableTextViews(in: scopeRoot).filter(\.hasActiveSelection) == [self],
           selectedRanges.map(\.rangeValue).contains(where: { $0.length > 0 && NSLocationInRange(clickedCharIndex, $0) }) {
            super.mouseDown(with: event)
            if !hasActiveSelection {
                Self.lastSelectionAnchor = SelectionAnchor(
                    scopeRoot: selectionScopeRoot,
                    view: self,
                    range: selectedRange()
                )
            }
            return
        }

        let anchor: SelectionAnchor
        if event.modifierFlags.contains(.shift),
           let existing = Self.lastSelectionAnchor,
           existing.scopeRoot === scopeRoot,
           let existingView = existing.view,
           Self.peerSelectableTextViews(in: scopeRoot).contains(where: { $0 === existingView }) {
            anchor = existing
        } else {
            let resolvedRange = resolvedAnchorRange(at: clickedCharIndex, granularity: granularity)
            anchor = SelectionAnchor(
                scopeRoot: scopeRoot,
                view: self,
                range: resolvedRange
            )
            Self.lastSelectionAnchor = anchor
        }

        if window.firstResponder !== self {
            Self.isPreservingCrossViewSelection = true
            window.makeFirstResponder(self)
            Self.isPreservingCrossViewSelection = false
        }

        if event.modifierFlags.contains(.shift) || granularity != .selectByCharacter {
            let pointInRoot = scopeRoot.convert(initialWindowPoint, from: nil)
            Self.updateCrossViewSelection(
                anchor: anchor,
                pointInRoot: pointInRoot,
                granularity: granularity,
                in: scopeRoot
            )
        } else {
            clearSelectionInScope()
            Self.lastSelectionAnchor = anchor
            setSelectedRange(NSRange(location: clickedCharIndex, length: 0))
        }

        var lastDragEvent = event
        var didDrag = false
        let dragThreshold: CGFloat = 2
        NSEvent.startPeriodicEvents(afterDelay: 0.1, withPeriod: 0.05)
        defer { NSEvent.stopPeriodicEvents() }

        while let nextEvent = window.nextEvent(
            matching: [.leftMouseDragged, .leftMouseUp, .periodic],
            until: .distantFuture,
            inMode: .eventTracking,
            dequeue: true
        ) {
            switch nextEvent.type {
            case .leftMouseDragged:
                lastDragEvent = nextEvent
                let windowPoint = nextEvent.locationInWindow
                if !didDrag,
                   hypot(windowPoint.x - initialWindowPoint.x, windowPoint.y - initialWindowPoint.y) >= dragThreshold {
                    didDrag = true
                }
                if didDrag || granularity != .selectByCharacter {
                    autoscrollEnclosingScrollViews(with: nextEvent)
                    let currentScopeRoot = selectionScopeRoot
                    let pointInRoot = currentScopeRoot.convert(windowPoint, from: nil)
                    Self.updateCrossViewSelection(
                        anchor: anchor,
                        pointInRoot: pointInRoot,
                        granularity: granularity,
                        in: currentScopeRoot
                    )
                }
            case .periodic:
                if didDrag {
                    autoscrollEnclosingScrollViews(with: lastDragEvent)
                    let windowPoint = window.mouseLocationOutsideOfEventStream
                    let currentScopeRoot = selectionScopeRoot
                    let pointInRoot = currentScopeRoot.convert(windowPoint, from: nil)
                    Self.updateCrossViewSelection(
                        anchor: anchor,
                        pointInRoot: pointInRoot,
                        granularity: granularity,
                        in: currentScopeRoot
                    )
                }
            case .leftMouseUp:
                let windowPoint = nextEvent.locationInWindow
                if !didDrag,
                   hypot(windowPoint.x - initialWindowPoint.x, windowPoint.y - initialWindowPoint.y) >= dragThreshold {
                    didDrag = true
                }
                if didDrag {
                    autoscrollEnclosingScrollViews(with: nextEvent)
                    let currentScopeRoot = selectionScopeRoot
                    let pointInRoot = currentScopeRoot.convert(windowPoint, from: nil)
                    Self.updateCrossViewSelection(
                        anchor: anchor,
                        pointInRoot: pointInRoot,
                        granularity: granularity,
                        in: currentScopeRoot
                    )
                } else if granularity == .selectByCharacter, !event.modifierFlags.contains(.shift) {
                    if let (link, charIndex) = linkTarget(at: initialLocalPoint) {
                        clicked(onLink: link, at: charIndex)
                    }
                }
                return
            default:
                break
            }
        }
    }

    public override func menu(for event: NSEvent) -> NSMenu? {
        let scope = selectionScopeRoot
        let peers = Self.peerSelectableTextViews(in: scope)
        let savedSelections = peers.map { ($0, $0.selectedRanges) }
        let hadSelectionOnSelf = hasActiveSelection
        let previousPreserving = Self.isPreservingCrossViewSelection
        Self.isPreservingCrossViewSelection = true
        defer { Self.isPreservingCrossViewSelection = previousPreserving }
        if !hadSelectionOnSelf {
            clearPeerSelectionsExcludingSelf()
        }
        let result = super.menu(for: event)
        if hadSelectionOnSelf {
            for (peer, ranges) in savedSelections where peer.selectedRanges != ranges {
                peer.selectedRanges = ranges
                peer.needsDisplay = true
            }
        }
        return result
    }

    /// AppKit sizes the view from this whenever it lays the view out itself, as it does to build the
    /// context menu, so wrapping text reports its size at the width it is placed at. Reported at the
    /// last width SwiftUI proposed, the full-width transcript's minimum, a right click on a link made
    /// the message as tall as it is in the side drawer, and it lay over the turns above it.
    public override var intrinsicContentSize: NSSize {
        let width = frame.width > 0 ? frame.width : preferredMaxLayoutWidth
        let targetWidth = wrapsText && width > 0 ? width : CGFloat.greatestFiniteMagnitude
        return measuredSize(forWidth: targetWidth)
    }

    func measuredSize(forWidth width: CGFloat) -> CGSize {
        guard let textContainer, let layoutManager else { return .zero }
        textContainer.lineFragmentPadding = 0
        let finiteWidth = wrapsText && width.isFinite && width > 0
            && width < CGFloat.greatestFiniteMagnitude
        let naturalWidth: CGFloat
        if finiteWidth {
            naturalWidth = width
        } else {
            let bounded = attributedText.boundingRect(
                with: CGSize(
                    width: CGFloat.greatestFiniteMagnitude,
                    height: CGFloat.greatestFiniteMagnitude
                ),
                options: [.usesLineFragmentOrigin, .usesFontLeading],
                context: nil
            ).width
            naturalWidth = max(ceil(bounded), minimumTableWidth)
        }
        textContainer.widthTracksTextView = false
        let placedSize = frame.size
        isMeasuring = true
        textContainer.size = CGSize(
            width: max(1, naturalWidth),
            height: CGFloat.greatestFiniteMagnitude
        )
        layoutManager.ensureLayout(for: textContainer)
        let used = layoutManager.usedRect(for: textContainer)
        isMeasuring = false
        // SwiftUI measures at widths it then doesn't place the view at. Left laid out at one, a
        // question in the full-width transcript wrapped at 850 pt in a 935 pt card and its last
        // lines were cut off.
        setFrameSize(placedSize)
        return CGSize(
            width: naturalWidth,
            height: ceil(used.height)
        )
    }

    /// Laying out for a measurement resizes the view to fit, at its current width. Putting the
    /// container back to that width then made the measurement return the height for the old width:
    /// narrowing the transcript drawer left every message its full-width height, so text overlapped.
    private var isMeasuring = false

    public override func setFrameSize(_ newSize: NSSize) {
        // Wrapping text keeps its width through a measurement, so only a placement changes it.
        let placedAtAnotherWidth = wrapsText && newSize.width != frame.width
        super.setFrameSize(newSize)
        if !isMeasuring, newSize.width > 0, let textContainer {
            let containerWidth = wrapsText
                ? newSize.width
                : max(newSize.width, minimumTableWidth)
            textContainer.size = CGSize(
                width: containerWidth,
                height: CGFloat.greatestFiniteMagnitude
            )
        }
        if placedAtAnotherWidth { invalidateIntrinsicContentSize() }
    }

    public override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard let textStorage,
              let layoutManager,
              let textContainer,
              textStorage.length > 0 else { return }
        let fullRange = NSRange(location: 0, length: textStorage.length)
        textStorage.enumerateAttribute(
            MarkdownText.quoteBarAttribute,
            in: fullRange
        ) { value, range, _ in
            guard value != nil else { return }
            let glyphRange = layoutManager.glyphRange(
                forCharacterRange: range,
                actualCharacterRange: nil
            )
            let rect = layoutManager.boundingRect(
                forGlyphRange: glyphRange,
                in: textContainer
            )
            guard rect.height > 0 else { return }
            let barX = userInterfaceLayoutDirection == .rightToLeft
                ? bounds.maxX - 3
                : 0
            let barRect = NSRect(
                x: barX,
                y: rect.minY,
                width: 3,
                height: rect.height
            )
            NSColor.secondaryLabelColor.setFill()
            NSBezierPath(roundedRect: barRect, xRadius: 2, yRadius: 2).fill()
        }
        if let dividerY = headerDividerY() {
            let lineRect = NSRect(
                x: 0,
                y: dividerY,
                width: max(bounds.width, minimumTableWidth),
                height: 1
            )
            NSColor.separatorColor.setFill()
            lineRect.fill()
        }
    }

    public override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        guard resigned, !Self.isPreservingCrossViewSelection else {
            return resigned
        }
        let scope = selectionScopeRoot
        clearSelectionInScope()
        if Self.lastSelectionAnchor?.scopeRoot == nil || Self.lastSelectionAnchor?.scopeRoot === scope {
            Self.lastSelectionAnchor = nil
        }
        return resigned
    }
}

private struct SelectableMarkdownText: NSViewRepresentable {
    let wraps: Bool
    let segment: MarkdownText.RenderSegment

    private func renderKey(context: Context) -> MarkdownText.RenderKey {
        MarkdownText.RenderKey(
            segment: segment,
            styleContext: MarkdownText.StyleContext(
                dynamicTypeSize: context.environment.dynamicTypeSize,
                legibilityWeight: context.environment.legibilityWeight
            ),
            layoutDirection: context.environment.layoutDirection
        )
    }

    func makeNSView(context: Context) -> MarkdownSelectableTextView {
        let key = renderKey(context: context)
        let attributedText = MarkdownText.makeSegmentAttributedText(key)
        let textView = MarkdownSelectableTextView(frame: .zero)
        textView.renderKey = key
        textView.wrapsText = wraps
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = true
        textView.drawsBackground = false
        textView.backgroundColor = .clear
        textView.clipsToBounds = true
        textView.textContainerInset = .zero
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = !wraps
        textView.textContainer?.lineFragmentPadding = 0
        textView.textContainer?.widthTracksTextView = false
        textView.textContainer?.heightTracksTextView = false
        textView.textContainer?.lineBreakMode = wraps ? .byWordWrapping : .byClipping
        textView.setContentCompressionResistancePriority(.required, for: .vertical)
        textView.setContentHuggingPriority(.required, for: .vertical)
        textView.setContentCompressionResistancePriority(
            wraps ? .defaultLow : .required,
            for: .horizontal
        )
        textView.attributedText = attributedText
        textView.setAccessibilityLabel(MarkdownText.accessibilityText(for: attributedText))
        return textView
    }

    func updateNSView(_ nsView: MarkdownSelectableTextView, context: Context) {
        let key = renderKey(context: context)
        nsView.wrapsText = wraps
        nsView.isHorizontallyResizable = !wraps
        nsView.textContainer?.lineBreakMode = wraps ? .byWordWrapping : .byClipping
        guard nsView.renderKey != key else { return }
        nsView.renderKey = key
        let attributedText = MarkdownText.makeSegmentAttributedText(key)
        if nsView.attributedText != attributedText {
            let previousRanges = nsView.selectedRanges.map(\.rangeValue).filter { $0.length > 0 }
            let previousString = nsView.attributedText.string as NSString
            let nextString = attributedText.string as NSString
            nsView.attributedText = attributedText
            nsView.setAccessibilityLabel(MarkdownText.accessibilityText(for: attributedText))
            if !previousRanges.isEmpty,
               previousRanges.allSatisfy({
                   NSMaxRange($0) <= nextString.length
                       && previousString.substring(with: $0) == nextString.substring(with: $0)
               }) {
                nsView.selectedRanges = previousRanges.map(NSValue.init(range:))
            } else if nsView.selectedRanges.contains(where: { $0.rangeValue.location != 0 || $0.rangeValue.length != 0 }) {
                nsView.setSelectedRange(NSRange(location: 0, length: 0))
            }
            nsView.invalidateIntrinsicContentSize()
            nsView.needsDisplay = true
        }
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize,
        nsView: MarkdownSelectableTextView,
        context: Context
    ) -> CGSize? {
        if wraps {
            if let proposedWidth = proposal.width, proposedWidth.isFinite, proposedWidth > 0 {
                nsView.preferredMaxLayoutWidth = proposedWidth
                return nsView.measuredSize(forWidth: proposedWidth)
            }
            let fallbackWidth = nsView.preferredMaxLayoutWidth > 0
                ? nsView.preferredMaxLayoutWidth
                : CGFloat.greatestFiniteMagnitude
            let measured = nsView.measuredSize(forWidth: fallbackWidth)
            return CGSize(
                width: nsView.preferredMaxLayoutWidth > 0 ? fallbackWidth : measured.width,
                height: measured.height
            )
        } else {
            return nsView.measuredSize(forWidth: CGFloat.greatestFiniteMagnitude)
        }
    }
}
#endif

#endif
