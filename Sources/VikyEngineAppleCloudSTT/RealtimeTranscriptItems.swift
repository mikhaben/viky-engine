import VikyEngineCore

struct RealtimeTranscriptItems {
    enum Place: Equatable {
        case unreported
        case first
        case after(String)
    }

    enum CommitOutcome {
        case endsTake
        case leavesTakeOpen
        case conflictsWithKnownOrder
    }

    private struct Item {
        var id: String?
        var place = Place.unreported
        var isPlaced = false
        var predatesClientCommit = false
        var isStoppedByVAD = false
        var isCommitted = false
        var isCommittedByUnknownSide = false
        var partial = ""
        var transcript: String?

        func follows(_ other: Item) -> Bool {
            guard case .after(let previous) = place else { return false }
            return previous == other.id
        }
    }

    private let detectsTurns: Bool
    private var items: [Item] = []
    private var lockedCount = 0
    private var lockedText = ""

    init(detectsTurns: Bool) {
        self.detectsTurns = detectsTurns
    }

    var isSettled: Bool { lockedCount == items.count }

    var endsOnAmbiguousCommit: Bool {
        (isSettled || lacksOnlyTheFirstCommit)
            && items.contains { $0.isCommittedByUnknownSide && !$0.isStoppedByVAD }
    }

    var awaitsOnlyNeverCommittedSpeech: Bool {
        isSettled == false
            && unplaced.contains(where: isPredecessor) == false
            && items[lockedCount...].allSatisfy { $0.transcript != nil || wasNeverCommitted($0) }
    }

    var settledResult: STTResult { STTResult(text: lockedText, state: .final) }

    mutating func speechStarted(_ id: String?) {
        if id != nil {
            let index = position(of: id)
            items[index].predatesClientCommit = true
        } else if items[lockedCount...].allSatisfy({ $0.id != nil }) {
            items.append(Item(predatesClientCommit: true))
        }
    }

    mutating func speechStopped(_ id: String?) {
        let index = position(of: id)
        items[index].isStoppedByVAD = true
    }

    mutating func recordCommit(of id: String?, at place: Place, isAwaited: Bool) -> CommitOutcome {
        let index = position(of: id)
        let couldBeOurs = isAwaited && !items[index].isCommitted && !items[index].isStoppedByVAD
        let couldBeAutomatic = detectsTurns && items[index].predatesClientCommit
        items[index].isPlaced = true
        items[index].isCommitted = true
        if couldBeOurs && couldBeAutomatic { items[index].isCommittedByUnknownSide = true }
        guard settle(index, at: place) else { return .conflictsWithKnownOrder }
        guard couldBeOurs && !couldBeAutomatic else { return .leavesTakeOpen }
        dropNeverCommittedSpeech(around: place)
        return .endsTake
    }

    mutating func append(_ delta: String, to id: String?) -> STTResult? {
        guard isLocked(id) == false else { return nil }
        let index = position(of: id)
        items[index].partial += delta
        return preview
    }

    mutating func complete(_ id: String?, with transcript: String, isDraining: Bool) -> STTResult? {
        guard isLocked(id) == false else { return nil }
        let index = position(of: id)
        items[index].transcript = transcript
        return lockSettledItems(isDraining: isDraining) ?? preview
    }

    mutating func clientWillCommit() {
        for index in items.indices {
            items[index].predatesClientCommit = true
            if items[index].transcript != nil { items[index].isCommitted = true }
        }
    }

    mutating func lockSettledItems(isDraining: Bool) -> STTResult? {
        let alreadyLocked = lockedCount
        let isOrderFinal = isDraining && lacksOnlyTheFirstCommit
        while lockedCount < items.count, items[lockedCount].isPlaced || isOrderFinal,
            let transcript = items[lockedCount].transcript
        {
            lockedText = Self.join(lockedText, transcript)
            lockedCount += 1
        }
        return lockedCount == alreadyLocked ? nil : STTResult(text: lockedText, state: .locked)
    }

