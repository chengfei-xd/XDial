import XCTest

@MainActor
final class DirectCountryProbeTests: XCTestCase {
    func testBusyRepliesRetryUntilCountryIsFound() async {
        var requests = 0
        var delays: [Duration] = []
        var reported: [(String?, Int)] = []
        let country = await DirectCountryProbe.run {
            requests += 1
            return requests < 3 ? .failure("probe-busy") : .country("NZ")
        } wait: { delay in
            delays.append(delay)
        } reportSuccess: { code, attempts in
            reported.append((code, attempts))
        } reportFailure: { code, _ in
            XCTFail("Unexpected failure: \(code)")
        }
        XCTAssertEqual(country, "NZ")
        XCTAssertEqual(requests, 3)
        XCTAssertEqual(delays, [.seconds(2), .seconds(2)])
        XCTAssertEqual(reported.count, 1)
        XCTAssertEqual(reported[0].0, "NZ")
        XCTAssertEqual(reported[0].1, 3)
    }

    func testEmptyCountryReplyReportsSuccessWithNilCountry() async {
        var reported: [(String?, Int)] = []
        let country = await DirectCountryProbe.run {
            .country(nil)
        } reportSuccess: { code, attempts in
            reported.append((code, attempts))
        } reportFailure: { code, _ in
            XCTFail("Unexpected failure: \(code)")
        }
        XCTAssertNil(country)
        XCTAssertEqual(reported.count, 1)
        XCTAssertNil(reported[0].0)
        XCTAssertEqual(reported[0].1, 1)
    }

    func testPersistentBusyStopsAtFifteenRequests() async {
        var requests = 0
        var delays: [Duration] = []
        var failures = 0
        let country = await DirectCountryProbe.run {
            requests += 1
            return .failure("probe-busy")
        } wait: { delay in
            delays.append(delay)
        } reportFailure: { code, attempt in
            failures += 1
            XCTAssertEqual(code, "probe-busy")
            XCTAssertEqual(attempt, 15)
        }
        XCTAssertNil(country)
        XCTAssertEqual(requests, 15)
        XCTAssertEqual(delays, Array(repeating: .seconds(2), count: 14))
        XCTAssertEqual(failures, 1)
    }

    func testOtherFailureStopsWithoutWaiting() async {
        var requests = 0
        var failures = 0
        let country = await DirectCountryProbe.run {
            requests += 1
            return .failure("provider-message-timeout")
        } wait: { _ in
            XCTFail("Unexpected retry")
        } reportFailure: { code, attempt in
            failures += 1
            XCTAssertEqual(code, "provider-message-timeout")
            XCTAssertEqual(attempt, 1)
        }
        XCTAssertNil(country)
        XCTAssertEqual(requests, 1)
        XCTAssertEqual(failures, 1)
    }

    func testCancellationDuringRetryWaitDoesNotSendAnotherRequest() async {
        let waiting = expectation(description: "The retry is waiting")
        var requests = 0
        let survey = Task {
            await DirectCountryProbe.run {
                requests += 1
                return requests == 1 ? .failure("probe-busy") : .country("NZ")
            } wait: { _ in
                waiting.fulfill()
                try await Task.sleep(for: .seconds(5))
            } reportFailure: { code, _ in
                XCTFail("Cancellation was reported as a failure: \(code)")
            }
        }
        await fulfillment(of: [waiting], timeout: 2)
        survey.cancel()
        let country = await survey.value
        XCTAssertNil(country)
        XCTAssertEqual(requests, 1)
    }
}
