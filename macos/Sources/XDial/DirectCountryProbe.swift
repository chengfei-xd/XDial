import Foundation

enum DirectCountryProbe {
    enum Response {
        case country(String?)
        case failure(String)
    }

    static func run(
        request: () async -> Response,
        wait: (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        reportSuccess: (String?, Int) -> Void = { _, _ in },
        reportFailure: (String, Int) -> Void
    ) async -> String? {
        let maximumAttempts = 15
        var attempt = 1
        while !Task.isCancelled {
            let response = await request()
            guard !Task.isCancelled else { return nil }
            switch response {
            case let .country(country):
                reportSuccess(country, attempt)
                return country
            case let .failure(code):
                guard code == "probe-busy", attempt < maximumAttempts else {
                    reportFailure(code, attempt)
                    return nil
                }
            }
            do { try await wait(.seconds(2)) } catch { return nil }
            attempt += 1
        }
        return nil
    }
}
