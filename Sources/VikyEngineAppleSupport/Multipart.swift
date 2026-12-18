import Foundation

/// `multipart/form-data` bodies for the cloud upload path, ported from viky-voice's `Multipart`.
package enum Multipart {

    /// Fields are emitted in array order and a name may repeat — the shape a `[String: String]`
    /// cannot express, and the shape three of the five wire descriptors need (Mistral's repeated
    /// `context_bias`, OpenAI's repeated `keywords[]` and `languages[]`).
    static func body(
        boundary: String, fields: [(name: String, value: String)], fileField: String, filename: String,
        mimeType: String, fileData: Data
    ) -> Data {
        var data = Data()
        func append(_ text: String) { data.append(Data(text.utf8)) }

        for (name, value) in fields {
            append("--\(boundary)\r\n")
            append("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n")
            append("\(sanitized(value))\r\n")
        }
        append("--\(boundary)\r\n")
        append("Content-Disposition: form-data; name=\"\(fileField)\"; filename=\"\(filename)\"\r\n")
        append("Content-Type: \(mimeType)\r\n\r\n")
        data.append(fileData)
        append("\r\n--\(boundary)--\r\n")
        return data
    }

    /// A full multipart POST: boundary, `Content-Type`, body, plus whatever auth headers the caller
    /// supplies. Auth is a caller-supplied header dictionary rather than a baked-in
    /// `Authorization: Bearer` so the header-style variants stay reachable — ElevenLabs' `xi-api-key`
    /// in Phase B, and Azure's `api-key` if a custom endpoint ever needs it (M9).
    package static func uploadRequest(
        url: URL, headers: [String: String], fields: [(name: String, value: String)], fileField: String,
        filename: String, mimeType: String, fileData: Data
    ) -> URLRequest {
        let boundary = "Boundary-\(UUID().uuidString)"
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        for (field, value) in headers { request.setValue(value, forHTTPHeaderField: field) }
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.httpBody = body(
            boundary: boundary, fields: fields, fileField: fileField, filename: filename, mimeType: mimeType,
            fileData: fileData)
        return request
    }

    /// Field values are single-line by construction here: a CR or LF inside one would be read as
    /// part-header framing by a strict parser, which is a body-injection shape, not a formatting
    /// nit. It also happens to be the one keyword character OpenAI rejects with a request-level
    /// 400 ("don't include a carriage return or a line feed"), so honoring it costs nothing.
    private static func sanitized(_ value: String) -> String {
        value.replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
    }
}
