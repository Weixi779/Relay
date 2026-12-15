//
//  Heap.swift
//  RelayTesting
//
//  Created by weixi on 2026/12/15.
//  Copyright © 2026 Relay. All rights reserved.
//

/// A binary heap indexed by element identity for efficient arbitrary removal.
///
/// Each resident element must have a unique, stable ID and a stable priority.
/// The root is the first element under the supplied ordering. Equivalent elements
/// have no guaranteed order. Include a tie-breaker when stability matters.
///
/// Reading the root takes O(1). Insertion and removal take O(log n) amortized
/// with expected constant-time hashing and uniquely held storage.
struct Heap<Element: Identifiable> {
    private var storage: [Element] = []
    // Every move must preserve positions[storage[index].id] == index.
    private var positions: [Element.ID: Int] = [:]
    private let isHigherPriority: @Sendable (Element, Element) -> Bool

    /// Return true when the first argument should be removed before the second.
    /// The predicate must define a strict weak ordering.
    init(isHigherPriority: @escaping @Sendable (Element, Element) -> Bool) {
        self.isHigherPriority = isHigherPriority
    }

    var count: Int { storage.count }

    /// The highest-priority element, or nil if the heap is empty.
    var peek: Element? { storage.first }

    /// - Precondition: No element with the same ID is currently in the heap.
    mutating func insert(_ element: Element) {
        precondition(positions[element.id] == nil, "Duplicate element ID in Heap")
        let index = storage.endIndex
        storage.append(element)
        positions[element.id] = index
        siftUp(from: index)
    }

    /// Removes the highest-priority element, or returns nil if the heap is empty.
    mutating func pop() -> Element? {
        guard !storage.isEmpty else { return nil }
        return remove(at: 0)
    }

    /// Returns nil if the element has already been removed or was never inserted.
    mutating func remove(id: Element.ID) -> Element? {
        guard let index = positions[id] else { return nil }
        return remove(at: index)
    }

    private mutating func remove(at index: Int) -> Element {
        let removed = storage[index]
        positions[removed.id] = nil
        let replacement = storage.removeLast()
        guard index < storage.count else { return removed }

        storage[index] = replacement
        positions[replacement.id] = index

        // An interior replacement can violate either its parent or its children.
        if index > 0, isHigherPriority(replacement, storage[(index - 1) / 2]) {
            siftUp(from: index)
        } else {
            siftDown(from: index)
        }
        return removed
    }

    private mutating func siftUp(from index: Int) {
        var child = index
        while child > 0 {
            let parent = (child - 1) / 2
            guard isHigherPriority(storage[child], storage[parent]) else { return }
            swapAt(child, parent)
            child = parent
        }
    }

    private mutating func siftDown(from index: Int) {
        var parent = index
        while parent < count / 2 {
            let leftChild = 2 * parent + 1
            let rightChild = leftChild + 1
            let child: Int
            if rightChild < count, isHigherPriority(storage[rightChild], storage[leftChild]) {
                child = rightChild
            } else {
                child = leftChild
            }

            guard isHigherPriority(storage[child], storage[parent]) else { return }
            swapAt(parent, child)
            parent = child
        }
    }

    private mutating func swapAt(_ first: Int, _ second: Int) {
        storage.swapAt(first, second)
        positions[storage[first].id] = first
        positions[storage[second].id] = second
    }
}

extension Heap where Element: Comparable & SendableMetatype {
    /// Creates an empty min-heap using the element's natural ordering.
    init() {
        self.init(isHigherPriority: { $0 < $1 })
    }
}

extension Heap: Sendable where Element: Sendable, Element.ID: Sendable {}
