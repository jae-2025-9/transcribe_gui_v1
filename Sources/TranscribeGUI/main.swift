import SwiftUI
import AppKit
import UniformTypeIdentifiers
import Foundation

@main
struct TranscribeGUIApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
                .frame(minWidth: 720, minHeight: 620)
        }
        .windowStyle(.titleBar)
    }
}

struct JobItem: Identifiable, Hashable {
    let id: Int
    var path: String
    var name: String
    var status: String
    var progress: Double
    var engine: String
    var elapsed: Double
    var detail: String
}

final class RunnerModel: ObservableObject {
    @Published var selectedFiles: [String] = []
    @Published var jobs: [JobItem] = []
    @Published var logs: [String] = []
    @Published var running = false

    @Published var modelPreset: String = "whisper-large-v3-turbo"
    @Published var enginePreset: String = "cpp_ane"
    @Published var languagePreset: String = "ko"
    @Published var customLanguageCode: String = ""
    @Published var outputDirectory: String = ""
    @Published var autoTuneWorkers = true
    @Published var mlxWorkers: Int = 4
    @Published var cpuWorkers: Int = 0
    @Published var aneWorkers: Int = 0
    @Published var maxWorkers: Int = 4

    private var process: Process?
    private var stdoutPipe: Pipe?
    private var stderrPipe: Pipe?
    private var stdoutBuffer = ""
    private var stderrBuffer = ""
    private let outputQueue = DispatchQueue(label: "TranscribeGUI.output")
    private let outputQueueKey = DispatchSpecificKey<Void>()
    private var pendingLogLines: [String] = []
    private var pendingLogFlush: DispatchWorkItem?
    private var jobStateById: [Int: JobItem] = [:]
    private var jobOrder: [Int] = []
    private var pendingJobsPublish: DispatchWorkItem?
    private var lastLoggedProgressByJob: [Int: Int] = [:]
    private var lastLoggedDetailByJob: [Int: String] = [:]
    private var completionNotifiedForRun = false
    private var stopRequested = false

    var totalProgress: Double {
        guard !jobs.isEmpty else { return 0 }
        let sum = jobs.map(\.progress).reduce(0, +)
        return sum / Double(jobs.count)
    }

    var runningProgress: Double {
        let runningJobs = jobs.filter { $0.status == "R" }
        guard !runningJobs.isEmpty else { return 0 }
        let sum = runningJobs.map(\.progress).reduce(0, +)
        return sum / Double(runningJobs.count)
    }

    var headerProgress: Double {
        runningCount > 0 ? runningProgress : totalProgress
    }

    var queuedCount: Int {
        jobs.filter { $0.status == "Q" }.count
    }

    var runningCount: Int {
        jobs.filter { $0.status == "R" }.count
    }

    var doneCount: Int {
        jobs.filter { $0.status == "D" }.count
    }

    var failedCount: Int {
        jobs.filter { $0.status == "F" }.count
    }

    init() {
        outputQueue.setSpecific(key: outputQueueKey, value: ())
    }

    private func performOnOutputQueue(_ body: @escaping () -> Void) {
        if DispatchQueue.getSpecific(key: outputQueueKey) != nil {
            body()
        } else {
            outputQueue.async(execute: body)
        }
    }

    private func resetOutputStateForNewRun() {
        outputQueue.sync {
            pendingLogFlush?.cancel()
            pendingLogFlush = nil
            pendingLogLines.removeAll(keepingCapacity: true)
            stdoutBuffer = ""
            stderrBuffer = ""
            pendingJobsPublish?.cancel()
            pendingJobsPublish = nil
            jobStateById.removeAll(keepingCapacity: false)
            jobOrder.removeAll(keepingCapacity: false)
            lastLoggedProgressByJob.removeAll(keepingCapacity: false)
            lastLoggedDetailByJob.removeAll(keepingCapacity: false)
            completionNotifiedForRun = false
            stopRequested = false
        }
    }