    private mutating func dropNeverCommittedSpeech(around place: Place) {
        guard !detectsTurns || place != .unreported else { return }
        var kept = 0
        if case .after(let previous) = place, let predecessor = items.firstIndex(where: { $0.id == previous }) {
            guard items[chainStart(endingAt: predecessor)].isPlaced else { return }
            if detectsTurns { kept = predecessor + 1 }
        }
        items = Array(items[..<kept]) + items[kept...].filter { wasNeverCommitted($0) == false }
    }

    private func wasNeverCommitted(_ item: Item) -> Bool {
        let showsAutomaticCommit = detectsTurns && (item.isStoppedByVAD || !item.partial.isEmpty)
        return !item.isCommitted && item.transcript == nil && !showsAutomaticCommit
    }

    private var preview: STTResult {
        let text = items[lockedCount...].reduce(lockedText) { text, item in
            Self.join(text, item.transcript ?? item.partial)
        }
        return STTResult(text: text, state: .preview)
    }

    private mutating func settle(_ index: Int, at place: Place) -> Bool {
        guard place == .unreported || items[index].place == .unreported else {
            return items[index].place == place
        }
        let placed: Int?
        switch place {
        case .unreported:
            return true
        case .first:
            placed = moveFirst(index)
        case .after(let previous):
            if let known = items.firstIndex(where: { $0.id == previous }) {
                items[known].isCommitted = true
                placed = move(index, behind: known)
            } else if index >= lockedCount {
                items.insert(Item(id: previous, isCommitted: true), at: index)
                placed = index + 1
            } else {
                placed = nil
            }
        }
        guard let placed else { return false }
        items[placed].place = place
        return true
    }

    private mutating func moveFirst(_ index: Int) -> Int? {
        guard index > 0 else { return index }
        guard lockedCount == 0, items[0].place != .first else { return nil }
        return moveChain(from: index, to: 0)
    }

    private mutating func move(_ index: Int, behind predecessor: Int) -> Int? {
        let target = predecessor + 1
        guard target != index else { return index }
        let isTaken = isPredecessor(predecessor)
        let isCircular = chain(from: index).contains(predecessor)
        guard !isTaken, !isCircular, min(index, target) >= lockedCount else { return nil }
        return moveChain(from: index, to: target)
    }

    private mutating func moveChain(from index: Int, to target: Int) -> Int {
        let range = chain(from: index)
        let moved = Array(items[range])
        items.removeSubrange(range)
        let destination = target > index ? target - moved.count : target
        items.insert(contentsOf: moved, at: destination)
        return destination
    }

    private var unplaced: [Int] {
        (lockedCount..<items.count).filter { !items[$0].isPlaced }
    }

    private var lacksOnlyTheFirstCommit: Bool {
        unplaced.count == 1 && unplaced.allSatisfy(isPredecessor)
            && items[lockedCount...].allSatisfy { $0.transcript != nil }
    }

    private func isPredecessor(_ index: Int) -> Bool {
        index + 1 < items.count && items[index + 1].follows(items[index])
    }

    private func chainStart(endingAt end: Int) -> Int {
        var start = end
        while start > 0, isPredecessor(start - 1) { start -= 1 }
        return start
    }

    private func chain(from start: Int) -> Range<Int> {
        var last = start
        while isPredecessor(last) { last += 1 }
        return start..<last + 1
    }

    private func isLocked(_ id: String?) -> Bool {
        id != nil && items[..<lockedCount].contains { $0.id == id }
    }

    private mutating func position(of id: String?) -> Int {
        let unlocked = lockedCount..<items.count
        guard let id else {
            if let last = unlocked.last { return last }
            items.append(Item())
            return items.count - 1
        }
        if let known = items.firstIndex(where: { $0.id == id }) { return known }
        if let unnamed = unlocked.first(where: { items[$0].id == nil }) {
            items[unnamed].id = id
            return unnamed
        }
        items.append(Item(id: id))
        return items.count - 1
    }

    private static func join(_ left: String, _ right: String) -> String {
        guard !left.isEmpty else { return right }
        guard !right.isEmpty else { return left }
        return "\(left) \(right)"
    }
}
