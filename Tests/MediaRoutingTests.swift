import XCTest
@testable import ToshLLM

final class MediaRoutingTests: XCTestCase {
    private var tempDirs: [URL] = []

    override func tearDown() {
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        super.tearDown()
    }

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("ToshLLM-MediaRoutingTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    @discardableResult
    private func makeExecutable(at url: URL) throws -> String {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: url.path, contents: Data("#!/bin/sh\nexit 0\n".utf8))
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        return url.path
    }

    func testMCOnlyBundleResolvesBothBackends() throws {
        let resources = try makeTempDir()
        let emptyCwd = try makeTempDir()
        let sd = try makeExecutable(at: resources.appendingPathComponent("bin-image-mc/sd-cli"))
        let wcli = try makeExecutable(at: resources.appendingPathComponent("bin-audio-mc/whisper-cli"))
        let wsrv = try makeExecutable(at: resources.appendingPathComponent("bin-audio-mc/whisper-server"))

        XCTAssertEqual(
            CUDAJobRouting.mediaBinary("sd-cli", backend: .metal, resourcePath: resources.path, environment: [:], currentDirectoryPath: emptyCwd.path),
            sd
        )
        XCTAssertEqual(
            CUDAJobRouting.mediaBinary("sd-cli", backend: .cuda, resourcePath: resources.path, environment: [:], currentDirectoryPath: emptyCwd.path),
            sd
        )
        XCTAssertEqual(
            CUDAJobRouting.mediaBinary("whisper-cli", backend: .metal, resourcePath: resources.path, environment: [:], currentDirectoryPath: emptyCwd.path),
            wcli
        )
        XCTAssertEqual(
            CUDAJobRouting.mediaBinary("whisper-cli", backend: .cuda, resourcePath: resources.path, environment: [:], currentDirectoryPath: emptyCwd.path),
            wcli
        )
        XCTAssertEqual(
            CUDAJobRouting.mediaBinary("whisper-server", backend: .metal, resourcePath: resources.path, environment: [:], currentDirectoryPath: emptyCwd.path),
            wsrv
        )
        XCTAssertEqual(
            CUDAJobRouting.mediaBinary("whisper-server", backend: .cuda, resourcePath: resources.path, environment: [:], currentDirectoryPath: emptyCwd.path),
            wsrv
        )
    }

    func testLegacyNonCUDABundleResolvesMetalOnly() throws {
        let resources = try makeTempDir()
        let emptyCwd = try makeTempDir()
        let sd = try makeExecutable(at: resources.appendingPathComponent("bin-image/sd-cli"))
        let wcli = try makeExecutable(at: resources.appendingPathComponent("bin-audio/whisper-cli"))
        let wsrv = try makeExecutable(at: resources.appendingPathComponent("bin-audio/whisper-server"))

        XCTAssertEqual(
            CUDAJobRouting.mediaBinary("sd-cli", backend: .metal, resourcePath: resources.path, environment: [:], currentDirectoryPath: emptyCwd.path),
            sd
        )
        XCTAssertEqual(
            CUDAJobRouting.mediaBinary("whisper-cli", backend: .metal, resourcePath: resources.path, environment: [:], currentDirectoryPath: emptyCwd.path),
            wcli
        )
        XCTAssertEqual(
            CUDAJobRouting.mediaBinary("whisper-server", backend: .metal, resourcePath: resources.path, environment: [:], currentDirectoryPath: emptyCwd.path),
            wsrv
        )

        XCTAssertNil(
            CUDAJobRouting.mediaBinary("sd-cli", backend: .cuda, resourcePath: resources.path, environment: [:], currentDirectoryPath: emptyCwd.path)
        )
        XCTAssertNil(
            CUDAJobRouting.mediaBinary("whisper-cli", backend: .cuda, resourcePath: resources.path, environment: [:], currentDirectoryPath: emptyCwd.path)
        )
        XCTAssertNil(
            CUDAJobRouting.mediaBinary("whisper-server", backend: .cuda, resourcePath: resources.path, environment: [:], currentDirectoryPath: emptyCwd.path)
        )
    }

    func testCUDAEnvOverridesApplyToCUDAOnly() throws {
        let resources = try makeTempDir()
        let emptyCwd = try makeTempDir()
        let overrides = try makeTempDir()
        let bundledSD = try makeExecutable(at: resources.appendingPathComponent("bin-image-mc/sd-cli"))
        let overrideSD = try makeExecutable(at: overrides.appendingPathComponent("custom-sd-cli"))
        let env = ["TOSH_CUDA_SD_CLI": overrideSD]

        XCTAssertEqual(
            CUDAJobRouting.mediaBinary("sd-cli", backend: .cuda, resourcePath: resources.path, environment: env, currentDirectoryPath: emptyCwd.path),
            overrideSD
        )
        XCTAssertEqual(
            CUDAJobRouting.mediaBinary("sd-cli", backend: .metal, resourcePath: resources.path, environment: env, currentDirectoryPath: emptyCwd.path),
            bundledSD
        )
    }
}
