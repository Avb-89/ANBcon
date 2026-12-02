import Darwin
import Foundation

func noteLabel(_ note: NotesClient.Note, disambiguator: String? = nil) -> String {
    let title = singleLine(note.title)
    let folder = singleLine(note.folder)
    let account = singleLine(note.account)
    let location = [account, folder].filter { !$0.isEmpty }.joined(separator: " / ")
    var label = title.isEmpty ? "(untitled)" : title
    if let disambiguator { label += " \(singleLine(disambiguator))" }
    return location.isEmpty ? label : "\(label) — \(location)"
}

func selectNote(from candidates: [NotesClient.Note], limit: Int? = nil) -> NotesClient.Note? {
    let notes = candidates.prefix(limit ?? candidates.count)
    guard !notes.isEmpty else {
        diagnostic("Apple Notes returned no notes.")
        return nil
    }

    diagnostic("Choose a note:")
    let labels = NotesClient.titleDisambiguators(candidates)
    for (index, note) in notes.enumerated() {
        diagnostic("\(index + 1)) \(noteLabel(note, disambiguator: labels[note.address]))")
    }

    while true {
        diagnostic("Note number (0 to cancel): ", terminator: "")
        guard let input = readLine() else { return nil }
        let answer = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if answer == "0" { return nil }
        if let number = Int(answer), (1...notes.count).contains(number) {
            return notes[number - 1]
        }
        diagnostic("Enter a number from 1 to \(notes.count).")
    }
}

func singleLine(_ value: String) -> String {
    value.components(separatedBy: .controlCharacters.union(.newlines)).joined(separator: " ")
}

func compactNoteRows(_ notes: ArraySlice<NotesClient.Note>, codes: [NotesClient.Address: String]) throws
    -> [(code: String, line: String, note: NotesClient.Note)] {
    let locale = newlocale(LC_CTYPE_MASK, "en_US.UTF-8", nil)
    let previousLocale = locale.flatMap { uselocale($0) }
    defer { if let previousLocale { _ = uselocale(previousLocale) }; if let locale { _ = freelocale(locale) } }
    func cells(_ value: String) -> Int {
        value.reduce(into: 0) { total, character in
            let scalars = character.unicodeScalars
            if scalars.contains(where: { $0.properties.isEmojiPresentation || $0.value == 0xFE0F || $0.value == 0x20E3 }) { total += 2; return }
            let width = scalars.map { wcwidth(Int32($0.value)) }.max() ?? 0
            total += width < 0 ? 1 : Int(width)
        }
    }
    let dateFormat = DateFormatter()
    dateFormat.locale = Locale(identifier: "en_US_POSIX")
    dateFormat.dateFormat = "dd/MM/yy HH:mm"
    let entries = try notes.map { note in
        guard let code = NoteSelectionCodes.code(for: note, in: codes) else { throw NotesClient.NotesError.sourceUnavailable }
        let title = note.title.isEmpty ? "(untitled)" : singleLine(note.title)
        return (code: code, title: title, codeCells: cells(code), titleCells: cells(title), note: note)
    }
    let codeWidth = entries.map(\.codeCells).max() ?? 0
    let titleWidth = entries.map(\.titleCells).max() ?? 0
    return entries.map { code, title, codeCells, titleCells, note in
        let codePadding = String(repeating: " ", count: codeWidth - codeCells + 2)
        let date = note.creationDate.map { dateFormat.string(from: $0) } ?? ""
        let location = [note.account, note.folder].filter { !$0.isEmpty }.map(singleLine).joined(separator: "/")
        var line = "[id …\(code)]\(codePadding)\(title)"
        if !date.isEmpty || !location.isEmpty {
            line += String(repeating: " ", count: titleWidth - titleCells + 4) + date
        }
        if !location.isEmpty {
            line += String(repeating: " ", count: max(0, 14 - date.count) + 5) + location
        }
        return (code, line, note)
    }
}

func chooseWorkspaceNote(from notes: [NotesClient.Note]) throws -> NotesClient.Note? {
    guard !notes.isEmpty else {
        diagnostic("Apple Notes returned no notes.")
        return nil
    }
    let rows = try compactNoteRows(notes[...], codes: NoteSelectionCodes.make(notes))
    let choices = Dictionary(uniqueKeysWithValues: rows.map { ($0.code, $0.note) })
    rows.forEach { diagnostic($0.line) }
    while true {
        diagnostic("Выбери заметку и впиши её ID (видимые символы). 0 — выход: ", terminator: "")
        guard let code = readLine()?.trimmingCharacters(in: .whitespacesAndNewlines),
              !code.isEmpty, code != "0" else { return nil }
        if let note = choices[code] { return note }
        diagnostic("Unknown note code. Enter only the code after … in [id …code].")
    }
}

