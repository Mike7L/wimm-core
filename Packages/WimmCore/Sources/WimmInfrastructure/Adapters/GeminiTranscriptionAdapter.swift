import Foundation
import WimmDomain
#if canImport(AVFoundation)
@preconcurrency import AVFoundation
import AudioToolbox
#endif

/// A recording's transcript from Gemini. The core says what is asked and what the answer means; the key,
/// the upload and the connection are here.
public struct GeminiTranscriptionAdapter: Sendable {
    /// What the model made of the recording.
    public struct Transcript: Decodable, Sendable {
        public let text: String
        /// The model said that nobody speaks. The text is empty then.
        public let is_silence: Bool
        public let agent_recommendation: String?
        public let agent_reason: String?
        /// The whole answer.
        let said: String
        /// Token counters under the names of the event log.
        let usage: [String: String]
    }

    private let apiKey: String
    private let modelName: String
    private let session: URLSession

    /// `body` is cut where the recording's base64 goes, or whole for one that is uploaded. A file that is
    /// too large to go along has none, but `upload`.
    private struct Question: Decodable {
        let prompt: String
        let mime: String
        let upload: Bool?
        let body: [String]?
    }

    private struct Answer: Decodable {
        private enum Key: CodingKey { case failed }
        /// `empty` or `unreadable`.
        let failed: String?
        let transcript: Transcript?

        init(from decoder: Decoder) throws {
            failed = try decoder.container(keyedBy: Key.self).decodeIfPresent(String.self, forKey: .failed)
            transcript = failed == nil ? try Transcript(from: decoder) : nil
        }
    }

    private struct UploadedFile: Decodable {
        let name: String
        let uri: String
        let mimeType: String
        let state: String?
    }

    private struct UploadResponse: Decodable {
        let file: UploadedFile
    }

