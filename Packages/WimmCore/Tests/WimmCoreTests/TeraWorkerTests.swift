#if os(macOS)
import Darwin
import Foundation
import XCTest
@testable import WimmInfrastructure
import WimmTeraRuntime

final class TeraWorkerTests: XCTestCase {
    func testFrameRoundTripWithSamplesAndEmptyPayload() throws {
        var fds: [Int32] = [0, 0]
        XCTAssertEqual(pipe(&fds), 0)
        defer {
            close(fds[0])
            close(fds[1])
        }

        let req = TeraWorkerRequest(
            id: 7,
            op: .synthesize,
            modelDir: "/tmp/tera",
            text: "Привет, мир!",
            voice: "ru_f2",
            speed: 1.05,
            seed: 1234,
            outPath: nil,
            qos: .default
        )
        try TeraFrameIO.writeRequest(req, to: fds[1])
        let decodedReq = try TeraFrameIO.readRequest(from: fds[0])
        XCTAssertEqual(decodedReq, req)

        let samples: [Float] = [0.0, 0.25, -0.5, 1.0, -1.0]
        let resp = TeraWorkerResponse(
            id: 7,
            ok: true,
            loaded: true,
            sampleRate: 44_100,
            sampleCount: samples.count,
            audioSeconds: Double(samples.count) / 44_100.0,
            synthSeconds: 0.12,
            timings: TeraLoadTimings(totalSeconds: 0.6, ttsModelsSeconds: 0.55, accentorSeconds: 0.01, warmUpSeconds: 0.0)
        )
        try TeraFrameIO.writeResponse(resp, samples: samples, to: fds[1])
        let (decodedResp, decodedSamples) = try TeraFrameIO.readResponse(from: fds[0])
        XCTAssertEqual(decodedResp, resp)
        XCTAssertEqual(decodedSamples, samples)

        // Response with outPath (0-byte sample payload)
        let wavResp = TeraWorkerResponse(id: 8, ok: true, loaded: true, sampleRate: 44_100, sampleCount: 100)
        try TeraFrameIO.writeResponse(wavResp, samples: nil, to: fds[1])
        let (decodedWavResp, emptySamples) = try TeraFrameIO.readResponse(from: fds[0])
        XCTAssertEqual(decodedWavResp, wavResp)
        XCTAssertTrue(emptySamples.isEmpty)
    }

    func testLocateHelperRespectsOptOutAndTestIsolation() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tera-locate-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir.appendingPathComponent(".local/share/wimm"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let installed = dir.appendingPathComponent(".local/share/wimm/WimmTera")
        try "#!/bin/sh\nexit 0\n".write(to: installed, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: installed.path)

        let found = TeraWorkerClient.locateHelper(
            environment: [:],
            runningExecutable: nil,
            home: dir,
            isTestProcess: false
        )
        XCTAssertEqual(found?.standardizedFileURL, installed.standardizedFileURL)

        XCTAssertNil(TeraWorkerClient.locateHelper(
            environment: ["WIMM_TERA_IN_PROCESS": "1"],
            runningExecutable: nil,
            home: dir,
            isTestProcess: false
        ))

        XCTAssertNil(TeraWorkerClient.locateHelper(
            environment: [:],
            runningExecutable: nil,
            home: dir,
            isTestProcess: true
        ))

        let explicit = TeraWorkerClient.locateHelper(
            environment: ["WIMM_TERA_HELPER": installed.path],
            runningExecutable: nil,
            home: dir,
            isTestProcess: true
        )
        XCTAssertEqual(explicit?.standardizedFileURL, installed.standardizedFileURL)
    }

    func testWorkerClientPrepareSynthesizeCrashRecoveryAndUnload() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("tera-worker-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let crashFlag = dir.appendingPathComponent("crash_once")
        let helper = dir.appendingPathComponent("fake-tera")
        let script = """
        #!/usr/bin/env python3
        import json, os, struct, sys

        stdin = sys.stdin.buffer
        stdout = sys.stdout.buffer
        crash_flag = \(String(reflecting: crashFlag.path))

        def read_exact(n):
            buf = bytearray()
            while len(buf) < n:
                chunk = stdin.read(n - len(buf))
                if not chunk:
                    return None
                buf.extend(chunk)
            return bytes(buf)

        def write_resp(obj, samples=None):
            header = json.dumps(obj).encode('utf-8')
            payload = b'' if not samples else struct.pack('<' + 'f' * len(samples), *samples)
            stdout.write(struct.pack('<I', len(header)))
            stdout.write(header)
            stdout.write(struct.pack('<I', len(payload)))
            if payload:
                stdout.write(payload)
            stdout.flush()

        while True:
            raw_len = read_exact(4)
            if raw_len is None:
                break
            req_len = struct.unpack('<I', raw_len)[0]
            req = json.loads(read_exact(req_len).decode('utf-8'))
            op = req['op']
            if op == 'prepare':
                write_resp({
                    'id': req['id'],
                    'ok': True,
                    'loaded': True,
                    'sampleRate': 44100,
                    'timings': {
                        'totalSeconds': 0.5,
                        'ttsModelsSeconds': 0.48,
                        'accentorSeconds': 0.01,
                        'warmUpSeconds': 0.01,
                    },
                })
            elif op == 'synthesize':
                if os.path.exists(crash_flag):
                    os.unlink(crash_flag)
                    sys.exit(1)
                samples = [0.1, -0.2, 0.3, -0.4]
                write_resp({
                    'id': req['id'],
                    'ok': True,
                    'loaded': True,
                    'sampleRate': 44100,
                    'sampleCount': len(samples),
                    'audioSeconds': len(samples) / 44100.0,
                    'synthSeconds': 0.05,
                }, samples)
            elif op == 'unload':
                write_resp({'id': req['id'], 'ok': True, 'loaded': False})
        """
        try script.write(to: helper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: helper.path)

        let client = TeraWorkerClient(executableProvider: { helper })
        let timings = try await client.prepare(modelDirectory: dir, qos: .utility)
        XCTAssertEqual(timings?.totalSeconds, 0.5)
        let isLoaded = await client.isLoaded
        XCTAssertTrue(isLoaded)

        // Simulate helper crash on next synthesize; client must restart once and succeed.
        try "boom".write(to: crashFlag, atomically: true, encoding: .utf8)
        let reply = try await client.synthesize(
            text: "Проверка",
            voice: "ru_f2",
            speed: 1.05,
            seed: 1234,
            modelDirectory: dir
        )
        XCTAssertEqual(reply.samples.count, 4)
        XCTAssertEqual(reply.samples[0], 0.1, accuracy: 1e-5)
        XCTAssertEqual(reply.samples[3], -0.4, accuracy: 1e-5)

        await client.unload()
        let loadedAfterUnload = await client.isLoaded
        XCTAssertFalse(loadedAfterUnload)
    }

    func testWAVWriterProducesValidPCM16Header() throws {
        let wavURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("tera-wav-\(UUID().uuidString).wav")
        defer { try? FileManager.default.removeItem(at: wavURL) }

        try TeraWAVWriter.writeMonoPCM16(samples: [0.0, 1.5, -1.5, 0.5], sampleRate: 44_100, to: wavURL)
        let data = try Data(contentsOf: wavURL)
        XCTAssertEqual(data.count, 44 + 8)
        XCTAssertEqual(String(decoding: data[0..<4], as: UTF8.self), "RIFF")
        XCTAssertEqual(String(decoding: data[8..<12], as: UTF8.self), "WAVE")
    }
}
#endif
