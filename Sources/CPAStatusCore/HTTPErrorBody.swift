import Foundation

/// The reason an HTTP error body gives, on one line. APIs answer with JSON such as
/// `{"error": {"type": "rate_limit_error", "message": "Rate limited."}}`, often pretty-printed,
/// so its message is taken when there is one; any other body keeps its text with whitespace collapsed.
func errorBodySummary(_ body: String) -> String {
    jsonErrorReason(body) ?? collapsingWhitespace(body)
}

private func jsonErrorReason(_ body: String) -> String? {
    guard let data = body.data(using: .utf8),
          let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
    let nested = object["error"] as? [String: Any] ?? object["detail"] as? [String: Any] ?? [:]
    return text(nested, "message") ?? text(object, "message") ?? text(object, "error_description")
        ?? text(object, "detail") ?? text(object, "error") ?? text(nested, "type") ?? text(nested, "status")
}

private func text(_ object: [String: Any], _ key: String) -> String? {
    guard let value = object[key] as? String else { return nil }
    let line = collapsingWhitespace(value)
    return line.isEmpty ? nil : line
}

private func collapsingWhitespace(_ text: String) -> String {
    text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
}
