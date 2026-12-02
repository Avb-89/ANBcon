//
//  MCPToolCatalog.swift
//  anbcon
//
//  Created by SITIS on 12/2/26.
//

enum MCPToolCatalog {
    typealias Object = [String: Any]
    typealias Fields = [String: [String: Any]]

    struct Tool {
        let name: String
        let description: String
        let fields: Fields
        let required: [String]
        let writes: Bool

        var payload: Object {
            [
                "name": name, "description": description,
                "inputSchema": ["type": "object", "properties": fields, "required": required, "additionalProperties": false],
                "annotations": ["readOnlyHint": !writes, "destructiveHint": false, "openWorldHint": false]
            ]
        }
    }

    private static func string(_ description: String, _ values: [String]? = nil) -> Object {
        var result: Object = ["type": "string", "description": description, "minLength": 1, "maxLength": 4000]
        if let values { result["enum"] = values }
        return result
    }

    private static func number(_ description: String, _ min: Int, _ max: Int) -> Object {
        ["type": "integer", "description": description, "minimum": min, "maximum": max]
    }

    private static func bool(_ description: String) -> Object { ["type": "boolean", "description": description] }

    static let definitions: [Tool] = {
        let project = string("Explicit project ID or unique name. Otherwise use this chat's selected project.")
        let note = string("Exact note_id from search results. For one-off reads, takes the place of project.")
        let account = string("Exact account_id from the same Notes result. Use it with note_id to target that account.")
        let source = ["project": project, "note_id": note, "account_id": account]
        let offset = number("Start at this offset (0-based). Use next_offset from the previous result.", 0, Int.max)
        let limit = number("Maximum items to return.", 1, 20)
        let chars = number("Maximum characters in this page (default 2500).", 1, 8000)
        let revision = string("Revision from the previous page; required when offset is positive.")
        let page = ["offset": offset, "chars": chars, "revision": revision]
        func build(_ name: String, _ description: String, _ fields: Fields, required: [String] = [], writes: Bool = false) -> Tool {
            Tool(name: name, description: description, fields: fields, required: required, writes: writes)
        }
        return [
            build("authorize_notes", "Explicitly request macOS Automation access to Apple Notes and verify the connection without reading notes. Only needed for setup or diagnostics on the user's request. Normal Notes calls request access themselves when needed.", [:], writes: true),
            build("projects", "Find configured workspaces in ~/.Book and ~/.WorkProject. Select only for an explicit work-on request; selection is per chat and does not load the note.", [
                "query": string("A distinctive part of a note title, workspace folder name, or exact project ID."),
                "select": bool("Select a unique match for this chat."),
                "offset": offset, "limit": limit
            ], writes: true),
            build("bind_project", "Explicitly link a Notes result to a new or empty project folder and select it for this chat. Never use for one-off lookup; never rebind a different note.", [
                "note_id": note, "account_id": account, "kind": string("Project root.", ["book", "work"]),
                "folder": string("One ASCII folder name (letters, digits, underscores or hyphens), no path.")
            ], required: ["note_id", "kind", "folder"], writes: true),
            build("list_notes", "List Notes titles, folders, accounts and IDs without reading note bodies or changing the selected project. Use notes scope in a project chat only when the user explicitly requests a list outside the project.", [
                "scope": string("Default: project if selected, otherwise notes.", ["project", "notes"]),
                "project": project,
                "account_id": string("Filter notes scope to this exact account ID."),
                "offset": offset, "limit": limit
            ]),
            build("search_notes", "Find literal matches without dumping notes. Scans the full chosen scope regardless of paging. Return summaries with counts, evidence, context references and coverage. No project is created or switched.", source.merging([
                "scope": string("Default: project if selected, otherwise notes. Use notes or other_notes in a project chat only when explicitly requested.", ["project", "notes", "other_notes"]),
                "account_id": string("Limit Notes-wide search to this exact account_id, or pass it with note_id from a hit. Do not use it to change project scope."),
                "field": string("Search titles without accessing bodies, or search parsed body text (default).", ["title", "body"]),
                "groups": ["type": "array", "minItems": 1, "maxItems": 8, "items": string("Literal alternatives separated by |. All groups are required.")],
                "near": number("Required groups may span this many consecutive text blocks in one section (default 1).", 1, 8),
                "exact": bool("Require whole-word/phrase boundaries."),
                "hit_offset": number("Pick an excerpt within each matching note in relevance order, starting at 0 (best).", 0, Int.max),
                "limit": limit, "offset": offset
            ]) { _, new in new }, required: ["groups"]),
            build("read_context", "Read original blocks around a search reference. For a title hit, reads opening blocks. Page long results by character offset.", page.merging([
                "reference": string("Exact reference from search_notes."),
                "radius": number("Blocks on each side (default 2).", 0, 8)
            ]) { _, new in new }, required: ["reference"]),
            build("read_note", "Read a chapter or page of original text when short evidence is insufficient. Text is paged and images are not included.", source.merging(page.merging([
                "chapter": string("Chapter number or full heading. Omit to page the entire note.")
            ]) { _, new in new }) { _, new in new }),
            build("stats", "Count words, chapters with and without text, and figures in a note or chapter. Does not return book text.", source.merging([
                "chapter": string("Optional chapter number or heading.")
            ]) { _, new in new }),
            build("count_matches", "Count literal occurrences of a single term in one note or chapter. Returns a number, not sentences or excerpts.", source.merging([
                "query": string("Literal text to count."),
                "chapter": string("Optional chapter number or heading."),
                "exact": bool("Require whole-word/phrase boundaries.")
            ]) { _, new in new }, required: ["query"]),
            build("figure", "Extract one PNG. Return it as an image, save it in the project, or both. No GUI launched.", source.merging([
                "number": number("Figure number starting at 1.", 1, Int.max),
                "save": bool("Save to the workspace's images folder."),
                "inline": bool("Return PNG as MCP image (default true).")
            ]) { _, new in new }, required: ["number"], writes: true),
            build("review", "Capture, compare, or mark the saved snapshot reviewed. Diff refreshes the current snapshot, not the reviewed baseline. Mark reviewed only on the user's instruction.", page.merging([
                "project": project,
                "action": string("Snapshot operation.", ["capture", "diff", "mark_reviewed"])
            ]) { _, new in new }, required: ["action"], writes: true),
            build("export_html", "Write standalone HTML and return its path. Updates a previous export of the same note in place, without numbered copies. Other existing files are not replaced.", source.merging([
                "destination": string("Workspace (default for a project) or Desktop. Required for a one-off note.", ["workspace", "desktop"])
            ]) { _, new in new }, writes: true)
        ]
    }()
}
