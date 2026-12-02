//
//  MCPTools.swift
//  anbcon
//
//  Created by SITIS on 11/24/26.
//

import CoreFoundation
import CryptoKit
import Foundation

final class MCPTools {
    private typealias Object = [String: Any]

    private enum ToolError: LocalizedError {
        case argument(String)
        case conflict(String)
        case changed
        case oversizedImage

        var errorDescription: String? {
            switch self {
            case .argument(let field): "Missing or invalid argument: \(field)."
            case .conflict(let message): message
            case .changed: "The source changed. Start again at offset 0."
            case .oversizedImage: "The PNG exceeds the inline size limit. For a project, retry with save=true and inline=false."
            }
        }
    }

    static var catalog: [[String: Any]] { MCPToolCatalog.definitions.map(\.payload) }
    static var names: Set<String> { Set(MCPToolCatalog.definitions.map(\.name)) }

    private let registry: ProjectRegistry
    private let notes = NotesClient()

    init(registry: ProjectRegistry = ProjectRegistry()) { self.registry = registry }

    func call(_ name: String, _ values: [String: Any], session: String?) throws -> [String: Any] {
        let a = try Arguments(name, values)
        switch name {
        case "authorize_notes":
            try NotesAutomation.requestAccess()
            return try reply(["authorized": true, "message": NotesAutomation.successMessage])
        case "projects": return try reply(projects(a, session))
        case "bind_project":
            let note = try notes.metadata(.init(noteID: a.text("note_id")!, accountID: a.text("account_id")))
            let kind = ProjectRegistry.Kind(rawValue: a.text("kind")!)!
            let project = try registry.bind(
                note: note, kind: kind, folder: a.text("folder")!, resolveLegacy: notes.metadata
            )
            registry.select(project, for: session)
            return try reply(["binding": project.payload, "selected_for_chat": session != nil])
        case "list_notes": return try reply(listNotes(a, session))
        case "search_notes": return try reply(search(a, session))
        case "read_context":
            let context = try NotesSearch.readContext(a.text("reference")!, radius: a.int("radius", 2), readNote: notes.readForExport)
            var metadata: Object = ["title": clip(context.title)]
            if let chapter = context.chapter { metadata["chapter"] = clip(chapter) }
            if let first = context.firstBlockNumber { metadata["first_block"] = first }
            return try reply(textPage(context.lines.joined(separator: "\n"), arguments: a, metadata: metadata))
        case "read_note":
            let source = try target(a, session)
            let note = try notes.readForExport(source.address)
            let book = NotesHTMLParser().parse(note.body)
            let sections = try BookSearch.selectSections(from: book, chapter: a.text("chapter"))
            let text = sections.flatMap(\.blocks).map(\.plainText).joined(separator: "\n")
            var metadata: Object = ["title": clip(note.title), "note_id": source.address.noteID]
            if let accountID = source.address.accountID { metadata["account_id"] = accountID }
            return try reply(textPage(text, arguments: a, metadata: metadata))
        case "stats":
            let source = try target(a, session)
            let book = NotesHTMLParser().parse(try notes.readBody(source.address))
            let chapter = a.text("chapter")
            let words = try BookSearch.countWords(in: book, chapter: chapter)
            if let chapter {
                let sections = try BookSearch.selectSections(from: book, chapter: chapter)
                let figures = sections.flatMap(\.blocks).reduce(0) { count, block in
                    if case .figure = block { return count + 1 }
                    return count
                }
                return try reply(["words": words, "figures": figures, "chapter": chapter])
            }
            let stats = book.statistics(wordCount: words)
            return try reply([
                "words": stats.words, "chapters": stats.chaptersWithText + stats.chaptersWithoutText,
                "chapters_with_text": stats.chaptersWithText, "chapters_without_text": stats.chaptersWithoutText,
                "figures": stats.figures
            ])
        case "count_matches":
            let source = try target(a, session)
            let book = NotesHTMLParser().parse(try notes.readBody(source.address))
            let result = try BookSearch.search(book, request: .init(
                query: a.text("query")!, chapter: a.text("chapter"), exact: a.flag("exact"),
                countOnly: true, limit: nil, offset: 0
            ))
            return try reply(["occurrences": result.occurrences])
        case "figure": return try image(a, session)
        case "review": return try reply(review(a, session))
        case "export_html": return try reply(export(a, session))
        default: throw ToolError.argument("tool")
        }
    }

