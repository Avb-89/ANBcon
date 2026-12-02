//
//  NotesClient.swift
//  anbcon
//
//  Created by SITIS on 11/24/26.
//

import Carbon
import Foundation

final class NotesClient {
    private var automationAccess: Result<Void, Error>?
    private var noteIDCounts: [String: Int]?

    struct Address: Hashable {
        let noteID: String
        let accountID: String?

        init(noteID: String, accountID: String? = nil) {
            self.noteID = noteID
            self.accountID = accountID
        }

        var exportIdentity: String {
            guard let accountID else { return noteID }
            return "account:\(accountID.utf8.count):\(accountID):\(noteID)"
        }
    }

    struct Note: Equatable {
        let address: Address
        let title: String
        let folder: String
        let account: String
        let folderPath: [String]
        var creationDate: Date? = nil

        var id: String { address.noteID }
        var accountID: String? { address.accountID }
    }

    enum NotesError: LocalizedError {
        case invalidID
        case invalidResponse
        case noteNotFound(Address)
        case sourceUnavailable
        case accountUnavailable
        case ambiguousID
        case accessCheckFailed(String)
        case scriptFailed(String)

        var errorDescription: String? {
            switch self {
            case .invalidID: "Invalid Apple Notes ID."
            case .invalidResponse: "Apple Notes returned an unexpected result."
            case .noteNotFound: "The note could not be found in Apple Notes. Restore it if it is in Recently Deleted."
            case .sourceUnavailable: "The exact note could not be found in the available Apple Notes accounts."
            case .accountUnavailable: "The Apple Notes account for this note is not available. Re-enable the original account and try again."
            case .ambiguousID: "This note ID is present in more than one account. Specify the account_id from the search result."
            case .accessCheckFailed(let message): "The Automation permission check succeeded, but the AppleScript connection failed: \(message)"
            case .scriptFailed(let message): "Apple Notes request failed: \(message)"
            }
        }
    }

    func verifyAutomationAccess() throws {
        try checkAutomationAccess()
        do {
            _ = try execute("""
            with timeout of 10 seconds
                tell application id "com.apple.Notes"
                    return (count accounts)
                end tell
            end timeout
            """)
        } catch {
            throw NotesError.accessCheckFailed(error.localizedDescription)
        }
    }

    func listNotes(accountID: String?, includePaths: Bool = false) throws -> [Note] {
        try enumerate(accountID: accountID, mode: includePaths ? "paths" : "details")
    }

    func listCompactNotes(accountID: String? = nil, includePaths: Bool = false) throws -> [Note] {
        try enumerate(accountID: accountID, mode: includePaths ? "compact-paths" : "compact")
    }

    func listCandidates(accountID: String? = nil) throws -> [Note] {
        let basic = try basicCandidates(accountID: accountID)
        let groups = Dictionary(grouping: basic, by: \.id)
        let repeatedIDs = groups.compactMap { $0.value.count > 1 ? $0.key : nil }.sorted()
        var candidates = basic.filter { groups[$0.id]?.count == 1 }
        if !repeatedIDs.isEmpty {
            let matches = try enumerate(accountID: accountID, mode: "conflicts", matchingIDs: repeatedIDs)
            guard Set(matches.map(\.id)) == Set(repeatedIDs) else { throw NotesError.sourceUnavailable }
            candidates += matches
        }
        if accountID == nil { noteIDCounts = Dictionary(grouping: candidates, by: \.id).mapValues(\.count) }
        return Self.sorted(candidates)
    }

    private func basicCandidates(accountID: String?) throws -> [Note] {
        let batch = try listRows(accountID: accountID, mode: "batch")
        if let ids = batch.atIndex(1).flatMap(Self.strings),
           let titles = batch.atIndex(2).flatMap(Self.strings),
           let verifiedIDs = batch.atIndex(3).flatMap(Self.strings),
           ids == verifiedIDs, ids.count == titles.count, !ids.contains("") {
            return zip(ids, titles).map { id, title in
                Note(address: .init(noteID: id, accountID: accountID), title: title, folder: "", account: "", folderPath: [])
            }
        }
        return try enumerate(accountID: accountID, mode: "basic")
    }

