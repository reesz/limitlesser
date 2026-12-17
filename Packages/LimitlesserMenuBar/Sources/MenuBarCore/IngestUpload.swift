import Foundation

/// Builds the multipart POST /v1/ingest request that drops a local audio
/// file into the pipeline, attributed to a user. From localhost the server
/// treats the caller as admin, so `user_id` decides who owns the recording.
public enum IngestUpload {
    public static func multipartBody(
        fileName: String, fileData: Data, userID: Int?, languageHint: String, boundary: String
    ) -> Data {
        var body = Data()
        func field(_ name: String, _ value: String) {
            body.append(Data("--\(boundary)\r\n".utf8))
            body.append(Data("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".utf8))
            body.append(Data("\(value)\r\n".utf8))
        }
        if let userID {
            field("user_id", "\(userID)")
        }
        field("language_hint", languageHint)
        body.append(Data("--\(boundary)\r\n".utf8))
        body.append(
            Data(
                ("Content-Disposition: form-data; name=\"file\"; filename=\"\(fileName)\"\r\n"
                    + "Content-Type: application/octet-stream\r\n\r\n").utf8))
        body.append(fileData)
        body.append(Data("\r\n".utf8))
        body.append(Data("--\(boundary)--\r\n".utf8))
        return body
    }

    public static func request(
        base: URL, fileName: String, fileData: Data, userID: Int?, languageHint: String,
        boundary: String = "limitlesser-\(UUID().uuidString)"
    ) -> URLRequest {
        var req = URLRequest(url: ServerEndpoints.ingestURL(base: base))
        req.httpMethod = "POST"
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        req.httpBody = multipartBody(
            fileName: fileName, fileData: fileData, userID: userID, languageHint: languageHint,
            boundary: boundary)
        return req
    }
}
