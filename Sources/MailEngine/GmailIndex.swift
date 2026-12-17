import Foundation

/// Where every message of a Gmail account is, when it came, and its labels and flags. Nothing about what it
/// says or who wrote it.
///
/// IMAP can't group messages by conversation, count them by label, or say what was deleted. Gmail numbers
/// conversations, so with this the rest can be worked out here. It takes 40 bytes per message.
struct GmailIndex: Sendable {
    /// Gmail keeps every message in exactly one of these. Labels are only marks on those in `all`.
    enum Folder: UInt8, CaseIterable, Sendable, Codable { case all, trash, junk }

    struct Flags: OptionSet, Sendable, Hashable {
        let rawValue: UInt8
        static let seen = Flags(rawValue: 1), flagged = Flags(rawValue: 2), answered = Flags(rawValue: 4)
        static let draft = Flags(rawValue: 8), forwarded = Flags(rawValue: 16)
        static let keywords: [(Flags, String)] = [
            (.seen, Keyword.seen), (.flagged, Keyword.flagged), (.answered, Keyword.answered), (.draft, Keyword.draft), (.forwarded, Keyword.forwarded),
        ]
    }

    /// What the server says about a message.
    struct Found: Sendable, Equatable {
        let id: UInt64
        let thread: UInt64
        let uid: UInt32
        /// In seconds since 1970.
        let date: UInt32
        let flags: Flags
        let labels: [LabelID]
    }

    struct Entry: Sendable, Equatable {
        var id: UInt64, thread: UInt64
        var uid: UInt32, date: UInt32
        var folder: Folder
        var flags: Flags
        /// A number in `labelSets`, because most messages share a few combinations.
        fileprivate var labels: UInt32
        /// `revision` when it came, and when anything about it last changed.
        fileprivate var created: UInt32, changed: UInt32
        fileprivate var slot = 0
    }

    struct State: Sendable, Codable, Equatable {
        var uidValidity: UInt32 = 0
        /// The server's number for the newest change that's in here.
        var changeNumber: UInt64?
        var highest: UInt32 = 0
        /// All messages of the folder are in here.
        var isComplete = false
        /// How many more the server counts than it lists.
        var surplus = 0
    }

    static let pageSize = 2_000
    private static let maxRemoved = 2_000

    /// Another one each time it starts over, so old tokens can't be mistaken for current ones.
    private(set) var generation = String(UInt64.random(in: 0...UInt64.max), radix: 36)
    private(set) var revision: UInt32 = 0
    private(set) var entries: [UInt64: Entry] = [:]
    private(set) var threads: [UInt64: [UInt64]] = [:]
    var states: [Folder: State] = [:]
    private var uids: [Folder: [UInt32: UInt64]] = [:]
    private var labelSets: [[LabelID]] = []
    private var labelSetNumbers: [[LabelID]: UInt32] = [:]
    private var removed: [(id: UInt64, revision: UInt32)] = []
    /// Anything removed before this has been forgotten.
    private var floor: UInt32 = 0
    private var slots: [UInt64] = []
    private var freeSlots: [Int] = []
    private var changedPages: Set<Int> = []
    private var sorted: [UInt64]?

    init() {}

    var isComplete: Bool { states.isEmpty == false && states.values.allSatisfy(\.isComplete) }
    func count(in folder: Folder) -> Int { uids[folder]?.count ?? 0 }
    func uids(in folder: Folder) -> [UInt32: UInt64] { uids[folder] ?? [:] }
    func labels(of entry: Entry) -> [LabelID] { labelSets[Int(entry.labels)] }
    func flags(of entry: Entry) -> MessageFlags {
        MessageFlags(keywords: Set(Flags.keywords.filter { entry.flags.contains($0.0) }.map(\.1)), labels: Set(labels(of: entry)))
    }

    // MARK: - Changing

    mutating func put(_ found: Found, in folder: Folder) {
        let labels = number(of: found.labels), old = entries[found.id]
        if let old, old.thread == found.thread, old.uid == found.uid, old.folder == folder, old.date == found.date, old.flags == found.flags,
            old.labels == labels
        { return }
        revision += 1
        var created = old?.created ?? revision
        if let old {
            if uids[old.folder]?[old.uid] == old.id { uids[old.folder]![old.uid] = nil }
            if old.thread != found.thread {
                // Gmail has joined two conversations. To everyone else, this is another message.
                forget(old.id)
                leave(old.thread, old.id)
                created = revision
            }
            if old.date != found.date { sorted = nil }
        } else {
            sorted = nil
        }
        let slot = old?.slot ?? freeSlots.popLast() ?? slots.count
        if slot == slots.count { slots.append(found.id) } else { slots[slot] = found.id }
        changedPages.insert(slot / Self.pageSize)
        entries[found.id] = Entry(
            id: found.id, thread: found.thread, uid: found.uid, date: found.date, folder: folder, flags: found.flags, labels: labels, created: created,
            changed: revision, slot: slot)
        uids[folder, default: [:]][found.uid] = found.id
        if old?.thread != found.thread { threads[found.thread, default: []].append(found.id) }
    }

