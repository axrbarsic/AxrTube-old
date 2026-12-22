import Foundation

// A missing update should fail the test, not hang the entire parallel runner.
private enum TestEventWaitError: Error { case expired, streamEnded }

func waitForStreamEvent<Element: Sendable>(
    in stream: AsyncStream<Element>,
    where matches: @escaping @Sendable (Element) -> Bool
) async throws -> Element {
    try await withThrowingTaskGroup(of: Element.self) { tasks in
        defer { tasks.cancelAll() }
        tasks.addTask {
            for await event in stream where matches(event) { return event }
            throw TestEventWaitError.streamEnded
        }
        tasks.addTask {
            try await Task.sleep(for: .seconds(20))
            throw TestEventWaitError.expired
        }
        guard let value = try await tasks.next() else { throw TestEventWaitError.streamEnded }
        return value
    }
}
