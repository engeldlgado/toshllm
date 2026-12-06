// ToshLLM - run LLMs locally on Intel Macs with AMD GPUs
// Copyright (C) 2026 Engelbert Delgado <engeldlgado@gmail.com>
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import IOKit

// MARK: - Backends

/// Which stack a catalog entry came from. Metal indices are the raw positions in
/// `MTLCopyAllDevices()` (the order the patched engine backend maps); CUDA cards
/// live in a separate id space so neither recycles the other's numbers.
enum GPUBackend: String, Codable, Sendable {
    case metal
    case cuda
}

/// CUDA device ids start at this base and add the firmware's `cardN` index, so
/// they can never collide with (or recycle the slot of) a Metal index, including
/// an index that belonged to a filtered-out Intel iGPU.
enum CUDAGPUIdentity {
    static let idBase = 1000

    static func deviceID(forCardIndex cardIndex: Int) -> Int { idBase + cardIndex }
    static func isCUDAID(_ id: Int) -> Bool { id >= idBase }
}

// MARK: - `tinygpu-fw-server --list-cards` parsing

/// One line of `tinygpu-fw-server --list-cards`:
/// `card0   GA102     /tmp/tinygpu-fw.sock  000000010000030a  IOService:/...`
struct TinyGPUListCard {
    let cardSlot: String      // "card0"
    let driverName: String    // "GA102"
    let socketPath: String    // "/tmp/tinygpu-fw.sock"
    let registryID: UInt64    // 0x10000030a
    let servicePath: String   // "IOService:/..." (may be empty on malformed lines)
}

enum TinyGPUParse {
    /// Parses the whole `--list-cards` output. The header row (`CARD GPU ...`)
    /// and anything that doesn't carry a hex registry id is skipped, so a newer
    /// firmware printing extra columns can't crash the catalog.
    static func listCards(_ output: String) -> [TinyGPUListCard] {
        output.split(whereSeparator: \.isNewline).compactMap { line in
            let fields = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard fields.count >= 4, !line.hasPrefix("CARD") else { return nil }
            guard let registryID = parseRegistryID(String(fields[3])) else { return nil }
            return TinyGPUListCard(cardSlot: String(fields[0]),
                                   driverName: String(fields[1]),
                                   socketPath: String(fields[2]),
                                   registryID: registryID,
                                   servicePath: fields.count > 4
                                       ? fields[4...].map(String.init).joined(separator: " ")
                                       : "")
        }
    }

    /// Accepts both the zero-padded firmware form (`000000010000030a`) and the
    /// `0x10000030a` spelling ioreg uses.
    static func parseRegistryID(_ text: String) -> UInt64? {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        let hex = trimmed.hasPrefix("0x") || trimmed.hasPrefix("0X")
            ? String(trimmed.dropFirst(2))
            : trimmed
        guard !hex.isEmpty else { return nil }
        return UInt64(hex, radix: 16)
    }

    /// The `N` of `cardN`; the catalog id is `1000 + N`. Parses the full
    /// suffix (so `card01x` is rejected, not silently read as `1`) and bounds
    /// the slot to `0..<256` so ids can never collide or overflow.
    static func cardIndex(_ slot: String) -> Int? {
        guard slot.hasPrefix("card") else { return nil }
        let suffix = slot.dropFirst(4)
        guard !suffix.isEmpty, suffix.allSatisfy(\.isNumber),
              let n = Int(suffix), (0..<256).contains(n)
        else { return nil }
        return n
    }
}

// MARK: - Model table

/// PCI device-id to marketing name. Only entries verified against the vendor
/// table map to a name: GA102 covers several RTX 30 cards, so an unmapped id
/// falls back to the driver's own chip string rather than guessing "RTX 3090".
enum TinyGPUModelTable {
    static func name(deviceID: UInt64) -> String? {
        switch deviceID {
        case 0x2204: return "GeForce RTX 3090"
        case 0x2206: return "GeForce RTX 3080"
        case 0x2203: return "GeForce RTX 3090 Ti"
        case 0x2484: return "GeForce RTX 3070"
        default: return nil
        }
    }
}

