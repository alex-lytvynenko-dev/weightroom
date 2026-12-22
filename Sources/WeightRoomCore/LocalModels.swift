import Foundation

/// A local model, or a program that looks like it is running one.
public struct RunningModel {
    var runner: String
    public var model: String?
    public var weightsGB: Double?
    public var rssGB: Double
    var source: String?
    var pids: [Int] = []
    var stop: String?

    /// "llama.cpp: Qwen3-8B" - how a model is identified between checks.
    var key: String { "\(runner): \(model ?? "unknown model")" }
    public var name: String { model ?? runner }

    var json: JSON {
        var j: JSON = ["runner": .string(runner), "model": JSON(model), "weights_gb": JSON(weightsGB),
                       "rss_gb": .double(rssGB), "source": JSON(source), "pids": .array(pids.map(JSON.int))]
        if let stop { j["stop"] = .string(stop) }
        return j
    }
}

enum LocalModels {
    private static let weightFile = Pattern(#"\.(gguf|safetensors|bin|pt|pth|npz)$"#, ignoreCase: true)
    private static let huggingFaceCache = Pattern(#"models--([^/]+)--([^/]+)"#)
    private static let repositoryID = Pattern(#"[\w.\-/:@]{2,80}"#)  // e.g. unsloth/Llama-3.2-3B
    private static let llamaPrograms: Set = ["llama-server", "llama-cli", "llama-run", "llama-box", "llamafile", "llama-bench"]
    private static let pythonRunners = [
        ("mlx_lm", "MLX"), ("mlx_vlm", "MLX"), ("vllm", "vLLM"), ("unsloth", "Unsloth"),
        ("llama_cpp", "llama.cpp"), ("sglang", "SGLang"), ("ipykernel", "Jupyter kernel"),
    ]
    private static let modelFlags = [
        "--model", "--model-path", "--model_path", "-hf", "--hf-repo", "--hf_repo", "--model-id",
        "--model_name_or_path", "--model-name", "--model_name",
    ]

    // MARK: Processes

    /// Find processes that look like local-LLM workloads in `ps -axo pid=,rss=,command=` output.
    static func detect(_ ps: String) -> [RunningModel] {
        parsePS(ps).compactMap { process in
            let arguments = splitArguments(process.command) ?? process.command.split(whereSeparator: \.isWhitespace).map(String.init)
            guard let runner = runner(of: arguments) else { return nil }
            let rss = process.bytes / bytesPerGB
            guard rss >= (runner == "Python" ? 1.5 : 0.3) else { return nil }

            var found = RunningModel(runner: runner, rssGB: rss, pids: [process.pid])
            let flags = modelFlags + (runner == "llama.cpp" ? ["-m"] : [])
            if let value = argument(after: flags, in: arguments.dropFirst()), !value.isEmpty {
                if FileManager.default.fileExists(atPath: value) {
                    found.model = label(for: value)
                    found.weightsGB = weightsGB(at: value)
                } else if repositoryID.matchesAll(of: value) {
                    found.model = value
                }
                if found.model != nil { found.source = "command line" }
            }
            return found
        }
    }

    static func runner(of arguments: [String]) -> String? {
        guard let program = arguments.first?.baseName.lowercased() else { return nil }
        if llamaPrograms.contains(program) { return "llama.cpp" }
        guard program.hasPrefix("python") else { return nil }
        let text = arguments.dropFirst().joined(separator: " ").lowercased()
        return pythonRunners.first { text.contains($0.0) }?.1 ?? "Python"
    }

    /// The value of the first of `flags` found, written as `--flag value` or `--flag=value`.
    static func argument(after flags: [String], in arguments: ArraySlice<String>) -> String? {
        for (i, argument) in zip(arguments.indices, arguments) {
            for flag in flags {
                if argument == flag, i + 1 < arguments.endIndex { return arguments[i + 1] }
                if argument.hasPrefix(flag + "=") { return String(argument.dropFirst(flag.count + 1)) }
            }
        }
        return nil
    }

    /// Split a command line the way a POSIX shell does. Nil when a quote is left open.
    static func splitArguments(_ line: String) -> [String]? {
        var words: [String] = [], word: String?, quote: Character?, escaped = false
        for c in line {
            if escaped {
                // Inside double quotes a backslash only escapes a quote or another backslash.
                if quote != nil, c != "\"", c != "\\" { word = (word ?? "") + "\\" }
                word = (word ?? "") + String(c)
                escaped = false
            } else if c == "\\", quote != "'" {
                escaped = true
            } else if let open = quote {
                if c == open { quote = nil } else { word = (word ?? "") + String(c) }
            } else if c == "\"" || c == "'" {
                quote = c
                word = word ?? ""
            } else if c == " " || c == "\t" || c.isNewline {
                if let done = word { words.append(done) }
                word = nil
            } else {
                word = (word ?? "") + String(c)
            }
        }
        if quote != nil || escaped { return nil }
        return words + (word.map { [$0] } ?? [])
    }

    /// Combine processes that belong to the same runner and model, largest first.
    static func merge(_ processes: [RunningModel]) -> [RunningModel] {
        var groups: [RunningModel] = []
        for process in processes {
            if let i = groups.firstIndex(where: { $0.runner == process.runner && $0.model == process.model }) {
                groups[i].rssGB += process.rssGB
                groups[i].pids += process.pids
            } else {
                groups.append(process)
            }
        }
        return groups.sortedDescending(by: \.rssGB).map { group in
            var group = group
            group.rssGB = group.rssGB.rounded(2)
            group.weightsGB = group.weightsGB.flatMap { $0 > 0 ? $0.rounded(2) : nil }
            return group
        }
    }

    // MARK: Files

    /// Weight files a process has open or mapped.
    static func openWeightFiles(pid: Int) -> [String] {
        let names = Shell.output([Tool.lsof, "-p", String(pid), "-Fn"], timeout: 5).lines
            .filter { $0.hasPrefix("n") }.map { String($0.dropFirst()) }.filter(weightFile.matches)
        return Array(Set(names).sorted().prefix(50))
    }

    /// A readable model name for a file or folder.
    static func label(for path: String) -> String {
        if let match = huggingFaceCache.groups(in: path) { return "\(match[1])/\(match[2])" }
        var trimmed = path
        while trimmed.hasSuffix("/") { trimmed.removeLast() }
        let name = trimmed.baseName
        if name.lowercased().hasSuffix(".gguf") { return name }
        let folder = path.lastIndex(of: "/").map { String(path[..<$0]).baseName } ?? ""
        let isShard = !folder.isEmpty && folder != "snapshots" && folder != "blobs" && fileSize(path) != nil
        return isShard ? folder : name
    }

    /// Size on disk of a weight file, or of the weight files directly inside a folder.
    static func weightsGB(at path: String) -> Double? {
        if let size = fileSize(path) { return size / bytesPerGB }
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: path) else { return nil }
        let total = names.prefix(400).filter(weightFile.matches).compactMap { fileSize("\(path)/\($0)") }.reduce(0, +)
        return total > 0 ? total / bytesPerGB : nil
    }

    /// Size of a regular file, following links (Hugging Face snapshots are links); nil for anything else.
    private static func fileSize(_ path: String) -> Double? {
        var info = stat()
        guard stat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        return Double(info.st_size)
    }

    // MARK: Ollama and LM Studio

    /// Models loaded in Ollama / LM Studio, asked through their local HTTP APIs.
    static func fromLocalAPIs() -> [RunningModel] {
        let ollama = HTTP.getJSON("http://127.0.0.1:11434/api/ps", timeout: 0.4)?["models"]?.array ?? []
        let studio = HTTP.getJSON("http://127.0.0.1:1234/api/v0/models", timeout: 0.4)?["data"]?.array ?? []
        return ollama.map(ollamaModel) + studio.filter { $0["state"]?.string == "loaded" }.map {
            RunningModel(runner: "LM Studio", model: ($0["id"]?.text ?? "unknown").limited(to: 80), rssGB: 0, source: "LM Studio API")
        }
    }

    static func ollamaModel(_ j: JSON) -> RunningModel {
        let name = j["name"]?.text ?? "unknown"
        let gb = ((j["size"]?.number ?? 0) / bytesPerGB).rounded(2)
        return RunningModel(runner: "Ollama", model: name.limited(to: 80), weightsGB: gb > 0 ? gb : nil, rssGB: gb,
                            source: "Ollama API", stop: "ollama stop \(name)")
    }
}