    /// Only if it's still there, and not in another folder by now.
    mutating func remove(_ uid: UInt32, from folder: Folder) {
        guard let id = uids[folder]?.removeValue(forKey: uid), let old = entries.removeValue(forKey: id) else { return }
        revision += 1
        forget(id)
        leave(old.thread, id)
        slots[old.slot] = 0
        freeSlots.append(old.slot)
        changedPages.insert(old.slot / Self.pageSize)
        sorted = nil
    }

    /// The server has numbered a folder anew, so what's known about it is useless.
    mutating func removeAll(in folder: Folder) {
        for uid in uids(in: folder).keys { remove(uid, from: folder) }
        states[folder] = nil
    }

    private mutating func forget(_ id: UInt64) {
        removed.append((id, revision))
        if removed.count > Self.maxRemoved {
            let extra = removed.count - Self.maxRemoved / 2
            floor = removed[extra - 1].revision
            removed.removeFirst(extra)
        }
    }

    private mutating func leave(_ thread: UInt64, _ id: UInt64) {
        threads[thread]?.removeAll { $0 == id }
        if threads[thread]?.isEmpty == true { threads[thread] = nil }
    }

    private mutating func number(of labels: [LabelID]) -> UInt32 {
        let labels = Set(labels).sorted { $0.rawValue < $1.rawValue }
        if let known = labelSetNumbers[labels] { return known }
        let new = UInt32(labelSets.count)
        labelSets.append(labels)
        labelSetNumbers[labels] = new
        return new
    }

    // MARK: - Asking

    var token: SyncToken { SyncToken(rawValue: "\(generation):\(revision)") }

    func changes(since token: SyncToken) throws -> MessageChanges {
        let parts = token.rawValue.split(separator: ":")
        guard parts.count == 2, parts[0] == generation, let since = UInt32(parts[1]), since >= floor, since <= revision else {
            throw BackendError.cannotCalculateChanges
        }
        var added: [MessageID] = [], updated: [MessageID] = []
        if since < revision {
            for entry in entries.values where entry.changed > since {
                if entry.created > since { added.append(MessageID(gmail: entry.id)) } else { updated.append(MessageID(gmail: entry.id)) }
            }
        }
        return MessageChanges(
            updated: updated, removed: removed.filter { $0.revision > since }.map { MessageID(gmail: $0.id) }, added: added, token: self.token, hasMore: false)
    }

    /// Newest first. Messages that came in the same second are in the order of their ids.
    mutating func newestFirst() -> [UInt64] {
        if let sorted { return sorted }
        let new = entries.values.sorted { $0.date == $1.date ? $0.id > $1.id : $0.date > $1.date }.map(\.id)
        sorted = new
        return new
    }

    /// `found` has the answers to the parts that only the server can judge.
    mutating func list(_ query: ListQuery, _ found: [ListQuery.Filter: Set<UInt64>]) -> [UInt64] {
        let sets = labelSets.map(Set.init)
        func matches(_ filter: ListQuery.Filter, _ entry: Entry) -> Bool {
            switch filter {
            case .label(let label): sets[Int(entry.labels)].contains(label)
            case .unread: !entry.flags.contains(.seen)
            case .flagged: entry.flags.contains(.flagged)
            case .since(let date): Double(entry.date) >= date.timeIntervalSince1970.rounded(.up)
            case .all(let filters): filters.allSatisfy { matches($0, entry) }
            case .any(let filters): filters.contains { matches($0, entry) }
            case .none(let filters): !filters.contains { matches($0, entry) }
            case .text, .from, .to, .subject, .body, .hasAttachment: found[filter]?.contains(entry.id) ?? false
            }
        }
        var result: [UInt64] = [], shown: Set<UInt64> = []
        for id in newestFirst() {
            guard let entry = entries[id], matches(query.filter, entry) else { continue }
            if query.groupsConversations, !shown.insert(entry.thread).inserted { continue }
            result.append(id)
        }
        return result
    }

    struct Count: Sendable, Equatable { var unread = 0, total = 0 }