// MARK: - IOKit telemetry (TinyGPUCompat)

/// Per-card telemetry captured from the `TinyGPUCompat` registry entry. Every
/// field stays optional: an entry without VRAM keys is a card with unknown
/// memory, and a missing entry is simply no telemetry — never a crash.
struct TinyGPUTelemetry {
    var totalBytes: UInt64? = nil
    var usedBytes: UInt64? = nil
    var utilization: Double? = nil
    var temperatureC: Double? = nil
    var powerW: Double? = nil
    /// The driver's own chip string, e.g. "GA102 (sm_86)".
    var driverName: String? = nil
    /// PCI device-id of the card's parent device, when the tree exposes one.
    var pciDeviceID: UInt64? = nil

    nonisolated static func read(registryID: UInt64) -> TinyGPUTelemetry {
        var result = TinyGPUTelemetry()
        let service = IOServiceGetMatchingService(kIOMainPortDefault,
                                                 IORegistryEntryIDMatching(registryID))
        guard service != 0 else { return result }
        defer { IOObjectRelease(service) }

        result.driverName = (IORegistryEntryCreateCFProperty(service, "TinyGPU-GPUName" as CFString,
                                                             kCFAllocatorDefault, 0)?
            .takeRetainedValue()) as? String
        result.totalBytes = uint64Property(service, "TinyGPU-VRAMTotalBytes")
        result.usedBytes = uint64Property(service, "TinyGPU-VRAMUsedBytes")
        if let milli = uint64Property(service, "TinyGPU-GPUTempMilliC") {
            result.temperatureC = Double(milli) / 1_000
        }
        if let milli = uint64Property(service, "TinyGPU-PowerMilliWatts") {
            result.powerW = Double(milli) / 1_000
        }
        let perf = IORegistryEntryCreateCFProperty(service, "PerformanceStatistics" as CFString,
                                                  kCFAllocatorDefault, 0)?
            .takeRetainedValue() as? [String: Any]
        if let util = perf?["Device Utilization %"] as? NSNumber {
            result.utilization = util.doubleValue
        }
        result.pciDeviceID = pciDeviceID(of: service)
        return result
    }

    private static func uint64Property(_ service: io_registry_entry_t, _ key: String) -> UInt64? {
        guard let cf = IORegistryEntryCreateCFProperty(service, key as CFString,
                                                      kCFAllocatorDefault, 0)?
            .takeRetainedValue()
        else { return nil }
        return (cf as? NSNumber)?.uint64Value
    }

    /// Walks up to the PCI device node and reads its device-id. Bounded depth
    /// and explicit release of every node the walk owns.
    private static func pciDeviceID(of service: io_registry_entry_t) -> UInt64? {
        var current = service
        var ownedByWalk = false
        func finish() { if ownedByWalk { IOObjectRelease(current) } }
        for _ in 0..<8 {
            if let id = deviceIDProperty(current) { finish(); return id }
            var parent: io_registry_entry_t = 0
            guard IORegistryEntryGetParentEntry(current, kIOServicePlane, &parent) == KERN_SUCCESS,
                  parent != 0 else { finish(); return nil }
            finish()
            current = parent
            ownedByWalk = true
        }
        finish()
        return nil
    }

    /// The parent device node's `device-id` property. Real IOKit trees expose
    /// it as four little-endian bytes (e.g. `04220000` = 0x2204), while some
    /// mocks/fixtures hand back an NSNumber; both spellings decode to the same
    /// PCI id.
    private static func deviceIDProperty(_ service: io_registry_entry_t) -> UInt64? {
        guard let cf = IORegistryEntryCreateCFProperty(service, "device-id" as CFString,
                                                      kCFAllocatorDefault, 0)?
            .takeRetainedValue()
        else { return nil }
        if let data = cf as? Data, data.count == 4 {
            let le = UInt32(data[data.startIndex])
                | UInt32(data[data.startIndex + 1]) << 8
                | UInt32(data[data.startIndex + 2]) << 16
                | UInt32(data[data.startIndex + 3]) << 24
            return UInt64(le)
        }
        return (cf as? NSNumber)?.uint64Value
    }
}

