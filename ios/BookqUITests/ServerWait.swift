import os
import XCTest

extension XCTestCase {
    /// Asks the test server something and waits for the answer, from a
    /// synchronous test.
    ///
    /// UI tests stay synchronous on purpose: when a check fails in an
    /// `async` one, the run has been seen to hang in tear-down for minutes
    /// and keep the simulator to itself.
    @MainActor
    @discardableResult
    func fromServer<T: Sendable>(_ what: String, within seconds: TimeInterval = 20,
                                 file: StaticString = #filePath, line: UInt = #line,
                                 _ ask: @escaping @Sendable () async throws -> T) throws -> T {
        let answered = expectation(description: what)
        let answer = OSAllocatedUnfairLock<Result<T, any Error>?>(initialState: nil)
        Task.detached {
            let result: Result<T, any Error>
            do { result = .success(try await ask()) } catch { result = .failure(error) }
            answer.withLock { $0 = result }
            answered.fulfill()
        }
        wait(for: [answered], timeout: seconds)
        return try XCTUnwrap(answer.withLock { $0 }, "no answer: \(what)", file: file, line: line).get()
    }
}