    private func scheduleJobsPublish(after delaySeconds: Double, force: Bool = false) {
        performOnOutputQueue { [weak self] in
            guard let self else { return }
            if force {
                pendingJobsPublish?.cancel()
                pendingJobsPublish = nil
            }
            if pendingJobsPublish != nil { return }

            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                let snapshot = self.jobOrder.compactMap { self.jobStateById[$0] }
                self.pendingJobsPublish = nil
                DispatchQueue.main.async { [weak self] in
                    self?.jobs = snapshot
                }
            }
            pendingJobsPublish = work
            if delaySeconds <= 0 {
                outputQueue.async(execute: work)
            } else {
                outputQueue.asyncAfter(deadline: .now() + delaySeconds, execute: work)
            }
        }
    }

    private func markActiveJobsAsTerminated(detail: String) {
        var changed = false
        for id in jobOrder {
            guard var item = jobStateById[id] else { continue }
            guard item.status == "Q" || item.status == "R" else { continue }
            item.status = "F"
            item.detail = detail
            jobStateById[id] = item
            lastLoggedDetailByJob[id] = detail
            changed = true
        }
        if changed {
            scheduleJobsPublish(after: 0, force: true)
        }
    }

    private func terminationLogMessage(for process: Process, stopRequested: Bool) -> String {
        if stopRequested {
            return "프로세스 중지: user-requested"
        }
        switch process.terminationReason {
        case .uncaughtSignal:
            return "프로세스 종료: signal=\(process.terminationStatus)"
        case .exit:
            return "프로세스 종료: exit=\(process.terminationStatus)"
        @unknown default:
            return "프로세스 종료: status=\(process.terminationStatus)"
        }
    }

    var selectedLanguageCode: String {
        if languagePreset == "custom" {
            let trimmed = customLanguageCode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return trimmed.isEmpty ? "ko" : trimmed
        }
        return languagePreset
    }

    var selectedModelRepo: String { "mlx-community/whisper-large-v3-turbo" }

    var selectedEngineCode: String {
        usesStandaloneRuntime ? "cpp_ane" : enginePreset
    }

    var selectedModelLabel: String { "Whisper Large V3 Turbo" }

    var standaloneRecommendedWorkers: Int {
        usesStandaloneRuntime ? max(1, min(2, selectedFiles.count)) : 0
    }

    var usesStandaloneRuntime: Bool {
        guard let scriptPath = resolveScriptPath() else { return false }
        return runtimeFlavor(for: scriptPath) == .standaloneWhisperCpp
    }

    var runtimeEngineDisplayName: String {
        if usesStandaloneRuntime {
            return standaloneRuntimeUsesCoreML ? "WHISPER.CPP (내장 CoreML/Metal)" : "WHISPER.CPP (내장 Metal)"
        }
        switch selectedEngineCode {
        case "cpp_ane":
            return "WHISPER.CPP (Metal/CoreML)"
        case "cpp":
            return "WHISPER.CPP (CPU)"
        default:
            return selectedEngineCode.uppercased()
        }
    }

    var runtimeModelDisplayName: String {
        usesStandaloneRuntime ? "Whisper Large V3 Turbo (내장)" : selectedModelLabel
    }

    var runtimeWorkerDisplayName: String {
        if usesStandaloneRuntime {
            return "자동 whisper.cpp x\(standaloneRecommendedWorkers)"
        }
        if autoTuneWorkers {
            return "자동 튜닝"
        }
        switch selectedEngineCode {
        case "hybrid":
            return "mlx \(mlxWorkers) / cpu \(cpuWorkers) / npu \(aneWorkers) / max \(maxWorkers)"
        case "mlx", "auto":
            return "mlx \(mlxWorkers) / max \(maxWorkers)"
        case "cpp":
            return "cpu \(max(1, cpuWorkers)) / max \(maxWorkers)"
        case "cpp_ane":
            return "npu \(max(1, aneWorkers)) / max \(maxWorkers)"
        default:
            return "max \(maxWorkers)"
        }
    }

    var runtimeModeDescription: String {
        if usesStandaloneRuntime {
            if standaloneRuntimeUsesCoreML {
                return "앱 번들 내부 whisper.cpp 런타임을 사용합니다. CoreML/Metal 가속과 모델이 함께 포함되어 추가 설치가 필요 없고, 여러 파일은 최대 2개까지 자동 병렬 처리합니다."
            }
            return "앱 번들 내부 whisper.cpp 런타임을 사용합니다. Metal 가속과 모델이 함께 포함되어 추가 설치가 필요 없고, 여러 파일은 최대 2개까지 자동 병렬 처리합니다."
        }
        return "개발용 프로젝트 런타임을 사용합니다. 로컬 Python/MLX 환경을 자동 탐색합니다."
    }

    func addFiles(urls: [URL]) {
        var set = Set(selectedFiles)
        for url in urls {
            guard url.isFileURL else { continue }
            let p = normalizedPath(url.path)
            if !set.contains(p) {
                selectedFiles.append(p)
                set.insert(p)
            }
        }
    }

    func removeFile(at offsets: IndexSet) {
        selectedFiles.remove(atOffsets: offsets)
    }

    func clearFiles() {
        selectedFiles.removeAll()
    }

    func removeCompletedJobs() {
        let finishedJobs = jobs.filter {
            if $0.status == "D" || $0.status == "F" { return true }
            if Int($0.progress) >= 100 { return true }
            if $0.detail.contains("완료") || $0.detail.contains("실패") { return true }
            return false
        }
        if finishedJobs.isEmpty {
            appendLog("삭제할 완료/실패 항목이 없습니다.")
            return
        }

        let finishedPaths = Set(finishedJobs.map(\.path))
        let finishedIds = Set(finishedJobs.map(\.id))

        jobs.removeAll {
            if $0.status == "D" || $0.status == "F" { return true }
            if Int($0.progress) >= 100 { return true }
            if $0.detail.contains("완료") || $0.detail.contains("실패") { return true }
            return false
        }
        selectedFiles.removeAll { finishedPaths.contains($0) }

        outputQueue.sync {
            for id in finishedIds {
                jobStateById.removeValue(forKey: id)
                lastLoggedProgressByJob.removeValue(forKey: id)
                lastLoggedDetailByJob.removeValue(forKey: id)
            }
            jobOrder.removeAll { finishedIds.contains($0) }
        }
        appendLog("완료/실패 항목 \(finishedJobs.count)개 삭제")
    }

    private struct LaunchPlan {
        let executablePath: String
        let arguments: [String]
        let scriptPath: String
        let env: [String: String]
        let notes: [String]
    }

    private enum RuntimeFlavor {
        case standaloneWhisperCpp
        case projectScript
    }

    private func uniqueNonEmpty(_ values: [String]) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for raw in values {
            let v = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if v.isEmpty { continue }
            if seen.insert(v).inserted {
                out.append(v)
            }
        }
        return out
    }

    private func normalizedPath(_ path: String) -> String {
        URL(fileURLWithPath: path).standardizedFileURL.path
    }

    private func applicationSupportRuntimeDirectory() -> String? {
        FileManager.default
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first?
            .appendingPathComponent("Transcribe Media/runtime", isDirectory: true)
            .path
    }

    private func runtimeRoot(for scriptPath: String) -> String {
        URL(fileURLWithPath: scriptPath).deletingLastPathComponent().path
    }

    private func bundledWhisperModelPath(for scriptPath: String) -> String? {
        let modelsDir = URL(fileURLWithPath: runtimeRoot(for: scriptPath), isDirectory: true)
            .appendingPathComponent("models", isDirectory: true)
        let fm = FileManager.default

        let preferred = [
            modelsDir.appendingPathComponent("ggml-large-v3-turbo-q5_0.bin").path,
            modelsDir.appendingPathComponent("ggml-large-v3-turbo-q4_0.bin").path,
            modelsDir.appendingPathComponent("ggml-large-v3-turbo-q8_0.bin").path,
            modelsDir.appendingPathComponent("ggml-large-v3-turbo.bin").path,
        ]
        for candidate in preferred where fm.fileExists(atPath: candidate) {
            return candidate
        }

        guard let files = try? fm.contentsOfDirectory(atPath: modelsDir.path) else {
            return nil
        }
        let fallback = files
            .filter { $0.hasSuffix(".bin") }
            .sorted()
            .first
        return fallback.map { modelsDir.appendingPathComponent($0).path }
    }

    private func whisperCoreMLEncoderPath(for modelPath: String) -> String {
        var base = URL(fileURLWithPath: modelPath).deletingPathExtension().path
        if let range = base.range(of: "-q[0-9]_[0-9]$", options: .regularExpression) {
            base = String(base[..<range.lowerBound])
        }
        return base + "-encoder.mlmodelc"
    }

    var standaloneRuntimeUsesCoreML: Bool {
        guard usesStandaloneRuntime,
              let scriptPath = resolveScriptPath(),
              let modelPath = bundledWhisperModelPath(for: scriptPath) else {
            return false
        }
        return FileManager.default.fileExists(atPath: whisperCoreMLEncoderPath(for: modelPath))
    }

    private func runtimeFlavor(for scriptPath: String) -> RuntimeFlavor {
        let root = runtimeRoot(for: scriptPath)
        let fm = FileManager.default
        let marker = (root as NSString).appendingPathComponent("standalone-runtime.txt")
        let bundledWhisper = (root as NSString).appendingPathComponent("bin/whisper-cli")
        if fm.fileExists(atPath: marker) || fm.isExecutableFile(atPath: bundledWhisper) {
            return .standaloneWhisperCpp
        }
        return .projectScript
    }

    private func buildRuntimePath(from env: [String: String]) -> String {
        let basePath = env["PATH"] ?? "/usr/bin:/bin:/usr/sbin:/sbin"
        let components = basePath.split(separator: ":").map(String.init)
        let resourceBin = Bundle.main.resourceURL?.appendingPathComponent("bin").path ?? ""
        let appSupportBin = applicationSupportRuntimeDirectory().map { ($0 as NSString).appendingPathComponent("bin") } ?? ""
        let merged = uniqueNonEmpty([
            resourceBin,
            appSupportBin,
            "/opt/homebrew/bin",
            "/opt/homebrew/sbin",
            "/usr/local/bin",
            "/usr/local/sbin",
        ] + components)
        return merged.joined(separator: ":")
    }

    private func findExecutable(named name: String, in searchPath: String) -> String? {
        for dir in searchPath.split(separator: ":").map(String.init) {
            let candidate = (dir as NSString).appendingPathComponent(name)
            if FileManager.default.isExecutableFile(atPath: candidate) {
                return candidate
            }
        }
        return nil
    }

    private func resolveScriptPath() -> String? {
        let fm = FileManager.default
        let cwd = fm.currentDirectoryPath
        let exeDir = Bundle.main.executableURL?.deletingLastPathComponent().path
        let resourceDir = Bundle.main.resourceURL?.path
        let appSupportRuntime = applicationSupportRuntimeDirectory()
        let envScript = ProcessInfo.processInfo.environment["TRANSCRIBE_SCRIPT"] ?? ""

        let candidates = uniqueNonEmpty([
            envScript,
            appSupportRuntime.map { ($0 as NSString).appendingPathComponent("run_transcribe_ko.sh") } ?? "",
            resourceDir.map { ($0 as NSString).appendingPathComponent("run_transcribe_ko.sh") } ?? "",
            (cwd as NSString).appendingPathComponent("run_transcribe_ko.sh"),
            normalizedPath((cwd as NSString).appendingPathComponent("../run_transcribe_ko.sh")),
            exeDir.map { ($0 as NSString).appendingPathComponent("run_transcribe_ko.sh") } ?? "",
            exeDir.map { normalizedPath(($0 as NSString).appendingPathComponent("../run_transcribe_ko.sh")) } ?? "",
        ])

        for path in candidates {
            if fm.fileExists(atPath: path) {
                return path
            }
        }
        return nil
    }

    private func launchExecutable(forScriptPath scriptPath: String, fileArgs: [String]) -> (String, [String]) {
        if FileManager.default.isExecutableFile(atPath: scriptPath) {
            return (scriptPath, fileArgs)
        }
        return ("/bin/bash", [scriptPath] + fileArgs)
    }

    private func pythonSupportsModule(_ pythonPath: String, module: String) -> Bool {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: pythonPath)
        proc.arguments = ["-c", "import importlib.util, sys; sys.exit(0 if importlib.util.find_spec('\(module)') else 1)"]
        let out = Pipe()
        let err = Pipe()
        proc.standardOutput = out
        proc.standardError = err
        do {
            try proc.run()
        } catch {
            return false
        }
        proc.waitUntilExit()
        return proc.terminationStatus == 0
    }

    private func resolvePythonWithModule(module: String, scriptPath: String?, searchPath: String) -> String? {
        let fm = FileManager.default
        let cwd = fm.currentDirectoryPath
        let scriptDir = scriptPath.map { URL(fileURLWithPath: $0).deletingLastPathComponent().path } ?? ""
        let scriptParent = scriptDir.isEmpty ? "" : normalizedPath((scriptDir as NSString).appendingPathComponent(".."))
        let home = NSHomeDirectory()

        let envVarKey = module == "mlx_qwen3_asr" ? "QWEN_PYTHON" : "MLX_PYTHON"
        let envOverride = ProcessInfo.processInfo.environment[envVarKey] ?? ""

        let candidates = uniqueNonEmpty([
            envOverride,
            (cwd as NSString).appendingPathComponent(".venv/bin/python"),
            (cwd as NSString).appendingPathComponent(".venv_qwen/bin/python"),
            (cwd as NSString).appendingPathComponent(".venv_mlx/bin/python"),
            normalizedPath((cwd as NSString).appendingPathComponent("../.venv/bin/python")),
            normalizedPath((cwd as NSString).appendingPathComponent("../.venv_qwen/bin/python")),
            normalizedPath((cwd as NSString).appendingPathComponent("../.venv_mlx/bin/python")),
            normalizedPath((cwd as NSString).appendingPathComponent("../asr/.venv/bin/python")),
            scriptDir.isEmpty ? "" : (scriptDir as NSString).appendingPathComponent(".venv/bin/python"),
            scriptDir.isEmpty ? "" : (scriptDir as NSString).appendingPathComponent(".venv_qwen/bin/python"),
            scriptDir.isEmpty ? "" : (scriptDir as NSString).appendingPathComponent(".venv_mlx/bin/python"),
            scriptParent.isEmpty ? "" : (scriptParent as NSString).appendingPathComponent(".venv/bin/python"),
            scriptParent.isEmpty ? "" : (scriptParent as NSString).appendingPathComponent(".venv_qwen/bin/python"),
            scriptParent.isEmpty ? "" : (scriptParent as NSString).appendingPathComponent(".venv_mlx/bin/python"),
            (home as NSString).appendingPathComponent("asr/.venv/bin/python"),
            findExecutable(named: "python3", in: searchPath) ?? "",
            findExecutable(named: "python", in: searchPath) ?? "",
        ])

        for candidate in candidates {
            if !FileManager.default.isExecutableFile(atPath: candidate) {
                continue
            }
            if pythonSupportsModule(candidate, module: module) {
                return candidate
            }
        }
        return nil
    }

    private func resolveQwenModelSource(scriptPath: String?) -> String {
        if let forced = ProcessInfo.processInfo.environment["QWEN_ASR_MODEL"], !forced.isEmpty {
            if forced.hasPrefix("/") {
                if FileManager.default.fileExists(atPath: forced) { return forced }
            } else {
                if let cached = resolveQwenCachedModelPath(repoId: forced) {
                    return cached
                }
                return forced
            }
        }

        let fm = FileManager.default
        let cwd = fm.currentDirectoryPath
        let scriptDir = scriptPath.map { URL(fileURLWithPath: $0).deletingLastPathComponent().path } ?? ""
        let scriptParent = scriptDir.isEmpty ? "" : normalizedPath((scriptDir as NSString).appendingPathComponent(".."))

        let candidates = uniqueNonEmpty([
            (cwd as NSString).appendingPathComponent("models/Qwen3-ASR-1.7B"),
            (cwd as NSString).appendingPathComponent("Qwen3-ASR-1.7B"),
            normalizedPath((cwd as NSString).appendingPathComponent("../models/Qwen3-ASR-1.7B")),
            scriptDir.isEmpty ? "" : (scriptDir as NSString).appendingPathComponent("models/Qwen3-ASR-1.7B"),
            scriptParent.isEmpty ? "" : (scriptParent as NSString).appendingPathComponent("models/Qwen3-ASR-1.7B"),
        ])

        for c in candidates where fm.fileExists(atPath: c) {
            return c
        }
        if let cached = resolveQwenCachedModelPath(repoId: "Qwen/Qwen3-ASR-1.7B") {
            return cached
        }
        return "Qwen/Qwen3-ASR-1.7B"
    }

    private func resolveQwenCachedModelPath(repoId: String) -> String? {
        guard repoId == "Qwen/Qwen3-ASR-1.7B" else { return nil }

        let env = ProcessInfo.processInfo.environment
        let hubRoot: String
        if let hub = env["HF_HUB_CACHE"], !hub.isEmpty {
            hubRoot = hub
        } else if let home = env["HF_HOME"], !home.isEmpty {
            hubRoot = (home as NSString).appendingPathComponent("hub")
        } else {
            hubRoot = (NSHomeDirectory() as NSString).appendingPathComponent(".cache/huggingface/hub")
        }

        let modelRoot = (hubRoot as NSString).appendingPathComponent("models--Qwen--Qwen3-ASR-1.7B")
        let refsMain = (modelRoot as NSString).appendingPathComponent("refs/main")
        let snapshotsDir = (modelRoot as NSString).appendingPathComponent("snapshots")
        let fm = FileManager.default

        if let ref = try? String(contentsOfFile: refsMain, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !ref.isEmpty {
            let candidate = (snapshotsDir as NSString).appendingPathComponent(ref)
            if fm.fileExists(atPath: candidate) {
                return candidate
            }
        }

        guard let children = try? fm.contentsOfDirectory(atPath: snapshotsDir),
              let fallback = children.sorted().last else {
            return nil
        }
        let candidate = (snapshotsDir as NSString).appendingPathComponent(fallback)
        return fm.fileExists(atPath: candidate) ? candidate : nil
    }

    private func makeLaunchPlan() -> (LaunchPlan?, String?) {
        guard let scriptPath = resolveScriptPath() else {
            return (nil, "run_transcribe_ko.sh 경로를 찾지 못했습니다. 번들 런타임이 손상되었거나 개발용 스크립트가 없는 상태입니다.")
        }

        var env = ProcessInfo.processInfo.environment
        let runtimePath = buildRuntimePath(from: env)
        env["PATH"] = runtimePath
        let flavor = runtimeFlavor(for: scriptPath)

        guard let ffmpegPath = findExecutable(named: "ffmpeg", in: runtimePath) else {
            return (nil, "ffmpeg를 찾지 못했습니다. PATH=\(runtimePath)")
        }
        guard let ffprobePath = findExecutable(named: "ffprobe", in: runtimePath) else {
            return (nil, "ffprobe를 찾지 못했습니다. PATH=\(runtimePath)")
        }

        env["TRANSCRIBE_JSON_EVENTS"] = "1"
        env["HF_HUB_DISABLE_PROGRESS_BARS"] = "1"
        env["TQDM_DISABLE"] = "1"
        let effectiveEngine = (flavor == .standaloneWhisperCpp) ? "cpp_ane" : selectedEngineCode

        env["TRANSCRIBE_ENGINE"] = effectiveEngine
        env["TRANSCRIBE_LANGUAGE"] = selectedLanguageCode
        env["TRANSCRIBE_IDLE_TIMEOUT_SEC"] = (effectiveEngine == "qwen") ? "1800" : "300"
        env["TRANSCRIBE_MAX_RETRIES"] = "2"
        env["TRANSCRIBE_KILL_GRACE_SEC"] = "8"
        if !outputDirectory.isEmpty {
            env["TRANSCRIBE_OUTPUT_DIR"] = outputDirectory
        }

        var notes = [
            "script=\(scriptPath)",
            "ffmpeg=\(ffmpegPath)",
            "ffprobe=\(ffprobePath)",
        ]

        if flavor == .standaloneWhisperCpp {
            let standaloneWorkers = max(1, standaloneRecommendedWorkers)
            env["MLX_WORKERS"] = "1"
            env["CPU_WORKERS"] = "0"
            env["ANE_WORKERS"] = "1"
            env["TRANSCRIBE_MAX_WORKERS"] = String(standaloneWorkers)
            if let bundledModel = bundledWhisperModelPath(for: scriptPath) {
                env["WHISPER_MODEL_PATH"] = bundledModel
                notes.append("WHISPER_MODEL_PATH=\(bundledModel)")
            }
            notes.append("runtime=standalone-whisper.cpp")
            notes.append("engine=\(effectiveEngine)")
            notes.append("workers=auto-whispercpp-\(standaloneWorkers)")
        } else {
            if autoTuneWorkers {
                notes.append("workers=auto-tuned-by-script")
            } else {
                switch effectiveEngine {
                case "hybrid":
                    env["MLX_WORKERS"] = String(max(1, mlxWorkers))
                    env["CPU_WORKERS"] = String(max(0, cpuWorkers))
                    env["ANE_WORKERS"] = String(max(0, aneWorkers))
                    env["TRANSCRIBE_MAX_WORKERS"] = String(max(1, maxWorkers))
                case "mlx", "auto":
                    env["MLX_WORKERS"] = String(max(1, mlxWorkers))
                    env["CPU_WORKERS"] = "0"
                    env["ANE_WORKERS"] = "0"
                    env["TRANSCRIBE_MAX_WORKERS"] = String(max(1, maxWorkers))
                case "cpp":
                    env["MLX_WORKERS"] = "0"
                    env["CPU_WORKERS"] = String(max(1, cpuWorkers))
                    env["ANE_WORKERS"] = "0"
                    env["TRANSCRIBE_MAX_WORKERS"] = String(max(1, maxWorkers))
                case "cpp_ane":
                    env["MLX_WORKERS"] = "0"
                    env["CPU_WORKERS"] = "0"
                    env["ANE_WORKERS"] = String(max(1, aneWorkers))
                    env["TRANSCRIBE_MAX_WORKERS"] = String(max(1, maxWorkers))
                default:
                    env["TRANSCRIBE_MAX_WORKERS"] = String(max(1, maxWorkers))
                }
                notes.append("workers=manual")
            }

            switch effectiveEngine {
            case "mlx":
                env["MLX_MODEL_REPO"] = selectedModelRepo
                guard let mlxPython = resolvePythonWithModule(module: "mlx_whisper", scriptPath: scriptPath, searchPath: runtimePath) else {
                    return (nil, "mlx_whisper를 import할 수 있는 Python을 찾지 못했습니다. (MLX_PYTHON 지정 필요)")
                }
                env["MLX_PYTHON"] = mlxPython
                notes.append("MLX_PYTHON=\(mlxPython)")
                notes.append("MLX_MODEL_REPO=\(selectedModelRepo)")
            case "hybrid", "auto":
                env["MLX_MODEL_REPO"] = selectedModelRepo
                if let mlxPython = resolvePythonWithModule(module: "mlx_whisper", scriptPath: scriptPath, searchPath: runtimePath) {
                    env["MLX_PYTHON"] = mlxPython
                    notes.append("MLX_PYTHON=\(mlxPython)")
                } else {
                    notes.append("MLX_PYTHON=NOT_FOUND (cpp fallback may be used)")
                }
                notes.append("MLX_MODEL_REPO=\(selectedModelRepo)")
            case "qwen":
                let qwenModel = resolveQwenModelSource(scriptPath: scriptPath)
                guard let qwenPython = resolvePythonWithModule(module: "mlx_qwen3_asr", scriptPath: scriptPath, searchPath: runtimePath) else {
                    return (nil, "mlx_qwen3_asr를 import할 수 있는 Python을 찾지 못했습니다. (QWEN_PYTHON 지정 필요)")
                }
                env["QWEN_ASR_MODEL"] = qwenModel
                env["QWEN_PYTHON"] = qwenPython
                notes.append("QWEN_PYTHON=\(qwenPython)")
                notes.append("QWEN_ASR_MODEL=\(qwenModel)")
            default:
                notes.append("runtime=\(effectiveEngine)")
            }
        }

        let (execPath, args) = launchExecutable(forScriptPath: scriptPath, fileArgs: selectedFiles)
        return (LaunchPlan(executablePath: execPath, arguments: args, scriptPath: scriptPath, env: env, notes: notes), nil)
    }

    func runEnvironmentDiagnostics() {
        guard !running else {
            appendLog("실행 중에는 환경 진단을 실행할 수 없습니다.")
            return
        }

        appendLog("환경 진단 시작")
        DispatchQueue.global(qos: .userInitiated).async {
            var lines: [String] = []
            let env = ProcessInfo.processInfo.environment
            let runtimePath = self.buildRuntimePath(from: env)
            lines.append("PATH=\(runtimePath)")

            if let scriptPath = self.resolveScriptPath() {
                lines.append("script=\(scriptPath)")
                let cwd = FileManager.default.currentDirectoryPath
                let (execPath, args) = self.launchExecutable(forScriptPath: scriptPath, fileArgs: ["--doctor"])
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: execPath)
                proc.arguments = args
                var doctorEnv = env
                doctorEnv["PATH"] = runtimePath
                proc.environment = doctorEnv
                let out = Pipe()
                let err = Pipe()
                proc.standardOutput = out
                proc.standardError = err
                do {
                    try proc.run()
                    proc.waitUntilExit()
                    let outData = out.fileHandleForReading.readDataToEndOfFile()
                    let errData = err.fileHandleForReading.readDataToEndOfFile()
                    let outText = String(data: outData, encoding: .utf8) ?? ""
                    let errText = String(data: errData, encoding: .utf8) ?? ""
                    lines.append(contentsOf: outText.split(separator: "\n").map(String.init))
                    if !errText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        lines.append(contentsOf: errText.split(separator: "\n").map { "[doctor stderr] \($0)" })
                    }
                    lines.append("doctor_exit=\(proc.terminationStatus)")
                    lines.append("cwd=\(cwd)")
                } catch {
                    lines.append("doctor 실행 실패: \(error.localizedDescription)")
                }
            } else {
                lines.append("script=NOT_FOUND")
            }

            DispatchQueue.main.async {
                for line in lines where !line.isEmpty {
                    self.appendLog(line)
                }
                self.appendLog("환경 진단 완료")
            }
        }
    }

    func start() {
        guard !running else { return }
        guard !selectedFiles.isEmpty else {
            appendLog("입력 파일을 먼저 추가하세요.")
            return
        }

        resetOutputStateForNewRun()
        jobs.removeAll()
        logs.removeAll()

        let launch = makeLaunchPlan()
        guard let plan = launch.0 else {
            running = false
            appendLog("실행 준비 실패: \(launch.1 ?? "알 수 없는 오류")")
            appendLog("환경 진단을 실행해 상세 원인을 확인하세요.")
            return
        }

        running = true
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: plan.executablePath)
        proc.arguments = plan.arguments
        proc.environment = plan.env

        let out = Pipe()
        let err = Pipe()
        proc.standardOutput = out
        proc.standardError = err

        stdoutPipe = out
        stderrPipe = err

        out.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else { return }
            guard let text = String(data: data, encoding: .utf8) else { return }
            self?.outputQueue.async {
                self?.consumeOutput(text, isError: false)
            }
        }

        err.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty else { return }
            guard let text = String(data: data, encoding: .utf8) else { return }
            self?.outputQueue.async {
                self?.consumeOutput(text, isError: true)
            }
        }

        proc.terminationHandler = { [weak self] p in
            guard let self else { return }
            self.outputQueue.async {
                self.flushOutputBuffers()
                let userRequestedStop = self.stopRequested
                if userRequestedStop {
                    self.markActiveJobsAsTerminated(detail: "중단됨")
                } else if p.terminationReason == .uncaughtSignal || p.terminationStatus != 0 {
                    self.markActiveJobsAsTerminated(detail: "비정상 종료")
                }
                let logMessage = self.terminationLogMessage(for: p, stopRequested: userRequestedStop)
                DispatchQueue.main.async {
                    self.stdoutPipe?.fileHandleForReading.readabilityHandler = nil
                    self.stderrPipe?.fileHandleForReading.readabilityHandler = nil
                    self.process = nil
                    self.stdoutPipe = nil
                    self.stderrPipe = nil
                    self.running = false
                    self.appendLog(logMessage)
                }
            }
        }

        do {
            try proc.run()
            process = proc
            appendLog("배치 시작")
            for note in plan.notes {
                appendLog("run: \(note)")
            }
        } catch {
            running = false
            appendLog("실행 실패: \(error.localizedDescription)")
        }
    }

    func stop() {
        guard running else { return }
        outputQueue.sync {
            stopRequested = true
        }
        process?.terminate()
        appendLog("중지 요청 전송")
    }

    private func consumeOutput(_ chunk: String, isError: Bool) {
        let normalized = chunk
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        if isError {
            stderrBuffer += normalized
            flushOneBuffer(isError: true)
        } else {
            stdoutBuffer += normalized
            flushOneBuffer(isError: false)
        }
    }

    private func flushOutputBuffers() {
        flushOneBuffer(isError: false, includePartial: true)
        flushOneBuffer(isError: true, includePartial: true)
    }

    private func flushOneBuffer(isError: Bool, includePartial: Bool = false) {
        if isError {
            flush(buffer: &stderrBuffer, isError: true, includePartial: includePartial)
        } else {
            flush(buffer: &stdoutBuffer, isError: false, includePartial: includePartial)
        }
    }

    private func flush(buffer: inout String, isError: Bool, includePartial: Bool) {
        var lines: [String] = []
        while let newline = buffer.firstIndex(of: "\n") {
            let line = String(buffer[..<newline])
            buffer.removeSubrange(...newline)
            lines.append(line)
        }

        if includePartial && !buffer.isEmpty {
            lines.append(buffer)
            buffer.removeAll(keepingCapacity: false)
        }

        guard !lines.isEmpty else { return }
        for line in lines {
            handleOutputLine(line, isError: isError)
        }
    }

    private func handleOutputLine(_ line: String, isError: Bool) {
        if handleEventLine(line) {
            return
        }
        if isError {
            appendLog("[stderr] \(line)")
        } else if !line.isEmpty {
            appendLog(line)
        }
    }

    private func handleEventLine(_ line: String) -> Bool {
        let prefix = "__EVENT__ "
        guard line.hasPrefix(prefix) else { return false }
        let json = String(line.dropFirst(prefix.count))
        guard let data = json.data(using: .utf8) else { return true }
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            appendLog("이벤트 파싱 실패: \(line)")
            return true
        }

        guard let type = obj["type"] as? String else { return true }

        switch type {
        case "batch_started":
            if let files = obj["files"] as? [[String: Any]] {
                let items: [JobItem] = files.compactMap { m in
                    guard let idx = m["idx"] as? Int,
                          let path = m["path"] as? String,
                          let name = m["name"] as? String else { return nil }
                    let status = (m["status"] as? String) ?? "Q"
                    let progress = (m["progress"] as? Double) ?? Double((m["progress"] as? Int) ?? 0)
                    let engine = (m["engine"] as? String) ?? ""
                    let detail = (m["detail"] as? String) ?? "대기열 등록"
                    return JobItem(id: idx, path: path, name: name, status: status, progress: progress, engine: engine, elapsed: 0, detail: detail)
                }.sorted { $0.id < $1.id }

                jobStateById = Dictionary(uniqueKeysWithValues: items.map { ($0.id, $0) })
                jobOrder = items.map(\.id)
                scheduleJobsPublish(after: 0, force: true)
            }
            let fileCount = (obj["files"] as? [[String: Any]])?.count ?? jobOrder.count
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let outDir = self.outputDirectory.isEmpty ? "원본 폴더" : self.outputDirectory
                let workersLog = self.runtimeWorkerDisplayName
                self.appendLog("배치 시작: files=\(fileCount), engine=\(self.runtimeEngineDisplayName), model=\(self.runtimeModelDisplayName), lang=\(self.selectedLanguageCode), out=\(outDir), workers=\(workersLog)")
            }

        case "progress":
            if let items = obj["items"] as? [[String: Any]] {
                for m in items {
                    guard let idx = m["idx"] as? Int else { continue }
                    guard var it = jobStateById[idx] else { continue }
                    if let p = m["progress"] as? Double { it.progress = p }
                    if let p = m["progress"] as? Int { it.progress = Double(p) }
                    if let s = m["status"] as? String { it.status = s }
                    if let e = m["engine"] as? String { it.engine = e }
                    if let elapsed = m["elapsed"] as? Double { it.elapsed = elapsed }
                    if let detail = m["detail"] as? String { it.detail = detail }
                    jobStateById[idx] = it

                    let name = (m["name"] as? String) ?? it.name
                    let progressInt = Int(it.progress)
                    let detailText = it.detail
                    let lastProgress = lastLoggedProgressByJob[idx] ?? -1
                    let lastDetail = lastLoggedDetailByJob[idx] ?? ""

                    let progressBucketChanged = (progressInt / 10) != (max(lastProgress, 0) / 10)
                    let detailChanged = !detailText.isEmpty && detailText != lastDetail
                    let importantProgress = progressInt == 1 || progressInt == 100

                    if detailChanged || progressBucketChanged || importantProgress {
                        let engineText = it.engine.isEmpty ? "-" : it.engine
                        appendLog("[\(idx)] \(name) \(progressInt)% \(statusLabel(it.status)) | \(detailText) | \(engineText)")
                        lastLoggedProgressByJob[idx] = progressInt
                        lastLoggedDetailByJob[idx] = detailText
                    }
                }
                scheduleJobsPublish(after: 0.12)
            }

        case "elapsed":
            if let items = obj["items"] as? [[String: Any]] {
                for m in items {
                    guard let idx = m["idx"] as? Int else { continue }
                    guard var it = jobStateById[idx] else { continue }
                    if let elapsed = m["elapsed"] as? Double { it.elapsed = elapsed }
                    if let elapsed = m["elapsed"] as? Int { it.elapsed = Double(elapsed) }
                    jobStateById[idx] = it
                }
                scheduleJobsPublish(after: 0.25)
            }

        case "job_started":
            if let idx = obj["idx"] as? Int {
                if var it = jobStateById[idx] {
                    it.status = "R"
                    if it.progress < 1 { it.progress = 1 }
                    it.engine = (obj["engine"] as? String) ?? it.engine
                    it.detail = (obj["detail"] as? String) ?? "작업 시작중"
                    jobStateById[idx] = it
                }
                scheduleJobsPublish(after: 0, force: true)
                if let it = jobStateById[idx] {
                    let engineText = it.engine.isEmpty ? "-" : it.engine
                    appendLog("[\(idx)] \(it.name) 시작 | \(it.detail) | \(engineText)")
                    lastLoggedProgressByJob[idx] = Int(it.progress)
                    lastLoggedDetailByJob[idx] = it.detail
                }
            }

        case "job_retry":
            if let idx = obj["idx"] as? Int {
                let attempt = (obj["attempt"] as? Int) ?? 0
                let maxRetries = (obj["max_retries"] as? Int) ?? 0
                let reason = (obj["reason"] as? String) ?? "unknown"
                if var it = jobStateById[idx] {
                    it.status = "R"
                    it.engine = (obj["to_engine"] as? String) ?? it.engine
                    it.detail = "재시작 \(attempt)/\(maxRetries): \(reason)"
                    jobStateById[idx] = it
                }
                scheduleJobsPublish(after: 0, force: true)
                if let it = jobStateById[idx] {
                    appendLog("[\(idx)] \(it.name) 재시도 \(attempt)/\(maxRetries) | \(reason)")
                    lastLoggedDetailByJob[idx] = it.detail
                }
            }

        case "job_finished":
            if let idx = obj["idx"] as? Int {
                let ok = (obj["ok"] as? Bool) ?? false
                if var it = jobStateById[idx] {
                    it.status = ok ? "D" : "F"
                    it.progress = ok ? 100 : it.progress
                    it.engine = (obj["engine"] as? String) ?? it.engine
                    it.elapsed = (obj["elapsed"] as? Double) ?? it.elapsed
                    it.detail = (obj["detail"] as? String) ?? (ok ? "완료" : "실패")
                    jobStateById[idx] = it
                }
                scheduleJobsPublish(after: 0, force: true)
                if let it = jobStateById[idx] {
                    let resultText = it.status == "D" ? "완료" : "실패"
                    let engineText = it.engine.isEmpty ? "-" : it.engine
                    appendLog("[\(idx)] \(it.name) \(resultText) | \(Int(it.progress))% | \(engineText) | \(String(format: "%.1fs", it.elapsed))")
                    lastLoggedProgressByJob[idx] = Int(it.progress)
                    lastLoggedDetailByJob[idx] = it.detail
                }
            }

        case "batch_finished":
            let success = asInt(obj["success"])
            let failed = asInt(obj["failed"])
            appendLog("배치 완료: success=\(success), failed=\(failed)")
            if !completionNotifiedForRun {
                DispatchQueue.main.async { [weak self] in
                    self?.sendCompletionNotification(success: success, failed: failed)
                }
                completionNotifiedForRun = true
            }

        case "heartbeat":
            let running = (obj["running"] as? Int) ?? 0
            let queued = (obj["queued"] as? Int) ?? 0
            let done = (obj["done"] as? Int) ?? 0
            let failed = (obj["failed"] as? Int) ?? 0
            let maxIdle = (obj["max_idle_sec"] as? Double) ?? 0
            appendLog("heartbeat | running=\(running) queued=\(queued) done=\(done) failed=\(failed) maxIdle=\(Int(maxIdle))s")

        default:
            break
        }

        return true
    }

    private func appendLog(_ line: String) {
        performOnOutputQueue { [weak self] in
            guard let self else { return }
            pendingLogLines.append(line)
            if pendingLogLines.count > 4000 {
                pendingLogLines.removeFirst(pendingLogLines.count - 4000)
            }

            if pendingLogFlush != nil { return }
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                let lines = self.pendingLogLines
                self.pendingLogLines.removeAll(keepingCapacity: true)
                self.pendingLogFlush = nil
                guard !lines.isEmpty else { return }

                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.logs.append(contentsOf: lines)
                    if self.logs.count > 2000 {
                        self.logs.removeFirst(self.logs.count - 2000)
                    }
                }
            }
            pendingLogFlush = work
            outputQueue.asyncAfter(deadline: .now() + 0.25, execute: work)
        }
    }

    private func statusLabel(_ code: String) -> String {
        switch code {
        case "Q": return "대기"
        case "R": return "실행"
        case "D": return "완료"
        case "F": return "실패"
        default: return code
        }
    }

    private func asInt(_ any: Any?) -> Int {
        if let v = any as? Int { return v }
        if let v = any as? NSNumber { return v.intValue }
        if let s = any as? String, let v = Int(s) { return v }
        return 0
    }

    private func sendCompletionNotification(success: Int, failed: Int) {
        let title = "전사 작업 완료"
        let body = "성공 \(success)개, 실패 \(failed)개"

        // `swift run` binaries are not `.app` bundles and can crash with UNUserNotificationCenter.
        // Use AppleScript notification instead so both bundled and CLI runs behave consistently.
        let script = """
        display notification "\(escapeAppleScript(body))" with title "\(escapeAppleScript(title))"
        """

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        proc.arguments = ["-e", script]
        do {
            try proc.run()
        } catch {
            appendLog("알림 전송 실패: \(error.localizedDescription)")
            NSSound.beep()
        }
    }

    private func escapeAppleScript(_ text: String) -> String {
        text
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }
}