    private func project(_ a: Arguments, _ session: String?) throws -> ProjectRegistry.Project {
        try registry.resolve(a.text("project"), session: session, notes: projectCandidates)
    }

    private func projectCandidates() throws -> [NotesClient.Note] {
        let addresses = Set(try registry.list(notes: []).map(\.address))
        return try addresses.compactMap { address in
            do {
                return try notes.candidate(address)
            } catch NotesClient.NotesError.accountUnavailable {
                return nil
            } catch NotesClient.NotesError.sourceUnavailable {
                return nil
            } catch NotesClient.NotesError.noteNotFound(_) {
                return nil
            } catch NotesClient.NotesError.ambiguousID {
                return nil
            }
        }
    }

    private func target(_ a: Arguments, _ session: String?) throws -> (address: NotesClient.Address, workspace: URL?) {
        if let id = a.text("note_id") {
            guard a.text("project") == nil else { throw ToolError.conflict("Use note_id or project, not both.") }
            return (.init(noteID: id, accountID: a.text("account_id")), nil)
        }
        guard !a.has("account_id") else { throw ToolError.conflict("Use account_id with note_id.") }
        let selected = try project(a, session)
        return (selected.address, selected.workspace)
    }

    private func projects(_ a: Arguments, _ session: String?) throws -> Object {
        let found: [ProjectRegistry.Project]
        var status: Object = [:]
        do {
            found = try registry.list(notes: projectCandidates())
        } catch {
            found = try registry.list(notes: [])
            status["notes_metadata_error"] = clip(error.localizedDescription)
        }
        let matches = a.text("query").map { registry.matches($0, in: found) } ?? found
        if a.flag("select"), a.text("query") == nil { throw ToolError.argument("query") }
        if a.flag("select") {
            status["selected_for_chat"] = false
            if matches.count == 1, let match = matches.first {
                registry.select(match, for: session)
                status["selected_for_chat"] = session != nil
            }
        }
        if let active = registry.active(for: session) { status["active"] = active.payload }
        status["matched"] = matches.count
        status["projects"] = page(matches, a, count: 8, result: &status).map(\.payload)
        return status
    }

    private func listNotes(_ a: Arguments, _ session: String?) throws -> Object {
        let defaultScope = a.has("project") || registry.active(for: session) != nil ? "project" : "notes"
        let scope = a.text("scope") ?? defaultScope
        let items: [NotesClient.Note]
        if scope == "project" {
            guard !a.has("account_id") else { throw ToolError.conflict("Use account_id only with notes scope.") }
            items = [try notes.metadata(project(a, session).address)]
        } else {
            guard !a.has("project") else { throw ToolError.conflict("Use project only with project scope.") }
            items = try notes.listNotes(accountID: a.text("account_id"))
        }
        var result: Object = ["scope": scope, "total": items.count, "offset": a.int("offset", 0)]
        result["notes"] = page(items, a, count: 10, result: &result).map { note -> Object in
            var item: Object = ["note_id": note.id, "title": note.title, "folder": note.folder, "account": note.account]
            if let accountID = note.accountID { item["account_id"] = accountID }
            return item
        }
        return result
    }

