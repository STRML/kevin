import Darwin
import Testing

@testable import HeelerSSH

@Test("an invalidation generation rejects a watch armed before it")
func invalidationGenerationRejectsAWatchArmedBeforeIt() {
    let activity = SessionActivity()
    let watch = activity.watch()
    activity.releaseAllWaiters()

    let waiter = DispatchWaiter()
    #expect(watch.register(waiter) == false)

    let fresh = activity.watch()
    #expect(fresh.register(waiter))
    fresh.unregister(waiter)
}

@Test("a transport-send owner error with outbound pending invalidates")
func transportSendOwnerErrorWithOutboundPendingInvalidates() {
    #expect(
        SessionDriver.transportSendOwnerDisposition(
            result: -37,
            isCurrentOwner: true,
            hasOutbound: true) == .invalidate)
    #expect(
        SessionDriver.transportSendOwnerDisposition(
            result: -37,
            isCurrentOwner: true,
            hasOutbound: false) == .clear)
    #expect(
        SessionDriver.transportSendOwnerDisposition(
            result: -37,
            isCurrentOwner: false,
            hasOutbound: true) == .unchanged)
    #expect(
        SessionDriver.transportSendOwnerDisposition(
            result: 0,
            isCurrentOwner: true,
            hasOutbound: true) == .clear)
}

@Test("SessionSocketMonitor wakes multiple concurrent read waiters without stranding")
func sessionSocketMonitorWakesMultipleConcurrentReadWaiters() async throws {
    var fds: [Int32] = [-1, -1]
    #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
    let readerFD = fds[0]
    let writerFD = fds[1]
    defer { _ = Darwin.close(writerFD) }

    let socket = SessionSocket(descriptor: readerFD)
    let monitor = try #require(SessionSocketMonitor(socket: socket))
    defer {
        monitor.close()
        socket.close()
    }

    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
    async let first: Void = monitor.wait(directions: .read, until: deadline)
    async let second: Void = monitor.wait(directions: .read, until: deadline)
    async let third: Void = monitor.wait(directions: .read, until: deadline)

    try await Task.sleep(for: .milliseconds(30))
    var byte: UInt8 = 0x41
    #expect(Darwin.write(writerFD, &byte, 1) == 1)

    try await first
    try await second
    try await third
}

@Test("SessionSocketMonitor wakes remaining waiter after holdingOperation waiter finishes and rearms")
func sessionSocketMonitorRearmsRemainingWaiterAfterHoldingOperation() async throws {
    var fds: [Int32] = [-1, -1]
    #expect(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
    let readerFD = fds[0]
    let writerFD = fds[1]
    defer { _ = Darwin.close(writerFD) }

    let socket = SessionSocket(descriptor: readerFD)
    let monitor = try #require(SessionSocketMonitor(socket: socket))
    defer {
        monitor.close()
        socket.close()
    }

    let deadline = ContinuousClock.now.advanced(by: .seconds(5))
    let holderTask = Task {
        try await monitor.wait(directions: .read, until: deadline, holdingOperation: true)
    }
    let peerTask = Task {
        try await monitor.wait(directions: .read, until: deadline, holdingOperation: false)
    }

    try await Task.sleep(for: .milliseconds(30))
    var byte: UInt8 = 0x42
    #expect(Darwin.write(writerFD, &byte, 1) == 1)

    try await holderTask.value
    var drained: UInt8 = 0
    #expect(Darwin.read(readerFD, &drained, 1) == 1)

    monitor.rearmIfNeeded()
    #expect(Darwin.write(writerFD, &byte, 1) == 1)
    try await peerTask.value
}