struct ContentView: View {
    @StateObject private var model = RunnerModel()
    @State private var dropTarget = false

    var body: some View {
        GeometryReader { proxy in
            let compact = proxy.size.width < 1060

            ZStack {
                LinearGradient(
                    colors: [
                        Color(nsColor: .windowBackgroundColor),
                        Color.blue.opacity(0.06),
                        Color.cyan.opacity(0.04),
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                .ignoresSafeArea()

                ScrollView {
                    VStack(spacing: 14) {
                        header(compact: compact)
                        statusSummary(compact: compact)
                        fileDropZone
                        controls(compact: compact)
                        progressSection
                        logSection
                    }
                    .padding(16)
                    .frame(maxWidth: .infinity)
                }
            }
        }
    }

    private func header(compact: Bool) -> some View {
        card {
            Group {
                if compact {
                    VStack(alignment: .leading, spacing: 10) {
                        headerTextBlock
                        VStack(alignment: .leading, spacing: 8) {
                            Text("실행 중 진행률")
                                .foregroundStyle(.secondary)
                                .font(.caption)
                            Text("\(Int(model.headerProgress))%")
                                .font(.system(size: 30, weight: .bold, design: .rounded))
                                .monospacedDigit()
                            ProgressView(value: model.headerProgress, total: 100)
                                .progressViewStyle(.linear)
                                .tint(.blue)
                            Text("배치 전체 \(Int(model.totalProgress))%")
                                .foregroundStyle(.secondary)
                                .font(.caption2)
                        }
                    }
                } else {
                    HStack {
                        headerTextBlock
                        Spacer()
                        VStack(alignment: .trailing, spacing: 8) {
                            Text("실행 중 진행률")
                                .foregroundStyle(.secondary)
                                .font(.caption)
                            Text("\(Int(model.headerProgress))%")
                                .font(.system(size: 30, weight: .bold, design: .rounded))
                                .monospacedDigit()
                            ProgressView(value: model.headerProgress, total: 100)
                                .progressViewStyle(.linear)
                                .tint(.blue)
                                .frame(width: 240)
                            Text("배치 전체 \(Int(model.totalProgress))%")
                                .foregroundStyle(.secondary)
                                .font(.caption2)
                        }
                    }
                }
            }
        }
    }

    private var headerTextBlock: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Transcribe Media")
                .font(.system(size: 30, weight: .semibold, design: .rounded))
            Text("오디오/영상 다중 선택 전사")
                .foregroundStyle(.secondary)
            Text("퍼센트는 파일별 진행률이며 파일 길이와 엔진 속도에 따라 서로 다르게 증가합니다.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private func statusSummary(compact: Bool) -> some View {
        card {
            VStack(alignment: .leading, spacing: 10) {
                if compact {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 10) {
                            statusChip(title: "대기", value: model.queuedCount, color: .gray)
                            statusChip(title: "실행", value: model.runningCount, color: .blue)
                        }
                        HStack(spacing: 10) {
                            statusChip(title: "완료", value: model.doneCount, color: .green)
                            statusChip(title: "실패", value: model.failedCount, color: .red)
                        }
                    }
                } else {
                    HStack(spacing: 10) {
                        statusChip(title: "대기", value: model.queuedCount, color: .gray)
                        statusChip(title: "실행", value: model.runningCount, color: .blue)
                        statusChip(title: "완료", value: model.doneCount, color: .green)
                        statusChip(title: "실패", value: model.failedCount, color: .red)
                    }
                }

                Text("엔진: \(model.runtimeEngineDisplayName) | 모델: \(model.runtimeModelDisplayName) | 언어: \(model.selectedLanguageCode) | \(model.runtimeWorkerDisplayName)")
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var fileDropZone: some View {
        card {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("입력 파일")
                        .font(.headline)
                    Spacer()
                    Button("파일 추가") { openPanel() }
                    Button("전체 삭제") { model.clearFiles() }
                        .disabled(model.running || model.selectedFiles.isEmpty)
                }

                ZStack {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .fill(dropTarget ? Color.accentColor.opacity(0.18) : Color.gray.opacity(0.08))
                        .overlay(
                            RoundedRectangle(cornerRadius: 14, style: .continuous)
                                .stroke(dropTarget ? Color.accentColor : Color.gray.opacity(0.2), lineWidth: 1)
                        )

                    if model.selectedFiles.isEmpty {
                        VStack(spacing: 8) {
                            Image(systemName: "tray.and.arrow.down.fill")
                                .font(.largeTitle)
                                .foregroundStyle(.secondary)
                            Text("여기로 파일을 드롭하거나 '파일 추가'를 누르세요")
                                .foregroundStyle(.secondary)
                        }
                        .padding(24)
                    } else {
                        List {
                            ForEach(Array(model.selectedFiles.enumerated()), id: \.offset) { idx, p in
                                HStack {
                                    Text("\(idx + 1)")
                                        .frame(width: 24)
                                        .foregroundStyle(.secondary)
                                    Text(p)
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                            }
                            .onDelete(perform: model.removeFile)
                        }
                        .frame(minHeight: 150)
                        .scrollContentBackground(.hidden)
                        .background(Color.clear)
                    }
                }
                .frame(height: 220)
                .onDrop(of: [UTType.fileURL], isTargeted: $dropTarget) { providers in
                    handleDrop(providers: providers)
                }
            }
        }
    }

    private func controls(compact: Bool) -> some View {
        card {
            VStack(alignment: .leading, spacing: 10) {
                Text("실행 설정")
                    .font(.headline)

                LazyVGrid(
                    columns: compact
                        ? [GridItem(.flexible()), GridItem(.flexible())]
                        : [
                            GridItem(.adaptive(minimum: 180), spacing: 12),
                        ],
                    alignment: .leading,
                    spacing: 10
                ) {
                    Picker("모델", selection: $model.modelPreset) {
                        Text("Whisper Large V3 Turbo").tag("whisper-large-v3-turbo")
                    }
                    .pickerStyle(.menu)

                    if !model.usesStandaloneRuntime {
                        Picker("엔진", selection: $model.enginePreset) {
                            Text("whisper.cpp Metal/CoreML (권장)").tag("cpp_ane")
                            Text("하이브리드").tag("hybrid")
                            Text("MLX 전용").tag("mlx")
                            Text("자동 폴백").tag("auto")
                            Text("whisper.cpp CPU").tag("cpp")
                        }
                        .pickerStyle(.menu)
                    }

                    Picker("언어", selection: $model.languagePreset) {
                        Text("한국어 (ko)").tag("ko")
                        Text("자동 감지").tag("auto")
                        Text("영어 (en)").tag("en")
                        Text("일본어 (ja)").tag("ja")
                        Text("중국어 (zh)").tag("zh")
                        Text("직접 입력").tag("custom")
                    }
                    .pickerStyle(.menu)

                    if model.languagePreset == "custom" {
                        TextField("언어 코드 (예: ko, en, ja)", text: $model.customLanguageCode)
                            .textFieldStyle(.roundedBorder)
                    }

                    Text("엔진: \(model.runtimeEngineDisplayName)")
                        .foregroundStyle(.secondary)
                    if model.usesStandaloneRuntime {
                        Text("내장 런타임 모드")
                            .foregroundStyle(.secondary)
                        Text("현재 패키지된 런타임은 별도 설치 없이 번들 내부 whisper.cpp 경로로 고정되며, 여러 파일은 최대 2개까지 자동 병렬 처리됩니다.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Toggle("워커 자동 튜닝", isOn: $model.autoTuneWorkers)
                        if model.autoTuneWorkers {
                            Text("현재 엔진과 파일 수에 맞춰 백엔드 스크립트의 자동 튜닝 프로필을 그대로 사용합니다.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else {
                            switch model.selectedEngineCode {
                            case "hybrid":
                                Stepper("MLX 워커: \(model.mlxWorkers)", value: $model.mlxWorkers, in: 1...8)
                                Stepper("CPU 워커: \(model.cpuWorkers)", value: $model.cpuWorkers, in: 0...4)
                                Stepper("NPU 워커: \(model.aneWorkers)", value: $model.aneWorkers, in: 0...2)
                                Stepper("최대 동시 작업: \(model.maxWorkers)", value: $model.maxWorkers, in: 1...8)
                            case "mlx", "auto":
                                Stepper("MLX 워커: \(model.mlxWorkers)", value: $model.mlxWorkers, in: 1...8)
                                Stepper("최대 동시 작업: \(model.maxWorkers)", value: $model.maxWorkers, in: 1...8)
                            case "cpp":
                                Stepper("CPU 워커: \(max(1, model.cpuWorkers))", value: $model.cpuWorkers, in: 1...4)
                                Stepper("최대 동시 작업: \(model.maxWorkers)", value: $model.maxWorkers, in: 1...8)
                            case "cpp_ane":
                                Stepper("NPU 워커: \(max(1, model.aneWorkers))", value: $model.aneWorkers, in: 1...2)
                                Stepper("최대 동시 작업: \(model.maxWorkers)", value: $model.maxWorkers, in: 1...8)
                            default:
                                Stepper("최대 동시 작업: \(model.maxWorkers)", value: $model.maxWorkers, in: 1...8)
                            }
                        }
                    }
                }

                Text(model.runtimeModeDescription)
                    .font(.caption)
                    .foregroundStyle(.secondary)

                VStack(alignment: .leading, spacing: 6) {
                    Text("출력 폴더: \(model.outputDirectory.isEmpty ? "원본 파일 폴더" : model.outputDirectory)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    HStack {
                        Button("출력 폴더 선택") { openOutputDirectoryPanel() }
                            .disabled(model.running)
                        Button("기본값 사용") { model.outputDirectory = "" }
                            .disabled(model.running || model.outputDirectory.isEmpty)
                    }
                }

                HStack {
                    Text("실행 언어 코드: \(model.selectedLanguageCode)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Button("환경 진단") { model.runEnvironmentDiagnostics() }
                        .buttonStyle(.bordered)
                        .disabled(model.running)
                    Spacer()
                    if model.running {
                        Button("중지") { model.stop() }
                            .buttonStyle(.borderedProminent)
                            .tint(.red)
                    } else {
                        Button("실행") { model.start() }
                            .buttonStyle(.borderedProminent)
                            .disabled(model.selectedFiles.isEmpty)
                    }
                }
            }
        }
    }

    private var progressSection: some View {
        card {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("진행 상황")
                        .font(.headline)
                    Spacer()
                    Button {
                        model.removeCompletedJobs()
                    } label: {
                        Label("완료 항목 삭제", systemImage: "trash")
                    }
                    .buttonStyle(.bordered)
                }
                Text("파일별 진행률")
                    .foregroundStyle(.secondary)
                    .font(.caption)

                if model.jobs.isEmpty {
                    Text("아직 실행 정보가 없습니다.")
                        .foregroundStyle(.secondary)
                } else {
                    List(model.jobs) { item in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text("\(item.id). \(item.name)")
                                    .font(.system(.body, design: .rounded))
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer()
                                Text(statusText(item.status))
                                    .foregroundStyle(statusColor(item.status))
                                Text("\(Int(item.progress))%")
                                    .font(.system(.body, design: .monospaced))
                                    .frame(width: 54, alignment: .trailing)
                            }
                            ProgressView(value: item.progress, total: 100)
                                .progressViewStyle(.linear)
                                .tint(statusColor(item.status))
                            Text("단계: \(item.detail.isEmpty ? "-" : item.detail)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            HStack {
                                Text("engine: \(item.engine.isEmpty ? "-" : item.engine)")
                                    .foregroundStyle(.secondary)
                                Spacer()
                                if item.elapsed > 0 {
                                    Text(String(format: "%.1fs", item.elapsed))
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .font(.caption)
                        }
                        .padding(.vertical, 4)
                    }
                    .frame(minHeight: 180, maxHeight: 250)
                }
            }
        }
    }

    private var logSection: some View {
        card {
            VStack(alignment: .leading, spacing: 8) {
                Text("로그")
                    .font(.headline)
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(model.logs.enumerated()), id: \.offset) { _, line in
                            Text(line)
                                .font(.system(.caption, design: .monospaced))
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                .frame(minHeight: 140)
                .padding(8)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.black.opacity(0.06))
                )
            }
        }
    }

    private func statusText(_ code: String) -> String {
        switch code {
        case "Q": return "대기"
        case "R": return "실행"
        case "D": return "완료"
        case "F": return "실패"
        default: return code
        }
    }

    private func statusColor(_ code: String) -> Color {
        switch code {
        case "D": return .green
        case "F": return .red
        case "R": return .blue
        default: return .secondary
        }
    }

    private func statusChip(title: String, value: Int, color: Color) -> some View {
        HStack(spacing: 8) {
            Circle()
                .fill(color)
                .frame(width: 8, height: 8)
            Text(title)
                .foregroundStyle(.secondary)
            Text("\(value)")
                .font(.system(.body, design: .monospaced))
                .bold()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.white.opacity(0.45))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(Color.black.opacity(0.06), lineWidth: 1)
        )
    }

    private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        content()
            .padding(12)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(.regularMaterial)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(Color.black.opacity(0.08), lineWidth: 1)
            )
    }

    private func openPanel() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.audio, .movie, .mpeg4Movie, .mpeg2Video, .audiovisualContent]
        if panel.runModal() == .OK {
            model.addFiles(urls: panel.urls)
        }
    }

    private func openOutputDirectoryPanel() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "선택"
        if panel.runModal() == .OK, let url = panel.url {
            model.outputDirectory = url.path
        }
    }

    private func handleDrop(providers: [NSItemProvider]) -> Bool {
        let group = DispatchGroup()
        var urls: [URL] = []
        let lock = NSLock()

        for provider in providers {
            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                group.enter()
                provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                    defer { group.leave() }
                    if let data = item as? Data,
                       let s = String(data: data, encoding: .utf8),
                       let u = URL(string: s) {
                        lock.lock(); urls.append(u); lock.unlock()
                    } else if let url = item as? URL {
                        lock.lock(); urls.append(url); lock.unlock()
                    }
                }
            }
        }

        group.notify(queue: .main) {
            model.addFiles(urls: urls)
        }
        return true
    }
}
