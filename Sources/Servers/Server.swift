// ToshLLM - run LLMs locally on Intel Macs with AMD GPUs
// Copyright (C) 2026 Engelbert Delgado <engeldlgado@gmail.com>
// SPDX-License-Identifier: GPL-3.0-or-later

import Foundation
import CryptoKit
import Metal

extension Notification.Name {
    /// Posted when a fresh engine process has launched (KV slots are empty).
    static let engineDidStart = Notification.Name("toshEngineDidStart")
}

struct GPUDevice: Identifiable, Hashable {
    let index: Int
    let name: String
    let vramMB: Int
    var isExternal: Bool = false   // eGPU (MTLDeviceLocation.external)
    var isIntegrated: Bool = false // iGPU (MTLDevice.isLowPower); never auto-selected
    /// Metal peer group: 0 when the card has no Infinity Fabric link, shared with
    /// the other members when it has one.
    var peerGroupID: UInt64 = 0
    var peerCount: Int = 0
    /// Metal exposes bf16 only from the Metal 3 family up; older cards abort on a bf16 weight.
    var supportsBF16: Bool = true
    var id: Int { index }
    /// Rounded, since Metal reports a working set a little off the nominal size.
    var vramGB: Int { Int((Double(vramMB) / 1024).rounded()) }
}

struct ServerSettings {
    var serverBinary: String
    var modelPath: String
    var port: Int
    var ngl: Int
    var ncmoe: Int
    var ctx: Int
    var contextAutomatic: Bool = false
    var threads: Int
    var flashAttn: String      // auto | on | off
    var noMmap: Bool
    var jinja: Bool
    var vramReserveMB: Int
    var gpuIndex: Int          // -1 = system default
    /// Explicit set of physical GPUs to split across (2+ entries). Overrides
    /// `gpuIndex` and the all/N `multiGPU` split.
    var gpuList: [Int] = []
    var extraArgs: String
    /// Serve /v1/embeddings (--embeddings). llama-server restricts the process
    /// to embedding use, so it's meant for a dedicated embedding-model server.
    var embeddings: Bool = false
    var agentToolsEnabled: Bool = false
    var sympyEnabled: Bool = false
    var scientificEnabled: Bool = false
    /// API clients that do not ask for the engine's agent get it too.
    var mathAgentEnabled: Bool = false
    var uiMcpProxy: Bool = false
    /// `--tools-runtime` target (`docker:image`, `podman:image`, `ssh:host`...). Empty
    /// runs the tools in the app's own environment, which is the engine default.
    var toolsRuntime: String = ""
    var cacheTypeK: String     // f16 | q8_0 | q5_x | q4_x | iq4_nl
    var cacheTypeV: String
    var mlock: Bool
    /// Host-RAM prompt cache cap in MiB (0 disables). The engine's own 8192 default
    /// grows with use and pushes a big model into swap, degrading speed per session.
    var cacheRAM: Int = 2048
    /// Emit reasoning inline in `content` (<think>…) instead of the separate
    /// `reasoning_content` field, for external clients that ignore the latter.
    var reasoningInline: Bool = false
    /// Defaults for requests that bring none (external clients); a request's own value wins.
    var defaultReasoning: String = "model"
    var defaultMaxTokens: Int = 0
    /// Server slots (0 = engine auto). With 1, requests queue instead of competing
    /// for the GPU, and a prefill aborted by a client timeout stays in the slot so
    /// the retry resumes where it left off.
    var parallelSlots: Int = 1
    /// Each slot gets its own share of the context: faster with several requests at once, but
    /// no single conversation can grow past its share.
    var separateKV: Bool = false
    var apiKeyEnabled: Bool = false
    /// Serve beyond loopback and advertise with Bonjour. Off by default: it opens
    /// the API to the whole local network, so it wants `apiKeyEnabled` alongside.
    var localNetworkDiscovery: Bool = false
    /// Legacy profile field kept for decoding older saved settings. MTP is now
    /// selected automatically from model capability and expert offload.
    var specMTP: Bool = false
    /// Route attention through the AMD Metal Flash-Attention kernel (TOSH_FA_AMD).
    var faAmd: Bool = true
    /// MoE-offload prefill boost: overlap expert uploads with compute
    /// (GGML_SCHED_PREFETCH_EXPERTS) and keep CPU experts unpacked so their
    /// matmuls can offload (GGML_CPU_NO_REPACK).
    var prefetchExperts: Bool = true
    /// Prefill micro-batch (--ubatch-size); 0 leaves the engine's 512. Only worth
    /// raising with experts on CPU: each micro-batch pays one expert upload over
    /// the bus, so a long prompt pays it once per batch instead of once per token.
    /// Costs VRAM linearly (~0.5 GiB per 512 on a 35B), so it is not a default.
    var ubatch: Int = 0
    /// Experimental bounded-VRAM expert cache. Compiled into the bundled engine,
    /// but completely inert unless this persisted user choice is enabled.
    /// Router mode (`--models-preset`): one process auto-loads/unloads whichever
    /// model a request's "model" field names, instead of the fixed `modelPath`.
    var routerMode: Bool = false
    /// Models the router keeps loaded at once (LRU); 1 is safest on a single GPU.
    var routerModelsMax: Int = 1
    /// Persist each conversation's KV cache to disk (`--slot-save-path`). Needs the
    /// AMD FA kernel: without it the V cache is transposed and save/restore copies
    /// it row-by-row, unusably slow.
    var persistCache: Bool = false
    /// EXPERIMENTAL: split one model across all detected GPUs. Unvalidated on
    /// AMD/Metal: cross-GPU copies take a different path than the staging the
    /// patch covers and could corrupt or hang.
    var multiGPU: Bool = false
    /// How many GPUs to split across when `multiGPU` is on. 0 = all detected.
    /// Fewer GPUs trade prompt speed for generation speed (less cross-card sync).
    var multiGPUCount: Int = 0
    /// How the split divides the model (`--split-mode`): `layer` gives each GPU
    /// whole layers, `tensor` splits every matmul so both work on the same token,
    /// which costs one allreduce per layer and only pays off on a big model.
    var splitMode: String = "layer"
    /// GPUs per tensor-parallel group when splitting by tensors. 0 or 1 means one
    /// group with every card, which is the plain tensor split. A smaller group
    /// splits tensors inside it and layers between groups, which keeps most of the
    /// prompt speed without paying the per-layer wait across every card.
    var splitGroupSize: Int = 0
    /// Hand off activations between GPUs with shared Metal events instead of
    /// draining both queues on every copy (TOSH_MGPU_EVENTS). Inert on a layer
    /// split; on a tensor split it is most of the generation speed.
    var mgpuEvents: Bool = true
    /// When two split GPUs share a Metal peer group (Infinity Fabric Link, e.g. a
    /// W6800X/Vega II Duo), copy activations die-to-die instead of via host
    /// (TOSH_MGPU_PEER). Worth 16% of the prefill, and only safe alongside mgpuEvents.
    var mgpuPeer: Bool = true
    /// Force VRAM-resident (private) Metal buffers. The backend forces shared ones
    /// for external GPUs, which streams weights over Thunderbolt every op; this
    /// covers the default-GPU case, where the app can't tell macOS picked an eGPU.
    var forcePrivateBuffers: Bool = false
    /// Reuse shifted KV chunks across mid-prompt divergences (agent edits, a
    /// stripped <think>). Fast but approximate, hence user-toggleable.
    var cacheReuse: Bool = true
    /// Load the multimodal projector (mmproj) for vision-capable models. Off skips it
    /// so a vision model runs text-only and frees the VRAM the image encoder would use.
    var loadVision: Bool = true
    /// Cap on the tokens one image may take. 0 keeps the model's own limit; lowering it
    /// shrinks the vision encoder's attention quadratically, which is what rescues a
    /// card that cannot allocate that buffer.
    var imageMaxTokens: Int = 0
    /// llama-bench workload sizes: prompt tokens (-p → ppN), generated tokens
    /// (-n → tgN) and context depth (-d, tokens already in the KV cache before
    /// measuring). Benchmark-only; llama-server ignores them.
    var benchPP: Int = 512
    var benchTG: Int = 128
    var benchDepth: Int = 0
    /// Dynamic MoE: the engine plans MoE memory for the requested context (see AutoMemoryPlan).
    var dynamicMoeEnabled: Bool = false
    var executionMode: String = "auto"
    var autoKVMode: String = "auto"
    var dynamicMoeLeanRAM: Bool = false
    /// Set by the controller from the preview before launch; nil until then.
    var plannedMode: String? = nil
    /// The retry after Dynamic MoE could not lock its expert bank plans without it.
    var planWithoutDMoE: Bool = false
    /// The plan a llama-bench run follows under Dynamic MoE; llama-bench does not plan itself.
    var benchmarkPlan: AutoMemoryPlan? = nil

    /// One model served across several GPUs, either by the all/N toggle or by an
    /// explicit selection of at least two cards.
    var isSplitting: Bool { multiGPU || gpuList.count >= 2 }
    /// Guards against a stale or hand-edited value: llama.cpp only takes these two,
    /// and a tensor split the model cannot take falls back instead of aborting.
    var effectiveSplitMode: String {
        (splitMode == "tensor" && tensorSplitLimit.map { splitDeviceCount <= $0 } != false) ? "tensor" : "layer"
    }

    /// The group size to pass, or nil when it would be a no-op or an invalid split.
    var effectiveSplitGroupSize: Int? {
        let n = splitDeviceCount
        guard splitGroupSize > 1, splitGroupSize < n, n % splitGroupSize == 0 else { return nil }
        return splitGroupSize
    }

    /// GPUs the split will span, matching how the launch environment picks them.
    var splitDeviceCount: Int {
        if gpuList.count >= 2 { return gpuList.count }
        guard multiGPU else { return 1 }
        let gpus = ServerController.availableGPUs()
        let discrete = gpus.filter { !$0.isIntegrated }.count
        let limit = discrete > 0 ? discrete : gpus.count
        return max(2, multiGPUCount > 0 ? min(multiGPUCount, limit) : limit)
    }

    /// Layer counts per GPU that even out the bytes rather than the layer count.
    /// `--n-cpu-moe` empties the experts of the first N layers, and llama.cpp still hands
    /// out layers by index, so without this the last GPUs take every expert and overflow.
    var layerBalancedTensorSplit: [Int]? {
        guard isSplitting, effectiveSplitMode == "layer", ncmoe > 0 else { return nil }
        let devices = splitDeviceCount
        guard devices >= 2 else { return nil }
        let flags = GGUFMetadataCache.tensorFlags(at: modelPath)
        let expert = Double(flags.expertBytesPerLayer)
        let other = Double(flags.otherBytesPerLayer)
        guard expert > 0, other > 0,
              let blocks = Self.ggufUInt32("block_count", at: modelPath).map(Int.init),
              blocks >= devices else { return nil }

        let weights = (0..<blocks).map { $0 < ncmoe ? other : other + expert }
        let target = weights.reduce(0, +) / Double(devices)
        var counts = [Int](repeating: 0, count: devices)
        var dev = 0
        var acc = 0.0
        for (il, w) in weights.enumerated() {
            // leave at least one layer for each device still waiting
            let mustAdvance = blocks - il == devices - dev
            if dev < devices - 1 && (mustAdvance || (acc + w/2 > target && counts[dev] > 0)) {
                dev += 1
                acc = 0
            }
            counts[dev] += 1
            acc += w
        }
        return counts.allSatisfy { $0 > 0 } ? counts : nil
    }

    /// GPUs this model's experts can be divided among, nil when nothing limits it.
    var tensorSplitLimit: Int? { Self.tensorSplitLimit(forModel: modelPath) }

    /// The user asked for a tensor split the model cannot take; the run uses layers.
    var tensorSplitDowngraded: Bool {
        splitMode == "tensor" && isSplitting && effectiveSplitMode == "layer"
    }

    var isMultimodal: Bool { Self.mmprojPath(forModel: modelPath) != nil }
    /// Vision actually loaded (projector available AND the eye is on); slot
    /// persistence gates on this, not on mere availability.
    var visionLoaded: Bool { loadVision && isMultimodal }

    /// `--no-mmap` and `--mlock` both write the engine's load mode and the last one wins, so
    /// passing the pair let mlock decide whether mmap stayed on. Nil keeps the engine default.
    static func loadMode(noMmap: Bool, mlock: Bool) -> String? {
        switch (noMmap, mlock) {
        case (true, true):   return "mlock"
        case (true, false):  return "none"
        case (false, true):  return "mmap+mlock"
        case (false, false): return nil
        }
    }

