//
//  Disconnected.swift
//  Relay
//
//  Created by weixi on 2026/12/20.
//  Copyright © 2026 Relay. All rights reserved.
//

/// Holds a transferred value until a nested closure can send it to another task.
struct Disconnected<Value: ~Copyable>: ~Copyable, Sendable {
    // Both writes require a disconnected value. Exclusive replacement is the only
    // way to get the old value out. A borrowed getter could leak an alias.
    private nonisolated(unsafe) var value: Value

    init(_ value: consuming sending Value) {
        self.value = value
    }

    mutating func exchange(_ newValue: consuming sending Value) -> sending Value {
        Swift.exchange(&value, with: newValue)
    }
}