    /// Shared session re-used across ad-hoc adapter instances.
    /// Callers that need testability should inject their own session via init.
    public static let defaultSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 600
        config.timeoutIntervalForResource = 1_800
        return URLSession(configuration: config)
    }()

    public init(
        apiKey: String,
        modelName: String,
        session: URLSession = GeminiTranscriptionAdapter.defaultSession
    ) {
        self.apiKey = apiKey
        self.modelName = modelName
        self.session = session
    }

    public func transcribeFile(at fileURL: URL) async throws -> Transcript {
        try PrivateMode.refuseCloudAudio(provider: "gemini")
        guard let core = RustCore.current else { throw NoteReadError(code: "no_core") }
        // Direct adapter callers may pass an original recording, while the app-level
        // transcription service passes an already prepared _micro tier. Never
        // derive from the latter: doing so creates redundant _micro_mini files.
        let uploadURL = await Self.preparedUploadURL(for: fileURL)
        let fileData = try Data(contentsOf: uploadURL)
        let audioSeconds = await RecordedDuration.fileSeconds(of: uploadURL)
        // A freshly encoded copy lands in the temp dir and is throwaway once read;
        // a reused _micro sidecar or the input itself must survive.
        let tmpDir = FileManager.default.temporaryDirectory.standardizedFileURL.path
        if uploadURL != fileURL, uploadURL.standardizedFileURL.path.hasPrefix(tmpDir) {
            try? FileManager.default.removeItem(at: uploadURL)
        }
        var sound: [String: Any] = [
            "extension": uploadURL.pathExtension, "bytes": fileData.count, "inline_limit": TranscriptionCfg.inlineDataMaxBytes,
        ]
        func ask() throws -> Question {
            // Its own error: callers tell private mode from a core that failed.
            try PrivateMode.refuseCloudAudio(provider: "gemini")
            sound["private"] = PrivateMode.isEnabled
            return try core.call("transcript_request", object: sound)
        }
        let question = try ask()

        // Cost accounting: this path talks to the API directly, so it has to open
        // and close its own log pair — nothing upstream does it. Audio is the most
        // expensive modality in the product, so an unlogged call here is the
        // biggest possible blind spot.
        let cost = TranscriptionCostLog(
            model: modelName,
            noteFile: fileURL.lastPathComponent,
            audioSeconds: audioSeconds,
            uploadBytes: fileData.count,
            uploadMode: question.upload == true ? "files_api" : "inline",
            prompt: question.prompt
        )

        do {
            let transcript: Transcript
            if question.upload == true {
                let uploaded = try await uploadFile(
                    data: fileData,
                    fileName: uploadURL.lastPathComponent,
                    mimeType: question.mime
                )
                do {
                    let active = try await waitUntilActive(uploaded)
                    sound["uploaded"] = ["uri": active.uri, "mime": active.mimeType]
                    transcript = try await generateContent(try ask(), sound: nil, core: core)
                    await LLMTransport.deleteUploadedGeminiFile(named: uploaded.name, key: apiKey, session: session)
                } catch {
                    await LLMTransport.deleteUploadedGeminiFile(named: uploaded.name, key: apiKey, session: session)
                    throw error
                }
            } else {
                transcript = try await generateContent(question, sound: fileData, core: core)
            }
            cost.finish(text: transcript.said, usage: transcript.usage)
            return transcript
        } catch {
            cost.fail(error)
            throw error
        }
    }

    /// `sound` goes along with the question; nil when it is at Google already.
    private func generateContent(_ question: Question, sound: Data?, core: RustCore) async throws -> Transcript {
        guard let body = question.body else { throw NoteReadError(code: "bad_reply") }
        guard let url = URL(string:
            "https://generativelanguage.googleapis.com/v1beta/models/\(modelName):generateContent")
        else { throw adapterError(code: -1, message: "Invalid API URL") }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        request.httpBody = Data(body.joined(separator: sound?.base64EncodedString() ?? "").utf8)

        let (data, response) = try await send(request)
        try validate(response: response, data: data, operation: "generateContent")

        let answer: Answer = try core.call("transcript_reply", object: ["body": String(decoding: data, as: UTF8.self)])
        if let transcript = answer.transcript { return transcript }
        guard answer.failed == "empty" else { throw CocoaError(.coderReadCorrupt) }
        throw NSError(
            domain: ErrorDomain.noText,
            code: 0,
            userInfo: [NSLocalizedDescriptionKey: "Gemini returned an empty transcription"]
        )
    }

    private func uploadFile(data: Data, fileName: String, mimeType: String) async throws -> UploadedFile {
        guard let startURL = URL(string: "https://generativelanguage.googleapis.com/upload/v1beta/files") else {
            throw adapterError(code: -1, message: "Invalid Files API URL")
        }

        var start = URLRequest(url: startURL)
        start.httpMethod = "POST"
        start.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
        start.setValue("resumable", forHTTPHeaderField: "X-Goog-Upload-Protocol")
        start.setValue("start", forHTTPHeaderField: "X-Goog-Upload-Command")
        start.setValue(String(data.count), forHTTPHeaderField: "X-Goog-Upload-Header-Content-Length")
        start.setValue(mimeType, forHTTPHeaderField: "X-Goog-Upload-Header-Content-Type")
        start.setValue("application/json", forHTTPHeaderField: "Content-Type")
        start.httpBody = try JSONSerialization.data(withJSONObject: ["file": ["display_name": fileName]])

        let (startData, startResponse) = try await send(start)
        try validate(response: startResponse, data: startData, operation: "Files API start")
        guard let http = startResponse as? HTTPURLResponse,
              let uploadURLString = http.value(forHTTPHeaderField: "X-Goog-Upload-URL"),
              let uploadURL = URL(string: uploadURLString)
        else { throw adapterError(code: -2, message: "Files API did not return an upload URL") }

        var upload = URLRequest(url: uploadURL)
        upload.httpMethod = "POST"
        upload.setValue(String(data.count), forHTTPHeaderField: "Content-Length")
        upload.setValue("0", forHTTPHeaderField: "X-Goog-Upload-Offset")
        upload.setValue("upload, finalize", forHTTPHeaderField: "X-Goog-Upload-Command")
        upload.httpBody = data

        let (uploadData, uploadResponse) = try await send(upload)
        try validate(response: uploadResponse, data: uploadData, operation: "Files API upload")
        return try JSONDecoder().decode(UploadResponse.self, from: uploadData).file
    }

    private func waitUntilActive(_ uploaded: UploadedFile) async throws -> UploadedFile {
        var file = uploaded
        for _ in 0..<120 {
            switch file.state?.uppercased() {
            case nil, "ACTIVE": return file
            case "FAILED": throw adapterError(code: -3, message: "Gemini failed to process uploaded audio")
            default: break
            }
            try await Task.sleep(for: .milliseconds(500))
            guard let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/\(file.name)") else {
                throw adapterError(code: -1, message: "Invalid uploaded-file URL")
            }
            var request = URLRequest(url: url)
            request.setValue(apiKey, forHTTPHeaderField: "x-goog-api-key")
            let (data, response) = try await send(request)
            try validate(response: response, data: data, operation: "Files API status")
            file = try JSONDecoder().decode(UploadedFile.self, from: data)
        }
        throw adapterError(code: -4, message: "Timed out waiting for Gemini to process uploaded audio")
    }

    private func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
        try PrivateMode.refuseCloudAudio(provider: "gemini")
        return try await LLMTransport.send(request, provider: "gemini", session: session)
    }

    private func validate(response: URLResponse, data: Data, operation: String) throws {
        guard let http = response as? HTTPURLResponse else {
            throw adapterError(code: -5, message: "\(operation) returned a non-HTTP response")
        }
        guard (200..<300).contains(http.statusCode) else {
            let body = String(data: data, encoding: .utf8) ?? "Unknown"
            throw adapterError(code: http.statusCode, message: "\(operation) error: \(body)")
        }
    }

    private func adapterError(code: Int, message: String) -> NSError {
        NSError(domain: "GeminiTranscriptionAdapter", code: code,
                userInfo: [NSLocalizedDescriptionKey: message])
    }

    // MARK: - Helpers

    /// Returns the file to upload: derived files (a legacy `_micro`, or the app
    /// layer's throwaway `MicroAudio` copy) pass through untouched; an original is
    /// downsampled (16 kHz, mono, 12 kbps AAC) into a THROWAWAY temp file — never a
    /// persistent sidecar. Falls back to the original URL if encoding is unavailable
    /// or fails.
    static func preparedUploadURL(for fileURL: URL) async -> URL {
        if FileStore.isDerivedAudioFile(fileURL) { return fileURL }
#if canImport(AVFoundation)
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString)
            .appendingPathExtension("m4a")
        do { return try await reencodeToMini(source: fileURL, destination: tmp) } catch {}