enum NoteSelectionError: LocalizedError {
    case unresolvedCode
    case workspaceAlreadyLinked

    var errorDescription: String? {
        switch self {
        case .unresolvedCode: "No unique note for that code. Check --list-notes."
        case .workspaceAlreadyLinked: "The workspace is already linked to another note."
        }
    }
}

func resolveNoteID(_ code: String, using client: NotesClient) throws -> NotesClient.Note {
    let candidates = try client.listCandidates()
    let codes = NoteSelectionCodes.make(candidates)
    let matches = candidates.filter { $0.id == code || NoteSelectionCodes.code(for: $0, in: codes) == code }
    guard matches.count == 1, let note = matches.first else { throw NoteSelectionError.unresolvedCode }
    return note
}

func bindWorkspace(_ workspace: URL, code: String) throws {
    let existing = try WorkspaceConfig.load(from: workspace)
    let client = NotesClient()
    let note = try resolveNoteID(code, using: client)
    if let existing {
        guard existing.noteID == note.id else { throw NoteSelectionError.workspaceAlreadyLinked }
        let address = existing.accountID == nil ? try client.metadata(existing.address).address : existing.address
        let selected = note.accountID == nil ? try client.metadata(note.address).address : note.address
        guard address == selected else { throw NoteSelectionError.workspaceAlreadyLinked }
        return
    }
    let address = note.accountID == nil ? try client.metadata(note.address).address : note.address
    if note.accountID != nil { _ = try client.candidate(address) }
    try WorkspaceConfig(address: address).save(in: workspace)
}

func diagnostic(_ message: String, terminator: String = "\n") {
    FileHandle.standardError.write(Data((message + terminator).utf8))
}

func selectNote(matching title: String, from notes: [NotesClient.Note]) -> NotesClient.Note? {
    let matches = notes.filter { $0.title.range(of: title, options: [.caseInsensitive, .literal]) != nil }
    let exact = matches.filter { $0.title.compare(title, options: [.caseInsensitive, .literal]) == .orderedSame }
    let choices = exact.isEmpty ? matches : exact
    if choices.count == 1 { return choices[0] }
    guard !choices.isEmpty else {
        diagnostic("No note titles match: \(singleLine(title)).")
        return nil
    }
    let limit = 12
    if choices.count > limit {
        diagnostic("Showing \(limit) of \(choices.count) matching titles. Refine the title for more specific results.")
    }
    return selectNote(from: choices, limit: limit)
}

func openFigureInPreview(_ file: URL) {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    process.arguments = ["-b", "com.apple.Preview", file.path]
    do {
        try process.run()
        process.waitUntilExit()
        if process.terminationStatus != 0 {
            diagnostic("The PNG was saved, but Preview could not open it.")
        }
    } catch {
        diagnostic("The PNG was saved, but Preview could not open it: \(error.localizedDescription)")
    }
}

func showNote(_ body: String, action: CLIArguments.Action, workspace: URL? = nil) throws {
    let parser = NotesHTMLParser()
    switch action {
    case .setup:
        print("Read \(body.utf8.count) bytes of Notes HTML.")
    case .read(let chapter):
        let document = parser.parse(body)
        let sections = try BookSearch.selectSections(from: document, chapter: chapter)
        print(sections.flatMap(\.blocks).map(\.plainText).joined(separator: "\n"))
    case .wordCount(let chapter):
        print(try BookSearch.countWords(in: parser.parse(body), chapter: chapter))
    case .stats:
        let document = parser.parse(body)
        let stats = document.statistics(wordCount: try BookSearch.countWords(in: document, chapter: nil))
        print("Words: \(stats.words)")
        print("Chapters: \(stats.chaptersWithText + stats.chaptersWithoutText)")
        print("Chapters with text: \(stats.chaptersWithText)")
        print("Chapters without text: \(stats.chaptersWithoutText)")
        print("Figures: \(stats.figures)")
    case .search(let request):
        let result = try BookSearch.search(parser.parse(body), request: request)
        if request.countOnly {
            print(result.occurrences)
            return
        }
        for hit in result.hits {
            let location = hit.chapter.map { "\(singleLine($0)) · #\(hit.blockNumber)" }
                ?? "#\(hit.blockNumber)"
            print("[\(location)] \(hit.excerpt)")
        }
        if result.occurrences == 0 {
            diagnostic("No matches.")
        } else if result.hits.isEmpty {
            diagnostic("No matching sentences after offset \(request.offset).")
        }
        if let next = result.nextOffset {
            diagnostic("Showing sentences \(request.offset + 1)–\(next) of \(result.matchingSentences). Continue with --offset \(next).")
        }
    case .image(let number):
        guard let workspace else { throw BookDocument.FigureError.workspaceRequired }
        let document = parser.parse(body, extractingPNG: number)
        let png = try document.png(for: number)
        let file = try BookDocument.savePNG(png, number: number, in: workspace)
        print(file.path)
        openFigureInPreview(file)
    }
}

