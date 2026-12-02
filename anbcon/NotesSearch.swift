//
//  NotesSearch.swift
//  anbcon
//
//  Created by SITIS on 11/25/26.
//

import CryptoKit
import Foundation

enum NotesSearch {
    enum Field {
        case title
        case body
    }

    struct Request {
        let groups: [[String]]
        let field: Field
        let exact: Bool
        let window: Int
        let hitOffset: Int
    }

    struct Hit {
        let reference: String
        let chapter: String?
        let blockNumber: Int?
        let excerpt: String
        let terms: [String]
    }

    struct ChapterMatches {
        let title: String
        let count: Int
    }

    struct Match {
        let note: NotesClient.Note
        let count: Int
        let chapters: [ChapterMatches]
        let hit: Hit?
        fileprivate let score: Int
    }

    struct Failure {
        let note: NotesClient.Note
        let reason: String
    }

    struct Report {
        let checked: Int
        let total: Int
        let failures: [Failure]
        let matches: [Match]
    }

    struct Context {
        let title: String
        let chapter: String?
        let firstBlockNumber: Int?
        let lines: [String]
    }

    enum SearchError: LocalizedError {
        case invalidWindow
        case invalidReference
        case noteChanged
        case invalidRadius
        case invalidHitOffset

        var errorDescription: String? {
            switch self {
            case .invalidWindow: "Use --near with 1–8 text blocks, and only for body search."
            case .invalidReference: "Invalid context reference. Copy the full reference from search output."
            case .noteChanged: "The note changed since the search. Search again for a new reference."
            case .invalidRadius: "--radius requires a number from 0 to 8."
            case .invalidHitOffset: "--hit-offset requires zero or a positive number."
            }
        }
    }

    private struct Anchor: Codable {
        let noteID: String
        let accountID: String?
        let revision: String
        let section: Int?
        let firstBlock: Int?
        let lastBlock: Int?

        func reference() throws -> String {
            try JSONEncoder().encode(self).base64EncodedString()
                .replacingOccurrences(of: "+", with: "-")
                .replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "=", with: "")
        }

