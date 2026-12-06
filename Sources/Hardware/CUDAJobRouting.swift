import Foundation

// Shared routing helper for CUDA job launches: device selection,
// environment construction, llama binary/plugin resolution and
// media binary resolution.
enum CUDAJobRouting {

    // MARK: - Device selection

    static func selectedDevice(_ index: Int) -> GPUDevice? {
        guard CUDAGPUIdentity.isCUDAID(index) else { return nil }
        return ServerController.availableGPUs().first { $0.index == index && $0.isCUDA }
    }

    static func metalDevice(_ index: Int) -> GPUDevice? {
        let metal = ServerController.availableGPUs().filter(\.isMetalDevice)
        return metal.first(where: { $0.index == index })
            ?? metal.first(where: { !$0.isIntegrated })
            ?? metal.first
    }

    // MARK: - Environment

    static func metalEnvironment(base: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        var env = base
        env["TINYNV_FW_SERVER"] = "0"
        env.removeValue(forKey: "TINYNV_SOCKET")
        env.removeValue(forKey: "TINYNV_FW_SOCK")
        env.removeValue(forKey: "TINYNV_FW_MODE")
        return env
    }

    static func environment(for device: GPUDevice, base: [String: String]) -> [String: String]? {
        guard let socket = device.firmwareSocketPath,
              !socket.isEmpty,
              socket.hasPrefix("/"),
              FileManager.default.fileExists(atPath: socket) else {
            return nil
        }
        var env = base
        // Drop inherited settings that would conflict with a CUDA launch.
        let dropped = [
            "GGML_METAL_DEVICE_INDEX",
            "GGML_METAL_DEVICES",
            "GGML_METAL_DEVICE_LIST",
            "TINYNV_FW_MODE",
            "TINYNV_CUDA_ORDINAL",
            "GGML_DISABLE_CUDA"
        ]
        for key in dropped { env.removeValue(forKey: key) }
        for key in base.keys where key.hasPrefix("GGML_MACUDA_") { env.removeValue(forKey: key) }
        env["TINYNV_SOCKET"] = socket
        env["TINYNV_FW_SOCK"] = socket
        env["TINYNV_FW_SERVER"] = "1"
        return env
    }

    // MARK: - llama binary resolution

    // Maps device metadata / chip names to a supported CUDA architecture.
    private static func cudaArch(for device: GPUDevice) -> String? {
        let chip = (device.reportedArchitecture ?? device.name).uppercased()
        if chip.hasPrefix("GA1") || chip.contains("SM_86") { return "sm_86" }
        if chip.hasPrefix("AD1") || chip.contains("SM_89") { return "sm_89" }
        if chip.hasPrefix("GB2") || chip.contains("SM_120") { return "sm_120a" }
        return nil
    }

    static func llama(for device: GPUDevice, preferred: String, tool: String) -> (binary: String, plugin: String)? {
        guard tool == "llama-server" || tool == "llama-bench" || tool == "test-backend-ops" else {
            return nil
        }
        guard let arch = cudaArch(for: device) else { return nil }

        let fileManager = FileManager.default
        var roots: [String] = []
        if let dir = ProcessInfo.processInfo.environment["TOSH_CUDA_LLAMA_DIR"], !dir.isEmpty {
            roots.append(dir)
        }

        // Absolute configured preferred path's parent, resolving symlinks
        // (the preferred entry may be a wrapper script).
        if preferred.hasPrefix("/") {
            let resolved = URL(fileURLWithPath: preferred).resolvingSymlinksInPath().path
            roots.append((resolved as NSString).deletingLastPathComponent)
        }
        roots.append(Bundle.main.resourcePath.map { $0 + "/bin-llama-cuda" } ?? "")
        roots.append("~/.local/llama-mc")

        for root in roots where !root.isEmpty {
            let expanded = (root as NSString).expandingTildeInPath
            let binary = expanded + "/" + tool
            let plugin = expanded + "/cuda-backends/" + arch + "/libggml-cuda.so"
            guard fileManager.isExecutableFile(atPath: binary) else { continue }
            guard fileManager.isReadableFile(atPath: plugin) else { continue }
            return (binary, plugin)
        }
        return nil
    }