func runSnapshotAction(_ action: CLIArguments.SnapshotAction, in workspace: URL) throws {
    guard let config = try WorkspaceConfig.load(from: workspace) else {
        throw SnapshotStore.StoreError.workspaceNotConfigured
    }
    let store = SnapshotStore(workspace: workspace, address: config.address)
    if action == .markReviewed {
        let snapshot = try store.markReviewed()
        print("Marked reviewed: \(ISO8601DateFormatter().string(from: snapshot.capturedAt))")
        return
    }
    let reviewed = action == .diff ? try store.load(.reviewed) : nil
    let body = try NotesClient().readBody(config.address)
    let document = NotesHTMLParser().parse(body, fingerprintingPNGs: true)
    let current = try store.saveCurrent(document)
    if let reviewed {
        print(BookDiff.render(BookDiff.compare(reviewed: reviewed, current: current)))
    } else {
        print("Current snapshot saved: \(workspace.appendingPathComponent(SnapshotStore.Slot.current.filename).path)")
    }
}

func runHTMLExport(from source: CLIArguments.Source, in directory: URL) throws {
    let notes = NotesClient()
    let address: NotesClient.Address
    switch source {
    case .workspace(let workspace):
        guard let config = try WorkspaceConfig.load(from: workspace) else {
            throw HTMLExporter.ExportError.missingWorkspace
        }
        address = config.address
    case .noteTitle(let requestedTitle):
        guard let selection = try selectNote(matching: requestedTitle, from: notes.listCandidates()) else {
            return
        }
        address = selection.address
    case .noteCode(let code):
        address = try resolveNoteID(code, using: notes).address
    }
    let note = try notes.readForExport(address)
    let file = try HTMLExporter.destination(for: note.title, in: directory)
    var existing: HTMLExporter.ExistingFilePolicy = .refuse
    if FileManager.default.fileExists(atPath: file.path) {
        guard isatty(STDIN_FILENO) == 1 else { throw HTMLExporter.ExportError.fileExists(file.path) }
        diagnostic("Overwrite \(file.lastPathComponent)? [y/N] ", terminator: "")
        guard readLine()?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "y" else {
            diagnostic("Export cancelled.")
            return
        }
        existing = .replace
    }
    let result = try HTMLExporter.export(note.body, title: note.title, to: file, existing: existing, noteID: address.exportIdentity)
    if !result.unavailableFigures.isEmpty {
        let labels = result.unavailableFigures.map(BookDocument.figureLabel).joined(separator: ", ")
        diagnostic("No readable embedded PNG for figure(s) \(labels). Placeholders were exported.")
    }
    print(result.file.path)
}

func showNotesList(accountID: String?, limit: Int?, offset: Int, details: Bool) throws {
    let client = NotesClient()
    func bounds(_ count: Int) -> Range<Int> {
        let start = min(offset, count)
        return start..<(start + min(limit ?? count, count - start))
    }
    let notes = try client.listCompactNotes(accountID: accountID, includePaths: details)
    let universe = accountID == nil ? notes : try client.listCandidates()
    let total = notes.count
    let page = bounds(total)
    let rows = try compactNoteRows(notes[page], codes: NoteSelectionCodes.make(universe))
    if details { print("Total notes: \(total).") }
    for row in rows {
        print(row.line)
        guard details else { continue }
        print("  Folder: \(row.note.folderPath.map(singleLine).joined(separator: " / "))")
        print("  ID: \(singleLine(row.note.id))")
        if let id = row.note.accountID { print("  Account ID: \(singleLine(id))") }
    }
    guard limit != nil else { return }
    if page.upperBound < total {
        diagnostic("More notes: continue with --offset \(page.upperBound).")
    } else if page.isEmpty, offset > 0 {
        diagnostic("No notes after offset \(offset).")
    }
}

