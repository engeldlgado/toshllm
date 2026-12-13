// ToshLLM - run LLMs locally on Intel Macs with AMD GPUs
// Copyright (C) 2026 Engelbert Delgado <engeldlgado@gmail.com>
// SPDX-License-Identifier: GPL-3.0-or-later

import AppKit
import CoreText
import IOKit.pwr_mgt
import PDFKit
import XCTest
@testable import ToshLLM

final class WhisperTranscriptTests: XCTestCase {
    func testWhisperRuntimeForcesAMDFlashAttentionAndSafeMetalPolicy() {
        let environment = SpeechDictationController.runtimeEnvironment(base: [:])
        XCTAssertEqual(environment["TOSH_FA_AMD"], "1")
        XCTAssertEqual(environment["GGML_METAL_CONCURRENCY_DISABLE"], "1")
        XCTAssertEqual(environment["GGML_METAL_SHARED_BUFFERS_DISABLE"], "1")
    }

    func testWhisperCatalogDefaultsToTurboAndHasUniqueFiles() {
        XCTAssertEqual(WhisperModel.model(id: WhisperModel.recommendedID).id,
                       "large-v3-turbo")
        XCTAssertEqual(Set(WhisperModel.catalog.map(\.fileName)).count,
                       WhisperModel.catalog.count)
        XCTAssertTrue(WhisperModel.catalog.allSatisfy {
            $0.downloadURL.hasSuffix("/\($0.fileName)")
        })
    }

    func testNormalizesWhisperTextOutput() {
        XCTAssertEqual(WhisperTranscript.normalized("  Hola mundo.\n"), "Hola mundo.")
    }

    func testMicrophoneTranscriptCollapsesInternalLineBreaks() {
        XCTAssertEqual(
            WhisperTranscript.normalized(" Primera línea\n segunda\t línea  "),
            "Primera línea segunda línea"
        )
    }

    func testBlankAudioMarkerProducesNoTranscript() {
        XCTAssertEqual(WhisperTranscript.normalized(" [BLANK_AUDIO]\n"), "")
    }

    func testTimestampedJSONBecomesChatReadyText() throws {
        let json = #"{"transcription":[{"timestamps":{"from":"00:01:02,500"},"text":" Hola mundo. "}]}"#
        XCTAssertEqual(WhisperTranscript.timestamped(jsonData: Data(json.utf8)),
                       "[00:01:02] Hola mundo.")
    }

    func testPersistentServerJSONBecomesChatReadyText() {
        let json = #"{"segments":[{"start":62.5,"end":65.0,"text":" Hola desde la GPU. "}]}"#
        XCTAssertEqual(WhisperTranscript.timestamped(jsonData: Data(json.utf8)),
                       "[00:01:02] Hola desde la GPU.")
    }

    func testSpeechPreferencesHaveStablePersistedValues() {
        XCTAssertEqual(SpeechInputMethod.apple.rawValue, "apple")
        XCTAssertEqual(SpeechInputMethod.whisper.rawValue, "whisper")
        XCTAssertEqual(WhisperLoadPolicy.onDemand.rawValue, "onDemand")
        XCTAssertEqual(WhisperLoadPolicy.alwaysLoaded.rawValue, "alwaysLoaded")
    }

    func testSubtitleRoundTripPreservesTimingAndSingleLineText() {
        let raw = "1\n00:00:01,250 --> 00:00:03,500\nPrimera línea\nsegunda línea\n\n"
        let cues = SubtitleCue.parseSRT(raw)
        XCTAssertEqual(cues.count, 1)
        XCTAssertEqual(cues[0].start, 1.25, accuracy: 0.001)
        XCTAssertEqual(cues[0].end, 3.5, accuracy: 0.001)
        XCTAssertEqual(cues[0].text, "Primera línea segunda línea")
        XCTAssertEqual(SubtitleCue.srt(cues),
                       "1\n00:00:01,250 --> 00:00:03,500\nPrimera línea segunda línea\n")
    }

    func testAudioStudioPreferencesHaveStableValues() {
        XCTAssertEqual(AudioStudioOperation.transcribe.rawValue, "transcribe")
        XCTAssertEqual(AudioStudioOperation.translateEnglish.rawValue, "translateEnglish")
        XCTAssertEqual(AudioStudioOperation.translateLocal.rawValue, "translateLocal")
        XCTAssertEqual(AudioExportFormat.srt.fileExtension, "srt")
        XCTAssertEqual(AudioExportFormat.text.fileExtension, "txt")
    }

    func testAudioStudioRunsWhisperThroughCalibratedSileroVAD() {
        let arguments = AudioStudioController.whisperArguments(
            audioURL: URL(fileURLWithPath: "/tmp/source.wav"),
            modelURL: URL(fileURLWithPath: "/tmp/whisper.bin"),
            vadModelURL: URL(fileURLWithPath: "/tmp/silero.bin"),
            vadConfiguration: AudioVADConfiguration(
                mode: .calibrated, calibration: AudioVADProfile.strict.calibration
            ),
            outputBase: URL(fileURLWithPath: "/tmp/result"),
            gpuIndex: 2, language: "es"
        )
        XCTAssertTrue(arguments.contains("--vad"))
        guard let vad = arguments.firstIndex(of: "--vad-model"),
              let threshold = arguments.firstIndex(of: "--vad-threshold"),
              let minSpeech = arguments.firstIndex(of: "--vad-min-speech-duration-ms"),
              let minSilence = arguments.firstIndex(of: "--vad-min-silence-duration-ms"),
              let maxSpeech = arguments.firstIndex(of: "--vad-max-speech-duration-s"),
              let speechPad = arguments.firstIndex(of: "--vad-speech-pad-ms"),
              let overlap = arguments.firstIndex(of: "--vad-samples-overlap"),
              let gpu = arguments.firstIndex(of: "-dev"),
              let language = arguments.firstIndex(of: "-l") else {
            return XCTFail("Missing Audio transcription arguments")
        }
        XCTAssertEqual(arguments[vad + 1], "/tmp/silero.bin")
        XCTAssertEqual(arguments[threshold + 1], "0.75")
        XCTAssertEqual(arguments[minSpeech + 1], "500")
        XCTAssertEqual(arguments[minSilence + 1], "250")
        XCTAssertEqual(arguments[maxSpeech + 1], "25.0")
        XCTAssertEqual(arguments[speechPad + 1], "60")
        XCTAssertEqual(arguments[overlap + 1], "0.05")
        XCTAssertEqual(arguments[gpu + 1], "2")
        XCTAssertEqual(arguments[language + 1], "es")
        XCTAssertFalse(arguments.contains("--diarize"))
        XCTAssertFalse(arguments.contains("--tinydiarize"))
    }

    func testAudioStudioCanUseNativeVADDefaultsWithoutCalibration() {
        let arguments = AudioStudioController.whisperArguments(
            audioURL: URL(fileURLWithPath: "/tmp/source.wav"),
            modelURL: URL(fileURLWithPath: "/tmp/whisper.bin"),
            vadModelURL: URL(fileURLWithPath: "/tmp/silero.bin"),
            vadConfiguration: AudioVADConfiguration(mode: .standard, calibration: nil),
            outputBase: URL(fileURLWithPath: "/tmp/result"),
            gpuIndex: 0, language: "auto"
        )
        XCTAssertTrue(arguments.contains("--vad"))
        XCTAssertTrue(arguments.contains("--vad-model"))
        XCTAssertFalse(arguments.contains("--vad-threshold"))
        XCTAssertFalse(arguments.contains("--vad-min-speech-duration-ms"))
        XCTAssertFalse(arguments.contains("--vad-samples-overlap"))
    }

    func testAudioStudioCanDisableVAD() {
        let arguments = AudioStudioController.whisperArguments(
            audioURL: URL(fileURLWithPath: "/tmp/source.wav"),
            modelURL: URL(fileURLWithPath: "/tmp/whisper.bin"),
            vadModelURL: URL(fileURLWithPath: "/tmp/silero.bin"),
            vadConfiguration: AudioVADConfiguration(mode: .disabled, calibration: nil),
            outputBase: URL(fileURLWithPath: "/tmp/result"),
            gpuIndex: 0, language: "auto"
        )
        XCTAssertFalse(arguments.contains("--vad"))
        XCTAssertFalse(arguments.contains("--vad-model"))
        XCTAssertFalse(arguments.contains("--vad-threshold"))
    }

    func testCurrentSubtitleFollowsPlaybackPositionAndRespectsGaps() {
        let cues = [
            SubtitleCue(id: 1, start: 1, end: 3, text: "Uno"),
            SubtitleCue(id: 2, start: 4, end: 6, text: "Dos"),
            SubtitleCue(id: 3, start: 6, end: 8, text: "Tres")
        ]
        XCTAssertNil(AudioStudioController.cueID(at: 0.9, in: cues))
        XCTAssertEqual(AudioStudioController.cueID(at: 1, in: cues), 1)
        XCTAssertNil(AudioStudioController.cueID(at: 3.5, in: cues))
        XCTAssertEqual(AudioStudioController.cueID(at: 4.5, in: cues), 2)
        XCTAssertEqual(AudioStudioController.cueID(at: 6, in: cues), 3)
        XCTAssertNil(AudioStudioController.cueID(at: 8, in: cues))
    }

    func testSubtitleTranslationUsesAuthenticationAndStructuredJSON() throws {
        let cues = [SubtitleCue(id: 7, start: 1, end: 2, text: "Hello")]
        let request = try AudioStudioController.translationRequest(
            cues: cues, targetLanguage: "Español", port: 9090,
            routerModel: "translator", apiKey: "secret",
            glossary: "Mac Pro = Mac Pro", context: "[6] Previous => Anterior"
        )
        XCTAssertEqual(request.url?.absoluteString, "http://127.0.0.1:9090/v1/chat/completions")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer secret")
        let body = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: XCTUnwrap(request.httpBody)) as? [String: Any]
        )
        XCTAssertEqual(body["model"] as? String, "translator")
        XCTAssertEqual((body["chat_template_kwargs"] as? [String: Any])?["enable_thinking"] as? Bool, false)
        let responseFormat = try XCTUnwrap(body["response_format"] as? [String: Any])
        XCTAssertEqual(responseFormat["type"] as? String, "json_schema")
        let wrapper = try XCTUnwrap(responseFormat["json_schema"] as? [String: Any])
        let schema = try XCTUnwrap(wrapper["schema"] as? [String: Any])
        let properties = try XCTUnwrap(schema["properties"] as? [String: Any])
        let translations = try XCTUnwrap(properties["translations"] as? [String: Any])
        XCTAssertEqual(translations["minItems"] as? Int, 1)
        XCTAssertEqual(translations["maxItems"] as? Int, 1)
        let prefixItems = try XCTUnwrap(translations["prefixItems"] as? [[String: Any]])
        let itemProperties = try XCTUnwrap(prefixItems.first?["properties"] as? [String: Any])
        XCTAssertEqual((itemProperties["id"] as? [String: Any])?["const"] as? Int, 7)
        let messages = try XCTUnwrap(body["messages"] as? [[String: String]])
        XCTAssertTrue(messages[0]["content"]?.contains("reference-only") == true)
        XCTAssertTrue(messages[1]["content"]?.contains("Mac Pro = Mac Pro") == true)
        XCTAssertTrue(messages[1]["content"]?.contains("Previous => Anterior") == true)
    }

    func testSubtitleTranslationCreatesOneRequestPerSegment() {
        let cues = (1...4).map {
            SubtitleCue(id: $0, start: Double($0), end: Double($0 + 1), text: "Cue \($0)")
        }
        let batches = AudioStudioController.translationBatches(cues)
        XCTAssertEqual(batches.count, cues.count)
        XCTAssertTrue(batches.allSatisfy { $0.count == 1 })
        XCTAssertEqual(batches.flatMap { $0 }.map(\.id), cues.map(\.id))
    }

    func testTranslationContextCarriesNeighboringSourceAndPriorTerminology() {
        let source = (1...20).map {
            SubtitleCue(id: $0, start: Double($0), end: Double($0 + 1), text: "Source \($0)")
        }
        let translated = Dictionary(uniqueKeysWithValues: (1...12).map { ($0, "Destino \($0)") })
        let context = AudioStudioController.translationContext(
            for: Array(source[12...14]), in: source, translated: translated
        )
        XCTAssertTrue(context.contains("CONSISTENCY MEMORY"))
        XCTAssertTrue(context.contains("Source 1 => Destino 1"))
        XCTAssertTrue(context.contains("NEIGHBORING CONTEXT"))
        XCTAssertTrue(context.contains("[13] Source 13"))
    }

    func testPlainTextCreatesParagraphsFromLongPauses() {
        let cues = [
            SubtitleCue(id: 1, start: 0, end: 1, text: "Hola"),
            SubtitleCue(id: 2, start: 1.2, end: 2, text: "mundo."),
            SubtitleCue(id: 3, start: 5, end: 6, text: "Nuevo párrafo.")
        ]
        XCTAssertEqual(SubtitleCue.plainText(cues), "Hola mundo.\n\nNuevo párrafo.\n")
    }

    func testAudioProjectRoundTripPreservesBothTracksAndTranslationSettings() throws {
        let document = AudioProjectDocument(
            version: 1, savedAt: .now, sourcePath: "/tmp/video.mp4",
            detectedLanguage: "en", targetLanguage: "Español",
            translationModel: "qwen", glossary: "ToshLLM = ToshLLM",
            originalCues: [SubtitleCue(id: 1, start: 0, end: 1, text: "Hello")],
            translatedCues: [SubtitleCue(id: 1, start: 0, end: 1, text: "Hola")]
        )
        let data = try JSONEncoder.audioProject.encode(document)
        let decoded = try JSONDecoder.audioProject.decode(AudioProjectDocument.self, from: data)
        XCTAssertEqual(decoded.translationModel, "qwen")
        XCTAssertEqual(decoded.glossary, "ToshLLM = ToshLLM")
        XCTAssertEqual(decoded.originalCues.first?.text, "Hello")
        XCTAssertEqual(decoded.translatedCues.first?.text, "Hola")
    }

    func testSubtitleTranslationParsesEveryExpectedSegment() throws {
        let cues = [
            SubtitleCue(id: 4, start: 0, end: 1, text: "Hello"),
            SubtitleCue(id: 9, start: 1, end: 2, text: "World")
        ]
        let content = #"{"translations":[{"id":4,"text":"Hola"},{"id":9,"text":"Mundo"}]}"#
        let response: [String: Any] = [
            "choices": [["message": ["content": content]]]
        ]
        let data = try JSONSerialization.data(withJSONObject: response)
        let result = try AudioStudioController.translations(from: data, expectedCues: cues)
        XCTAssertEqual(result, [4: "Hola", 9: "Mundo"])
    }

    func testSubtitleTranslationRejectsMissingSegmentsWithSpecificError() throws {
        let cues = [
            SubtitleCue(id: 1, start: 0, end: 1, text: "One"),
            SubtitleCue(id: 2, start: 1, end: 2, text: "Two")
        ]
        let content = #"{"translations":[{"id":1,"text":"Uno"}]}"#
        let response: [String: Any] = [
            "choices": [["message": ["content": content]]]
        ]
        let data = try JSONSerialization.data(withJSONObject: response)
        XCTAssertThrowsError(try AudioStudioController.translations(from: data, expectedCues: cues)) {
            XCTAssertTrue($0 is AudioTranslationError)
            XCTAssertTrue($0.localizedDescription.contains("subtítulos traducidos"))
        }
    }

    func testSubtitleTranslationRejectsGrosslyExpandedSegment() throws {
        let content = "{\"translations\":[{\"id\":1,\"text\":\"\(String(repeating: "invented ", count: 30))\"}]}"
        let response: [String: Any] = ["choices": [["message": ["content": content]]]]
        let data = try JSONSerialization.data(withJSONObject: response)
        let cues = [SubtitleCue(id: 1, start: 0, end: 1, text: "Hello")]
        XCTAssertThrowsError(try AudioStudioController.translations(from: data, expectedCues: cues))
    }

    func testAudioVADProfilesBecomeProgressivelyStricter() {
        let sensitive = AudioVADProfile.sensitive.calibration
        let balanced = AudioVADProfile.balanced.calibration
        let strict = AudioVADProfile.strict.calibration
        XCTAssertLessThan(sensitive.threshold, balanced.threshold)
        XCTAssertLessThan(balanced.threshold, strict.threshold)
        XCTAssertLessThan(sensitive.minSpeechDurationMS, balanced.minSpeechDurationMS)
        XCTAssertLessThan(balanced.minSpeechDurationMS, strict.minSpeechDurationMS)
        XCTAssertEqual(AudioVADProfile.defaultProfile, .balanced)
    }

    func testCustomVADCalibrationIsClampedBeforeLaunchingWhisper() {
        let calibration = AudioVADCalibration.custom(
            threshold: 2, minSpeechDurationMS: 1,
            minSilenceDurationMS: 9_000, maxSpeechDurationSeconds: 2,
            speechPadMS: 9_000
        )
        XCTAssertEqual(calibration.threshold, 0.95)
        XCTAssertEqual(calibration.minSpeechDurationMS, 100)
        XCTAssertEqual(calibration.minSilenceDurationMS, 2_000)
        XCTAssertEqual(calibration.maxSpeechDurationSeconds, 10)
        XCTAssertEqual(calibration.speechPadMS, 500)
    }

    func testCustomVADPreferencesPersistThroughSettingsKeys() {
        guard let defaults = UserDefaults(suiteName: "AudioVADPreferencesTests") else {
            return XCTFail("Unable to create isolated defaults")
        }
        defaults.removePersistentDomain(forName: "AudioVADPreferencesTests")
        defer { defaults.removePersistentDomain(forName: "AudioVADPreferencesTests") }
        defaults.set(AudioVADMode.calibrated.rawValue, forKey: SettingsKeys.audioVADMode)
        defaults.set(AudioVADProfile.custom.rawValue, forKey: SettingsKeys.audioVADProfile)
        defaults.set(0.65, forKey: SettingsKeys.audioVADThreshold)
        defaults.set(600.0, forKey: SettingsKeys.audioVADMinSpeechMS)
        defaults.set(350.0, forKey: SettingsKeys.audioVADMinSilenceMS)
        defaults.set(20.0, forKey: SettingsKeys.audioVADMaxSpeechSeconds)
        defaults.set(40.0, forKey: SettingsKeys.audioVADSpeechPadMS)

        let configuration = AudioVADPreferences.configuration(defaults: defaults)
        guard let calibration = configuration.calibration else {
            return XCTFail("Missing persisted calibration")
        }
        XCTAssertEqual(configuration.mode, .calibrated)
        XCTAssertEqual(calibration.threshold, 0.65)
        XCTAssertEqual(calibration.minSpeechDurationMS, 600)
        XCTAssertEqual(calibration.minSilenceDurationMS, 350)
        XCTAssertEqual(calibration.maxSpeechDurationSeconds, 20)
        XCTAssertEqual(calibration.speechPadMS, 40)
    }

    func testAudioVADDefaultsToNativeWhisperValues() {
        guard let defaults = UserDefaults(suiteName: "AudioVADDefaultTests") else {
            return XCTFail("Unable to create isolated defaults")
        }
        defaults.removePersistentDomain(forName: "AudioVADDefaultTests")
        defer { defaults.removePersistentDomain(forName: "AudioVADDefaultTests") }
        let configuration = AudioVADPreferences.configuration(defaults: defaults)
        XCTAssertEqual(configuration.mode, .standard)
        XCTAssertNil(configuration.calibration)
    }

    func testWhisperVADModelMatchesUpstreamArtifact() {
        XCTAssertEqual(WhisperVADModel.fileName, "ggml-silero-v6.2.0.bin")
        XCTAssertEqual(WhisperVADModel.sizeKB, 864)
        XCTAssertTrue(WhisperVADModel.downloadURL.hasSuffix("/ggml-silero-v6.2.0.bin"))
    }
}

// MARK: - Memory estimator

final class EstimatorTests: XCTestCase {
    /// Reference hardware: the development machine (RX 6700 XT 12 GB + 32 GB RAM).
    private let referenceHW = HardwareInfo(
        cpuBrand: "Test CPU", physicalCores: 6, logicalCores: 12,
        ramGB: 32, arch: "x86_64", model: "", osVersion: "",
        gpus: [GPUDevice(index: 0, name: "Test GPU", vramMB: 12868)])

    private func dflashPlan(ncmoe: Int, ctx: Int) -> DflashMemoryPlan {
        DflashMemoryPlanner.plan(
            vramGB: 12272.0 / 1024, reserveGB: 1,
            baseFileGB: 20_893_015_008.0 / 1_073_741_824,
            baseLayers: 40, ncmoe: ncmoe, ctx: ctx, mainKVScale: 1,
            draftFileGB: 421_060_800.0 / 1_073_741_824,
            draftLayers: 7,
            draftKVBytesPerToken: 13_056)
    }

    func testDflashPlannerUsesNcmoeToProtectVRAM() {
        let tight = dflashPlan(ncmoe: 26, ctx: 16_384)
        XCTAssertNil(tight.gpuLayers, "ncmoe 26 at 16K exceeds the 1 GiB reserve")

        let safe = dflashPlan(ncmoe: 28, ctx: 16_384)
        XCTAssertEqual(safe.gpuLayers, 7)
        XCTAssertLessThanOrEqual(safe.estimatedVRAMGB, safe.budgetGB)
    }

    func testDflashPlannerRejectsContextWhoseFixedBuffersDoNotFit() {
        let plan = dflashPlan(ncmoe: 28, ctx: 32_768)
        XCTAssertNil(plan.gpuLayers)
        XCTAssertGreaterThan(plan.estimatedVRAMGB, plan.budgetGB)
    }

    func testDflashPlannerAccountsForEightKContext() {
        XCTAssertNil(dflashPlan(ncmoe: 26, ctx: 8_192).gpuLayers)
        XCTAssertEqual(dflashPlan(ncmoe: 28, ctx: 8_192).gpuLayers, 7)
    }

    func testDflashPlannerAllowsThirtyTwoKWhenVRAMIsLargeEnough() {
        let plan = DflashMemoryPlanner.plan(
            vramGB: 16, reserveGB: 1,
            baseFileGB: 20_893_015_008.0 / 1_073_741_824,
            baseLayers: 40, ncmoe: 26,
            ctx: 32_768, mainKVScale: 1,
            draftFileGB: 421_060_800.0 / 1_073_741_824,
            draftLayers: 7,
            draftKVBytesPerToken: 13_056)
        XCTAssertEqual(plan.gpuLayers, 7)
        XCTAssertLessThanOrEqual(plan.estimatedVRAMGB, plan.budgetGB)
    }

    func testDflashPlannerCanSelectPartialDraftOffload() {
        let plan = DflashMemoryPlanner.plan(
            vramGB: 11.75, reserveGB: 1,
            baseFileGB: 19.45, baseLayers: 40, ncmoe: 28,
            ctx: 16_384, mainKVScale: 1,
            draftFileGB: 0.392, draftLayers: 7,
            draftKVBytesPerToken: 13_056)
        guard let layers = plan.gpuLayers else { return XCTFail("expected partial DFlash offload") }
        XCTAssertTrue((0..<7).contains(layers))
        XCTAssertLessThanOrEqual(plan.estimatedVRAMGB, plan.budgetGB)
    }

    func testDenseModelThatFitsIsIdeal() {
        // Qwen3-8B Q4: fits entirely in 12 GB
        let spec = ModelSpec(fileGB: 4.7, paramsB: 8.2, layers: 36, isMoE: false)
        let est = Estimator.estimate(spec: spec, hw: referenceHW)
        XCTAssertEqual(est.level, .ideal)
        XCTAssertEqual(est.suggestedNcmoe, 0)
        XCTAssertLessThan(est.vramGB, referenceHW.vramGB)
    }

    func testLargeDenseModelDoesNotFit() {
        // 27B dense (14.7 GB Q4) on 12 GB VRAM: never "ideal"
        let spec = ModelSpec(fileGB: 14.7, paramsB: 27, layers: 64, isMoE: false)
        let est = Estimator.estimate(spec: spec, hw: referenceHW)
        XCTAssertNotEqual(est.level, .ideal)
    }

    func testMoEModelMatchesEmpiricalNcmoe() {
        // Qwen3.6-35B-A3B: the measured stable value on this hardware is ncmoe in the low-to-mid 20s
        let spec = ModelSpec(fileGB: 19.5, paramsB: 35.4, layers: 40, isMoE: true)
        let est = Estimator.estimate(spec: spec, hw: referenceHW)
        XCTAssertEqual(est.level, .good)
        XCTAssertTrue((20...28).contains(est.suggestedNcmoe),
                      "ncmoe sugerido (\(est.suggestedNcmoe)) fuera del rango validado 20-28")
        XCTAssertLessThan(est.ramGB, referenceHW.ramGB * 0.72)
    }

    func testNcmoeOverrideDrivesEstimate() {
        // A user-set offload must be mirrored in the estimate: more layers on CPU
        // means a lower suggested ncmoe reflected back and a slower expected speed.
        let spec = ModelSpec(fileGB: 19.5, paramsB: 35.4, layers: 40, isMoE: true)
        let auto = Estimator.estimate(spec: spec, hw: referenceHW)
        let forced = Estimator.estimate(spec: spec, hw: referenceHW, ncmoeOverride: 36)
        XCTAssertEqual(forced.suggestedNcmoe, 36)
        XCTAssertGreaterThan(forced.suggestedNcmoe, auto.suggestedNcmoe)
        XCTAssertGreaterThan(forced.ramGB, auto.ramGB, "more CPU offload needs more RAM")
        XCTAssertNotEqual(forced.expectedSpeed, auto.expectedSpeed)
    }

    func testMoETooBigForRAMIsRejected() {
        let smallRAM = HardwareInfo(
            cpuBrand: "Test", physicalCores: 4, logicalCores: 8,
            ramGB: 8, arch: "x86_64", model: "", osVersion: "",
            gpus: [GPUDevice(index: 0, name: "GPU", vramMB: 8192)])
        let spec = ModelSpec(fileGB: 19.5, paramsB: 35.4, layers: 40, isMoE: true)
        XCTAssertEqual(Estimator.estimate(spec: spec, hw: smallRAM).level, .no)
    }

    func testTableReadOnDemandIsNotCountedAsRAM() {
        // Qwen3.8-Flash-Next Q2_0: 61.9 GiB on disk, 26.8 of them a table the engine reads from disk
        var spec = ModelSpec(fileGB: 61.85, paramsB: 66, layers: 48, isMoE: true, activeParamsB: 6)
        spec.lazyGB = 26.82
        spec.expertGB = 31.64
        func hw(_ ram: Double) -> HardwareInfo {
            HardwareInfo(cpuBrand: "Test", physicalCores: 6, logicalCores: 12, ramGB: ram, arch: "x86_64",
                         model: "", osVersion: "", gpus: [GPUDevice(index: 0, name: "Test GPU", vramMB: 12868)])
        }
        XCTAssertEqual(Estimator.estimate(spec: spec, hw: hw(32), ctx: 8192).level, .no)
        XCTAssertNotEqual(Estimator.estimate(spec: spec, hw: hw(48), ctx: 8192).level, .no)
        XCTAssertNotEqual(Estimator.estimate(spec: spec, hw: hw(64), ctx: 8192).level, .no)
        spec.lazyGB = 0
        spec.expertGB = 0
        XCTAssertEqual(Estimator.estimate(spec: spec, hw: hw(64), ctx: 8192).level, .no,
                       "counted as weights, the table keeps the model off a 64 GB Mac")
    }