// MARK: - Discovery

/// One discovered CUDA card, ready to become a `GPUDevice` or a `GPUStat`.
struct TinyGPUDiscoveredCard {
    /// `N` from the firmware's `cardN` slot name.
    let cardIndex: Int
    /// The catalog id: `1000 + cardIndex`.
    let deviceID: Int
    /// Marketing name when the PCI id is known, otherwise the driver's chip.
    let name: String
    let vramMB: Int
    let socketPath: String?
    /// Driver-reported architecture string ("GA102 (sm_86)"), when available.
    let reportedArchitecture: String?
    let telemetry: TinyGPUTelemetry
    /// Registry entry id, so stat polls can re-read this card's live IOKit
    /// telemetry. Defaults to 0 for fixture constructors that omit it.
    var registryID: UInt64 = 0
}

/// Shared CUDA discovery: runs `tinygpu-fw-server --list-cards` (a bounded
/// probe, located on PATH or in /usr/local/bin), links each card's hex
/// registry id to its `TinyGPUCompat` IOKit entry, and caches the result so
/// neither view renders nor telemetry polls re-probe.
enum TinyGPUDiscovery {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var cached: [TinyGPUDiscoveredCard]?

    /// Cached card list. `rescan` re-probes (plug/unplug, user refresh);
    /// without it the probe never runs again until invalidated.
    nonisolated static func cards(rescan: Bool = false) -> [TinyGPUDiscoveredCard] {
        lock.lock()
        defer { lock.unlock() }
        if !rescan, let cached { return cached }
        let fresh = probe()
        cached = fresh
        return fresh
    }

    /// Drops the cache without probing, so the next call re-discovers.
    nonisolated static func invalidate() {
        lock.lock()
        cached = nil
        lock.unlock()
    }

    /// Telemetry rows for the Stats monitor: same identities as the catalog.
    /// Discovery stays cached, but VRAM/utilization/power are re-read from each
    /// card's `TinyGPUCompat` IOKit entry on every poll so readings stay live.
    nonisolated static func statCards(rescan: Bool = false) -> [GPUStat] {
        cards(rescan: rescan).map { card in
            let telemetry = TinyGPUTelemetry.read(registryID: card.registryID)
            return GPUStat(id: card.deviceID,
                          name: card.name,
                          usedMB: Double(telemetry.usedBytes ?? 0) / 1_048_576,
                          totalMB: Double(telemetry.totalBytes ?? 0) / 1_048_576,
                          activityPercent: telemetry.utilization,
                          temperatureC: telemetry.temperatureC,
                          powerW: telemetry.powerW)
        }
    }

    private static func probe() -> [TinyGPUDiscoveredCard] {
        guard let binary = TinyGPULocator.binaryPath() else { return [] }
        guard let output = BoundedProcess.run(path: binary, arguments: ["--list-cards"],
                                              timeout: 3) else { return [] }
        return TinyGPUParse.listCards(output).compactMap { card -> TinyGPUDiscoveredCard? in
            guard let cardIndex = TinyGPUParse.cardIndex(card.cardSlot) else { return nil }
            let telemetry = TinyGPUTelemetry.read(registryID: card.registryID)
            // Only a known PCI id names the card; every other GA102 keeps the
            // driver's chip string instead of inheriting "RTX 3090".
            let modelName = telemetry.pciDeviceID.flatMap(TinyGPUModelTable.name(deviceID:))
            return TinyGPUDiscoveredCard(
                cardIndex: cardIndex,
                deviceID: CUDAGPUIdentity.deviceID(forCardIndex: cardIndex),
                name: modelName ?? card.driverName,
                vramMB: Int((telemetry.totalBytes ?? 0) / 1_048_576),
                socketPath: card.socketPath.isEmpty ? nil : card.socketPath,
                reportedArchitecture: telemetry.driverName ?? card.driverName,
                telemetry: telemetry,
                registryID: card.registryID)
        }
    }
}

