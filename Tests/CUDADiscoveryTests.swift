// ToshLLM - run LLMs locally on Intel Macs with AMD GPUs
// Copyright (C) 2026 Engelbert Delgado <engeldlgado@gmail.com>
// SPDX-License-Identifier: GPL-3.0-or-later

import XCTest
@testable import ToshLLM

final class CUDADiscoveryTests: XCTestCase {
    // MARK: - list-cards parsing

    func testParsesListCardsOutput() {
        let output = """
        CARD  GPU    SOCKET               ID                PATH
        card0   GA102     /tmp/tinygpu-fw.sock  000000010000030a  IOService:/AppleACPIPlatformExpert/PCI0@0/AppleACPIPCI/P0P2@1/IOPCI2PCIBridge/P2P@2/TinyGPUCompat@0
        """
        let cards = TinyGPUParse.listCards(output)
        XCTAssertEqual(cards.count, 1)
        XCTAssertEqual(cards.first?.cardSlot, "card0")
        XCTAssertEqual(cards.first?.driverName, "GA102")
        XCTAssertEqual(cards.first?.socketPath, "/tmp/tinygpu-fw.sock")
        XCTAssertEqual(cards.first?.registryID, 0x10000030a)
        XCTAssertTrue(cards.first?.servicePath.hasPrefix("IOService:/") == true)
    }

    func testParsesMultipleCardsWithSocketSuffixes() {
        let output = """
        CARD  GPU    SOCKET               ID                PATH
        card0   GA102     /tmp/tinygpu-fw.sock  000000010000030a  IOService:/a
        card1   GA102     /tmp/tinygpu-fw.sock.1  000000010000040b  IOService:/b
        card2   AD102     /tmp/tinygpu-fw.sock.2  000000010000050c  IOService:/c
        """
        let cards = TinyGPUParse.listCards(output)
        XCTAssertEqual(cards.count, 3)
        XCTAssertEqual(cards.map(\.cardSlot), ["card0", "card1", "card2"])
        XCTAssertEqual(cards.map { TinyGPUParse.cardIndex($0.cardSlot) }, [0, 1, 2])
        XCTAssertEqual(cards.last?.socketPath, "/tmp/tinygpu-fw.sock.2")
    }

    func testSkipsHeaderAndMalformedLines() {
        let output = """
        CARD  GPU    SOCKET               ID                PATH
        card0   GA102     /tmp/tinygpu-fw.sock  notanid  IOService:/x
        junk line
        card1   GA102     /tmp/tinygpu-fw.sock.1  000000010000040b
        """
        let cards = TinyGPUParse.listCards(output)
        XCTAssertEqual(cards.count, 1)
        XCTAssertEqual(cards.first?.cardSlot, "card1")
        XCTAssertEqual(cards.first?.servicePath, "")
    }

    func testRegistryIDParsingAcceptsBothSpellings() {
        XCTAssertEqual(TinyGPUParse.parseRegistryID("000000010000030a"), 0x10000030a)
        XCTAssertEqual(TinyGPUParse.parseRegistryID("0x10000030a"), 0x10000030a)
        XCTAssertNil(TinyGPUParse.parseRegistryID("gg"))
        XCTAssertNil(TinyGPUParse.parseRegistryID(""))
    }

    // MARK: - Identity: CUDA ids never recycle Metal indices

    func testCUDAIDsLiveAboveTheMetalIndexSpace() {
        XCTAssertEqual(CUDAGPUIdentity.deviceID(forCardIndex: 0), 1000)
        XCTAssertEqual(CUDAGPUIdentity.deviceID(forCardIndex: 1), 1001)
        XCTAssertTrue(CUDAGPUIdentity.isCUDAID(1000))
        XCTAssertFalse(CUDAGPUIdentity.isCUDAID(2))
        XCTAssertFalse(CUDAGPUIdentity.isCUDAID(999))
    }

    func testFilteredIntelIndexIsNeverRecycledByACUDAID() {
        // An Intel iGPU sits at Metal index 1; a CUDA card must not reuse it.
        let metal = [
            GPUDevice(index: 0, name: "AMD Radeon RX Vega 64", vramMB: 8_180),
            GPUDevice(index: 1, name: "Intel(R) KBL Unknown", vramMB: 1_536, isIntegrated: true),
        ]
        let card = TinyGPUDiscoveredCard(cardIndex: 0, deviceID: 1000,
                                         name: "GeForce RTX 3090", vramMB: 24_270,
                                         socketPath: "/tmp/tinygpu-fw.sock",
                                         reportedArchitecture: "GA102 (sm_86)",
                                         telemetry: TinyGPUTelemetry())
        let merged = GPUCatalog.merged(metal: metal, cudaCards: [card])
        XCTAssertEqual(merged.map(\.index), [0, 1000])
        XCTAssertFalse(merged.contains { $0.index == 1 })
        XCTAssertTrue(merged.last?.isCUDA == true)
    }

