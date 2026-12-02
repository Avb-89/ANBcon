//
//  NoteSelectionCodes.swift
//  anbcon
//
//  Created by SITIS on 12/2/26.
//

enum NoteSelectionCodes {
    static func make(_ notes: [NotesClient.Note]) -> [NotesClient.Address: String] {
        let groups = Dictionary(grouping: notes, by: \.id)
        let tails = uniqueTails(Set(groups.keys))
        var used = Set(tails.values)
        var codes: [NotesClient.Address: String] = [:]
        for id in groups.keys.sorted() {
            guard let group = groups[id], let tail = tails[id] else { continue }
            if group.count == 1 {
                codes[.init(noteID: id)] = tail
                continue
            }
            let accountTails = uniqueTails(Set(group.compactMap(\.accountID)))
            for note in group.sorted(by: { ($0.accountID ?? "") < ($1.accountID ?? "") }) {
                let accountTail = note.accountID.flatMap { accountTails[$0] } ?? "acct"
                let base = "\(tail)-\(accountTail)"
                var code = base
                var index = 1
                while !used.insert(code).inserted {
                    index += 1
                    code = "\(base)-\(index)"
                }
                codes[note.address] = code
            }
        }
        return codes
    }

    private static func uniqueTails(_ ids: Set<String>) -> [String: String] {
        var remaining = Array(ids)
        var length = 4
        var tails: [String: String] = [:]
        while !remaining.isEmpty {
            let collisions = Dictionary(grouping: remaining) { String($0.suffix(length)) }
            remaining.removeAll(keepingCapacity: true)
            for (tail, matches) in collisions {
                if matches.count == 1 {
                    tails[matches[0]] = tail
                } else {
                    remaining.append(contentsOf: matches)
                }
            }
            length += 1
        }
        return tails
    }

    static func code(for note: NotesClient.Note, in codes: [NotesClient.Address: String]) -> String? {
        codes[note.address] ?? codes[.init(noteID: note.id)]
    }
}