    /// Directory where one server's per-conversation KV slot files live. Namespaced
    /// by port so independent servers don't overwrite each other's slot 0 / prefix
    /// files in a shared folder.
    static func slotCacheDir(port: Int, settings: ServerSettings? = nil) -> URL {
        let signature = (settings ?? fromDefaults()).slotKVSignature
        let dir = AppSupport.directory.appendingPathComponent("slots/\(port)/\(signature)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// A slot only restores into an identical KV layout; separate folders per type
    /// turn a quant change into a cold prefill instead of a failed restore. The memory
    /// plan picks its own types, so its slots get a folder apart from the pickers'.
    private var slotKVSignature: String {
        let kv = usesAutoPlan ? "auto"
            : "\(Self.sanitizedKV(launchKV.k, default: "f16"))-\(Self.sanitizedKV(launchKV.v, default: "f16"))"
        // a slot holding media only restores with a projector loaded, so vision state splits it too
        return kv + (loadVision ? "-v" : "")
    }

    /// Slot directory of the primary server (the one the native chat talks to).
    static var primarySlotCacheDir: URL { slotCacheDir(port: fromDefaults().port) }

    /// Drops a KV type left over from the retired turbo engine.
    static func sanitizedKV(_ value: String?, default def: String) -> String {
        guard let v = value, kvCacheTypes.contains(v) else { return def }
        return v
    }

    static let defaultFaAmd = true
    static let kvCacheTypes = ["f16", "q8_0", "q5_1", "q5_0", "q4_1", "q4_0", "iq4_nl", "turbo4", "turbo3"]

    var usesTurboKV: Bool {
        cacheTypeK.hasPrefix("turbo") || cacheTypeV.hasPrefix("turbo")
    }

    var usesTurboValuesWithoutKeys: Bool {
        cacheTypeV.hasPrefix("turbo") && !cacheTypeK.hasPrefix("turbo")
    }

    var usesUnsupportedTurboQ4Mix: Bool {
        (cacheTypeK.hasPrefix("turbo") && cacheTypeV == "q4_0") ||
        (cacheTypeV.hasPrefix("turbo") && cacheTypeK == "q4_0")
    }

    var arguments: [String] {
        arguments(baseEnvironment: ProcessInfo.processInfo.environment)
    }

    func arguments(baseEnvironment: [String: String]) -> [String] {
        if routerMode { return routerArguments }
        let faValue = launchFlashAttn
        var args = [
            "-m", modelPath,
            "-ngl", nglArgument,
            "-c", String(ctx),
            "-t", String(threads),
            "-fa", faValue,
            "--host", localNetworkDiscovery ? "0.0.0.0" : "127.0.0.1",
            "--port", String(port),
        ] + fitTargetArguments
        // under the plan the engine picks offload and batch; by hand, Full GPU offloads nothing
        let planOwnsMemory = usesAutoPlan || manualFullGPU
        if ncmoe > 0 && !planOwnsMemory { args += ["--n-cpu-moe", String(ncmoe)] }
        if !usesAutoPlan, let ub = effectiveUbatch { args += ["--ubatch-size", String(ub), "--batch-size", String(ub)] }
        if usesAutoPlan { args += ["--dynamic-moe", "on"] }
        let mode = Self.loadMode(noMmap: noMmap, mlock: mlock)
        if let mode { args += ["--load-mode", mode] }
        // A sibling projector lets the model read images, and needs --jinja.
        let mmproj = loadVision ? Self.mmprojPath(forModel: modelPath) : nil
        if let mmproj {
            args += ["--mmproj", mmproj]
            if Self.projectorNeedsCPU(mmproj) { args.append("--no-mmproj-offload") }
            if imageMaxTokens > 0 { args += ["--image-max-tokens", String(imageMaxTokens)] }
        }
        if jinja || mmproj != nil { args.append("--jinja") }
        // History turns come back without their reasoning, and a template that preserves it
        // writes an empty block in each one; the model then ends answers mid-sentence.
        args.append("--no-reasoning-preserve")
        if !usesAutoPlan {
            if launchKV.k != "f16" { args += ["-ctk", launchKV.k] }
            if launchKV.v != "f16" { args += ["-ctv", launchKV.v] }
        }
        // localhost-only endpoint; feeds the speculative-decoding readout in Diagnostics
        args.append("--metrics")
        args += ["--cache-ram", String(cacheRAM)]
        if cacheReuse && mmproj == nil {
            args += ["--cache-reuse", "256"]
        }
        if parallelSlots > 0 { args += ["--parallel", String(parallelSlots)] }
        // An explicit --parallel N splits the context pool across slots instead of
        // sharing it (only "auto" unifies), so ask for one pool ourselves unless the user
        // chose separate shares: the chat then keeps its full window.
        if parallelSlots > 1 && !separateKV { args.append("--kv-unified") }
        // Which devices to split across is decided by the env vars below.
        if isSplitting { args += ["--split-mode", effectiveSplitMode] }
        if let counts = layerBalancedTensorSplit {
            args += ["--tensor-split", counts.map(String.init).joined(separator: ",")]
        }
        if embeddings { args.append("--embeddings") }
        if agentToolsEnabled {
            if !args.contains("--jinja") { args.append("--jinja") }
            args += ["--tools", "all"]
            if !toolsRuntime.isEmpty { args += ["--tools-runtime", toolsRuntime] }
        }
        let sympyArguments = SymPyToolsService.serverArguments(enabled: sympyEnabled, scientific: scientificEnabled,
                                                                agent: mathAgentEnabled, shared: MCPServerStore.load(),
                                                                extensions: EngineExtensions.active())
        if !sympyArguments.isEmpty {
            if !args.contains("--jinja") { args.append("--jinja") }
            args += sympyArguments
        }
        if uiMcpProxy { args.append("--ui-mcp-proxy") }
        args += unauthenticatedToolsArguments(toolsEnabled: agentToolsEnabled || !sympyArguments.isEmpty || uiMcpProxy)
        if persistCache && effectiveFaAmd {
            args += ["--slot-save-path", Self.slotCacheDir(port: port, settings: self).path]
        }
        let extra = extraArgTokens
        if reasoningInline { args += ["--reasoning-format", "none"] }
        let effectiveEnv = baseEnvironment.merging(extra.env) { _, new in new }
        let overrides = Self.envReasoningOverrides(effectiveEnv) + Self.scanOptions(extra.cli).map { ($0.key, $0.value) }
        for (key, value) in defaultReasoningOptions(overriddenBy: overrides) {
            args += ["--\(key)", value]
        }
        if defaultMaxTokens > 0 { args += ["-n", String(defaultMaxTokens)] }
        if apiKeyEnabled { args += ["--api-key", Keychain.apiKey()] }
        // A compatible downloaded DFlash draft takes precedence over embedded MTP.
        // Dynamic MoE plans memory without a separate draft model, so DFlash only joins a
        // full-GPU plan; the plan counts an MTP head, built in or in its own file.
        let draftAllowed = !usesAutoPlan || plannedMode == "full_gpu"
        if draftAllowed, let selection = dflashSelection(modelPath: modelPath, ncmoe: ncmoe) {
            // Quantize the draft's KV cache: it doubles KV pressure at high ctx, and
            // q8_0 halves that footprint at no measurable quality cost for a draft.
            args += ["-md", selection.draft, "--spec-type", "draft-dflash",
                     "-ngld", String(selection.ngld),
                     "-ctkd", "q8_0", "-ctvd", "q8_0"]
        } else if Self.mtpEnabled(forModel: modelPath), let draft = Self.mtpDraftPath(forModel: modelPath) {
            args += ["-md", draft, "--spec-type", "draft-mtp"] + Self.mtpSamplingArgs
            args += Self.mtpDraftWidthArgs(forModel: modelPath, gpuArchitecture: selectedGPUArchitecture)
        } else if Self.mtpEnabled(forModel: modelPath), Self.modelHasMTP(at: modelPath) {
            args += ["--spec-type", "draft-mtp"] + Self.mtpSamplingArgs
            args += Self.mtpDraftWidthArgs(forModel: modelPath, gpuArchitecture: selectedGPUArchitecture)
        }
        args += Self.chatUIArgs
        args += extra.cli
        return args
    }

    /// `-ngl` as the engine takes it. Auto (below 0) leaves the layers to the engine's fit,
    /// except under Full GPU chosen by hand.
    var nglArgument: String {
        guard ngl < 0 else { return String(ngl) }
        return manualFullGPU ? "all" : "auto"
    }

    /// Under Auto the fit keeps free the same VRAM reserve as the memory plan, except on a
    /// discrete card, where the engine sizes the margin from the free VRAM the driver reports.
    var fitTargetArguments: [String] {
        guard nglArgument == "auto" else { return [] }
        let indices = selectedGPUIndices
        let gpus = ServerController.availableGPUs().filter { indices.contains($0.index) }
        let discrete = !Self.isAppleSilicon && !gpus.isEmpty && gpus.allSatisfy { !$0.isIntegrated }
        return ["--fit-target", Self.fitTarget(reserveMB: vramReserveMB,
                                               vramMB: gpus.map(\.vramMB).max() ?? 0, discrete: discrete)]
    }

    /// Unified memory has no engine calibration, so there `auto` would mean a fixed 1024 MiB.
    nonisolated static func fitTarget(reserveMB: Int, vramMB: Int, discrete: Bool) -> String {
        reserveMB == 0 && discrete ? "auto" : String(effectiveVramReserveMB(reserveMB, vramMB: vramMB))
    }

    /// llama-bench takes no `-ngl auto`, but fits with a target. The server's fit leaves the
    /// layers alone once experts are placed on the CPU, so that case loads them all.
    private var benchmarkLayerArguments: [String] {
        guard ngl < 0 else { return ["-ngl", String(ngl)] }
        return nglArgument == "auto" && ncmoe == 0 ? fitTargetArguments : ["-ngl", "99"]
    }

    /// Router writes one entry per model with the same context, but a multi-head model
    /// caches several times more per token than a GQA one and can overflow VRAM on
    /// load, which hangs the driver. Shrink the context for the models that don't fit.
    /// The reserve the user set, or the share the engine's memory plan keeps on its own.
    nonisolated static func effectiveVramReserveMB(_ setting: Int, vramMB: Int) -> Int {
        setting > 0 ? setting : Int(min(max(0.08 * Double(vramMB), 768), 1536))
    }

    nonisolated static func routerCtx(forModel path: String, requested: Int, ncmoe: Int,
                                      kvScale: Double, reserveMB: Int) -> Int {
        let kvPerToken = ModelSpec.kvBytesPerToken(atPath: path) * kvScale
        guard kvPerToken > 0, requested > 2048 else { return requested }
        let vramMB = ServerController.availableGPUs().map(\.vramMB).max() ?? 0
        guard vramMB > 0 else { return requested }
        let budget = Double(vramMB - effectiveVramReserveMB(reserveMB, vramMB: vramMB)) / 1024
        let size = ((try? FileManager.default.attributesOfItem(atPath: path))?[.size] as? Int64) ?? 0
        let weightsGB = Double(size) / 1_073_741_824 * (ncmoe > 0 ? 0.45 : 1.0)
        let computeGB = 0.9
        var value = requested
        while value > 2048,
              weightsGB + computeGB + kvPerToken * Double(value) / 1_073_741_824 > budget {
            value /= 2
        }
        return value
    }

    /// The engine refuses tools on the network without an API key; the key stays optional
    /// here, and the engine still logs its warning once at startup.
    func unauthenticatedToolsArguments(toolsEnabled: Bool) -> [String] {
        localNetworkDiscovery && !apiKeyEnabled && toolsEnabled ? ["--allow-unauthenticated-tools"] : []
    }

    /// Router-mode CLI args: no `-m`, the preset file lists every model. Per-model
    /// flags (mmproj, ncmoe, MTP...) live in that INI instead, see `routerPresetINI`.
    private var routerArguments: [String] {
        var args = [
            "--models-preset", Self.routerPresetPath(port: port).path,
            "--models-max", String(routerModelsMax),
            "--models-autoload",
            "--host", localNetworkDiscovery ? "0.0.0.0" : "127.0.0.1",
            "--port", String(port),
        ]
        args.append("--metrics")
        if agentToolsEnabled {
            args += ["--jinja", "--tools", "all"]
            if !toolsRuntime.isEmpty { args += ["--tools-runtime", toolsRuntime] }
        }
        let sympyArguments = SymPyToolsService.serverArguments(enabled: sympyEnabled, scientific: scientificEnabled,
                                                                agent: mathAgentEnabled, shared: MCPServerStore.load(),
                                                                extensions: EngineExtensions.active())
        if !sympyArguments.isEmpty {
            if !args.contains("--jinja") { args.append("--jinja") }
            args += sympyArguments
        }
        if uiMcpProxy { args.append("--ui-mcp-proxy") }
        args += unauthenticatedToolsArguments(toolsEnabled: agentToolsEnabled || !sympyArguments.isEmpty || uiMcpProxy)
        if apiKeyEnabled { args += ["--api-key", Keychain.apiKey()] }
        args += Self.chatUIArgs
        args += Self.splitExtraArgs(extraArgs).cli + Self.routerPresetOptions(Self.extraArgs(forModel: modelPath)).rest
        return args
    }

    /// Same folder `ModelStore` scans (`~/models` or the custom override),
    /// resolved independently since `ServerController` has no `ModelStore`.
    static var modelsDirectory: URL {
        let custom = ModelStore.customDirectoryPath
        return custom.isEmpty ? ModelStore.defaultDirectory : URL(fileURLWithPath: custom, isDirectory: true)
    }

    static func routerPresetPath(port: Int) -> URL {
        let dir = AppSupport.directory.appendingPathComponent("router")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("preset-\(port).ini")
    }

    /// Stable, INI/URL-safe id derived from a model's filename: the router
    /// preset's section name and the value clients send as `"model"`.
    static func routerAlias(for modelPath: String) -> String {
        let base = URL(fileURLWithPath: modelPath).deletingPathExtension().lastPathComponent
        var slug = String(base.lowercased().map { $0.isLetter || $0.isNumber || $0 == "-" ? $0 : "-" })
        while slug.contains("--") { slug = slug.replacingOccurrences(of: "--", with: "-") }
        slug = slug.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return slug.isEmpty ? "model" : slug
    }

    /// Builds the router's `--models-preset` INI: one `[alias]` section per model,
    /// shared engine config plus per-path ncmoe/mmproj/MTP and the model's own extra arguments.
    func routerPresetINI(modelPaths: [String], ncmoeByPath: [String: Int]) -> String {
        routerPresetINI(modelPaths: modelPaths, ncmoeByPath: ncmoeByPath,
                        baseEnvironment: ProcessInfo.processInfo.environment)
    }

    func routerPresetINI(modelPaths: [String], ncmoeByPath: [String: Int],
                         baseEnvironment: [String: String]) -> String {
        // Same FA policy as `arguments`: force only for quantized KV.
        let faValue = kvNeedsFlashAttention ? "on" : (effectiveFaAmd ? "auto" : flashAttn)
        var seenAliases = Set<String>()
        var sections: [String] = []
        let sharedCLI = Self.splitExtraArgs(extraArgs).cli
        let selectedModelRest = Self.routerPresetOptions(Self.extraArgs(forModel: modelPath)).rest
        var basePreset: [String: String] = [:]
        for item in Self.scanOptions(sharedCLI + selectedModelRest) where Self.routerPresetKeys.contains(item.key) {
            basePreset[item.key] = item.value
        }
        let routerEnvPairs = Self.envReasoningOverrides(baseEnvironment.merging(extraArgTokens.env) { _, new in new })
        for path in modelPaths.sorted() {
            var alias = Self.routerAlias(for: path)
            if seenAliases.contains(alias) { alias += "-\(abs(path.hashValue) % 1000)" }
            seenAliases.insert(alias)

            let modelCtx = Self.routerCtx(forModel: path, requested: ctx, ncmoe: ncmoeByPath[path] ?? 0,
                                          kvScale: Estimator.kvTypeScale(cacheTypeK),
                                          reserveMB: vramReserveMB)
            var lines = ["[\(alias)]", "model = \(path)", "n-gpu-layers = \(nglArgument)",
                         "ctx-size = \(modelCtx)", "threads = \(threads)", "flash-attn = \(faValue)"]
            if let target = fitTargetArguments.last { lines.append("fit-target = \(target)") }
            if let ncmoe = ncmoeByPath[path], ncmoe > 0 { lines.append("n-cpu-moe = \(ncmoe)") }
            if let mode = Self.loadMode(noMmap: noMmap, mlock: mlock) { lines.append("load-mode = \(mode)") }
            let mmproj = loadVision ? Self.mmprojPath(forModel: path) : nil
            if let mmproj {
                lines.append("mmproj = \(mmproj)")
                if Self.projectorNeedsCPU(mmproj) { lines.append("mmproj-offload = false") }
                if imageMaxTokens > 0 { lines.append("image-max-tokens = \(imageMaxTokens)") }
            }
            if jinja || mmproj != nil { lines.append("jinja = true") }
            lines.append("reasoning-preserve = false")
            if cacheTypeK != "f16" { lines.append("cache-type-k = \(cacheTypeK)") }
            if cacheTypeV != "f16" { lines.append("cache-type-v = \(cacheTypeV)") }
            lines.append("cache-ram = \(cacheRAM)")
            if cacheReuse && mmproj == nil { lines.append("cache-reuse = 256") }
            if parallelSlots > 0 { lines.append("parallel = \(parallelSlots)") }
            if parallelSlots > 1 && !separateKV { lines.append("kv-unified = true") }
            if isSplitting { lines.append("split-mode = \(effectiveSplitMode)") }
            if persistCache && effectiveFaAmd {
                // the engine rejects a slot path that isn't an existing directory
                let slotDir = Self.slotCacheDir(port: port, settings: self).appendingPathComponent(alias)
                try? FileManager.default.createDirectory(at: slotDir, withIntermediateDirectories: true)
                lines.append("slot-save-path = \(slotDir.path)")
            }
            let own = Self.routerPresetOptions(Self.extraArgs(forModel: path)).preset
            var mergedPreset = Dictionary(own, uniquingKeysWith: { _, last in last })
            mergedPreset.merge(basePreset) { _, base in base }
            var presetPairs: [(key: String, value: String)] = []
            // Order matches llama.cpp common_preset::to_args() strcmp(args[0]) ("--chat-template-kwargs" < "--reasoning-effort" < "-rea").
            for key in ["chat-template-kwargs", "reasoning-effort", "reasoning"] {
                if let val = mergedPreset[key] { presetPairs.append((key, val)) }
            }
            if reasoningInline { lines.append("reasoning-format = none") }
            for (key, value) in defaultReasoningOptions(overriddenBy: routerEnvPairs + presetPairs) {
                lines.append("\(key) = \(value)")
            }
            if defaultMaxTokens > 0 { lines.append("n-predict = \(defaultMaxTokens)") }
            if let selection = dflashSelection(modelPath: path, ncmoe: ncmoeByPath[path] ?? 0) {
                lines.append("model-draft = \(selection.draft)")
                lines.append("spec-type = draft-dflash")
                lines.append("gpu-layers-draft = \(selection.ngld)")
                lines.append("cache-type-k-draft = q8_0")
                lines.append("cache-type-v-draft = q8_0")
            } else if Self.mtpEnabled(forModel: path), let draft = Self.mtpDraftPath(forModel: path) {
                lines.append("model-draft = \(draft)")
                lines.append("spec-type = draft-mtp")
                lines.append("spec-draft-sampling = probabilistic")
                if let n = Self.mtpDraftWidth(forModel: path, gpuArchitecture: selectedGPUArchitecture) {
                    lines.append("spec-draft-n-max = \(n)")
                }
            } else if Self.mtpEnabled(forModel: path), Self.modelHasMTP(at: path) {
                lines.append("spec-type = draft-mtp")
                lines.append("spec-draft-sampling = probabilistic")
                if let n = Self.mtpDraftWidth(forModel: path, gpuArchitecture: selectedGPUArchitecture) {
                    lines.append("spec-draft-n-max = \(n)")
                }
            }
            let ownKeys = Set(own.map(\.key))
            lines.removeAll { line in
                guard let eq = line.range(of: " = ") else { return false }
                return ownKeys.contains(String(line[..<eq.lowerBound]))
            }
            lines += own.map { "\($0.key) = \($0.value)" }
            sections.append(lines.joined(separator: "\n"))
        }
        return sections.joined(separator: "\n\n") + "\n"
    }

    /// Short and alternate names of the options a model's section takes, so its own argument replaces the app's line.
    nonisolated static let routerOptionAliases: [String: String] = [
        "c": "ctx-size", "ngl": "n-gpu-layers", "gpu-layers": "n-gpu-layers", "t": "threads", "fa": "flash-attn",
        "ncmoe": "n-cpu-moe", "cmoe": "cpu-moe", "lm": "load-mode", "mm": "mmproj", "ctk": "cache-type-k",
        "ctv": "cache-type-v", "cram": "cache-ram", "np": "parallel", "kvu": "kv-unified", "sm": "split-mode",
        "ts": "tensor-split", "mg": "main-gpu", "dev": "device", "ub": "ubatch-size", "b": "batch-size",
        "ot": "override-tensor", "fitt": "fit-target", "s": "seed", "temperature": "temp",
        "n": "n-predict", "predict": "n-predict",
        "md": "model-draft", "spec-draft-model": "model-draft",
        "ngld": "gpu-layers-draft", "spec-draft-ngl": "gpu-layers-draft", "n-gpu-layers-draft": "gpu-layers-draft",
        "ctkd": "cache-type-k-draft", "spec-draft-type-k": "cache-type-k-draft",
        "ctvd": "cache-type-v-draft", "spec-draft-type-v": "cache-type-v-draft",
        "rea": "reasoning",
    ]

    /// Options a model's section can carry. The engine refuses the whole preset over a key it does not know,
    /// so any other option stays on the router's command line, as before.
    nonisolated static let routerPresetKeys: Set<String> = [
        "ctx-size", "n-gpu-layers", "n-cpu-moe", "cpu-moe", "threads", "flash-attn", "load-mode", "fit-target",
        "cache-type-k", "cache-type-v", "cache-ram", "cache-reuse", "kv-unified", "swa-full", "parallel",
        "ubatch-size", "batch-size", "split-mode", "tensor-split", "main-gpu", "device", "override-tensor",
        "mmproj", "mmproj-offload", "no-mmproj-offload", "image-max-tokens", "image-min-tokens",
        "model-draft", "spec-type", "spec-draft-n-max", "spec-draft-n-min", "spec-draft-sampling",
        "gpu-layers-draft", "cache-type-k-draft", "cache-type-v-draft",
        "temp", "top-k", "top-p", "min-p", "repeat-penalty", "presence-penalty", "frequency-penalty", "seed",
        "n-predict", "chat-template", "chat-template-file", "chat-template-kwargs", "jinja", "no-jinja",
        "reasoning", "reasoning-effort", "reasoning-format", "reasoning-budget", "rope-scaling", "rope-scale", "rope-freq-base", "yarn-orig-ctx",
        "lora", "dynamic-moe",
    ]

    /// Options that take a comma-separated list, so repeating one adds to it instead of replacing it.
    nonisolated static let routerListKeys: Set<String> = ["override-tensor", "lora"]

    /// Tokenizes CLI option pairs (`--key val`, `--key=val`, `--flag`), normalizing `--` underscores and mapping aliases.
    private nonisolated static func scanOptions(_ tokens: [String]) -> [(key: String, value: String, raw: [String])] {
        func isOption(_ token: String) -> Bool { token.count > 1 && token.hasPrefix("-") && Double(token) == nil }
        var result: [(key: String, value: String, raw: [String])] = []
        var i = 0
        while i < tokens.count {
            let token = tokens[i]
            i += 1
            guard isOption(token) else {
                result.append(("", "", [token]))
                continue
            }
            var consumed = [token]
            var name = String(token.drop { $0 == "-" })
            var value = "true"
            if let eq = name.firstIndex(of: "=") {
                value = String(name[name.index(after: eq)...])
                name = String(name[..<eq])
            } else if i < tokens.count, !isOption(tokens[i]) {
                value = tokens[i]
                consumed.append(tokens[i])
                i += 1
            }
            if token.hasPrefix("--") {
                name = name.replacingOccurrences(of: "_", with: "-")
            }
            let key = routerOptionAliases[name] ?? name
            result.append((key, value, consumed))
        }
        return result
    }

    private nonisolated static func mergedJSONObjects(_ lhs: String, _ rhs: String) -> String? {
        guard let lhsData = lhs.data(using: .utf8),
              let rhsData = rhs.data(using: .utf8),
              var merged = try? JSONSerialization.jsonObject(with: lhsData) as? [String: Any],
              let incoming = try? JSONSerialization.jsonObject(with: rhsData) as? [String: Any]
        else { return nil }
        for (k, v) in incoming { merged[k] = v }
        guard let data = try? JSONSerialization.data(withJSONObject: merged, options: [.sortedKeys, .withoutEscapingSlashes]),
              let json = String(data: data, encoding: .utf8),
              !json.contains(where: { $0 == ";" || $0 == "#" })
        else { return nil }
        return json
    }

    private nonisolated static func envReasoningOverrides(_ env: [String: String]) -> [(key: String, value: String)] {
        var pairs: [(key: String, value: String)] = []
        if let v = env["LLAMA_ARG_CHAT_TEMPLATE_KWARGS"] { pairs.append(("chat-template-kwargs", v)) }
        if let v = env["LLAMA_ARG_REASONING"] { pairs.append(("reasoning", v)) }
        if let v = env["LLAMA_ARG_REASONING_EFFORT"] { pairs.append(("reasoning-effort", v)) }
        return pairs
    }

    /// A model's own extra arguments split for the router: the options its preset section can carry, keyed
    /// without dashes and `true` for a flag given alone, and the rest of the tokens as they were.
    nonisolated static func routerPresetOptions(_ args: String) -> (preset: [(key: String, value: String)], rest: [String]) {
        var preset: [(key: String, value: String)] = []
        var rest: [String] = []
        for item in scanOptions(splitExtraArgs(args).cli) {
            // the preset reads a value only up to a ; or #
            guard routerPresetKeys.contains(item.key), !item.value.contains(where: { $0 == ";" || $0 == "#" }) else {
                rest += item.raw
                continue
            }
            if let k = preset.firstIndex(where: { $0.key == item.key }) {
                if routerListKeys.contains(item.key) {
                    preset[k].value += "," + item.value
                } else if item.key == "chat-template-kwargs",
                          let merged = mergedJSONObjects(preset[k].value, item.value) {
                    preset[k].value = merged
                } else {
                    preset[k].value = item.value
                }
            } else {
                preset.append((item.key, item.value))
            }
        }
        return (preset, rest)
    }

    /// Splits the Extra arguments field: `KEY=VALUE` with an UPPERCASE name becomes an
    /// env var, everything else a CLI argument. The uppercase rule is what keeps
    /// lowercase flag values containing `=` (`--override-kv key=str:foo`) out of the env.
    var extraArgTokens: (env: [String: String], cli: [String]) {
        // The model's own arguments come last so they win over the shared field.
        Self.splitExtraArgs(extraArgs + " " + Self.extraArgs(forModel: modelPath))
    }

    nonisolated static func splitExtraArgs(_ combined: String) -> (env: [String: String], cli: [String]) {
        func isEnvName(_ s: Substring) -> Bool {
            guard let first = s.first, first == "_" || (first.isLetter && first.isUppercase) else { return false }
            return s.allSatisfy { $0 == "_" || $0.isNumber || ($0.isLetter && $0.isUppercase) }
        }
        var env: [String: String] = [:]
        var cli: [String] = []
        for tok in ShellWords.split(combined) {
            if let eq = tok.firstIndex(of: "="), eq != tok.startIndex, isEnvName(tok[..<eq]) {
                env[String(tok[..<eq])] = String(tok[tok.index(after: eq)...])
            } else {
                cli.append(tok)
            }
        }
        return (env, cli)
    }

    /// Arguments for `llama-bench`: separate from the server's because server-only
    /// flags are invalid here, but every option affecting speed must carry over.
    var benchmarkArguments: [String] {
        if usesAutoPlan, let plan = benchmarkPlan { return dynamicMoeBenchmarkArguments(plan) }
        // Same load mode as the server, or the numbers are not the ones the app
        // delivers: with experts on the CPU, locking the model is worth most of
        // the prompt speed.
        var args = ["-m", modelPath] + benchmarkLayerArguments + ["-r", "2",
                    "-p", String(benchPPClamped), "-n", String(benchTGClamped)]
        let mode = Self.loadMode(noMmap: noMmap, mlock: mlock)
        if let mode { args += ["--load-mode", mode] }
        if benchDepthClamped > 0 { args += ["-d", String(benchDepthClamped)] }
        if ncmoe > 0 { args += ["-ncmoe", String(ncmoe)] }
        if let ub = effectiveUbatch { args += ["-ub", String(ub), "-b", String(ub)] }
        if cacheTypeK != "f16" { args += ["-ctk", cacheTypeK] }
        if cacheTypeV != "f16" { args += ["-ctv", cacheTypeV] }
        if kvNeedsFlashAttention || flashAttn == "on" {
            args += ["-fa", "1"]
        } else if effectiveFaAmd {
            args += ["-fa", "auto"]
        }
        if isSplitting { args += ["--split-mode", effectiveSplitMode] }
        if let counts = layerBalancedTensorSplit {
            args += ["--tensor-split", counts.map(String.init).joined(separator: ",")]
        }
        return args
    }

    /// Context sizes to offer for a model: powers of two up to what it was trained for (1M when the
    /// file does not say), plus that exact size when it is not a power of two.
    static func contextChoices(modelPath: String, from lowest: Int = 4096) -> [Int] {
        let trained = GGUFMetadataCache.metadata(at: modelPath)?.trainedContext
        var choices = [4096, 8192, 16384, 32768, 65536, 131072, 262144, 524288, 1048576]
            .filter { $0 >= lowest && $0 <= (trained ?? 1048576) }
        if let trained, trained > (choices.last ?? 0) { choices.append(trained) }
        return choices.isEmpty ? [lowest] : choices
    }

    /// KV types to offer: only f16/q8_0/q4_0 have an FA-AMD kernel, turbo only where the
    /// model supports it. A type already selected stays listed so the field is not blank.
    static func kvTypeChoices(modelPath: String, selected: [String]) -> [String] {
        kvTypeChoices(supportsTurbo: !isAppleSilicon && !modelPath.isEmpty && modelSupportsTurboKV(at: modelPath),
                      selected: selected)
    }

    static func kvTypeChoices(supportsTurbo: Bool, selected: [String]) -> [String] {
        var types = ["f16", "q8_0", "q4_0"]
        if isAppleSilicon { return types }
        if supportsTurbo { types += ["turbo4", "turbo3"] }
        for t in selected where !types.contains(t) { types.append(t) }
        return types
    }

    static func contextLabel(_ tokens: Int) -> String {
        tokens >= 1048576 && tokens % 1048576 == 0 ? "\(tokens / 1048576)M" : "\(tokens / 1024)k"
    }

    /// The layout the engine's plan applies in llama-server, spelled out for llama-bench.
    private func dynamicMoeBenchmarkArguments(_ plan: AutoMemoryPlan) -> [String] {
        var args = ["-m", modelPath, "-ngl", "99", "-r", "2", "-fa", "1",
                    "-p", String(benchPPClamped), "-n", String(benchTGClamped),
                    "-ub", String(plan.ubatch), "-b", String(max(plan.ubatch, 2048))]
        if benchDepthClamped > 0 { args += ["-d", String(benchDepthClamped)] }
        switch plan.mode {
        case "dmoe": args += ["-ot", Self.expertsOnHostOverride, "--load-mode", "mlock"]
        case "dmoe_bounded": args += ["-ot", Self.expertsOnHostOverride, "--load-mode", "none"]
        case "legacy_offload": args += ["-ncmoe", String(plan.ncmoe), "--load-mode", "none"]
        default: break
        }
        if plan.kv != "f16" { args += ["-ctk", plan.kv, "-ctv", plan.kv] }
        return args
    }

    static let expertsOnHostOverride = #"\.ffn_(up|down|gate|gate_up)_exps\.weight=CPU"#

    /// Environment for llama-bench: under Dynamic MoE, what the plan sets in the engine.
    var benchmarkEnvironment: [String: String] {
        var env = environment
        guard usesAutoPlan, let plan = benchmarkPlan else { return env }
        env["GGML_SCHED_PREFETCH_EXPERTS"] = "1"
        env["GGML_CPU_NO_REPACK"] = "1"
        guard plan.usesDynamicMoE else { return env }
        env["TOSH_DMOE_CACHE_MIB"] = "auto"
        env["TOSH_DMOE_RESERVE_MIB"] = String(Int(plan.reserveMib))
        env["TOSH_DMOE_MIN_ARENA_MIB"] = String(Int(plan.minArenaMib))
        env["TOSH_DMOE_RARE_ROWS"] = "auto"
        env["TOSH_DMOE_RARE_TAIL"] = "0"
        if plan.mode == "dmoe_bounded", let warm = plan.product?.dmoe.warmBytes, warm > 0 {
            env["TOSH_DMOE_HOST_CACHE_MIB"] = String(warm / 1_048_576)
            // batches of up to 8 tokens stay in mixed execution; the bank has no bytes for the CPU backend
            env["GGML_OP_OFFLOAD_MIN_BATCH"] = "9"
            env["TOSH_DMOE_HOST_WARMUP_FILL_MIB"] = "max"
        }
        return env
    }

    /// Workload sizes kept within what llama-bench accepts and a Mac can finish.
    var benchPPClamped: Int { min(max(benchPP, 16), 32768) }
    var benchTGClamped: Int { min(max(benchTG, 16), 8192) }
    var benchDepthClamped: Int { min(max(benchDepth, 0), 32768) }

    /// Human-readable name of the GPU a run actually used, for the benchmark
    /// record. Resolves the macOS-picked default to its real device name.
    var gpuLabel: String {
        let gpus = ServerController.availableGPUs()
        // Only the non-default mode is named, so old records stay comparable.
        let mode = effectiveSplitMode == "tensor" ? " · tensor" : ""
        if gpuList.count >= 2 { return "Split · \(gpuList.count) GPUs\(mode)" }
        if multiGPU {
            let discrete = gpus.filter { !$0.isIntegrated }.count
            let limit = discrete > 0 ? discrete : gpus.count
            let n = multiGPUCount > 0 ? min(multiGPUCount, limit) : limit
            return "Split · \(max(2, n)) GPUs\(mode)"
        }
        if gpuIndex >= 0 { return gpus.first { $0.index == gpuIndex }?.name ?? "GPU \(gpuIndex)" }
        return MTLCreateSystemDefaultDevice()?.name ?? "default"
    }

    /// Web chat UI bundled with the app (served via llama-server --path). The rebranded
    /// llama.cpp UI wins; the basic console stays as fallback.
    static var chatUIPath: String? {
        guard let res = Bundle.main.resourceURL else { return nil }
        for name in ["web-ui", "test-ui"] {
            let dir = res.appendingPathComponent(name).path
            if FileManager.default.fileExists(atPath: dir + "/index.html") { return dir }
        }
        return nil
    }

    /// The bundled web chat, starting in a new browser with the app's own image and PDF settings.
    static var chatUIArgs: [String] {
        guard let ui = chatUIPath else { return [] }
        let d = UserDefaults.standard
        let megapixels = d.object(forKey: SettingsKeys.chatMaxImageMegapixels) == nil
            ? 1 : d.double(forKey: SettingsKeys.chatMaxImageMegapixels)
        var config: [String: Any] = ["pdfAsImage": d.bool(forKey: SettingsKeys.chatPDFAsImages),
                                     "maxImageMPixels": megapixels]
        var tiles: [String] = []
        if !MapBase.style.isEmpty { config["mapStyle"] = MapBase.style }
        if let folder = MapBase.folder, !MapBase.regions.isEmpty {
            tiles = ["--tiles-path", folder.path]
            config["mapRegions"] = MapBase.regions.map { "/tiles/" + ($0.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? $0) }
                .joined(separator: ",")
            if !MapBase.labels { config["mapLabels"] = false }
        }
        guard let data = try? JSONSerialization.data(withJSONObject: config, options: [.sortedKeys]) else {
            return ["--path", ui] + tiles
        }
        return ["--path", ui, "--ui-config", String(decoding: data, as: UTF8.self)] + tiles
    }

    var environment: [String: String] {
        var env = ProcessInfo.processInfo.environment
        env.merge(EngineExtensions.environment()) { $1 }
        env.merge(SymPyToolsService.engineEnvironment(MCPServerStore.load())) { $1 }
        // Finder-launched apps inherit a minimal PATH. Video input is decoded by
        // llama.cpp through ffmpeg/ffprobe, so expose their standard macOS locations.
        env["PATH"] = VideoRuntimeAvailability.augmentedPath(env["PATH"])
        // The engine logs this, so a log pasted from a bug report identifies the
        // app build even when the engine binary is older than the app.
        env["TOSH_APP_VERSION"] = AppInfo.version
        // the engine's memory plan keeps its own share of the card unless the user set one
        if vramReserveMB > 0 { env["GGML_METAL_VRAM_RESERVE_MB"] = String(vramReserveMB) }
        // Physical GPU selection (consumed by the patched Metal backend, which maps
        // these to MTLCopyAllDevices() — the same order as the app's GPU picker).
        let gpus = ServerController.availableGPUs()
        if gpuList.count >= 2 {
            // Split across exactly these GPUs; slot i maps to the i-th listed index.
            env["GGML_METAL_DEVICE_LIST"] = gpuList.map(String.init).joined(separator: ",")
        } else if multiGPU {
            // Split across N GPUs. Fewer than all lets the user trade prompt speed
            // (more GPUs) for generation speed (fewer, less cross-card sync). 0 = all.
            // Integrated iGPUs don't count: the engine skips them when mapping slots.
            let discrete = gpus.filter { !$0.isIntegrated }.count
            let limit = discrete > 0 ? discrete : gpus.count
            let n = multiGPUCount > 0 ? min(multiGPUCount, limit) : limit
            env["GGML_METAL_DEVICES"] = String(max(2, n))
        } else if gpuIndex >= 0 {
            // Pin the engine to one physical GPU by index.
            env["GGML_METAL_DEVICE_INDEX"] = String(gpuIndex)
        }
        // The backend forces shared buffers for external GPUs, which streams weights
        // over Thunderbolt every op. Auto-override when a selected card is external;
        // the manual toggle covers the case where macOS picked the GPU.
        let splittingList = gpuList.count >= 2
        let selectedExternal = !multiGPU && !splittingList && gpuIndex >= 0
            && gpus.first { $0.index == gpuIndex }?.isExternal == true
        let anyExternalInSplit = (multiGPU && !splittingList && gpus.contains { $0.isExternal })
            || (splittingList && gpus.contains { gpuList.contains($0.index) && $0.isExternal })
        if forcePrivateBuffers || selectedExternal || anyExternalInSplit {
            env["GGML_METAL_SHARED_BUFFERS_DISABLE"] = "1"
        }
        if effectiveFaAmd { env["TOSH_FA_AMD"] = "1" }
        // Only a tensor split reduces across cards, which is the copy the bridge speeds up.
        // A layer split has nothing for it to carry.
        if mgpuPeer && isSplitting && effectiveSplitMode == "tensor" { env["TOSH_MGPU_PEER"] = "1" }
        if mgpuEvents && isSplitting { env["TOSH_MGPU_EVENTS"] = "1" }
        // Groups only mean anything inside a tensor split, and only when they are
        // smaller than the split itself and divide it evenly.
        if effectiveSplitMode == "tensor", let g = effectiveSplitGroupSize {
            env["TOSH_MGPU_TENSOR_GROUP"] = String(g)
            // The default queue cap blocks the scheduler on one full group and stops the
            // prompt from pipelining into the next; a single GPU loses a little with it.
            env["TOSH_MTL_QUEUE_DEPTH"] = "256"
        }
        // A DFlash draft runs its selector over the target's logits, so a head split by
        // vocabulary leaves no card holding a whole row and the engine aborts. Keep the head
        // on every card for that pairing; it costs its size per card and nothing otherwise.
        if isSplitting, effectiveSplitMode == "tensor",
           dflashSelection(modelPath: modelPath, ncmoe: ncmoe) != nil {
            env["TOSH_MIRROR_OUTPUT_HEAD"] = "1"
        }
        // Router mode has no single ncmoe (it's per-model, in the INI); the envs are
        // no-ops for dense models anyway.
        if usesAutoPlan {
            // --dynamic-moe runs the plan; a forced mode or the retry without it rides on TOSH_AUTO
            if planWithoutDMoE { env["TOSH_AUTO"] = "nodmoe" } else if executionMode == "dmoe" { env["TOSH_AUTO"] = "dmoe" }
            env["TOSH_AUTO_KV"] = autoKVMode
            // Auto falls back to turbo4 only where F16 and Q8 leave the experts on the CPU
            if autoKVMode == "auto", !Self.isAppleSilicon, Self.modelSupportsTurboKV(at: modelPath) {
                env["TOSH_AUTO_KV_TURBO4"] = "1"
            }
            if dynamicMoeLeanRAM { env["TOSH_AUTO_HOST_BANK"] = "lean" }
            env["TOSH_AUTO_PLAN_FILE"] = AutoMemoryPlan.planURL(port: port).path
        } else if prefetchExperts && ((ncmoe > 0 && !manualFullGPU) || routerMode) {
            // At/above the measured cliff the prefetch overlap collapses and stalls the
            // GPU, so stay below it. Router mode has no single ncmoe to compare.
            let cliff = Self.recalledPrefetchCliff(forModel: modelPath)
            if routerMode || cliff == nil || ncmoe < cliff! {
                env["GGML_SCHED_PREFETCH_EXPERTS"] = "1"
                env["GGML_CPU_NO_REPACK"] = "1"
            }
        }
        // KEY=VALUE tokens from Extra arguments become env vars (e.g. the GCN/Vega
        // wave64 safe-mode flag). Applied last so the user can override the above.
        for (k, v) in extraArgTokens.env { env[k] = v }
        return env.compactMapValues { $0 }
    }

    /// Metal concurrency is stable and faster on Apple Silicon, but it corrupts
    /// output on discrete AMD GPUs (Intel Macs / Hackintosh), where it must stay off.
    static let isAppleSilicon: Bool = {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        sysctlbyname("hw.optional.arm64", &value, &size, nil, 0)
        return value == 1
    }()



    /// Default engine: the one bundled with the app (portable); falls back to the dev checkout.
    static var defaultBinary: String {
        // Cached: view bodies reach this through fromDefaults(), and hitting the
        // filesystem on every render shows up as lag.
        if let resolved = cachedDefaultBinary { return resolved }
        if let bundled = Bundle.main.resourceURL?.appendingPathComponent("bin/llama-server").path,
           FileManager.default.fileExists(atPath: bundled) {
            cachedDefaultBinary = bundled
            return bundled
        }
        // patched master build: supports recent architectures (qwen35moe / Qwen 3.6)
        let fallback = NSString(string: "~/dev/repositorios/llama.cpp/build/bin/llama-server").expandingTildeInPath
        cachedDefaultBinary = fallback
        return fallback
    }

    nonisolated(unsafe) private static var cachedDefaultBinary: String?

    /// The engine to launch. "bundled" resolves against the running bundle, so two
    /// installs sharing this defaults domain each use their own binary.
    static var engineKind: String {
        let d = UserDefaults.standard
        if let kind = d.string(forKey: SettingsKeys.engineKind) { return kind }
        // Migration: the kind used to be implied by a stored absolute path. A path
        // into any bundle (including the retired turbo engine) becomes "bundled".
        let legacy = d.string(forKey: SettingsKeys.serverBinary) ?? ""
        let kind = legacy.isEmpty || legacy.contains("/Contents/Resources/bin") ? "bundled" : "custom"
        d.set(kind, forKey: SettingsKeys.engineKind)
        if kind == "bundled" { d.removeObject(forKey: SettingsKeys.serverBinary) }
        return kind
    }

    /// Path of the engine to launch, resolved from the kind at read time.
    static func resolvedBinary() -> String {
        if engineKind == "custom" {
            let custom = UserDefaults.standard.string(forKey: SettingsKeys.serverBinary) ?? ""
            if !custom.isEmpty { return custom }
        }
        return defaultBinary
    }

    /// gpuList is persisted as a comma-separated string so @AppStorage can bind it.
    static func gpuList(fromCSV csv: String?) -> [Int] {
        (csv ?? "").split(separator: ",").compactMap { Int($0.trimmingCharacters(in: .whitespaces)) }
    }

    /// Reads persisted settings (same keys as the views' @AppStorage).
    static func fromDefaults() -> ServerSettings {
        let d = UserDefaults.standard
        func int(_ key: String, _ def: Int) -> Int { d.object(forKey: key) == nil ? def : d.integer(forKey: key) }
        func bool(_ key: String, _ def: Bool) -> Bool { d.object(forKey: key) == nil ? def : d.bool(forKey: key) }
        return ServerSettings(
            serverBinary: resolvedBinary(),
            modelPath: d.string(forKey: SettingsKeys.modelPath) ?? "",
            port: int(SettingsKeys.port, 8080),
            ngl: int(SettingsKeys.ngl, 99),
            ncmoe: int(SettingsKeys.ncmoe, 0),
            ctx: int(SettingsKeys.ctx, 16384),
            contextAutomatic: bool(SettingsKeys.contextAutomatic, false),
            threads: int(SettingsKeys.threads, HardwareInfo.defaultThreads),
            flashAttn: d.string(forKey: SettingsKeys.flashAttn) ?? "auto",
            noMmap: bool(SettingsKeys.noMmap, true),
            jinja: bool(SettingsKeys.jinja, true),
            vramReserveMB: int(SettingsKeys.vramReserve, 0),
            gpuIndex: int(SettingsKeys.gpuIndex, -1),
            gpuList: gpuList(fromCSV: d.string(forKey: SettingsKeys.gpuList)),
            extraArgs: d.string(forKey: SettingsKeys.extraArgs) ?? "",
            embeddings: bool(SettingsKeys.embeddings, false),
            agentToolsEnabled: bool(SettingsKeys.agentToolsEnabled, false),
            sympyEnabled: bool(SettingsKeys.sympyEnabled, false),
            scientificEnabled: bool(SettingsKeys.scientificEnabled, false),
            mathAgentEnabled: bool(SettingsKeys.mathAgentEnabled, false),
            uiMcpProxy: bool(SettingsKeys.uiMcpProxy, false),
            toolsRuntime: (d.string(forKey: SettingsKeys.toolsRuntime) ?? "")
                .trimmingCharacters(in: .whitespaces),
            cacheTypeK: Self.sanitizedKV(d.string(forKey: SettingsKeys.cacheTypeK), default: "f16"),
            cacheTypeV: Self.sanitizedKV(d.string(forKey: SettingsKeys.cacheTypeV), default: "f16"),
            mlock: bool(SettingsKeys.mlock, false),
            cacheRAM: int(SettingsKeys.cacheRAM, 2048),
            reasoningInline: bool(SettingsKeys.reasoningInline, false),
            defaultReasoning: d.string(forKey: SettingsKeys.serverDefaultReasoning) ?? "model",
            // -1 is "same as the chat": the web chat and API clients get the in-app chat's limit
            defaultMaxTokens: int(SettingsKeys.serverDefaultMaxTokens, -1) < 0
                ? int(SettingsKeys.chatMaxTokens, ChatStore.defaultMaxTokens) : int(SettingsKeys.serverDefaultMaxTokens, -1),
            parallelSlots: int(SettingsKeys.parallelSlots, 1),
            separateKV: bool(SettingsKeys.separateKV, false),
            apiKeyEnabled: bool(SettingsKeys.apiKeyEnabled, false),
            localNetworkDiscovery: bool(SettingsKeys.localNetworkDiscovery, false),
            specMTP: bool(SettingsKeys.specMTP, false),
            faAmd: bool(SettingsKeys.faAmd, defaultFaAmd),
            prefetchExperts: bool(SettingsKeys.prefetchExperts, true),
            ubatch: int(SettingsKeys.ubatch, 0),
            routerMode: bool(SettingsKeys.routerMode, false),
            routerModelsMax: int(SettingsKeys.routerModelsMax, 1),
            persistCache: bool(SettingsKeys.persistCache, false),
            multiGPU: bool(SettingsKeys.multiGPU, false),
            multiGPUCount: int(SettingsKeys.multiGPUCount, 0),
            splitMode: d.string(forKey: SettingsKeys.splitMode) ?? "layer",
            splitGroupSize: d.integer(forKey: SettingsKeys.splitGroupSize),
            mgpuEvents: bool(SettingsKeys.mgpuEvents, true),
            mgpuPeer: bool(SettingsKeys.mgpuPeer, true),
            forcePrivateBuffers: bool(SettingsKeys.forcePrivateBuffers, false),
            cacheReuse: bool(SettingsKeys.cacheReuse, true),
            loadVision: bool(SettingsKeys.loadVision, true),
            imageMaxTokens: int(SettingsKeys.imageMaxTokens, 0),
            benchPP: int(SettingsKeys.benchPP, 512),
            benchTG: int(SettingsKeys.benchTG, 128),
            benchDepth: int(SettingsKeys.benchDepth, 0),
            dynamicMoeEnabled: bool(SettingsKeys.dynamicMoeEnabled, false),
            executionMode: d.string(forKey: SettingsKeys.executionMode) ?? "auto",
            autoKVMode: d.string(forKey: SettingsKeys.autoKVMode) ?? "auto",
            dynamicMoeLeanRAM: bool(SettingsKeys.dynamicMoeLeanRAM, false))
    }

    /// True when the model's attention head dim exceeds 256 (Gemma 4's global layers
    /// use key_length 512).
    nonisolated static func modelHasBigHeadDim(at path: String) -> Bool {
        (GGUFMetadataCache.metadata(at: path)?.uint32(forSuffix: "attention.key_length") ?? 0) > 256
    }

    nonisolated static func modelSupportsTurboKV(at path: String) -> Bool {
        guard let metadata = GGUFMetadataCache.metadata(at: path) else { return false }
        let keyLength = metadata.uint32(forSuffix: "attention.key_length") ??
            metadata.uint32(forSuffix: "attention.key_length_mla") ?? {
            guard let embedding = metadata.uint32(forSuffix: "embedding_length"),
                  let heads = metadata.uint32(forSuffix: "attention.head_count"), heads > 0,
                  embedding % heads == 0 else { return nil }
            return embedding / heads
        }()
        let valueLength = metadata.uint32(forSuffix: "attention.value_length") ??
            metadata.uint32(forSuffix: "attention.value_length_mla") ?? keyLength

        guard let keyLength, let valueLength, keyLength > 0, valueLength > 0 else { return false }
        let sharedPadded = ((max(keyLength, valueLength) + 127) / 128) * 128
        return [128, 256, 384, 512, 640].contains(sharedPadded)
    }

    nonisolated static func modelUsesMLA(at path: String) -> Bool {
        guard let metadata = GGUFMetadataCache.metadata(at: path) else { return false }
        return metadata.uint32(forSuffix: "attention.key_length_mla") != nil ||
            metadata.uint32(forSuffix: "attention.value_length_mla") != nil
    }

    var kvNeedsFlashAttention: Bool {
        // the plan may pick a quantized cache, and it was measured with flash attention on
        usesAutoPlan || launchKV.k != "f16" || launchKV.v != "f16"
    }

    /// Quantized KV requires FA, so it stays forced. Elsewhere the AMD kernel rides
    /// on "auto": an explicit "1" would drop uncovered models to the CPU fallback.
    var launchFlashAttn: String {
        kvNeedsFlashAttention ? "1" : (effectiveFaAmd ? "auto" : flashAttn)
    }

    /// The user's AMD Flash-Attention choice. Quantized KV may still force
    /// normal Flash Attention when this is off.
    var effectiveFaAmd: Bool {
        faAmd
    }

    /// MoE only: measured up to twice the prefill with experts on CPU (one expert
    /// upload per batch instead of per 512 tokens) and ~10% with the model whole on
    /// the card. A dense model measures slower with it, so it stays gated.
    /// Dynamic MoE gains the most: on a 35B A3B its prefill went 317 to 1088 t/s from
    /// 512 to 2048, against 455 to 862 for the same model on plain expert offload.
    var effectiveUbatch: Int? {
        guard ubatch > 0 else { return nil }
        guard routerMode || Self.modelIsMoE(at: modelPath) else { return nil }
        return ubatch
    }
    /// Native `--reasoning` / `--reasoning-effort` defaults for requests that set none;
    /// replaces deprecated `--chat-template-kwargs {"enable_thinking":...}` CLI overrides.
    var defaultReasoningOptionPairs: [(key: String, value: String)] {
        switch defaultReasoning {
        case "off": return [("reasoning", "off")]
        case "low", "medium", "high": return [("reasoning", "on"), ("reasoning-effort", defaultReasoning)]
        default: return []
        }
    }

    /// Simulates `llama.cpp` reasoning/effort state over `pairs` and emits only non-conflicting defaults.
    func defaultReasoningOptions(overriddenBy pairs: [(key: String, value: String)]) -> [(key: String, value: String)] {
        let base = defaultReasoningOptionPairs
        guard !base.isEmpty else { return [] }

        enum ThinkingState: Equatable { case unset, on, off, auto, templateNull, invalid }
        enum EffortState: Equatable { case unset, active(String), off, cleared }

        var thinking: ThinkingState = .unset
        var effort: EffortState = .unset

        func classifyEffort(_ raw: String, allowDefaultKeyword: Bool) -> EffortState {
            if allowDefaultKeyword, raw == "default" { return .cleared }
            if raw == "off" || raw == "none" { return .off }
            return .active(raw)
        }

        for pair in pairs {
            switch pair.key {
            case "reasoning":
                if ["on", "enabled", "true", "1"].contains(pair.value) {
                    thinking = .on
                } else if ["off", "disabled", "false", "0"].contains(pair.value) {
                    thinking = .off
                } else if ["auto", "-1"].contains(pair.value) {
                    thinking = .auto
                } else {
                    thinking = .invalid
                }
            case "reasoning-effort":
                effort = classifyEffort(pair.value, allowDefaultKeyword: true)
            case "chat-template-kwargs":
                guard let data = pair.value.data(using: .utf8),
                      let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
                else {
                    thinking = .invalid
                    continue
                }
                if let val = dict["enable_thinking"] {
                    if val is NSNull {
                        thinking = .templateNull
                    } else if CFGetTypeID(val as AnyObject) == CFBooleanGetTypeID(), let b = val as? Bool {
                        thinking = b ? .on : .off
                    } else {
                        thinking = .invalid
                    }
                }
                if let val = dict["reasoning_effort"] {
                    if val is NSNull {
                        effort = .cleared
                    } else if let str = val as? String {
                        effort = classifyEffort(str, allowDefaultKeyword: false)
                    } else {
                        effort = .active("\(val)")
                    }
                }
            default:
                break
            }
        }

        if thinking == .invalid { return [] }

        if defaultReasoning == "off" {
            guard thinking == .unset else { return [] }
            if case .active = effort { return [] }
            return [("reasoning", "off")]
        }

        var out: [(key: String, value: String)] = []
        if thinking == .unset {
            out.append(("reasoning", effort == .off ? "off" : "on"))
        }
        if effort == .unset, thinking == .unset || thinking == .on {
            out.append(("reasoning-effort", defaultReasoning))
        }
        return out
    }
    /// The engine plans memory: MoE models under Auto or forced Dynamic MoE, on one GPU.
    var usesAutoPlan: Bool {
        dynamicMoeEnabled && (executionMode == "auto" || executionMode == "dmoe")
            && !routerMode && !isSplitting && Self.modelIsMoE(at: modelPath)
    }
    /// Full GPU chosen by hand: no expert offload, even where Auto would reject the headroom.
    var manualFullGPU: Bool { dynamicMoeEnabled && executionMode == "full" }
    /// Cache types the launch passes itself; under the plan the engine picks them.
    var launchKV: (k: String, v: String) {
        if manualFullGPU {
            let kv = autoKVMode == "auto" ? "f16" : autoKVMode
            return (kv, kv)
        }
        return (cacheTypeK, cacheTypeV)
    }

    /// Resolves DFlash against the same physical GPU selection and memory reserve
    /// that will be passed to the engine. A nil plan means metadata or hardware is
    /// unavailable; a plan with nil layers means DFlash cannot fit safely.
    var selectedGPUIndices: Set<Int> {
        let gpus = ServerController.availableGPUs()
        if gpuList.count >= 2 { return Set(gpuList) }
        if multiGPU {
            let eligible = gpus.filter { !$0.isIntegrated }
            let pool = eligible.isEmpty ? gpus : eligible
            let count = multiGPUCount > 0 ? min(multiGPUCount, pool.count) : pool.count
            return Set(pool.prefix(count).map(\.index))
        }
        if gpuIndex >= 0 { return [gpuIndex] }
        if let gpu = gpus.filter({ !$0.isIntegrated }).max(by: { $0.vramMB < $1.vramMB })
            ?? gpus.max(by: { $0.vramMB < $1.vramMB }) {
            return [gpu.index]
        }
        return []
    }

    func dflashMemoryPlan(modelPath: String, draftPath: String, ncmoe: Int,
                          honorReserve: Bool = true) -> DflashMemoryPlan? {
        let gpus = ServerController.availableGPUs()
        let indices = selectedGPUIndices
        let selected = gpus.filter { indices.contains($0.index) }
        guard !selected.isEmpty else { return nil }

        guard let baseBytes = (try? FileManager.default.attributesOfItem(atPath: modelPath)[.size] as? NSNumber)?.doubleValue,
              let draftBytes = (try? FileManager.default.attributesOfItem(atPath: draftPath)[.size] as? NSNumber)?.doubleValue else {
            return nil
        }
        let baseLayers = Int(Self.ggufUInt32("block_count", at: modelPath) ?? 0)
        let repeatingDraftLayers = Int(Self.ggufUInt32("block_count", at: draftPath) ?? 0)
        guard baseLayers > 0, repeatingDraftLayers > 0 else { return nil }

        let headsKV = Double(Self.ggufUInt32("attention.head_count_kv", at: draftPath) ?? 0)
        let keyLength = Double(Self.ggufUInt32("attention.key_length", at: draftPath) ?? 0)
        let valueLength = Double(Self.ggufUInt32("attention.value_length", at: draftPath) ?? 0)
        guard headsKV > 0, keyLength > 0, valueLength > 0 else { return nil }
        // q8_0 stores 32 values plus a 16-bit scale in each 34-byte block.
        let q8BytesPerElement = 34.0 / 32.0
        let draftKVBytesPerToken = Double(repeatingDraftLayers) * headsKV
            * (keyLength + valueLength) * q8BytesPerElement
        let mainKVScale = (Estimator.kvTypeScale(cacheTypeK) + Estimator.kvTypeScale(cacheTypeV)) / 2
        let vramGB = Double(selected.reduce(0) { $0 + $1.vramMB }) / 1024
        let reserveGB = honorReserve
            ? Double(selected.reduce(0) { $0 + Self.effectiveVramReserveMB(vramReserveMB, vramMB: $1.vramMB) }) / 1024 : 0
        return DflashMemoryPlanner.plan(
            vramGB: vramGB, reserveGB: reserveGB,
            baseFileGB: baseBytes / 1_073_741_824, baseLayers: baseLayers, ncmoe: ncmoe,
            ctx: ctx, mainKVScale: mainKVScale,
            draftFileGB: draftBytes / 1_073_741_824, draftLayers: repeatingDraftLayers + 1,
            draftKVBytesPerToken: draftKVBytesPerToken)
    }

    private func dflashSelection(modelPath: String, ncmoe: Int) -> (draft: String, ngld: Int)? {
        guard let draft = Self.dflashDraftPath(forModel: modelPath) else { return nil }
        switch Self.dflashMode(forModel: modelPath) {
        case .off:
            return nil
        case .auto:
            guard DflashPolicy.autoEligible(isMoE: Self.modelIsMoE(at: modelPath), ncmoe: ncmoe),
                  let layers = dflashMemoryPlan(modelPath: modelPath, draftPath: draft,
                                                ncmoe: ncmoe)?.gpuLayers else { return nil }
            return (draft, layers)
        case .forced:
            let layers = dflashMemoryPlan(modelPath: modelPath, draftPath: draft,
                                          ncmoe: ncmoe, honorReserve: false)?.gpuLayers ?? 0
            return (draft, layers)
        }
    }

    var dflashPlanSummary: String {
        guard let draft = Self.dflashDraftPath(forModel: modelPath) else { return "not installed" }
        let mode = Self.dflashMode(forModel: modelPath)
        guard mode != .off else { return "off by user" }
        guard let plan = dflashMemoryPlan(modelPath: modelPath, draftPath: draft, ncmoe: ncmoe,
                                          honorReserve: mode == .auto) else {
            return "off (metadata or GPU capacity unavailable)"
        }
        let need = (plan.estimatedVRAMGB * 100).rounded() / 100
        let budget = (plan.budgetGB * 100).rounded() / 100
        guard let layers = plan.gpuLayers else {
            return "off by memory planner (need \(need) GiB, budget \(budget) GiB)"
        }
        return "\(mode.rawValue), ngld=\(layers) (estimated \(need) / \(budget) GiB budget)"
    }

    var benchmarkFlashAttentionRoute: String {
        if effectiveFaAmd { return "amd-gpu" }
        if flashAttn == "on" || kvNeedsFlashAttention { return "standard-cpu" }
        if flashAttn == "auto" { return "standard-auto" }
        return "off"
    }

    var benchmarkFlashAttentionLabel: String {
        switch benchmarkFlashAttentionRoute {
        case "amd-gpu": return "AMD Flash Attention (GPU)"
        case "standard-cpu": return "standard Flash Attention (CPU)"
        case "standard-auto": return "standard Flash Attention (auto)"
        default: return "off"
        }
    }

    /// Whether a GGUF ships the MTP (multi-token prediction) head. Quantizers often strip
    /// the head and keep `nextn_predict_layers`, at 0 or at its original count, so the
    /// tensors decide: the server cannot draft from a head the file does not carry.
    nonisolated static func modelHasMTP(at path: String) -> Bool {
        if ggufUInt32("nextn_predict_layers", at: path) == 0 { return false }
        return GGUFMetadataCache.hasNextNTensor(at: path)
    }

    /// Strips what only names a build of the same model: quant, precision, shard and the
    /// markers that say "this file is the MTP head". What is left identifies the model.
    nonisolated static func mtpStem(_ fileName: String) -> String {
        var s = fileName.lowercased()
        if s.hasSuffix(".gguf") { s = String(s.dropLast(5)) }
        s = s.replacingOccurrences(of: ".mtp.", with: "-mtp-")
        if s.hasSuffix(".mtp") { s = String(s.dropLast(4)) + "-mtp" }

        var parts = s.split(separator: "-").map(String.init)
        let marker = { (t: String) -> Bool in
            if ["ud", "mtp", "nextn", "shared", "draft", "of", "f16", "f32", "bf16", "mxfp4",
                "xl", "xs", "s", "m", "l", "k"].contains(t) { return true }
            return t.range(of: #"^((i?q\d+(_[a-z0-9]+)*)|(\d{5}))$"#, options: .regularExpression) != nil
        }
        while let first = parts.first, marker(first) { parts.removeFirst() }
        while let last = parts.last, marker(last) { parts.removeLast() }
        return parts.joined(separator: "-")
    }

    /// A head must describe the same model, or the server aborts once it starts drafting.
    nonisolated static func mtpHeadMatches(head: String, model: String) -> Bool {
        // An unreadable header proves nothing: the name already tied the two files together,
        // so only a header that disagrees rejects the candidate.
        if let headArch = ggufString("general.architecture", at: head),
           let baseArch = ggufString("general.architecture", at: model),
           headArch != baseArch, headArch != baseArch + "_assistant" {
            return false
        }
        if let headEmbd = ggufUInt32("embedding_length", at: head),
           let baseEmbd = ggufUInt32("embedding_length", at: model), headEmbd != baseEmbd {
            return false
        }
        if let headVocab = ggufUInt32("vocab_size", at: head),
           let baseVocab = ggufUInt32("vocab_size", at: model), headVocab != baseVocab {
            return false
        }
        // a model that carries its own head is as large as its sibling, a head is a fraction of it
        if ggufUInt32("nextn_predict_layers", at: head) != nil || ggufString("general.architecture", at: head) != nil,
           let headSize = GGUFFile.totalSize(at: head), let baseSize = GGUFFile.totalSize(at: model),
           headSize > baseSize / 2 {
            return false
        }
        if let layers = ggufUInt32("nextn_predict_layers", at: head) {
            return layers >= 1
        }
        return true
    }

    /// Finds the MTP head of a model: beside it, or in the `MTP/` folder the upstream
    /// repackagers ship. Names vary (`mtp-<model>.gguf`, `<model>.mtp.gguf`, `<model>-MTP-Q8_0`),
    /// so the file name only proposes a candidate and the header decides.
    /// The MTP head samples its draft and the target verifies it by rejection: with a temperature
    /// above zero more of the draft is accepted, and at zero it is the same as taking the argmax.
    nonisolated static let mtpSamplingArgs = ["--spec-draft-sampling", "probabilistic"]

    /// Every head file that describes this model, sorted by name.
    nonisolated static func mtpHeadCandidates(forModel modelPath: String) -> [String] {
        guard !modelPath.isEmpty, !GGUFFile.isDraft(modelPath) else { return [] }
        let modelURL = URL(fileURLWithPath: modelPath)
        let dir = modelURL.deletingLastPathComponent()
        let modelStem = mtpStem(modelURL.lastPathComponent)

        let fm = FileManager.default
        var files: [URL] = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
        // the folder's real name only: on a case-insensitive volume "MTP" and "mtp" are the same files
        for sub in files where sub.lastPathComponent.lowercased() == "mtp"
            && (try? sub.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true {
            files += (try? fm.contentsOfDirectory(at: sub, includingPropertiesForKeys: nil)) ?? []
        }

        return files.filter { file in
            guard file.pathExtension.lowercased() == "gguf", file.path != modelPath else { return false }
            let name = file.lastPathComponent.lowercased()
            let looksLikeHead = name.hasPrefix("mtp-") || name.contains(".mtp.")
                || name.contains("-mtp-") || name.hasSuffix("-mtp.gguf") || name.contains("nextn")
            guard looksLikeHead else { return false }
            let stem = mtpStem(file.lastPathComponent)
            guard stem == modelStem || modelStem.hasPrefix(stem) || stem.hasPrefix(modelStem) else { return false }
            return mtpHeadMatches(head: file.path, model: modelPath)
        }
        .map(\.path)
        .sorted { URL(fileURLWithPath: $0).lastPathComponent < URL(fileURLWithPath: $1).lastPathComponent }
    }

    nonisolated static func mtpDraftPath(forModel modelPath: String) -> String? {
        let candidates = mtpHeadCandidates(forModel: modelPath)
        if let chosen = mtpChosenHead(forModel: modelPath), candidates.contains(chosen) { return chosen }
        let modelStem = mtpStem(URL(fileURLWithPath: modelPath).lastPathComponent)
        let exact = candidates.filter { mtpStem(URL(fileURLWithPath: $0).lastPathComponent) == modelStem }
        let pool = exact.isEmpty ? candidates : exact
        guard pool.count <= 1 else {
            // several heads describe this model and nothing says which build to draft with:
            // picking one silently would ship a head the user did not choose
            AppLog.server.error("MTP: \(pool.count) heads match \(URL(fileURLWithPath: modelPath).lastPathComponent), none selected")
            return nil
        }
        return pool.first
    }

    nonisolated static func mtpChosenHead(forModel path: String) -> String? {
        (UserDefaults.standard.dictionary(forKey: SettingsKeys.mtpHeadByModel) as? [String: String])?[path]
    }

    nonisolated static func setMTPHead(_ head: String?, forModel path: String) {
        var heads = UserDefaults.standard.dictionary(forKey: SettingsKeys.mtpHeadByModel) as? [String: String] ?? [:]
        heads[path] = head
        UserDefaults.standard.set(heads, forKey: SettingsKeys.mtpHeadByModel)
    }

    /// Draft width for this model on this card. Flash-Next verifies three tokens faster than
    /// four, so it keeps a width of its own. On AMD the verify pass grows faster than the
    /// accepted tokens past two drafts on 32-lane cards and past one on 64-lane cards; other
    /// GPUs keep the engine default. A user width in the extra arguments wins, because those
    /// are appended after these.
    nonisolated static func mtpDraftWidth(forModel path: String, gpuArchitecture: String?) -> Int? {
        if ggufString("general.architecture", at: path) == "qwen4exp" { return 2 }
        guard let arch = gpuArchitecture else { return nil }
        if arch == "GCN / Vega" { return 1 }
        if arch.hasPrefix("RDNA") { return 2 }
        return nil
    }

    nonisolated static func mtpDraftWidthArgs(forModel path: String, gpuArchitecture: String? = nil) -> [String] {
        mtpDraftWidth(forModel: path, gpuArchitecture: gpuArchitecture).map { ["--spec-draft-n-max", String($0)] } ?? []
    }

    /// Architecture shared by every card the server runs on, or nil when they differ.
    var selectedGPUArchitecture: String? {
        let indices = selectedGPUIndices
        let archs = Set(ServerController.availableGPUs().filter { indices.contains($0.index) }
            .map { GPUArchitectureClassifier.architecture(for: $0.name) ?? "" })
        guard archs.count == 1, let arch = archs.first, !arch.isEmpty else { return nil }
        return arch
    }

    nonisolated static func modelUsesMTP(at path: String) -> Bool {
        modelHasMTP(at: path) || mtpDraftPath(forModel: path) != nil
    }

    /// True when the model has a head to draft with, even one still waiting for the user to pick it.
    nonisolated static func modelOffersMTP(at path: String) -> Bool {
        modelHasMTP(at: path) || !mtpHeadCandidates(forModel: path).isEmpty
    }

    nonisolated static func mtpEnabled(forModel path: String) -> Bool {
        !(UserDefaults.standard.stringArray(forKey: SettingsKeys.mtpDisabledModels) ?? []).contains(path)
    }

    nonisolated static func setMTPEnabled(_ enabled: Bool, forModel path: String) {
        var disabled = Set(UserDefaults.standard.stringArray(forKey: SettingsKeys.mtpDisabledModels) ?? [])
        if enabled { disabled.remove(path) } else { disabled.insert(path) }
        UserDefaults.standard.set(Array(disabled), forKey: SettingsKeys.mtpDisabledModels)
    }

    /// True when the model's weights use a TurboQuant type (ggml_type 45/46). Read from
    /// the tensor types: these GGUFs carry no usable `general.file_type`. False on an
    /// unreadable header, so a model we can't parse is never blocked.
    nonisolated static func modelIsTurboQuantWeights(at path: String) -> Bool {
        GGUFMetadataCache.tensorFlags(at: path).hasTurboQuantTensor
    }

    /// First uint32 value for an exact GGUF metadata key or architecture suffix.
    nonisolated static func ggufUInt32(_ keySuffix: String, at path: String) -> UInt32? {
        GGUFMetadataCache.metadata(at: path)?.uint32(forSuffix: keySuffix)
    }

    /// String value for an exact GGUF metadata key.
    nonisolated static func ggufString(_ key: String, at path: String) -> String? {
        GGUFMetadataCache.metadata(at: path)?.string(for: key)
    }

    /// GPUs a tensor split can divide this model's experts among. Experts whose scales
    /// sit in their own tensor span two buffers, which the meta backend cannot divide.
    nonisolated static func tensorSplitLimit(forModel path: String) -> Int? {
        guard !path.isEmpty else { return nil }
        return GGUFMetadataCache.tensorFlags(at: path).hasExpertScaleTensor ? 1 : nil
    }

    /// True when the model is a Mixture-of-Experts (GGUF `<arch>.expert_count` > 0).
    /// Gates the `--n-cpu-moe` control, which a dense model ignores.
    nonisolated static func modelIsMoE(at path: String) -> Bool {
        GGUFMetadataCache.metadata(at: path)?.isMoE ?? false
    }

    /// Micro-batch sizes offered in the UI. 0 leaves the engine's own 512.
    nonisolated static let ubatchOptions = [0, 1024, 2048, 4096]

    nonisolated static func ubatchLabel(_ value: Int, loc: Localizer) -> String {
        value == 0 ? loc.t("512 (por defecto)", "512 (default)") : String(value)
    }

    /// Remembers the ncmoe the user settled on for a MoE model, so selecting
    /// that model again restores it instead of re-deriving the recommendation.
    nonisolated static func rememberNcmoe(_ value: Int, forModel path: String) {
        guard !path.isEmpty, modelIsMoE(at: path) else { return }
        var map = UserDefaults.standard.dictionary(forKey: SettingsKeys.ncmoeByModel) as? [String: Int] ?? [:]
        map[path] = value
        UserDefaults.standard.set(map, forKey: SettingsKeys.ncmoeByModel)
    }

    nonisolated static func recalledNcmoe(forModel path: String) -> Int? {
        (UserDefaults.standard.dictionary(forKey: SettingsKeys.ncmoeByModel) as? [String: Int])?[path]
    }

    /// Remembers the ncmoe at which the expert-prefetch overlap stalls the GPU; prefetch
    /// only runs below it. nil clears it, so a re-measuring sweep starts prefetch on.
    nonisolated static func rememberPrefetchCliff(_ value: Int?, forModel path: String) {
        guard !path.isEmpty else { return }
        var map = UserDefaults.standard.dictionary(forKey: SettingsKeys.prefetchCliffByModel) as? [String: Int] ?? [:]
        if let value { map[path] = value } else { map.removeValue(forKey: path) }
        UserDefaults.standard.set(map, forKey: SettingsKeys.prefetchCliffByModel)
    }

    nonisolated static func recalledPrefetchCliff(forModel path: String) -> Int? {
        (UserDefaults.standard.dictionary(forKey: SettingsKeys.prefetchCliffByModel) as? [String: Int])?[path]
    }

    /// Finds the multimodal projector (mmproj) paired with a model, if any.
    private static func mmprojPairKey(_ model: String, _ projector: String) -> String {
        model + "\u{1}" + projector
    }

    /// Records that `projector` failed to load with `model` (e.g. an unknown CLIP
    /// projector type), so `mmprojPath` won't auto-attach it again. Persistent.
    nonisolated static func recordIncompatibleMmproj(model: String, projector: String) {
        var list = UserDefaults.standard.stringArray(forKey: SettingsKeys.incompatibleMmproj) ?? []
        let key = mmprojPairKey(model, projector)
        if !list.contains(key) {
            list.append(key)
            UserDefaults.standard.set(list, forKey: SettingsKeys.incompatibleMmproj)
        }
    }

    nonisolated static func isIncompatibleMmproj(model: String, projector: String) -> Bool {
        (UserDefaults.standard.stringArray(forKey: SettingsKeys.incompatibleMmproj) ?? [])
            .contains(mmprojPairKey(model, projector))
    }

    nonisolated static func extraArgs(forModel path: String) -> String {
        (UserDefaults.standard.dictionary(forKey: SettingsKeys.extraArgsByModel) as? [String: String])?[path] ?? ""
    }

    nonisolated static func setExtraArgs(_ args: String, forModel path: String) {
        var map = UserDefaults.standard.dictionary(forKey: SettingsKeys.extraArgsByModel) as? [String: String] ?? [:]
        let trimmed = args.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { map.removeValue(forKey: path) } else { map[path] = trimmed }
        UserDefaults.standard.set(map, forKey: SettingsKeys.extraArgsByModel)
    }

    nonisolated static func mmprojOverride(forModel path: String) -> String? {
        (UserDefaults.standard.dictionary(forKey: SettingsKeys.mmprojOverride) as? [String: String])?[path]
    }

    nonisolated static func setMmprojOverride(_ projector: String?, forModel path: String) {
        var map = UserDefaults.standard.dictionary(forKey: SettingsKeys.mmprojOverride) as? [String: String] ?? [:]
        if let projector { map[path] = projector } else { map.removeValue(forKey: path) }
        UserDefaults.standard.set(map, forKey: SettingsKeys.mmprojOverride)
    }

    /// True only when both dims are readable and differ; unknown pairs pass.
    nonisolated static func mmprojIncompatible(model: String, projector: String) -> Bool {
        guard let embd = ggufUInt32("embedding_length", at: model),
              let proj = ggufUInt32("projection_dim", at: projector) else { return false }
        return proj != embd
    }

    /// Whether to offer the projector control for a model: it has a paired or
    /// pinned projector, an explicit choice (incl. off), a projector beside it that
    /// matches its dimension, or is a catalog vision model.
    nonisolated static func mightSupportVision(modelPath: String) -> Bool {
        if mmprojOverride(forModel: modelPath) != nil { return true }
        if mmprojPath(forModel: modelPath) != nil { return true }
        if !compatibleProjectors(forModel: modelPath).isEmpty { return true }
        let name = URL(fileURLWithPath: modelPath).lastPathComponent
        return Catalog.models.contains { $0.fileName == name && $0.isVision }
    }

    /// Whether a projector named after this model sits beside it, as a download saves it.
    nonisolated static func hasOwnProjector(forModel modelPath: String) -> Bool {
        func core(_ s: String) -> String {
            String(s.lowercased().replacingOccurrences(of: "mmproj", with: "").filter { $0.isLetter || $0.isNumber })
        }
        let url = URL(fileURLWithPath: modelPath)
        let mn = core(url.deletingPathExtension().lastPathComponent)
        guard !mn.isEmpty,
              let files = try? FileManager.default.contentsOfDirectory(at: url.deletingLastPathComponent(), includingPropertiesForKeys: nil)
        else { return false }
        return files.contains {
            $0.pathExtension.lowercased() == "gguf" && $0.lastPathComponent.lowercased().contains("mmproj")
                && core($0.deletingPathExtension().lastPathComponent) == mn
        }
    }

    /// Projectors beside the model whose output matches its embedding, by name. Auto-pairing
    /// also asks for a matching name, so these are the ones a user may pick by hand.
    nonisolated static func compatibleProjectors(forModel modelPath: String) -> [String] {
        guard !modelPath.isEmpty, let embd = ggufUInt32("embedding_length", at: modelPath) else { return [] }
        let dir = URL(fileURLWithPath: modelPath).deletingLastPathComponent()
        guard let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return [] }
        return files
            .filter { $0.pathExtension.lowercased() == "gguf" && $0.lastPathComponent.lowercased().contains("mmproj") }
            .filter { ggufUInt32("projection_dim", at: $0.path) == embd && !isIncompatibleMmproj(model: modelPath, projector: $0.path) }
            .map(\.path)
            .sorted { URL(fileURLWithPath: $0).lastPathComponent < URL(fileURLWithPath: $1).lastPathComponent }
    }

    /// The DFlash draft downloaded for a model, saved as `<model>.dflash.gguf`.
    nonisolated static func dflashDraftPath(forModel modelPath: String) -> String? {
        guard !modelPath.isEmpty else { return nil }
        let url = URL(fileURLWithPath: modelPath)
        let stem = url.deletingPathExtension().lastPathComponent
        let path = url.deletingLastPathComponent().appendingPathComponent("\(stem).dflash.gguf").path
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        return path
    }

    nonisolated static func dflashMode(forModel modelPath: String) -> DflashMode {
        let defaults = UserDefaults.standard
        if let raw = (defaults.dictionary(forKey: SettingsKeys.dflashModes) as? [String: String])?[modelPath],
           let mode = DflashMode(rawValue: raw) {
            return mode
        }
        let disabled = defaults.stringArray(forKey: SettingsKeys.dflashDisabled) ?? []
        return disabled.contains(modelPath) ? .off : .auto
    }

    nonisolated static func setDflashMode(_ mode: DflashMode, forModel modelPath: String) {
        var modes = UserDefaults.standard.dictionary(forKey: SettingsKeys.dflashModes) as? [String: String] ?? [:]
        modes[modelPath] = mode.rawValue
        UserDefaults.standard.set(modes, forKey: SettingsKeys.dflashModes)
    }

    nonisolated static func dflashEnabled(forModel modelPath: String) -> Bool {
        dflashMode(forModel: modelPath) != .off
    }

    nonisolated static func setDflashEnabled(_ on: Bool, forModel modelPath: String) {
        setDflashMode(on ? .auto : .off, forModel: modelPath)
    }

    /// The active DFlash draft: present on disk and not switched off for this model.
    nonisolated static func activeDflashDraft(forModel modelPath: String) -> String? {
        guard dflashEnabled(forModel: modelPath) else { return nil }
        return dflashDraftPath(forModel: modelPath)
    }

    /// A bf16 projector aborts the engine on a card without the Metal 3 family: the loader
    /// puts the weight in device memory and the scheduler then refuses to run it there.
    /// Keeping the tower on the CPU costs image-encode time and keeps vision working.
    nonisolated static func projectorNeedsCPU(_ mmproj: String) -> Bool {
        guard GGUFMetadataCache.tensorFlags(at: mmproj).hasBF16Tensor else { return false }
        return ServerController.availableGPUs().contains { !$0.isIntegrated && !$0.supportsBF16 }
    }

    nonisolated static func mmprojPath(forModel modelPath: String) -> String? {
        guard !modelPath.isEmpty else { return nil }
        let url = URL(fileURLWithPath: modelPath)
        let name = url.deletingPathExtension().lastPathComponent
        if name.lowercased().contains("mmproj") { return nil }  // the model itself is not a projector

        // A manual override wins: a path pins that projector, "" disables vision;
        // a stale path (file moved) falls through to auto-pairing.
        if let override = mmprojOverride(forModel: modelPath) {
            if override.isEmpty { return nil }
            if FileManager.default.fileExists(atPath: override) { return override }
        }

        let dir = url.deletingLastPathComponent()
        guard let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return nil }
        var projectors = files.filter {
            $0.pathExtension.lowercased() == "gguf" && $0.lastPathComponent.lowercased().contains("mmproj")
        }
        guard !projectors.isEmpty else { return nil }

        // Keep only projectors whose projection_dim matches the model's
        // embedding_length; unreadable ones are kept rather than punished.
        if let modelEmbd = ggufUInt32("embedding_length", at: modelPath) {
            let compatible = projectors.filter { p in
                guard let proj = ggufUInt32("projection_dim", at: p.path) else { return true }
                return proj == modelEmbd
            }
            if compatible.isEmpty { return nil }
            projectors = compatible
        }

        // Skip projectors recorded as incompatible with this model; a different
        // one for the same model still gets picked up.
        projectors = projectors.filter { !isIncompatibleMmproj(model: modelPath, projector: $0.path) }
        guard !projectors.isEmpty else { return nil }

        // Managed downloads use an exact model-specific stem: highest confidence,
        // so try it before the legacy names below.
        func core(_ s: String) -> String {
            String(s.lowercased().replacingOccurrences(of: "mmproj", with: "").filter { $0.isLetter || $0.isNumber })
        }
        let mn = core(name)
        guard !mn.isEmpty else { return nil }
        if let exact = projectors.first(where: {
            core($0.deletingPathExtension().lastPathComponent) == mn
        }) {
            return exact.path
        }

        // Legacy/manual names often omit the quant or model size. Fall back only
        // when the GGUF dimensions match and exactly one same-family projector
        // remains; ambiguity deliberately returns nil instead of guessing.
        guard let modelEmbd = ggufUInt32("embedding_length", at: modelPath) else { return nil }
        func family(_ value: String) -> String {
            ModelName(value).title.lowercased().filter { $0.isLetter || $0.isNumber }
        }
        func sameFamily(_ lhs: String, _ rhs: String) -> Bool {
            guard lhs.count >= 5, rhs.count >= 5 else { return false }
            return lhs == rhs || lhs.hasPrefix(rhs) || rhs.hasPrefix(lhs)
        }
        let modelFamily = family(name)
        let matches = projectors.filter { projector in
            guard ggufUInt32("projection_dim", at: projector.path) == modelEmbd else { return false }
            return sameFamily(modelFamily, family(projector.lastPathComponent))
        }
        return matches.count == 1 ? matches[0].path : nil
    }

    /// The API key the chat must send, when protection is enabled in Settings.
    static func activeAPIKey() -> String? {
        UserDefaults.standard.bool(forKey: SettingsKeys.apiKeyEnabled) ? Keychain.apiKey() : nil
    }

    /// The model alias the native chat should send as `"model"`, or nil when
    /// the primary server isn't in router mode (single-model requests omit it).
    static func activeRouterModel() -> String? {
        let d = UserDefaults.standard
        guard d.bool(forKey: SettingsKeys.routerMode) else { return nil }
        let alias = d.string(forKey: SettingsKeys.chatSelectedModel) ?? ""
        if !alias.isEmpty { return alias }
        // Default to the first model when the chat hasn't picked one yet (its
        // picker's default-selection task lives in a lazily-built popover).
        return LocalModel.scan(in: modelsDirectory).first.map { routerAlias(for: $0.url.path) }
    }
}

/// Owns the running engine instances.
@MainActor
final class ServerManager: ObservableObject {
    static let shared = ServerManager()

    @Published var servers: [ServerController]
    /// The instance the chat and benchmark act on.
    @Published var activeID: UUID

    private static let storeKey = "multiServerProfiles"
    private var pendingPersist: Task<Void, Never>?

    private init() {
        // Server 1 is the default: nil profile → driven by the global settings.
        let first = ServerController()
        var list = [first]
        // Recreate any extra servers the user added, each with its own config.
        if let data = UserDefaults.standard.data(forKey: Self.storeKey),
           let profiles = try? JSONDecoder().decode([Profile].self, from: data) {
            for var p in profiles {
                // Freeze the currently inherited model once, without changing the
                // model users were seeing before instance selection was restored.
                if let pins = p.pinned, !pins.contains(Profile.Pin.model) {
                    let current = ServerSettings.fromDefaults()
                    p.selectInstanceModel(path: current.modelPath,
                                          ncmoe: pins.contains(Profile.Pin.moe) ? p.ncmoe : current.ncmoe)
                }
                let c = ServerController()
                c.name = p.name
                c.profile = p
                list.append(c)
            }
        }
        servers = list
        activeID = first.id
        persist()
    }

    var active: ServerController { servers.first { $0.id == activeID } ?? servers[0] }

    func setActive(_ id: UUID) {
        if servers.contains(where: { $0.id == id }) { activeID = id }
    }

    /// Lowest port not already taken by a server, starting at the default.
    func freePort() -> Int {
        let used = Set(servers.map { $0.profile?.port ?? ServerSettings.fromDefaults().port })
        var p = 8080
        while used.contains(p) { p += 1 }
        return p
    }

    /// Adds a server from a base profile (or the current config), on a free port.
    @discardableResult
    func addServer(name: String, from base: Profile?) -> ServerController {
        var p = base ?? ServerSettings.fromDefaults().makeProfile(name: name)
        p.name = name
        p.port = freePort()
        // Each instance owns its model from creation. Other settings still inherit.
        if base == nil { p.pinned = [Profile.Pin.model] }
        p.selectInstanceModel(path: p.modelPath, ncmoe: p.ncmoe)
        let c = ServerController()
        c.name = name
        c.profile = p
        servers.append(c)
        activeID = c.id
        persist()
        return c
    }

    /// Removes an added server (never the default). Stops it first.
    func removeServer(_ id: UUID) {
        guard let i = servers.firstIndex(where: { $0.id == id }), i != 0 else { return }
        servers[i].stop()
        let wasActive = servers[i].id == activeID
        servers.remove(at: i)
        if wasActive { activeID = servers[0].id }
        persist()
    }

    func stopAll() { servers.forEach { $0.stop() } }

    func stopAllImmediately() { servers.forEach { $0.stopImmediately() } }

    /// Persists only the added servers (those with their own profile).
    func persist() {
        pendingPersist?.cancel()
        let profiles = servers.compactMap { $0.profile }
        if let data = try? JSONEncoder().encode(profiles) {
            UserDefaults.standard.set(data, forKey: Self.storeKey)
        }
    }

    func schedulePersist() {
        pendingPersist?.cancel()
        pendingPersist = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(180))
            guard !Task.isCancelled else { return }
            self?.persist()
        }
    }
}