    // MARK: - Intel iGPU exclusion

    func testIntelIGPUExclusionNeedsBothConditions() {
        XCTAssertTrue(GPUCatalog.isIntelIGPU(name: "Intel(R) KBL Unknown", isLowPower: true))
        XCTAssertTrue(GPUCatalog.isIntelIGPU(name: "intel uhd 630", isLowPower: true))
        // A non-low-power Intel device (e.g. a discrete Arc) is kept.
        XCTAssertFalse(GPUCatalog.isIntelIGPU(name: "Intel(R) Arc(TM) A770", isLowPower: false))
        // A low-power non-Intel device is kept.
        XCTAssertFalse(GPUCatalog.isIntelIGPU(name: "AMD Radeon RX Vega 64", isLowPower: true))
    }

    func testMetalFilterRunsAfterEnumerationAndKeepsRawIndices() {
        let enumerated = [
            GPUDevice(index: 0, name: "AMD Radeon RX Vega 64", vramMB: 8_180),
            GPUDevice(index: 1, name: "Intel(R) KBL Unknown", vramMB: 1_536, isIntegrated: true),
            GPUDevice(index: 2, name: "AMD Radeon PRO W6800X", vramMB: 32_752),
        ]
        let filtered = GPUCatalog.filteredMetal(enumerated)
        // Original Metal index values survive the filter: 0 and 2, not 0 and 1.
        XCTAssertEqual(filtered.map(\.index), [0, 2])
    }

    // MARK: - Model naming

    func testModelTableMapsVerifiedPCIIDsOnly() {
        XCTAssertEqual(TinyGPUModelTable.name(deviceID: 0x2204), "GeForce RTX 3090")
        // Unknown ids fall back to the driver's chip string rather than guessing.
        XCTAssertNil(TinyGPUModelTable.name(deviceID: 0x2205))
        XCTAssertNil(TinyGPUModelTable.name(deviceID: 0x9999))
    }

    func testFallbackNameIsDriverChipString() {
        let card = TinyGPUDiscoveredCard(cardIndex: 1, deviceID: 1001,
                                         name: "GA102", vramMB: 0,
                                         socketPath: "/tmp/tinygpu-fw.sock.1",
                                         reportedArchitecture: "GA102 (sm_86)",
                                         telemetry: TinyGPUTelemetry())
        let device = GPUCatalog.cudaDevice(from: card)
        XCTAssertEqual(device.name, "GA102")
        XCTAssertEqual(device.vramMB, 0) // unknown VRAM stays unknown, not zero-filled
        XCTAssertEqual(device.backend, .cuda)
        XCTAssertEqual(device.firmwareSocketPath, "/tmp/tinygpu-fw.sock.1")
        XCTAssertEqual(device.reportedArchitecture, "GA102 (sm_86)")
    }

    // MARK: - Merged catalog

    func testMergedCatalogKeepsBackendMetadata() {
        let metal = [GPUDevice(index: 0, name: "AMD Radeon RX Vega 64", vramMB: 8_180)]
        let card = TinyGPUDiscoveredCard(cardIndex: 0, deviceID: 1000,
                                         name: "GeForce RTX 3090", vramMB: 24_270,
                                         socketPath: "/tmp/tinygpu-fw.sock",
                                         reportedArchitecture: "GA102 (sm_86)",
                                         telemetry: TinyGPUTelemetry(totalBytes: 25_448_939_520,
                                                                     usedBytes: 25_206_980_608))
        let merged = GPUCatalog.merged(metal: metal, cudaCards: [card])
        XCTAssertEqual(merged.count, 2)
        XCTAssertTrue(merged[0].isMetalDevice)
        XCTAssertNil(merged[0].firmwareSocketPath)
        XCTAssertTrue(merged[1].isCUDA)
        XCTAssertEqual(merged[1].vramGB, 24)
        let ids = Set(merged.map(\.id))
        XCTAssertEqual(ids.count, merged.count) // stable, non-colliding identities
    }
}