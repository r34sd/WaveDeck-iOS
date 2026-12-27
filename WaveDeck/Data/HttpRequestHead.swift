import Foundation

/// The first part of a web request, as far as Wi-Fi transfer needs it.
struct HttpRequestHead: Equatable {
    var method: String
    var path: String
    var query: [String: String]
    var headers: [String: String]

    var contentLength: Int64? { headers["content-length"].flatMap { Int64($0) }.flatMap { $0 >= 0 ? $0 : nil } }

    /// Nil when the text isn't a request.
    init?(_ data: Data) {
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        let lines = text.components(separatedBy: "\r\n")
        let start = lines[0].split(separator: " ")
        guard start.count == 3, start[2].hasPrefix("HTTP/1."), start[1].hasPrefix("/"),
              let url = URLComponents(string: "http://phone" + start[1]) else { return nil }
        method = String(start[0])
        path = url.path
        query = [:]
        for item in url.queryItems ?? [] { query[item.name] = item.value ?? "" }
        headers = [:]
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
    }

    /// A name that is safe to use for a file, whatever the sender wrote.
    static func safeFileName(_ name: String) -> String? {
        let last = name.components(separatedBy: CharacterSet(charactersIn: "/\\")).last ?? ""
        let clean = last.components(separatedBy: .controlCharacters).joined().trimmingCharacters(in: .whitespaces)
        guard !clean.hasPrefix("."), let dot = clean.lastIndex(of: "."), clean.index(after: dot) != clean.endIndex else { return nil }
        let ending = clean[dot...]
        guard ending.count <= 8 else { return nil }
        return String(clean[..<dot].prefix(60)) + String(ending)
    }
}