/// Locates the firmware server binary: PATH first (the task allows standard
/// locations), then the usual install prefix.
enum TinyGPULocator {
    nonisolated static func binaryPath() -> String? {
        var candidates: [String] = []
        if let pathEnv = ProcessInfo.processInfo.environment["PATH"] {
            candidates += pathEnv.split(separator: ":").map { "\($0)/tinygpu-fw-server" }
        }
        candidates += ["/usr/local/bin/tinygpu-fw-server",
                       "/opt/homebrew/bin/tinygpu-fw-server",
                       "/usr/bin/tinygpu-fw-server"]
        for candidate in candidates where FileManager.default.isExecutableFile(atPath: candidate) {
            return candidate
        }
        return nil
    }
}

/// Runs a helper binary and returns its stdout, bounded by a timeout so a wedged
/// firmware server can never hang the GPU catalog.
enum BoundedProcess {
    nonisolated static func run(path: String, arguments: [String], timeout: TimeInterval = 3) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let stdout = Pipe()
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }

        // Drain stdout concurrently: reading only after exit deadlocks whenever
        // the child fills the 64 KB pipe buffer while nobody is reading.
        let group = DispatchGroup()
        let lock = NSLock()
        nonisolated(unsafe) var output = Data()
        group.enter()
        DispatchQueue.global().async {
            let data = stdout.fileHandleForReading.readDataToEndOfFile()
            lock.lock(); output = data; lock.unlock()
            group.leave()
        }

        let deadline = Date().addingTimeInterval(timeout)
        while process.isRunning && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.02)
        }
        if process.isRunning {
            process.terminate()
            // SIGTERM is a request, not a guarantee: bound the wait, then escalate.
            let grace = Date().addingTimeInterval(1)
            while process.isRunning && Date() < grace {
                Thread.sleep(forTimeInterval: 0.02)
            }
            if process.isRunning {
                kill(process.processIdentifier, SIGKILL)
                process.waitUntilExit()
            }
        }
        // Once the process has exited its stdout closes; the reader finishes.
        _ = group.wait(timeout: .now() + 1)
        guard process.terminationStatus == 0 else { return nil }
        lock.lock()
        defer { lock.unlock() }
        return String(decoding: output, as: UTF8.self)
    }
}

// MARK: - Shared catalog criteria

/// The one place the "is this GPU selectable" rules live, so `availableGPUs`,
/// the Stats monitor and the picker all agree.
enum GPUCatalog {
    /// Intel integrated GPUs (e.g. "Intel(R) KBL Unknown") are never auto-selected:
    /// they are not VRAM-class devices. Both conditions are required, so a future
    /// discrete Intel card (Arc) is kept.
    static func isIntelIGPU(name: String, isLowPower: Bool) -> Bool {
        isLowPower && name.localizedCaseInsensitiveContains("intel")
    }

    /// Filters the Metal list *after* enumeration: the raw `MTLCopyAllDevices()`
    /// indices must survive untouched because the patched engine maps picker
    /// indices onto that same order.
    static func filteredMetal(_ devices: [GPUDevice]) -> [GPUDevice] {
        devices.filter { !isIntelIGPU(name: $0.name, isLowPower: $0.isIntegrated) }
    }

    static func cudaDevice(from card: TinyGPUDiscoveredCard) -> GPUDevice {
        GPUDevice(index: card.deviceID,
                  name: card.name,
                  vramMB: card.vramMB,
                  backend: .cuda,
                  firmwareSocketPath: card.socketPath,
                  reportedArchitecture: card.reportedArchitecture)
    }

    /// Metal (filtered, original indices) followed by CUDA (separate id space).
    static func merged(metal: [GPUDevice], cudaCards: [TinyGPUDiscoveredCard]) -> [GPUDevice] {
        filteredMetal(metal) + cudaCards.map { cudaDevice(from: $0) }
    }
}
