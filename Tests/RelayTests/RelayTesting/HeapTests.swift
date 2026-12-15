//
//  HeapTests.swift
//  RelayTests
//
//  Created by weixi on 2026/12/15.
//  Copyright © 2026 Relay. All rights reserved.
//

import Testing
@testable import RelayTesting

@Suite
struct HeapTests {
    private struct Item: Identifiable, Equatable {
        let id: Int
        let priority: Int
    }

    @Test
    func emptyHeapAndReinsertion() {
        var heap = Heap<Item> { $0.priority < $1.priority }
        let empty = heap.pop()
        #expect(empty == nil)
        #expect(heap.peek == nil)

        let item = Item(id: 1, priority: 10)
        heap.insert(item)
        let removed = heap.remove(id: item.id)
        #expect(removed == item)
        let repeated = heap.remove(id: item.id)
        #expect(repeated == nil)

        heap.insert(item)
        let popped = heap.pop()
        #expect(popped == item)
        #expect(heap.count == 0)
    }

    @Test
    func identityIsIndependentOfPriority() {
        var heap = Heap<Item> { $0.priority > $1.priority }
        let low = Item(id: 1, priority: 1)
        let high = Item(id: 2, priority: 5)
        let peer = Item(id: 3, priority: 5)
        heap.insert(low)
        heap.insert(high)
        heap.insert(peer)

        let removed = heap.remove(id: high.id)
        #expect(removed == high)
        #expect(heap.peek == peer)
        let popped = heap.pop()
        #expect(popped == peer)
        #expect(heap.peek == low)
    }

    @Test(arguments: [1, 2, 5, 8, 9, 3, 4])
    func removalRepairsOrderAndIndex(removing id: Int) {
        var heap = Heap<Item> { $0.priority < $1.priority }
        // Removing 8 moves 4 above 5. Removing 1 moves 4 down through 2.
        let priorities = [1, 5, 2, 8, 9, 3, 4]
        for priority in priorities {
            heap.insert(Item(id: priority, priority: priority))
        }

        let removed = heap.remove(id: id)
        #expect(removed?.id == id)
        for expected in priorities.sorted() where expected != id {
            #expect(heap.peek?.id == expected)
            let minimum = heap.remove(id: expected)
            #expect(minimum?.id == expected)
        }
        #expect(heap.count == 0)
    }
}