func runNotesSearch(
    source: CLIArguments.Source?, request: NotesSearch.Request, limit: Int, offset: Int
) throws {
    let notes = NotesClient()
    let candidates: [NotesClient.Note]
    switch source {
    case .workspace(let workspace):
        guard let config = try WorkspaceConfig.load(from: workspace) else {
            throw SnapshotStore.StoreError.workspaceNotConfigured
        }
        candidates = [try notes.candidate(config.address)]
    case .noteTitle(let title):
        guard let selected = try selectNote(matching: title, from: notes.listCandidates()) else { return }
        candidates = [selected]
    case .noteCode(let code):
        candidates = [try resolveNoteID(code, using: notes)]
    case nil:
        candidates = try notes.listCandidates()
    }

    let report = try NotesSearch.search(candidates, request: request, readBody: notes.readBody)
    let field = request.field == .title ? "Titles" : "Note bodies"
    print("\(field) checked: \(report.checked)/\(report.total). Matched notes: \(report.matches.count).")
    if !report.failures.isEmpty {
        diagnostic("Search incomplete: \(report.failures.count) note(s) could not be checked.")
        for failure in report.failures.prefix(5) {
            diagnostic("  \(singleLine(failure.note.title)) [\(singleLine(failure.note.id))]: \(singleLine(failure.reason))")
        }
    }
    let page = report.matches.dropFirst(offset).prefix(limit)
    if page.isEmpty && !report.matches.isEmpty { diagnostic("No matched notes after offset \(offset).") }
    let labels = NotesClient.titleDisambiguators(report.matches.map(\.note))
    for match in page {
        let note = match.note
        print("\n\(noteLabel(note, disambiguator: labels[note.address]))")
        print("  ID: \(singleLine(note.id))")
        if let accountID = note.accountID { print("  Account ID: \(singleLine(accountID))") }
        print("  Matching \(request.field == .title ? "titles" : "passages"): \(match.count)")
        if source != nil, !match.chapters.isEmpty {
            let counts = match.chapters.map { "\(singleLine($0.title)): \($0.count)" }
            print("  Chapters: \(counts.joined(separator: "; "))")
        }
        guard let hit = match.hit else {
            print("  No passage at hit offset \(request.hitOffset).")
            continue
        }
        if let block = hit.blockNumber {
            print("  Location: \(BookDiff.locationLabel(.init(chapter: hit.chapter, blockNumber: block)))")
        }
        print("  Matched: \(hit.terms.map(singleLine).joined(separator: ", "))")
        print("  Excerpt: \(singleLine(hit.excerpt))")
        print("  Context: anbcon --context \(hit.reference)")
        if request.hitOffset < match.count - 1 {
            print("  Next passage: --hit-offset \(request.hitOffset + 1)")
        }
    }
    if !page.isEmpty && offset + page.count < report.matches.count {
        diagnostic("More matched notes: continue with --offset \(offset + page.count).")
    }
}

func showSearchContext(reference: String, radius: Int) throws {
    let notes = NotesClient()
    let context = try NotesSearch.readContext(reference, radius: radius, readNote: notes.readForExport)
    print(singleLine(context.title))
    if let chapter = context.chapter { print(singleLine(chapter)) }
    for (index, line) in context.lines.enumerated() {
        if let first = context.firstBlockNumber {
            print("[#\(first + index)] \(line)")
        } else {
            print(line)
        }
    }
}