/// Engine output updates much faster than dashboard state. Keeping it in its own
/// observable prevents every log line from invalidating all server cards.
@MainActor
final class ServerLogBuffer: ObservableObject {
    private(set) var text = ""
    private var notificationPending = false

    func set(_ value: String) {
        text = value
        scheduleNotification()
    }

    func append(_ value: String, limit: Int = 120_000, retained: Int = 80_000) {
        text += value
        if text.count > limit { text = String(text.suffix(retained)) }
        scheduleNotification()
    }

    private func scheduleNotification() {
        guard !notificationPending else { return }
        notificationPending = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.10) { [weak self] in
            guard let self else { return }
            self.notificationPending = false
            self.objectWillChange.send()
        }
    }
}

@MainActor
final class ServerController: ObservableObject {
    let id = UUID()
    @Published var name: String = "Servidor 1"
    /// Per-server config. nil = the default server, which follows the global settings.
    @Published var profile: Profile?

    /// Config this server launches with: the global defaults plus its pinned
    /// fields. A nil pinned list is a pre-0.83 server: full snapshot, as before.
    func effectiveSettings() -> ServerSettings {
        guard let profile else { return .fromDefaults() }
        var s = ServerSettings.fromDefaults()
        if let pinned = profile.pinned {
            s.applyPinned(profile, Set(pinned))
        } else {
            s.apply(profile)
        }
        return s
    }