    static func titleDisambiguators(_ notes: [Note]) -> [Address: String] {
        let groups = Dictionary(grouping: notes) { $0.title.folding(options: [.caseInsensitive], locale: nil) }
        var labels: [Address: String] = [:]
        for group in groups.values where group.count > 1 {
            let byID = Dictionary(grouping: group, by: \.id)
            var suffixes: [String: String] = [:]
            if byID.count > 1 {
                var remaining = Array(byID.keys)
                var length = 4
                while !remaining.isEmpty {
                    let bySuffix = Dictionary(grouping: remaining) { String($0.suffix(length)) }
                    remaining.removeAll(keepingCapacity: true)
                    for (suffix, ids) in bySuffix {
                        if ids.count == 1 {
                            suffixes[ids[0]] = "[id …\(suffix)]"
                        } else {
                            remaining.append(contentsOf: ids)
                        }
                    }
                    length += 1
                }
            }
            for note in group {
                var label = suffixes[note.id] ?? ""
                if (byID[note.id]?.count ?? 0) > 1, let accountID = note.accountID {
                    if !label.isEmpty { label += " " }
                    label += "[account id \(accountID)]"
                }
                if !label.isEmpty { labels[note.address] = label }
            }
        }
        return labels
    }

    private func enumerate(accountID: String?, mode: String, matchingIDs: [String] = []) throws -> [Note] {
        let rows = try listRows(accountID: accountID, mode: mode, matchingIDs: matchingIDs)
        let notes = try (0..<rows.numberOfItems).map { offset in
            guard let row = rows.atIndex(offset + 1) else { throw NotesError.invalidResponse }
            if mode == "basic" {
                guard let id = row.atIndex(1)?.stringValue, !id.isEmpty,
                      let title = row.atIndex(2)?.stringValue else { throw NotesError.invalidResponse }
                return Note(address: .init(noteID: id, accountID: accountID), title: title, folder: "", account: "", folderPath: [])
            }
            let note = try Self.decodeNote(row)
            guard accountID == nil || note.accountID == accountID else { throw NotesError.sourceUnavailable }
            return note
        }
        return mode == "basic" ? notes : Self.sorted(Self.uniqueNotes(notes))
    }

    private func values(accountID: String?, field: String) throws -> [String] {
        let rows = try listRows(accountID: accountID, mode: field)
        guard let result = Self.strings(rows) else { throw NotesError.invalidResponse }
        return result
    }

    private static func strings(_ list: NSAppleEventDescriptor) -> [String]? {
        guard list.descriptorType == typeAEList else { return nil }
        var values: [String] = []
        values.reserveCapacity(list.numberOfItems)
        for index in 0..<list.numberOfItems {
            guard let value = list.atIndex(index + 1)?.stringValue else { return nil }
            values.append(value)
        }
        return values
    }

