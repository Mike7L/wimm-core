#if os(macOS)
import Darwin
import Foundation
import XCTest
@testable import WimmInfrastructure
import WimmParakeetRuntime

final class ParakeetWorkerTests: XCTestCase {
    func testFrameRoundTripWithSamplesAndResponse() throws {
        var fds: [Int32] = [0, 0]
        XCTAssertEqual(pipe(&fds), 0)
        defer {
            close(fds[0])
            close(fds[1])
        }

        let samples: [Float] = [0.0, -0.5, 0.25, 1.0, -1.0, 0.125]
        let req = ParakeetWorkerRequest(
            id: 42,
            op: .samples,
            variant: "ultra",
            language: "ru",
            qos: .default,
            sampleCount: samples.count)
        try ParakeetFrameIO.writeRequest(req, samples: samples, to: fds[1])
        let (decodedReq, decodedSamples) = try ParakeetFrameIO.readRequest(from: fds[0])
        XCTAssertEqual(decodedReq, req)
        XCTAssertEqual(decodedSamples, samples)

        let resp = ParakeetWorkerResponse(
            id: 42,
            ok: true,
            loaded: true,
            text: "Привет мир",
            confidence: 0.94,
            audioSeconds: 1.5,
            processingTime: 0.08,
            tokens: [
                ParakeetWorkerToken(token: "▁Привет", startTime: 0.1, endTime: 0.5, confidence: 0.95),
                ParakeetWorkerToken(token: "▁мир", startTime: 0.6, endTime: 1.0, confidence: 0.93),
            ],
            timings: ParakeetLoadTimings(totalSeconds: 0.5, filesSeconds: 0.02, compileAndLoadSeconds: 0.46, managerSeconds: 0.02))
        try ParakeetFrameIO.writeResponse(resp, to: fds[1])
        let decodedResp = try ParakeetFrameIO.readResponse(from: fds[0])
        XCTAssertEqual(decodedResp, resp)
    }

    func testLocateHelperRespectsOptOutAndTestIsolation() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("parakeet-locate-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir.appendingPathComponent(".local/share/wimm"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let installed = dir.appendingPathComponent(".local/share/wimm/WimmParakeet")
        try "#!/bin/sh\nexit 0\n".write(to: installed, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: installed.path)

        // Normal macOS process finds ~/.local/share/wimm/WimmParakeet.
        let found = ParakeetWorkerClient.locateHelper(
            environment: [:],
            runningExecutable: nil,
            home: dir,
            isTestProcess: false)
        XCTAssertEqual(found?.standardizedFileURL, installed.standardizedFileURL)

        // Explicit opt-out forces in-process execution.
        XCTAssertNil(ParakeetWorkerClient.locateHelper(
            environment: ["WIMM_PARAKEET_IN_PROCESS": "1"],
            runningExecutable: nil,
            home: dir,
            isTestProcess: false))

        // Test processes stay isolated unless WIMM_PARAKEET_HELPER is set explicitly.
        XCTAssertNil(ParakeetWorkerClient.locateHelper(
            environment: [:],
            runningExecutable: nil,
            home: dir,
            isTestProcess: true))

        let explicit = ParakeetWorkerClient.locateHelper(
            environment: ["WIMM_PARAKEET_HELPER": installed.path],
            runningExecutable: nil,
            home: dir,
            isTestProcess: true)
        XCTAssertEqual(explicit?.standardizedFileURL, installed.standardizedFileURL)
    }

