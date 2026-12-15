//
//  TestExecutor.swift
//  RelayTesting
//
//  Created by weixi on 2026/12/15.
//  Copyright © 2026 Relay. All rights reserved.
//

import Dispatch

/// Runs one job at a time. A suspended task does not keep the group busy.
final class TestExecutor: TaskExecutor {
    private let queue = DispatchQueue(label: "RelayTesting.TestExecutor")
    private let jobs = DispatchGroup()

    func enqueue(_ job: consuming ExecutorJob) {
        // Dispatch executes this block once. Never store or resubmit the unowned job.
        let work = UnownedJob(job)
        queue.async(group: jobs) {
            work.runSynchronously(on: self.asUnownedTaskExecutor())
        }
    }

    func scheduleAdvance(for clock: TestClock) {
        jobs.notify(queue: queue) {
            // Another job may have arrived since the group became empty.
            if self.jobs.wait(timeout: .now()) == .success {
                guard let waiter = clock.takeNextWaiter() else { return }
                waiter.resume()
            }
            self.scheduleAdvance(for: clock)
        }
    }
}