#endif
        return fileURL
    }

#if canImport(AVFoundation)
    /// Re-encodes audio to 16 kHz, mono, 12 kbps AAC and writes to `destination`.
    private static func reencodeToMini(source: URL, destination: URL) async throws -> URL {
        let asset = AVURLAsset(url: source)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else { return source }

        let pcmSettings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatLinearPCM),
            AVSampleRateKey: 16_000,
            AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsNonInterleaved: false,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
        ]
        let aacSettings: [String: Any] = [
            AVFormatIDKey: Int(kAudioFormatMPEG4AAC),
            AVSampleRateKey: 16_000,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 12_000,
        ]

        let reader = try AVAssetReader(asset: asset)
        let readerOutput = AVAssetReaderTrackOutput(track: track, outputSettings: pcmSettings)
        reader.add(readerOutput)

        let tmpURL = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString + ".m4a")
        let writer = try AVAssetWriter(outputURL: tmpURL, fileType: .m4a)
        let writerInput = AVAssetWriterInput(mediaType: .audio, outputSettings: aacSettings)
        writer.add(writerInput)

        writer.startWriting()
        writer.startSession(atSourceTime: .zero)
        guard reader.startReading() else {
            throw NSError(domain: "GeminiTranscriptionAdapter", code: -3,
                          userInfo: [NSLocalizedDescriptionKey: "AVAssetReader failed to start"])
        }

        let encoding = MiniEncoding(reader: reader, output: readerOutput, writer: writer, input: writerInput)
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let queue = DispatchQueue(label: "wimm.mini.encode")
            encoding.input.requestMediaDataWhenReady(on: queue) {
                while encoding.input.isReadyForMoreMediaData {
                    if let sample = encoding.output.copyNextSampleBuffer() {
                        encoding.input.append(sample)
                    } else {
                        encoding.input.markAsFinished()
                        encoding.writer.finishWriting {
                            if let err = encoding.writer.error { cont.resume(throwing: err) }
                            else { cont.resume() }
                        }
                        return
                    }
                }
            }
        }

        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: tmpURL, to: destination)
        return destination
    }

    // After setup, only the serial encoding queue uses these objects.
    // The completion reads writer.error after the writer finishes.
    private struct MiniEncoding: @unchecked Sendable {
        let reader: AVAssetReader // Keeps the reader alive through completion.
        let output: AVAssetReaderTrackOutput
        let writer: AVAssetWriter
        let input: AVAssetWriterInput
    }
#endif
}