    private func search(_ a: Arguments, _ session: String?) throws -> Object {
        let id = a.text("note_id")
        let accountID = a.text("account_id")
        let defaultScope = a.text("project") != nil || registry.active(for: session) != nil ? "project" : "notes"
        let scope = a.text("scope") ?? defaultScope
        let selected = scope == "project" || scope == "other_notes" ? try project(a, session) : nil
        if a.text("project") != nil, scope == "notes" {
            throw ToolError.conflict("Use project scope with a project argument, or omit that argument for Notes-wide search.")
        }
        let candidates: [NotesClient.Note]
        if scope == "project", let selected {
            if let id, id != selected.address.noteID {
                throw ToolError.conflict("This note is outside the selected project. Expand the scope only when the user asks.")
            }
            let note = accountID != nil && selected.address.accountID == nil
                ? try notes.metadata(selected.address) : try notes.candidate(selected.address)
            if let accountID, accountID != note.accountID {
                throw ToolError.conflict("This account does not match the selected project.")
            }
            candidates = [note]
        } else if let selected, let id, id == selected.address.noteID {
            let note = try notes.metadata(.init(noteID: id, accountID: accountID))
            let projectAddress = selected.address.accountID == nil ? try notes.metadata(selected.address).address : selected.address
            guard note.address != projectAddress else { throw ToolError.conflict("The selected project is excluded from other_notes.") }
            candidates = [note]
        } else if let id {
            candidates = [try notes.candidate(.init(noteID: id, accountID: accountID))]
        } else {
            candidates = try notes.listCandidates(accountID: accountID).filter { note in
                guard let selected, note.id == selected.address.noteID else { return true }
                guard let boundAccount = selected.address.accountID else { return false }
                return note.accountID != boundAccount
            }
        }
        let field: NotesSearch.Field = a.text("field") == "title" ? .title : .body
        let request = NotesSearch.Request(
            groups: a.groups.map { $0.components(separatedBy: "|") }, field: field,
            exact: a.flag("exact"), window: a.int("near", 1), hitOffset: a.int("hit_offset", 0)
        )
        let report = try NotesSearch.search(candidates, request: request, readBody: notes.readBody)
        var result: Object = [
            "scope": scope, "field": field == .title ? "title" : "body",
            "checked": report.checked, "total": report.total, "complete": report.failures.isEmpty,
            "matched_notes": report.matches.count, "unreadable": report.failures.count
        ]
        if !report.failures.isEmpty {
            result["failures"] = report.failures.prefix(3).map {
                var failure: Object = ["id": $0.note.id, "error": clip($0.reason)]
                if let accountID = $0.note.accountID { failure["account_id"] = accountID }
                return failure
            }
        }
        let matches = page(report.matches, a, count: 5, result: &result)
        let labels = NotesClient.titleDisambiguators(report.matches.map(\.note))
        result["matches"] = matches.map { match -> Object in
            let note = match.note
            var item: Object = [
                "note_id": note.id, "title": clip(note.title), "folder": clip(note.folder),
                "matching_passages": match.count
            ]
            if let label = labels[note.address] { item["title_disambiguator"] = label }
            if !note.account.isEmpty { item["account"] = clip(note.account) }
            if let accountID = note.accountID { item["account_id"] = accountID }
            if let hit = match.hit {
                item["reference"] = hit.reference
                item["excerpt"] = hit.excerpt
                item["matched_terms"] = hit.terms.map { clip($0, length: 80) }
                if let chapter = hit.chapter { item["chapter"] = clip(chapter) }
                if let block = hit.blockNumber { item["block"] = block }
                if request.hitOffset < match.count - 1 { item["next_hit_offset"] = request.hitOffset + 1 }
            }
            if candidates.count == 1, !match.chapters.isEmpty {
                item["matched_chapters"] = match.chapters.count
                item["chapters"] = match.chapters.prefix(12).map { ["title": clip($0.title, length: 70), "matches": $0.count] }
            }
            return item
        }
        return result
    }

    private func image(_ a: Arguments, _ session: String?) throws -> Object {
        let number = a.int("number", 1)
        let source = try target(a, session)
        let inline = a.flag("inline", default: true)
        let save = a.flag("save")
        guard inline || save else { throw ToolError.conflict("Set inline=true or save=true.") }
        if save, source.workspace == nil { throw BookDocument.FigureError.workspaceRequired }
        let book = NotesHTMLParser().parse(try notes.readBody(source.address), extractingPNG: number)
        let png = try book.png(for: number)
        if inline, png.count > 8 * 1024 * 1024 { throw ToolError.oversizedImage }
        var info: Object = ["figure": number, "bytes": png.count]
        if save, let workspace = source.workspace {
            info["path"] = try BookDocument.savePNG(png, number: number, in: workspace).path
        }
        return try reply(info, png: inline ? png : nil)
    }

    private func review(_ a: Arguments, _ session: String?) throws -> Object {
        let selected = try project(a, session)
        let store = SnapshotStore(workspace: selected.workspace, address: selected.address)
        let action = a.text("action")!
        if action != "diff", a.has("offset") || a.has("chars") || a.has("revision") {
            throw ToolError.conflict("Paging options only apply to diff.")
        }
        if action == "mark_reviewed" {
            let reviewed = try store.markReviewed()
            return ["reviewed_at": ISO8601DateFormatter().string(from: reviewed.capturedAt)]
        }
        let reviewed = action == "diff" ? try store.load(.reviewed) : nil
        let continuing = a.text("revision") != nil
        if a.int("offset", 0) > 0, !continuing { throw ToolError.argument("revision") }
        let current: BookSnapshot
        if continuing {
            current = try store.load(.current)
        } else {
            let body = try notes.readBody(selected.address)
            current = try store.saveCurrent(NotesHTMLParser().parse(body, fingerprintingPNGs: true))
        }
        guard let reviewed else {
            return ["captured_at": ISO8601DateFormatter().string(from: current.capturedAt)]
        }
        let diff = BookDiff.compare(reviewed: reviewed, current: current)
        return try textPage(BookDiff.render(diff), arguments: a, metadata: [
            "text_hunks": diff.text.count, "figure_changes": diff.figures.count
        ])
    }