    enum State: Equatable { case stopped, starting, running, failed(String) }

    @Published var state: State = .stopped {
        didSet { if state != .starting { enterStartupPhase(nil) } }
    }

    /// What a starting engine is doing, read from its log, so a long load is not a silent spinner.
    enum StartupPhase: Hashable { case planning, loadingWeights, lockingMemory, fillingCache }
    @Published private(set) var startupPhase: StartupPhase?
    @Published private(set) var startupPhaseSince: Date?

    private func enterStartupPhase(_ phase: StartupPhase?) {
        guard startupPhase != phase else { return }
        startupPhase = phase
        startupPhaseSince = phase == nil ? nil : Date()
    }
    let logBuffer = ServerLogBuffer()
    var log: String {
        get { logBuffer.text }
        set { logBuffer.set(newValue) }
    }
    @Published var promptSpeed: Double?
    @Published var genSpeed: Double?
    @Published var genHistory: [Double] = []
    @Published var requestCount = 0
    @Published private(set) var startedAt: Date?
    @Published var dflashWarning: DflashRuntimeWarning?
    /// Model whose running engine actually has DFlash engaged, nil otherwise.
    @Published private(set) var activeDflashModelPath: String?
    @Published var dflashAcceptance: Double?
    /// The engine's memory plan for this launch (preview), then what it really did.
    @Published var autoPlan: AutoMemoryPlan?
    @Published var autoRuntime: AutoMemoryRuntime?
    @Published var autoActual: AutoMemoryActual?
    @Published var autoPlanNote: String?
    /// A starved host executor leaves the backend unusable; one restart per launch recovers it.
    private var recoveredFromExecutorFailure = false