func run(_ invocation: CLIArguments.Invocation) throws {
    switch invocation {
    case .help:
        print(CLIArguments.usage)
    case .mcp:
        try MCPServer().serve()
    case .requestNotesAccess:
        try NotesAutomation.requestAccess()
        print(NotesAutomation.successMessage)
    case .snapshots(let workspace, let action):
        try runSnapshotAction(action, in: workspace)
    case .exportHTML(let source, let directory):
        try runHTMLExport(from: source, in: directory)
    case .listNotes(let accountID, let limit, let offset, let details):
        try showNotesList(accountID: accountID, limit: limit, offset: offset, details: details)
    case .searchNotes(let source, let request, let limit, let offset):
        try runNotesSearch(source: source, request: request, limit: limit, offset: offset)
    case .notesContext(let reference, let radius):
        try showSearchContext(reference: reference, radius: radius)
    case .bind(let workspace, let code):
        try bindWorkspace(workspace, code: code)
    case .run(.workspace(let workspace), let action):
        let notes = NotesClient()
        if let config = try WorkspaceConfig.load(from: workspace) {
            switch action {
            case .setup:
                print("Workspace configured: \(workspace.path)")
                print("Use -r to read the saved note.")
            case .read, .image, .search, .wordCount, .stats:
                let body = try notes.readBody(config.address)
                try showNote(body, action: action, workspace: workspace)
            }
            return
        }

        let choices = try notes.listCompactNotes()
        guard let selection = try chooseWorkspaceNote(from: choices) else { return }
        let address = selection.address
        let body = try notes.readBody(address)
        try WorkspaceConfig(address: address).save(in: workspace)
        if case .setup = action {
            print("Saved workspace: \(workspace.path)")
        }
        try showNote(body, action: action, workspace: workspace)
    case .run(.noteTitle(let title), let action):
        let notes = NotesClient()
        guard let selection = try selectNote(matching: title, from: notes.listCandidates()) else { return }
        let body = try notes.readBody(selection.address)
        try showNote(body, action: action)
    case .run(.noteCode(let code), let action):
        let notes = NotesClient()
        let selection = try resolveNoteID(code, using: notes)
        let body = try notes.readBody(selection.address)
        try showNote(body, action: action)
    }
}

func linkedWorkspace(in invocation: CLIArguments.Invocation) -> URL? {
    switch invocation {
    case .run(.workspace(let directory), _),
         .exportHTML(.workspace(let directory), _),
         .searchNotes(.workspace(let directory), _, _, _),
         .snapshots(let directory, _):
        return directory
    default:
        return nil
    }
}

func offerToTrashWorkspace(_ workspace: URL, linkedTo address: NotesClient.Address) {
    guard isatty(STDIN_FILENO) == 1 else { return }
    let manager = FileManager.default

    func isLinkedWorkspace() -> Bool {
        let path = workspace.path.lowercased()
        guard workspace.resolvingSymlinksInPath().path == workspace.path else { return false }
        let home = manager.homeDirectoryForCurrentUser.resolvingSymlinksInPath()
        let current = URL(fileURLWithPath: manager.currentDirectoryPath, isDirectory: true).resolvingSymlinksInPath()
        let prefix = path.hasSuffix("/") ? path : path + "/"
        let protected = [home.path, current.path].map { $0.lowercased() }
        guard !protected.contains(where: { $0 == path || $0.hasPrefix(prefix) }) else { return false }
        let commonFolders = ["Desktop", "Documents", "Downloads", "Library", "Movies", "Music", "Pictures", "Public"]
        guard !commonFolders.contains(where: { home.appendingPathComponent($0).path.lowercased() == path }) else {
            return false
        }
        let file = workspace.appendingPathComponent("config.json")
        guard let values = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              values.isRegularFile == true, values.isSymbolicLink == false else { return false }
        return (try? WorkspaceConfig.load(from: workspace))?.address == address
    }

    guard isLinkedWorkspace() else { return }
    diagnostic("Move workspace \(singleLine(workspace.path)) and all its files to the Trash? [y/N] ", terminator: "")
    guard readLine()?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "y" else {
        diagnostic("Workspace kept.")
        return
    }
    guard isLinkedWorkspace() else {
        diagnostic("The workspace changed. Nothing was moved to the Trash.")
        return
    }
    do {
        try manager.trashItem(at: workspace, resultingItemURL: nil)
        diagnostic("Workspace moved to the Trash.")
    } catch {
        diagnostic("Could not move the workspace to the Trash: \(error.localizedDescription)")
    }
}

do {
    let invocation = try CLIArguments.parse(Array(CommandLine.arguments.dropFirst()))
    do {
        try run(invocation)
    } catch NotesClient.NotesError.noteNotFound(let address) {
        diagnostic("anbcon: \(NotesClient.NotesError.noteNotFound(address).localizedDescription)")
        if let workspace = linkedWorkspace(in: invocation) {
            offerToTrashWorkspace(workspace, linkedTo: address)
        }
        exit(1)
    }
} catch {
    diagnostic("anbcon: \(error.localizedDescription)")
    exit(error is CLIArguments.ArgumentError ? 2 : 1)
}
