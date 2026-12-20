//
//  LatestTests.swift
//  RelayTests
//
//  Created by weixi on 2026/12/20.
//  Copyright © 2026 Relay. All rights reserved.
//

import Testing
import Relay

@Suite(.timeLimit(.minutes(1)))
struct LatestTests {
    @Test
    func copiesShareOneIssuerAndSeparateIssuersAreIndependent() {
        let latest = Latest()
        let copy = latest
        let other = Latest()
        let first = latest.issue()
        let independent = other.issue()
        let second = copy.issue()
        #expect(!first.isCurrent)
        #expect(second.isCurrent)
        latest.invalidate()
        #expect(!second.isCurrent)
        #expect(independent.isCurrent)
        let third = copy.issue()
        #expect(third.isCurrent)
        #expect(!second.isCurrent)
        withExtendedLifetime((copy, other)) {}
    }

    @Test
    func onlyTheLastHandleInvalidatesOutstandingTicketsOnRelease() {
        func issue() -> Latest.Ticket {
            let copy: Latest
            let ticket: Latest.Ticket
            do {
                let first = Latest()
                copy = first
                ticket = first.issue()
            }
            withExtendedLifetime(copy) { #expect(ticket.isCurrent) }
            return ticket
        }

        let ticket = issue()
        #expect(!ticket.isCurrent)
    }

    @Test
    func concurrentIssuersLeaveExactlyOneCurrentTicket() async {
        let latest = Latest()
        let tickets = await withTaskGroup(of: Latest.Ticket.self) { group in
            for _ in 0..<32 {
                group.addTask { latest.issue() }
            }
            var tickets: [Latest.Ticket] = []
            for await ticket in group { tickets.append(ticket) }
            return tickets
        }
        #expect(tickets.count == 32)
        #expect(tickets.filter(\.isCurrent).count == 1)
        latest.invalidate()
        #expect(tickets.filter(\.isCurrent).isEmpty)
    }
}
