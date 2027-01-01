import Foundation
import Testing
@testable import XHSCore

/// The Runner tab's card: what it says and draws for readings, models, contexts, Runner's fit and its buttons.
@Suite struct RunnerLocalTests {
    @Test func hubProfilesWithoutPathsAndCacheNames() throws {
        let doc = #"{"schema":"dojo.runner.profile.v1","profile_id":"small","revision":2,"model":{"source":"hub","repo":"Owner/Repo","tag":"Q4"}}"#
        let form = try RunnerProfileForm(document: Data(doc.utf8))
        #expect(form.title.contains("Owner/Repo"))
        let entry = RunnerCatalogModel(spec: "Owner/Repo:Q4", files: ["Q4/M.gguf"], bytes: 42, architecture: "m", sparse: false)
        #expect(entry.matches(.init(path: "/x/m.GGUF", name: nil, repo: "owner--repo", bytes: 42, parts: 1,
                                    complete: true, in_cache: true, profiles: [])))
    }

    @Test @MainActor func snapshotSymlinksRequireARegularTarget() throws {
        let dir = fixtureDirectory.appendingPathComponent(UUID().uuidString)
        let fm = FileManager.default
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let link = dir.appendingPathComponent("m.gguf"), blob = dir.appendingPathComponent("blob")
        try fm.createSymbolicLink(at: link, withDestinationURL: blob)
        #expect(!RunnerTab.validModelFile(link.path))
        try Data([1]).write(to: blob)
        #expect(RunnerTab.validModelFile(link.path))
        #expect(RunnerTab.sameFile(link.path, blob.path))
    }

    static let gib = 1_073_741_824.0

    @Test @MainActor func linkingReportsRefusalsAndChecksBothFilePaths() throws {
        let path = "/models/test.gguf"
        #expect(RunnerTab.linkProblem(.failure("Controller unavailable"), path: path) == "Controller unavailable")
        func check(_ fit: [String: Any]) throws -> String? {
            let report: [String: Any] = ["answer": "incomplete", "question": ["model_path": path],
                                         "fit": fit, "missing": [], "steps": [], "estimated_bars": []]
            return RunnerTab.linkProblem(.success(try JSONSerialization.data(withJSONObject: report)), path: path)
        }
        #expect(try check(["refusal": ["message": "Unsupported file"]]) == "Unsupported file")
        #expect(try check(["model": [:], "path": "/models/other.gguf"]) != nil)
        #expect(try check(["model": [:], "path": path]) == nil)
    }

    static func measure(_ value: Double?, _ state: String = "measured", reason: String? = nil, unit: String = "bytes") -> [String: Any] {
        var m: [String: Any] = ["unit": unit, "at": "2026-12-19T10:00:00Z", "source": "os", "state": state]
        if let value { m["value"] = value }
        if let reason { m["reason"] = reason }
        return m
    }

    static func decode<T: Decodable>(_ type: T.Type, _ object: Any) throws -> T {
        try JSONDecoder().decode(type, from: JSONSerialization.data(withJSONObject: object))
    }

    static func machine(ram: Double = 64, free: Double = 40, freeState: String = "measured", gpus: [[String: Any]]? = nil) throws -> RunnerReadings.Machine {
        let card: [String: Any] = ["name": "Test GPU", "utilization_pct": measure(nil, "unavailable", reason: "x", unit: "percent"),
                                   "power_w": measure(nil, "unavailable", reason: "x", unit: "watts"),
                                   "temperature_c": measure(nil, "unavailable", reason: "x", unit: "celsius"),
                                   "vram_total_bytes": measure(32 * gib), "vram_used_bytes": measure(26 * gib)]
        return try decode(RunnerReadings.Machine.self, [
            "gpus": gpus ?? [card], "ram_total_bytes": measure(ram * gib), "ram_available_bytes": measure(free * gib, freeState),
            "load_1m": measure(0.5, unit: "load"), "cores": measure(16, unit: "cores"),
        ])
    }

    static func server(_ name: String, code: String, ram: [String: Any], vram: [String: Any]?) throws -> RunnerReadings.Server {
        func bar(_ memory: String, _ runner: [String: Any]) -> [String: Any] {
            ["memory": memory, "device": memory == "vram" ? "Test GPU" : NSNull(), "mode": "live", "total": measure(64 * gib),
             "this_runner": runner, "other": measure(0), "free": measure(0)]
        }
        var bars = [bar("host_ram", ram)]
        if let vram { bars.insert(bar("vram", vram), at: 0) }
        return try decode(RunnerReadings.Server.self, [
            "name": name, "instance_id": name, "condition": ["code": code, "message": code.capitalized],
            "slots": ["busy": measure(0, unit: "slots"), "total": measure(1, unit: "slots")],
            "memory": ["bars": bars],
        ])
    }

    static let choicesJSON: [String: Any] = [
        "checked_at": "2026-12-19T10:00:00Z", "runner_version": "1.27.0", "free_disk_bytes": 400 * gib, "errors": [],
        "models": [
            ["path": "/m/big.gguf", "name": "big.gguf", "repo": "org/big", "bytes": 60 * gib, "parts": 1, "complete": true, "in_cache": true, "profiles": []],
            ["path": "/m/coder.gguf", "name": "coder.gguf", "repo": "org/coder", "bytes": 18 * gib, "parts": 1, "complete": true, "in_cache": true,
             "profiles": ["coder"]],
            ["path": "/m/gone.gguf", "name": "gone.gguf", "repo": NSNull(), "bytes": NSNull(), "parts": 1, "complete": false, "in_cache": false,
             "profiles": ["gone"]],
        ],
        "profiles": [
            ["profile_id": "coder", "path": "/m/coder.gguf", "context": "auto", "kv": "auto", "error": NSNull()],
            ["profile_id": "gone", "path": "/m/gone.gguf", "context": 8192, "kv": NSNull(), "error": NSNull()],
        ],
    ]

    static func preview(answer: String, context: Int?, chosen: [String: Any]?, steps: [[String: Any]], trained: Int = 131_072,
                        vram: Double? = 29, ram: Double = 3, launch: [String: Any]? = nil) throws -> RunnerLocal.Preview {
        var bars: [[String: Any]] = [["memory": "host_ram", "device": NSNull(), "parts": [["code": "host_required", "bytes": ram * gib]]]]
        if let vram {
            bars.insert(["memory": "vram", "device": "Test GPU", "parts": [["code": "weights", "bytes": (vram - 5) * gib],
                                                                         ["code": "cache_and_buffers", "bytes": 5 * gib]]], at: 0)
        }
        let none: Any = NSNull()
        let fields: [String: Any] = [
            "launch": launch.map { $0 as Any } ?? none,
            "answer": answer, "checked_at": "2026-12-19T10:04:00Z", "runner_version": "1.27.0", "context": context.map { $0 as Any } ?? none,
            "kv_format": "q8", "gpu_layers": 48, "layers": 48, "chosen": chosen.map { $0 as Any } ?? none, "trained_context": trained,
            "steps": steps, "estimated_bars": bars, "missing": [] as [Any], "fit": ["refusal": none],
        ]
        return try decode(RunnerLocal.Preview.self, fields)
    }

    static func listed(_ primary: RunnerLocal.Primary = .init(profile: "coder", elsewhere: nil, revision: 4, serving: nil)) throws -> RunnerLocal {
        var card = RunnerLocal(unified: false)
        card.controllerRunning = true
        card.choices = try decode(RunnerLocal.Choices.self, choicesJSON)
        card.primary = primary
        card.model = "/m/coder.gguf"
        return card
    }

    // MARK: memory

    @Test func oneReadingWithoutASupervisorShowsUseAndSaysRunnersShareIsNotKnown() throws {
        var card = RunnerLocal(unified: false)
        card.controllerRunning = false
        card.readings = .once(try Self.machine())
        let bars = card.view().bars
        #expect(bars.map(\.title) == ["RAM", "VRAM · Test GPU"])
        let ram = bars[0]
        #expect(ram.drawn && ram.runner == nil)
        #expect(abs(ram.other - 24.0 / 64) < 1e-9)
        #expect(ram.lines[0].text == "In use 24.00 GiB · available 40.00 GiB of 64.00 GiB")
        #expect(ram.lines[1].text.hasPrefix("Runner's share not known"))
        #expect(card.view().readingsNote?.text.contains("Read once") == true)
        #expect(card.view().status.text == "Local controller not running")
    }

    @Test func aGPUWithoutNumbersIsAnEmptyBarWithItsReason() throws {
        var card = RunnerLocal(unified: false)
        let card0: [String: Any] = ["name": NSNull(), "utilization_pct": Self.measure(nil, "unavailable", reason: "x", unit: "percent"),
                                    "power_w": Self.measure(nil, "unavailable", reason: "x", unit: "watts"),
                                    "temperature_c": Self.measure(nil, "unavailable", reason: "x", unit: "celsius"),
                                    "vram_total_bytes": Self.measure(nil, "unavailable", reason: "nvidia-smi was not found"),
                                    "vram_used_bytes": Self.measure(nil, "unavailable", reason: "nvidia-smi was not found")]
        card.readings = .once(try Self.machine(gpus: [card0]))
        let vram = card.view().bars[1]
        #expect(vram.title == "VRAM" && !vram.drawn && vram.runner == nil && vram.other == 0 && vram.estimate == nil)
        #expect(vram.lines.map(\.text) == ["Not available (nvidia-smi was not found)"])
    }

    @Test func liveReadingsCountRunningServersAndNotPausedOnes() throws {
        var card = RunnerLocal(unified: false)
        let running = try Self.server("coder", code: "ok", ram: Self.measure(2 * Self.gib), vram: Self.measure(20 * Self.gib))
        let paused = try Self.server("helper", code: "paused", ram: Self.measure(nil, "unavailable", reason: "Runner is not running"),
                                     vram: Self.measure(nil, "unavailable", reason: "Runner is not running"))
        card.readings = .live(RunnerReadings(telemetry: [running, paused], machine: try Self.machine()))
        let bars = card.view().bars
        #expect(abs((bars[0].runner ?? -1) - 2.0 / 64) < 1e-9)
        #expect(bars[0].lines[0].text == "Runner 2.00 GiB · other 22.00 GiB · available 40.00 GiB of 64.00 GiB")
        #expect(abs((bars[1].runner ?? -1) - 20.0 / 32) < 1e-9)
        #expect(abs(bars[1].other - 6.0 / 32) < 1e-9)
        let note = try #require(card.view().readingsNote?.text)
        #expect(note.contains("coder ok") && note.contains("helper paused, holds no memory"), "\(note)")

        // The same server running again with its share not measured: no number is made up for it.
        let unknown = try Self.server("helper", code: "ok", ram: Self.measure(nil, "unavailable", reason: "Process resident memory is not available"),
                                      vram: nil)
        card.readings = .live(RunnerReadings(telemetry: [running, unknown], machine: try Self.machine()))
        let ram = card.view().bars[0]
        #expect(ram.runner == nil && abs(ram.other - 24.0 / 64) < 1e-9)
        #expect(ram.lines[1].text == "Runner's share not available (Process resident memory is not available)")

        // No server: Runner holds nothing, and says so.
        card.readings = .live(RunnerReadings(telemetry: [], machine: try Self.machine()))
        #expect(card.view().bars[0].runner == 0)
        #expect(card.view().bars[0].lines[0].text.hasPrefix("Runner none running"))
    }

    @Test func metalPlacementSeparatesMemoryFromExecution() throws {
        var card = try Self.listed()
        card.unified = true
        for (plan, mode, reason, label) in [
            ("device", "mixed", "", "Metal + CPU"),
            ("device", "full", "", "Metal"),
            ("device", "partial", "", "Metal + CPU"),
            ("host", "", "", "GPU placement unknown"),
            ("host", "", "runs_on_cpu", "CPU only"),
            ("host", "cpu", "", "CPU only")
        ] {
            var fit: [String: Any] = ["verdict": ["plan": plan], "machine": ["gpu": "Apple GPU"]]
            if !mode.isEmpty { fit["plans"] = ["device": ["placement": ["backend": "metal", "mode": mode]]] }
            if !reason.isEmpty { fit["notes"] = [["code": reason]] }
            let p = try Self.decode(RunnerLocal.Preview.self, [
                "answer": "fits", "context": 4096, "steps": [], "missing": [], "fit": fit,
                "estimated_bars": [["memory": "unified", "parts": [["code": "host_required", "bytes": 2 * Self.gib]]]],
            ])
            card.check = .answer(.init(path: "/m/coder.gguf", context: .auto), p)
            #expect(p.placement == label)
            #expect(card.view().studio.setup.explanation.contains(label))
        }
    }

    @Test func unifiedMemoryIsOnePoolCountedOnce() throws {
        var card = RunnerLocal(unified: true)
        card.readings = .once(try Self.machine())
        #expect(card.view().bars.map(\.title) == ["Unified memory"])
    }

    @Test func unifiedMemoryShowsEstimatedAvailabilityWithAndWithoutASupervisor() throws {
        var card = RunnerLocal(unified: true)
        let machine = try Self.machine(ram: 8, free: 2, freeState: "estimated")
        for live in [false, true] {
            card.readings = live ? .live(.init(telemetry: [], machine: machine)) : .once(machine)
            let view = card.view()
            let bar = try #require(view.bars.first)
            #expect(bar.drawn && bar.other == 0.75)
            #expect(bar.lines.first?.text.contains("estimated") == true)
            let meter = try #require(view.studio.meters.first)
            #expect((meter.title, meter.total, meter.figure) == ("Unified memory", "8.0 GiB", "2.0"))
            #expect(meter.unit == "GiB available (estimated)")
            #expect(meter.segments.map(\.fraction).reduce(0, +) == 0.75)
        }
        card.readings = .once(try Self.machine(ram: 8, free: 2, freeState: "unavailable"))
        #expect(card.view().studio.meters.first?.figure == nil)
    }

    // MARK: models and contexts

    @Test func anEarlierRunnerIsOfferedBeforeAnOnlineInstall() throws {
        var card = RunnerLocal()
        card.choices = try Self.decode(RunnerLocal.Choices.self, [
            "earlier_runner": "1.25.1", "models": [], "profiles": [], "errors": ["The next start will copy in the earlier Runner 1.25.1."]
        ] as [String: Any])
        let view = card.view()
        #expect(view.actions.first?.title == "Use earlier Runner 1.25.1")
        #expect(!view.actions.contains { $0.id == "versions" })
        #expect(view.modelsNote?.text.hasPrefix("The next start") == true)
    }

    @Test func theListIsANotePressUntilListedAndDownloadedIsNotAFit() throws {
        var card = RunnerLocal(unified: false)
        #expect(card.view().actions.map(\.id) == ["list"])
        #expect(card.view().models.isEmpty && card.view().contexts.isEmpty)
        #expect(card.view().modelsNote?.text.contains("No model is loaded") == true)
        card = try Self.listed()
        let titles = card.view().models.map(\.title)
        #expect(titles == ["big.gguf · 60.00 GiB · downloaded · fit not checked",
                           "coder.gguf · 18.00 GiB · downloaded · fit not checked · profile coder",
                           "gone.gguf · size not known · incomplete · files missing · profile gone"])
        #expect(card.view().modelsNote?.text.contains("says nothing of fit") == true)
        #expect(card.view().preview.map(\.text) == ["Fit not checked for this choice. Choose a model or context, or press Recheck selected model."])
        #expect(card.view().disk?.text == "Disk · Selected model 18.00 GiB in Runner's download cache, nothing to download · Runner's cache disk 400.00 GiB free")
    }

    @Test func checkedFitsComeFirstAndNoPresetFittingIsNeverAFit() throws {
        var card = try Self.listed()
        card.verdicts["/m/coder.gguf"] = try Self.preview(answer: "fits_with_kv", context: 65536,
                                                          chosen: ["tokens": 65536, "kv": "q8", "may_page": false], steps: [])
        card.verdicts["/m/big.gguf"] = try Self.preview(answer: "pages", context: 16384,
                                                        chosen: ["tokens": 16384, "kv": "q8", "may_page": true], steps: [])
        let titles = card.view().models.map(\.title)
        #expect(titles[0].hasPrefix("coder.gguf") && titles[0].contains("fits, Auto 65536"))
        #expect(titles[1].hasPrefix("big.gguf") && titles[1].contains("no preset size fits now") && !titles[1].contains("fits,"))
        #expect(titles[2].hasPrefix("gone.gguf"))
    }

    @Test func contextsAreAutoAndThePresetsUpToTheTrainedContextMarkedByRunnersAnswers() throws {
        var card = try Self.listed()
        #expect(card.view().contexts.map(\.id) == ["auto", "262144", "131072", "65536", "32768", "16384", "8192", "4096"])
        let steps: [[String: Any]] = [
            ["context": 100_000, "answer": "pages", "kv_format": "f16", "auto_takes": false],
            ["context": 65536, "answer": "fits", "kv_format": "f16", "auto_takes": true],
        ]
        let p = try Self.preview(answer: "fits", context: 65536, chosen: ["tokens": 65536, "kv": NSNull(), "may_page": false], steps: steps,
                                 trained: 100_000)
        card.check = .answer(.init(path: "/m/coder.gguf", context: .auto), p)
        let options = card.view().contexts
        #expect(options.map(\.id) == ["auto", "100000", "65536", "32768", "16384", "8192", "4096"])
        #expect(options[0].title == "Auto · largest fitting size (now 65536)")
        #expect(options[1].title == "100000 · would page · trained context")
        #expect(options[2].title == "65536 · fits")
        #expect(options[3].title == "32768", "a size not asked is not marked")
    }

    // MARK: the preview and its buttons

    @Test func autoSaysWhichSizeItTakesAndThatTheEstimateIsAgainstMemoryFreeThen() throws {
        var card = try Self.listed()
        card.readings = .once(try Self.machine())
        let steps: [[String: Any]] = [
            ["context": 131_072, "answer": "partial_gpu", "kv_format": "f16", "auto_takes": false],
            ["context": 65536, "answer": "fits_with_kv", "kv_format": "q8", "auto_takes": true],
        ]
        card.check = .answer(.init(path: "/m/coder.gguf", context: .auto),
                             try Self.preview(answer: "fits_with_kv", context: 65536, chosen: ["tokens": 65536, "kv": "q8", "may_page": false], steps: steps))
        let lines = card.view().preview.map(\.text)
        #expect(lines[0] == "Runner's fit · Fits with a compressed KV cache · 65536 tokens · KV q8 · 48 of 48 layers on the GPU")
        #expect(lines[1] == "Auto takes 65536 tokens, the largest size that fits (131072 did not).")
        #expect(lines.contains("Estimate · VRAM ≈ 29.00 GiB (weights 24.00 GiB, cache and buffers 5.00 GiB) · RAM ≈ 3.00 GiB"))
        #expect(lines.last?.contains("against the memory free then") == true)
        let vram = card.view().bars[1]
        #expect(abs((vram.estimate ?? 0) - 29.0 / 32) < 1e-9 && vram.estimateFits)
        #expect(vram.lines.last?.text.contains("Runner's estimate against memory free when it was asked") == true)
        let save = try #require(card.view().actions.first { $0.id == "save" })
        #expect(save.enabled)
        #expect(card.view().note == "Use profile coder as Primary for new panes. Nothing starts.")
        #expect(card.view().actions.first { $0.id == "start" }?.enabled == true, "the choice is Primary's own profile")
    }

    @Test func noPresetFittingPartialOffloadAndNotFittingAreEachSaidAndOnlyOffloadMaySave() throws {
        var card = try Self.listed()
        // Auto with nothing that fits: the paging fallback is said, and is no fit.
        card.check = .answer(.init(path: "/m/coder.gguf", context: .auto),
                             try Self.preview(answer: "pages", context: 16384, chosen: ["tokens": 16384, "kv": "q8", "may_page": true], steps: []))
        var view = card.view()
        #expect(view.preview.contains { $0.tone == .warn && $0.text.hasPrefix("No size fits in memory now. A start would take 16384 tokens with KV q8 and may page") })
        #expect(view.actions.first { $0.id == "save" }?.enabled == false)
        #expect(view.actions.first { $0.id == "start" }?.enabled == false)
        #expect(view.note?.hasPrefix("No preset size fits in memory now") == true)

        // A fixed size with some layers on the CPU: said, and allowed.
        card.context = .tokens(131_072)
        card.check = .answer(.init(path: "/m/coder.gguf", context: .tokens(131_072)),
                             try Self.preview(answer: "partial_gpu", context: 131_072, chosen: nil,
                                              steps: [["context": 131_072, "answer": "partial_gpu", "kv_format": "f16", "auto_takes": NSNull()]]))
        view = card.view()
        #expect(view.preview[0].text.hasPrefix("Runner's fit · Fits with some layers on the CPU") && view.preview[0].tone == .warn)
        #expect(view.preview.contains { $0.text.hasPrefix("A start at a fixed size goes ahead whatever the fit says") })
        #expect(view.actions.first { $0.id == "save" }?.enabled == true)
        #expect(view.note?.contains("Save profile coder-131072 (context 131072") == true, "\(view.note ?? "")")

        // Does not fit, at a size above the trained context: both said, and no save.
        card.context = .tokens(262_144)
        card.check = .answer(.init(path: "/m/coder.gguf", context: .tokens(262_144)),
                             try Self.preview(answer: "does_not_fit", context: 262_144, chosen: nil, steps: []))
        view = card.view()
        #expect(view.preview[0].text.hasPrefix("Runner's fit · Does not fit"))
        #expect(view.preview.contains { $0.text == "262144 tokens is above the model's trained context of 131072 tokens." })
        #expect(view.actions.first { $0.id == "save" }?.enabled == false)
        #expect(view.note?.hasPrefix("Runner says this does not fit") == true)
    }

    @Test func switchingFromAManualSizeBackToAutoUsesTheAnswerForAutoOnly() throws {
        var card = try Self.listed()
        let auto = try Self.preview(answer: "fits", context: 65536, chosen: ["tokens": 65536, "kv": NSNull(), "may_page": false], steps: [])
        card.context = .tokens(32768)
        card.check = .answer(.init(path: "/m/coder.gguf", context: .tokens(32768)),
                             try Self.preview(answer: "fits", context: 32768, chosen: nil, steps: []))
        card.verdicts["/m/coder.gguf"] = auto
        #expect(card.view().preview[0].text.contains("32768 tokens"))
        card.context = .auto
        // The manual answer is not shown for Auto: Check fits' answer at Auto is, the same question.
        #expect(card.view().preview[1].text == "Auto takes 65536 tokens, the largest size that fits.")
        #expect(card.view().contexts[0].title == "Auto · largest fitting size (now 65536)")
        #expect(card.view().actions.first { $0.id == "save" }?.enabled == true)
        // While Auto is asked again, nothing older stands for it, and nothing can be saved.
        card.check = .checking(.init(path: "/m/coder.gguf", context: .auto))
        #expect(card.view().preview.map(\.text) == ["Asking Runner's fit about coder.gguf at Auto…"])
        #expect(card.view().actions.first { $0.id == "save" }?.enabled == false)
        #expect(card.view().note == "Choosing a model or a context asks Runner's fit about it and changes nothing.")
        // Back to the manual size with no answer for it: not checked.
        card.context = .tokens(32768)
        card.check = .answer(.init(path: "/m/coder.gguf", context: .auto), auto)
        #expect(card.view().preview.map(\.text) == ["Fit not checked for this choice. Choose a model or context, or press Recheck selected model."])
        #expect(card.view().actions.first { $0.id == "save" }?.enabled == false)
    }

    @Test func theQuestionUsesTheModelsOwnProfileForItsContextElseTheFileAsSavedFromHere() throws {
        let card = try Self.listed()
        #expect(card.question(path: "/m/coder.gguf", context: .auto) as NSDictionary == ["profile_id": "coder"])
        #expect(card.question(path: "/m/coder.gguf", context: .tokens(8192)) as NSDictionary == ["path": "/m/coder.gguf", "context": 8192])
        #expect(card.question(path: "/m/big.gguf", context: .auto) as NSDictionary == ["path": "/m/big.gguf", "context": "auto"])
    }

    @Test func newProfileNamesAreSafeAndUnique() throws {
        var card = try Self.listed()
        card.model = "/m/big.gguf"
        #expect(card.newProfileName() == "big")
        card.context = .tokens(8192)
        #expect(card.newProfileName() == "big-8192")
        card.model = "/m/coder.gguf"
        card.context = .auto
        #expect(card.reusableProfile() == "coder")
        #expect(card.newProfileName() == "coder-2", "coder is taken")
    }

    @Test func savingIsOffWhilePrimaryIsElsewhereOrServingKeepsItsMemory() throws {
        var card = try Self.listed(.init(profile: nil, elsewhere: "the local override", revision: 4, serving: nil))
        card.check = .answer(.init(path: "/m/coder.gguf", context: .auto),
                             try Self.preview(answer: "fits", context: 65536, chosen: ["tokens": 65536, "kv": NSNull(), "may_page": false], steps: []))
        #expect(card.view().status.text == "Primary · the local override")
        #expect(card.view().actions.first { $0.id == "save" }?.enabled == false)
        #expect(card.view().note?.hasPrefix("Set as default model is off while Primary is the local override") == true)
        card.primary = .init(profile: "coder", elsewhere: nil, revision: 4, serving: "primary")
        card.model = "/m/big.gguf"
        card.check = .answer(.init(path: "/m/big.gguf", context: .auto),
                             try Self.preview(answer: "fits", context: 32768, chosen: ["tokens": 32768, "kv": NSNull(), "may_page": false], steps: []))
        #expect(card.view().status.text == "Primary · coder · serving as primary")
        #expect(card.view().preview.last?.text == "primary keeps its memory until it is stopped.")
        #expect(card.view().note == "Save profile big (context Auto, KV and GPU layers Runner's choice, one slot) and use it as Primary for new panes. Nothing starts, and primary keeps running for its panes.")
        #expect(card.view().actions.contains { $0.id == "start" } == false, "Primary serves already")
    }

    @Test func theMachineAnswerOfAnOlderProgramIsSaidNotGuessed() throws {
        if case .failure(let p) = RunnerLocal.machine(Data(), exit: 2) { #expect(p.why.contains("cannot read memory without a supervisor")) } else { Issue.record("no failure") }
        if case .failure = RunnerLocal.machine(Data("{}".utf8), exit: 0) {} else { Issue.record("no failure") }
        let good = try JSONSerialization.data(withJSONObject: ["schema": RunnerControl.schema, "ok": true, "id": NSNull(), "result": ["machine": [
            "gpus": [], "ram_total_bytes": Self.measure(8 * Self.gib), "ram_available_bytes": Self.measure(4 * Self.gib),
            "load_1m": Self.measure(0.1, unit: "load"), "cores": Self.measure(8, unit: "cores")]]])
        if case .success(let m) = RunnerLocal.machine(good, exit: 0) { #expect(m.ram_total_bytes.value == 8 * Self.gib) } else { Issue.record("no reading") }
    }

    @Test func theLookKeepsOnlyASocketPathThatCanBeOne() throws {
        func look(_ socket: Any) throws -> String? {
            let answer: [String: Any] = ["schema": RunnerControl.schema, "ok": true, "result": [
                "supervisor": ["version": "0.4.0", "pid": 7, "started_at": "now"], "instances": [], "endpoints": [], "socket": socket]]
            guard case .status(let s) = RunnerControl.read(try JSONSerialization.data(withJSONObject: answer), exit: 0) else { return "none" }
            return s.socket
        }
        #expect(try look("/run/user/1000/dojo/runner.sock") == "/run/user/1000/dojo/runner.sock")
        #expect(try look("relative.sock") == nil)
        #expect(try look("/a\nb") == nil)
        #expect(try look(String(repeating: "/x", count: 60)) == nil)
        #expect(try look(5) == nil)
    }

    // MARK: the Studio grouping

    @Test func studioMetersKeepIdenticallyNamedDevicesAndStaleFreeReadingsDistinct() throws {
        func gpu(_ used: Double) -> [String: Any] {
            ["name": "Same", "utilization_pct": Self.measure(0, unit: "percent"),
             "power_w": Self.measure(0, unit: "watts"), "temperature_c": Self.measure(0, unit: "celsius"),
             "vram_total_bytes": Self.measure(32 * Self.gib), "vram_used_bytes": Self.measure(used * Self.gib)]
        }
        var card = RunnerLocal(unified: false)
        card.readings = .once(try Self.machine(freeState: "stale", gpus: [gpu(2), gpu(17)]))
        let meters = card.view().studio.meters
        #expect(meters[0].notes.contains { $0.text.hasPrefix("Reading stale") })
        #expect(meters[1].figure == "30.0")
        #expect(meters[2].figure == "15.0")
    }

    @Test func studioMetersShowFreeFiguresTotalsAndLegendsAndTheDiskOnceListed() throws {
        var card = RunnerLocal(unified: false)
        let running = try Self.server("coder", code: "ok", ram: Self.measure(2 * Self.gib), vram: Self.measure(20 * Self.gib))
        card.readings = .live(RunnerReadings(telemetry: [running], machine: try Self.machine()))
        var meters = card.view().studio.meters
        #expect(meters.map(\.title) == ["RAM", "VRAM · Test GPU", "Disk"])
        #expect((meters[0].figure, meters[0].total, meters[0].unit) == ("40.0", "64 GiB", "GiB free"))
        #expect(meters[0].legend.map(\.text) == ["Runner 2.0", "Other 22.0"])
        #expect(meters[0].segments.map(\.part) == [.runner, .other])
        #expect((meters[1].figure, meters[1].total) == ("6.0", "32 GiB"))
        #expect(meters[1].legend.map(\.text) == ["Runner 20.0", "Other 6.0"])
        #expect(meters[2].figure == nil && meters[2].segments.isEmpty && meters[2].notes.map(\.text) == ["Read with the models: press Load local models."])
        // Listed: the disk of Runner's cache, and the estimate on the pools it touches.
        card.choices = try Self.decode(RunnerLocal.Choices.self, Self.choicesJSON.merging(["total_disk_bytes": 1000 * Self.gib]) { $1 })
        card.primary = .init(profile: "coder", elsewhere: nil, revision: 4, serving: nil)
        card.model = "/m/coder.gguf"
        card.check = .answer(.init(path: "/m/coder.gguf", context: .auto),
                             try Self.preview(answer: "fits", context: 65536, chosen: ["tokens": 65536, "kv": NSNull(), "may_page": false], steps: []))
        meters = card.view().studio.meters
        #expect((meters[2].figure, meters[2].total) == ("400.0", "1000 GiB"), "\(meters[2])")
        #expect(meters[2].legend.map(\.text) == ["Used 600.0"])
        #expect(abs((meters[1].estimate ?? 0) - 29.0 / 32) < 1e-9)
        #expect(meters[1].notes.contains { $0.text.hasPrefix("Selected model ≈ 29.00 GiB") })
        // Without a supervisor no share is drawn, and why is said.
        card.readings = .once(try Self.machine())
        meters = card.view().studio.meters
        #expect(meters[0].segments.map(\.part) == [.used] && meters[0].legend.map(\.text) == ["In use 24.0"])
        #expect(meters[0].notes.first?.text.hasPrefix("Runner's share not known") == true)
    }

    @Test func aCheckedSelectionCanStartWithoutChangingPrimary() throws {
        var card = try Self.listed()
        card.model = "/m/big.gguf"
        #expect(card.view().studio.setup.primary?.enabled != true)
        card.check = .answer(.init(path: "/m/big.gguf", context: .auto),
                             try Self.preview(answer: "fits", context: 65536, chosen: ["tokens": 65536, "may_page": false], steps: []))
        let setup = card.view().studio.setup
        #expect(setup.primary == .init(id: "run", title: "Start model", enabled: true))
        #expect(setup.more.contains { $0.id == "save" && $0.enabled })
    }

    @Test func loadedSettingsComeOnlyFromTheLiveServer() throws {
        var card = try Self.listed()
        var loaded = try Self.server("worker", code: "ok", ram: Self.measure(1024), vram: nil)
        loaded.loaded_context = 8192
        loaded.loaded_gpu_layers = 12
        card.readings = .live(RunnerReadings(telemetry: [loaded], machine: try Self.machine()))
        card.browser.discover = true
        #expect(card.view().studio.header.detail.contains("8192 tokens loaded · 12 layers on GPU"))
        card.readings = .once(try Self.machine())
        #expect(!card.view().studio.header.detail.contains("tokens loaded"))
    }

    @Test func studioSetupTilesStatusAndTheMainButton() throws {
        var card = try Self.listed()
        var setup = card.view().studio.setup
        #expect(setup.modelHint == "Fit not checked" && setup.contextHint == "Largest fit")
        #expect(setup.tiles.map(\.title) == ["RAM", "VRAM", "Disk"] && setup.tiles.map(\.figure) == ["–", "–", "18.0"])
        // The choice is Primary's own profile: Start Primary, off until its fit is checked.
        #expect(setup.status == "Fit not checked" && setup.primary?.id == "start" && setup.primary?.enabled == false)
        #expect(setup.more.map(\.id) == ["list", "check"])
        #expect(card.view().studio.browser.analyze?.title == "Analyze what models fit this machine")
        card.check = .answer(.init(path: "/m/coder.gguf", context: .auto),
                             try Self.preview(answer: "fits_with_kv", context: 65536, chosen: ["tokens": 65536, "kv": "q8", "may_page": false], steps: []))
        setup = card.view().studio.setup
        #expect(setup.modelHint == "Fits this machine" && setup.modelMood == .good)
        #expect(setup.tiles.map(\.figure) == ["3.0", "29.0", "18.0"])
        #expect(setup.status == "Fits at 65536 tokens" && setup.statusMood == .good)
        #expect(setup.primary?.id == "start" && setup.primary?.enabled == true, "the choice is Primary's own profile, not running")
        #expect(setup.tilesNote == "GiB · Runner's estimate at " + setup.tilesNote.suffix(5) && setup.warnings.isEmpty)
        #expect(setup.details.first?.text.hasPrefix("Runner's fit · Fits with a compressed KV cache") == true)
        #expect(setup.details.contains { $0.text.hasPrefix("Estimated by Runner 1.27.0's fit at") })
        // Nothing fits: no normal quick start.
        card.check = .answer(.init(path: "/m/coder.gguf", context: .auto),
                             try Self.preview(answer: "pages", context: 16384, chosen: ["tokens": 16384, "kv": "q8", "may_page": true], steps: []))
        setup = card.view().studio.setup
        #expect(setup.modelHint == "No preset size fits now" && setup.statusMood == .warn && setup.primary?.enabled == false)
        #expect(setup.warnings.map(\.text) == ["No size fits in memory now. A start would take 16384 tokens with KV q8 and may page from disk, which is slow."])
        #expect(!setup.details.contains { $0.tone == .warn && $0 != setup.details.first })
        // What Primary serves now is loaded already.
        card.primary = .init(profile: "coder", elsewhere: nil, revision: 4, serving: "primary")
        setup = card.view().studio.setup
        #expect(setup.status == "Already loaded" && setup.primary == .init(id: "loaded", title: "Loaded", enabled: false))
        // A manual size says what a fixed size does.
        card.context = .tokens(8192)
        #expect(card.view().studio.setup.contextHint == "Fixed size")
        #expect(card.view().studio.setup.explanation == "A fixed size starts as asked, whatever the fit says.")
    }

    @Test func pauseAndStopAreNotShownAsRunningOrLoaded() throws {
        for code in ["paused", "stopped"] {
            var card = try Self.listed(.init(profile: "coder", elsewhere: nil, revision: 1, serving: "primary"))
            let server = try Self.server("primary", code: code, ram: Self.measure(0), vram: nil)
            card.readings = .live(RunnerReadings(telemetry: [server], machine: try Self.machine()))
            #expect(card.view().studio.header.state == code.capitalized)
            #expect(card.view().studio.setup.primary?.id != "loaded")
        }
    }

    @Test func aFailedListStaysVisibleAfterAPreviousSuccess() throws {
        var card = try Self.listed()
        card.listProblem = "The catalogue changed."
        #expect(card.view().studio.setup.warnings.contains { $0.text.contains("catalogue changed") })
        #expect(!card.view().actions.contains { $0.enabled && ["save", "start"].contains($0.id) })
    }

    @Test func theSelectedModelAndTheDownloadCacheMayBeInDifferentFolders() throws {
        var card = try Self.listed()
        card.choices?.cache_root = "/another cache/hf"
        let studio = card.view().studio
        #expect(studio.modelFolder?.path == "/m")
        #expect(studio.cacheFolder?.path == "/another cache/hf")
        card.model = nil
        #expect(card.view().studio.modelFolder == nil)
        for value in ["relative", "https://example.test", "/bad\npath"] {
            card.choices?.cache_root = value
            #expect(card.view().studio.cacheFolder == nil)
        }
    }

    @Test func releasingMemoryClearsOldFailuresWithoutStartingAnotherProbe() throws {
        var card = try Self.listed()
        let path = "/m/coder.gguf"
        let running = try Self.server("primary", code: "ok", ram: Self.measure(2 * Self.gib), vram: nil)
        let paused = try Self.server("primary", code: "paused", ram: Self.measure(0), vram: nil)
        card.observe(.init(telemetry: [running], machine: try Self.machine()))
        let stale = try Self.preview(answer: "partial_gpu", context: 16384, chosen: ["tokens": 16384, "may_page": true], steps: [])
        card.check = .answer(.init(path: path, context: .auto), stale)
        card.verdicts[path] = stale
        card.verdicts["other"] = try Self.preview(answer: "fits", context: 4096, chosen: nil, steps: [])
        card.observe(.init(telemetry: [running], machine: try Self.machine()))
        #expect(card.answer != nil)
        let view = card.view()
        #expect(view.studio.setup.status.contains("GPU"))
        #expect(view.studio.setup.modelHint == "Needs CPU and GPU")
        #expect(view.studio.models.first(where: { $0.selected })?.detail.contains("CPU and GPU") == true)
        #expect(view.contexts.first?.title.contains("GPU") == true)
        #expect(!view.preview.contains { $0.text.contains("No size fits") })
        #expect(view.preview.contains { $0.text.contains("could not confirm") })
        card.observe(.init(telemetry: [paused], machine: try Self.machine()))
        #expect(card.answer == nil && card.atAuto(path) == nil)
        #expect(card.atAuto("other") != nil)
        #expect(card.view().studio.setup.status.contains("Recheck"))
    }

    @Test func studioHeaderAndModelsList() throws {
        var card = RunnerLocal(unified: false)
        card.controllerRunning = false
        #expect(card.view().studio.header == .init(title: "Runner on this computer", state: "Controller not running", mood: .muted,
                                                   detail: "Nothing is managed. Load local models starts the controller without loading a model."))
        card = try Self.listed(.init(profile: "coder", elsewhere: nil, revision: 4, serving: "primary"))
        let running = try Self.server("primary", code: "ok", ram: Self.measure(2 * Self.gib), vram: nil)
        card.readings = .live(RunnerReadings(telemetry: [running], machine: try Self.machine()))
        #expect(card.view().studio.header == .init(title: "coder", state: "Running", mood: .good,
                                                   detail: "Profile coder · server primary · 0 active requests"))
        let paused = try Self.server("primary", code: "paused", ram: Self.measure(nil, "unavailable", reason: "Runner is not running"), vram: nil)
        card.readings = .live(RunnerReadings(telemetry: [paused], machine: try Self.machine()))
        #expect(card.view().studio.header.state == "Paused" && card.view().studio.header.mood == .muted)
        card.verdicts["/m/big.gguf"] = try Self.preview(answer: "fits", context: 32768, chosen: ["tokens": 32768, "kv": NSNull(), "may_page": false],
                                                        steps: [], trained: 131_072)
        let models = card.view().studio.models
        #expect(models.map(\.title) == ["big", "coder", "gone"])
        #expect(models[0].detail == "org/big · trained for 131072 tokens · Fits on GPU · fits, Auto 32768" && models[0].mood == .good && models[0].size == "60.0 GiB")
        #expect(models[1].selected && models[1].mood == .muted && models[1].detail == "org/coder · fit not checked")
        #expect(models[2].mood == .warn && models[2].size == "size not known")
        #expect(card.view().studio.modelsCount == "2 available · 1 missing")
        let missing = try #require(card.choices?.models.first { !$0.complete })
        card.choices = try Self.decode(RunnerLocal.Choices.self, [
            "models": [["path": missing.path, "complete": false, "in_cache": false, "profiles": missing.profiles]],
            "profiles": [], "errors": []
        ])
        #expect(card.view().studio.modelsCount == "0 available · 1 missing")
    }

    @Test func unifiedMemoryIsOneTileAndOneMeter() throws {
        var card = try Self.listed()
        card.unified = true
        card.readings = .once(try Self.machine())
        #expect(card.view().studio.meters.map(\.title) == ["Unified memory", "Disk"])
        #expect(card.view().studio.setup.tiles.map(\.title) == ["Unified", "Disk"])
    }

    @Test func theSavedProfileOfAChoiceIsPrimarysWhenSeveralMatch() throws {
        var json = Self.choicesJSON
        var models = json["models"] as! [[String: Any]]
        models[1]["profiles"] = ["coder", "coder-q8"]
        json["models"] = models
        var profiles = json["profiles"] as! [[String: Any]]
        profiles.append(["profile_id": "coder-q8", "path": "/m/coder.gguf", "context": "auto", "kv": "q8", "error": NSNull()])
        json["profiles"] = profiles
        var card = RunnerLocal(unified: false)
        card.choices = try Self.decode(RunnerLocal.Choices.self, json)
        card.model = "/m/coder.gguf"
        card.primary = .init(profile: "coder-q8", elsewhere: nil, revision: 4, serving: nil)
        #expect(card.reusableProfile() == "coder-q8")
        #expect(card.question(path: "/m/coder.gguf", context: .auto) as NSDictionary == ["profile_id": "coder-q8"])
        card.primary = .init(profile: "coder", elsewhere: nil, revision: 4, serving: nil)
        #expect(card.reusableProfile() == "coder" && card.choiceIsPrimary)
        card.primary = .init(profile: "big", elsewhere: nil, revision: 4, serving: nil)
        #expect(card.reusableProfile() == "coder" && !card.choiceIsPrimary, "no match is Primary: the first")
    }

    @Test func onlyAServingServerIsLoadedAndTheCheckedRevisionIsTheAnswers() throws {
        var card = try Self.listed()
        var p = try Self.preview(answer: "fits", context: 65536, chosen: ["tokens": 65536, "kv": NSNull(), "may_page": false], steps: [])
        p.question = try Self.decode(RunnerLocal.Preview.Question.self, ["profile_id": "coder", "revision": 7])
        card.check = .answer(.init(path: "/m/coder.gguf", context: .auto), p)
        #expect(card.checkedRevision == 7)
        var primary = RunnerLocal.Primary(profile: "coder", elsewhere: nil, revision: 4, serving: "primary")
        primary.state = "unloaded"
        card.primary = primary
        var setup = card.view().studio.setup
        #expect(setup.status == "Fits at 65536 tokens" && setup.primary == .init(id: "start", title: "Start default model", enabled: true))
        #expect(card.view().studio.header.state == "Unloaded")
        primary.state = "loading"
        card.primary = primary
        setup = card.view().studio.setup
        #expect(setup.status == "Primary is loading" && setup.primary == .init(id: "loaded", title: "Loading", enabled: false))
        primary.state = "serving"
        card.primary = primary
        #expect(card.view().studio.setup.status == "Already loaded")
        // An answer about a file is no answer about a saved profile's revision.
        p.question = try Self.decode(RunnerLocal.Preview.Question.self, ["profile_id": "preview", "revision": 0])
        card.check = .answer(.init(path: "/m/coder.gguf", context: .auto), p)
        #expect(card.checkedRevision == nil)
    }

    @Test func pausedOverrideHasControlsEvenWithoutAPrimaryProfile() throws {
        var card = RunnerLocal(unified: false)
        card.primary = .init(profile: nil, elsewhere: nil, revision: 1, serving: nil)
        for (code, state, actions) in [("paused", "Paused", ["play"]), ("working", "Running", ["pause"]),
                                        ("stopped", "Stopped", [])] {
            let item = try Self.server("local", code: code, ram: Self.measure(0), vram: nil)
            card.readings = .live(.init(telemetry: [item], machine: try Self.machine()))
            #expect(card.view().studio.header.state == state)
            #expect(card.playback.filter(\.enabled).map(\.id) == actions)
        }
    }

    @Test func allMatchingDownloadsAreAvailableForScrolling() throws {
        var card = try Self.listed()
        card.choices?.catalog = (1...42).map { n in
            .init(spec: "org/test:file-\(n)", files: ["file-\(n).gguf"], bytes: UInt64(n),
                  architecture: "test", sparse: n.isMultiple(of: 2))
        }
        let all = card.view().studio.browser
        #expect(all.rows.count == 42)
        #expect(all.count == "42")
        card.browser.family = "Dense"
        card.browser.order = "Largest"
        let filtered = card.view().studio.browser
        #expect(filtered.rows.count == 21)
        #expect(filtered.rows.first?.title == "file-41")
        #expect(filtered.rows.last?.title == "file-1")
    }

    @Test func anEarlyHeaderFailureShowsTheControllersReasonWithoutOfferingADownload() throws {
        let item = RunnerCatalogModel(spec: "o/m", files: ["M.gguf"], bytes: 42, architecture: "test", sparse: false)
        let data = try Data(contentsOf: repoRoot.appendingPathComponent("dojo-runner/tests/contract/preview-incomplete.json"))
        let preview = try #require(RunnerLocal.decodePreview(data))
        #expect(preview.steps.isEmpty && preview.question?.context_mode == nil)
        let result = RunnerBrowser().checked(item, cuda: false, question: nil, preview: preview, downloadBytes: nil, diskShort: false)
        #expect(result.detail.contains("HF_TOKEN"))
        #expect(result.download == nil)
    }

    @Test func onlyMemoryRefusalsSayMemoryIsInsufficient() throws {
        let item = RunnerCatalogModel(spec: "o/m", files: ["M.gguf"], bytes: 42, architecture: "test", sparse: false)
        let selection = try Self.decode(RunnerDownload.Selection.self, [
            "model": item.spec, "files": item.files, "revision": String(repeating: "a", count: 40)
        ] as [String: Any])
        for code in ["unreadable", "unsupported", "no_memory", "mtp_partial_split"] {
            let data = try JSONSerialization.data(withJSONObject: [
                "answer": "will_not_load", "steps": [], "estimated_bars": [], "missing": [],
                "question": ["context_mode": "auto", "inkling2_cuda": false, "qwen4_extended_context": false] as [String: Any],
                "fit": ["refusal": ["code": code, "message": "Reason from Runner"]]
            ] as [String: Any])
            let preview = try #require(RunnerLocal.decodePreview(data))
            let result = RunnerBrowser().checked(item, cuda: false, question: selection, preview: preview, downloadBytes: nil, diskShort: false)
            #expect(result.rejected && result.download == nil)
            let memory = ["no_memory", "mtp_partial_split"].contains(code)
            #expect(result.detail == (memory ? "Insufficient memory now" : "Reason from Runner"))
        }
    }

    @Test func catalogFiltersBothListsAndKeepsEstimatesSeparateFromVerifiedFits() throws {
        var card = try Self.listed()
        func model(_ name: String, _ size: Int, _ sparse: Bool) -> RunnerCatalogModel {
            .init(spec: "org/" + name + ":" + name, files: [name + ".gguf"],
                  bytes: UInt64(Self.gib) * UInt64(size), architecture: "test", sparse: sparse)
        }
        let first = model("small", 2, false)
        let second = model("medium", 5, true)
        card.choices?.total_disk_bytes = 400 * 1_073_741_824
        card.choices?.catalog = [first, second, model("too-dense", 120, false), model("coder", 18, false), model("big", 60, true), model("oversize", 500, true)]
        card.readings = .once(try Self.machine(free: 10))
        card.browser.order = "Largest"
        #expect(card.view().studio.browser.rows.map(\.title) == ["medium", "small"])
        card.browser.family = "Dense"
        #expect(card.view().studio.models.map(\.title) == ["coder"])
        #expect(card.view().studio.browser.rows.map(\.title) == ["small"])
        card.browser.family = "MoE"
        #expect(card.view().studio.models.map(\.title) == ["big"])
        #expect(card.view().studio.browser.rows.map(\.title) == ["medium"])
        card.browser.confirmedOnly = true
        #expect(card.view().studio.browser.rows.isEmpty)
        let request = RunnerDownload(model: second.spec, revision: String(repeating: "1", count: 40), files: second.files)
        card.browser.results[second.spec] = .init(detail: "Fits", download: request)
        #expect(card.view().studio.browser.rows.map(\.title) == ["medium"])
        card.browser.results[second.spec] = .init(detail: "Does not fit", rejected: true)
        card.browser.confirmedOnly = false
        #expect(card.view().studio.browser.rows.first?.detail.contains("Does not fit") == true)
    }

    @Test func discoveryGroupsOnlyRelatedVariantsAndKeepsBusyModelsVisible() throws {
        var card = try Self.listed()
        func entry(_ repo: String, _ title: String, _ size: Int) -> RunnerCatalogModel {
            .init(spec: repo + ":" + title, files: [title + ".gguf"], bytes: UInt64(Self.gib) * UInt64(size),
                  architecture: "test", sparse: false)
        }
        let small = entry("a/files", "Model-Q4_K_M", 5)
        let big = entry("a/files", "Model-Q8_0", 22)
        card.choices?.catalog = [big, small, entry("b/files", "Model-Q4_K_M", 7), entry("a/files", "Other-Q4_K_M", 8)]
        card.readings = .once(try Self.machine(free: 1))
        card.browser.discover = true
        card.browser.selected = big.spec
        var panel = card.view().studio.browser
        #expect(panel.rows.count == 3)
        #expect(panel.variants.map(\.id) == [small.spec, big.spec])
        #expect(panel.rows.contains { $0.selected && $0.detail.contains("in use") })
        card.unified = true
        card.readings = .once(try Self.machine(free: 1, freeState: "estimated"))
        #expect(card.view().studio.browser.rows.contains { $0.selected && $0.detail.contains("in use") })
        card.browser.search = "Q8"
        panel = card.view().studio.browser
        #expect(panel.rows.count == 1 && panel.variants.map(\.id) == [big.spec])
        card.browser.search = "coDER"
        #expect(card.view().studio.models.map(\.title) == ["coder"])
    }

    @Test func launchTextKeepsArgumentsSeparateAndHidesPrivateValues() throws {
        let launch = RunnerLocal.Preview.Launch(binary: "/tools/runner",
            arguments: ["--serve", "-m", "/models/$(echo one).gguf", "https://private@host/path?api_key=secret-value"],
            environment: ["RUNNER_QWEN4_CTX_CAP": "1048576", "RUNNER_INKLING2_CUDA": "bad value"])
        let command = try #require(launch.command)
        #expect(command.hasPrefix("RUNNER_QWEN4_CTX_CAP=1048576 /tools/runner --serve -m '/models/$(echo one).gguf'"))
        #expect(!command.contains("private") && !command.contains("secret-value") && !command.contains("bad value"))
    }

    @Test func launchPreviewQuotesTheCurrentChoiceAndNeverInheritsAnotherCheck() throws {
        var card = try Self.listed()
        let asked = RunnerLocal.Asked(path: "/m/coder.gguf", context: .auto)
        let args = ["--serve", "--port", "PORT", "--parent-pid", "PID", "-m", "/m/O'Brien  model.gguf", "-c", "8192", "--ttl", "120"]
        let launch: [String: Any] = ["binary": "/tools with spaces/runner", "arguments": args,
                                     "environment": ["RUNNER_INKLING2_CUDA": "1", "PRIVATE": "never-display"]]
        let preview = try Self.preview(answer: "fits", context: 8192, chosen: ["tokens": 8192, "may_page": false], steps: [], launch: launch)
        card.check = .answer(asked, preview)
        let command = try #require(card.view().studio.command)
        #expect(command == "RUNNER_INKLING2_CUDA=1 '/tools with spaces/runner' --serve --port PORT --parent-pid PID -m " + Shell.quote(args[6]) + " -c 8192 --ttl 120")
        card.browser.discover = true
        #expect(card.view().studio.command == nil)
        card.browser.discover = false
        card.context = .tokens(4096)
        #expect(card.view().studio.command == nil)
        card.context = .auto
        card.check = .checking(asked)
        #expect(card.view().studio.command == nil)
        card.check = .answer(asked, try Self.preview(answer: "fits", context: 8192, chosen: nil, steps: []))
        #expect(card.view().studio.command == nil)
    }

    @Test func aCheckedSplitIsAnAutoFitAndSparseDiskSizeIsNotResidentRam() throws {
        var card = try Self.listed()
        let split = try Self.preview(answer: "partial_gpu", context: 32768, chosen: ["tokens": 32768, "may_page": false], steps: [])
        card.check = .answer(.init(path: "/m/coder.gguf", context: .auto), split)
        card.verdicts["/m/coder.gguf"] = split
        let view = card.view()
        #expect(view.contexts.first?.title.contains("32768") == true)
        #expect(view.studio.models.first?.detail.contains("Auto 32768") == true)
        #expect(view.preview.contains { $0.text.contains("CPU and GPU together at 32768") })
        #expect(view.studio.models.first?.detail.contains("fixed size") == false)
        #expect(card.saveRefusal() == nil)
        card.readings = .once(try Self.machine())
        card.choices?.catalog = [RunnerCatalogModel(spec: "org/test:file", files: ["file.gguf"], bytes: 120 * 1_073_741_824,
                                                   architecture: "test", sparse: true)]
        card.browser.discover = true
        #expect(card.view().studio.browser.rows.first?.detail.contains("working set") == true)
        card.browser.confirmedOnly = true
        #expect(card.view().studio.browser.rows.isEmpty)
    }

    @Test func nativeExpertPlacementAndShortfallsFollowTheDisplayedModel() throws {
        var card = try Self.listed()
        card.readings = .once(try Self.machine())
        func report(short: Bool) throws -> RunnerLocal.Preview {
            let device: [String: Any] = ["placement": ["experts_on_host": "exps_warm_mlock"]]
            let gpu: [String: Any] = ["memory": "vram", "budget_bytes": (short ? 11 : 15) * Self.gib,
                                      "short_bytes": (short ? Self.gib : 0), "parts": [["code": "weights", "bytes": 12 * Self.gib]]]
            let host: [String: Any] = ["memory": "host_ram", "parts": [["code": "host_required", "bytes": 39 * Self.gib]]]
            return try Self.decode(RunnerLocal.Preview.self, [
                "answer": short ? "pages" : "fits", "context": 16384, "steps": [], "missing": [], "kv_format": "fp8",
                "chosen": ["tokens": 16384, "may_page": short] as [String: Any],
                "estimated_bars": [gpu, host], "fit": ["plans": ["device": device], "verdict": ["plan": "device"]],
            ])
        }
        card.choices?.total_disk_bytes = 1024 * 1_073_741_824
        let fits = try report(short: false)
        card.check = .answer(.init(path: "/m/coder.gguf", context: .auto), fits)
        #expect(card.view().studio.setup.status.contains("GPU + RAM"))
        #expect(card.saveRefusal() == nil)
        let item = RunnerCatalogModel(spec: "org/test:file", files: ["file.gguf"], bytes: 51 * 1_073_741_824, architecture: "test", sparse: true)
        card.choices?.catalog = [item]
        card.browser.selected = item.spec
        card.browser.discover = true
        let pull = RunnerDownload(model: item.spec, revision: String(repeating: "a", count: 40), files: item.files)
        card.browser.results[item.spec] = .init(detail: fits.placement, download: pull, preview: fits, downloadBytes: 49 * 1_073_741_824)
        let setup = card.view().studio.setup
        #expect(setup.primary?.id == "download" && setup.status.contains("GPU + RAM"))
        #expect(setup.tiles.map(\.figure) == ["39.0", "12.0", "51.0"])
        #expect(card.diskMeter().estimate == 49.0 / 1024)
        #expect(card.diskMeter().notes.contains { $0.text.contains("49.00 GiB") })
        #expect(setup.details.contains { $0.text.contains("15.00 GiB") && $0.text.contains("VRAM") })
        let limited = try report(short: true)
        card.browser.results[item.spec] = .init(detail: "Insufficient memory", rejected: true, preview: limited)
        let view = card.view()
        #expect(view.bars[0].estimateFits && !view.bars[1].estimateFits)
        #expect(view.studio.setup.status.contains("1.00 GiB") && view.studio.setup.status.contains("VRAM"))
        #expect(view.studio.setup.primary?.id == "checkOnline")
        card.browser.discover = false
        card.check = .answer(.init(path: "/m/coder.gguf", context: .auto), limited)
        #expect(card.view().studio.setup.status.contains("VRAM"))
        #expect(card.saveRefusal() != nil)
    }

    @Test func headerChecksKeepTheContextAndForgetOldDevicePlans() throws {
        var card = try Self.listed()
        let choice = RunnerCatalogModel(spec: "org/test:file", files: ["file.gguf"], bytes: 42, architecture: "sample", sparse: false)
        card.choices?.catalog = [choice]
        card.browser.selected = choice.spec
        card.browser.discover = true
        card.browser.context = .tokens(65536)
        let settings = card.browser.settings(cuda: true)
        #expect(settings["context"] as? Int == 65536 && settings["cuda_opt_in"] as? Bool == true)
        let pull = RunnerDownload(model: choice.spec, revision: String(repeating: "a", count: 40), files: choice.files)
        card.browser.results[choice.spec] = .init(detail: "Fits", download: pull)
        card.setCUDA(true)
        #expect(card.browser.results.isEmpty)
        #expect(card.view().studio.setup.primary?.id == "checkOnline")
    }

    @Test func extendedContextNeedsAnExplicitChoiceForThisFileAndAnExactFitReply() throws {
        var card = try Self.listed()
        let path = "/m/coder.gguf"
        card.model = path
        var payload: [String: Any] = [
            "answer": "fits", "steps": [], "estimated_bars": [], "missing": [],
            "fit": ["model": ["architecture": "qwen4exp"], "context": ["cap": 33215]],
            "extended_context": true, "trained_context": 1048576
        ]
        let normal = try #require(RunnerLocal.decodePreview(JSONSerialization.data(withJSONObject: payload)))
        card.remember(normal, for: path)
        #expect(card.contextOptions().contains { $0.id == "1048576" && $0.title.contains("experimental") })
        #expect(card.contextOptions().contains { $0.id == "33215" && $0.title.contains("default limit") })
        let size = RunnerLocal.Context.tokens(1048576)
        #expect(card.question(path: path, context: size)["qwen4_extended_context"] == nil)
        card.selectContext(size)
        #expect(card.question(path: path, context: size)["qwen4_extended_context"] as? Bool == true)
        #expect(card.question(path: "/m/big.gguf", context: size)["qwen4_extended_context"] == nil)
        let asked = RunnerLocal.Asked(path: path, context: size)
        for enabled in [false, true] {
            payload["question"] = ["context_mode": "fixed", "context": 1048576, "qwen4_extended_context": enabled] as [String: Any]
            card.receive(.success(try JSONSerialization.data(withJSONObject: payload)), for: asked)
            #expect((card.answer != nil) == enabled)
        }
        card.selectContext(.auto)
        #expect(card.extended == nil)
        #expect(card.question(path: path, context: size)["qwen4_extended_context"] == nil)
    }

    @Test func aResolvedFitPathAndSharedMemoryReferToTheSelectedFile() throws {
        let root = fixtureDirectory.appendingPathComponent(UUID().uuidString)
        let fm = FileManager.default
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: root) }
        let model = root.appendingPathComponent("m.gguf")
        try Data().write(to: model)
        let link = root.appendingPathComponent("alias")
        try fm.createSymbolicLink(at: link, withDestinationURL: root)
        var card = try Self.listed()
        let asked = RunnerLocal.Asked(path: link.appendingPathComponent("m.gguf").path, context: .auto)
        card.model = asked.path
        let payload: [String: Any] = [
            "answer": "fits", "steps": [], "missing": [], "header_cpu_only": true,
            "fit": ["path": model.resolvingSymlinksInPath().path],
            "question": ["model_path": asked.path],
            "estimated_bars": [["memory": "unified", "parts": [["code": "weights", "bytes": Self.gib]]]]
        ]
        card.receive(.success(try JSONSerialization.data(withJSONObject: payload)), for: asked)
        #expect(card.answer?.placement.contains("CPU estimate") == true)
        #expect(card.view().studio.setup.tiles.first?.title == "Unified")
        #expect(card.view().studio.setup.tiles.first?.figure == "1.0")
    }

    @Test func aProfileEditedDuringFitCannotSupplyAnotherFilesEstimate() throws {
        var card = try Self.listed()
        let asked = RunnerLocal.Asked(path: "/m/coder.gguf", context: .auto)
        var payload: [String: Any] = ["answer": "fits", "steps": [], "estimated_bars": [], "missing": []]
        for (file, cuda, expected) in [(asked.path, false, true), ("/m/other.gguf", false, false), (asked.path, true, false)] {
            payload["question"] = ["model_path": file, "inkling2_cuda": cuda] as [String: Any]
            card.receive(.success(try JSONSerialization.data(withJSONObject: payload)), for: asked)
            #expect((card.answer != nil) == expected)
            #expect((card.atAuto(asked.path) != nil) == expected)
        }
    }

    @Test func aProfileWithAChangedContextCannotSupplyAnOldEstimate() throws {
        var card = try Self.listed()
        let ask = RunnerLocal.Asked(path: "/m/coder.gguf", context: .auto)
        var payload: [String: Any] = ["answer": "fits", "steps": [], "estimated_bars": [], "missing": []]
        payload["question"] = ["context_mode": "fixed", "context": 8192] as [String: Any]
        card.receive(.success(try JSONSerialization.data(withJSONObject: payload)), for: ask)
        #expect(card.answer == nil)
        #expect(card.atAuto(ask.path) == nil)
        card.context = .tokens(4096)
        card.receive(.success(try JSONSerialization.data(withJSONObject: payload)), for: .init(path: ask.path, context: .tokens(4096)))
        #expect(card.answer == nil)
    }

    @Test func aNewAnalysisInvalidatesAnOlderIndividualEstimate() throws {
        var card = RunnerLocal(unified: false)
        card.model = "/m/coder.gguf"
        let old = try Self.preview(answer: "fits", context: 16384, chosen: nil, steps: [])
        card.check = .answer(.init(path: "/m/coder.gguf", context: .auto), old)
        card.verdicts["/m/coder.gguf"] = old
        card.beginAnalysis()
        #expect(card.answer == nil)
        card.verdicts["/m/coder.gguf"] = try Self.preview(answer: "fits", context: 65536, chosen: nil, steps: [])
        #expect(card.answer?.context == 65536)
    }

    @Test func theTrainingLimitCanBeCheckedWithoutClaimingItFits() {
        #expect(RunnerLocal.sizes(trained: 1_048_576).prefix(2) == [1_048_576, 262_144])
    }

    #if os(Linux)
    @Test func cudaPreferenceFollowsFitCapabilitiesAcrossModels() throws {
        var card = RunnerLocal(unified: false)
        let path = "/m/coder.gguf"
        card.model = path
        card.choices = try Self.decode(RunnerLocal.Choices.self, Self.choicesJSON)
        card.metadata[path] = .init(architecture: "opt_in_model", sparse: true, cudaOptIn: true)
        #expect(card.view().studio.setup.cuda == false)
        #expect(card.question(path: path, context: .auto)["profile_id"] as? String == "coder")
        card.setCUDA(true)
        #expect(card.view().studio.setup.cuda == true)
        #expect(card.reusableProfile() == nil)
        #expect(card.question(path: path, context: .auto)["cuda_opt_in"] as? Bool == true)
        card.model = "/m/big.gguf"
        card.metadata["/m/big.gguf"] = .init(architecture: "automatic", sparse: false)
        #expect(card.cudaChoice == true)
        #expect(card.question(path: "/m/big.gguf", context: .auto)["cuda_opt_in"] == nil)
        let second = "/m/Inkling-2-new.gguf"
        #expect(card.question(path: second, context: .auto)["cuda_opt_in"] as? Bool == true)
        // The name is not proof of architecture, even when it resembles a known model.
        #expect(!card.usesCUDA(second))
        card.metadata[second] = .init(architecture: "inkling2_loop", sparse: true, cudaOptIn: true)
        #expect(card.usesCUDA(second))
        card.verdicts[second] = try Self.preview(answer: "fits", context: 65536, chosen: nil, steps: [])
        card.setCUDA(false)
        #expect(card.verdicts[second] == nil)
        #expect(!card.usesCUDA(second))
        card.model = path
        #expect(card.reusableProfile() == "coder")
    }
    #endif
}
