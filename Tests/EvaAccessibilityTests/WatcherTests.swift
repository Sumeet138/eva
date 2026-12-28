import EvaCore
import Foundation
import Testing
@testable import EvaAccessibility

@Suite struct WatcherTests {
    @Test func subscribeBeforeDispatchWakesImmediatelyOnChange() async throws {
        let signal = UiaChangeSignal()
        let rx = signal.subscribe()
        #expect(signal.current == 0)
        #expect(signal.notifyChange() == 1)
        try await rx.changed()
        #expect(rx.current == 1)
    }

    // MARK: More cases

    @Test func aWaitingReceiverWakesOnTheNextBumpOrOnCancel() async throws {
        let signal = UiaChangeSignal()
        let rx = signal.subscribe()
        let waiting = Task { try await rx.changed() }
        try await Task.sleep(for: .milliseconds(20))
        signal.notifyChange()
        #expect(try await waiting.value == 1)

        let cancelled = Task { try await rx.changed() }
        try await Task.sleep(for: .milliseconds(20))
        cancelled.cancel()
        await #expect(throws: CancellationError.self) { try await cancelled.value }
    }

    @Test func releasingTheWatcherTurnsItOff() {
        var watcher: UiaEventWatcher? = .start(uia: .start(), hub: SteeringHub(), debounceMs: 100)
        weak let released = watcher
        let flag = watcher!.activeFlag
        watcher = nil
        #expect(released == nil && !flag.load())
    }
}
