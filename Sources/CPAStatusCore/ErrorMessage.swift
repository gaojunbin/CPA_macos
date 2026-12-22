import Foundation

extension Error {
    /// The error as the interface shows it. The system describes network failures in the Mac's language,
    /// so they are described here in Chinese, the interface's only language.
    public var userMessage: String {
        if let error = self as? URLError { return networkMessage(error) }
        return localizedDescription
    }
}

private func networkMessage(_ error: URLError) -> String {
    switch error.code {
    case .notConnectedToInternet:
        return "未连接到网络。"
    case .cannotConnectToHost:
        return "无法连接到服务器。"
    case .cannotFindHost, .dnsLookupFailed:
        return "找不到服务器，请检查地址。"
    case .timedOut:
        return "连接服务器超时。"
    case .networkConnectionLost:
        return "与服务器的连接已中断。"
    case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate,
         .serverCertificateNotYetValid, .serverCertificateHasUnknownRoot, .clientCertificateRejected,
         .clientCertificateRequired, .appTransportSecurityRequiresSecureConnection:
        return "无法与服务器建立安全连接。"
    case .badURL, .unsupportedURL:
        return "地址无效。"
    case .badServerResponse, .cannotParseResponse, .cannotDecodeContentData, .cannotDecodeRawData,
         .zeroByteResource:
        return "服务器返回了无法识别的响应。"
    case .cancelled:
        return "请求已取消。"
    default:
        return "网络请求失败（错误码 \(error.code.rawValue)）。"
    }
}