    private func listRows(accountID: String?, mode: String, matchingIDs: [String] = []) throws -> NSAppleEventDescriptor {
        guard accountID != "" else { throw NotesError.invalidID }
        let result = try execute("""
        \(Self.accountHandler)

        on listnotes(requestedAccount, requestedMode, requestedIDs)
            with timeout of 120 seconds
                tell application id "com.apple.Notes"
                    if requestedAccount is "" then
                        try
                            if requestedMode is "batch" then
                                set collectedIDs to (get id of notes)
                                set collectedTitles to (get name of notes)
                                set verifiedIDs to (get id of notes)
                                return {"ok", {collectedIDs, collectedTitles, verifiedIDs}}
                            end if
                            if requestedMode is "ids" then return {"ok", (get id of notes)}
                        on error errorMessage number errorNumber
                            if errorNumber is not in {-1700, -1708, -1728} then error errorMessage number errorNumber
                            if requestedMode is "batch" then return {"ok", {}}
                        end try
                        set noteRefs to (get notes)
                    else
                        set requestedSource to account id requestedAccount
                        if not (exists requestedSource) then return {"account_unavailable"}
                        try
                            if requestedMode is "batch" then
                                set collectedIDs to (get id of notes of requestedSource)
                                set collectedTitles to (get name of notes of requestedSource)
                                set verifiedIDs to (get id of notes of requestedSource)
                                return {"ok", {collectedIDs, collectedTitles, verifiedIDs}}
                            end if
                        on error errorMessage number errorNumber
                            if errorNumber is not in {-1700, -1708, -1728} then error errorMessage number errorNumber
                            if requestedMode is "batch" then return {"ok", {}}
                        end try
                        set noteRefs to (get notes of requestedSource)
                    end if
                    set includePath to requestedMode is "paths"
                    set includeDate to requestedMode is "compact" or requestedMode is "compact-paths"
                    if requestedMode is "compact-paths" then set includePath to true
                    set noteRows to {}
                    repeat with noteRef in noteRefs
                        set currentNote to contents of noteRef
                        if requestedMode is "ids" then
                            set end of noteRows to id of currentNote
                        else if requestedMode is "basic" then
                            set end of noteRows to {id of currentNote, name of currentNote}
                        else
                            set currentID to id of currentNote
                            considering case, diacriticals, hyphens, punctuation and white space
                                set shouldInclude to requestedMode is not "conflicts" or currentID is in requestedIDs
                            end considering
                            if shouldInclude then
                                set locationInfo to my notelocation(currentNote, true, includePath)
                                if includeDate then
                                    set end of noteRows to (my datednoterow(currentNote, locationInfo))
                                else
                                    set end of noteRows to (my noterow(currentNote, locationInfo))
                                end if
                            end if
                        end if
                    end repeat
                    return {"ok", noteRows}
                end tell
            end timeout
        end listnotes
        """, handler: ("listnotes", [accountID ?? "", mode]), listArgument: matchingIDs)

        guard result.descriptorType == typeAEList else { throw NotesError.invalidResponse }
        if result.atIndex(1)?.stringValue == "account_unavailable" { throw NotesError.accountUnavailable }
        guard result.atIndex(1)?.stringValue == "ok", let rows = result.atIndex(2),
              rows.descriptorType == typeAEList else { throw NotesError.invalidResponse }
        return rows
    }

    private static func sorted(_ notes: [Note]) -> [Note] {
        notes.sorted {
            let order = $0.title.localizedStandardCompare($1.title)
            if order != .orderedSame { return order == .orderedAscending }
            let accountOrder = $0.account.localizedStandardCompare($1.account)
            if accountOrder != .orderedSame { return accountOrder == .orderedAscending }
            let folderOrder = $0.folder.localizedStandardCompare($1.folder)
            if folderOrder != .orderedSame { return folderOrder == .orderedAscending }
            if $0.id == $1.id { return ($0.accountID ?? "") < ($1.accountID ?? "") }
            return $0.id < $1.id
        }
    }

    static func uniqueNotes(_ notes: [Note]) -> [Note] {
        var seen: Set<Address> = []
        return notes.filter { seen.insert($0.address).inserted }
    }

    func readBody(_ address: Address) throws -> String {
        let result = try read(address, field: "body")
        guard let body = result.atIndex(2)?.stringValue else { throw NotesError.invalidResponse }
        return body
    }

    func metadata(_ address: Address) throws -> Note {
        let result = try read(address, field: "metadata")
        guard let row = result.atIndex(2) else { throw NotesError.invalidResponse }
        return try Self.decodeNote(row)
    }

    func candidate(_ address: Address) throws -> Note {
        let result = try read(address, field: "title")
        guard let title = result.atIndex(2)?.stringValue else { throw NotesError.invalidResponse }
        return Note(address: address, title: title, folder: "", account: "", folderPath: [])
    }