    /// Conversations by label.
    func counts() -> [LabelID: Count] {
        var result: [LabelID: Count] = [:]
        for members in threads.values {
            var all: Set<LabelID> = [], unread: Set<LabelID> = []
            for id in members {
                guard let entry = entries[id] else { continue }
                all.formUnion(labels(of: entry))
                if !entry.flags.contains(.seen) { unread.formUnion(labels(of: entry)) }
            }
            for label in all { result[label, default: Count()].total += 1 }
            for label in unread { result[label, default: Count()].unread += 1 }
        }
        return result
    }

    /// Oldest first.
    func members(of thread: UInt64) -> [UInt64] {
        (threads[thread] ?? []).compactMap { entries[$0] }.sorted { $0.date == $1.date ? $0.id < $1.id : $0.date < $1.date }.map(\.id)
    }

    // MARK: - Saving

    struct Header: Codable {
        let generation: String, revision: UInt32, floor: UInt32
        let states: [Folder: State]
        let labelSets: [[LabelID]]
        let removedIDs: [UInt64], removedAt: [UInt32]
        let slots: Int
    }

    /// The pages that have changed since the last time, and the header that goes with them.
    mutating func takeChanges() -> (Header, pages: [Int: Data])? {
        let header = Header(
            generation: generation, revision: revision, floor: floor, states: states, labelSets: labelSets, removedIDs: removed.map(\.id),
            removedAt: removed.map(\.revision), slots: slots.count)
        var pages: [Int: Data] = [:]
        for page in changedPages {
            var data = Data(capacity: Self.pageSize * 40)
            func add(_ value: some FixedWidthInteger) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
            for slot in (page * Self.pageSize)..<min((page + 1) * Self.pageSize, slots.count) {
                let entry = entries[slots[slot]]
                add(entry?.id ?? 0); add(entry?.thread ?? 0); add(entry?.uid ?? 0); add(entry?.date ?? 0)
                add(entry?.labels ?? 0); add(entry?.created ?? 0); add(entry?.changed ?? 0)
                add(entry?.folder.rawValue ?? 0); add(entry?.flags.rawValue ?? 0); add(UInt16(0))
            }
            pages[page] = data
        }
        changedPages = []
        return (header, pages)
    }

    /// `nil` if anything is missing or makes no sense. Then it has to be collected again.
    init?(_ header: Header, page: (Int) -> Data?) {
        self.init()
        guard header.removedIDs.count == header.removedAt.count, header.slots >= 0 else { return nil }
        (generation, revision, floor, states) = (header.generation, header.revision, header.floor, header.states)
        labelSets = header.labelSets
        for (number, set) in labelSets.enumerated() { labelSetNumbers[set] = UInt32(number) }
        removed = Array(zip(header.removedIDs, header.removedAt)).map { ($0, $1) }
        slots = Array(repeating: 0, count: header.slots)
        for first in stride(from: 0, to: header.slots, by: Self.pageSize) {
            guard let data = page(first / Self.pageSize), data.count == min(Self.pageSize, header.slots - first) * 40 else { return nil }
            let isValid = data.withUnsafeBytes { bytes in
                for number in 0..<(data.count / 40) {
                    func read<T: FixedWidthInteger>(_ offset: Int, _: T.Type) -> T { T(littleEndian: bytes.loadUnaligned(fromByteOffset: number * 40 + offset, as: T.self)) }
                    let id = read(0, UInt64.self), slot = first + number
                    guard id != 0 else { freeSlots.append(slot); continue }
                    guard let folder = Folder(rawValue: read(36, UInt8.self)), read(24, UInt32.self) < labelSets.count, entries[id] == nil else { return false }
                    let entry = Entry(
                        id: id, thread: read(8, UInt64.self), uid: read(16, UInt32.self), date: read(20, UInt32.self), folder: folder,
                        flags: Flags(rawValue: read(37, UInt8.self)), labels: read(24, UInt32.self), created: read(28, UInt32.self),
                        changed: read(32, UInt32.self), slot: slot)
                    entries[id] = entry
                    slots[slot] = id
                    uids[folder, default: [:]][entry.uid] = id
                    threads[entry.thread, default: []].append(id)
                }
                return true
            }
            guard isValid else { return nil }
        }
    }
}

extension MessageID {
    init(gmail: UInt64) { self.init(rawValue: String(gmail)) }
    var gmail: UInt64? { UInt64(rawValue) }
}
extension ConversationID {
    init(gmail: UInt64) { self.init(rawValue: String(gmail)) }
    var gmail: UInt64? { UInt64(rawValue) }
}