    // MARK: - Media binaries

    enum MediaBackend {
        case metal
        case cuda
    }

    static func mediaLaunch(_ name: String, gpuIndex: Int, base: [String: String])
        -> (binary: String, environment: [String: String])? {
        guard let device = selectedDevice(gpuIndex),
              let environment = environment(for: device, base: base),
              let binary = mediaBinary(name, backend: .cuda) else { return nil }
        return (binary, environment)
    }

    static func mediaBinary(
        _ name: String,
        backend: MediaBackend = .cuda,
        resourcePath: String? = Bundle.main.resourcePath,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        currentDirectoryPath: String = FileManager.default.currentDirectoryPath,
        fileManager: FileManager = .default
    ) -> String? {
        let envOverrides: [String: String] = [
            "sd-cli": "TOSH_CUDA_SD_CLI",
            "whisper-cli": "TOSH_CUDA_WHISPER_CLI",
            "whisper-server": "TOSH_CUDA_WHISPER_SERVER"
        ]
        let mcFolder: String
        let legacyCudaFolder: String
        let legacyMetalFolder: String
        let mcRepoDir: String
        let staticRepoDir: String
        switch name {
        case "sd-cli":
            mcFolder = "bin-image-mc"
            legacyCudaFolder = "bin-image-cuda"
            legacyMetalFolder = "bin-image"
            mcRepoDir = "vendor/stable-diffusion.cpp/build-cuda/bin"
            staticRepoDir = "vendor/stable-diffusion.cpp/build-static/bin"
        case "whisper-cli", "whisper-server":
            mcFolder = "bin-audio-mc"
            legacyCudaFolder = "bin-audio-cuda"
            legacyMetalFolder = "bin-audio"
            mcRepoDir = "vendor/whisper.cpp/build-cuda/bin"
            staticRepoDir = "vendor/whisper.cpp/build-static/bin"
        default:
            return nil
        }

        // 1) Explicit CUDA env overrides apply to CUDA launches only.
        if backend == .cuda,
           let key = envOverrides[name],
           let override = environment[key],
           override.hasPrefix("/"),
           fileManager.isExecutableFile(atPath: override) {
            return override
        }

        // 2) Bundled resource folders: canonical MC first, then backend-appropriate legacy folder.
        if let resourcePath, !resourcePath.isEmpty {
            let folders = backend == .cuda
                ? [mcFolder, legacyCudaFolder]
                : [mcFolder, legacyMetalFolder]
            for folder in folders {
                let candidate = URL(fileURLWithPath: resourcePath)
                    .appendingPathComponent(folder)
                    .appendingPathComponent(name).path
                if fileManager.isExecutableFile(atPath: candidate) {
                    return candidate
                }
            }
        }

        // 3) Repo-relative / developer prebuilt paths.
        let repoDirs = backend == .cuda ? [mcRepoDir] : [mcRepoDir, staticRepoDir]
        let cwdURL = URL(fileURLWithPath: currentDirectoryPath)
        for dir in repoDirs {
            let candidate = cwdURL.appendingPathComponent(dir).appendingPathComponent(name).path
            if fileManager.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return nil
    }

    // MARK: - CUDA unavailable guidance

    static let cudaUnavailableNote = """
    CUDA is not available for the selected device. Check that:
    - The NVIDIA firmware service socket is running and reachable (TINYNV_SOCKET).
    - The device index matches a CUDA-capable GPU (CUDAGPUIdentity).
    - A cuda-backends/<arch>/libggml-cuda.so plugin exists for the GPU architecture.
    Set TOSH_CUDA_LLAMA_DIR to override the llama CUDA install directory.
    """
}