    func readForExport(_ address: Address) throws -> (title: String, body: String) {
        let result = try read(address, field: "export")
        guard let title = result.atIndex(2)?.stringValue,
              let body = result.atIndex(3)?.stringValue else { throw NotesError.invalidResponse }
        return (title, body)
    }

    private static func decodeNote(_ row: NSAppleEventDescriptor) throws -> Note {
        guard let id = row.atIndex(1)?.stringValue, !id.isEmpty,
              let title = row.atIndex(2)?.stringValue,
              let folder = row.atIndex(3)?.stringValue,
              let accountID = row.atIndex(4)?.stringValue, !accountID.isEmpty,
              let account = row.atIndex(5)?.stringValue,
              let path = row.atIndex(6), path.descriptorType == typeAEList else { throw NotesError.invalidResponse }
        let folderPath = try (0..<path.numberOfItems).map { offset in
            guard let name = path.atIndex(offset + 1)?.stringValue else { throw NotesError.invalidResponse }
            return name
        }
        return Note(address: Address(noteID: id, accountID: accountID), title: title, folder: folder,
                    account: account, folderPath: folderPath, creationDate: row.atIndex(7)?.dateValue)
    }

    private func read(_ address: Address, field: String) throws -> NSAppleEventDescriptor {
        guard !address.noteID.isEmpty, address.accountID != "" else { throw NotesError.invalidID }
        var accountID = address.accountID
        if accountID == nil {
            if noteIDCounts == nil {
                noteIDCounts = Dictionary(grouping: try values(accountID: nil, field: "ids"), by: { $0 }).mapValues(\.count)
            }
            let count = noteIDCounts?[address.noteID] ?? 0
            guard count > 0 else { throw NotesError.sourceUnavailable }
            if count > 1 {
                let matches = try enumerate(accountID: nil, mode: "conflicts", matchingIDs: [address.noteID])
                if matches.count > 1 { throw NotesError.ambiguousID }
                guard let match = matches.first else { throw NotesError.sourceUnavailable }
                accountID = match.accountID
            }
        }
        let result = try execute(Self.readScript, handler: ("lookupnote", [address.noteID, accountID ?? "", field]))
        guard result.descriptorType == typeAEList else { throw NotesError.invalidResponse }
        switch result.atIndex(1)?.stringValue {
        case "ok": return result
        case "account_unavailable": throw NotesError.accountUnavailable
        case "note_missing":
            guard address.accountID != nil else { throw NotesError.sourceUnavailable }
            throw NotesError.noteNotFound(address)
        case "wrong_source": throw NotesError.sourceUnavailable
        default: throw NotesError.invalidResponse
        }
    }

    private static let accountHandler = """
    on notelocation(noteObject, includeFolder, includePath)
        tell application id "com.apple.Notes"
            set currentContainer to container of noteObject
            set folderName to ""
            set folderPath to {}
            set firstFolder to true
            repeat 128 times
                set containerClass to class of currentContainer
                if containerClass is account then return {currentContainer, folderName, folderPath}
                if containerClass is not folder then exit repeat
                if (firstFolder and includeFolder) or includePath then
                    set currentName to name of currentContainer
                    if firstFolder then set folderName to currentName
                    if includePath then set folderPath to {currentName} & folderPath
                end if
                set firstFolder to false
                set currentContainer to container of currentContainer
            end repeat
            error "Could not determine the Apple Notes account for a note."
        end tell
    end notelocation

    on noterow(noteObject, locationInfo)
        tell application id "com.apple.Notes"
            set noteAccount to item 1 of locationInfo
            return {id of noteObject, name of noteObject, item 2 of locationInfo, id of noteAccount, name of noteAccount, item 3 of locationInfo}
        end tell
    end noterow

    on datednoterow(noteObject, locationInfo)
        set rowValues to (my noterow(noteObject, locationInfo))
        set createdAt to missing value
        tell application id "com.apple.Notes"
            try
                set createdAt to (get creation date of noteObject)
            on error errorMessage number errorNumber
                if errorNumber is not in {-1700, -1708, -1728} then error errorMessage number errorNumber
            end try
        end tell
        return rowValues & {createdAt}
    end datednoterow
    """