    private func export(_ a: Arguments, _ session: String?) throws -> Object {
        let source = try target(a, session)
        let directory: URL
        if a.text("destination") == "desktop" {
            directory = registry.desktop
        } else {
            guard let workspace = source.workspace else { throw ToolError.argument("destination") }
            directory = workspace
        }
        let address = source.workspace == nil && source.address.accountID == nil ? try notes.metadata(source.address).address : source.address
        let note = try notes.readForExport(address)
        let file = try HTMLExporter.destination(for: note.title, in: directory)
        let result = try HTMLExporter.export(note.body, title: note.title, to: file, existing: .replaceOwned, noteID: address.exportIdentity)
        return ["path": result.file.path, "unavailable_figures": result.unavailableFigures]
    }

    private func page<T>(_ items: [T], _ a: Arguments, count: Int, result: inout Object) -> ArraySlice<T> {
        let offset = min(a.int("offset", 0), items.count)
        let end = offset + min(a.int("limit", count), items.count - offset)
        if end < items.count { result["next_offset"] = end }
        return items[offset..<end]
    }

    private func textPage(_ text: String, arguments a: Arguments, metadata: Object) throws -> Object {
        let revision = Data(SHA256.hash(data: Data(text.utf8))).base64EncodedString()
        let count = text.count
        let offset = min(a.int("offset", 0), count)
        if a.int("offset", 0) > 0, a.text("revision") == nil { throw ToolError.argument("revision") }
        if let expected = a.text("revision"), expected != revision { throw ToolError.changed }
        let start = text.index(text.startIndex, offsetBy: offset)
        let part = String(text[start...].prefix(a.int("chars", 2500)))
        var result = metadata
        result["text"] = part
        result["revision"] = revision
        result["total_chars"] = count
        let end = offset + part.count
        if end < count { result["next_offset"] = end }
        return result
    }

    private func clip(_ value: String, length: Int = 160) -> String {
        value.count <= length ? value : String(value.prefix(length)) + "…"
    }

    private func reply(_ payload: Object, png: Data? = nil) throws -> Object {
        let bytes = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys, .withoutEscapingSlashes])
        var content: [Object] = [["type": "text", "text": String(decoding: bytes, as: UTF8.self)]]
        if let png { content.append(["type": "image", "mimeType": "image/png", "data": png.base64EncodedString()]) }
        return ["content": content]
    }

    private struct Arguments {
        let values: Object

        init(_ tool: String, _ values: Object) throws {
            guard let spec = MCPToolCatalog.definitions.first(where: { $0.name == tool }) else { throw ToolError.argument("tool") }
            for field in spec.required where values[field] == nil { throw ToolError.argument(field) }
            for (field, value) in values {
                guard let rule = spec.fields[field] else { throw ToolError.argument(field) }
                switch rule["type"] as? String {
                case "string":
                    guard let text = value as? String, Self.valid(text),
                          (rule["enum"] as? [String])?.contains(text) != false else { throw ToolError.argument(field) }
                case "array":
                    guard let strings = value as? [String], (1...8).contains(strings.count),
                          strings.allSatisfy(Self.valid) else { throw ToolError.argument(field) }
                case "integer":
                    guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                          let integer = Int(number.stringValue),
                          integer >= (rule["minimum"] as? Int ?? 0),
                          integer <= (rule["maximum"] as? Int ?? Int.max) else { throw ToolError.argument(field) }
                case "boolean":
                    guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else {
                        throw ToolError.argument(field)
                    }
                default: throw ToolError.argument(field)
                }
            }
            self.values = values
        }

        func text(_ key: String) -> String? { values[key] as? String }
        func int(_ key: String, _ fallback: Int) -> Int {
            (values[key] as? NSNumber).flatMap { Int($0.stringValue) } ?? fallback
        }
        func flag(_ key: String, default fallback: Bool = false) -> Bool {
            (values[key] as? NSNumber)?.boolValue ?? fallback
        }
        func has(_ key: String) -> Bool { values[key] != nil }
        var groups: [String] { values["groups"] as? [String] ?? [] }

        private static func valid(_ value: String) -> Bool {
            !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && value.count <= 4000 && !value.contains("\0")
        }
    }
}
