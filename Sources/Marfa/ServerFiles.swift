import Foundation

extension Server {
    // The file is written in a temporary folder and moved to `destination` only once every byte has arrived (`size`,
    // where given, says how many) and `intact` accepts the last kilobyte, so a cut-off download leaves it as it was.
    package func download(
        _ path: String, query: [URLQueryItem], accepting mediaType: String, to destination: URL, timeout: Duration,
        size: Int64? = nil, intact: @Sendable (_ tail: Data) -> Bool
    ) async throws(MarfaError) -> Int64 {
        try await download(
            path, query: query, accepting: mediaType, to: destination, timeout: timeout, size: size, intact: intact
        ) { partial, written throws(MarfaError) in
            try partial.publish()
            return written
        }
    }

    // As above, but `settle` places the whole file, given its byte count: it publishes it to `destination` or keeps it
    // apart, and answers what the caller needs. A throw from `settle` discards the file.
    package func download<Outcome>(
        _ path: String, query: [URLQueryItem], accepting mediaType: String, to destination: URL, timeout: Duration,
        size: Int64? = nil, intact: @Sendable (_ tail: Data) -> Bool,
        settle: (PartialFile, Int64) async throws(MarfaError) -> Outcome
    ) async throws(MarfaError) -> Outcome {
        let partial = try PartialFile.beside(destination)
        do throws(MarfaError) {
            let written = try await authorized { (token: String) async throws(MarfaError) -> Int64 in
                try await self.stream(
                    path, query: query, mediaType: mediaType, token: token, timeout: timeout, into: partial,
                    intact: intact)
            }
            if let size, size != written {
                throw MarfaError.network(message: "\(origin) sent \(written) bytes of a file of \(size)")
            }
            return try await settle(partial, written)
        } catch {
            partial.discard()
            throw error
        }
    }

    // The body goes from `file` to the server without being read into memory.
    package func upload(
        _ method: String, _ path: String, headers: [String: String] = [:], mediaType: String, from file: URL,
        timeout: Duration
    ) async throws(MarfaError) -> Data {
        guard file.isFileURL, FileManager.default.isReadableFile(atPath: file.path) else {
            throw .io(message: "\(file.lastPathComponent) cannot be read, so nothing was sent")
        }
        return try await authorized { (token: String) async throws(MarfaError) -> Data in
            var request = try self.makeRequest(method, path, query: [], headers: headers, body: nil)
            request.setValue(mediaType, forHTTPHeaderField: "Content-Type")
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            let connection = Connection(base: self.signInSession, timeout: timeout)
            do {
                let (data, response) = try await connection.session.upload(for: request, fromFile: file)
                guard let response = response as? HTTPURLResponse else {
                    throw MarfaError.network(message: "\(self.origin) did not answer with http")
                }
                if let refused = await self.refused(
                    response, write: true, body: { String(decoding: data.prefix(64 * 1024), as: UTF8.self) })
                {
                    throw refused
                }
                return data
            } catch {
                throw connectionFailure(error, origin: self.origin)
                    ?? .network(message: "\(self.origin) could not be reached: \(error.localizedDescription)")
            }
        }
    }

    private func stream(
        _ path: String, query: [URLQueryItem], mediaType: String, token: String, timeout: Duration,
        into partial: PartialFile, intact: @Sendable (Data) -> Bool
    ) async throws(MarfaError) -> Int64 {
        var request = try makeRequest("GET", path, query: query, headers: [:], body: nil)
        request.setValue(mediaType, forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let connection = Connection(base: signInSession, timeout: timeout)
        let chunk = 64 * 1024
        var written: Int64 = 0
        var tail = Data()
        do {
            let (bytes, response) = try await connection.session.bytes(for: request)
            guard let response = response as? HTTPURLResponse else {
                throw MarfaError.network(message: "\(origin) did not answer with http")
            }
            var failure = Data()
            let ok = (200..<300).contains(response.statusCode)
            var pending = Data()
            pending.reserveCapacity(chunk)
            func flush() throws {
                guard !pending.isEmpty else { return }
                if ok {
                    try partial.write(pending)
                    written += Int64(pending.count)
                    tail = (tail + pending).suffix(1024)
                } else {
                    failure.append(pending)
                }
                pending.removeAll(keepingCapacity: true)
            }
            for try await byte in bytes {
                if !ok && failure.count + pending.count >= 64 * 1024 { break }
                pending.append(byte)
                if pending.count >= chunk { try flush() }
            }
            try flush()
            if let refused = await refused(response, write: false, body: { String(decoding: failure, as: UTF8.self) }) {
                throw refused
            }
            let expected = response.expectedContentLength
            if expected >= 0, response.value(forHTTPHeaderField: "Content-Encoding") == nil, expected != written {
                throw MarfaError.network(message: "\(origin) ended the download after \(written) of \(expected) bytes")
            }
            guard intact(tail) else {
                throw MarfaError.network(message: "\(origin) ended the download before the end of the file")
            }
            return written
        } catch let error as MarfaError {
            throw error
        } catch {
            throw connectionFailure(error, origin: origin)
                ?? .network(message: "\(origin) could not be reached: \(error.localizedDescription)")
        }
    }

    private func refused(_ response: HTTPURLResponse, write: Bool, body: () -> String) async -> MarfaError? {
        await Marfa.refusal(
            status: UInt16(clamping: response.statusCode),
            contract: response.value(forHTTPHeaderField: ContractHeader.name),
            declaredCode: response.value(forHTTPHeaderField: "X-Error-Code"),
            location: response.value(forHTTPHeaderField: "Location"),
            retryAfter: response.value(forHTTPHeaderField: "Retry-After"),
            date: response.value(forHTTPHeaderField: "Date"),
            challenge: response.value(forHTTPHeaderField: "WWW-Authenticate"),
            requestId: response.value(forHTTPHeaderField: "X-Request-ID"), origin: origin, write: write, body: body)
    }

    // The same renewal and confirmation a buffered call gets: one new token after a refused one, and one sign-in
    // after a challenge.
    private func authorized<Value: Sendable>(
        _ attempt: (String) async throws(MarfaError) -> Value
    ) async throws(MarfaError) -> Value {
        let mark = confirmationMark()
        let token = try currentToken()
        do {
            return try await renewing(token, attempt)
        } catch .confirmationRequired(let maxAge, let message, let answer) {
            let confirmed = try await confirmedToken(
                since: mark,
                challenge: .confirmationRequired(maxAgeSeconds: maxAge, message: message, server: answer))
            return try await renewing(confirmed, attempt)
        }
    }

    private func renewing<Value: Sendable>(
        _ token: String, _ attempt: (String) async throws(MarfaError) -> Value
    ) async throws(MarfaError) -> Value {
        do {
            return try await attempt(token)
        } catch let refused {
            guard case .unauthorized = refused, let renewed = try await renewedToken(refused: token) else {
                throw refused
            }
            return try await attempt(renewed)
        }
    }
}