    func testWeightSplitReadsSizesFromOffsets() {
        var d = Data("GGUF".utf8)
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        func u64(_ v: UInt64) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        func str(_ s: String) { u64(UInt64(s.utf8.count)); d.append(contentsOf: s.utf8) }
        u32(3); u64(3); u64(1)
        str("general.alignment"); u32(4); u32(64)
        let tensors: [(String, UInt64)] = [("blk.0.ffn_up_exps.weight", 0),
                                           ("per_layer_token_embd.weight", 1 << 20),
                                           ("blk.0.attn_q.weight", (1 << 20) + (5 << 30))]
        for (name, offset) in tensors { str(name); u32(2); u64(16); u64(16); u32(8); u64(offset) }
        let start = (UInt64(d.count) + 63) / 64 * 64
        let split = GGUFMetadataCache.weightSplit(from: d, fileSize: start + (1 << 20) + (5 << 30) + 4096)
        XCTAssertEqual(split?.expertBytes, 1 << 20)
        XCTAssertEqual(split?.lazyBytes, 5 << 30)
        XCTAssertNil(GGUFMetadataCache.weightSplit(from: d.prefix(40), fileSize: 1 << 40),
                     "a header cut short is no answer, not an empty model")
    }

    func testMoEFitsFullyAcrossMultiGPU() {
        // Two 16 GB cards (Lance's rig): the 35B MoE needs expert offload on one
        // card, but fits entirely in combined VRAM with the split enabled.
        let dualGPU = HardwareInfo(
            cpuBrand: "Test", physicalCores: 16, logicalCores: 32,
            ramGB: 96, arch: "x86_64", model: "", osVersion: "",
            gpus: [GPUDevice(index: 0, name: "GPU0", vramMB: 16368),
                   GPUDevice(index: 1, name: "GPU1", vramMB: 16368)])
        let spec = ModelSpec(fileGB: 19.5, paramsB: 35.4, layers: 40, isMoE: true)
        XCTAssertNotEqual(Estimator.estimate(spec: spec, hw: dualGPU).level, .ideal)
        let split = Estimator.estimate(spec: spec, hw: dualGPU, multiGPU: true)
        XCTAssertEqual(split.level, .ideal)
        XCTAssertEqual(split.suggestedNcmoe, 0)
    }

    func testIntegratedGPUExcludedFromSplitBudget() {
        // An Intel iGPU next to two discrete cards must not inflate the split
        // budget nor count as a split device (it is never auto-selected).
        let withIGPU = HardwareInfo(
            cpuBrand: "Test", physicalCores: 16, logicalCores: 32,
            ramGB: 96, arch: "x86_64", model: "", osVersion: "",
            gpus: [GPUDevice(index: 0, name: "GPU0", vramMB: 16368),
                   GPUDevice(index: 1, name: "GPU1", vramMB: 16368),
                   GPUDevice(index: 2, name: "Intel UHD 630", vramMB: 1024, isIntegrated: true)])
        XCTAssertEqual(withIGPU.combinedVramGB, 2 * 16368.0 / 1024, accuracy: 0.01)
        let spec = ModelSpec(fileGB: 19.5, paramsB: 35.4, layers: 40, isMoE: true)
        let split = Estimator.estimate(spec: spec, hw: withIGPU, multiGPU: true)
        XCTAssertEqual(split.level, .ideal)
        XCTAssertEqual(split.suggestedNcmoe, 0)
        // iGPU-only Mac: the fallback keeps the old behavior instead of a zero budget.
        let igpuOnly = HardwareInfo(
            cpuBrand: "Test", physicalCores: 4, logicalCores: 8,
            ramGB: 16, arch: "x86_64", model: "", osVersion: "",
            gpus: [GPUDevice(index: 0, name: "Intel Iris", vramMB: 1536, isIntegrated: true)])
        XCTAssertEqual(igpuOnly.combinedVramGB, 1536.0 / 1024, accuracy: 0.01)
    }

    func testEstimatedSpecFromFileSize() {
        let spec = ModelSpec.estimated(fileBytes: 5_000_000_000, isMoE: false)
        XCTAssertEqual(spec.fileGB, 4.66, accuracy: 0.05)
        XCTAssertGreaterThan(spec.paramsB, 5)
    }

    func testKVQuantizationShrinksTheEstimate() {
        let spec = ModelSpec(fileGB: 4.7, paramsB: 8.2, layers: 36, isMoE: false)
        let f16 = Estimator.estimate(spec: spec, hw: referenceHW, ctx: 32768)
        let quant = Estimator.estimate(spec: spec, hw: referenceHW, ctx: 32768,
                                       kvScale: Estimator.kvTypeScale("q8_0"))
        XCTAssertLessThan(quant.vramGB, f16.vramGB)
        XCTAssertEqual(Estimator.kvTypeScale("f16"), 1.0)
        XCTAssertEqual(Estimator.kvTypeScale("q8_0"), 0.53, accuracy: 0.01)
    }
}

final class ResumableDownloadTests: XCTestCase {
    private final class RangeProtocol: URLProtocol, @unchecked Sendable {
        static let payload = Data((0..<(256 * 1024)).map { UInt8($0 % 251) })
        static let lock = NSLock()
        nonisolated(unsafe) static var observedRanges: [String?] = []

        override class func canInit(with request: URLRequest) -> Bool {
            request.url?.host == "resume.test"
        }

        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            let range = request.value(forHTTPHeaderField: "Range")
            Self.lock.lock(); Self.observedRanges.append(range); Self.lock.unlock()
            let offset = range.flatMap { Int($0.dropFirst("bytes=".count).dropLast()) } ?? 0
            let headers: [String: String]
            let status: Int
            let body: Data
            if offset > 0 {
                status = 206
                body = Self.payload.suffix(from: offset)
                headers = [
                    "Content-Length": String(body.count),
                    "Content-Range": "bytes \(offset)-\(Self.payload.count - 1)/\(Self.payload.count)"
                ]
            } else {
                status = 200
                body = Self.payload.prefix(64 * 1024)
                headers = ["Content-Length": String(Self.payload.count)]
            }
            let response = HTTPURLResponse(url: request.url!, statusCode: status,
                                           httpVersion: "HTTP/1.1", headerFields: headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: body)
            // Stall the initial response so the test can pause it.
            if offset > 0 { client?.urlProtocolDidFinishLoading(self) }
        }

        override func stopLoading() {}

        static func reset() {
            lock.lock(); observedRanges = []; lock.unlock()
        }

        static func ranges() -> [String?] {
            lock.lock(); defer { lock.unlock() }
            return observedRanges
        }
    }

    @MainActor
    private func waitUntil(_ predicate: @escaping () -> Bool,
                           timeout: TimeInterval = 3) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if predicate() { return true }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        return predicate()
    }

    func testResumeAlwaysUsesStableURLAndByteRange() {
        let remote = URL(string: "https://huggingface.co/owner/repo/resolve/main/model.gguf")!
        let fresh = ResumableDownload.request(remote: remote, partialBytes: 0)
        XCTAssertEqual(fresh.url, remote)
        XCTAssertNil(fresh.value(forHTTPHeaderField: "Range"))

        let resumed = ResumableDownload.request(remote: remote, partialBytes: 12_345)
        XCTAssertEqual(resumed.url, remote, "a stale presigned redirect must never be persisted")
        XCTAssertEqual(resumed.value(forHTTPHeaderField: "Range"), "bytes=12345-")
        XCTAssertEqual(resumed.cachePolicy, .reloadIgnoringLocalCacheData)
    }

    func testResumeAppendsOnlyAResponseForTheRequestedOffset() {
        XCTAssertEqual(
            ResumableDownload.responsePlan(statusCode: 206,
                                            contentRange: "bytes 12345-19999/20000",
                                            contentLength: 7_655,
                                            partialBytes: 12_345,
                                            expectedBytes: 20_000),
            .append(totalBytes: 20_000))
        XCTAssertEqual(
            ResumableDownload.responsePlan(statusCode: 206,
                                            contentRange: "bytes 0-19999/20000",
                                            contentLength: 20_000,
                                            partialBytes: 12_345,
                                            expectedBytes: 20_000),
            .reject)
    }

    func testServerIgnoringRangeRestartsInsteadOfCorruptingPartialFile() {
        XCTAssertEqual(
            ResumableDownload.responsePlan(statusCode: 200, contentRange: nil,
                                            contentLength: 20_000, partialBytes: 12_345,
                                            expectedBytes: 20_000),
            .restart(totalBytes: 20_000))
        XCTAssertEqual(
            ResumableDownload.responsePlan(statusCode: 416, contentRange: "bytes */20000",
                                            contentLength: 0, partialBytes: 20_000,
                                            expectedBytes: 20_000),
            .alreadyComplete)
        XCTAssertEqual(
            ResumableDownload.responsePlan(statusCode: 403, contentRange: nil,
                                            contentLength: 0, partialBytes: 12_345,
                                            expectedBytes: 20_000),
            .reject)
    }

    @MainActor
    func testDownloadItemPausesAndResumesFromPartialFile() async throws {
        RangeProtocol.reset()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [RangeProtocol.self]
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("download-resume-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let destination = dir.appendingPathComponent("model.gguf")
        let item = DownloadItem(remote: URL(string: "https://resume.test/model.gguf")!,
                                destination: destination, sessionConfiguration: config)

        let receivedPartial = await waitUntil { item.receivedMB > 0 }
        XCTAssertTrue(receivedPartial)
        item.pause()
        XCTAssertEqual(item.phase, .paused)
        item.resume()
        let completed = await waitUntil({ item.finished }, timeout: 5)
        XCTAssertTrue(completed)
        XCTAssertEqual(try Data(contentsOf: destination), RangeProtocol.payload)

        let ranges = RangeProtocol.ranges()
        XCTAssertEqual(ranges.count, 2)
        XCTAssertNil(ranges[0])
        XCTAssertEqual(ranges[1], "bytes=65536-")
    }
}

final class DflashPolicyTests: XCTestCase {
    func testAutoAllowsDenseAndFullGPUModels() {
        XCTAssertTrue(DflashPolicy.autoEligible(isMoE: true, ncmoe: 1))
        XCTAssertTrue(DflashPolicy.autoEligible(isMoE: true, ncmoe: 0))
        XCTAssertTrue(DflashPolicy.autoEligible(isMoE: false, ncmoe: 0))
    }

    func testRuntimeWarningRequiresThreeCriticalSamples() {
        XCTAssertFalse(DflashPolicy.shouldWarn(fractions: [0.96, 0.94, 0.97]))
        XCTAssertTrue(DflashPolicy.shouldWarn(fractions: [0.96, 0.95, 0.94, 0.97]))
    }
}

// MARK: - Image generation

final class ImageGenTests: XCTestCase {
    private func hw(vramMB: Int) -> HardwareInfo {
        HardwareInfo(cpuBrand: "CPU", physicalCores: 6, logicalCores: 12,
                     ramGB: 32, arch: "x86_64", model: "", osVersion: "",
                     gpus: [GPUDevice(index: 0, name: "GPU", vramMB: vramMB)])
    }

    func testAspectDimensionsSnapToLatentGrid() {
        // Every edge is a multiple of 64 (the latent grid), and the base is the
        // long edge, so no preset exceeds base x base (keeps a step under the
        // GPU watchdog).
        for aspect in ImageAspect.allCases {
            let (w, h) = aspect.dimensions(base: 1024)
            XCTAssertEqual(w % 64, 0, "\(aspect.rawValue) width")
            XCTAssertEqual(h % 64, 0, "\(aspect.rawValue) height")
            XCTAssertLessThanOrEqual(max(w, h), 1024, "\(aspect.rawValue) exceeds base")
            XCTAssertEqual(max(w, h), 1024, "\(aspect.rawValue) long edge should equal base")
        }
        XCTAssertEqual(ImageAspect.square.dimensions(base: 1024).0, 1024)
        // Landscape is wider than tall; portrait is taller than wide.
        let land = ImageAspect.landscape.dimensions(base: 1024)
        XCTAssertGreaterThan(land.0, land.1)
        let port = ImageAspect.portrait.dimensions(base: 1024)
        XCTAssertGreaterThan(port.1, port.0)
    }

    func testFastModeOnlyReachesModelsThatTakeIt() {
        let qwen = ImageGenCatalog.qwenImage21Q4
        let sd15 = ImageGenCatalog.sd15
        XCTAssertEqual(ImageFastMode.spectrum.args(for: qwen), ["--cache-mode", "spectrum"])
        XCTAssertEqual(ImageFastMode.easycache.args(for: qwen), ["--cache-mode", "easycache"])
        XCTAssertEqual(ImageFastMode.off.args(for: qwen), [])
        XCTAssertEqual(ImageFastMode.spectrum.args(for: sd15), ["--cache-mode", "spectrum"])
        XCTAssertEqual(ImageFastMode.cacheDit.args(for: sd15), [])
        XCTAssertEqual(ImageFastMode.easycache.args(for: sd15), [])
        XCTAssertEqual(ImageInstanceConfig().fastModeValue, .off)
    }

    func testQwenImage21TurboRunsItsOwnSchedule() {
        let base = ImageGenCatalog.qwenImage21Q4
        let turbo = ImageGenCatalog.qwenImage21TurboQ4
        XCTAssertEqual(turbo.sigmas.first, 1.0)
        XCTAssertEqual(turbo.sigmas.last, 0.0)
        XCTAssertEqual(turbo.defaultSteps, 8)
        // the schedule fixes the count whatever the instance asks for
        XCTAssertEqual(turbo.steps(25), 8)
        XCTAssertEqual(turbo.steps(4), 8)
        XCTAssertEqual(base.steps(25), 25)
        XCTAssertTrue(base.sigmas.isEmpty)
        XCTAssertEqual(turbo.cfgScale, 1.0)
        XCTAssertFalse(turbo.extraArgs.contains("--scheduler"))
        XCTAssertTrue(base.extraArgs.contains("--scheduler"))
        XCTAssertEqual(ImageFastMode.easycache.args(for: turbo), [])
        XCTAssertEqual(ImageFastMode.spectrum.args(for: turbo), [])
        // the download stays on the commit that was measured, and the AtomicChat build 0.87.21 offered still counts
        XCTAssertEqual(turbo.components.first?.urlString,
                       "https://huggingface.co/unsloth/Qwen-Image-2.1-Turbo-GGUF/resolve/5d1f9f759ea877ae556cda88dbec958b62ad3809/qwen-image-2.1-turbo-Q4_K_M.gguf")
        XCTAssertEqual(turbo.components.first?.formerFileNames, ["Qwen-Image-2.1-Turbo-AD-Q4_K.gguf"])
        XCTAssertTrue(base.components.first!.urlString.contains("/resolve/main/"))
        for m in [ImageGenCatalog.qwenImage21TurboQ3, ImageGenCatalog.qwenImage21TurboQ6, ImageGenCatalog.qwenImage21TurboQ8] {
            XCTAssertEqual(m.steps(25), 8)
            XCTAssertTrue(ImageGenCatalog.models.contains { $0.id == m.id })
        }
        // same VAE and encoder files as the base, so an installed base only adds the denoiser
        XCTAssertEqual(Array(turbo.components.dropFirst().map(\.fileName)),
                       Array(base.components.dropFirst().map(\.fileName)))
    }

    func testReferenceImagesShareAPixelBudget() {
        XCTAssertNil(ImageGenLimits.referencePixels(count: 0, resolution: 1024))
        // one or two references keep full size, as the model was tuned
        XCTAssertEqual(ImageGenLimits.referencePixels(count: 1, resolution: 1024), 1024 * 1024)
        XCTAssertEqual(ImageGenLimits.referencePixels(count: 2, resolution: 1024), 1024 * 1024)
        // past two they split two full-size references, with a floor
        XCTAssertEqual(ImageGenLimits.referencePixels(count: 4, resolution: 1024), 1024 * 1024 / 2)
        XCTAssertEqual(ImageGenLimits.referencePixels(count: 16, resolution: 1024), 2 * 1024 * 1024 / 16)
        XCTAssertEqual(ImageGenLimits.referencePixels(count: 64, resolution: 1024), 256 * 256)
        // the Qwen-Image 2.1 entries take up to sixteen and run at the published recipe
        let q = ImageGenCatalog.qwenImage21Q4
        XCTAssertEqual(q.maxReferenceImages, 16)
        XCTAssertEqual(q.cfgScale, 1.0)
        XCTAssertEqual(q.defaultSteps, 25)
        XCTAssertTrue(q.components.contains { $0.kind == .llmVision && $0.flag == "--llm_vision" })
        // 2048 only where the card does not also draw the desktop
        // half partial sums only where validated: Z-Image comes out blank with them
        XCTAssertTrue(q.halfPartials)
        XCTAssertFalse(ImageGenCatalog.zImageTurbo.halfPartials)
        XCTAssertEqual(q.maxLongEdge(drivesDisplay: false), 2048)
        XCTAssertEqual(q.maxLongEdge(drivesDisplay: true), 1920)
        // the size picker offers that ceiling itself, not the step below it
        XCTAssertEqual(ImageGenLimits.baseSizes(vramGB: 12, residentGB: ImageGenCatalog.qwenImage21TurboQ4.residentGB,
                                                maxLongEdge: q.maxLongEdge(drivesDisplay: true)).max(), 1920)
        XCTAssertEqual(ImageGenCatalog.sd15.maxLongEdge(drivesDisplay: true), ImageGenCatalog.sd15.maxLongEdge)
    }

    func testVRAMClassWarnsButTheFrameEstimateDecides() {
        // Qwen-Image 2.1 Q4 is sized for 12 GB, yet a 1024x1024 frame fits an 8 GB card
        let q = ImageGenCatalog.qwenImage21Q4
        XCTAssertFalse(q.fitsVRAMClass(8))
        XCTAssertTrue(ImageGenLimits.fits(width: 1024, height: 1024, vramGB: 8, residentGB: q.residentGB))
        XCTAssertFalse(ImageGenLimits.fits(width: 1024, height: 1024, vramGB: 4, residentGB: q.residentGB))
        // an aux GPU still has to hold the encoder and VAE moved to it
        XCTAssertTrue(q.auxHolds(nil))
        XCTAssertTrue(q.auxHolds(q.totalGB - q.residentGB))
        XCTAssertFalse(q.auxHolds(2))
    }

    func testRecommendationScalesWithVRAM() {
        // A tiny 2 GB card gets nothing; bigger cards get progressively larger models.
        XCTAssertNil(ImageGenCatalog.recommended(for: hw(vramMB: 2048)))
        let rec4 = ImageGenCatalog.recommended(for: hw(vramMB: 4096))
        let rec12 = ImageGenCatalog.recommended(for: hw(vramMB: 12868))
        let rec24 = ImageGenCatalog.recommended(for: hw(vramMB: 24576))
        XCTAssertNotNil(rec4)
        XCTAssertLessThanOrEqual(rec4!.minVRAMGB, rec12!.minVRAMGB)
        XCTAssertLessThanOrEqual(rec12!.minVRAMGB, rec24!.minVRAMGB)
        // 12 GB prefers Z-Image (curated tie-break); the largest card gets the heaviest.
        XCTAssertEqual(rec12?.id, ImageGenCatalog.zImageTurbo.id)
        XCTAssertEqual(rec24?.id, ImageGenCatalog.qwenImage.id)
    }

    func testResolutionLimitsScaleWithVRAM() {
        let r = ImageGenCatalog.zImageTurbo.residentGB
        // With the attention streamed instead of built in full, 12 GB fits far more than it
        // used to: 2048x2048 measured 2757 MB of graph and 2560x1440 measured 2423 (08-19).
        XCTAssertTrue(ImageGenLimits.fits(width: 1600, height: 900, vramGB: 12, residentGB: r))
        XCTAssertTrue(ImageGenLimits.fits(width: 2048, height: 2048, vramGB: 12, residentGB: r))
        // 8 GB now reaches 1600x900 (966 MB of graph, measured), but not a 3072 square.
        XCTAssertTrue(ImageGenLimits.fits(width: 1600, height: 900, vramGB: 8, residentGB: r))
        XCTAssertFalse(ImageGenLimits.fits(width: 3072, height: 3072, vramGB: 8, residentGB: r))
        // A heavier model (larger resident) needs more VRAM for the same frame.
        XCTAssertGreaterThan(
            ImageGenLimits.estVRAMGB(px: 1600*900, residentGB: ImageGenCatalog.fluxSchnell.residentGB, attnVRAMSq: 0),
            ImageGenLimits.estVRAMGB(px: 1600*900, residentGB: r, attnVRAMSq: 0))
        // The offered base sizes still scale with the card at the low end, where the
        // resident weights, not the graph, are what a small card runs out of.
        let max6 = ImageGenLimits.baseSizes(vramGB: 6, residentGB: r).max() ?? 0
        let max12 = ImageGenLimits.baseSizes(vramGB: 12, residentGB: r).max() ?? 0
        XCTAssertLessThan(max6, max12)
        // On a card without the attention kernels (a 64-wide one in safe mode) the score
        // matrix is built whole again, so the same frame stops fitting and the estimate has
        // to say so: SD 1.5 measured 2.7 GB of scores at 768 before the kernels covered it.
        XCTAssertFalse(ImageGenLimits.fits(width: 2048, height: 2048, vramGB: 12,
                                           residentGB: ImageGenCatalog.sd15.residentGB,
                                           attnVRAMSq: ImageGenCatalog.sd15.attnVRAMSq,
                                           streamedAttention: false))
        XCTAssertTrue(ImageGenLimits.fits(width: 2048, height: 2048, vramGB: 12,
                                          residentGB: ImageGenCatalog.sd15.residentGB,
                                          attnVRAMSq: ImageGenCatalog.sd15.attnVRAMSq))
        // Safe mode only takes the kernels away from the 64-wide cards.
        XCTAssertTrue(ImageGenLimits.streamsAttention(gpuName: "AMD Radeon RX 6700 XT",
                                                     extraArgs: "GGML_METAL_WAVE64_SAFEMODE=1"))
        XCTAssertFalse(ImageGenLimits.streamsAttention(gpuName: "AMD Radeon RX Vega 64",
                                                      extraArgs: "GGML_METAL_WAVE64_SAFEMODE=1"))
        XCTAssertTrue(ImageGenLimits.streamsAttention(gpuName: "AMD Radeon RX Vega 64", extraArgs: ""))
    }

    func testVideoVRAMEstimateSeparatesSamplingAndDecode() {
        let estimated = VideoGenLimits.estVRAMGB(
            px: 1280 * 704, frames: 33,
            samplingResidentGB: VideoGenCatalog.wan22TI2V5B.diffusionResidentGB,
            decodeResidentGB: VideoGenCatalog.wan22TI2V5B.decodeResidentGB)
        XCTAssertGreaterThan(estimated, 10.5)
        XCTAssertLessThan(estimated, 12.0)
    }

    func testWan22VideoStageWeightsMatchCatalog() {
        XCTAssertEqual(VideoGenCatalog.wan22TI2V5B.diffusionResidentGB, 10.0,
                       accuracy: 0.001)
        XCTAssertEqual(VideoGenCatalog.wan22TI2V5B.decodeResidentGB, 1.41,
                       accuracy: 0.001)
        let lat = Double(VideoGenLimits.latentFrames(33))
        let decodePeak = VideoGenCatalog.wan22TI2V5B.decodeResidentGB
            + (3320 + 10 * lat) / 1024
            + VideoGenCatalog.wan22TI2V5B.decodeWorkspaceAdjustmentGB
        XCTAssertEqual(decodePeak, 5.09, accuracy: 0.03)

        func measuredEstimate(_ frames: Int) -> Double {
            VideoGenLimits.estVRAMGB(
                px: 1280 * 704, frames: frames,
                samplingResidentGB: VideoGenCatalog.wan22TI2V5B.diffusionResidentGB,
                decodeResidentGB: VideoGenCatalog.wan22TI2V5B.decodeResidentGB,
                decodeWorkspaceAdjustmentGB: VideoGenCatalog.wan22TI2V5B.decodeWorkspaceAdjustmentGB,
                samplingWorkspaceBaseMB: VideoGenCatalog.wan22TI2V5B.samplingWorkspaceBaseMB,
                samplingWorkspaceCoefficient: VideoGenCatalog.wan22TI2V5B.samplingWorkspaceCoefficient)
        }
        XCTAssertEqual(measuredEstimate(33), 10.71, accuracy: 0.04)
        XCTAssertEqual(measuredEstimate(49), 11.00, accuracy: 0.04)
    }

    func testWan22LongFrameSettingsRecommend16GB() {
        XCTAssertNil(VideoGenLimits.recommendedVRAMGB(model: VideoGenCatalog.wan22TI2V5B,
                                                      frames: 33))
        XCTAssertEqual(VideoGenLimits.recommendedVRAMGB(model: VideoGenCatalog.wan22TI2V5B,
                                                        frames: 49), 16)
        XCTAssertEqual(VideoGenLimits.recommendedVRAMGB(model: VideoGenCatalog.wan22TI2V5B,
                                                        frames: 81), 16)
    }

    func testWan22UsesOfficialInferenceValuesRepresentableByEngine() {
        XCTAssertEqual(VideoGenCatalog.wan22TI2V5B.defaultSteps, 50)
        XCTAssertEqual(VideoGenCatalog.wan22TI2V5B.cfgScale, 5.0, accuracy: 0.001)
        XCTAssertEqual(VideoGenCatalog.wan22TI2V5B.flowShift, 5.0, accuracy: 0.001)
        XCTAssertEqual(VideoGenCatalog.wan22TI2V5B.fps, 24)
        XCTAssertEqual(VideoGenCatalog.wan22TI2V5B.nativeFrames, 121)
    }

    func testWan21UsesOfficialInferenceValuesRepresentableByEngine() {
        let t2v = VideoGenCatalog.wan21T2V13B
        XCTAssertEqual(t2v.defaultSteps, 50)
        XCTAssertEqual(t2v.cfgScale, 5.0, accuracy: 0.001)
        XCTAssertEqual(t2v.flowShift, 5.0, accuracy: 0.001)
        XCTAssertEqual(t2v.fps, 16)
        XCTAssertEqual(t2v.nativeFrames, 81)
        XCTAssertEqual(t2v.sizes.map(\.label), ["832x480", "480x832"])

        let i2v = VideoGenCatalog.wan21I2V14B
        XCTAssertEqual(i2v.defaultSteps, 40)
        XCTAssertEqual(i2v.cfgScale, 5.0, accuracy: 0.001)
        XCTAssertEqual(i2v.flowShift, 3.0, accuracy: 0.001)
        XCTAssertEqual(i2v.fps, 16)
        XCTAssertEqual(i2v.nativeFrames, 81)
        XCTAssertTrue(i2v.supportsI2V)
        XCTAssertEqual(i2v.sizes.map(\.label), ["832x480", "480x832"])
        XCTAssertEqual(t2v.negativePrompt, VideoGenCatalog.defaultNegative)
        XCTAssertEqual(i2v.negativePrompt, VideoGenCatalog.defaultNegative)
    }

    func testHunyuan15UsesOfficialRecipeAndCompleteConditioning() {
        let model = VideoGenCatalog.hunyuanVideo15
        XCTAssertEqual(model.defaultSteps, 50)
        XCTAssertEqual(model.cfgScale, 6.0, accuracy: 0.001)
        XCTAssertEqual(model.flowShift, 7.0, accuracy: 0.001)
        XCTAssertEqual(model.fps, 24)
        XCTAssertEqual(model.nativeFrames, 121)
        XCTAssertFalse(model.supportsI2V)
        XCTAssertTrue(model.components.contains {
            $0.fileName == "byt5_small_glyphxl_fp16.safetensors"
        })
        XCTAssertTrue(model.negativePrompt.isEmpty)
        XCTAssertEqual(VideoGenCatalog.ltx23Distilled.negativePrompt,
                       "worst quality, low quality, blurry, distorted, artifacts")
    }

