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
}