    func testWorkerClientPreloadTranscribeCrashRecoveryAndUnload() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("parakeet-worker-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let crashFlag = dir.appendingPathComponent("crash_once")
        let helper = dir.appendingPathComponent("fake-parakeet")
        let script = """
        #!/usr/bin/env python3
        import json, os, struct, sys

        stdin = sys.stdin.buffer
        stdout = sys.stdout.buffer
        crash_flag = \(String(reflecting: crashFlag.path))

        def read_exact(n):
            buf = b""
            while len(buf) < n:
                chunk = stdin.read(n - len(buf))
                if not chunk:
                    return None
                buf += chunk
            return buf

        def send(obj):
            data = json.dumps(obj).encode("utf-8")
            stdout.write(struct.pack("<I", len(data)) + data)
            stdout.flush()

        while True:
            raw_len = read_exact(4)
            if raw_len is None:
                break
            hlen = struct.unpack("<I", raw_len)[0]
            header = json.loads(read_exact(hlen).decode("utf-8"))
            plen = struct.unpack("<I", read_exact(4))[0]
            payload = read_exact(plen) if plen else b""
            op = header["op"]
            rid = header["id"]

            if op == "file" and os.path.exists(crash_flag):
                os.unlink(crash_flag)
                sys.exit(1)

            if op == "preload":
                send({
                    "id": rid,
                    "ok": True,
                    "loaded": True,
                    "timings": {"totalSeconds": 0.45, "filesSeconds": 0.01, "compileAndLoadSeconds": 0.42, "managerSeconds": 0.02}
                })
            elif op == "file":
                send({
                    "id": rid,
                    "ok": True,
                    "loaded": True,
                    "text": "Тест файла " + os.path.basename(header["path"]),
                    "confidence": 0.96,
                    "audioSeconds": 3.5,
                    "processingTime": 0.07,
                    "tokens": [
                        {"token": "▁Тест", "startTime": 0.1, "endTime": 0.4, "confidence": 0.98},
                        {"token": "▁файла", "startTime": 0.5, "endTime": 0.9, "confidence": 0.94}
                    ]
                })
            elif op == "samples":
                floats = struct.unpack(f"<{len(payload)//4}f", payload) if payload else ()
                send({
                    "id": rid,
                    "ok": True,
                    "loaded": True,
                    "text": f"samples={len(floats)} sum={sum(floats):.2f}",
                    "confidence": 0.91,
                    "audioSeconds": len(floats) / 16000.0,
                    "processingTime": 0.03,
                    "tokens": []
                })
            elif op == "unload":
                send({"id": rid, "ok": True, "loaded": False})
            else:
                send({"id": rid, "ok": False, "error": f"unknown op {op}"})
        """
        try script.write(to: helper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helper.path)

        let client = ParakeetWorkerClient(executableProvider: { helper })
        defer { Task { await client.shutdown() } }

        let beforeLoaded = await client.isLoaded("ultra")
        XCTAssertFalse(beforeLoaded)

        let timings = try await client.preload(variant: "ultra", onlyIfInstalled: true, qos: .utility)
        XCTAssertEqual(timings?.totalSeconds, 0.45)
        let afterPreload = await client.isLoaded("ultra")
        XCTAssertTrue(afterPreload)

        // Samples round-trip verifies exact Float32 payload transfer.
        let sampleReply = try await client.transcribeSamples(
            [0.25, 0.5, 0.75, 1.0],
            variant: "ultra",
            language: "ru",
            qos: .default)
        XCTAssertEqual(sampleReply.transcript.text, "samples=4 sum=2.50")

        // Simulate an unexpected helper crash on the next file call; client must restart and succeed.
        try "1".write(to: crashFlag, atomically: true, encoding: .utf8)
        let fileReply = try await client.transcribeFile(
            at: URL(fileURLWithPath: "/tmp/note_demo.aac"),
            variant: "ultra",
            language: "Auto",
            qos: .utility)
        XCTAssertEqual(fileReply.transcript.text, "Тест файла note_demo.aac")
        XCTAssertEqual(fileReply.transcript.timedWords.map(\.text), ["Тест", "файла"])
        XCTAssertEqual(fileReply.processingTime, 0.07, accuracy: 0.001)

        // Unloading terminates the helper and marks the variant unloaded.
        await client.unload("ultra")
        let afterUnload = await client.isLoaded("ultra")
        XCTAssertFalse(afterUnload)
    }
}
#endif