    func testCommandBufferSplitClearsWatchdog() {
        // small frames stay in one buffer
        XCTAssertEqual(ImageGenLimits.nCB(width: 512, height: 512), 1)
        // a 1024 frame already splits, and the largest use the engine's maximum
        XCTAssertGreaterThan(ImageGenLimits.nCB(width: 1024, height: 1024), 1)
        XCTAssertEqual(ImageGenLimits.nCB(width: 1920, height: 1920), 8)
        XCTAssertEqual(ImageGenLimits.nCB(width: 2048, height: 2048), 8)
    }

    func testQueueTargetingRunsOnlyOnItsOwnInstance() {
        var a = ImageInstanceConfig(); a.id = UUID()
        var b = ImageInstanceConfig(); b.id = UUID()
        let existingIDs: Set<UUID> = [a.id, b.id]

        // Untargeted: runnable anywhere.
        let anyJob = QueuedPrompt(text: "x")
        XCTAssertTrue(ImageGenPool.runnable(anyJob, on: a, existingIDs: existingIDs))
        XCTAssertTrue(ImageGenPool.runnable(anyJob, on: b, existingIDs: existingIDs))

        // Targeted at A: only runnable on A, not on B.
        let targetedJob = QueuedPrompt(text: "x", targetInstanceID: a.id)
        XCTAssertTrue(ImageGenPool.runnable(targetedJob, on: a, existingIDs: existingIDs))
        XCTAssertFalse(ImageGenPool.runnable(targetedJob, on: b, existingIDs: existingIDs))

        // Target removed from the pool: falls back to "any free instance".
        let orphanedJob = QueuedPrompt(text: "x", targetInstanceID: UUID())
        XCTAssertTrue(ImageGenPool.runnable(orphanedJob, on: a, existingIDs: existingIDs))
        XCTAssertTrue(ImageGenPool.runnable(orphanedJob, on: b, existingIDs: existingIDs))
    }

    func testSplitBackendSpec() {
        XCTAssertEqual(ImageGenerator.splitBackendSpec(overriding: nil),
                       "diffusion=mtl0,te=mtl1,vae=mtl1")
        // A model's own assignment wins per module (qwen-image forces vae=cpu).
        XCTAssertEqual(ImageGenerator.splitBackendSpec(overriding: "vae=cpu"),
                       "diffusion=mtl0,te=mtl1,vae=cpu")
        // Synonyms sd-cli accepts must override the same module, not add a duplicate.
        XCTAssertEqual(ImageGenerator.splitBackendSpec(overriding: "clip=cpu, tae=cpu"),
                       "diffusion=mtl0,te=cpu,vae=cpu")
    }

    func testAuxGPUResolution() {
        var c = ImageInstanceConfig()
        c.gpuIndex = 0
        c.auxGPUIndex = 1
        XCTAssertEqual(c.auxGPU(gpuCount: 2), 1)
        XCTAssertNil(c.auxGPU(gpuCount: 1))    // slot gone (GPU unplugged)
        c.auxGPUIndex = 0
        XCTAssertNil(c.auxGPU(gpuCount: 2))    // same as main = split off
        c.auxGPUIndex = -1
        XCTAssertNil(c.auxGPU(gpuCount: 2))
    }
}

// MARK: - Server configuration

final class ServerSettingsTests: XCTestCase {
    private func makeSettings() -> ServerSettings {
        ServerSettings(serverBinary: "/usr/bin/true", modelPath: "/tmp/m.gguf", port: 8080,
                       ngl: 99, ncmoe: 24, ctx: 16384, threads: 6, flashAttn: "auto",
                       noMmap: true, jinja: true,
                       vramReserveMB: 1024, gpuIndex: -1, extraArgs: "",
                       cacheTypeK: "f16", cacheTypeV: "f16", mlock: false)
    }

    private func writeMinimalMoEGGUF(_ url: URL, extra: [(String, UInt32)] = []) throws {
        var data = Data("GGUF".utf8)
        func u32(_ value: UInt32) {
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }
        func u64(_ value: UInt64) {
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }
        func string(_ value: String) {
            u64(UInt64(value.utf8.count)); data.append(contentsOf: value.utf8)
        }
        let values: [(String, UInt32)] = [
            ("qwen35moe.block_count", 40),
            ("qwen35moe.expert_count", 256),
            ("qwen35moe.expert_used_count", 8),
        ] + extra
        u32(3); u64(0); u64(UInt64(values.count))
        for (key, value) in values {
            string(key); u32(4); u32(value)
        }
        try data.write(to: url)
    }