    private var process: Process?
    private var healthTask: Task<Void, Never>?
    private var dflashMemoryTask: Task<Void, Never>?
    private var launchedSettings: ServerSettings?
    private var lastStoppedPID: Int32?
    /// After a projector load failure, makes the next launch drop `--mmproj`
    /// (text-only). Reset on every fresh `start()`.
    private var retryWithoutMmproj = false
    /// When the engine last came back on its own after dying mid-session.
    private var lastCrashRelaunch: Date?
    private var currentPort = 8080
    /// The port a running engine answers on, nil while it is not up.
    var runningPort: Int? { state == .running ? currentPort : nil }
    /// The model file the running engine loaded, without its extension; the settings may already name another.
    var loadedModelName: String? {
        guard state == .running, let path = launchedSettings?.modelPath, !path.isEmpty else { return nil }
        return URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent
    }
    private var discoveryService: NetService?
    private var discoveryEnabled = false
    private let fileLog = RotatingFileLog(name: "server.log")
    /// Pre-warm slot 0 across restarts for external clients (VS Code/Cline resend a
    /// fixed 15-19k-token prefix every request). Off for MTP models: the extra KV
    /// breaks slot restore.
    private var prewarmActive = false
    /// Single fixed file for the external-client prefix (not a conversation UUID,
    /// so the chat's orphan-prune leaves it alone).
    static func externalSlotFile(port: Int) -> URL {
        ServerSettings.slotCacheDir(port: port).appendingPathComponent("external.bin")
    }

