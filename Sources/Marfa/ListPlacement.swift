// Where changed items go in a list whose other IDs keep their order.
//
// A list is in order when every two neighbors are, so the answer must show each pair the change makes: the IDs either
// side of an item that left, and a placed item with the IDs beside it. Asking about both sides also mends an item
// placed beside an anchor that had changed unheard: once that anchor is named, its two sides come back out of order.
struct ListPlacement {
    private let others: [String]
    private let anchors: [String: Int]

    static let top = 100

    init(of changed: Set<String>, in listed: [String]) {
        var others: [String] = []
        others.reserveCapacity(listed.count)
        var asked = Set(0..<Self.top)
        for id in listed {
            if changed.contains(id) {
                asked.formUnion([others.count - 1, others.count])
            } else {
                others.append(id)
            }
        }
        asked.insert(others.count - 1)
        anchors = Dictionary(uniqueKeysWithValues: asked.filter(others.indices.contains).map { (others[$0], $0) })
        self.others = others
    }

    func question(placing joined: [String]) -> [String] { joined + anchors.keys }

    // The new list, or `nil` where the answer leaves a place uncertain or shows an anchor out of order.
    func list(_ answer: [String]) -> [String]? {
        var list: [String] = []
        list.reserveCapacity(others.count + answer.count)
        var placed: [String] = []
        var next = 0
        for id in answer {
            guard let index = anchors[id] else {
                placed.append(id)
                continue
            }
            guard placed.isEmpty ? index >= next : index == next else { return nil }
            list += placed
            list += others[next...index]
            placed = []
            next = index + 1
        }
        guard placed.isEmpty || next == others.count else { return nil }
        return list + placed + others[next...]
    }
}