    func testEstimatedSpecCountsTheFilesOwnBlocks() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // --n-cpu-moe counts the file's blocks: 40 here, not a guess of 48, and an MTP block is not one of them
        let plain = dir.appendingPathComponent("moe.gguf")
        try writeMinimalMoEGGUF(plain)
        XCTAssertEqual(ModelSpec.estimated(fileBytes: 20_000_000_000, isMoE: true, path: plain.path).layers, 40)
        let mtp = dir.appendingPathComponent("moe-mtp.gguf")
        try writeMinimalMoEGGUF(mtp, extra: [("qwen35moe.nextn_predict_layers", 1)])
        XCTAssertEqual(ModelSpec.estimated(fileBytes: 20_000_000_000, isMoE: true, path: mtp.path).layers, 39)
    }

    func testSlotsShareOneContextUnlessSeparated() {
        var s = makeSettings()
        s.parallelSlots = 4
        XCTAssertEqual(s.arguments[s.arguments.firstIndex(of: "--parallel")! + 1], "4")
        XCTAssertTrue(s.arguments.contains("--kv-unified"), "one pool keeps the chat's full window")
        s.separateKV = true
        XCTAssertFalse(s.arguments.contains("--kv-unified"))
        s.parallelSlots = 1
        s.separateKV = false
        XCTAssertFalse(s.arguments.contains("--kv-unified"), "one slot has nothing to share")
    }

    func testAutoGPULayersAreFittedByTheEngineWithTheVRAMReserve() {
        var s = makeSettings()
        s.ngl = -1
        s.ncmoe = 0
        var args = s.arguments
        XCTAssertEqual(args[args.firstIndex(of: "-ngl")! + 1], "auto")
        XCTAssertEqual(args[args.firstIndex(of: "--fit-target")! + 1], "1024")
        args = s.benchmarkArguments
        XCTAssertFalse(args.contains("-ngl"), "llama-bench fits only when it gets no layer count")
        XCTAssertEqual(args[args.firstIndex(of: "--fit-target")! + 1], "1024")
        // the server's fit leaves the layers alone once experts are on the CPU, so all of them load
        s.ncmoe = 24
        args = s.benchmarkArguments
        XCTAssertEqual(args[args.firstIndex(of: "-ngl")! + 1], "99")
        XCTAssertFalse(args.contains("--fit-target"))

        s.dynamicMoeEnabled = true
        s.executionMode = "full"
        args = s.arguments
        XCTAssertEqual(args[args.firstIndex(of: "-ngl")! + 1], "all", "Full GPU by hand keeps every layer")
        XCTAssertFalse(args.contains("--fit-target"))

        s = makeSettings()
        XCTAssertEqual(s.arguments[s.arguments.firstIndex(of: "-ngl")! + 1], "99")
        XCTAssertFalse(s.arguments.contains("--fit-target"))

        // An Automatic reserve still passes --fit-target, so llama-bench fits too.
        var autoRes = makeSettings()
        autoRes.ngl = -1
        autoRes.ncmoe = 0
        autoRes.vramReserveMB = 0
        let autoArgs = autoRes.arguments
        let autoTarget = autoArgs[autoArgs.firstIndex(of: "--fit-target")! + 1]
        XCTAssertTrue(autoTarget == "auto" || Int(autoTarget) != nil, autoTarget)
        let autoBench = autoRes.benchmarkArguments
        XCTAssertFalse(autoBench.contains("-ngl"))
        XCTAssertEqual(autoBench[autoBench.firstIndex(of: "--fit-target")! + 1], autoTarget)
    }

    func testOnlyADiscreteCardLetsTheEngineSizeTheAutomaticReserve() {
        XCTAssertEqual(ServerSettings.fitTarget(reserveMB: 0, vramMB: 12288, discrete: true), "auto")
        // unified memory keeps the app's 8%, since the engine would fall back to a fixed 1024 MiB
        XCTAssertEqual(ServerSettings.fitTarget(reserveMB: 0, vramMB: 12288, discrete: false), "983")
        XCTAssertEqual(ServerSettings.fitTarget(reserveMB: 2048, vramMB: 12288, discrete: true), "2048")
    }

    func testBaseArguments() {
        let args = makeSettings().arguments
        XCTAssertEqual(args[args.firstIndex(of: "--load-mode")! + 1], "none")
        XCTAssertTrue(args.contains("--jinja"))
        XCTAssertTrue(args.contains("--n-cpu-moe"))
        XCTAssertEqual(args[args.firstIndex(of: "--host")! + 1], "127.0.0.1")
        XCTAssertFalse(args.contains("-ctk"), "f16 no debe emitir -ctk")
        XCTAssertFalse(args.contains("--mlock"), "the deprecated pair let mlock decide mmap")
        // The engine's 8 GiB host prompt cache must always be capped.
        XCTAssertEqual(args[args.firstIndex(of: "--cache-ram")! + 1], "2048")
        XCTAssertFalse(args.contains("--reasoning-format"), "inline reasoning is opt-in")
        // One slot by default: retries resume aborted prefills (VS Code).
        XCTAssertEqual(args[args.firstIndex(of: "--parallel")! + 1], "1")
        XCTAssertEqual(args[args.firstIndex(of: "--cache-reuse")! + 1], "256")
        XCTAssertTrue(args.contains("--no-reasoning-preserve"),
                      "an empty reasoning block in every past turn makes the model stop mid-answer")
    }

    func testAutoMemoryPlanOwnsOffloadBatchAndCacheOnMoEModels() throws {
        let model = FileManager.default.temporaryDirectory
            .appendingPathComponent("tosh-auto-plan-\(UUID().uuidString).gguf")
        try writeMinimalMoEGGUF(model)
        defer { try? FileManager.default.removeItem(at: model) }
        var s = makeSettings()
        s.modelPath = model.path
        s.ubatch = 2048
        s.cacheTypeK = "q8_0"
        XCTAssertFalse(s.usesAutoPlan, "Dynamic MoE is opt-in")
        XCTAssertNil(s.environment["TOSH_AUTO"])
        XCTAssertFalse(s.arguments.contains("--dynamic-moe"))
        XCTAssertEqual(s.arguments[s.arguments.firstIndex(of: "--n-cpu-moe")! + 1], "24", "off keeps the standard offload")
        s.dynamicMoeEnabled = true

        XCTAssertTrue(s.usesAutoPlan)
        XCTAssertEqual(s.arguments[s.arguments.firstIndex(of: "--dynamic-moe")! + 1], "on")
        XCTAssertNil(s.environment["TOSH_AUTO"], "the switch is the flag; TOSH_AUTO stays a developer override")
        XCTAssertEqual(s.environment["TOSH_AUTO_KV"], "auto")
        XCTAssertNil(s.environment["TOSH_AUTO_KV_TURBO4"], "no head size to tell whether turbo4 fits")
        XCTAssertNil(s.environment["TOSH_AUTO_HOST_BANK"], "the whole bank stays in RAM unless asked")
        s.dynamicMoeLeanRAM = true
        XCTAssertEqual(s.environment["TOSH_AUTO_HOST_BANK"], "lean")
        s.dynamicMoeLeanRAM = false
        XCTAssertEqual(s.environment["TOSH_AUTO_PLAN_FILE"], AutoMemoryPlan.planURL(port: s.port).path)
        XCTAssertFalse(s.arguments.contains("--n-cpu-moe"), "the plan decides the offload")
        XCTAssertFalse(s.arguments.contains("--ubatch-size"), "the plan decides the batch")
        XCTAssertFalse(s.arguments.contains("-ctk"), "the plan decides the cache type")
        XCTAssertEqual(s.arguments[s.arguments.firstIndex(of: "-fa")! + 1], "1")

        s.executionMode = "dmoe"
        XCTAssertEqual(s.environment["TOSH_AUTO"], "dmoe")
        s.planWithoutDMoE = true
        XCTAssertEqual(s.environment["TOSH_AUTO"], "nodmoe")

        s.executionMode = "full"
        XCTAssertFalse(s.usesAutoPlan)
        XCTAssertTrue(s.manualFullGPU)
        XCTAssertNil(s.environment["TOSH_AUTO"])
        XCTAssertFalse(s.arguments.contains("--n-cpu-moe"), "manual full GPU offloads nothing")

        s.executionMode = "legacy"
        XCTAssertFalse(s.usesAutoPlan)
        XCTAssertEqual(s.arguments[s.arguments.firstIndex(of: "--n-cpu-moe")! + 1], "24")
    }

    func testAutoKVMayFallBackToTurbo4OnlyWhereTheModelSupportsIt() throws {
        let model = FileManager.default.temporaryDirectory
            .appendingPathComponent("tosh-auto-turbo-\(UUID().uuidString).gguf")
        try writeMinimalMoEGGUF(model, extra: [("qwen35moe.embedding_length", 2048),
                                               ("qwen35moe.attention.head_count", 16)])
        defer { try? FileManager.default.removeItem(at: model) }
        var s = makeSettings()
        s.modelPath = model.path
        s.dynamicMoeEnabled = true
        XCTAssertEqual(s.environment["TOSH_AUTO_KV_TURBO4"], ServerSettings.isAppleSilicon ? nil : "1")
        s.autoKVMode = "q8_0"
        XCTAssertNil(s.environment["TOSH_AUTO_KV_TURBO4"], "a cache chosen by hand is kept")
    }

    func testPlanSaysWhenAutoPickedTurbo4() throws {
        func plan(_ warnings: String) throws -> AutoMemoryPlan {
            let json = #"{"plan_schema_version": 1, "product": {"mode": "PLAN_BOUNDED_DMOE", "mode_label_key": "plan.mode.x", "reason": "CURRENT_RAM_LIMIT", "warnings": [\#(warnings)], "limits": [], "limiting_resource": "HOST_RAM", "memory": {"physical_bytes": 1, "reclaimable_bytes": 1, "projected_rss_bytes": 1, "projected_vram_bytes": 1}, "dmoe": {"expert_bank_bytes": 1, "hot_bytes": 1, "warm_bytes": 1, "coverage": 1.07, "coverage_state": "CONSTRAINED"}, "runtime": {"context": 8192, "kv_type": "turbo4", "kv_bytes": 1, "ubatch": 1024, "ncmoe_layers": 0}}, "state": "DMOE_BOUNDED_HOST", "mode": "dmoe_bounded", "reason": "r", "fallback": "", "kv": "turbo4", "n_ctx": 8192, "ubatch": 1024, "ncmoe": 0, "reserve_mib": 975, "arena_mib": 1200, "min_arena_mib": 546, "projected_private_mib": 1, "projected_free_mib": 800, "vram_total_mib": 8192, "vram_free_mib": 7000, "host_required_mib": 1, "host_ram_mib": 40960, "host_available_mib": 1, "host_reserve_mib": 1, "bank_mib": 17000, "mlock": "required", "dispersion": "normal", "candidates": []}"#
            return try XCTUnwrap(AutoMemoryPlan.decode(Data(json.utf8)))
        }
        let picked = try plan(#""KV_TURBO4_AUTO""#)
        let chosen = try plan("")
        XCTAssertTrue(picked.autoPickedTurbo4)
        XCTAssertFalse(chosen.autoPickedTurbo4, "turbo4 set by hand needs no warning")
        XCTAssertNotEqual(AutoMemoryText.summary(picked, runtime: nil), AutoMemoryText.summary(chosen, runtime: nil))
        XCTAssertTrue(AutoMemoryText.reason(picked).hasPrefix(AutoMemoryText.reason(chosen)))
        XCTAssertNotEqual(AutoMemoryText.reason(picked), AutoMemoryText.reason(chosen))
    }

    func testAutoMemoryPlanDecodesTheEnginePlan() throws {
        let json = #"{"state": "DMOE_CONTEXT_OPTIMAL", "mode": "dmoe", "reason": "r", "fallback": "", "kv": "f16", "n_ctx": 32768, "ubatch": 2048, "ncmoe": 0, "reserve_mib": 975, "arena_mib": 7867, "min_arena_mib": 1210, "projected_private_mib": 11000, "projected_free_mib": 975, "vram_total_mib": 12266, "vram_free_mib": 11960, "host_required_mib": 11200, "host_ram_mib": 32768, "host_available_mib": 26000, "host_reserve_mib": 8192, "bank_mib": 9682, "mlock": "required", "dispersion": "high", "candidates": [{"name": "full_gpu+f16", "mode": "full_gpu", "kv": "f16", "valid": false, "reason": "x", "ubatch": 512, "ncmoe": 0, "private_mib": 12000, "free_mib": 260, "arena_mib": 0, "kv_mib": 786, "compute_mib": 196}]}"#
        let plan = try XCTUnwrap(AutoMemoryPlan.decode(Data(json.utf8)))
        XCTAssertTrue(plan.usesDynamicMoE)
        XCTAssertEqual(plan.nCtx, 32768)
        XCTAssertEqual(plan.candidates.first?.freeMib, 260)
        XCTAssertTrue(AutoMemoryText.summary(plan, runtime: nil).contains("Dynamic MoE"))
        XCTAssertNil(plan.product)
    }

    func testBenchmarkOutputNamesTheExpertOverride() {
        let header = "| model | ot                    |         lm |            test |"
        let row = "| qwen35moe | " + ServerSettings.expertsOnHostOverride + " |      mlock |           pp512 |"
        let shown = BenchmarkOutputBuffer.readable(header + "\nargs: -ot " + ServerSettings.expertsOnHostOverride + "\n" + row)
        let lines = shown.components(separatedBy: "\n")
        XCTAssertEqual(lines[2], "| qwen35moe | Dynamic MoE           |      mlock |           pp512 |")
        XCTAssertEqual(lines[2].count, lines[0].count + "qwen35moe".count - "model".count)
        XCTAssertTrue(lines[1].contains(ServerSettings.expertsOnHostOverride))
    }

    func testDynamicMoeBenchmarkFollowsThePlan() throws {
        let model = FileManager.default.temporaryDirectory
            .appendingPathComponent("tosh-bench-plan-\(UUID().uuidString).gguf")
        try writeMinimalMoEGGUF(model)
        defer { try? FileManager.default.removeItem(at: model) }
        var s = makeSettings()
        s.modelPath = model.path
        s.dynamicMoeEnabled = true
        let json = #"{"plan_schema_version": 1, "product": {"mode": "PLAN_BOUNDED_DMOE", "mode_label_key": "plan.mode.bounded_dmoe", "reason": "CURRENT_RAM_LIMIT", "warnings": [], "limits": [], "limiting_resource": "HOST_RAM", "memory": {"physical_bytes": 1, "reclaimable_bytes": 1, "projected_rss_bytes": 1, "projected_vram_bytes": 1}, "dmoe": {"expert_bank_bytes": 1, "hot_bytes": 1, "warm_bytes": 15032385536, "coverage": 1.3, "coverage_state": "GOOD"}, "runtime": {"context": 8192, "kv_type": "q8_0", "kv_bytes": 1, "ubatch": 1024, "ncmoe_layers": 0}}, "state": "DMOE_BOUNDED_HOST", "mode": "dmoe_bounded", "reason": "r", "fallback": "", "kv": "q8_0", "n_ctx": 8192, "ubatch": 1024, "ncmoe": 0, "reserve_mib": 975, "arena_mib": 7000, "min_arena_mib": 546, "projected_private_mib": 1, "projected_free_mib": 975, "vram_total_mib": 12266, "vram_free_mib": 11960, "host_required_mib": 1, "host_ram_mib": 32768, "host_available_mib": 1, "host_reserve_mib": 1, "bank_mib": 17000, "mlock": "required", "dispersion": "normal", "candidates": []}"#
        s.benchmarkPlan = try XCTUnwrap(AutoMemoryPlan.decode(Data(json.utf8)))
        let args = s.benchmarkArguments
        XCTAssertEqual(args[args.firstIndex(of: "-ub")! + 1], "1024")
        XCTAssertEqual(args[args.firstIndex(of: "--load-mode")! + 1], "none")
        XCTAssertEqual(args[args.firstIndex(of: "-ctk")! + 1], "q8_0")
        XCTAssertTrue(args.contains(ServerSettings.expertsOnHostOverride))
        XCTAssertFalse(args.contains("-ncmoe"))
        let env = s.benchmarkEnvironment
        XCTAssertEqual(env["TOSH_DMOE_CACHE_MIB"], "auto")
        XCTAssertEqual(env["TOSH_DMOE_RESERVE_MIB"], "975")
        XCTAssertEqual(env["TOSH_DMOE_HOST_CACHE_MIB"], "14336")
        XCTAssertEqual(env["GGML_OP_OFFLOAD_MIN_BATCH"], "9")
    }

    func testContextChoicesFollowTheModel() {
        XCTAssertEqual(ServerSettings.contextChoices(modelPath: "/nonexistent.gguf").last, 1048576)
        XCTAssertEqual(ServerSettings.contextLabel(262144), "256k")
        XCTAssertEqual(ServerSettings.contextLabel(1048576), "1M")
    }

    func testAutoMemoryPlanDecodesTheProductSchema() throws {
        func plan(_ mode: String, _ legacy: String, _ state: String, _ coverage: String, _ extra: String = "") throws -> AutoMemoryPlan {
            let json = #"{"plan_schema_version": 1, "product": {"mode": "\#(mode)", "mode_label_key": "plan.mode.x", "reason": "CURRENT_RAM_LIMIT", "warnings": ["COVERAGE_CONSTRAINED"], "limits": [], "limiting_resource": "HOST_RAM", "fallback": {"selected": true, "type": "PLAN_BOUNDED_DMOE"}, "memory": {"physical_bytes": 34359738368, "reclaimable_bytes": 20000000000, "projected_rss_bytes": 15000000000, "projected_vram_bytes": 10000000000}, "dmoe": {"expert_bank_bytes": 18000000000, "hot_bytes": 7000000000, "warm_bytes": 14000000000, "coverage": 1.12, "coverage_state": "\#(coverage)"}, "runtime": {"context": 8192, "kv_type": "f16", "kv_bytes": 400000000, "ubatch": 1024, "ncmoe_layers": 0}\#(extra)}, "state": "\#(state)", "mode": "\#(legacy)", "reason": "r", "fallback": "", "kv": "f16", "n_ctx": 8192, "ubatch": 1024, "ncmoe": 0, "reserve_mib": 975, "arena_mib": 7000, "min_arena_mib": 546, "projected_private_mib": 10000, "projected_free_mib": 975, "vram_total_mib": 12266, "vram_free_mib": 11960, "host_required_mib": 15000, "host_ram_mib": 32768, "host_available_mib": 26000, "host_reserve_mib": 8192, "bank_mib": 17000, "mlock": "required", "dispersion": "high", "candidates": []}"#
            return try XCTUnwrap(AutoMemoryPlan.decode(Data(json.utf8)))
        }
        let bounded = try plan("PLAN_BOUNDED_DMOE", "dmoe_bounded", "DMOE_BOUNDED_HOST", "CONSTRAINED")
        XCTAssertEqual(bounded.planSchemaVersion, 1)
        XCTAssertTrue(bounded.usesDynamicMoE)
        XCTAssertEqual(bounded.productState, .memoryConstrained)
        XCTAssertEqual(bounded.product?.dmoe.warmBytes, 14000000000)
        XCTAssertEqual(try plan("PLAN_BOUNDED_DMOE", "dmoe_bounded", "DMOE_BOUNDED_HOST", "GOOD").productState, .boundedHost)
        XCTAssertEqual(try plan("PLAN_FULL_HOST_DMOE", "dmoe", "DMOE_CAPACITY_REQUIRED", "GOOD").productState, .fullHost)
        XCTAssertEqual(try plan("PLAN_CLASSIC_NCMOE", "legacy_offload", "LEGACY_OFFLOAD_BETTER", "").productState, .classicFallback)
        let refused = try plan("PLAN_UNSUPPORTED", "none", "UNSUPPORTED", "",
                               #", "unsupported": {"required_host_bytes": 11000000000, "available_host_bytes": 9000000000, "required_vram_bytes": 5000000000, "available_vram_bytes": 12000000000}"#)
        XCTAssertEqual(refused.productState, .cannotLoad)
        XCTAssertTrue(refused.isUnsupported)
        XCTAssertEqual(refused.product?.unsupported?.requiredHostBytes, 11000000000)
    }

    func testAgentToolsArgumentsAreEmittedExactlyOnce() {
        var settings = makeSettings()
        settings.jinja = false
        settings.agentToolsEnabled = true
        var args = settings.arguments
        XCTAssertEqual(args.filter { $0 == "--jinja" }.count, 1)
        XCTAssertEqual(args.filter { $0 == "--tools" }.count, 1)
        XCTAssertEqual(args[args.firstIndex(of: "--tools")! + 1], "all")

        settings.routerMode = true
        args = settings.arguments
        XCTAssertEqual(args.filter { $0 == "--jinja" }.count, 1)
        XCTAssertEqual(args.filter { $0 == "--tools" }.count, 1)
        XCTAssertEqual(args[args.firstIndex(of: "--tools")! + 1], "all")
        XCTAssertLessThanOrEqual(args.filter { $0 == "--path" }.count, 1)
    }

    func testAgentToolsArgumentsStayAbsentWhenDisabled() {
        var settings = makeSettings()
        settings.jinja = false
        settings.agentToolsEnabled = false
        XCTAssertFalse(settings.arguments.contains("--tools"))

        settings.routerMode = true
        XCTAssertFalse(settings.arguments.contains("--tools"))
    }

    func testBenchmarkWorkloadArguments() {
        var s = makeSettings()
        // Defaults reproduce the classic pp512/tg128 run.
        var args = s.benchmarkArguments
        XCTAssertEqual(args[args.firstIndex(of: "-p")! + 1], "512")
        XCTAssertEqual(args[args.firstIndex(of: "-n")! + 1], "128")
        // Custom sizes pass through; out-of-range values are clamped.
        s.benchPP = 4096
        s.benchTG = 512
        args = s.benchmarkArguments
        XCTAssertEqual(args[args.firstIndex(of: "-p")! + 1], "4096")
        XCTAssertEqual(args[args.firstIndex(of: "-n")! + 1], "512")
        s.benchPP = 0
        s.benchTG = 1_000_000
        XCTAssertEqual(s.benchPPClamped, 16)
        XCTAssertEqual(s.benchTGClamped, 8192)
    }

    func testSlotSavePathFollowsLoadedVision() {
        var s = makeSettings()
        s.persistCache = true
        s.faAmd = true
        // No projector on disk for this model path: persistence stays on
        // regardless of the vision toggle.
        s.loadVision = true
        XCTAssertTrue(s.arguments.contains("--slot-save-path"))
        s.loadVision = false
        XCTAssertTrue(s.arguments.contains("--slot-save-path"))
        s.persistCache = false
        XCTAssertFalse(s.arguments.contains("--slot-save-path"))
    }

    func testBenchmarkDepthArgument() {
        var s = makeSettings()
        // Depth 0 (default) must not emit -d.
        XCTAssertNil(s.benchmarkArguments.firstIndex(of: "-d"))
        s.benchDepth = 4096
        let args = s.benchmarkArguments
        XCTAssertEqual(args[args.firstIndex(of: "-d")! + 1], "4096")
        s.benchDepth = -5
        XCTAssertEqual(s.benchDepthClamped, 0)
    }

    func testBenchResultLabels() {
        var r = BenchResult(date: .now, model: "m.gguf", ncmoe: 0, pp: 100, tg: 30)
        XCTAssertEqual(r.configLabel, "base")
        r.depth = 4096
        r.kind = "real"
        r.accept = 0.784
        XCTAssertTrue(r.configLabel.contains("d4096"))
        XCTAssertTrue(r.configLabel.contains("gen real"))
        XCTAssertTrue(r.configLabel.contains("MTP 78%"))
    }

    func testChatMessageDecodesWithoutMtpAccept() throws {
        // Pre-MTP-badge JSON (no mtpAccept key) must keep decoding.
        let json = #"{"id":"\#(UUID().uuidString)","role":"assistant","content":"hi","date":700000000}"#
        let msg = try JSONDecoder().decode(ChatMessage.self, from: Data(json.utf8))
        XCTAssertNil(msg.mtpAccept)
        XCTAssertEqual(msg.content, "hi")
    }

    func testPromptCacheAndReasoningArguments() {
        var s = makeSettings()
        s.cacheRAM = 0
        s.reasoningInline = true
        let args = s.arguments
        XCTAssertEqual(args[args.firstIndex(of: "--cache-ram")! + 1], "0")
        XCTAssertEqual(args[args.firstIndex(of: "--reasoning-format")! + 1], "none")
    }

    func testServerDefaultsForRequestsThatBringNone() {
        func iniLines(_ ini: String) -> [String] { ini.components(separatedBy: .newlines) }

        var s = makeSettings()
        XCTAssertFalse(s.arguments.contains("--chat-template-kwargs"), "the model's own default adds nothing")
        XCTAssertFalse(s.arguments.contains("--reasoning"))
        XCTAssertFalse(s.arguments.contains("--reasoning-effort"))
        XCTAssertFalse(s.arguments.contains("-n"))
        let defaultIni = iniLines(s.routerPresetINI(modelPaths: ["/models/dense-4b.gguf"], ncmoeByPath: [:]))
        XCTAssertFalse(defaultIni.contains { $0.hasPrefix("chat-template-kwargs = ") })
        XCTAssertFalse(defaultIni.contains { $0.hasPrefix("reasoning = ") })
        XCTAssertFalse(defaultIni.contains { $0.hasPrefix("reasoning-effort = ") })

        s.defaultReasoning = "off"
        s.defaultMaxTokens = 4096
        var args = s.arguments
        XCTAssertFalse(args.contains("--chat-template-kwargs"))
        XCTAssertEqual(args[args.firstIndex(of: "--reasoning")! + 1], "off")
        XCTAssertFalse(args.contains("--reasoning-effort"))
        XCTAssertEqual(args[args.firstIndex(of: "-n")! + 1], "4096")
        let offIni = iniLines(s.routerPresetINI(modelPaths: ["/models/dense-4b.gguf"], ncmoeByPath: [:]))
        XCTAssertTrue(offIni.contains("reasoning = off"))
        XCTAssertFalse(offIni.contains { $0.hasPrefix("reasoning-effort = ") })
        XCTAssertFalse(offIni.contains { $0.hasPrefix("chat-template-kwargs = ") })

        for level in ["low", "medium", "high"] {
            s.defaultReasoning = level
            args = s.arguments
            XCTAssertFalse(args.contains("--chat-template-kwargs"))
            XCTAssertEqual(args[args.firstIndex(of: "--reasoning")! + 1], "on")
            XCTAssertEqual(args[args.firstIndex(of: "--reasoning-effort")! + 1], level)
            let ini = iniLines(s.routerPresetINI(modelPaths: ["/models/dense-4b.gguf"], ncmoeByPath: [:]))
            XCTAssertTrue(ini.contains("reasoning = on"))
            XCTAssertTrue(ini.contains("reasoning-effort = \(level)"))
            XCTAssertFalse(ini.contains { $0.hasPrefix("chat-template-kwargs = ") })
        }

        let routerOpts = ServerSettings.routerPresetOptions("--reasoning on --reasoning-effort medium")
        XCTAssertEqual(routerOpts.preset.map { "\($0.key)=\($0.value)" },
                       ["reasoning=on", "reasoning-effort=medium"])
        XCTAssertEqual(routerOpts.rest, [])
        let shortOpts = ServerSettings.routerPresetOptions("-rea off")
        XCTAssertEqual(shortOpts.preset.map { "\($0.key)=\($0.value)" }, ["reasoning=off"])
        XCTAssertEqual(shortOpts.rest, [])
        let commentGuarded = ServerSettings.routerPresetOptions("--reasoning on#comment --reasoning-effort low;x")
        XCTAssertEqual(commentGuarded.preset.count, 0)
        XCTAssertEqual(commentGuarded.rest, ["--reasoning", "on#comment", "--reasoning-effort", "low;x"])
    }

    func testReasoningOverrideDropsConflictingDefaults() {
        func iniLines(_ ini: String) -> [String] { ini.components(separatedBy: .newlines) }
        let modelPath = "/models/override-reasoning-\(UUID().uuidString).gguf"
        defer { ServerSettings.setExtraArgs("", forModel: modelPath) }

        var high = makeSettings()
        high.modelPath = modelPath
        high.defaultReasoning = "high"

        ServerSettings.setExtraArgs("--reasoning off", forModel: modelPath)
        let offIni = iniLines(high.routerPresetINI(modelPaths: [modelPath], ncmoeByPath: [:]))
        XCTAssertTrue(offIni.contains("reasoning = off"))
        XCTAssertFalse(offIni.contains("reasoning = on"))
        XCTAssertFalse(offIni.contains { $0.hasPrefix("reasoning-effort = ") }, "disabling reasoning drops global effort")
        let offArgs = high.arguments
        XCTAssertEqual(offArgs.filter { $0 == "--reasoning" }.count, 1)
        XCTAssertEqual(offArgs[offArgs.firstIndex(of: "--reasoning")! + 1], "off")
        XCTAssertFalse(offArgs.contains("--reasoning-effort"), "single-server CLI must also drop global effort")

        ServerSettings.setExtraArgs("-rea false", forModel: modelPath)
        let falseArgs = high.arguments
        XCTAssertFalse(falseArgs.contains("--reasoning"))
        XCTAssertFalse(falseArgs.contains("--reasoning-effort"))
        XCTAssertEqual(falseArgs[falseArgs.firstIndex(of: "-rea")! + 1], "false")

        ServerSettings.setExtraArgs("--reasoning=0", forModel: modelPath)
        let eqZeroIni = iniLines(high.routerPresetINI(modelPaths: [modelPath], ncmoeByPath: [:]))
        XCTAssertTrue(eqZeroIni.contains("reasoning = 0"))
        XCTAssertFalse(eqZeroIni.contains { $0.hasPrefix("reasoning-effort = ") })
        XCTAssertFalse(high.arguments.contains("--reasoning-effort"))

        ServerSettings.setExtraArgs("--reasoning off --reasoning enabled", forModel: modelPath)
        let repeatedIni = iniLines(high.routerPresetINI(modelPaths: [modelPath], ncmoeByPath: [:]))
        XCTAssertTrue(repeatedIni.contains("reasoning = enabled"))
        XCTAssertTrue(repeatedIni.contains("reasoning-effort = high"), "last repeated reasoning flag wins")
        XCTAssertTrue(high.arguments.contains("--reasoning-effort"))

        ServerSettings.setExtraArgs("--reasoning on", forModel: modelPath)
        let onIni = iniLines(high.routerPresetINI(modelPaths: [modelPath], ncmoeByPath: [:]))
        XCTAssertEqual(onIni.filter { $0 == "reasoning = on" }.count, 1)
        XCTAssertTrue(onIni.contains("reasoning-effort = high"),
                      "explicit reasoning=on keeps global reasoning-effort")
        let onArgs = high.arguments
        XCTAssertEqual(onArgs.filter { $0 == "--reasoning" }.count, 1)
        XCTAssertEqual(onArgs[onArgs.firstIndex(of: "--reasoning-effort")! + 1], "high")

        ServerSettings.setExtraArgs("--reasoning auto", forModel: modelPath)
        let autoIni = iniLines(high.routerPresetINI(modelPaths: [modelPath], ncmoeByPath: [:]))
        XCTAssertTrue(autoIni.contains("reasoning = auto"))
        XCTAssertFalse(autoIni.contains { $0.hasPrefix("reasoning-effort = ") })
        XCTAssertFalse(high.arguments.contains("--reasoning-effort"))

        ServerSettings.setExtraArgs("--reasoning -1", forModel: modelPath)
        XCTAssertFalse(iniLines(high.routerPresetINI(modelPaths: [modelPath], ncmoeByPath: [:]))
            .contains { $0.hasPrefix("reasoning-effort = ") })
        XCTAssertFalse(high.arguments.contains("--reasoning-effort"))

        ServerSettings.setExtraArgs("--reasoning-effort low", forModel: modelPath)
        let lowIni = iniLines(high.routerPresetINI(modelPaths: [modelPath], ncmoeByPath: [:]))
        XCTAssertTrue(lowIni.contains("reasoning = on"), "effort refinement keeps global reasoning=on")
        XCTAssertTrue(lowIni.contains("reasoning-effort = low"))
        XCTAssertFalse(lowIni.contains("reasoning-effort = high"))

        ServerSettings.setExtraArgs("--reasoning_effort=low", forModel: modelPath)
        let underscoreIni = iniLines(high.routerPresetINI(modelPaths: [modelPath], ncmoeByPath: [:]))
        XCTAssertTrue(underscoreIni.contains("reasoning = on"))
        XCTAssertTrue(underscoreIni.contains("reasoning-effort = low"))
        XCTAssertFalse(underscoreIni.contains("reasoning-effort = high"))
        XCTAssertFalse(high.arguments.contains("--reasoning-effort"))

        ServerSettings.setExtraArgs("--reasoning-effort default", forModel: modelPath)
        let effortDefaultIni = iniLines(high.routerPresetINI(modelPaths: [modelPath], ncmoeByPath: [:]))
        XCTAssertTrue(effortDefaultIni.contains("reasoning = on"))
        XCTAssertTrue(effortDefaultIni.contains("reasoning-effort = default"))
        XCTAssertFalse(effortDefaultIni.contains("reasoning-effort = high"))

        ServerSettings.setExtraArgs("--reasoning-effort off", forModel: modelPath)
        let effortOffIni = iniLines(high.routerPresetINI(modelPaths: [modelPath], ncmoeByPath: [:]))
        XCTAssertTrue(effortOffIni.contains("reasoning-effort = off"))
        XCTAssertTrue(effortOffIni.contains("reasoning = off"),
                      "explicit reasoning-effort=off flips global reasoning=on to off")
        XCTAssertFalse(effortOffIni.contains("reasoning = on"))
        let effortOffArgs = high.arguments
        XCTAssertEqual(effortOffArgs[effortOffArgs.firstIndex(of: "--reasoning")! + 1], "off")
        XCTAssertEqual(effortOffArgs.filter { $0 == "--reasoning-effort" }.count, 1)

        ServerSettings.setExtraArgs("--reasoning-effort none", forModel: modelPath)
        let effortNoneIni = iniLines(high.routerPresetINI(modelPaths: [modelPath], ncmoeByPath: [:]))
        XCTAssertTrue(effortNoneIni.contains("reasoning = off"))
        XCTAssertTrue(effortNoneIni.contains("reasoning-effort = none"))

        var off = makeSettings()
        off.modelPath = modelPath
        off.defaultReasoning = "off"
        ServerSettings.setExtraArgs("--reasoning_effort low", forModel: modelPath)
        let effortOnlyIni = iniLines(off.routerPresetINI(modelPaths: [modelPath], ncmoeByPath: [:]))
        XCTAssertTrue(effortOnlyIni.contains("reasoning-effort = low"))
        XCTAssertFalse(effortOnlyIni.contains("reasoning = off"), "effort override drops global reasoning=off")
        XCTAssertFalse(off.arguments.contains("--reasoning"))

        ServerSettings.setExtraArgs("--reasoning-effort off", forModel: modelPath)
        let bothOffIni = iniLines(off.routerPresetINI(modelPaths: [modelPath], ncmoeByPath: [:]))
        XCTAssertTrue(bothOffIni.contains("reasoning = off"))
        XCTAssertTrue(bothOffIni.contains("reasoning-effort = off"))

        ServerSettings.setExtraArgs(#"--chat_template_kwargs '{"enable_thinking":false}'"#, forModel: modelPath)
        let kwargsIni = iniLines(high.routerPresetINI(modelPaths: [modelPath], ncmoeByPath: [:]))
        XCTAssertFalse(kwargsIni.contains { $0.hasPrefix("reasoning = ") })
        XCTAssertFalse(kwargsIni.contains { $0.hasPrefix("reasoning-effort = ") })
        XCTAssertFalse(high.arguments.contains("--reasoning"))
        XCTAssertFalse(high.arguments.contains("--reasoning-effort"))

        ServerSettings.setExtraArgs(#"--chat-template-kwargs '{"enable_thinking":true}'"#, forModel: modelPath)
        XCTAssertFalse(iniLines(off.routerPresetINI(modelPaths: [modelPath], ncmoeByPath: [:]))
            .contains { $0.hasPrefix("reasoning = ") })
        XCTAssertFalse(off.arguments.contains("--reasoning"))
        let keepEffortIni = iniLines(high.routerPresetINI(modelPaths: [modelPath], ncmoeByPath: [:]))
        XCTAssertFalse(keepEffortIni.contains { $0.hasPrefix("reasoning = ") })
        XCTAssertTrue(keepEffortIni.contains("reasoning-effort = high"),
                      "explicit enable_thinking=true keeps default reasoning-effort")
        XCTAssertFalse(high.arguments.contains("--reasoning"))
        XCTAssertTrue(high.arguments.contains("--reasoning-effort"))

        // Non-sticky thinking: later --reasoning on restores effort after earlier enable_thinking=false in CLI.
        ServerSettings.setExtraArgs(#"--chat-template-kwargs '{"enable_thinking":false}' --reasoning on"#,
                                   forModel: modelPath)
        let nonStickyArgs = high.arguments
        XCTAssertEqual(nonStickyArgs.filter { $0 == "--reasoning" }.count, 1)
        XCTAssertTrue(nonStickyArgs.contains("--reasoning-effort"))

        // Case-sensitivity matching llama.cpp/Jinja: uppercase OFF/DEFAULT are literal active efforts.
        ServerSettings.setExtraArgs("--reasoning-effort OFF", forModel: modelPath)
        let upperOffIni = iniLines(high.routerPresetINI(modelPaths: [modelPath], ncmoeByPath: [:]))
        XCTAssertTrue(upperOffIni.contains("reasoning = on"))
        XCTAssertFalse(upperOffIni.contains("reasoning = off"))
        XCTAssertFalse(iniLines(off.routerPresetINI(modelPaths: [modelPath], ncmoeByPath: [:]))
            .contains { $0.hasPrefix("reasoning = ") })

        ServerSettings.setExtraArgs("--reasoning-effort DEFAULT", forModel: modelPath)
        XCTAssertFalse(iniLines(off.routerPresetINI(modelPaths: [modelPath], ncmoeByPath: [:]))
            .contains { $0.hasPrefix("reasoning = ") })

        // {"reasoning_effort":"default"} in chat-template-kwargs sets literal string "default", unlike CLI --reasoning-effort default.
        ServerSettings.setExtraArgs(#"--chat-template-kwargs '{"reasoning_effort":"default"}'"#, forModel: modelPath)
        XCTAssertFalse(iniLines(off.routerPresetINI(modelPaths: [modelPath], ncmoeByPath: [:]))
            .contains { $0.hasPrefix("reasoning = ") })
        XCTAssertFalse(off.arguments.contains("--reasoning"))

        // Numeric enable_thinking:1 is rejected by llama.cpp templates as non-boolean (treated invalid).
        ServerSettings.setExtraArgs(#"--chat-template-kwargs '{"enable_thinking":1}'"#, forModel: modelPath)
        XCTAssertFalse(high.arguments.contains("--reasoning"))
        XCTAssertFalse(high.arguments.contains("--reasoning-effort"))

        ServerSettings.setExtraArgs(#"--chat-template-kwargs '{"enable_thinking":null}'"#, forModel: modelPath)
        XCTAssertFalse(iniLines(off.routerPresetINI(modelPaths: [modelPath], ncmoeByPath: [:]))
            .contains { $0.hasPrefix("reasoning = ") })
        XCTAssertFalse(iniLines(high.routerPresetINI(modelPaths: [modelPath], ncmoeByPath: [:]))
            .contains { $0.hasPrefix("reasoning = ") })

        ServerSettings.setExtraArgs(#"--chat-template-kwargs '{"reasoning_effort":null}'"#, forModel: modelPath)
        let nullEffortIni = iniLines(high.routerPresetINI(modelPaths: [modelPath], ncmoeByPath: [:]))
        XCTAssertTrue(nullEffortIni.contains("reasoning = on"))
        XCTAssertFalse(nullEffortIni.contains("reasoning-effort = high"),
                       "null reasoning_effort drops global effort so router does not overwrite it")
        XCTAssertTrue(high.arguments.contains("--reasoning"))
        XCTAssertFalse(high.arguments.contains("--reasoning-effort"))

        ServerSettings.setExtraArgs(#"--chat-template-kwargs '{"enable_thinking":false}' --chat-template-kwargs '{"custom":1}'"#,
                                   forModel: modelPath)
        let mergedKwargsIni = iniLines(high.routerPresetINI(modelPaths: [modelPath], ncmoeByPath: [:]))
        XCTAssertTrue(mergedKwargsIni.contains(#"chat-template-kwargs = {"custom":1,"enable_thinking":false}"#),
                      "repeated chat-template-kwargs flags merge JSON keys in router INI")
        XCTAssertFalse(mergedKwargsIni.contains { $0.hasPrefix("reasoning = ") })
        XCTAssertFalse(mergedKwargsIni.contains { $0.hasPrefix("reasoning-effort = ") })

        ServerSettings.setExtraArgs(#"--chat-template-kwargs 'not-json'"#, forModel: modelPath)
        let badJsonIni = iniLines(high.routerPresetINI(modelPaths: [modelPath], ncmoeByPath: [:]))
        XCTAssertFalse(badJsonIni.contains { $0.hasPrefix("reasoning = ") })
        XCTAssertFalse(badJsonIni.contains { $0.hasPrefix("reasoning-effort = ") })
        XCTAssertFalse(high.arguments.contains("--reasoning"))
        XCTAssertFalse(high.arguments.contains("--reasoning-effort"))

        ServerSettings.setExtraArgs(#"--chat-template-kwargs '{"reasoning_effort":"low"}'"#, forModel: modelPath)
        let kwargsEffortIni = iniLines(high.routerPresetINI(modelPaths: [modelPath], ncmoeByPath: [:]))
        XCTAssertTrue(kwargsEffortIni.contains("reasoning = on"))
        XCTAssertFalse(kwargsEffortIni.contains("reasoning-effort = high"))
        XCTAssertFalse(iniLines(off.routerPresetINI(modelPaths: [modelPath], ncmoeByPath: [:]))
            .contains { $0.hasPrefix("reasoning = ") })
        XCTAssertTrue(high.arguments.contains("--reasoning"))
        XCTAssertFalse(high.arguments.contains("--reasoning-effort"))
        XCTAssertFalse(off.arguments.contains("--reasoning"))

        ServerSettings.setExtraArgs(#"--chat-template-kwargs '{"custom":1}'"#, forModel: modelPath)
        let customKwargsIni = iniLines(high.routerPresetINI(modelPaths: [modelPath], ncmoeByPath: [:]))
        XCTAssertTrue(customKwargsIni.contains("reasoning = on"))
        XCTAssertTrue(customKwargsIni.contains("reasoning-effort = high"))
        XCTAssertTrue(high.arguments.contains("--reasoning"))
        XCTAssertTrue(high.arguments.contains("--reasoning-effort"))

        // Shared extraArgs on the router CLI overlays [alias] presets via llama.cpp preset.merge(base_preset).
        ServerSettings.setExtraArgs("", forModel: modelPath)
        high.extraArgs = "--reasoning off"
        let sharedOffIni = iniLines(high.routerPresetINI(modelPaths: [modelPath], ncmoeByPath: [:]))
        XCTAssertFalse(sharedOffIni.contains { $0.hasPrefix("reasoning = ") })
        XCTAssertFalse(sharedOffIni.contains { $0.hasPrefix("reasoning-effort = ") })

        high.extraArgs = #"--chat-template-kwargs '{"enable_thinking":false}'"#
        let sharedKwargsIni = iniLines(high.routerPresetINI(modelPaths: [modelPath], ncmoeByPath: [:]))
        XCTAssertFalse(sharedKwargsIni.contains { $0.hasPrefix("reasoning = ") })
        XCTAssertFalse(sharedKwargsIni.contains { $0.hasPrefix("reasoning-effort = ") })

        ServerSettings.setExtraArgs("--reasoning on", forModel: modelPath)
        high.extraArgs = "--reasoning off"
        let sharedWinsIni = iniLines(high.routerPresetINI(modelPaths: [modelPath], ncmoeByPath: [:]))
        XCTAssertFalse(sharedWinsIni.contains { $0.hasPrefix("reasoning-effort = ") },
                       "shared CLI override wins over per-model section in router mode, so effort must drop")

        // Per-model kwargs containing ';' or '#' fall back to router CLI rest, so INI must still drop defaults.
        high.extraArgs = ""
        ServerSettings.setExtraArgs(##"--chat-template-kwargs '{"enable_thinking":false,"sep":"#"}'"##, forModel: modelPath)
        let hashKwargsIni = iniLines(high.routerPresetINI(modelPaths: [modelPath], ncmoeByPath: [:]))
        XCTAssertFalse(hashKwargsIni.contains { $0.hasPrefix("reasoning = ") })
        XCTAssertFalse(hashKwargsIni.contains { $0.hasPrefix("reasoning-effort = ") })

        ServerSettings.setExtraArgs(#"--chat-template-kwargs '{"enable_thinking":false,"sep":";"}'"#, forModel: modelPath)
        let semiKwargsIni = iniLines(high.routerPresetINI(modelPaths: [modelPath], ncmoeByPath: [:]))
        XCTAssertFalse(semiKwargsIni.contains { $0.hasPrefix("reasoning = ") })
        XCTAssertFalse(semiKwargsIni.contains { $0.hasPrefix("reasoning-effort = ") })

        // LLAMA_ARG_* env overrides in extraArgs must not be overwritten by default CLI/INI flags.
        ServerSettings.setExtraArgs("LLAMA_ARG_REASONING=off", forModel: modelPath)
        XCTAssertFalse(high.arguments.contains("--reasoning"))
        XCTAssertFalse(high.arguments.contains("--reasoning-effort"))
        let envOffIni = iniLines(high.routerPresetINI(modelPaths: [modelPath], ncmoeByPath: [:]))
        XCTAssertFalse(envOffIni.contains { $0.hasPrefix("reasoning = ") })
        XCTAssertFalse(envOffIni.contains { $0.hasPrefix("reasoning-effort = ") })

        ServerSettings.setExtraArgs("LLAMA_ARG_REASONING_EFFORT=low", forModel: modelPath)
        XCTAssertTrue(high.arguments.contains("--reasoning"))
        XCTAssertFalse(high.arguments.contains("--reasoning-effort"))
        XCTAssertFalse(off.arguments.contains("--reasoning"))

        ServerSettings.setExtraArgs("LLAMA_ARG_CHAT_TEMPLATE_KWARGS='{\"enable_thinking\":false}'", forModel: modelPath)
        XCTAssertFalse(high.arguments.contains("--reasoning"))
        XCTAssertFalse(high.arguments.contains("--reasoning-effort"))

        // Inherited process env LLAMA_ARG_* is respected without overwriting it with app defaults.
        ServerSettings.setExtraArgs("", forModel: modelPath)
        high.extraArgs = ""
        let inheritedOffArgs = high.arguments(baseEnvironment: ["LLAMA_ARG_REASONING": "off"])
        XCTAssertFalse(inheritedOffArgs.contains("--reasoning"))
        XCTAssertFalse(inheritedOffArgs.contains("--reasoning-effort"))
        let inheritedOffIni = iniLines(high.routerPresetINI(modelPaths: [modelPath], ncmoeByPath: [:],
                                                            baseEnvironment: ["LLAMA_ARG_REASONING": "off"]))
        XCTAssertFalse(inheritedOffIni.contains { $0.hasPrefix("reasoning = ") })
        XCTAssertFalse(inheritedOffIni.contains { $0.hasPrefix("reasoning-effort = ") })

        // Router to_args() ordering: chat-template-kwargs -> reasoning-effort -> reasoning.
        // Case A: modelINI reasoning-effort=high runs AFTER shared chat-template-kwargs={"reasoning_effort":"off"}.
        ServerSettings.setExtraArgs("--reasoning-effort high", forModel: modelPath)
        high.extraArgs = #"--chat-template-kwargs '{"reasoning_effort":"off"}'"#
        let routerOrderA = iniLines(high.routerPresetINI(modelPaths: [modelPath], ncmoeByPath: [:]))
        XCTAssertTrue(routerOrderA.contains("reasoning = on"),
                      "reasoning-effort=high in to_args() overrides kwargs reasoning_effort=off, so reasoning must stay on")

        // Case B: modelINI reasoning-effort=off runs AFTER shared chat-template-kwargs={"reasoning_effort":"high"}.
        ServerSettings.setExtraArgs("--reasoning-effort off", forModel: modelPath)
        off.extraArgs = #"--chat-template-kwargs '{"reasoning_effort":"high"}'"#
        let routerOrderB = iniLines(off.routerPresetINI(modelPaths: [modelPath], ncmoeByPath: [:]))
        XCTAssertTrue(routerOrderB.contains("reasoning = off"),
                      "reasoning-effort=off in to_args() overrides kwargs reasoning_effort=high, so reasoning=off is kept")

        // Router base_preset replaces INI chat-template-kwargs wholesale (not merged).
        ServerSettings.setExtraArgs(#"--chat-template-kwargs '{"enable_thinking":false}'"#, forModel: modelPath)
        high.extraArgs = #"--chat-template-kwargs '{"custom_flag":true}'"#
        let replacedKwargsIni = iniLines(high.routerPresetINI(modelPaths: [modelPath], ncmoeByPath: [:]))
        XCTAssertTrue(replacedKwargsIni.contains("reasoning = on"))
        XCTAssertTrue(replacedKwargsIni.contains("reasoning-effort = high"))

        // Non-selected model's LLAMA_ARG_* env and ';'/ '#' rest tokens are not delivered by router, so its defaults stay intact.
        let otherModel = "/models/other-model-\(UUID().uuidString).gguf"
        defer { ServerSettings.setExtraArgs("", forModel: otherModel) }
        high.extraArgs = ""
        ServerSettings.setExtraArgs("", forModel: modelPath)
        ServerSettings.setExtraArgs(##"LLAMA_ARG_REASONING=off --chat-template-kwargs '{"enable_thinking":false,"sep":"#"}'"##,
                                   forModel: otherModel)
        let multiIni = high.routerPresetINI(modelPaths: [modelPath, otherModel], ncmoeByPath: [:])
        let otherSection = iniLines(multiIni.components(separatedBy: "\n\n").first { $0.contains(otherModel) } ?? "")
        XCTAssertTrue(otherSection.contains("reasoning = on"))
        XCTAssertTrue(otherSection.contains("reasoning-effort = high"))
    }

    func testVisionModelDisablesCacheReuseAndDetectsMultimodal() throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("toshllm-vision-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = dir.appendingPathComponent("gemma-3-4b-it-Q4_K_M.gguf")
        let mmproj = dir.appendingPathComponent("mmproj-gemma-3-4b-it-Q4_K_M.gguf")
        FileManager.default.createFile(atPath: model.path, contents: Data())
        FileManager.default.createFile(atPath: mmproj.path, contents: Data())

        var s = makeSettings()
        s.modelPath = model.path
        s.cacheReuse = true

        XCTAssertTrue(s.isMultimodal)
        XCTAssertTrue(s.arguments.contains("--mmproj"))
        XCTAssertFalse(s.arguments.contains("--cache-reuse"),
                       "llama.cpp does not support cache-reuse with multimodal prompts")
    }

    func testProjectorNotMispairedAcrossModels() throws {
        // A text model must not borrow another model's projector sitting in the same
        // folder, even when names share a family prefix (and would share a KV dim).
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("toshllm-vision-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = dir.appendingPathComponent("Qwen3-8B-Q4_K_M.gguf")
        let mmproj = dir.appendingPathComponent("Qwen3.5-9B-Q4_K_M.mmproj.gguf")
        FileManager.default.createFile(atPath: model.path, contents: Data())
        FileManager.default.createFile(atPath: mmproj.path, contents: Data())

        var s = makeSettings()
        s.modelPath = model.path
        XCTAssertFalse(s.isMultimodal, "Qwen3-8B must not pair with Qwen3.5-9B's projector")
        XCTAssertNil(ServerSettings.mmprojPath(forModel: model.path))
    }

    func testAProjectorOfAnotherFamilyIsOfferedWhenItMatchesTheDimension() throws {
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("toshllm-share-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        func gguf(_ name: String, _ key: String, _ value: UInt32) -> String {
            var data = Data("GGUF".utf8)
            func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
            func u64(_ v: UInt64) { withUnsafeBytes(of: v.littleEndian) { data.append(contentsOf: $0) } }
            u32(3); u64(0); u64(1)
            u64(UInt64(key.utf8.count)); data.append(contentsOf: key.utf8); u32(4); u32(value)
            let url = dir.appendingPathComponent(name)
            FileManager.default.createFile(atPath: url.path, contents: data)
            return url.path
        }
        let model = gguf("Qwen3.8-9B-Q4_K_M.gguf", "qwen35.embedding_length", 4096)
        let shared = gguf("Qwen3.5-9B-Q4_K_M.mmproj.gguf", "clip.vision.projection_dim", 4096)
        _ = gguf("gemma-4-12b-it-Q4_K_M.mmproj.gguf", "clip.vision.projection_dim", 3840)

        func resolved(_ p: [String]) -> [String] { p.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path } }
        XCTAssertNil(ServerSettings.mmprojPath(forModel: model), "another family is never paired on its own")
        XCTAssertEqual(resolved(ServerSettings.compatibleProjectors(forModel: model)), resolved([shared]))
        XCTAssertTrue(ServerSettings.mightSupportVision(modelPath: model), "the control shows so the user can pick it")
        XCTAssertFalse(ServerSettings.hasOwnProjector(forModel: model), "a shared projector is not the model's own")
        _ = gguf("Qwen3.8-9B-Q4_K_M.mmproj.gguf", "clip.vision.projection_dim", 4096)
        XCTAssertTrue(ServerSettings.hasOwnProjector(forModel: model))
    }

    func testRenamedProjectorsPairUnambiguouslyInSharedFolder() throws {
        // Repos ship projectors under generic, identical names (mmproj-F16.gguf),
        // so the downloader saves them as <model>.mmproj.gguf. Two vision models
        // plus their two model-named projectors must each pair to the right one,
        // with no cross-pairing — the bug we're fixing.
        let dir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("toshllm-pair-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        func touch(_ name: String) -> String {
            let u = dir.appendingPathComponent(name)
            FileManager.default.createFile(atPath: u.path, contents: Data())
            return u.path
        }
        let m12 = touch("gemma-4-12b-it-Q4_K_M.gguf")
        let m26 = touch("gemma-4-26B-A4B-it-UD-Q4_K_M.gguf")
        let p12 = touch("gemma-4-12b-it-Q4_K_M.mmproj.gguf")
        let p26 = touch("gemma-4-26B-A4B-it-UD-Q4_K_M.mmproj.gguf")

        func resolved(_ p: String?) -> String? {
            p.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path }
        }
        XCTAssertEqual(resolved(ServerSettings.mmprojPath(forModel: m12)), resolved(p12))
        XCTAssertEqual(resolved(ServerSettings.mmprojPath(forModel: m26)), resolved(p26))
        // The projector files themselves are never treated as models.
        XCTAssertNil(ServerSettings.mmprojPath(forModel: p12))
    }

    func testExtraArgsSplitEnvFromCliTokens() {
        var s = makeSettings()
        s.extraArgs = "GGML_METAL_WAVE64_SAFEMODE=1 --foo=bar --verbose -x"
        let t = s.extraArgTokens
        // KEY=VALUE (valid env name) becomes an env var, applied to the process.
        XCTAssertEqual(t.env["GGML_METAL_WAVE64_SAFEMODE"], "1")
        XCTAssertEqual(s.environment["GGML_METAL_WAVE64_SAFEMODE"], "1")
        // --foo=bar keeps the leading dash → stays a CLI flag, never an env var.
        XCTAssertEqual(t.cli, ["--foo=bar", "--verbose", "-x"])
        XCTAssertNil(t.env["--foo"])
        // The env assignment is not leaked into llama-server's argument list.
        XCTAssertFalse(s.arguments.contains("GGML_METAL_WAVE64_SAFEMODE=1"))
        XCTAssertTrue(s.arguments.contains("--verbose"))
    }

    func testBenchmarkUsesTheServerLoadMode() {
        var s = makeSettings()
        s.mlock = true
        let args = s.benchmarkArguments
        XCTAssertEqual(args[args.firstIndex(of: "--load-mode")! + 1], "mlock",
                       "medir sin bloquear el modelo no da los números que entrega la app")
        XCTAssertFalse(args.contains("--mmap"), "flag obsoleto en el motor nuevo")
        s.mlock = false
        XCTAssertEqual(s.benchmarkArguments[s.benchmarkArguments.firstIndex(of: "--load-mode")! + 1], "none")
    }

    func testChatFontScaleStaysInRange() {
        XCTAssertEqual(ChatFont.clamp(1), 1)
        XCTAssertEqual(ChatFont.clamp(5), ChatFont.range.upperBound)
        XCTAssertEqual(ChatFont.clamp(0), ChatFont.range.lowerBound)
        // one step from either end must not escape it
        XCTAssertEqual(ChatFont.clamp(ChatFont.range.upperBound + ChatFont.step), ChatFont.range.upperBound)
        XCTAssertEqual(ChatFont.clamp(ChatFont.range.lowerBound - ChatFont.step), ChatFont.range.lowerBound)
        XCTAssertEqual(ChatFont.Base.body.points, 13, "el 100% debe seguir siendo el tamaño del sistema")
    }

    func testMlockKeepsMmapWhenAsked() {
        var s = makeSettings()
        s.noMmap = false
        s.mlock = true
        let args = s.arguments
        XCTAssertEqual(args[args.firstIndex(of: "--load-mode")! + 1], "mmap+mlock")
        s.mlock = false
        XCTAssertFalse(s.arguments.contains("--load-mode"), "sin ninguna opción, el motor decide")
    }

    func testKVQuantAndMlockArguments() {
        var s = makeSettings()
        s.cacheTypeK = "q8_0"
        s.cacheTypeV = "turbo3"
        s.mlock = true
        let args = s.arguments
        XCTAssertEqual(args[args.firstIndex(of: "-ctk")! + 1], "q8_0")
        XCTAssertEqual(args[args.firstIndex(of: "-ctv")! + 1], "turbo3")
        XCTAssertEqual(args[args.firstIndex(of: "--load-mode")! + 1], "mlock")
        XCTAssertTrue(args.contains("--cache-reuse"),
                      "TurboQuant has a dequantize/shift/requantize path")
        XCTAssertFalse(s.usesUnsupportedTurboQ4Mix)

        s.cacheTypeK = "q4_0"
        XCTAssertTrue(s.usesUnsupportedTurboQ4Mix)

        s.cacheTypeK = "turbo4"
        s.cacheTypeV = "q4_0"
        XCTAssertTrue(s.usesUnsupportedTurboQ4Mix)
    }

    func testExtraArgsAreAppended() {
        var s = makeSettings()
        s.extraArgs = #"--override-kv key=str:"two words""#
        let args = s.arguments
        XCTAssertTrue(args.contains("key=str:two words"))
    }

    func testMTPIsSkippedForModelsWithoutTheHead() {
        var s = makeSettings()
        s.ncmoe = 12
        s.modelPath = "/tmp/definitely-not-a-model.gguf"
        XCTAssertFalse(s.arguments.contains("--spec-type"),
                       "MTP must be silently skipped when the GGUF lacks the head")
    }

    func testMTPStaysOnUnderDynamicMoe() {
        var s = makeSettings()
        s.dynamicMoeEnabled = true
        s.executionMode = "auto"
        s.modelPath = makeGGUF(nextnLayers: 1, tensorName: "blk.0.nextn.eh_proj.weight").path
        s.plannedMode = "dmoe_bounded"
        XCTAssertTrue(s.arguments.contains("draft-mtp"))
    }

    func testMTPAppliesAutomaticallyWithExpertOffload() {
        var s = makeSettings()
        s.ncmoe = 12
        s.modelPath = makeGGUF(nextnLayers: 1, tensorName: "blk.0.nextn.eh_proj.weight").path
        XCTAssertTrue(s.arguments.contains("--spec-type"),
                      "MTP must apply automatically when the model has a head and experts are offloaded")
    }

    func testMTPAppliesAutomaticallyWithoutExpertOffload() {
        var s = makeSettings()
        s.ncmoe = 0
        s.specMTP = true
        s.modelPath = makeGGUF(nextnLayers: 1, tensorName: "blk.0.nextn.eh_proj.weight").path
        XCTAssertTrue(s.arguments.contains("--spec-type"),
                      "MTP must apply to dense and full-GPU models when the head is present")
    }

    func testStabilityEnvironment() {
        let env = makeSettings().environment
        XCTAssertNil(env["GGML_METAL_CONCURRENCY_DISABLE"],
                     "la concurrencia la decide el engine según el tipo de GPU, la app no la fija")
        XCTAssertEqual(env["GGML_METAL_VRAM_RESERVE_MB"], "1024")
        XCTAssertNil(env["GGML_METAL_DEVICE_INDEX"], "gpuIndex -1 no debe fijar índice")
        XCTAssertTrue(env["PATH"]?.contains("/usr/local/bin") == true)
        XCTAssertTrue(env["PATH"]?.contains("/opt/homebrew/bin") == true)
    }

    func testAutomaticVRAMReserveLeavesTheEngineItsOwnShare() {
        var s = makeSettings()
        s.vramReserveMB = 0
        XCTAssertNil(s.environment["GGML_METAL_VRAM_RESERVE_MB"])
        XCTAssertEqual(ServerSettings.effectiveVramReserveMB(0, vramMB: 12_288), 983)
        XCTAssertEqual(ServerSettings.effectiveVramReserveMB(0, vramMB: 8_192), 768)
        XCTAssertEqual(ServerSettings.effectiveVramReserveMB(0, vramMB: 32_768), 1_536)
        XCTAssertEqual(ServerSettings.effectiveVramReserveMB(2_048, vramMB: 12_288), 2_048)
    }

    func testSingleGPUSelectionPinsDeviceUnlessMultiGPUIsEnabled() {
        var s = makeSettings()
        s.gpuIndex = 1
        XCTAssertEqual(s.environment["GGML_METAL_DEVICE_INDEX"], "1")

        s.multiGPU = true
        XCTAssertNil(s.environment["GGML_METAL_DEVICE_INDEX"],
                     "multi-GPU necesita que todos los dispositivos Metal sigan visibles")
    }

    func testServerAndBenchmarkEnableMultiGPUSplitMode() {
        var s = makeSettings()
        s.multiGPU = true

        XCTAssertEqual(s.arguments[s.arguments.firstIndex(of: "--split-mode")! + 1], "layer")
        XCTAssertEqual(s.benchmarkArguments[s.benchmarkArguments.firstIndex(of: "--split-mode")! + 1], "layer")
    }

    func testQueueDepthOnlyForSeveralTensorGroups() {
        func depth(gpus: [Int], mode: String, group: Int) -> String? {
            var s = makeSettings()
            s.gpuList = gpus
            s.splitMode = mode
            s.splitGroupSize = group
            return s.environment["TOSH_MTL_QUEUE_DEPTH"]
        }
        XCTAssertEqual(depth(gpus: [0, 1, 2, 3], mode: "tensor", group: 2), "256", "dos grupos TP2")
        XCTAssertNil(depth(gpus: [0, 1], mode: "tensor", group: 2), "un solo grupo TP2")
        XCTAssertNil(depth(gpus: [0, 1, 2, 3], mode: "tensor", group: 4), "TP4 plano")
        XCTAssertNil(depth(gpus: [0, 1, 2, 3], mode: "tensor", group: 0), "TP4 plano sin grupo")
        XCTAssertNil(depth(gpus: [0, 1, 2, 3], mode: "layer", group: 2), "reparto por capas")
        XCTAssertNil(depth(gpus: [], mode: "tensor", group: 2), "una sola GPU")

        var s = makeSettings()
        s.gpuList = [0, 1, 2, 3]
        s.splitMode = "tensor"
        s.splitGroupSize = 2
        XCTAssertEqual(s.environment["TOSH_MTL_QUEUE_DEPTH"], "256")
        s.gpuList = []
        s.gpuIndex = 0
        XCTAssertNil(s.environment["TOSH_MTL_QUEUE_DEPTH"], "volver a una GPU no hereda la cola")
    }

    func testTensorSplitModeReachesServerAndBenchmark() {
        var s = makeSettings()
        s.multiGPU = true
        s.splitMode = "tensor"

        XCTAssertEqual(s.arguments[s.arguments.firstIndex(of: "--split-mode")! + 1], "tensor")
        XCTAssertEqual(s.benchmarkArguments[s.benchmarkArguments.firstIndex(of: "--split-mode")! + 1], "tensor")

        s.splitMode = "capas"
        XCTAssertEqual(s.arguments[s.arguments.firstIndex(of: "--split-mode")! + 1], "layer",
                       "un valor guardado que el motor no acepta debe caer en layer")
    }

    func testFastHandOffOnlyTravelsWithASplit() {
        var s = makeSettings()
        XCTAssertNil(s.environment["TOSH_MGPU_EVENTS"], "sin reparto no hay traspaso entre GPUs")

        s.multiGPU = true
        XCTAssertEqual(s.environment["TOSH_MGPU_EVENTS"], "1")

        s.mgpuEvents = false
        XCTAssertNil(s.environment["TOSH_MGPU_EVENTS"])
    }

    func testMultiGPUDefaultsReachTheEngine() {
        // The picker shows both on; the server has to hand the engine the same thing.
        let defaults = ServerSettings.fromDefaults()
        XCTAssertTrue(defaults.mgpuEvents, "el traspaso rápido es la mayor parte del tg por tensores")
        XCTAssertTrue(defaults.mgpuPeer, "la casilla del puente aparece marcada, así que debe aplicarse")

        var s = makeSettings()
        s.multiGPU = true
        s.mgpuEvents = true
        s.mgpuPeer = true
        s.splitMode = "tensor"
        XCTAssertEqual(s.environment["TOSH_MGPU_EVENTS"], "1")
        XCTAssertEqual(s.environment["TOSH_MGPU_PEER"], "1")

        // A layer split never reduces across cards, so the bridge must stay out of the way.
        s.splitMode = "layer"
        XCTAssertEqual(s.environment["TOSH_MGPU_EVENTS"], "1")
        XCTAssertNil(s.environment["TOSH_MGPU_PEER"],
                     "el puente no aporta nada por capas y ahí solo añade presión de memoria")
    }

    func testLocalNetworkDiscoveryBindsServerToAllInterfaces() {
        var s = makeSettings()
        s.localNetworkDiscovery = true

        XCTAssertEqual(s.arguments[s.arguments.firstIndex(of: "--host")! + 1], "0.0.0.0")
    }

    /// Minimal GGUF: magic + v3 header, one uint32 KV (optional), one tensor info.
    private func makeGGUF(nextnLayers: UInt32?, tensorName: String) -> URL {
        var d = Data("GGUF".utf8)
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        func u64(_ v: UInt64) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        func str(_ s: String) { u64(UInt64(s.utf8.count)); d.append(contentsOf: Array(s.utf8)) }
        u32(3)                          // version
        u64(1)                          // tensor count
        u64(nextnLayers != nil ? 1 : 0) // kv count
        if let layers = nextnLayers {
            str("qwen35moe.nextn_predict_layers")
            u32(4)                      // GGUF_TYPE_UINT32
            u32(layers)
        }
        str(tensorName)                 // tensor info: name, n_dims, dims, type, offset
        u32(1); u64(8); u32(0); u64(0)
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("mtp-\(UUID().uuidString).gguf")
        try? d.write(to: url)
        return url
    }

    func testMTPDetectionReadsKeyValueAndTensors() {
        XCTAssertTrue(ServerSettings.modelHasMTP(at: makeGGUF(nextnLayers: 1, tensorName: "blk.32.nextn.eh_proj.weight").path))
        XCTAssertFalse(ServerSettings.modelHasMTP(at: makeGGUF(nextnLayers: 0, tensorName: "blk.0.attn_q.weight").path))
        // a quantizer dropped the head's tensors and kept the key
        XCTAssertFalse(ServerSettings.modelHasMTP(at: makeGGUF(nextnLayers: 1, tensorName: "blk.0.attn_q.weight").path))
        XCTAssertTrue(ServerSettings.modelHasMTP(at: makeGGUF(nextnLayers: nil, tensorName: "blk.0.nextn.eh_proj.weight").path))
        XCTAssertFalse(ServerSettings.modelHasMTP(at: makeGGUF(nextnLayers: nil, tensorName: "blk.0.attn_q.weight").path))
    }

    func testMTPHeadInALaterPartOfASplitModelIsFound() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mtp-split-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let first = dir.appendingPathComponent("Qwen3.6-27B-Q8_0-00001-of-00002.gguf")
        let second = dir.appendingPathComponent("Qwen3.6-27B-Q8_0-00002-of-00002.gguf")
        try FileManager.default.moveItem(at: makeGGUF(nextnLayers: 1, tensorName: "blk.0.attn_q.weight"), to: first)
        try FileManager.default.moveItem(at: makeGGUF(nextnLayers: nil, tensorName: "blk.64.nextn.eh_proj.weight"), to: second)

        XCTAssertTrue(ServerSettings.modelHasMTP(at: first.path))
    }

    func testSeparateMTPAssistantIsHiddenPairedAndPassedAsDraft() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mtp-pair-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let base = dir.appendingPathComponent("gemma-4-E2B-it-UD-Q4_K_XL.gguf")
        let draft = dir.appendingPathComponent("mtp-gemma-4-E2B-it.gguf")
        try Data("base".utf8).write(to: base)
        try Data("draft".utf8).write(to: draft)

        let models = LocalModel.scan(in: dir)
        let canonicalBase = base.resolvingSymlinksInPath().path
        let canonicalDraft = draft.resolvingSymlinksInPath().path
        XCTAssertEqual(models.map { $0.url.resolvingSymlinksInPath().path }, [canonicalBase],
                       "the assistant must not appear as a standalone model")
        XCTAssertEqual(ServerSettings.mtpDraftPath(forModel: base.path).map {
            URL(fileURLWithPath: $0).resolvingSymlinksInPath().path
        }, canonicalDraft)
        XCTAssertTrue(ServerSettings.modelUsesMTP(at: base.path))

        var settings = makeSettings()
        settings.modelPath = base.path
        let args = settings.arguments
        XCTAssertEqual(URL(fileURLWithPath: args[args.firstIndex(of: "-md")! + 1])
            .resolvingSymlinksInPath().path, canonicalDraft)
        XCTAssertEqual(args[args.firstIndex(of: "--spec-type")! + 1], "draft-mtp")
        XCTAssertEqual(args[args.firstIndex(of: "--spec-draft-sampling")! + 1], "probabilistic")
    }

    func testSeveralMTPHeadsWaitForTheUserToPickOne() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mtp-heads-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("MTP"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let base = dir.appendingPathComponent("Qwen3.8-Flash-Next-UD-Q4_K_XL.gguf")
        let q4 = dir.appendingPathComponent("MTP/mtp-Qwen3.8-Flash-Next-Q4_K_M.gguf")
        let q8 = dir.appendingPathComponent("MTP/mtp-Qwen3.8-Flash-Next-Q8_0.gguf")
        for url in [base, q4, q8] { try Data("gguf".utf8).write(to: url) }
        defer { ServerSettings.setMTPHead(nil, forModel: base.path) }
        func resolved(_ path: String?) -> String? { path.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path } }

        XCTAssertEqual(ServerSettings.mtpHeadCandidates(forModel: base.path).count, 2)
        XCTAssertNil(ServerSettings.mtpDraftPath(forModel: base.path), "no head is picked for the user")
        XCTAssertFalse(ServerSettings.modelUsesMTP(at: base.path))
        XCTAssertTrue(ServerSettings.modelOffersMTP(at: base.path), "the control still shows so the user can pick")

        let chosen = try XCTUnwrap(ServerSettings.mtpHeadCandidates(forModel: base.path).first { $0.hasSuffix("Q8_0.gguf") })
        ServerSettings.setMTPHead(chosen, forModel: base.path)
        XCTAssertEqual(resolved(ServerSettings.mtpDraftPath(forModel: base.path)), resolved(q8.path))
        XCTAssertTrue(ServerSettings.modelUsesMTP(at: base.path))

        try FileManager.default.removeItem(at: q8)
        XCTAssertEqual(resolved(ServerSettings.mtpDraftPath(forModel: base.path)), resolved(q4.path),
                       "a chosen head that is gone falls back to the one left")
    }

    func testModelPublishDateReadsCreationAndBaseModel() {
        let one = Data(#"{"createdAt": "2025-04-28T14:24:34.000Z", "cardData": {"base_model": "Qwen/Qwen3-8B"}}"#.utf8)
        let parsed = ModelPublishDate.parse(one)
        XCTAssertEqual(parsed.base, "Qwen/Qwen3-8B")
        XCTAssertEqual(parsed.created.map { Calendar(identifier: .gregorian).dateComponents(in: TimeZone(identifier: "UTC")!, from: $0).year }, 2025)

        let list = Data(#"{"createdAt": "2025-04-28T14:24:34Z", "cardData": {"base_model": ["a/b", "c/d"]}}"#.utf8)
        XCTAssertEqual(ModelPublishDate.parse(list).base, "a/b")
        XCTAssertNotNil(ModelPublishDate.parse(list).created)

        let bare = Data(#"{"id": "x/y"}"#.utf8)
        XCTAssertNil(ModelPublishDate.parse(bare).created)
        XCTAssertNil(ModelPublishDate.parse(bare).base)
        XCTAssertNil(ModelPublishDate.parse(Data("not json".utf8)).created)
    }

    func testSeparateMTPHeadIsPassedUnderDynamicMoe() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mtp-dmoe-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let base = dir.appendingPathComponent("Qwen3.8-Flash-Next-UD-Q4_K_XL-00001-of-00004.gguf")
        let head = dir.appendingPathComponent("mtp-Qwen3.8-Flash-Next-shared-Q8_0.gguf")
        try writeMinimalMoEGGUF(base)
        try Data("head".utf8).write(to: head)

        var s = makeSettings()
        s.modelPath = base.path
        s.dynamicMoeEnabled = true
        s.plannedMode = "dmoe"
        XCTAssertTrue(s.usesAutoPlan)
        let args = s.arguments
        XCTAssertEqual(URL(fileURLWithPath: args[args.firstIndex(of: "-md")! + 1]).lastPathComponent,
                       head.lastPathComponent, "the plan counts a separate head, so it is passed")
        XCTAssertEqual(args[args.firstIndex(of: "--spec-type")! + 1], "draft-mtp")
    }

    func testModelNamedMTPWithWholeLayersIsListedAsAModel() throws {
        func header(tensors: UInt64, blocks: UInt32) -> Data {
            var d = Data("GGUF".utf8)
            func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
            func u64(_ v: UInt64) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
            func str(_ s: String) { u64(UInt64(s.utf8.count)); d.append(contentsOf: Array(s.utf8)) }
            u32(3); u64(tensors); u64(2)
            str("qwen35moe.block_count"); u32(4); u32(blocks)
            str("qwen35moe.nextn_predict_layers"); u32(4); u32(1)
            str("blk.\(blocks - 1).nextn.eh_proj.weight"); u32(1); u64(8); u32(0); u64(0)
            return d
        }
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mtp-named-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let model = dir.appendingPathComponent("Qwen3.6-35B-A3B-MTP-UD-Q4_K_S.gguf")
        let head = dir.appendingPathComponent("Other-9B-MTP-Q8_0.gguf")
        try header(tensors: 753, blocks: 41).write(to: model)
        try header(tensors: 32, blocks: 49).write(to: head)

        XCTAssertFalse(GGUFFile.isDraft(model.path), "whole layers: a model with its head built in")
        XCTAssertTrue(GGUFFile.isDraft(head.path), "a few tensors for 49 layers: a head alone")
        XCTAssertEqual(LocalModel.scan(in: dir).map(\.name), [model.lastPathComponent])
        XCTAssertTrue(ServerSettings.modelHasMTP(at: model.path))
    }

    func testModelWithItsOwnMTPHeadIsNotTheHeadOfItsSibling() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mtp-sibling-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let base = dir.appendingPathComponent("Qwen3.6-35B-A3B-UD-Q4_K_S.gguf")
        let withHead = dir.appendingPathComponent("Qwen3.6-35B-A3B-MTP-UD-Q4_K_S.gguf")
        try FileManager.default.moveItem(at: makeGGUF(nextnLayers: nil, tensorName: "blk.0.attn_q.weight"), to: base)
        try FileManager.default.moveItem(at: makeGGUF(nextnLayers: 1, tensorName: "blk.0.nextn.eh_proj.weight"), to: withHead)

        XCTAssertNil(ServerSettings.mtpDraftPath(forModel: base.path), "a whole model is not a head")
        var s = makeSettings()
        s.modelPath = base.path
        XCTAssertFalse(s.arguments.contains("-md"))
    }

    func testSeparateMTPAssistantDoesNotPairWithAnotherModel() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mtp-mismatch-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let base = dir.appendingPathComponent("qwen3-8b-Q4_K_M.gguf")
        let draft = dir.appendingPathComponent("mtp-gemma-4-E2B-it.gguf")
        try Data("base".utf8).write(to: base)
        try Data("draft".utf8).write(to: draft)

        XCTAssertNil(ServerSettings.mtpDraftPath(forModel: base.path))
    }

    func testFlashAttentionPolicy() {
        // AMD kernel rides on auto: the engine keeps FA on GPU only where the
        // kernel covers the model, instead of a forced "1" falling back to CPU.
        var s = makeSettings()
        s.faAmd = true
        s.flashAttn = "auto"
        s.cacheTypeV = "f16"
        XCTAssertEqual(s.benchmarkArguments[s.benchmarkArguments.firstIndex(of: "-fa")! + 1], "auto")
        XCTAssertEqual(s.arguments[s.arguments.firstIndex(of: "-fa")! + 1], "auto")

        // Quantized KV still forces FA on (the engine requires it).
        s.cacheTypeV = "q8_0"
        XCTAssertEqual(s.benchmarkArguments[s.benchmarkArguments.firstIndex(of: "-fa")! + 1], "1")
        XCTAssertEqual(s.arguments[s.arguments.firstIndex(of: "-fa")! + 1], "1")

        // Manual fa=on keeps the explicit CPU-capable route for whoever asks.
        s.cacheTypeV = "f16"
        s.faAmd = false
        s.flashAttn = "on"
        XCTAssertEqual(s.benchmarkArguments[s.benchmarkArguments.firstIndex(of: "-fa")! + 1], "1")
        XCTAssertEqual(s.arguments[s.arguments.firstIndex(of: "-fa")! + 1], "on")
    }

    func testAmdFlashAttentionDefaultsOnWhenUnset() {
        let defaults = UserDefaults.standard
        let previous = defaults.object(forKey: SettingsKeys.faAmd)
        defaults.removeObject(forKey: SettingsKeys.faAmd)
        defer {
            if let previous {
                defaults.set(previous, forKey: SettingsKeys.faAmd)
            } else {
                defaults.removeObject(forKey: SettingsKeys.faAmd)
            }
        }

        XCTAssertTrue(ServerSettings.fromDefaults().faAmd)
    }

    func testQuantizedKVForcesFlashAttentionButNotAmdKernel() {
        var s = makeSettings()
        s.faAmd = false
        s.flashAttn = "off"
        s.cacheTypeK = "q8_0"
        s.cacheTypeV = "q8_0"

        XCTAssertEqual(s.arguments[s.arguments.firstIndex(of: "-fa")! + 1], "1")
        XCTAssertEqual(s.benchmarkArguments[s.benchmarkArguments.firstIndex(of: "-fa")! + 1], "1")
        XCTAssertNil(s.environment["TOSH_FA_AMD"])
    }

    func testAmdFlashAttentionIsOnlyUserToggle() {
        var s = makeSettings()
        s.serverBinary = "/tmp/custom/llama-server"
        s.faAmd = false
        s.cacheTypeK = "q8_0"

        XCTAssertFalse(s.effectiveFaAmd)
        XCTAssertEqual(s.arguments[s.arguments.firstIndex(of: "-fa")! + 1], "1")
        XCTAssertNil(s.environment["TOSH_FA_AMD"])

        s.faAmd = true
        XCTAssertTrue(s.effectiveFaAmd)
        XCTAssertEqual(s.arguments[s.arguments.firstIndex(of: "-fa")! + 1], "1")
        XCTAssertEqual(s.environment["TOSH_FA_AMD"], "1")
    }

    func testMicroBatchOnlyAppliesToMoEModels() throws {
        let model = FileManager.default.temporaryDirectory
            .appendingPathComponent("tosh-ubatch-\(UUID().uuidString).gguf")
        try writeMinimalMoEGGUF(model)
        defer { try? FileManager.default.removeItem(at: model) }

        var s = makeSettings()
        s.ubatch = 2048

        // a dense model measures slower with a big micro-batch, MoE gains with the experts
        // wherever they are, so the gate is the model and not where they run
        XCTAssertNil(s.effectiveUbatch)
        XCTAssertFalse(s.arguments.contains("--ubatch-size"))
        XCTAssertFalse(s.benchmarkArguments.contains("-ub"))

        s.modelPath = model.path
        s.ncmoe = 0
        XCTAssertEqual(s.effectiveUbatch, 2048, "a MoE whole on the card gains too")
        XCTAssertEqual(s.arguments[s.arguments.firstIndex(of: "--ubatch-size")! + 1], "2048")
        XCTAssertEqual(s.arguments[s.arguments.firstIndex(of: "--batch-size")! + 1], "2048")
        XCTAssertEqual(s.benchmarkArguments[s.benchmarkArguments.firstIndex(of: "-ub")! + 1], "2048")
        XCTAssertEqual(s.benchmarkArguments[s.benchmarkArguments.firstIndex(of: "-b")! + 1], "2048")

        s.ubatch = 0
        XCTAssertNil(s.effectiveUbatch, "0 leaves the engine's own default")
        XCTAssertFalse(s.arguments.contains("--ubatch-size"))
    }

    func testMicroBatchSurvivesAProfileRoundTrip() {
        var s = makeSettings()
        s.ncmoe = 24
        s.ubatch = 1024

        let profile = s.makeProfile(name: "moe")
        XCTAssertEqual(profile.ubatch, 1024)

        var restored = makeSettings()
        restored.apply(profile)
        XCTAssertEqual(restored.ubatch, 1024)
    }
}

// MARK: - Chat

final class ChatMessageTests: XCTestCase {
    func testInlineMathDetectionSupportsDollarAndParenthesizedForms() {
        XCTAssertTrue(RichText.containsInlineMath("Energy is $E = mc^2$."))
        XCTAssertTrue(RichText.containsInlineMath(#"Energy is \(E = mc^2\)."#))
        XCTAssertFalse(RichText.containsInlineMath(#"The price is \$5."#))
        XCTAssertFalse(RichText.containsInlineMath("A display block uses $$x$$"))
    }

    func testCachedInlineFormattingMatchesAFreshOneAndKeepsParagraphsApart() {
        let bold = "A **bold** word and a [link](https://example.test)."
        let other = "A *different* paragraph."
        let first = RichText.inline(bold)

        XCTAssertEqual(String(RichText.inline(bold).characters), "A bold word and a link.")
        XCTAssertEqual(first, RichText.inline(bold))
        XCTAssertEqual(String(RichText.inline(other).characters), "A different paragraph.")
        XCTAssertEqual(String(RichText.inline(bold).characters), "A bold word and a link.")
    }

    func testSVGIsEncodedAsAnIsolatedImageResource() {
        let input = #"<svg onload="bad()"><foreignObject><iframe src="https://evil.test"></iframe></foreignObject><path style="fill:url(https://evil.test/x)"/><script>bad()</script></svg>"#
        let output = RichContentIsolation.svgDataURL(input)
        let prefix = "data:image/svg+xml;base64,"
        XCTAssertTrue(output.hasPrefix(prefix))
        XCTAssertFalse(output.contains("<svg"), "untrusted markup must not be injected into the host document")
        let encoded = String(output.dropFirst(prefix.count))
        XCTAssertEqual(Data(base64Encoded: encoded).flatMap { String(data: $0, encoding: .utf8) }, input)
    }

    func testThinkingBlockIsSeparated() {
        let msg = ChatMessage(role: "assistant",
                              content: "<think>razonando…</think>La respuesta es 4.")
        let parts = msg.parts
        XCTAssertEqual(parts.thinking, "razonando…")
        XCTAssertEqual(parts.body, "La respuesta es 4.")
    }

    func testUnclosedThinkingIsAllThinking() {
        let msg = ChatMessage(role: "assistant", content: "<think>aún pensando")
        XCTAssertEqual(msg.parts.thinking, "aún pensando")
        XCTAssertEqual(msg.parts.body, "")
    }

    func testUserMessageHasNoThinking() {
        let msg = ChatMessage(role: "user", content: "<think>esto es literal</think>")
        XCTAssertNil(msg.parts.thinking)
    }

    func testConversationRoundTripsThroughJSON() throws {
        var conv = Conversation(title: "Prueba")
        conv.messages.append(ChatMessage(role: "user", content: "hola"))
        conv.messages.append(ChatMessage(
            role: "assistant", content: "¡Hola!", genSpeed: 25.7,
            timings: ChatTimings(cachedTokens: 100, promptTokens: 20,
                                 promptMilliseconds: 10, generatedTokens: 5,
                                 generationMilliseconds: 250)))
        conv.draft = ChatDraft(text: "pendiente")
        let data = try JSONEncoder().encode([conv])
        let back = try JSONDecoder().decode([Conversation].self, from: data)
        XCTAssertEqual(back.first?.messages.count, 2)
        XCTAssertEqual(back.first?.messages.last?.genSpeed, 25.7)
        XCTAssertEqual(back.first?.messages.last?.timings?.generatedTokens, 5)
        XCTAssertEqual(back.first?.draft?.text, "pendiente")
    }

    func testServerTimingsAreParsedAndRatesCalculated() throws {
        let timings = try XCTUnwrap(ChatTimings(json: [
            "cache_n": 300,
            "prompt_n": 200,
            "prompt_ms": 500.0,
            "predicted_n": 40,
            "predicted_ms": 2_000.0
        ]))
        XCTAssertEqual(timings.cachedTokens, 300)
        XCTAssertEqual(try XCTUnwrap(timings.promptTokensPerSecond), 400, accuracy: 0.001)
        XCTAssertEqual(try XCTUnwrap(timings.generationTokensPerSecond), 20, accuracy: 0.001)
    }

    func testStreamAccumulatorCombinesReasoningContentAndFinalMetadata() throws {
        var stream = ChatStreamAccumulator()
        let reasoning = #"data: {"choices":[{"delta":{"reasoning_content":"think "}}]}"#
        let answer = #"data: {"choices":[{"delta":{"content":"answer"},"finish_reason":"stop"}],"timings":{"prompt_n":20,"predicted_n":4,"predicted_ms":200},"usage":{"prompt_tokens":20,"completion_tokens":4}}"#
        XCTAssertTrue(try XCTUnwrap(stream.consume(reasoning)).receivedContent)
        XCTAssertTrue(try XCTUnwrap(stream.consume(answer)).receivedContent)
        XCTAssertTrue(try XCTUnwrap(stream.consume("data: [DONE]")).completed)
        XCTAssertEqual(stream.reasoning, "think ")
        XCTAssertEqual(stream.visible, "answer")
        XCTAssertEqual(stream.finishReason, "stop")
        XCTAssertEqual(stream.timings?.generatedTokens, 4)
        XCTAssertEqual(stream.usage?.completion, 4)
    }

    func testStreamAccumulatorMergesFragmentedToolCallsByIndex() throws {
        var stream = ChatStreamAccumulator()
        let first = #"data: {"choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_7","function":{"name":"read_","arguments":"{\"path\":"}}]}}]}"#
        let second = #"data: {"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"name":"file","arguments":"\"a.txt\"}"}}]},"finish_reason":"tool_calls"}]}"#
        XCTAssertTrue(try XCTUnwrap(stream.consume(first)).receivedToolCall)
        XCTAssertTrue(try XCTUnwrap(stream.consume(second)).receivedToolCall)
        let call = try XCTUnwrap(stream.toolCalls.first)
        XCTAssertEqual(call.serverID, "call_7")
        XCTAssertEqual(call.name, "read_file")
        XCTAssertEqual(call.arguments, #"{"path":"a.txt"}"#)
        XCTAssertEqual(stream.finishReason, "tool_calls")
    }

    func testToolArgumentsRequireAJSONObject() throws {
        let value = try ChatToolsService.parseArguments(#"{"path":"a.txt","line":4}"#)
        XCTAssertEqual(value["path"] as? String, "a.txt")
        XCTAssertEqual(value["line"] as? Int, 4)
        XCTAssertThrowsError(try ChatToolsService.parseArguments("[]"))
    }

    func testToolMessagesRoundTripThroughOpenAIHistory() throws {
        let call = ChatToolCall(serverID: "call_1", name: "get_datetime", arguments: "{}",
                                result: "2026-07-21", state: .completed)
        let messages = [
            ChatMessage(role: "assistant", content: "", toolCalls: [call]),
            ChatMessage(role: "tool", content: "2026-07-21", toolCallID: "call_1")
        ]
        let history = ChatStore.requestHistory(system: "", summary: nil, messages: messages, from: 0)
        XCTAssertEqual(history.count, 2)
        let toolCalls = try XCTUnwrap(history[0]["tool_calls"] as? [[String: Any]])
        XCTAssertEqual(toolCalls.first?["id"] as? String, "call_1")
        XCTAssertEqual((toolCalls.first?["function"] as? [String: Any])?["name"] as? String,
                       "get_datetime")
        XCTAssertEqual(history[1]["role"] as? String, "tool")
        XCTAssertEqual(history[1]["tool_call_id"] as? String, "call_1")
    }

    func testToolCallWithBrokenArgumentsGoesBackAsEmptyObject() throws {
        let cut = ChatToolCall(serverID: "call_1", name: "run_python", arguments: #"{"code": "print(1"#,
                               result: "invalid arguments", state: .failed)
        let kept = ChatToolCall(serverID: "call_2", name: "get_datetime", arguments: #"{"tz":"UTC"}"#,
                                result: "2026-07-21", state: .completed)
        let history = ChatStore.requestHistory(system: "", summary: nil,
                                               messages: [ChatMessage(role: "assistant", content: "", toolCalls: [cut, kept])], from: 0)
        let calls = try XCTUnwrap(history.first?["tool_calls"] as? [[String: Any]])
        XCTAssertEqual(calls.map { ($0["function"] as? [String: Any])?["arguments"] as? String }, ["{}", #"{"tz":"UTC"}"#])
    }

    func testBuiltinToolMetadataPreservesDefinition() throws {
        let json: [String: Any] = [
            "display_name": "Read file", "tool": "read_file", "type": "builtin",
            "permissions": ["write": false],
            "definition": ["type": "function", "function": ["name": "read_file"]]
        ]
        let tool = try XCTUnwrap(BuiltinToolInfo(json: json))
        XCTAssertEqual(tool.displayName, "Read file")
        XCTAssertFalse(tool.writesData)
        XCTAssertEqual((tool.openAIDefinition?["function"] as? [String: Any])?["name"] as? String,
                       "read_file")
    }

    func testJavaScriptSandboxToolMatchesLlamaContract() throws {
        let tool = JavaScriptSandboxService.tool
        XCTAssertEqual(tool.name, "run_javascript")
        XCTAssertFalse(tool.writesData)
        let function = try XCTUnwrap(tool.openAIDefinition?["function"] as? [String: Any])
        XCTAssertEqual(function["name"] as? String, "run_javascript")
        let parameters = try XCTUnwrap(function["parameters"] as? [String: Any])
        XCTAssertEqual(parameters["required"] as? [String], ["code"])
    }

    func testJavaScriptSandboxReplyFormattingAndTruncation() {
        XCTAssertEqual(
            JavaScriptSandboxService.formatReply(logs: ["one", "warn: two"],
                                                  result: "3", error: nil),
            ToolExecutionResult(content: "one\nwarn: two\n=> 3", isError: false))
        XCTAssertEqual(
            JavaScriptSandboxService.formatReply(logs: [], result: nil, error: nil).content,
            "(no output)")
        let error = JavaScriptSandboxService.formatReply(logs: [], result: nil, error: "bad")
        XCTAssertTrue(error.isError)
        XCTAssertEqual(error.content, "Error: bad")
        let long = JavaScriptSandboxService.formatReply(
            logs: [String(repeating: "x", count: 9_000)], result: nil, error: nil)
        XCTAssertTrue(long.content.hasSuffix("\n[output truncated]"))
        XCTAssertEqual(long.content.count,
                       JavaScriptSandboxService.maximumOutputCharacters + "\n[output truncated]".count)
    }

    @MainActor
    func testJavaScriptSandboxExecutesAwaitAndCapturesConsole() async {
        let result = await JavaScriptSandboxService.execute(arguments: [
            "code": "console.log('sum'); return await Promise.resolve(2 + 2);",
            "timeout_ms": 3_000
        ])
        XCTAssertFalse(result.isError, result.content)
        XCTAssertEqual(result.content, "sum\n=> 4")
    }

    func testSpecializedToolPresentationAcceptsArgumentAliases() {
        let shell = ToolCallPresentation.make(ChatToolCall(
            name: "exec_shell_command", arguments: #"{"cmd":"pwd"}"#))
        XCTAssertEqual(shell.kind, .shell)
        XCTAssertEqual(shell.code, "pwd")

        let read = ToolCallPresentation.make(ChatToolCall(
            name: "read_file",
            arguments: #"{"filePath":"/tmp/a.swift","startLine":3,"count":4}"#))
        XCTAssertEqual(read.kind, .read)
        XCTAssertEqual(read.path, "/tmp/a.swift")
        XCTAssertEqual(read.language, "swift")
        XCTAssertEqual(read.detail, "lines 3–6")
    }

    func testSettingsArchiveRoundTripFiltersRuntimeAndUnknownKeys() throws {
        let sourceName = "ToshLLMTests.Settings.Source.\(UUID().uuidString)"
        let targetName = "ToshLLMTests.Settings.Target.\(UUID().uuidString)"
        let source = try XCTUnwrap(UserDefaults(suiteName: sourceName))
        let target = try XCTUnwrap(UserDefaults(suiteName: targetName))
        defer {
            source.removePersistentDomain(forName: sourceName)
            target.removePersistentDomain(forName: targetName)
        }
        source.set(0.42, forKey: SettingsKeys.chatTopP)
        let mcpData = Data(#"[{"name":"local"}]"#.utf8)
        source.set(mcpData, forKey: SettingsKeys.mcpServers)
        source.set("must-not-export", forKey: SettingsKeys.modelPath)
        let data = try SettingsArchive.exportData(defaults: source)
        let count = try SettingsArchive.importData(data, defaults: target)
        XCTAssertGreaterThanOrEqual(count, 1)
        XCTAssertEqual(target.double(forKey: SettingsKeys.chatTopP), 0.42, accuracy: 0.001)
        XCTAssertEqual(target.data(forKey: SettingsKeys.mcpServers), mcpData)
        XCTAssertNil(target.object(forKey: SettingsKeys.modelPath))
    }

    func testMCPResourceTemplateExpandsPathAndQueryExpressions() {
        let template = "repo://{owner}/{name}/file{?ref,path}"
        XCTAssertEqual(MCPURITemplate.variables(in: template), ["owner", "name", "ref", "path"])
        XCTAssertEqual(
            MCPURITemplate.expand(template, values: [
                "owner": "open ai", "name": "llama", "ref": "main", "path": "a/b.swift"
            ]),
            "repo://open%20ai/llama/file?ref=main&path=a%2Fb.swift")
    }

    func testMCPStdioDeliversShortReplyWhileOutputStaysOpen() async throws {
        let reply = #"{"jsonrpc":"2.0","id":1,"result":{"ok":true}}"#
        let server = MCPServer(name: "probe", url: "", transport: .stdio, command: "/bin/sh",
                               arguments: ["-c", "read line; printf '%s\\n' '\(reply)'; exec sleep 30"])
        let transport = try MCPStdioTransport(server: server)
        try await transport.start()
        let start = Date()
        let result = try await transport.send(["jsonrpc": "2.0", "id": 1, "method": "initialize"], id: 1, timeout: 5)
        let elapsed = Date().timeIntervalSince(start)
        await transport.stop()
        XCTAssertEqual(result["ok"] as? Bool, true)
        XCTAssertLessThan(elapsed, 2)
    }

    func testConversationBranchesPreserveAndSwitchCompletePaths() throws {
        let user = ChatMessage(role: "user", content: "Pregunta")
        let first = ChatMessage(role: "assistant", content: "Respuesta A")
        var conversation = Conversation(title: "Ramas", messages: [user, first])
        conversation.beginAlternativeBranch(messages: [user])
        conversation.messages.append(ChatMessage(role: "assistant", content: "Respuesta B"))
        let firstBranch = try XCTUnwrap(conversation.branches?.first)
        XCTAssertEqual(conversation.branches?.count, 2)
        XCTAssertTrue(conversation.activateBranch(firstBranch.id))
        XCTAssertEqual(conversation.messages.last?.content, "Respuesta A")
        let secondBranch = try XCTUnwrap(conversation.branches?.last)
        XCTAssertTrue(conversation.activateBranch(secondBranch.id))
        XCTAssertEqual(conversation.messages.last?.content, "Respuesta B")

        let decoded = try JSONDecoder().decode(
            Conversation.self, from: JSONEncoder().encode(conversation))
        XCTAssertEqual(decoded.branches?.count, 2)
        XCTAssertEqual(decoded.activeBranchID, secondBranch.id)
    }

    func testLlamaJSONLRoundTripPreservesBranchesReasoningAndAttachments() throws {
        let user = ChatMessage(role: "user", content: "Pregunta",
                               attachments: [ChatAttachment(name: "notes.txt", content: "context")],
                               imageURIs: ["data:image/jpeg;base64,aW1hZ2U="])
        let first = ChatMessage(role: "assistant", content: "<think>plan</think>Respuesta A")
        var conversation = Conversation(title: "JSONL", messages: [user, first], pinned: true,
                                        systemPrompt: "Be useful", enabledToolNames: ["read_file"])
        conversation.beginAlternativeBranch(messages: [user])
        conversation.messages.append(ChatMessage(role: "assistant", content: "Respuesta B"))

        let data = try ChatJSONL.encode([conversation])
        let text = try XCTUnwrap(String(data: data, encoding: .utf8))
        XCTAssertTrue(text.contains(#""harness":"llama.app""#))
        let decoded = try XCTUnwrap(ChatJSONL.decode(data).first)
        XCTAssertEqual(decoded.title, "JSONL")
        XCTAssertEqual(decoded.branches?.count, 2)
        XCTAssertEqual(decoded.systemPrompt, "Be useful")
        XCTAssertEqual(decoded.enabledToolNames, ["read_file"])
        XCTAssertEqual(decoded.branches?.flatMap(\.messages).first(where: { $0.parts.thinking == "plan" })?.parts.body,
                       "Respuesta A")
        XCTAssertEqual(decoded.messages.first?.attachments?.first?.content, "context")
        XCTAssertEqual(decoded.messages.first?.imageURIs?.count, 1)
    }

    func testAudioAndVideoAttachmentsUseOpenAIMultimodalParts() throws {
        let audio = ChatAttachment(name: "voice.wav", content: "", mimeType: "audio/wav",
                                   dataURI: "data:audio/wav;base64,YXVkaW8=")
        let video = ChatAttachment(name: "clip.mp4", content: "", mimeType: "video/mp4",
                                   dataURI: "data:video/mp4;base64,dmlkZW8=")
        let message = ChatMessage(role: "user", content: "Describe", attachments: [audio, video])
        let history = ChatStore.requestHistory(system: "", summary: nil,
                                               messages: [message], from: 0)
        let parts = try XCTUnwrap(history.first?["content"] as? [[String: Any]])
        XCTAssertEqual(parts.map { $0["type"] as? String }, ["text", "input_audio", "input_video"])
        let inputAudio = try XCTUnwrap(parts[1]["input_audio"] as? [String: Any])
        XCTAssertEqual(inputAudio["data"] as? String, "YXVkaW8=")
        XCTAssertEqual(inputAudio["format"] as? String, "wav")
        let inputVideo = try XCTUnwrap(parts[2]["input_video"] as? [String: Any])
        XCTAssertEqual(inputVideo["format"] as? String, "mp4")
    }

    func testAPDFSentAsImagesCarriesItsTextLayerPageByPage() throws {
        func pdf(_ pages: [String]) -> PDFDocument {
            let data = NSMutableData()
            var box = CGRect(x: 0, y: 0, width: 612, height: 792)
            let context = CGContext(consumer: CGDataConsumer(data: data)!, mediaBox: &box, nil)!
            for text in pages {
                context.beginPDFPage(nil)
                let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [
                    .font: NSFont.systemFont(ofSize: 10)]))
                context.textPosition = CGPoint(x: 36, y: 700)
                CTLineDraw(line, context)
                context.endPDFPage()
            }
            context.closePDF()
            return PDFDocument(data: data as Data)!
        }
        let course = "Thence North 29 degrees 52 minutes 04 seconds East 540.79 feet to the TRUE POINT OF BEGINNING"
        let layer = try XCTUnwrap(NativeChatView.pdfTextLayer(pdf([course, course]), maxChars: 100_000))
        XCTAssertTrue(layer.hasPrefix("[Page 1]\nThence North 29 degrees"))
        XCTAssertTrue(layer.contains("\n[Page 2]\n"))
        XCTAssertTrue(layer.hasSuffix("\n[Page 2]\n\(course)\n[End of text layer]"))
        XCTAssertEqual(layer.components(separatedBy: "[Page ").count - 1, 2)
        // a scan has no text of its own to send
        XCTAssertNil(NativeChatView.pdfTextLayer(pdf(["", ""]), maxChars: 100_000))
    }

    func testAPDFTextLayerPastThePageImagesKeepsEveryPageAndACutOneSaysWhere() throws {
        func pdf(_ count: Int) -> PDFDocument {
            let data = NSMutableData()
            var box = CGRect(x: 0, y: 0, width: 612, height: 792)
            let context = CGContext(consumer: CGDataConsumer(data: data)!, mediaBox: &box, nil)!
            for page in 1...count {
                context.beginPDFPage(nil)
                let line = CTLineCreateWithAttributedString(NSAttributedString(
                    string: "Course \(page): thence South 12 degrees 30 minutes West 100.00 feet", attributes: [
                        .font: NSFont.systemFont(ofSize: 10)]))
                context.textPosition = CGPoint(x: 36, y: 700)
                CTLineDraw(line, context)
                context.endPDFPage()
            }
            context.closePDF()
            return PDFDocument(data: data as Data)!
        }
        // more pages than the 20 sent as images: the text of every one goes
        let whole = try XCTUnwrap(NativeChatView.pdfTextLayer(pdf(36), maxChars: 400_000))
        XCTAssertTrue(whole.contains("[Page 36]\nCourse 36: thence"))
        XCTAssertTrue(whole.hasSuffix("100.00 feet\n[End of text layer]"))
        XCTAssertFalse(whole.contains("cut"))
        // past the size limit it ends where it was cut and says so before the end line
        let cut = try XCTUnwrap(NativeChatView.pdfTextLayer(pdf(36), maxChars: 700))
        XCTAssertTrue(cut.hasSuffix("\n[Text layer cut in page 10 of 36]\n[End of text layer]"), cut)
        XCTAssertFalse(cut.contains("[Page 11]"))
    }

    func testMultimediaFormatsMatchLlamaWebUICompatibilityRules() {
        XCTAssertEqual(ChatAttachment(name: "voice.wav", content: "", mimeType: "audio/x-wav").audioInputFormat, "wav")
        XCTAssertEqual(ChatAttachment(name: "voice.flac", content: "", mimeType: "audio/flac").audioInputFormat, "mp3")
        XCTAssertEqual(ChatAttachment(name: "clip.ogg", content: "", mimeType: "video/ogg").videoInputFormat, "ogg")
        XCTAssertEqual(ChatAttachment(name: "clip.mov", content: "", mimeType: "video/quicktime").videoInputFormat, "auto")
    }

    func testUnsupportedHistoricalMediaIsFilteredForSelectedModel() throws {
        let audio = ChatAttachment(name: "voice.wav", content: "", mimeType: "audio/wav",
                                   dataURI: "data:audio/wav;base64,YXVkaW8=")
        let video = ChatAttachment(name: "clip.mp4", content: "", mimeType: "video/mp4",
                                   dataURI: "data:video/mp4;base64,dmlkZW8=")
        let message = ChatMessage(role: "user", content: "Describe",
                                  attachments: [audio, video], imageURIs: ["data:image/jpeg;base64,aW1hZ2U="])
        let history = ChatStore.requestHistory(
            system: "", summary: nil, messages: [message], from: 0,
            modalities: ModelModalities(vision: false, audio: true, video: false))
        let parts = try XCTUnwrap(history.first?["content"] as? [[String: Any]])
        XCTAssertEqual(parts.compactMap { $0["type"] as? String }, ["text", "input_audio"])
    }

    func testResumableStreamIdentityIncludesRouterModelAndEscapesURL() throws {
        let id = UUID(uuidString: "11111111-1111-1111-1111-111111111111")!
        let identity = ChatStreamIdentity.value(conversationID: id, model: "model/name")
        XCTAssertEqual(identity, "11111111-1111-1111-1111-111111111111::model/name")
        let url = try XCTUnwrap(ChatStreamIdentity.resumeURL(port: 8080, identity: identity, from: 42))
        XCTAssertEqual(url.path, "/v1/stream")
        XCTAssertTrue(url.absoluteString.contains("conv_id=11111111-1111-1111-1111-111111111111::model%2Fname"))
        XCTAssertTrue(url.absoluteString.hasSuffix("&from=42"))
        let stop = try XCTUnwrap(ChatStreamIdentity.stopURL(port: 8080, identity: identity))
        XCTAssertEqual(stop.path, "/v1/stream")
        XCTAssertEqual(URLComponents(url: stop, resolvingAgainstBaseURL: false)?.queryItems?.first?.value,
                       "11111111-1111-1111-1111-111111111111::model/name")
    }

    func testLegacyConversationWithoutCompactionFieldsDecodes() throws {
        var conv = Conversation(title: "Vieja")
        conv.messages.append(ChatMessage(role: "user", content: "hola"))
        // Simulate JSON saved before the summary fields existed.
        var json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(conv)) as! [String: Any]
        json.removeValue(forKey: "summary")
        json.removeValue(forKey: "summarizedCount")
        let data = try JSONSerialization.data(withJSONObject: json)
        let back = try JSONDecoder().decode(Conversation.self, from: data)
        XCTAssertNil(back.summary)
        XCTAssertNil(back.summarizedCount)
    }
}

@MainActor
final class LiveStreamTests: XCTestCase {
    func testCollapsedReasoningDoesNotPublishGrowingText() {
        let live = LiveStream()

        for i in 1...500 {
            live.update(reasoning: String(repeating: "x", count: i),
                        visible: "", speed: nil)
        }

        XCTAssertTrue(live.hasReasoning)
        XCTAssertFalse(live.reasoningExpanded)
        XCTAssertEqual(live.displayedReasoning, "")

        live.setReasoningExpanded(true)
        XCTAssertEqual(live.displayedReasoning.count, 500)

        live.setReasoningExpanded(false)
        XCTAssertEqual(live.displayedReasoning, "")
    }

    func testVisibleAnswerStillStreamsWhileReasoningIsCollapsed() {
        let live = LiveStream()
        live.update(reasoning: "hidden thought", visible: "Hola", speed: 12)

        XCTAssertEqual(live.displayedReasoning, "")
        XCTAssertEqual(live.visibleText, "Hola")
        XCTAssertEqual(live.speed, 12)
    }

    func testExpandedReasoningPublishesAtMostTwicePerSecond() {
        let live = LiveStream()
        let start = Date(timeIntervalSinceReferenceDate: 1_000)
        live.update(reasoning: "a", visible: "", speed: nil, now: start)
        live.setReasoningExpanded(true, now: start)
        XCTAssertEqual(live.displayedReasoning, "a")

        live.update(reasoning: "ab", visible: "", speed: nil,
                    now: start.addingTimeInterval(0.1))
        XCTAssertEqual(live.displayedReasoning, "a")

        live.update(reasoning: "abc", visible: "", speed: nil,
                    now: start.addingTimeInterval(0.6))
        XCTAssertEqual(live.displayedReasoning, "abc")
    }

    func testSnapshotKeepsTheAnswerAsItStoodWhileGenerationContinues() {
        let live = LiveStream()
        let start = Date(timeIntervalSinceReferenceDate: 1_000)
        live.setReasoningExpanded(true, now: start)
        live.update(reasoning: "thinking", visible: "first half", speed: 30,
                    now: start.addingTimeInterval(1))

        let frozen = live.snapshot
        live.update(reasoning: "thinking more", visible: "first half and the rest", speed: 30,
                    now: start.addingTimeInterval(10))

        XCTAssertEqual(frozen.visible, "first half")
        XCTAssertEqual(frozen.reasoning, "thinking")
        XCTAssertEqual(live.visibleText, "first half and the rest")
    }
}

// MARK: - Auto-compaction

final class CompactionTests: XCTestCase {
    private func makeMessages(_ turns: Int) -> [ChatMessage] {
        (0..<turns).flatMap { i in
            [ChatMessage(role: "user", content: "pregunta \(i)"),
             ChatMessage(role: "assistant", content: "respuesta \(i)")]
        }
    }

    func testCutoffLandsOnUserMessageAndKeepsRecentTurns() {
        let messages = makeMessages(6)   // 12 messages
        let cutoff = ChatStore.compactionCutoff(messages: messages, alreadyCompacted: 0)
        XCTAssertEqual(cutoff, 8, "debe conservar los 2 últimos intercambios completos")
        XCTAssertEqual(messages[cutoff!].role, "user")
    }

    func testCutoffKeepsATailWorthTheTokenBudget() {
        // Four short turns are nothing; four long ones can be the whole window.
        var messages = makeMessages(2)
        messages.append(ChatMessage(role: "user", content: String(repeating: "x", count: 8_000)))
        messages.append(ChatMessage(role: "assistant", content: String(repeating: "y", count: 8_000)))
        messages += makeMessages(2)
        let byPosition = ChatStore.compactionCutoff(messages: messages, alreadyCompacted: 0)
        let byTokens = ChatStore.compactionCutoff(messages: messages, alreadyCompacted: 0,
                                                  keepTokens: 1_000)
        XCTAssertNotNil(byTokens)
        XCTAssertLessThan(byTokens!, byPosition!,
                          "con un turno enorme al final hay que compactar más atrás")
    }

    func testSummaryIsClampedWhenTheTranscriptShrinks() {
        var c = Conversation(title: "t", messages: makeMessages(4))
        c.summary = "resumen"
        c.summarizedCount = 8
        c.messages.removeLast(2)
        ChatStore.clampSummary(&c)
        XCTAssertEqual(c.summarizedCount, 6,
                       "un resumen que cubre más mensajes de los que quedan silencia el resto")
        let history = ChatStore.requestHistory(system: "", summary: c.summary,
                                               messages: c.messages, from: c.summarizedCount ?? 0)
        XCTAssertEqual(history.count, 1, "solo el system con el resumen, sin mensajes perdidos")
    }

    func testArchivedRangesAreLeftOutOfTheHistoryAndClampedOnTruncation() {
        var c = Conversation(title: "t", messages: makeMessages(5))   // 10 messages
        c.archived = [ArchivedBlock(from: 2, to: 4, note: "tema cerrado")]
        let history = ChatStore.requestHistory(system: "", summary: nil,
                                               messages: c.messages, from: 0, archived: c.archived)
        XCTAssertEqual(history.count, 8, "los dos archivados no se envían")
        XCTAssertFalse(history.contains { ($0["content"] as? String) == "pregunta 1" })

        c.messages.removeLast(7)   // leaves 3
        ChatStore.clampSummary(&c)
        XCTAssertEqual(c.archived?.first?.to, 3, "el bloque se recorta al nuevo final")
    }

    func testArchiveRangeIsClippedToWhatCanBeArchived() {
        // Asking to archive everything is answered by archiving everything that
        // can be: the last exchange stays, so the reply in flight keeps its turn.
        let all = ChatMemoryService.validate(from: 0, to: 9, messageCount: 10, summarized: 0)
        XCTAssertEqual(all?.from, 0)
        XCTAssertEqual(all?.to, 8, "el último intercambio se queda fuera")

        let clipped = ChatMemoryService.validate(from: 0, to: 5, messageCount: 10, summarized: 4)
        XCTAssertEqual(clipped?.from, 4, "no toca lo que el resumen ya cubre")
        XCTAssertEqual(clipped?.to, 6)

        XCTAssertNil(ChatMemoryService.validate(from: 5, to: 2, messageCount: 10, summarized: 0),
                     "rango invertido")
        XCTAssertNil(ChatMemoryService.validate(from: 8, to: 9, messageCount: 10, summarized: 0),
                     "solo el intercambio en curso: no queda nada que archivar")
        XCTAssertNil(ChatMemoryService.validate(from: 0, to: 1, messageCount: 2, summarized: 0),
                     "una conversación de un solo intercambio")
    }

    func testArchiveIsRefusedWhileTheContextHasRoom() {
        XCTAssertEqual(ChatMemoryService.archiveRefusal(used: 15_700, limit: 32_768), 47,
                       "un adjunto largo en un contexto a medias no se archiva")
        XCTAssertNil(ChatMemoryService.archiveRefusal(used: 21_000, limit: 32_768))
        XCTAssertNil(ChatMemoryService.archiveRefusal(used: 500, limit: 0),
                     "sin límite conocido no se puede juzgar")
    }

    func testRecallMatchesIgnoringCaseAndAccents() {
        let blocks = [ArchivedBlock(from: 0, to: 3, note: "n")]
        let texts = [0: "Migramos la BASE de datos", 1: "otra cosa", 2: "el índice quedó listo"]
        XCTAssertEqual(ChatMemoryService.matches(query: "base datos", in: blocks,
                                                 texts: texts, limit: 4), [0])
        XCTAssertEqual(ChatMemoryService.matches(query: "indice", in: blocks,
                                                 texts: texts, limit: 4), [2])
        XCTAssertTrue(ChatMemoryService.matches(query: "inexistente", in: blocks,
                                                texts: texts, limit: 4).isEmpty)
    }

    func testCutoffNilWhenTooLittleWouldBeGained() {
        XCTAssertNil(ChatStore.compactionCutoff(messages: makeMessages(2), alreadyCompacted: 0))
        XCTAssertNil(ChatStore.compactionCutoff(messages: makeMessages(6), alreadyCompacted: 8))
    }

    func testRequestHistoryFoldsSummaryIntoSystemAndSkipsCompactedMessages() {
        let messages = makeMessages(6)
        let history = ChatStore.requestHistory(system: "Eres útil.", summary: "Hablamos de A y B.",
                                               messages: messages, from: 8)
        XCTAssertEqual(history.count, 5)   // system + 4 recent messages
        XCTAssertEqual(history.first?["role"] as? String, "system")
        XCTAssertTrue((history.first!["content"] as? String)?.contains("Eres útil.") == true)
        XCTAssertTrue((history.first!["content"] as? String)?.contains("Hablamos de A y B.") == true)
        XCTAssertEqual(history[1]["content"] as? String, "pregunta 4")
    }

    func testRequestHistoryWithoutSummaryOrSystemHasNoSystemMessage() {
        let history = ChatStore.requestHistory(system: "  ", summary: nil,
                                               messages: makeMessages(2), from: 0)
        XCTAssertEqual(history.count, 4)
        XCTAssertEqual(history.first?["role"] as? String, "user")
    }

    func testRequestHistoryDropsReasoningOnlyAssistantMessage() {
        let messages = [
            ChatMessage(role: "user", content: "hola"),
            ChatMessage(role: "assistant", content: "<think>solo razonamiento"),
            ChatMessage(role: "user", content: "¿qué pasó?"),
        ]
        let history = ChatStore.requestHistory(system: "", summary: nil,
                                               messages: messages, from: 0)
        XCTAssertEqual(history.map { $0["role"] as? String ?? "" }, ["user", "user"])
        XCTAssertEqual(history.last?["content"] as? String, "¿qué pasó?")
    }

    func testAttachmentsAreFoldedIntoTheWireHistory() {
        let msg = ChatMessage(role: "user", content: "¿Qué hace este código?",
                              attachments: [ChatAttachment(name: "main.swift", content: "print(1)")])
        let history = ChatStore.requestHistory(system: "", summary: nil, messages: [msg], from: 0)
        XCTAssertEqual(history.count, 1)
        let wire = history[0]["content"] as? String ?? ""
        XCTAssertTrue(wire.contains("main.swift"))
        XCTAssertTrue(wire.contains("```swift\nprint(1)\n```"))
        XCTAssertTrue(wire.hasSuffix("¿Qué hace este código?"))
    }

    func testMessageWithoutAttachmentsKeepsItsPlainContentDecodable() throws {
        // Pre-attachment JSON (no 'attachments' key) must keep decoding.
        let json = #"{"id":"00000000-0000-0000-0000-000000000001","role":"user","content":"hola","date":700000000}"#
        let decoded = try JSONDecoder().decode(ChatMessage.self, from: Data(json.utf8))
        XCTAssertNil(decoded.attachments)
        XCTAssertEqual(decoded.wireContent, "hola")
    }

    func testFilesAttachedTogetherGoInTheOrderTheirNamesGive() {
        func order(_ names: [String]) -> [String] {
            NativeChatView.pageOrder(names.map { URL(fileURLWithPath: "/tmp/" + $0) }).map(\.lastPathComponent)
        }
        XCTAssertEqual(order(["page10.png", "page2.png", "page1.png"]), ["page1.png", "page2.png", "page10.png"])
        XCTAssertEqual(order(["739.jpg", "735.jpg", "737.jpg"]), ["735.jpg", "737.jpg", "739.jpg"])
        XCTAssertEqual(order(["10.jpg", "9.jpg", "11.jpg"]), ["9.jpg", "10.jpg", "11.jpg"])
        // names without a sequence keep the order they came in, never one made up from them
        XCTAssertEqual(order(["scan.jpg", "back.jpg", "front.jpg"]), ["scan.jpg", "back.jpg", "front.jpg"])
        XCTAssertEqual(order(["cover.jpg", "page2.jpg", "page1.jpg"]), ["cover.jpg", "page2.jpg", "page1.jpg"])
    }

    func testAnAttachmentIsToldApartByItsBytesNotItsName() throws {
        // two scans named alike are different files; the same one attached again is not
        let first = FileHash.sha256(of: Data("page one".utf8)), second = FileHash.sha256(of: Data("page two".utf8))
        XCTAssertNotEqual(first, second)
        XCTAssertEqual(first, FileHash.sha256(of: Data("page one".utf8)))
        // attachments saved before the digest existed still load
        let json = #"{"id":"00000000-0000-0000-0000-000000000002","name":"scan.pdf","content":"text"}"#
        XCTAssertNil(try JSONDecoder().decode(ChatAttachment.self, from: Data(json.utf8)).digest)
    }

    func testStreamingErrorIsExtractedFromSuccessfulHTTPStream() {
        let object: [String: Any] = ["error": ["message": "the model refused the request"]]
        XCTAssertEqual(ChatStore.streamedError(from: object), "the model refused the request")
    }

    func testEngineFailuresAreToldAsSuch() throws {
        // the engine's raw GPU failure says the request did not finish and the server restarts
        let gpu = ChatStore.streamedError(from: ["error": ["code": 500, "message": "Compute error."]]) ?? ""
        XCTAssertTrue(gpu.contains("GPU"), gpu)
        XCTAssertNotEqual(gpu, "Compute error.")
        // an agent's own text for it is kept; what the app does about it is added where the server is known
        let told = ChatStore.streamedError(from: ["error": ["type": "engine_gpu_error", "message": "Agent text."]]) ?? ""
        XCTAssertEqual(told, "Agent text.")
        XCTAssertTrue(ChatStore.gpuFailureMessage(told: told, outlook: .restarting).hasPrefix("Agent text. "))
        let context = ChatStore.streamedError(from: ["error": ["type": "exceed_context_size_error", "n_prompt_tokens": 22300,
                                                                "n_ctx": 16384, "message": "request exceeds"]]) ?? ""
        XCTAssertTrue(context.contains("22300") && context.contains("16384"), context)
        // an error that quotes the model's text is not a full context because that text mentions one
        let quoted = #"{"error":{"code":500,"message":"Failed to parse tool call arguments as JSON: last read: 'raise the context size'"}}"#
        XCTAssertTrue(ChatStore.describeServerError(status: 500, body: quoted).hasPrefix("HTTP 500: Failed to parse"))
        let full = #"{"error":{"code":400,"message":"request (70000 tokens) exceeds the available context size (65536 tokens), try increasing it"}}"#
        XCTAssertTrue(ChatStore.describeServerError(status: 400, body: full).hasPrefix("Contexto lleno"))
        // a server error inside the stream ends the turn: the app does not try to resume it
        var accumulator = ChatStreamAccumulator()
        XCTAssertThrowsError(try accumulator.consume(#"data: {"error":{"message":"Compute error."}}"#)) { error in
            XCTAssertEqual((error as? StreamError)?.fromServer, true)
            XCTAssertEqual((error as? StreamError)?.gpu, true)
        }
        XCTAssertThrowsError(try accumulator.consume(#"data: {"error":{"message":"The slot was released."}}"#)) { error in
            XCTAssertEqual((error as? StreamError)?.gpu, false)
        }
        XCTAssertTrue(ChatStore.isGPUFailure(ChatStore.errorObject(#"{"error":{"code":500,"message":"Compute error."}}"#)))
        XCTAssertFalse(ChatStore.cutAnswerMessage().isEmpty)
    }

    func testGPURecoveryRestartsOnceEveryTenMinutesAndSaysWhen() {
        let recovery = GPURecovery()
        let start = Date(timeIntervalSince1970: 1_000)
        XCTAssertTrue(recovery.admit(port: 8080, at: start))
        // one failure logs several lines: a single restart
        XCTAssertFalse(recovery.admit(port: 8080, at: start.addingTimeInterval(1)))
        XCTAssertEqual(recovery.outlook(port: 8080, at: start.addingTimeInterval(2)), .restarting)
        // another failure within ten minutes is not restarted, and the chat does not promise it
        XCTAssertFalse(recovery.admit(port: 8080, at: start.addingTimeInterval(120)))
        XCTAssertEqual(recovery.outlook(port: 8080, at: start.addingTimeInterval(120)), .withheld)
        XCTAssertNotEqual(ChatStore.gpuFailureMessage(told: nil, outlook: .withheld),
                          ChatStore.gpuFailureMessage(told: nil, outlook: .restarting))
        // each server counts its own
        XCTAssertTrue(recovery.admit(port: 8081, at: start.addingTimeInterval(120)))
        XCTAssertTrue(recovery.admit(port: 8080, at: start.addingTimeInterval(601)))
        // a stream cut is the GPU's only when the restart came after its request was sent
        XCTAssertTrue(recovery.restarted(port: 8080, since: start.addingTimeInterval(590)))
        XCTAssertFalse(recovery.restarted(port: 8080, since: start.addingTimeInterval(650)))
        XCTAssertFalse(recovery.restarted(port: 8082, since: start))
        XCTAssertTrue(GPURecovery.reports("error: Caused GPU Timeout Error (00000002:kIOAccelCommandBufferCallbackErrorTimeout)"))
        XCTAssertTrue(GPURecovery.reports("ggml_metal_graph_compute: backend is in error state from a previous command buffer failure"))
        XCTAssertFalse(GPURecovery.reports("srv  log_server_r: request: POST /v1/chat/completions 127.0.0.1 200"))
        // a cut connection is not told as a GPU failure
        XCTAssertFalse(ChatStore.cutConnectionMessage().contains("GPU"))
    }

    func testReasoningOnlyLengthMessageExplainsTokenLimit() {
        let message = ChatStore.emptyResponseMessage(finishReason: "length")
        XCTAssertTrue(message.contains("máximo de tokens") || message.contains("max tokens"), message)
        XCTAssertFalse(message.contains(" / "), "one language, not the pair")
    }
}

// MARK: - Benchmarks and profiles

final class BenchAndProfileTests: XCTestCase {
    func testBenchmarkVRAMFractionUsesBufferSizeInsteadOfDeviceIndex() throws {
        let log = """
        ggml_metal_device_init: 12271 MiB free
        MTL0_Private model buffer size = 9000.00 MiB
        MTL0_Private compute buffer size = 200.00 MiB
        MTL0_Private KV buffer size = 100.00 MiB
        MTL0_Private RS buffer size = 50.00 MiB
        """
        let value = try XCTUnwrap(BenchmarkController.vramFraction(fromLog: log))
        XCTAssertEqual(value, (9000 + 200 + 100 + 50 + 650) / 12271, accuracy: 0.0001)
    }

    func testSweepChoosesBestMeasuredSafeCandidateWithoutCliff() {
        let pp = [24: 351.0, 22: 366.0, 20: 370.0]
        let vram = [24: 0.80, 22: 0.90, 20: 0.97]
        XCTAssertEqual(BenchmarkController.bestSweepCandidate(pp: pp, vram: vram, ceiling: 0.95), 22)
    }

    func testSweepAddsThreeStepsOfVRAMHeadroom() {
        XCTAssertEqual(BenchmarkController.sweepHeadroomCandidate(lowestSafe: 20, cliff: nil), 23)
        XCTAssertEqual(BenchmarkController.sweepHeadroomCandidate(lowestSafe: 20, cliff: 24), 23)
        XCTAssertEqual(BenchmarkController.sweepHeadroomCandidate(lowestSafe: 20, cliff: 22), 21)
    }

    func testBenchConfigLabel() {
        let r = BenchResult(date: .now, model: "Qwen3.6-35B-A3B-UD-Q4_K_S.gguf",
                            ncmoe: 24, pp: 68.3, tg: 15.7,
                            ctk: "turbo4", ctv: "turbo3", engine: "turbo",
                            fa: "amd-gpu")
        XCTAssertEqual(r.configLabel, "ncmoe 24 · K:turbo4 · V:turbo3 · FA AMD GPU · turbo")
        XCTAssertFalse(r.shortModel.contains(".gguf"))
        XCTAssertEqual(r.quantization, "UD-Q4_K_S")
    }

    func testBenchmarkFlashAttentionRouteLabelsCPUAndGPU() {
        var s = ServerSettings(serverBinary: "/usr/bin/true", modelPath: "/tmp/m.gguf", port: 8080,
                               ngl: 99, ncmoe: 0, ctx: 16384, threads: 6, flashAttn: "off",
                               noMmap: true, jinja: true,
                               vramReserveMB: 1024, gpuIndex: -1, extraArgs: "",
                               cacheTypeK: "q8_0", cacheTypeV: "q8_0", mlock: false)
        s.faAmd = false

        XCTAssertEqual(s.benchmarkFlashAttentionRoute, "standard-cpu")
        XCTAssertEqual(s.benchmarkFlashAttentionLabel, "standard Flash Attention (CPU)")

        s.faAmd = true
        XCTAssertEqual(s.benchmarkFlashAttentionRoute, "amd-gpu")
        XCTAssertEqual(s.benchmarkFlashAttentionLabel, "AMD Flash Attention (GPU)")
    }

    func testLegacyBenchResultsDecode() throws {
        // results saved before ctk/ctv/engine fields existed
        let legacy = #"[{"id":"00000000-0000-0000-0000-000000000000","date":700000000,"model":"m.gguf","ncmoe":0,"pp":100,"tg":50}]"#
        let decoded = try JSONDecoder().decode([BenchResult].self, from: Data(legacy.utf8))
        XCTAssertEqual(decoded.first?.configLabel, "base")
        XCTAssertNil(decoded.first?.fa)
    }

    func testProfileRoundTrip() throws {
        let p = Profile(name: "Diario", modelPath: "/m.gguf", ngl: 99, ncmoe: 24,
                        ctx: 32768, threads: 6, flashAttn: "auto", noMmap: true,
                        jinja: true, vramReserve: 1024,
                        gpuIndex: -1, extraArgs: "--spec-type draft-mtp",
                        cacheTypeK: "f16", cacheTypeV: "f16", mlock: false,
                        port: 8080, engine: "bundled")
        let back = try JSONDecoder().decode(Profile.self, from: JSONEncoder().encode(p))
        XCTAssertEqual(back.engine, "bundled")
        XCTAssertEqual(back.extraArgs, "--spec-type draft-mtp")
    }

    func testLegacyProfileDecodesWithNilPinned() throws {
        // servers saved before the pinned field existed keep full-snapshot behavior
        let legacy = #"{"id":"00000000-0000-0000-0000-000000000000","name":"S2","modelPath":"/m.gguf","ngl":99,"ncmoe":0,"ctx":16384,"threads":6,"flashAttn":"auto","noMmap":true,"jinja":true,"concurrencyDisable":true,"vramReserve":1024,"gpuIndex":-1,"extraArgs":"","cacheTypeK":"f16","cacheTypeV":"f16","mlock":false,"port":8081}"#
        let p = try JSONDecoder().decode(Profile.self, from: Data(legacy.utf8))
        XCTAssertNil(p.pinned)
    }

    func testSplitKnobsSurviveAProfileRoundTrip() throws {
        // Two profiles differing only in how the model is split must stay distinct
        // after snapshot and apply; otherwise applying one never changes the engine.
        var tensor = ServerSettings.fromDefaults()
        tensor.multiGPU = true
        tensor.splitMode = "tensor"
        tensor.splitGroupSize = 2
        tensor.multiGPUCount = 4
        tensor.loadVision = false
        let pTensor = tensor.makeProfile(name: "tensor")
        XCTAssertEqual(pTensor.splitMode, "tensor")

        var layer = tensor
        layer.splitMode = "layer"
        layer.splitGroupSize = 0
        let pLayer = layer.makeProfile(name: "layer")

        var live = ServerSettings.fromDefaults()
        live.apply(pTensor)
        XCTAssertEqual(live.splitMode, "tensor")
        XCTAssertEqual(live.splitGroupSize, 2)
        XCTAssertEqual(live.multiGPUCount, 4)
        XCTAssertFalse(live.loadVision)

        live.apply(pLayer)
        XCTAssertEqual(live.splitMode, "layer")
        XCTAssertEqual(live.splitGroupSize, 0)
    }

    func testBenchmarkBase64URLIsUnpadded() {
        // "+/" bytes must map to "-_" with no "=" padding (RFC 4648 base64url).
        let data = Data([0xfb, 0xff, 0xbf])   // base64 "+/+/" territory
        let encoded = BenchmarkSharing.base64URL(data)
        XCTAssertFalse(encoded.contains("+"))
        XCTAssertFalse(encoded.contains("/"))
        XCTAssertFalse(encoded.contains("="))
    }

    func testBenchmarkSignatureMessageFormat() {
        // Exact framing: five lines, lowercase hex of the payload, no trailing newline.
        let payload = Data("hello".utf8)
        let msg = BenchmarkSharing.signatureMessage(
            purpose: "benchmark", challengeId: "CID", nonce: "NONCE", payload: payload)
        let text = String(data: msg, encoding: .utf8)!
        let expectedHash = "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824"
        XCTAssertEqual(text, "toshllm-benchmark-v2\nbenchmark\nCID\nNONCE\n\(expectedHash)")
        XCTAssertFalse(text.hasSuffix("\n"))
    }

    func testApplyPinnedOnlyOverlaysPinnedFields() {
        var s = ServerSettings.fromDefaults()
        s.ctx = 32768
        s.modelPath = "/global.gguf"
        var p = s.makeProfile(name: "S2")
        p.ctx = 4096
        p.modelPath = "/pinned.gguf"
        p.port = 9090

        s.applyPinned(p, [Profile.Pin.ctx])
        XCTAssertEqual(s.ctx, 4096)
        XCTAssertEqual(s.modelPath, "/global.gguf", "unpinned fields keep the global value")
        XCTAssertEqual(s.port, 9090, "the port always comes from the server's profile")

        s.applyPinned(p, [])
        XCTAssertEqual(s.modelPath, "/global.gguf")
    }
}

// MARK: - Documentation and localization

@MainActor
final class LocalizationTests: XCTestCase {
    func testDocsHaveSameSectionsInBothLanguages() {
        XCTAssertEqual(DocsContent.es.count, DocsContent.en.count)
        XCTAssertGreaterThanOrEqual(DocsContent.es.count, 10)
        for (es, en) in zip(DocsContent.es, DocsContent.en) {
            XCTAssertEqual(es.icon, en.icon, "iconos desalineados: \(es.title) / \(en.title)")
            XCTAssertFalse(es.body.isEmpty)
            XCTAssertFalse(en.body.isEmpty)
        }
    }

    func testDocsNeverMentionForbiddenNames() {
        for section in DocsContent.es + DocsContent.en {
            XCTAssertFalse(section.body.localizedCaseInsensitiveContains("claude"),
                           "la documentación no debe mencionar asistentes de IA")
        }
    }

    func testLocalizerSwitchesLanguage() {
        let loc = Localizer()
        loc.language = "es"
        XCTAssertTrue(loc.isSpanish)
        XCTAssertEqual(loc.t("hola", "hello"), "hola")
        loc.language = "en"
        XCTAssertFalse(loc.isSpanish)
        XCTAssertEqual(loc.t("hola", "hello"), "hello")
    }

}

// MARK: - Shell-words parsing

final class ShellWordsTests: XCTestCase {
    func testPlainSplit() {
        XCTAssertEqual(ShellWords.split("-a 1  -b 2"), ["-a", "1", "-b", "2"])
    }

    func testQuotedArgumentsStayTogether() {
        XCTAssertEqual(ShellWords.split(#"--system "hola mundo" -x"#),
                       ["--system", "hola mundo", "-x"])
        XCTAssertEqual(ShellWords.split("--name 'San Juan' x"),
                       ["--name", "San Juan", "x"])
    }

    func testEmptyQuotesProduceEmptyArgument() {
        XCTAssertEqual(ShellWords.split(#"-p """#), ["-p", ""])
    }

    func testEmptyInput() {
        XCTAssertEqual(ShellWords.split("   "), [])
    }
}

// MARK: - Updates

final class UpdateCheckerTests: XCTestCase {
    func testVersionComparison() {
        XCTAssertTrue(UpdateChecker.isVersion("0.82", newerThan: "0.81.1"))
        XCTAssertTrue(UpdateChecker.isVersion("1.0", newerThan: "0.81.1"))
        XCTAssertTrue(UpdateChecker.isVersion("0.81.2", newerThan: "0.81.1"))
        XCTAssertFalse(UpdateChecker.isVersion("0.81.1", newerThan: "0.81.1"))
        XCTAssertFalse(UpdateChecker.isVersion("0.81", newerThan: "0.81.1"))
        XCTAssertFalse(UpdateChecker.isVersion("0.9", newerThan: "1.0"))
    }
}

// MARK: - Catalog

@MainActor
final class CatalogTests: XCTestCase {
    private let referenceHW = HardwareInfo(
        cpuBrand: "Test", physicalCores: 6, logicalCores: 12,
        ramGB: 32, arch: "x86_64", model: "", osVersion: "",
        gpus: [GPUDevice(index: 0, name: "GPU", vramMB: 12868)])

    func testCatalogURLsAreWellFormed() {
        for model in Catalog.models {
            let url = URL(string: model.urlString)
            XCTAssertEqual(url?.scheme, "https", "URL inválida en \(model.name)")
            XCTAssertEqual(url?.host, "huggingface.co")
            XCTAssertTrue(model.fileName.hasSuffix(".gguf"))
        }
    }

    func testGPTOSS20BUsesHuggingFaceFilename() {
        let model = Catalog.models.first { $0.name == "GPT-OSS-20B" }
        XCTAssertEqual(model?.fileName, "gpt-oss-20b-MXFP4.gguf",
                       "Hugging Face paths are case-sensitive; lowercase mxfp4 404s")
    }

    func testRecommendationExistsForReferenceHardware() {
        let recs = Catalog.recommendations(for: referenceHW)
        XCTAssertFalse(recs.isEmpty, "debe haber modelos recomendados para 12GB VRAM + 32GB RAM")
        for rec in recs {
            XCTAssertGreaterThanOrEqual(rec.est.level, .good,
                                        "\(rec.model.name) no debería recomendarse si no corre bien")
        }
    }
}

// MARK: - Router mode

final class RouterModeTests: XCTestCase {
    private func makeSettings(routerMode: Bool = true) -> ServerSettings {
        var s = ServerSettings(serverBinary: "/usr/bin/true", modelPath: "/tmp/unused.gguf", port: 8099,
                                ngl: 99, ncmoe: 0, ctx: 8192, threads: 6, flashAttn: "auto",
                                noMmap: true, jinja: false,
                                vramReserveMB: 1024, gpuIndex: -1, extraArgs: "",
                                cacheTypeK: "f16", cacheTypeV: "f16", mlock: false)
        s.routerMode = routerMode
        s.routerModelsMax = 2
        return s
    }

    func testRouterArgumentsHaveNoFixedModel() {
        let args = makeSettings().arguments
        XCTAssertFalse(args.contains("-m"), "el router no fija un solo modelo")
        XCTAssertTrue(args.contains("--models-preset"))
        XCTAssertTrue(args.contains("--models-autoload"))
        XCTAssertEqual(args[args.firstIndex(of: "--models-max")! + 1], "2")
    }

    func testNonRouterArgumentsUnaffected() {
        let args = makeSettings(routerMode: false).arguments
        XCTAssertTrue(args.contains("-m"))
        XCTAssertFalse(args.contains("--models-preset"))
    }

    func testRouterAliasIsSlugAndStable() {
        XCTAssertEqual(ServerSettings.routerAlias(for: "/models/Qwen3.6-14B-A3B.gguf"), "qwen3-6-14b-a3b")
        XCTAssertEqual(ServerSettings.routerAlias(for: "/other/Qwen3.6-14B-A3B.gguf"),
                       ServerSettings.routerAlias(for: "/models/Qwen3.6-14B-A3B.gguf"),
                       "el alias depende solo del nombre de archivo, no de la carpeta")
    }

    func testRouterPresetINIHasOneSectionPerModelWithNcmoe() {
        let ini = makeSettings().routerPresetINI(
            modelPaths: ["/models/dense-4b.gguf", "/models/moe-a3b.gguf"],
            ncmoeByPath: ["/models/moe-a3b.gguf": 12])
        XCTAssertTrue(ini.contains("[dense-4b]"))
        XCTAssertTrue(ini.contains("[moe-a3b]"))
        XCTAssertTrue(ini.contains("model = /models/dense-4b.gguf"))
        XCTAssertTrue(ini.contains("n-cpu-moe = 12"))
        XCTAssertEqual(ini.components(separatedBy: "reasoning-preserve = false").count - 1, 2,
                       "every model the router loads drops preserved reasoning")
        // Dense entry has no ncmoe line: no false n-cpu-moe on a model with no experts.
        let denseSection = ini.components(separatedBy: "\n\n").first { $0.contains("dense-4b") } ?? ""
        XCTAssertFalse(denseSection.contains("n-cpu-moe"))
        XCTAssertTrue(ini.contains("--host") == false, "el router no repite --host/--port por modelo")
    }

    func testRouterPresetPassesAutoGPULayersWithTheVRAMReserve() {
        var s = makeSettings()
        s.ngl = -1
        let ini = s.routerPresetINI(modelPaths: ["/models/dense-4b.gguf"], ncmoeByPath: [:])
        XCTAssertTrue(ini.contains("n-gpu-layers = auto"))
        XCTAssertTrue(ini.contains("fit-target = 1024"))
        s.vramReserveMB = 0
        let autoIni = s.routerPresetINI(modelPaths: ["/models/dense-4b.gguf"], ncmoeByPath: [:])
        let autoLine = autoIni.split(separator: "\n").first { $0.hasPrefix("fit-target = ") }
        let autoValue = autoLine.map { String($0.dropFirst("fit-target = ".count)) } ?? ""
        XCTAssertTrue(autoValue == "auto" || Int(autoValue) != nil, autoIni)
        XCTAssertTrue(makeSettings().routerPresetINI(modelPaths: ["/models/dense-4b.gguf"], ncmoeByPath: [:])
            .contains("n-gpu-layers = 99"))
    }

    func testRouterPresetTakesEachModelsOwnArguments() {
        let path = "/models/qwen3.5-9b-\(UUID().uuidString).gguf"
        ServerSettings.setExtraArgs("-c 65536 --no-mmproj-offload --temp=0.6", forModel: path)
        defer { ServerSettings.setExtraArgs("", forModel: path) }
        let ini = makeSettings().routerPresetINI(modelPaths: [path, "/models/dense-4b.gguf"], ncmoeByPath: [:])
        let own = ini.components(separatedBy: "\n\n").first { $0.contains(path) } ?? ""
        XCTAssertEqual(own.components(separatedBy: "ctx-size = ").count - 1, 1, "the model's context replaces the fitted one")
        XCTAssertTrue(own.contains("ctx-size = 65536"))
        XCTAssertTrue(own.contains("no-mmproj-offload = true"))
        XCTAssertTrue(own.contains("temp = 0.6"))
        let other = ini.components(separatedBy: "\n\n").first { $0.contains("dense-4b") } ?? ""
        XCTAssertTrue(other.contains("ctx-size = 8192"))
    }

    func testRouterOptionsReadFlagsValuesAndNegativeNumbers() {
        let options = ServerSettings.routerPresetOptions(#"-ngl 20 --jinja --seed -1 GGML_X=1 -md "/a b/head.gguf""#)
        XCTAssertEqual(options.preset.map { "\($0.key)=\($0.value)" },
                       ["n-gpu-layers=20", "jinja=true", "seed=-1", "model-draft=/a b/head.gguf"])
        XCTAssertEqual(options.rest, [], "an environment variable is not an option")
    }

    // the engine refuses the whole preset over one key it does not know
    func testUnknownOptionsStayOffThePreset() {
        let options = ServerSettings.routerPresetOptions("-ot a=CPU --made-up 3 -ot b=CPU --chat-template x#y")
        XCTAssertEqual(options.preset.map { "\($0.key)=\($0.value)" }, ["override-tensor=a=CPU,b=CPU"])
        XCTAssertEqual(options.rest, ["--made-up", "3", "--chat-template", "x#y"])
    }

    func testTheRouterCommandLineLeavesAModelsOwnArgumentsToItsSection() {
        var s = makeSettings()
        s.modelPath = "/models/selected-\(UUID().uuidString).gguf"
        s.extraArgs = "--verbose"
        ServerSettings.setExtraArgs("-c 65536 --made-up", forModel: s.modelPath)
        defer { ServerSettings.setExtraArgs("", forModel: s.modelPath) }
        let args = s.arguments
        XCTAssertTrue(args.contains("--verbose"))
        XCTAssertFalse(args.contains("-c"), "the selected model's context would reach every model")
        XCTAssertTrue(args.contains("--made-up"), "what the preset can't carry keeps going where it went before")
        XCTAssertFalse(s.routerPresetINI(modelPaths: [s.modelPath], ncmoeByPath: [:]).contains("made-up"))
    }

    func testRouterPresetAliasCollisionIsDisambiguated() {
        let ini = makeSettings().routerPresetINI(
            modelPaths: ["/a/model.gguf", "/b/model.gguf"], ncmoeByPath: [:])
        let sections = ini.components(separatedBy: "\n\n").filter { $0.contains("model = ") }
        XCTAssertEqual(sections.count, 2, "dos archivos con el mismo nombre deben quedar en secciones separadas")
    }
}

final class ConversationDecodingTests: XCTestCase {
    // New Conversation fields must be `Type?`, not just `= default`: the
    // synthesized decoder still requires the key otherwise.
    func testDecodesConversationSavedBeforePinnedExisted() throws {
        let json = """
        [{"id":"11111111-1111-1111-1111-111111111111","title":"Old chat",
          "messages":[],"created":700000000,"updated":700000000}]
        """.data(using: .utf8)!
        let list = try JSONDecoder().decode([Conversation].self, from: json)
        XCTAssertEqual(list.count, 1)
        XCTAssertEqual(list[0].pinned, nil)
        XCTAssertNil(list[0].projectID)
        XCTAssertNil(list[0].systemPrompt)
    }
}

final class SystemPromptResolutionTests: XCTestCase {
    func testChatPromptWinsOverProjectAndGlobal() {
        XCTAssertEqual(ChatStore.resolvePrompt(chat: "chat", project: "proj", global: "glob"), "chat")
    }

    func testProjectPromptWinsWhenChatIsEmptyOrNil() {
        XCTAssertEqual(ChatStore.resolvePrompt(chat: "  \n", project: "proj", global: "glob"), "proj")
        XCTAssertEqual(ChatStore.resolvePrompt(chat: nil, project: "proj", global: "glob"), "proj")
    }

    func testGlobalIsTheFallback() {
        XCTAssertEqual(ChatStore.resolvePrompt(chat: nil, project: "", global: "glob"), "glob")
        XCTAssertEqual(ChatStore.resolvePrompt(chat: nil, project: nil, global: ""), "")
    }
}

final class ReleaseNotesRangeTests: XCTestCase {
    let all = [("0.81.66", "c"), ("0.81.65", "b"), ("0.81.64", "a"), ("0.81.63", "z")]

    func testShowsEverythingNewerThanCurrentNewestFirst() {
        let out = UpdateChecker.notesToShow(all: all, current: "0.81.64")
        XCTAssertEqual(out.map(\.0), ["0.81.66", "0.81.65"])
    }

    func testUpToDateShowsOnlyTheCurrentVersion() {
        let out = UpdateChecker.notesToShow(all: all, current: "0.81.66")
        XCTAssertEqual(out.map(\.0), ["0.81.66"])
    }
}

final class SmartTitleTests: XCTestCase {
    func testStripsMarkdownAndCutsAtWordBoundary() {
        XCTAssertEqual(ChatStore.smartTitle(from: "## Hola mundo"), "Hola mundo")
        let long = "Explícame paso a paso cómo funciona el prefill descompuesto en tarjetas AMD"
        let t = ChatStore.smartTitle(from: long)
        XCTAssertTrue(t.hasSuffix("…"))
        XCTAssertLessThanOrEqual(t.count, 50)
    }

    func testUsesFirstMeaningfulLine() {
        XCTAssertEqual(ChatStore.smartTitle(from: "\n\n- item uno\nresto"), "item uno")
        XCTAssertEqual(ChatStore.smartTitle(from: "hola"), "hola")
    }
}

final class SpeedEstimateTests: XCTestCase {
    // 12 GB VRAM / 32 GB RAM, like the dev machine.
    private let hw = HardwareInfo(
        cpuBrand: "Test CPU", physicalCores: 6, logicalCores: 12,
        ramGB: 32, arch: "x86_64", model: "", osVersion: "",
        gpus: [GPUDevice(index: 0, name: "RX 6700 XT", vramMB: 12868)])

    private func tgHi(_ s: String) -> Int {
        Int(s.replacingOccurrences(of: "~", with: "").replacingOccurrences(of: " t/s", with: "")
            .split(separator: "-").last.map(String.init) ?? "0") ?? 0
    }

    func testSmallerQuantEstimatesFaster() {
        let big = ModelSpec(fileGB: 19.5, paramsB: 35, layers: 48, isMoE: true, activeParamsB: 3)
        let small = ModelSpec(fileGB: 10.0, paramsB: 35, layers: 48, isMoE: true, activeParamsB: 3)
        let sBig = Estimator.estimate(spec: big, hw: hw).expectedSpeed
        let sSmall = Estimator.estimate(spec: small, hw: hw).expectedSpeed
        XCTAssertGreaterThan(tgHi(sSmall), tgHi(sBig))
    }

    func testMoreActiveParamsEstimatesSlower() {
        let a3 = ModelSpec(fileGB: 17.0, paramsB: 30, layers: 48, isMoE: true, activeParamsB: 3)
        let a4 = ModelSpec(fileGB: 17.0, paramsB: 30, layers: 48, isMoE: true, activeParamsB: 4)
        XCTAssertGreaterThan(tgHi(Estimator.estimate(spec: a3, hw: hw).expectedSpeed),
                             tgHi(Estimator.estimate(spec: a4, hw: hw).expectedSpeed))
    }
}

final class ModelNameTests: XCTestCase {
    func testDenseWithFinetune() {
        let m = ModelName("Qwen3-8B-Q4_K_M.gguf")
        XCTAssertEqual(m.title, "Qwen3 8B")
        XCTAssertEqual(m.quant, "Q4_K_M")
        XCTAssertTrue(m.badges.isEmpty)
    }

    func testMoEActiveParams() {
        let m = ModelName("Qwen3-Coder-30B-A3B-Instruct-Q4_K_M.gguf")
        XCTAssertEqual(m.title, "Qwen3 Coder 30B-A3B")
        XCTAssertEqual(m.quant, "Q4_K_M")
        XCTAssertTrue(m.badges.contains("MoE"))
        XCTAssertTrue(m.badges.contains("Instruct"))
        XCTAssertFalse(m.badges.contains("Coder"))   // stays in the title
    }

    func testAttributeBeforeSize() {
        let m = ModelName("GLM-4.7-Flash-REAP-23B-A3B-Q4_K_M.gguf")
        XCTAssertEqual(m.title, "GLM 4.7 Flash 23B-A3B")
        XCTAssertTrue(m.badges.contains("REAP"))
        XCTAssertTrue(m.badges.contains("MoE"))
    }

    func testUncensoredWithNickname() {
        let m = ModelName("Qwen3.5-9B-Uncensored-HauhauCS-Aggressive-Q4_K_M.gguf")
        XCTAssertEqual(m.title, "Qwen3.5 9B")
        XCTAssertEqual(m.quant, "Q4_K_M")
        XCTAssertEqual(m.badges, ["Uncensored"])
    }

    func testVisionAndVersionAndDotQuant() {
        XCTAssertEqual(ModelName("Qwen3-VL-2B-Instruct-Q8_0.gguf").badges.contains("Vision") ||
                       ModelName("Qwen3-VL-2B-Instruct-Q8_0.gguf").title.contains("VL"), true)
        let m = ModelName("Llama-3.2-1B-Instruct-RLHF-v0.1.Q4_K_M.gguf")
        XCTAssertEqual(m.title, "Llama 3.2 1B")
        XCTAssertEqual(m.quant, "Q4_K_M")
        XCTAssertTrue(m.badges.contains("Instruct"))
    }

    func testGemmaEffectiveSizeAndIt() {
        let m = ModelName("gemma-4-E2B-it-Q4_K_M.gguf")
        XCTAssertEqual(m.title, "Gemma 4 E2B")
        XCTAssertEqual(m.quant, "Q4_K_M")
        XCTAssertTrue(m.badges.contains("Instruct"))
    }

    func testAcronymCapitalization() {
        XCTAssertEqual(ModelName("gpt-oss-20B-Q4_K_M.gguf").title, "GPT OSS 20B")
        XCTAssertEqual(ModelName("gemma-4-27b-it.gguf").title, "Gemma 4 27B")
    }

    func testMetadataNameWithSpaces() {
        let m = ModelName("Gemma 4 E2B it")
        XCTAssertEqual(m.title, "Gemma 4 E2B")
        XCTAssertTrue(m.badges.contains("Instruct"))
    }

    func testLooksMoEAcrossActiveParamCounts() {
        XCTAssertTrue(ModelName.looksMoE("Gemma-4-26B-A4B-it-UD-Q4_K_M.gguf"))
        XCTAssertTrue(ModelName.looksMoE("Qwen3.5-122B-A10B-UD-Q8_K_XL.gguf"))
        XCTAssertTrue(ModelName.looksMoE("Qwen3-Coder-30B-A3B-Q4_K_M.gguf"))
        XCTAssertTrue(ModelName.looksMoE("Mixtral-8x7B-Q4_K_M.gguf"))
        XCTAssertTrue(ModelName.looksMoE("gpt-oss-20B-Q4_K_M.gguf"))
        XCTAssertFalse(ModelName.looksMoE("Qwen3-8B-Q4_K_M.gguf"))
        XCTAssertFalse(ModelName.looksMoE("Llama-3.1-8B-Q4_K_M.gguf"))
    }

    func testBF16AndUnslothDynamic() {
        XCTAssertEqual(ModelName("Qwen3-0.6B-BF16.gguf").quant, "BF16")
        XCTAssertEqual(ModelName("Qwen3.5-122B-A10B-UD-Q8_K_XL-00001-of-00005.gguf").quant, "UD-Q8_K_XL")
        XCTAssertEqual(ModelName("Qwen3.5-122B-A10B-UD-Q8_K_XL-00001-of-00005.gguf").title, "Qwen3.5 122B-A10B")
    }

    func testRepoNameAndAuthorDisplay() {
        let m = ModelName("Qwen3.8-35B-A3B-Distill", author: "empero-ai", repository: "empero-ai/Qwen3.8-35B-A3B-Distill")
        XCTAssertEqual(m.title, "Qwen3.8 35B-A3B")
        XCTAssertEqual(m.author, "empero-ai")
        XCTAssertEqual(m.repository, "empero-ai/Qwen3.8-35B-A3B-Distill")
        XCTAssertEqual(m.repositoryURL?.absoluteString, "https://huggingface.co/empero-ai/Qwen3.8-35B-A3B-Distill")
        XCTAssertEqual(m.family, "Qwen")
        XCTAssertTrue(m.badges.contains("Distill"))
        XCTAssertTrue(m.badges.contains("MoE"))
        XCTAssertTrue(m.display.contains("empero-ai"))

        let qatModel = ModelName("Qwen3.8-35B-A3B-QAT", author: "empero-ai")
        XCTAssertEqual(qatModel.title, "Qwen3.8 35B-A3B")
        XCTAssertTrue(qatModel.badges.contains("QAT"))
        XCTAssertTrue(qatModel.display.contains("QAT"))
    }

    func testHuggingFaceURLParsing() {
        let resolveURL = "https://huggingface.co/empero-ai/Qwen3.8-35B-A3B-Distill-GGUF/resolve/main/Qwen3.8-35B-A3B-Q4_K_M.gguf"
        let parsedResolve = ModelName.parseHuggingFaceURL(resolveURL)
        XCTAssertEqual(parsedResolve?.author, "empero-ai")
        XCTAssertEqual(parsedResolve?.repo, "Qwen3.8-35B-A3B-Distill")

        let blobURL = "https://huggingface.co/bartowski/Meta-Llama-3.1-8B-Instruct-GGUF/blob/main/Meta-Llama-3.1-8B-Instruct-Q4_K_M.gguf"
        let parsedBlob = ModelName.parseHuggingFaceURL(blobURL)
        XCTAssertEqual(parsedBlob?.author, "bartowski")
        XCTAssertEqual(parsedBlob?.repo, "Meta-Llama-3.1-8B-Instruct")

        let repoURL = "https://huggingface.co/Qwen/Qwen3.6-35B-A3B"
        let parsedRepo = ModelName.parseHuggingFaceURL(repoURL)
        XCTAssertEqual(parsedRepo?.author, "Qwen")
        XCTAssertEqual(parsedRepo?.repo, "Qwen3.6-35B-A3B")
    }

    // MARK: engine check

    private var engineCheckSample: String {
        """
        ggml_metal_device_init: probed SIMD-group width = 64
        ggml_metal: device 0: AMD Radeon RX Vega 64 (peer group 0, not bridged) probed SIMD-group width = 64
        Backend 1/3: MTL0
        [TIMESTEP_EMBEDDING] ERR = 0.0013 > 0.0000 sentinel mismatch: sent_2   TIMESTEP_EMBEDDING(type=f32,dim=320): \u{1B}[1;31mFAIL\u{1B}[0m
        [MUL_MAT] ERR = 0.9 > 0.0001   MUL_MAT(type_a=q4_K,m=16): \u{1B}[1;31mFAIL\u{1B}[0m
          10726/10727 tests passed
          Backend MTL0: \u{1B}[1;31mFAIL\u{1B}[0m
        Backend 2/3: BLAS
          12/12 tests passed
          Backend BLAS: \u{1B}[1;32mOK\u{1B}[0m
        """
    }

    func testEngineCheckParsesDeviceAndCounts() {
        let r = EngineCheck.parse(engineCheckSample)
        XCTAssertEqual(r.simdWidth, 64)
        XCTAssertEqual(r.device, "AMD Radeon RX Vega 64")
        XCTAssertEqual(r.backends, [EngineCheckBackend(name: "MTL0", passed: 10726, total: 10727),
                                    EngineCheckBackend(name: "BLAS", passed: 12, total: 12)])
    }

    func testEngineCheckSeparatesKnownUpstreamFailure() {
        let r = EngineCheck.parse(engineCheckSample)
        XCTAssertEqual(r.knownFailures.count, 1)
        XCTAssertTrue(r.knownFailures[0].contains("TIMESTEP_EMBEDDING"))
        XCTAssertEqual(r.failures.count, 1)
        XCTAssertTrue(r.failures[0].contains("MUL_MAT"))
        XCTAssertFalse(r.ok)
    }

    func testEngineCheckCleanRunHasNoFailures() {
        let clean = """
        ggml_metal_device_init: probed SIMD-group width = 32
        Backend 1/2: MTL0
        [TIMESTEP_EMBEDDING] ERR   TIMESTEP_EMBEDDING(type=f32): FAIL
          10726/10727 tests passed
        """
        let r = EngineCheck.parse(clean)
        XCTAssertTrue(r.ok)
        XCTAssertEqual(r.simdWidth, 32)
        XCTAssertTrue(EngineCheck.report(r, localized: { _, en in en }).contains("no need to report"))
    }

    func testEngineCheckBinarySitsNextToTheEngine() {
        XCTAssertEqual(EngineCheck.binaryPath(serverBinary: "/a/bin/llama-server"), "/a/bin/test-backend-ops")
    }
}

extension ServerSettingsTests {
    @MainActor func testDiagnoseExplainsAnArchitectureWithoutTensorSplit() {
        let log = "llama_model_load: error loading model: LLAMA_SPLIT_MODE_TENSOR not implemented for architecture 'deepseek4'"
        let hint = ServerController.diagnose(log, exitCode: 1)
        XCTAssertTrue(hint.contains("por capas"), hint)
        XCTAssertTrue(hint.contains("by layers"), hint)
    }

    @MainActor func testDiagnoseSendsAnOldInklingFileToTheSupportedLayout() {
        let log = """
        llama_model_load: error loading model: error loading model hyperparameters: inkling2: this file stores a looped model (num_loops = 3) in a layout that is not supported
        llama_model_load_from_file_impl: failed to load model
        """
        let hint = ServerController.diagnose(log, exitCode: 1)
        XCTAssertTrue(hint.contains("Mainline_Support"), hint)
        XCTAssertFalse(hint.contains("re-download"), hint)
    }

    @MainActor func testDiagnoseNamesDynamicMoEWhenItRefusesTheModel() {
        let log = "llama_model_load: error loading model: DMOE_UNSUPPORTED_MODEL: looped layers share their experts\nfailed to load model"
        let hint = ServerController.diagnose(log, exitCode: 1)
        XCTAssertTrue(hint.contains("turn it off"), hint)
        XCTAssertFalse(hint.contains("re-download"), hint)
    }
}

@MainActor
final class KeepAwakeTests: XCTestCase {
    /// Idle-sleep assertions this process holds under `reason`.
    private func idleSleepAssertions(_ reason: String) -> Int {
        var raw: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&raw) == kIOReturnSuccess,
              let all = raw?.takeRetainedValue() as NSDictionary?,
              let mine = all[NSNumber(value: getpid())] as? [[String: Any]] else { return 0 }
        return mine.filter {
            $0[kIOPMAssertionTypeKey] as? String == kIOPMAssertionTypePreventUserIdleSystemSleep &&
            $0[kIOPMAssertionNameKey] as? String == reason
        }.count
    }

    func testHoldsIdleSleepOffOnlyWhileHeld() {
        var held: KeepAwake? = KeepAwake.update(nil, active: true, reason: "keep-awake test")
        XCTAssertEqual(idleSleepAssertions("keep-awake test"), 1)
        XCTAssertTrue(KeepAwake.update(held, active: true, reason: "keep-awake test") === held,
                      "an active job keeps the assertion it already holds")
        held = KeepAwake.update(held, active: false, reason: "keep-awake test")
        XCTAssertNil(held)
        XCTAssertEqual(idleSleepAssertions("keep-awake test"), 0)
    }

    func testGeneratorsKeepTheMacAwakeOnlyWhileWorking() {
        let video = VideoGenerator()
        video.state = .generating
        XCTAssertEqual(idleSleepAssertions("Generating a video"), 1)
        video.state = .generating
        XCTAssertEqual(idleSleepAssertions("Generating a video"), 1)
        video.state = .failed("stopped")
        XCTAssertEqual(idleSleepAssertions("Generating a video"), 0)

        let upscaler = ImageUpscaler()
        upscaler.state = .running
        XCTAssertEqual(idleSleepAssertions("Upscaling an image"), 1)
        upscaler.state = .done
        XCTAssertEqual(idleSleepAssertions("Upscaling an image"), 0)
    }
}