    var logFileURL: URL { fileLog.fileURL }
    /// Folder with every per-session log file (kept ~3 days), for sharing past runs.
    var logsDirectory: URL { fileLog.directory }

    var serverURL: URL { URL(string: "http://127.0.0.1:\(currentPort)/")! }

    /// Web chat URL carrying the app's language and the real device names, so the
    /// bundled console reports what's in use instead of guessing.
    var webChatURL: URL {
        let lang = UserDefaults.standard.string(forKey: SettingsKeys.language) ?? "en"
        var comps = URLComponents(string: "http://127.0.0.1:\(currentPort)/")!
        var items = [URLQueryItem(name: "lang", value: lang)]
        if let gpu = ServerController.availableGPUs().max(by: { $0.vramMB < $1.vramMB })?.name {
            items.append(URLQueryItem(name: "gpu", value: gpu))
        }
        // Real inference backend, read from the engine's startup log (a custom
        // external build may use Vulkan instead of the bundled Metal engine).
        let backend = log.range(of: "vulkan", options: .caseInsensitive) != nil ? "Vulkan" : "Metal"
        items.append(URLQueryItem(name: "backend", value: backend))
        comps.queryItems = items
        return comps.url!
    }

    /// Cached: the UI reads this from view bodies, and MTLCopyAllDevices() is far
    /// too expensive to run on every render.
    nonisolated static func availableGPUs(rescan: Bool = false) -> [GPUDevice] {
        gpuCacheLock.lock()
        defer { gpuCacheLock.unlock() }
        if !rescan, let cached = cachedGPUs { return cached }
        let devices = MTLCopyAllDevices().enumerated().map { i, dev in
            GPUDevice(index: i, name: dev.name,
                      vramMB: Int(dev.recommendedMaxWorkingSetSize / 1_048_576),
                      isExternal: dev.location == .external,
                      isIntegrated: dev.isLowPower,
                      peerGroupID: dev.peerGroupID,
                      peerCount: Int(dev.peerCount),
                      supportsBF16: dev.supportsFamily(.metal3))
        }
        cachedGPUs = devices
        return devices
    }

    nonisolated(unsafe) private static var cachedGPUs: [GPUDevice]?
    private nonisolated static let gpuCacheLock = NSLock()

    /// Whether any detected GPU is an external eGPU. Used to surface the
    /// VRAM-resident-weights option, which fixes eGPU slowness over Thunderbolt.
    nonisolated static func hasExternalGPU() -> Bool {
        availableGPUs().contains { $0.isExternal }
    }

    func startOnLaunchIfEnabled() {
        let settings = ServerSettings.fromDefaults()
        guard UserDefaults.standard.bool(forKey: SettingsKeys.autoStart), state == .stopped,
              settings.routerMode || !settings.modelPath.isEmpty else { return }
        start(settings)
    }