    private static let readScript = """
    \(accountHandler)

    on lookupnote(requestedID, requestedAccount, requestedField)
        with timeout of 120 seconds
            tell application id "com.apple.Notes"
                if requestedAccount is "" then
                    set currentNote to note id requestedID
                    if not (exists currentNote) then return {"note_missing"}
                else
                    set requestedSource to account id requestedAccount
                    if not (exists requestedSource) then return {"account_unavailable"}
                    set currentNote to note id requestedID of requestedSource
                    if not (exists currentNote) then
                        set currentNote to note id requestedID
                        if not (exists currentNote) then return {"note_missing"}
                    end if
                end if
                set actualID to id of currentNote
                considering case, diacriticals, hyphens, punctuation and white space
                    if actualID is not requestedID then return {"wrong_source"}
                end considering
                if requestedAccount is not "" or requestedField is "metadata" then
                    set includeFolder to requestedField is "metadata"
                    set locationInfo to my notelocation(currentNote, includeFolder, false)
                end if
                if requestedAccount is not "" then
                    set actualAccount to item 1 of locationInfo
                    set actualAccountID to id of actualAccount
                    considering case, diacriticals, hyphens, punctuation and white space
                        if actualAccountID is not requestedAccount then return {"wrong_source"}
                    end considering
                end if
                if requestedField is "title" then return {"ok", name of currentNote}
                if requestedField is "body" then return {"ok", body of currentNote}
                if requestedField is "export" then return {"ok", name of currentNote, body of currentNote}
                return {"ok", (my noterow(currentNote, locationInfo))}
            end tell
        end timeout
    end lookupnote
    """

    private func checkAutomationAccess() throws {
        let access = automationAccess ?? Result { try NotesAutomation.ensureAccess() }
        automationAccess = access
        try access.get()
    }

    private func execute(
        _ source: String, handler: (name: String, arguments: [String])? = nil, listArgument: [String]? = nil
    ) throws -> NSAppleEventDescriptor {
        try checkAutomationAccess()
        guard let script = NSAppleScript(source: source) else {
            throw NotesError.scriptFailed("Could not create the AppleScript.")
        }
        var details: NSDictionary?
        let result: NSAppleEventDescriptor
        if let handler {
            let parameters = NSAppleEventDescriptor.list()
            for (index, value) in handler.arguments.enumerated() {
                parameters.insert(NSAppleEventDescriptor(string: value), at: index + 1)
            }
            if let listArgument {
                let list = NSAppleEventDescriptor.list()
                for (index, value) in listArgument.enumerated() {
                    list.insert(NSAppleEventDescriptor(string: value), at: index + 1)
                }
                parameters.insert(list, at: handler.arguments.count + 1)
            }
            let event = NSAppleEventDescriptor(
                eventClass: AEEventClass(kASAppleScriptSuite), eventID: AEEventID(kASSubroutineEvent),
                targetDescriptor: nil, returnID: AEReturnID(kAutoGenerateReturnID),
                transactionID: AETransactionID(kAnyTransactionID)
            )
            event.setParam(NSAppleEventDescriptor(string: handler.name), forKeyword: AEKeyword(keyASSubroutineName))
            event.setParam(parameters, forKeyword: AEKeyword(keyDirectObject))
            result = script.executeAppleEvent(event, error: &details)
        } else {
            result = script.executeAndReturnError(&details)
        }
        if let details {
            let number = (details["NSAppleScriptErrorNumber"] as? NSNumber)?.intValue
            let message = details["NSAppleScriptErrorMessage"] as? String ?? "Unknown error."
            if number == -1743 {
                let error = NotesAutomation.AccessError.notPermitted
                automationAccess = .failure(error)
                throw error
            }
            throw NotesError.scriptFailed(number.map { "\(message) (\($0))" } ?? message)
        }
        return result
    }
}
