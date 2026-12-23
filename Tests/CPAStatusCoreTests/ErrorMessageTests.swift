import XCTest
@testable import CPAStatusCore

final class ErrorMessageTests: XCTestCase {
    func testNetworkFailuresReadInChineseOnEverySystemLanguage() {
        XCTAssertEqual(URLError(.cannotConnectToHost).userMessage, "无法连接到服务器。")
        XCTAssertEqual(URLError(.timedOut).userMessage, "连接服务器超时。")
        XCTAssertEqual(URLError(.serverCertificateUntrusted).userMessage, "无法与服务器建立安全连接。")
        XCTAssertEqual(URLError(.userAuthenticationRequired).userMessage, "网络请求失败（错误码 -1013）。")
    }

    func testOtherErrorsKeepTheirOwnDescription() {
        let error = PoolClientError.httpStatus(404, "missing")
        XCTAssertEqual(error.userMessage, error.localizedDescription)
    }

    func testHTTPErrorsShowTheReasonOfAJSONBody() {
        let rateLimited = "{\n  \"error\": {\n    \"type\": \"rate_limit_error\",\n    \"message\": \"Rate limited. Please try again later.\"\n  }\n}"
        XCTAssertEqual(description(429, rateLimited), "HTTP 429: Rate limited. Please try again later.")
        XCTAssertEqual(description(401, #"{"error":"invalid management key"}"#), "HTTP 401: invalid management key")
        XCTAssertEqual(
            description(400, #"{"error":"invalid_grant","error_description":"Token has been expired or revoked."}"#),
            "HTTP 400: Token has been expired or revoked."
        )
        XCTAssertEqual(description(403, #"{"error":{"code":403,"status":"PERMISSION_DENIED"}}"#), "HTTP 403: PERMISSION_DENIED")
    }

    func testHTTPErrorsKeepOtherBodiesOnOneLine() {
        XCTAssertEqual(description(502, "Bad\n   gateway\n"), "HTTP 502: Bad gateway")
        XCTAssertEqual(description(500, " \n"), "HTTP 500")
    }

    private func description(_ status: Int, _ body: String) -> String? {
        PoolClientError.httpStatus(status, body).errorDescription
    }
}