    func start(_ settings: ServerSettings) {
        guard state == .stopped || isFailed else { return }
        guard FileManager.default.fileExists(atPath: settings.serverBinary) else {
            state = .failed("No existe el binario llama-server en la ruta configurada")
            return
        }
        if settings.routerMode {
            let models = LocalModel.scan(in: ServerSettings.modelsDirectory)
            guard !models.isEmpty else {
                let lang = UserDefaults.standard.string(forKey: SettingsKeys.language) ?? "en"
                state = .failed(lang == "es"
                    ? "No hay modelos descargados en la carpeta de modelos"
                    : "No models downloaded in the models folder")
                return
            }
            if settings.usesTurboKV,
               let incompatible = models.first(where: { !ServerSettings.modelSupportsTurboKV(at: $0.url.path) }) {
                failTurboKV(model: incompatible.url.lastPathComponent)
                return
            }
            if settings.usesTurboValuesWithoutKeys,
               let mla = models.first(where: { ServerSettings.modelUsesMLA(at: $0.url.path) }) {
                failTurboKV(model: mla.url.lastPathComponent)
                return
            }
            if settings.usesUnsupportedTurboQ4Mix {
                failTurboKV(model: "router")
                return
            }
        } else {
            guard FileManager.default.fileExists(atPath: settings.modelPath) else {
                state = .failed("Selecciona un modelo en la pestaña Modelos")
                return
            }
            // TurboQuant weight quants (tq3_1s/tq4_1s) decode to garbage, so refuse
            // rather than serve it.
            if ServerSettings.modelIsTurboQuantWeights(at: settings.modelPath) {
                let lang = UserDefaults.standard.string(forKey: SettingsKeys.language) ?? "en"
                state = .failed(lang == "es"
                    ? "Modelo TurboQuant no soportado: la cuantización de pesos TurboQuant (tq3_1s/tq4_1s) produce salida incorrecta en este motor, tanto en modelos densos como MoE. Usa un modelo en cuantización estándar (Q4_K, Q5_K, Q6_K, Q8_0…)."
                    : "TurboQuant model not supported: TurboQuant weight quantization (tq3_1s/tq4_1s) produces incorrect output on this engine, for both dense and MoE models. Use a standard-quant model (Q4_K, Q5_K, Q6_K, Q8_0…).")
                return
            }
            if settings.usesTurboKV &&
               (ServerSettings.isAppleSilicon || !ServerSettings.modelSupportsTurboKV(at: settings.modelPath)) {
                failTurboKV(model: URL(fileURLWithPath: settings.modelPath).lastPathComponent)
                return
            }
            if settings.usesTurboValuesWithoutKeys && ServerSettings.modelUsesMLA(at: settings.modelPath) {
                failTurboKV(model: URL(fileURLWithPath: settings.modelPath).lastPathComponent)
                return
            }
            if settings.usesUnsupportedTurboQ4Mix {
                failTurboKV(model: URL(fileURLWithPath: settings.modelPath).lastPathComponent)
                return
            }
        }

        log = ""
        retryWithoutMmproj = false
        promptSpeed = nil
        genSpeed = nil
        genHistory = []
        requestCount = 0
        currentPort = settings.port
        discoveryEnabled = settings.localNetworkDiscovery
        stopDiscovery()
        state = .starting
        startedAt = nil
        enterStartupPhase(settings.usesAutoPlan ? .planning : .loadingWeights)

        // A stopped engine can take seconds to die (SIGTERM mid-generation) and still
        // holds the port meanwhile, so wait for the previous PID before binding.
        let previousPID = lastStoppedPID
        lastStoppedPID = nil
        autoPlan = nil
        autoRuntime = nil
        autoPlanNote = nil
        Task { [weak self] in
            if let pid = previousPID {
                for _ in 0..<24 where kill(pid, 0) == 0 {
                    try? await Task.sleep(for: .milliseconds(250))
                }
            }
            var planned = settings
            if settings.usesAutoPlan {
                guard let plan = await AutoMemoryPlan.preview(settings: settings) else {
                    self?.failAutoPlan(nil)
                    return
                }
                guard !plan.isUnsupported else {
                    self?.failAutoPlan(plan)
                    return
                }
                planned.plannedMode = plan.mode
                self?.autoPlan = plan
            }
            self?.launch(planned)
        }
    }

    private func restartAfterFailure(_ settings: ServerSettings) {
        stop()
        Task { [weak self] in
            for _ in 0..<40 {
                guard let self else { return }
                if self.state == .stopped || self.isFailed {
                    let note = self.autoPlanNote
                    self.start(settings)
                    self.autoPlanNote = note
                    return
                }
                try? await Task.sleep(for: .milliseconds(250))
            }
        }
    }

    private func failAutoPlan(_ plan: AutoMemoryPlan?) {
        guard state == .starting else { return }
        autoPlan = plan
        let lang = UserDefaults.standard.string(forKey: SettingsKeys.language) ?? "en"
        state = .failed(plan.map { AutoMemoryText.reason($0) } ?? (lang == "es"
            ? "El motor no pudo planificar la memoria para este modelo; revisa el registro."
            : "The engine could not plan memory for this model; check the log."))
    }

    /// The preview is a projection; the engine's runtime file says what really started. A planned
    /// Dynamic MoE that did not start (its bank could not be locked) relaunches on the next plan.
    private func confirmAutoRuntime(_ settings: ServerSettings) {
        guard settings.usesAutoPlan else { return }
        let plan = AutoMemoryPlan.readPlan(port: settings.port) ?? autoPlan
        autoPlan = plan
        let runtime = AutoMemoryRuntime.read(port: settings.port)
        autoRuntime = runtime
        autoActual = AutoMemoryActual.read(port: settings.port)
        guard let plan, plan.usesDynamicMoE else { return }
        if runtime?.isOn == true { return }
        let problem = runtime.flatMap(AutoMemoryText.runtimeProblem)
        autoPlanNote = problem
        guard !settings.planWithoutDMoE else { return }
        consume("\n[ToshLLM] \(problem ?? "Dynamic MoE did not start") — replanning without it\n")
        var retry = settings
        retry.planWithoutDMoE = true
        stop()
        Task { [weak self] in
            for _ in 0..<40 {
                guard let self, self.state == .stopped || self.isFailed else {
                    try? await Task.sleep(for: .milliseconds(250)); continue
                }
                self.start(retry)
                return
            }
        }
    }

    private func failTurboKV(model: String) {
        let lang = UserDefaults.standard.string(forKey: SettingsKeys.language) ?? "en"
        state = .failed(lang == "es"
            ? "TurboQuant KV no es compatible con \(model) o con la combinación elegida: requiere Metal AMD y cabezas con padding 128, 256, 384, 512 o 640; en MLA, Turbo en valores también requiere Turbo en claves; q4_0 no se puede mezclar con Turbo."
            : "TurboQuant KV is not compatible with \(model) or the selected combination: it requires AMD Metal and heads padded to 128, 256, 384, 512 or 640; on MLA, Turbo values also require Turbo keys; q4_0 cannot be mixed with Turbo.")
    }

    /// Header at the top of the server log: version, engine, model, GPUs and the
    /// resolved settings, so a pasted log is debuggable without round-trips.
    /// Short id of the precompiled kernels next to the engine; the engine refuses them itself
    /// when they were built from other sources.
    nonisolated static func kernelFingerprint(binary: String) -> String {
        let url = URL(fileURLWithPath: binary).deletingLastPathComponent().appendingPathComponent("kernels/fingerprint")
        guard let data = try? Data(contentsOf: url) else { return "embedded" }
        return SHA256.hash(data: data).prefix(6).map { String(format: "%02x", $0) }.joined()
    }

    nonisolated static func startupBanner(settings: ServerSettings) -> String {
        func redact(_ items: [String]) -> [String] {
            var out = items
            if let i = out.firstIndex(of: "--api-key"), i + 1 < out.count { out[i + 1] = "***" }
            return out.map { $0.replacingOccurrences(of: SymPyToolsService.trustKey, with: "***") }
        }
        let engine: String
        engine = settings.serverBinary == ServerSettings.defaultBinary ? "bundled (official)" : "external"
        // Device order changes between boots, so an index alone does not identify a
        // card in a pasted log; the peer group does identify who it is linked to.
        let gpus = availableGPUs().map {
            let peer = $0.peerGroupID == 0
                ? " · no peer group"
                : " · peer group \($0.peerGroupID) (\($0.peerCount) GPUs)"
            return "    [\($0.index)] \($0.name) · \($0.vramGB) GB\(peer)\($0.isExternal ? " · EXTERNAL/eGPU" : "")\($0.isIntegrated ? " · iGPU (not auto-selected)" : "")"
        }.joined(separator: "\n")
        let envKeys = ["TOSH_AUTO", "TOSH_AUTO_KV", "TOSH_AUTO_KV_TURBO4", "TOSH_AUTO_HOST_BANK", "GGML_METAL_VRAM_RESERVE_MB",
                       "GGML_METAL_DEVICE_INDEX", "GGML_METAL_DEVICES", "GGML_METAL_DEVICE_LIST",
                       "GGML_METAL_SHARED_BUFFERS_DISABLE", "TOSH_FA_AMD",
                       "GGML_SCHED_PREFETCH_EXPERTS", "GGML_CPU_NO_REPACK",
                       "GGML_METAL_NCB",
                       "TOSH_MGPU_PEER", "TOSH_MGPU_PEER_DISABLE", "TOSH_MGPU_EVENTS"]
        let env = settings.environment
        // Include user-provided environment variables in diagnostic logs.
        let userKeys = settings.extraArgTokens.env.keys.filter { !envKeys.contains($0) }.sorted()
        let envLine = (envKeys + userKeys)
            .compactMap { k in env[k].map { "\(k)=\($0)" } }
            .joined(separator: " ")
        let moeLine = settings.usesAutoPlan
            ? "memory=auto-plan (\(settings.executionMode), kv \(settings.autoKVMode))"
            : settings.manualFullGPU ? "memory=full-gpu (manual)"
            : "ncmoe=\(settings.ncmoe)"
        // the plan sets the cache type itself, so the keys/values pickers would only mislead here
        let kvLine = settings.usesAutoPlan ? "" : " ctk=\(settings.cacheTypeK) ctv=\(settings.cacheTypeV)"
        var gpuSel = settings.multiGPU ? "split-all" : (settings.gpuIndex >= 0 ? "index \(settings.gpuIndex)" : "default (macOS picks)")
        if settings.isSplitting { gpuSel += " · split-mode \(settings.effectiveSplitMode)" }
        if settings.tensorSplitDowngraded {
            gpuSel += " (tensor needs \(settings.splitDeviceCount) way split of experts this model only divides \(settings.tensorSplitLimit ?? 1) ways)"
        }
        return """
        ========================================================
         ToshLLM \(AppInfo.version) — server start (\(ServerSettings.isAppleSilicon ? "arm64" : "x86_64")\(AppInfo.isNoAVX2 ? " · no-AVX2 build" : ""))
         engine : \(engine) · kernels \(kernelFingerprint(binary: settings.serverBinary))
         model  : \(settings.routerMode ? "router (autoload, max \(settings.routerModelsMax) loaded)" : (settings.modelPath as NSString).lastPathComponent)
         GPUs detected:
        \(gpus.isEmpty ? "    (none)" : gpus)
         GPU select: \(gpuSel) | force-VRAM-buffers: \(env["GGML_METAL_SHARED_BUFFERS_DISABLE"] == "1" ? "yes" : "no")
         settings: ngl=\(settings.nglArgument) \(moeLine) ctx=\(settings.ctx) fa=\(settings.launchFlashAttn)\(kvLine) cacheRAM=\(settings.cacheRAM)
         dflash : \(settings.routerMode ? "per-model router plan" : settings.dflashPlanSummary)
         env: \(envLine)
         args: \(redact(settings.arguments).joined(separator: " "))
        ========================================================

        """
    }