        static func decode(_ reference: String) throws -> Anchor {
            guard (1...2048).contains(reference.utf8.count) else { throw SearchError.invalidReference }
            var encoded = reference.replacingOccurrences(of: "-", with: "+")
                .replacingOccurrences(of: "_", with: "/")
            encoded += String(repeating: "=", count: (4 - encoded.utf8.count % 4) % 4)
            guard let data = Data(base64Encoded: encoded),
                  let anchor = try? JSONDecoder().decode(Self.self, from: data),
                   !anchor.noteID.isEmpty, anchor.accountID != "",
                  Data(base64Encoded: anchor.revision)?.count == 32 else { throw SearchError.invalidReference }
            switch (anchor.section, anchor.firstBlock, anchor.lastBlock) {
            case (nil, nil, nil): break
            case let (section?, first?, last?) where section >= 0 && first >= 0 && last >= first: break
            default: throw SearchError.invalidReference
            }
            return anchor
        }
    }

    private struct TextBlock {
        let index: Int
        let evidence: [BookSearch.LiteralGroups.Evidence]
    }

    private struct Passage {
        let section: Int
        let firstBlock: Int
        let lastBlock: Int
        let ordinal: Int
        let score: Int

        func outranks(_ other: Passage) -> Bool {
            score == other.score ? ordinal < other.ordinal : score > other.score
        }
    }

    private struct Proof {
        let block: Int
        let evidence: BookSearch.LiteralGroups.Evidence
    }

    static func search(
        _ notes: [NotesClient.Note], request: Request, readBody: (NotesClient.Address) throws -> String
    ) throws -> Report {
        guard (1...8).contains(request.window), request.field == .body || request.window == 1 else {
            throw SearchError.invalidWindow
        }
        guard request.hitOffset >= 0 else { throw SearchError.invalidHitOffset }
        let query = try BookSearch.LiteralGroups(request.groups, exact: request.exact)
        let notes = NotesClient.uniqueNotes(notes)
        var matches: [Match] = []
        var failures: [Failure] = []
        for note in notes {
            do {
                switch request.field {
                case .title:
                    let evidence = query.evidence(in: note.title)
                    guard evidence.count == query.count else { continue }
                    let anchor = Anchor(
                        noteID: note.id, accountID: note.accountID, revision: digest(Data(note.title.utf8)),
                        section: nil, firstBlock: nil, lastBlock: nil
                    )
                    let hit = request.hitOffset == 0 ? Hit(
                        reference: try anchor.reference(), chapter: nil, blockNumber: nil,
                        excerpt: snippet(note.title, at: focus(evidence), width: 220),
                        terms: evidence.map(\.text)
                    ) : nil
                    matches.append(Match(note: note, count: 1, chapters: [], hit: hit, score: relevance(evidence)))
                case .body:
                    let document = NotesHTMLParser().parse(try readBody(note.address))
                    if let match = try bodyMatch(note, document: document, query: query, request: request) {
                        matches.append(match)
                    }
                }
            } catch let error as NotesAutomation.AccessError {
                throw error
            } catch {
                failures.append(Failure(note: note, reason: error.localizedDescription))
            }
        }
        matches.sort { first, second in
            if first.score != second.score { return first.score > second.score }
            if first.count != second.count { return first.count > second.count }
            let order = first.note.title.localizedStandardCompare(second.note.title)
            if order != .orderedSame { return order == .orderedAscending }
            if first.note.id != second.note.id { return first.note.id < second.note.id }
            return (first.note.accountID ?? "") < (second.note.accountID ?? "")
        }
        return Report(checked: notes.count - failures.count, total: notes.count, failures: failures, matches: matches)
    }

    static func readContext(
        _ reference: String, radius: Int, readNote: (NotesClient.Address) throws -> (title: String, body: String)
    ) throws -> Context {
        guard (0...8).contains(radius) else { throw SearchError.invalidRadius }
        let anchor = try Anchor.decode(reference)
        let note = try readNote(.init(noteID: anchor.noteID, accountID: anchor.accountID))
        let document = NotesHTMLParser().parse(note.body)
        guard let sectionIndex = anchor.section, let firstBlock = anchor.firstBlock, let lastBlock = anchor.lastBlock else {
            guard digest(Data(note.title.utf8)) == anchor.revision else { throw SearchError.noteChanged }
            let lines = document.sections.lazy.flatMap(\.blocks).filter { $0 != .blank }
            return Context(title: note.title, chapter: nil, firstBlockNumber: nil,
                           lines: Array(lines.prefix(radius).map(\.plainText)))
        }
        guard try revision(of: document) == anchor.revision else { throw SearchError.noteChanged }
        guard document.sections.indices.contains(sectionIndex) else { throw SearchError.invalidReference }
        let section = document.sections[sectionIndex]
        guard section.blocks.indices.contains(firstBlock), section.blocks.indices.contains(lastBlock) else {
            throw SearchError.invalidReference
        }
        var start = firstBlock
        var end = lastBlock
        var before = radius
        var after = radius
        while start > 0 && before > 0 {
            start -= 1
            if section.blocks[start] != .blank { before -= 1 }
        }
        while end < section.blocks.count - 1 && after > 0 {
            end += 1
            if section.blocks[end] != .blank { after -= 1 }
        }
        return Context(
            title: note.title, chapter: section.chapterHeading, firstBlockNumber: start + 1,
            lines: section.blocks[start...end].map(\.plainText)
        )
    }

    private static func bodyMatch(
        _ note: NotesClient.Note, document: BookDocument, query: BookSearch.LiteralGroups, request: Request
    ) throws -> Match? {
        var count = 0
        var chapters: [ChapterMatches] = []
        var best: Passage?
        var passages: [Passage] = []
        for (sectionIndex, section) in document.sections.enumerated() {
            var window: [TextBlock] = []
            let before = count
            for (index, block) in section.blocks.enumerated() {
                let text: String
                switch block {
                case .text(let value), .heading(let value): text = value
                case .blank, .figure: continue
                }
                let evidence = query.evidence(in: text)
                window.append(TextBlock(index: index, evidence: evidence))
                if window.count > request.window { window.removeFirst() }
                guard !evidence.isEmpty else { continue }

                var covered = Set<Int>()
                var first: Int?
                for position in window.indices.reversed() {
                    covered.formUnion(window[position].evidence.map(\.group))
                    if covered.count == query.count {
                        first = position
                        break
                    }
                }
                guard let first else { continue }
                let proof = strongestEvidence(window[first...])
                let score = relevance(proof.map(\.evidence), span: window.count - 1 - first)
                let passage = Passage(section: sectionIndex, firstBlock: window[first].index, lastBlock: index,
                                      ordinal: count, score: score)
                if best.map({ passage.outranks($0) }) ?? true { best = passage }
                if request.hitOffset > 0 {
                    passages.append(passage)
                }
                count += 1
            }
            if let chapter = section.chapterHeading, count > before {
                chapters.append(ChapterMatches(title: chapter, count: count - before))
            }
        }
        guard let best else { return nil }
        let selected: Passage?
        if request.hitOffset == 0 {
            selected = best
        } else if request.hitOffset < passages.count {
            passages.sort { $0.outranks($1) }
            selected = passages[request.hitOffset]
        } else {
            selected = nil
        }
        let hit = try selected.map { try makeHit(for: $0, note: note, document: document, query: query) }
        let titleEvidence = query.evidence(in: note.title)
        let titleBonus = relevance(titleEvidence) / 2
        return Match(note: note, count: count, chapters: chapters, hit: hit, score: best.score + titleBonus)
    }

    private static func strongestEvidence(_ blocks: ArraySlice<TextBlock>) -> [Proof] {
        var best: [Int: Proof] = [:]
        for block in blocks {
            for item in block.evidence where item.quality > (best[item.group]?.evidence.quality ?? 0) {
                best[item.group] = Proof(block: block.index, evidence: item)
            }
        }
        return best.keys.sorted().compactMap { best[$0] }
    }

    private static func relevance(_ evidence: [BookSearch.LiteralGroups.Evidence], span: Int = 0) -> Int {
        var score = evidence.reduce(0) { $0 + $1.quality }
        if span == 0, evidence.count > 1 {
            let starts = evidence.map(\.range.location)
            if let first = starts.min(), let last = starts.max() {
                score += max(0, 100 - (last - first))
            }
        }
        return score - span * 10
    }

    private static func focus(_ evidence: [BookSearch.LiteralGroups.Evidence]) -> Int {
        evidence.map(\.range.location).min() ?? 0
    }

    private static func makeHit(
        for passage: Passage, note: NotesClient.Note, document: BookDocument, query: BookSearch.LiteralGroups
    ) throws -> Hit {
        let section = document.sections[passage.section]
        let blocks = (passage.firstBlock...passage.lastBlock).compactMap { index -> TextBlock? in
            switch section.blocks[index] {
            case .text(let text), .heading(let text):
                return TextBlock(index: index, evidence: query.evidence(in: text))
            case .blank, .figure:
                return nil
            }
        }
        let proof = strongestEvidence(blocks[...])
        let byBlock = Dictionary(grouping: proof, by: \.block)
        let excerptBlocks = byBlock.keys.sorted { first, second in
            let a = byBlock[first]?.count ?? 0
            let b = byBlock[second]?.count ?? 0
            return a == b ? first < second : a > b
        }.prefix(3).sorted()
        let excerpt = excerptBlocks.map { index in
            let evidence = byBlock[index]?.map(\.evidence) ?? []
            return snippet(section.blocks[index].plainText, at: focus(evidence), width: excerptBlocks.count == 1 ? 220 : 90)
        }.joined(separator: " / ")
        let anchor = Anchor(
            noteID: note.id, accountID: note.accountID, revision: try revision(of: document),
            section: passage.section, firstBlock: passage.firstBlock, lastBlock: passage.lastBlock
        )
        return Hit(
            reference: try anchor.reference(), chapter: section.chapterHeading, blockNumber: passage.firstBlock + 1,
            excerpt: excerpt, terms: proof.map(\.evidence.text)
        )
    }

    static func revision(of document: BookDocument) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return digest(try encoder.encode(document.sections))
    }

    private static func digest(_ data: Data) -> String {
        Data(SHA256.hash(data: data)).base64EncodedString()
    }

    private static func snippet(_ text: String, at location: Int, width: Int) -> String {
        let length = text.count
        guard length > width else { return text }
        let anchor = String.Index(utf16Offset: location, in: text)
        let offset = min(max(0, text.distance(from: text.startIndex, to: anchor) - width / 3), length - width)
        let start = text.index(text.startIndex, offsetBy: offset)
        let end = text.index(start, offsetBy: width)
        return (offset == 0 ? "" : "…") + String(text[start..<end]) + (end == text.endIndex ? "" : "…")
    }
}