    private func launch(_ settings: ServerSettings) {
        guard state == .starting else { return }   // user hit Stop meanwhile
        ChatStore.serverAgentMissing = false

        if settings.routerMode {
            let models = LocalModel.scan(in: ServerSettings.modelsDirectory)
            let paths = models.map(\.url.path)
            let ncmoeByPath = Dictionary(uniqueKeysWithValues: paths.map {
                ($0, Estimator.ncmoeForSelection(path: $0, models: models))
            })
            let ini = settings.routerPresetINI(modelPaths: paths, ncmoeByPath: ncmoeByPath)
            try? ini.write(to: ServerSettings.routerPresetPath(port: settings.port), atomically: true, encoding: .utf8)
        }

        prewarmActive = !settings.routerMode && settings.persistCache && settings.effectiveFaAmd
            && !settings.visionLoaded && !ServerSettings.modelUsesMTP(at: settings.modelPath)

        let p = Process()
        p.executableURL = URL(fileURLWithPath: settings.serverBinary)
        var args = settings.arguments
        if retryWithoutMmproj, let i = args.firstIndex(of: "--mmproj") {
            args.removeSubrange(i ..< min(i + 2, args.count))   // drop "--mmproj <path>"
        }
        p.arguments = args
        p.environment = settings.environment
        launchedSettings = settings
        activeDflashModelPath = args.contains("draft-dflash") ? settings.modelPath : nil
        dflashAcceptance = nil

        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = pipe
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty, let text = String(data: data, encoding: .utf8) else { return }
            Task { @MainActor in self?.consume(text) }
        }
        p.terminationHandler = { [weak self] proc in
            Task { @MainActor in
                guard let self else { return }
                // A process we already replaced (stop → start) must not touch
                // the new engine's state, health watch or PID lockfile.
                guard self.process === proc else { return }
                self.healthTask?.cancel()
                self.stopDiscovery()
                EngineLock.remove(pid: proc.processIdentifier)
                // a router that died leaves its model children behind, holding their weights
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 1) {
                    EngineLock.reapStrayEngines()
                }
                if case .failed = self.state { return }
                let wasServing = self.state == .running
                if proc.terminationStatus == 0 || proc.terminationStatus == 15 {
                    self.state = .stopped
                } else {
                    // A projector that won't load fails the whole launch; retry
                    // once without it so the model still runs text-only.
                    let tail = self.log.suffix(6000).lowercased()
                    let clipFailed = tail.contains("failed to load clip")
                        || tail.contains("unknown projector type")
                        || tail.contains("failed to load multimodal model")
                    if clipFailed && !self.retryWithoutMmproj && args.contains("--mmproj") {
                        // Don't auto-attach this projector again for this model.
                        if let i = args.firstIndex(of: "--mmproj"), i + 1 < args.count {
                            ServerSettings.recordIncompatibleMmproj(model: settings.modelPath, projector: args[i + 1])
                        }
                        self.retryWithoutMmproj = true
                        EngineLock.remove(pid: proc.processIdentifier)
                        self.consume("\n[ToshLLM] the projector (mmproj) failed to load — retrying text-only, vision disabled\n")
                        self.state = .starting
                        self.launch(settings)
                        return
                    }
                    AppLog.server.error("engine exited with status \(proc.terminationStatus)")
                    let why = Self.diagnose(self.log, exitCode: proc.terminationStatus)
                    // One relaunch keeps chats and external clients working after a crash mid-session;
                    // a second one within ten minutes stays failed so a repeating cause is not hidden.
                    if wasServing, self.lastCrashRelaunch.map({ Date().timeIntervalSince($0) > 600 }) ?? true {
                        self.lastCrashRelaunch = Date()
                        // the log is the engine's, in English; the diagnosis carries both languages
                        let reason = why.range(of: " / ").map { String(why[$0.upperBound...]) } ?? why
                        self.consume("\n[ToshLLM] the engine stopped (\(reason)) — restarting\n")
                        self.state = .starting
                        self.launch(settings)
                        return
                    }
                    self.state = .failed(why)
                }
            }
        }

        fileLog.startSession()   // new timestamped per-session file, prunes old ones
        consume(Self.startupBanner(settings: settings))
        if let plan = autoPlan {
            consume("[ToshLLM] memory plan: \(AutoMemoryText.summary(plan, runtime: nil)) | \(AutoMemoryText.reason(plan))\n")
        }
        do {
            try p.run()
            process = p
            EngineLock.add(pid: p.processIdentifier)
            // A fresh engine starts with empty KV slots; tell the chat so it
            // re-restores the active conversation's persisted cache on next turn.
            NotificationCenter.default.post(name: .engineDidStart, object: nil)
            watchHealth(port: settings.port)
        } catch {
            state = .failed("No se pudo lanzar: \(error.localizedDescription)")
        }
    }

    /// Maps known engine failure patterns to actionable, bilingual messages.
    static func diagnose(_ log: String, exitCode: Int32) -> String {
        let tail = log.suffix(6000).lowercased()
        if tail.contains("unknown model architecture") || tail.contains("unknown architecture") {
            return "Arquitectura no soportada por este motor / model architecture not supported by this engine"
        }
        if tail.contains("split_mode_tensor not implemented for architecture") {
            return "Esta arquitectura no admite el reparto por tensores: cámbialo a por capas en Ajustes / this architecture has no tensor split: switch to by layers in Settings"
        }
        if tail.contains("address already in use") || tail.contains("couldn't bind") {
            return "Puerto ocupado: cambia el puerto en Ajustes / port busy: change it in Settings"
        }
        // A refused block does not necessarily mean total memory is exhausted.
        if tail.contains("failed to allocate buffer, size =") {
            // Graph tensors cannot be split by the weight-buffer cap.
            if tail.contains("ggml_gallocr_reserve") {
                return "La tarjeta rechazó un bloque de memoria del grafo: reduce el contexto, y si el modelo tiene visión baja el tope de tokens por imagen / the card refused a graph memory block: reduce context, and lower the image token cap if the model has vision"
            }
            return "La tarjeta rechazó un bloque de memoria demasiado grande: reduce el contexto, o arranca con TOSH_METAL_MAX_BUFFER_MB=1024 para repartirlo / the card refused a single oversized memory block: reduce context, or start with TOSH_METAL_MAX_BUFFER_MB=1024 to split it"
        }
        if tail.contains("out of memory") || tail.contains("failed to allocate")
            || tail.contains("insufficient memory") || tail.contains("kiogpucommandbuffercallbackerroroutofmemory") {
            return "Memoria insuficiente: sube 'Expertos MoE en CPU' o reduce el contexto / out of memory: raise 'MoE experts on CPU' or reduce context"
        }
        if tail.contains("quantized v cache") {
            return "El KV cuantizado requiere Flash Attention: activa el kernel AMD o usa FA estándar / quantized KV requires Flash Attention: enable the AMD kernel or use standard FA"
        }
        // The tensor named in the abort says whether it is the projector or the model itself.
        if tail.contains("pre-allocated tensor") && tail.contains("cannot run the operation") {
            return tail.contains("pre-allocated tensor (v.")
                ? "El proyector de visión usa un formato que esta tarjeta no ejecuta (normalmente BF16): descarga el mmproj en F16 / the vision projector uses a format this card cannot run (usually BF16): download the F16 mmproj"
                : "Un tensor del modelo usa un formato que esta tarjeta no ejecuta (normalmente BF16): usa un GGUF en F16 o cuantizado / a model tensor uses a format this card cannot run (usually BF16): use an F16 or quantized GGUF"
        }
        // The engine's own wording. Matching a bare "mtp" also matched every file named -MTP-.
        if tail.contains("doesn't contain mtp layers") || tail.contains("failed to create mtp context") {
            return "Este modelo no trae cabezal MTP: descarga la variante -MTP- / model has no MTP head: download the -MTP- variant"
        }
        if tail.contains("invalid ggml type") || tail.contains("should be in [0,") {
            return "Cuantización no soportada por el motor (formato de un fork): usa un GGUF con quant estándar (Q4_K_M, Q8_0, Q2_0_g64…) / quantization not supported by the engine (a fork's format): use a GGUF with a standard quant (Q4_K_M, Q8_0, Q2_0_g64…)"
        }
        // Prism ML models store rotated weights; a transform this engine does not know would
        // load and answer with garbage, so the engine refuses it instead
        if tail.contains("prism.hadamard") || tail.contains("Hadamard") {
            return "El modelo pide una rotación de Hadamard que este motor no admite: usa otra versión del GGUF / the model asks for a Hadamard rotation this engine does not support: use another build of the GGUF"
        }
        // Both say what to do instead, so they must not fall through to "damaged file".
        if tail.contains("stores a looped model") {
            return "Este Inkling 2 usa el formato antiguo (Old_Support): descarga el GGUF de la raíz del repositorio o de Mainline_Support / this Inkling 2 file uses the old layout (Old_Support): download the GGUF from the repository root or Mainline_Support"
        }
        if tail.contains("error loading model: dmoe_unsupported_model") {
            return "Dynamic MoE no admite este modelo: desactívalo en Ajustes / Dynamic MoE does not support this model: turn it off in Settings"
        }
        if tail.contains("invalid magic") || tail.contains("failed to load model")
            || tail.contains("error loading model") {
            return "Modelo dañado o incompleto: vuelve a descargarlo / model file damaged or incomplete: re-download it"
        }
        if exitCode == SIGILL {
            return AppInfo.isNoAVX2
                ? "Instrucción ilegal (SIGILL): este CPU no soporta el motor — reporta tu modelo de CPU en GitHub / illegal instruction (SIGILL): this CPU can't run the engine — report your CPU model on GitHub"
                : "Instrucción ilegal (SIGILL): este CPU no soporta AVX2 — instala la versión no-AVX2 del release / illegal instruction (SIGILL): this CPU lacks AVX2 — install the no-AVX2 build from the release"
        }
        return "El motor terminó con código \(exitCode) — revisa el registro en Ajustes / engine exited with code \(exitCode) — see the log in Settings"
    }

    /// Router mode spawns one child engine per loaded model. They hold the weights
    /// (mlock'd), so a survivor keeps the RAM until it is killed by hand.
    nonisolated static func reapChildren(of parent: pid_t) {
        let pgrep = Process()
        pgrep.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        pgrep.arguments = ["-P", String(parent)]
        let pipe = Pipe()
        pgrep.standardOutput = pipe
        pgrep.standardError = FileHandle.nullDevice
        guard (try? pgrep.run()) != nil else { return }
        let out = pipe.fileHandleForReading.readDataToEndOfFile()
        pgrep.waitUntilExit()
        let kids = String(decoding: out, as: UTF8.self)
            .split(whereSeparator: \.isNewline).compactMap { pid_t($0.trimmingCharacters(in: .whitespaces)) }
        guard !kids.isEmpty else { return }
        for kid in kids { kill(kid, SIGTERM) }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 5) {
            for kid in kids where kill(kid, 0) == 0 { kill(kid, SIGKILL) }
        }
    }

    func stop() {
        AudioStudioController.shared.shutdown()
        SpeechDictationController.shared.shutdown()
        AppleSpeechDictationController.shared.shutdown()
        healthTask?.cancel()
        dflashMemoryTask?.cancel()
        activeDflashModelPath = nil
        dflashAcceptance = nil
        stopDiscovery()
        if let p = process {
            Self.reapChildren(of: p.processIdentifier)
            let pid = p.processIdentifier
            lastStoppedPID = pid
            // Drop this engine's PID now: once process is niled below, the termination
            // handler's guard skips its own removal.
            EngineLock.remove(pid: pid)
            let prewarm = prewarmActive
            let port = currentPort
            // SIGKILL fallback in case the deferred terminate stalls: the engine's
            // working set has to be freed.
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 6) {
                if kill(pid, 0) == 0 { kill(pid, SIGKILL) }
                // children that outlived their engine are adopted by launchd by now
                EngineLock.reapStrayEngines()
            }
            if prewarm {
                // Snapshot slot 0 to disk before killing the engine, so the next
                // launch can restore the fixed external-client prefix. Best-effort,
                // bounded; terminate runs even if the save fails or times out.
                Task.detached {
                    await ServerController.slotAction("save", port: port,
                                                      file: ServerController.externalSlotFile(port: port).lastPathComponent)
                    p.terminate()
                }
            } else {
                p.terminate()
            }
        } else if let pid = lastStoppedPID {
            EngineLock.remove(pid: pid)
        }
        process = nil
        state = .stopped
        startedAt = nil
    }

    /// Quitting: the engine must be signalled inline, since a detached task does
    /// not outlive the process.
    func stopImmediately() {
        AudioStudioController.shared.shutdown()
        SpeechDictationController.shared.shutdown()
        AppleSpeechDictationController.shared.shutdown()
        healthTask?.cancel()
        dflashMemoryTask?.cancel()
        activeDflashModelPath = nil
        dflashAcceptance = nil
        stopDiscovery()
        defer { process = nil; state = .stopped }
        guard let p = process else {
            if let pid = lastStoppedPID { EngineLock.remove(pid: pid) }
            return
        }
        let pid = p.processIdentifier
        lastStoppedPID = pid
        Self.reapChildren(of: pid)
        EngineLock.remove(pid: pid)
        if prewarmActive {
            Self.slotSaveBlocking(port: currentPort,
                                  file: Self.externalSlotFile(port: currentPort).lastPathComponent,
                                  timeout: 10)
        }
        p.terminate()
        var waited = 0
        while p.isRunning && waited < 20 {
            usleep(100_000)
            waited += 1
        }
        if p.isRunning { kill(pid, SIGKILL) }
    }

    /// Restart with new settings, if currently up. Waits (bounded) for the old
    /// engine to exit so the relaunch doesn't race it for the port.
    func restart(_ settings: ServerSettings) {
        guard state == .running || state == .starting else { return }
        stop()
        Task { @MainActor in
            for _ in 0..<40 {
                guard let pid = lastStoppedPID, kill(pid, 0) == 0 else { break }
                try? await Task.sleep(for: .milliseconds(100))
            }
            start(settings)
        }
    }

    /// POST /slots/0?action=save|restore (best-effort, short timeout). Used to
    /// pre-warm the external-client prefix across engine restarts.
    nonisolated static func slotAction(_ action: String, port: Int, file: String) async {
        guard var comps = URLComponents(string: "http://127.0.0.1:\(port)/slots/0") else { return }
        comps.queryItems = [URLQueryItem(name: "action", value: action)]
        guard let url = comps.url else { return }
        var req = URLRequest(url: url, timeoutInterval: 30)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let key = ServerSettings.activeAPIKey() { req.setValue("Bearer " + key, forHTTPHeaderField: "Authorization") }
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["filename": file])
        _ = try? await URLSession.shared.data(for: req)
    }

    /// Same request on the way out, where an await would never resume. Bounded so
    /// a busy engine cannot hold the quit open.
    nonisolated static func slotSaveBlocking(port: Int, file: String, timeout: TimeInterval) {
        guard var comps = URLComponents(string: "http://127.0.0.1:\(port)/slots/0") else { return }
        comps.queryItems = [URLQueryItem(name: "action", value: "save")]
        guard let url = comps.url else { return }
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let key = ServerSettings.activeAPIKey() { req.setValue("Bearer " + key, forHTTPHeaderField: "Authorization") }
        req.httpBody = try? JSONSerialization.data(withJSONObject: ["filename": file])
        let done = DispatchSemaphore(value: 0)
        let task = URLSession.shared.dataTask(with: req) { _, _, _ in done.signal() }
        task.resume()
        if done.wait(timeout: .now() + timeout) == .timedOut { task.cancel() }
    }

    /// Restore the saved external-client prefix into slot 0 (only if a file exists).
    private func restoreExternalSlot(port: Int) async {
        guard prewarmActive,
              FileManager.default.fileExists(atPath: Self.externalSlotFile(port: port).path) else { return }
        await Self.slotAction("restore", port: port, file: Self.externalSlotFile(port: port).lastPathComponent)
    }

    private var isFailed: Bool { if case .failed = state { return true }; return false }

    private func watchHealth(port: Int) {
        healthTask?.cancel()
        healthTask = Task { [weak self] in
            let url = URL(string: "http://127.0.0.1:\(port)/health")!
            for _ in 0..<300 {   // up to ~10 min: a large model split across cards can take over 5
                if Task.isCancelled { return }
                if let (data, _) = try? await URLSession.shared.data(from: url),
                   String(data: data, encoding: .utf8)?.contains("ok") == true {
                    await MainActor.run {
                        self?.state = .running
                        self?.startedAt = Date()
                        if let settings = self?.launchedSettings { self?.confirmAutoRuntime(settings) }
                        self?.startDiscoveryIfNeeded(port: port)
                        self?.startDflashMemoryCheck()
                    }
                    // Pre-warm slot 0 with the last session's prefix so an external
                    // client's first request skips the multi-minute cold prefill.
                    await self?.restoreExternalSlot(port: port)
                    return
                }
                try? await Task.sleep(for: .seconds(2))
            }
            await MainActor.run {
                let lang = UserDefaults.standard.string(forKey: SettingsKeys.language) ?? "en"
                self?.state = .failed(lang == "es"
                    ? "El servidor no estuvo listo en 10 minutos"
                    : "The server was not ready after 10 minutes")
                self?.stopDiscovery()
                if let p = self?.process {
                    let pid = p.processIdentifier
                    Self.reapChildren(of: pid)
                    p.terminate()
                    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 6) {
                        if kill(pid, 0) == 0 { kill(pid, SIGKILL) }
                        EngineLock.reapStrayEngines()
                    }
                }
            }
        }
    }

    private func startDflashMemoryCheck() {
        dflashMemoryTask?.cancel()
        guard let settings = launchedSettings,
              settings.arguments.contains("draft-dflash") else { return }
        let monitoredGPUIndices = settings.selectedGPUIndices
        dflashMemoryTask = Task { [weak self] in
            var peak: GPUStat?
            var fractions: [Double] = []
            for _ in 0..<8 {
                if Task.isCancelled { return }
                let allStats = await Task.detached(priority: .utility) { VRAMMonitor.snapshot() }.value
                let selectedStats = allStats.filter { monitoredGPUIndices.contains($0.id) }
                let stats = selectedStats.isEmpty ? allStats : selectedStats
                if let sample = stats.max(by: { $0.fraction < $1.fraction }) {
                    fractions.append(sample.fraction)
                    if let current = peak {
                        if sample.fraction > current.fraction { peak = sample }
                    } else {
                        peak = sample
                    }
                }
                try? await Task.sleep(for: .seconds(1))
            }
            guard let self, let peak else { return }
            if peak.fraction >= 0.90 {
                consume("\n[ToshLLM] DFlash runtime VRAM peak: \(Int(peak.fraction * 100))% (\(Int(peak.usedMB)) / \(Int(peak.totalMB)) MiB)\n")
            }
            guard DflashPolicy.shouldWarn(fractions: fractions) else { return }
            let signature = dflashWarningSignature(settings: settings)
            let acknowledged = UserDefaults.standard.stringArray(
                forKey: SettingsKeys.dflashWarningAcknowledged) ?? []
            guard !acknowledged.contains(signature) else { return }
            dflashWarning = DflashRuntimeWarning(
                modelPath: settings.modelPath,
                usedGB: peak.usedMB / 1024,
                totalGB: peak.totalMB / 1024,
                fraction: peak.fraction)
        }
    }

    private func dflashWarningSignature(settings: ServerSettings) -> String {
        let ngld = settings.arguments.firstIndex(of: "-ngld").flatMap {
            settings.arguments.indices.contains($0 + 1) ? settings.arguments[$0 + 1] : nil
        } ?? "none"
        let gpus = settings.selectedGPUIndices.sorted().map(String.init).joined(separator: ",")
        return "\(settings.modelPath)|\(settings.ctx)|\(settings.ncmoe)|\(settings.cacheTypeK)|\(settings.cacheTypeV)|\(ngld)|gpus=\(gpus)"
    }

    func acknowledgeDflashWarning() {
        guard let settings = launchedSettings else { dflashWarning = nil; return }
        let signature = dflashWarningSignature(settings: settings)
        var acknowledged = UserDefaults.standard.stringArray(
            forKey: SettingsKeys.dflashWarningAcknowledged) ?? []
        if !acknowledged.contains(signature) { acknowledged.append(signature) }
        UserDefaults.standard.set(acknowledged, forKey: SettingsKeys.dflashWarningAcknowledged)
        dflashWarning = nil
    }

    func useAutomaticDflashAndRestart() {
        guard let settings = launchedSettings else { dflashWarning = nil; return }
        ServerSettings.setDflashMode(.auto, forModel: settings.modelPath)
        dflashWarning = nil
        restart(effectiveSettings())
    }

    func disableDflashAndRestart() {
        guard let settings = launchedSettings else { dflashWarning = nil; return }
        ServerSettings.setDflashMode(.off, forModel: settings.modelPath)
        dflashWarning = nil
        restart(effectiveSettings())
    }

    private func startDiscoveryIfNeeded(port: Int) {
        guard discoveryEnabled else { return }
        stopDiscovery()
        let service = NetService(domain: "local.", type: "_http._tcp.", name: "\(AppInfo.name) API", port: Int32(port))
        let txt: [String: Data] = [
            "path": Data("/v1".utf8),
            "protocol": Data("openai-compatible".utf8),
            "auth": Data((UserDefaults.standard.bool(forKey: SettingsKeys.apiKeyEnabled) ? "bearer" : "none").utf8),
        ]
        service.setTXTRecord(NetService.data(fromTXTRecord: txt))
        service.publish()
        discoveryService = service
    }

    private func stopDiscovery() {
        discoveryService?.stop()
        discoveryService = nil
    }

    /// A line from the app in the engine's log, where users look when the engine stops.
    func note(_ line: String) {
        consume("\n[ToshLLM] \(line)\n")
    }

    private func consume(_ text: String) {
        logBuffer.append(text)
        fileLog.append(text)

        for line in text.split(separator: "\n") {
            if state == .starting {
                if line.contains("Tosh Dynamic MoE: mode=") || (line.contains("load_model: loading model") && startupPhase == .planning) {
                    enterStartupPhase(.loadingWeights)
                } else if line.contains("MiB locked for experts") || line.contains("expert bank locked") {
                    enterStartupPhase(.lockingMemory)
                } else if line.contains("tosh_hostcache: ready") {
                    enterStartupPhase(.fillingCache)
                }
            }
            if line.contains("mixed expert execution failed"), !recoveredFromExecutorFailure,
               state == .running, let settings = launchedSettings {
                recoveredFromExecutorFailure = true
                autoPlanNote = Localizer().t("El sistema dejó sin CPU a Dynamic MoE; el servidor se reinició.",
                                             "The system starved Dynamic MoE of CPU; the server was restarted.")
                restartAfterFailure(settings)
            }
            if GPURecovery.reports(line), state == .running, let settings = launchedSettings, let failed = process {
                if GPURecovery.shared.admit(port: currentPort) {
                    autoPlanNote = Localizer().t(
                        "Un trabajo de la GPU no terminó a tiempo y el motor dejó de poder usarla; el servidor se reinició. Vuelve a enviar el último mensaje.",
                        "A GPU job did not finish in time and the engine could no longer use the GPU; the server was restarted. Send the last message again.")
                    // the request in flight gets its error before the process goes
                    Task { [weak self] in
                        try? await Task.sleep(for: .seconds(3))
                        // a server the user stopped or restarted meanwhile is left as it is
                        guard let self, self.process === failed, self.state == .running else { return }
                        self.restartAfterFailure(settings)
                    }
                } else {
                    autoPlanNote = Localizer().t(
                        "La GPU volvió a fallar menos de 10 minutos después del último reinicio automático, así que el servidor no se reinició: reinícialo a mano.",
                        "The GPU failed again less than 10 minutes after the last automatic restart, so the server was not restarted: restart it by hand.")
                }
            }
            if line.contains("draft acceptance ="),
               let m = line.range(of: #"draft acceptance = ([0-9]+\.[0-9]+)"#, options: .regularExpression) {
                dflashAcceptance = Double(line[m].split(separator: "=")[1].trimmingCharacters(in: .whitespaces))
            }
            guard line.contains("tokens per second"), line.contains("eval time") else { continue }
            guard let match = line.range(of: #"([0-9]+\.[0-9]+) tokens per second"#, options: .regularExpression) else { continue }
            let value = Double(line[match].split(separator: " ")[0]) ?? 0
            if line.contains("prompt eval") {
                promptSpeed = value
            } else {
                genSpeed = value
                genHistory.append(value)
                if genHistory.count > 60 { genHistory.removeFirst() }
                requestCount += 1
            }
        }
    }
}
