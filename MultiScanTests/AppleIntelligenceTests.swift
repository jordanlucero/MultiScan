//
//  AppleIntelligenceTests.swift
//  MultiScanTests
//
//  The Quality engine (Apple Intelligence): which engine a device ends up with, asking and the model sheet, the Debug runtime options, what the breaker counts, the answer that can't be the page — and, where the system model is there to ask, a page read through it for real, from the picture alone (the default; in pictures prepared by `PageImagePlanner` — on trial behind a Debug switch, its own tests in `PageImagePlannerTests`, both marked to go with it) and with Vision's text (the hybrid fallback, whose tests go when it does).
//

import Foundation
import Testing
import CoreGraphics
import CoreText
import ImageIO
@testable import MultiScan

@Suite("Apple Intelligence engine")
struct AppleIntelligenceTests {

    // MARK: Which engine

    @Test func qualityIsTheDefaultWhereAppleIntelligenceIsAvailable() {
        let defaults = Fixtures.defaults("ai-default")
        var isAvailable = true
        let settings = OCREngineSettings(defaults: defaults, appleIntelligenceAvailability: { isAvailable })
        #expect(settings.kind == .appleIntelligence)
        #expect(settings.configuration.kind == .appleIntelligence)
        #expect(settings.configuration.usesTransformer)

        // Switched off, or its model still downloading: imports use Apple Vision, and the preference is left alone — it holds again the moment Apple Intelligence is back.
        isAvailable = false
        #expect(settings.configuration.kind == .vision)
        #expect(settings.effectiveKind == .vision)
        #expect(settings.kind == .appleIntelligence)
        #expect(defaults.object(forKey: "ocrEngineKind") == nil)
        isAvailable = true
        #expect(settings.configuration.kind == .appleIntelligence)
    }

    @Test func aDeviceWithoutAppleIntelligenceUsesVision() {
        let settings = OCREngineSettings(defaults: Fixtures.defaults("ai-none"), appleIntelligenceAvailability: { false })
        #expect(settings.configuration.kind == .vision)
        #expect(!settings.configuration.usesTransformer)
    }

    @Test func choosingFastIsKept() {
        let defaults = Fixtures.defaults("ai-fast")
        let settings = OCREngineSettings(defaults: defaults, appleIntelligenceAvailability: { true })
        settings.kind = .vision
        let reloaded = OCREngineSettings(defaults: defaults, appleIntelligenceAvailability: { true })
        #expect(reloaded.kind == .vision)
        #expect(reloaded.configuration.kind == .vision)
    }

    @Test func engineOptionsOfferAppleIntelligenceOnlyWhenItCanRun() async {
        let defaults = Fixtures.defaults("ai-options")
        // A server address nothing listens on, so only the on-device engines are in play.
        defaults.set("http://127.0.0.1:9", forKey: "ocrLMStudioBaseURL")
        let available = await OCREngineSettings(defaults: defaults, appleIntelligenceAvailability: { true }).engineOptions()
        #expect(available.map(\.configuration.kind) == [.vision, .appleIntelligence])
        let unavailable = await OCREngineSettings(defaults: defaults, appleIntelligenceAvailability: { false }).engineOptions()
        #expect(unavailable.map(\.configuration.kind) == [.vision])
    }

    @Test func aResumedImportGoesOnWithVisionWhenAppleIntelligenceHasGone() {
        var configuration = OCREngineConfiguration.default
        configuration.kind = .appleIntelligence
        let entry = ImportJournal.Entry(configuration: configuration, smartSeparate: false, optimize: false, isNewProject: true, placeholderName: nil)
        #expect(entry.engineKind == "appleIntelligence")

        let there = OCREngineSettings(defaults: Fixtures.defaults("ai-resume"), appleIntelligenceAvailability: { true })
        there.kind = .vision
        // The engine the import started with, not today's setting.
        #expect(ImportJournal.configuration(for: entry, settings: there).kind == .appleIntelligence)

        let gone = OCREngineSettings(defaults: Fixtures.defaults("ai-resume"), appleIntelligenceAvailability: { false })
        #expect(ImportJournal.configuration(for: entry, settings: gone).kind == .vision)
    }

    // MARK: Asking, and the sheet

    @Test func askingIsASettingForEveryone() {
        let defaults = Fixtures.defaults("ai-ask")
        let settings = OCREngineSettings(defaults: defaults, appleIntelligenceAvailability: { true })
        #expect(!settings.shouldAskEachImport)
        settings.asksEachImport = true
        #expect(OCREngineSettings(defaults: defaults, appleIntelligenceAvailability: { true }).shouldAskEachImport)
        #expect(settings.canAskEachImport)
    }

    @Test func aRememberedAnswerLastsUntilTheAppQuits() {
        let defaults = Fixtures.defaults("ai-remember")
        let settings = OCREngineSettings(defaults: defaults, appleIntelligenceAvailability: { true })
        let options = [option(.vision), option(.appleIntelligence)]
        #expect(settings.rememberedConfiguration(among: options) == nil)

        // Remembered whether or not "Always ask" is on: the question can also be asked for (Option).
        settings.rememberEngineChoice(options[1].configuration)
        #expect(settings.rememberedConfiguration(among: options)?.kind == .appleIntelligence)

        // The model isn't there any more (Apple Intelligence was switched off): the question is asked.
        #expect(settings.rememberedConfiguration(among: [options[0]]) == nil)

        // A later answer replaces it.
        settings.rememberEngineChoice(options[0].configuration)
        #expect(settings.rememberedConfiguration(among: options)?.kind == .vision)

        // Nothing of it is stored: the next launch starts with nothing remembered.
        #expect(OCREngineSettings(defaults: defaults, appleIntelligenceAvailability: { true }).rememberedEngineChoice == nil)

        // Answered with the box unchecked: forgotten.
        settings.forgetEngineChoice()
        #expect(settings.rememberedEngineChoice == nil)
    }

    @Test func sayingOtherwiseInSettingsForgetsTheRememberedAnswer() {
        let settings = OCREngineSettings(defaults: Fixtures.defaults("ai-remember-settings"), appleIntelligenceAvailability: { true })
        let vision = option(.vision).configuration

        // Choosing an engine there is a later word than the remembered one…
        settings.rememberEngineChoice(vision)
        settings.kind = .appleIntelligence
        #expect(settings.rememberedEngineChoice == nil)

        // …and so is turning the question on or off.
        settings.rememberEngineChoice(vision)
        settings.asksEachImport = true
        #expect(settings.rememberedEngineChoice == nil)
        settings.rememberEngineChoice(vision)
        settings.asksEachImport = false
        #expect(settings.rememberedEngineChoice == nil)
    }

    @Test func aRememberedServerModelIsThatModelOnThatServer() {
        let settings = OCREngineSettings(defaults: Fixtures.defaults("ai-remember-server"), appleIntelligenceAvailability: { false })
        settings.rememberEngineChoice(option(.modelServer, model: "a").configuration)

        let offered = [option(.vision), option(.modelServer, model: "b"), option(.modelServer, model: "a")]
        #expect(settings.rememberedConfiguration(among: offered)?.serverModelID == "a")
        // Another server's model of the same name is another model.
        var elsewhere = option(.modelServer, model: "a").configuration
        elsewhere.serverBaseURL = URL(string: "http://192.168.1.20:1234")!
        #expect(settings.rememberedConfiguration(among: [option(.vision), OCREngineOption(title: "a", configuration: elsewhere)]) == nil)
    }

    @Test func aCommandSaysWhetherItWillAsk() {
        let settings = OCREngineSettings(defaults: Fixtures.defaults("ai-asks-now"), appleIntelligenceAvailability: { true })
        #expect(!settings.asksForModelNow)
        settings.asksEachImport = true
        #expect(settings.asksForModelNow)
        settings.rememberEngineChoice(option(.appleIntelligence).configuration)
        #expect(!settings.asksForModelNow)
        settings.forgetEngineChoice()
        #expect(settings.asksForModelNow)
    }

    private func option(_ kind: OCREngineKind, model: String = "") -> OCREngineOption {
        var configuration = OCREngineConfiguration.default
        configuration.kind = kind
        configuration.serverModelID = model
        return OCREngineOption(title: model.isEmpty ? kind.rawValue : model, configuration: configuration)
    }

    @Test func theSheetOpensOnWhatSettingsWouldUse() {
        let server = ProjectImportPipeline.EngineRequest(options: [option(.vision), option(.appleIntelligence), option(.modelServer, model: "a"), option(.modelServer, model: "b")])

        #expect(server.preferredOption(kind: .modelServer, serverModelID: "b")?.configuration.serverModelID == "b")
        #expect(server.preferredOption(kind: .modelServer, serverModelID: "gone")?.configuration.serverModelID == "a")
        #expect(server.preferredOption(kind: .appleIntelligence, serverModelID: "b")?.configuration.kind == .appleIntelligence)
        #expect(server.preferredOption(kind: .coreAI, serverModelID: "") == nil)
    }

    @Test func aShareSheetQuestionNamesTheProjectsItIsAbout() {
        // Tests run in the development language, so the sentences can be compared whole.
        #expect(SharedImportCoordinator.questionSubject(forProjectsNamed: ["Lease"]) == "MultiScan will use this model to read “Lease”.")
        #expect(SharedImportCoordinator.questionSubject(forProjectsNamed: ["Lease", "Receipts"]) == "MultiScan will use this model to read “Lease” and “Receipts”.")
        // Several files shared together make a project that has no name yet.
        #expect(SharedImportCoordinator.questionSubject(forProjectsNamed: [nil]) == "MultiScan will use this model to read the items you shared.")
        #expect(SharedImportCoordinator.questionSubject(forProjectsNamed: [nil, "  "]) == "MultiScan will use this model to read the items you shared.")
        #expect(SharedImportCoordinator.questionSubject(forProjectsNamed: ["Lease", nil]) == "MultiScan will use this model to read “Lease” and the other items you shared.")

        // Only that question has a subject; the alert shows a message only when there is one.
        #expect(ProjectImportPipeline.EngineRequest(options: [option(.vision), option(.appleIntelligence)]).subject == nil)
    }

    // MARK: The Shortcuts action's Model parameter

    @Test func aModelInAShortcutIsStoredByAnIdentifierThatSaysWhichItIs() throws {
        let offered = [option(.vision), option(.appleIntelligence), option(.coreAI), option(.modelServer, model: "qwen/qwen3-vl-8b")]
        let entities = offered.map(RecognitionModelEntity.init(option:))
        // A storage format: saved shortcuts hold these.
        #expect(entities.map(\.id) == ["vision", "appleIntelligence", "coreAI", "modelServer:qwen/qwen3-vl-8b"])
        #expect(entities.map(\.name) == offered.map(\.title))

        // Every identifier comes back as the same model, and finds the option it was made from.
        for (entity, option) in zip(entities, offered) {
            let restored = try #require(RecognitionModelEntity(id: entity.id))
            #expect(restored.id == entity.id)
            #expect(restored.option(among: offered) == option)
        }
        // A model's name may itself hold a colon (Ollama's "llava:13b").
        #expect(RecognitionModelEntity(id: "modelServer:llava:13b")?.serverModelID == "llava:13b")
        // The name the server engine had while LM Studio was the only one.
        #expect(RecognitionModelEntity(id: "lmStudio:gemma")?.id == "modelServer:gemma")

        // Not ours, a server model without a name, a name on an engine that has none.
        #expect(RecognitionModelEntity(id: "") == nil)
        #expect(RecognitionModelEntity(id: "gpt") == nil)
        #expect(RecognitionModelEntity(id: "modelServer") == nil)
        #expect(RecognitionModelEntity(id: "modelServer:") == nil)
        #expect(RecognitionModelEntity(id: "vision:fast") == nil)
    }

    @Test func aModelThatIsNotOnOfferIsStillShownButCannotBeUsed() async throws {
        // The shortcut was set to a server's model; the server now has another, or isn't running.
        let saved = try #require(RecognitionModelEntity(id: "modelServer:gone"))
        #expect(saved.name == "gone")
        #expect(try await RecognitionModelQuery().entities(for: ["modelServer:gone", "nonsense", "vision"]).map(\.id) == ["modelServer:gone", "vision"])
        #expect(saved.option(among: [option(.vision), option(.modelServer, model: "other")]) == nil)
        #expect(saved.option(among: [option(.vision)]) == nil)

        // Apple Intelligence where it is switched off: not among the options, so not usable.
        let quality = try #require(RecognitionModelEntity(id: "appleIntelligence"))
        let defaults = Fixtures.defaults("ai-entity")
        // A server address nothing listens on, so only the on-device engines are in play.
        defaults.set("http://127.0.0.1:9", forKey: "ocrLMStudioBaseURL")
        let without = await OCREngineSettings(defaults: defaults, appleIntelligenceAvailability: { false }).engineOptions()
        #expect(quality.option(among: without) == nil)
        let with = await OCREngineSettings(defaults: defaults, appleIntelligenceAvailability: { true }).engineOptions()
        #expect(quality.option(among: with)?.configuration.kind == .appleIntelligence)
    }

    @Test func aChoiceIsReadWithTheOptionsAsTheyStandWhenItIsMade() {
        let settings = OCREngineSettings(defaults: Fixtures.defaults("ai-choice"), appleIntelligenceAvailability: { true })
        settings.kind = .vision
        let listed = option(.modelServer, model: "qwen3-vl")
        // Changed in the sheet after the list was made.
        settings.serverMaxOutputTokens = 1234
        settings.appleIntelligenceDebugOptions.temperature = 0.5
        let chosen = settings.configuration(choosing: listed)
        #expect(chosen.kind == .modelServer)
        #expect(chosen.serverModelID == "qwen3-vl")
        #expect(chosen.serverMaxOutputTokens == 1234)
        #expect(chosen.appleIntelligence.temperature == 0.5)
        // Choosing a model for one import doesn't change the one in Settings.
        #expect(settings.kind == .vision)
        #expect(settings.serverModelID == "")
    }

    // MARK: Runtime options (Debug)

    @Test func theDebugOptionsAreStoredAndReachTheConfiguration() {
        let defaults = Fixtures.defaults("ai-options")
        let settings = OCREngineSettings(defaults: defaults, appleIntelligenceAvailability: { true })
        // Out of the box: greedy, permissive guardrails, no limit, and the page read from the picture alone.
        #expect(settings.configuration.appleIntelligence == .standard)
        #expect(AppleIntelligenceOptions.standard.sampling == .greedy)
        #expect(AppleIntelligenceOptions.standard.guardrails == .permissiveTransformations)
        // …in pictures MultiScan prepares (the planner, on trial: its switch is on), without Vision's text (the hybrid: off).
        #expect(settings.configuration.appleIntelligencePage == .standard)
        #expect(AppleIntelligencePageOptions.standard.plansPictures)
        #expect(!AppleIntelligencePageOptions.standard.usesVisionText)

        settings.appleIntelligenceDebugOptions.sampling = .topK
        settings.appleIntelligenceDebugOptions.topK = 12
        settings.appleIntelligenceDebugOptions.maximumResponseTokens = 2000
        settings.appleIntelligenceDebugOptions.guardrails = .systemDefault
        settings.appleIntelligencePageDebugOptions.usesVisionText = true
        settings.appleIntelligencePageDebugOptions.plansPictures = false
        let reloaded = OCREngineSettings(defaults: defaults, appleIntelligenceAvailability: { true })
        #expect(reloaded.appleIntelligenceDebugOptions == settings.appleIntelligenceDebugOptions)
        #expect(reloaded.appleIntelligencePageDebugOptions == settings.appleIntelligencePageDebugOptions)
        // Tests are a Debug build, where the options are in force.
        #expect(OCREngineSettings.usesDebugRuntimeOptions)
        #expect(reloaded.configuration.appleIntelligence.topK == 12)
        #expect(reloaded.configuration.appleIntelligence.maximumResponseTokens == 2000)
        #expect(!reloaded.configuration.appleIntelligencePage.plansPictures)
        #expect(reloaded.configuration.appleIntelligencePage.usesVisionText)

        reloaded.appleIntelligenceDebugOptions = .standard
        reloaded.appleIntelligencePageDebugOptions = .standard
        let cleared = OCREngineSettings(defaults: defaults, appleIntelligenceAvailability: { true }).configuration
        #expect(cleared.appleIntelligence == .standard)
        #expect(cleared.appleIntelligencePage == .standard)
    }

    @Test func optionsStoredByAnotherBuildKeepWhatTheyHaveInCommon() throws {
        // As a build with other options stored them: one this build doesn't have, and none of the newer ones.
        let stored = Data(#"{"sampling":"topK","topK":7,"ignoresVisionText":true}"#.utf8)
        let options = try JSONDecoder().decode(AppleIntelligenceOptions.self, from: stored)
        #expect(options.sampling == .topK)
        #expect(options.topK == 7)
        #expect(options.guardrails == .permissiveTransformations)
        // And nonsense in one field costs that field, not the rest.
        let odd = try JSONDecoder().decode(AppleIntelligenceOptions.self, from: Data(#"{"sampling":"sideways","topK":9}"#.utf8))
        #expect(odd.sampling == .greedy)
        #expect(odd.topK == 9)

        // The page's switches, the same way: a field this build doesn't have, nonsense in one that it does.
        let page = try JSONDecoder().decode(AppleIntelligencePageOptions.self, from: Data(#"{"imagePreparation":"tiled","plansPictures":"sometimes","usesVisionText":true}"#.utf8))
        #expect(page.plansPictures)
        #expect(page.usesVisionText)
        #expect(try !JSONDecoder().decode(AppleIntelligencePageOptions.self, from: Data(#"{"plansPictures":false}"#.utf8)).plansPictures)
        #expect(try JSONDecoder().decode(AppleIntelligencePageOptions.self, from: Data("{}".utf8)) == .standard)
    }

    @Test func aTitleIsAskedForWithTheDefaultGuardrails() {
        // Guided generation runs them whatever is asked; the standard for those requests says what happens.
        #expect(AppleIntelligenceOptions.guidedStandard.guardrails == .systemDefault)
        #expect(AppleIntelligenceOptions.guidedStandard.sampling == .greedy)
        #expect(AppleIntelligenceOptions.guidedStandard.maximumResponseTokens == nil)
    }

    @Test func aPageVisionFoundBlankIsNeverTheModels() throws {
        // Read from the picture alone or with Vision's text, the system model isn't asked about a page Vision found nothing on: it answers "[Illustration]" for a blank one.
        var configuration = OCREngineConfiguration.default
        configuration.kind = .appleIntelligence
        #expect(try #require(ModelTranscriber.make(for: configuration)).skipsPagesWithoutVisionText)
        configuration.appleIntelligencePage.usesVisionText = true
        #expect(try #require(ModelTranscriber.make(for: configuration)).skipsPagesWithoutVisionText)
    }

    @Test func provenanceReadsAsAnEngineName() {
        #expect(OCREngineKind.appleIntelligence.provenanceIdentifier(modelName: "system") == "appleintelligence")
        #expect(OCREngineKind.displayName(forProvenance: "appleintelligence") == String(localized: OCREngineKind.appleIntelligence.label))
        #expect(OCREngineKind.displayName(forProvenance: "vision(fallback: too long)").contains("too long"))
        #expect(!OCREngineKind.displayName(forProvenance: "vision(fallback: too long)").contains("fallback"))
        #expect(OCREngineKind.displayName(forProvenance: RecognitionProblem.timedOut.fallbackProvenance).contains(RecognitionProblem.timedOut.text))
        // A model that has only its identifier keeps it.
        #expect(OCREngineKind.displayName(forProvenance: "server:qwen3-vl-8b") == "server:qwen3-vl-8b")
    }

    // MARK: Fidelity (the hybrid fallback — these go when it does)

    private static let visionText = """
    CHAPTER SEVEN
    The Lighthouse Keeper
    The storm had come in from the north-west during the night, and by morn-
    ing the sea was the colour of slate. Margaret counted the steps as she
    climbed: one hundred and forty-two, the same as every day for eleven years.
    At the top she trimmed the wick, polished the lens, and wrote 14 March 1887
    in the log with her usual care. Below, the supply boat from Port Ellery was
    already three days overdue, and the flour was nearly gone.
    """

    @Test func markdownOfTheSameWordsIsFaithful() {
        // Headings, joined lines, an undone hyphenation, emphasis: the page, laid out.
        let answer = """
        # CHAPTER SEVEN
        ## The Lighthouse Keeper

        The storm had come in from the north-west during the night, and by morning the sea was the colour of slate. Margaret counted the steps as she climbed: one hundred and forty-two, the same as every day for eleven years.

        At the top she trimmed the wick, polished the lens, and wrote **14 March 1887** in the log with her usual care. Below, the supply boat from Port Ellery was already three days overdue, and the flour was nearly gone.
        """
        #expect(AppleIntelligenceTranscriber.isFaithful(answer, to: Self.visionText))
        // The same text in another order (columns read the other way round) is still the page's text.
        let reordered = answer.components(separatedBy: "\n\n").reversed().joined(separator: "\n\n")
        #expect(AppleIntelligenceTranscriber.isFaithful(reordered, to: Self.visionText))
    }

    @Test func anAnswerThatStopsShortIsNotFaithful() {
        // What the system model did with a dense page in testing: a good start, then nothing.
        let answer = """
        # CHAPTER SEVEN
        ## The Lighthouse Keeper

        The storm had come in from the north-west during the night, and by morning the sea was the colour of slate.
        [Illustration]
        """
        #expect(!AppleIntelligenceTranscriber.isFaithful(answer, to: Self.visionText))
    }

    @Test func aRewordedAnswerIsNotFaithful() {
        // What it wrote from the picture alone: the right shape, other words.
        let answer = """
        # CHAPTER SEVEN
        ## The Lighthouse Keeper

        The storm had come in from the north during the night, and by morning the sea was the colour of a ship's body. Margarine counted the steps as they climbed: one hundred and fifty-two, the same as every the three. So at the stop she removed the lantern to the chamber with her usual care, and wrote 11 March 1887 in the keeper. Below, the supply from Port Ellingham was three days overdue, and the flour, was nearly gone.
        """
        #expect(!AppleIntelligenceTranscriber.isFaithful(answer, to: Self.visionText))
    }

    @Test func aShortPageIsNotFailedOverOneWord() {
        #expect(AppleIntelligenceTranscriber.isFaithful("# Contents\n\n[Illustration]", to: "Contents"))
        // …but a short page that came back as something else is.
        #expect(!AppleIntelligenceTranscriber.isFaithful("# A History of the Lighthouse Service in Scotland", to: "Contents"))
    }

    @Test func fidelityDoesNotDependOnSpacesBetweenWords() {
        // Text written without spaces: joining two printed lines must not read as a different page.
        let printed = "吾輩は猫である。名前はまだ無い。\nどこで生れたかとんと見当がつかぬ。\n何でも薄暗いじめじめした所でニャーニャー泣いていた事だけは記憶している。"
        let joined = "吾輩は猫である。名前はまだ無い。どこで生れたかとんと見当がつかぬ。何でも薄暗いじめじめした所でニャーニャー泣いていた事だけは記憶している。"
        #expect(AppleIntelligenceTranscriber.isFaithful(joined, to: printed))
        #expect(!AppleIntelligenceTranscriber.isFaithful("吾輩は猫である。", to: printed))
    }

    @Test func aPageThatCannotFitIsKnownBeforeItIsSent() {
        // Instructions + image + the text in + the text out again.
        #expect(AppleIntelligenceTranscriber.requiredContext(transcriptTokens: 500, instructionTokens: 300) < 2000)
        #expect(AppleIntelligenceTranscriber.requiredContext(transcriptTokens: 4000, instructionTokens: 300) > 8192)
    }

    // MARK: An answer that can't be the page

    @Test func anAnswerFarShorterThanThePageIsNotThePage() {
        let page = String(repeating: "The storm had come in from the north-west during the night, and by morning the sea was the colour of slate. ", count: 6)
        // A refusal that arrives as text (permissive guardrails don't throw one), and a page abandoned after its first line.
        #expect(!AppleIntelligenceTranscriber.isPlausiblyComplete("I'm sorry, but I can't help with that request.", comparedTo: page))
        #expect(!AppleIntelligenceTranscriber.isPlausiblyComplete("# Chapter Seven\n\nThe storm had come in from the north-west during the night.", comparedTo: page))
        // The page, laid out — and the page with a few lines missed: not a check of the words.
        #expect(AppleIntelligenceTranscriber.isPlausiblyComplete("# Chapter Seven\n\n" + page, comparedTo: page))
        #expect(AppleIntelligenceTranscriber.isPlausiblyComplete(String(page.prefix(page.count / 2)), comparedTo: page))
        // A page with little on it says nothing either way: a title page's answer may be three words.
        #expect(AppleIntelligenceTranscriber.isPlausiblyComplete("[Illustration]", comparedTo: "THE WIND IN THE WILLOWS"))
        #expect(AppleIntelligenceTranscriber.isPlausiblyComplete("Contents", comparedTo: ""))
        // Text without spaces between words is measured the same way.
        let printed = String(repeating: "吾輩は猫である。名前はまだ無い。どこで生れたかとんと見当がつかぬ。", count: 8)
        #expect(AppleIntelligenceTranscriber.isPlausiblyComplete(printed, comparedTo: printed))
        #expect(!AppleIntelligenceTranscriber.isPlausiblyComplete("吾輩は猫である。", comparedTo: printed))
    }

    @Test func aRefusalIsNotAShortPage() {
        let refusals = ["Sorry, I can't help with that.", "I'm sorry, but I can't help with that request."]
        // Titles that share a few letters with a refusal, and one that shares none.
        for page in ["GONE WITH THE WIND", "THE WIND IN THE WILLOWS\nKenneth Grahame", "吾輩は猫である\n夏目漱石"] {
            for refusal in refusals {
                #expect(!AppleIntelligenceTranscriber.isAboutShortPage(refusal, visionTranscript: page))
            }
            #expect(AppleIntelligenceTranscriber.isAboutShortPage("# " + page, visionTranscript: page))
        }
        // A few lines of prose have half of a refusal's adjacent letters in them by chance.
        let prose = [
            "Dear Mother, I hope this letter finds you well. The weather here has been cold and I cannot say that I like it, but the work is good and the men are kind to me. I shall write again. Your son, Henry",
            "Copyright 1923 by Harper & Brothers. All rights reserved. No part of this book may be reproduced in any form without written permission from the publisher.",
            "To my wife, without whose patience and help this book would never have been written.",
            "“I can’t,” she said. “I can’t help it.” And with that she closed the door.",
        ]
        for page in prose {
            for refusal in refusals + ["I cannot assist with that.", "I'm unable to transcribe the text on this page."] {
                #expect(!AppleIntelligenceTranscriber.isAboutShortPage(refusal, visionTranscript: page))
            }
            #expect(AppleIntelligenceTranscriber.isAboutShortPage(page, visionTranscript: page))
        }
        // Set with space between the letters; one character misread in very few.
        #expect(AppleIntelligenceTranscriber.isAboutShortPage("HEART OF DARKNESS", visionTranscript: "H E A R T   O F   D A R K N E S S"))
        #expect(AppleIntelligenceTranscriber.isAboutShortPage("# WALDEN", visionTranscript: "WALOEN"))
        #expect(AppleIntelligenceTranscriber.isAboutShortPage("雪国\n川端康成", visionTranscript: "雪国\n川瑞康成"))
        // Vision misread the display type; Vision missed the title; Vision took specks in the picture for letters.
        #expect(AppleIntelligenceTranscriber.isAboutShortPage("# The Wind in the Willows", visionTranscript: "TNE WINO IN THE WILLOWS"))
        #expect(AppleIntelligenceTranscriber.isAboutShortPage("# The Lighthouse\n\nBy M. Crane\n\nWick Press, 1887", visionTranscript: "Wick Press, 1887"))
        #expect(AppleIntelligenceTranscriber.isAboutShortPage("Fig. 3. The lamp", visionTranscript: "~ ll iI vV nn Fig. 3. The lamp oo xw rn mm ii tt"))
        // What the prompt asks for on a picture, and a page with no letters to compare.
        #expect(AppleIntelligenceTranscriber.isAboutShortPage("[Illustration]", visionTranscript: "Plate IV"))
        #expect(AppleIntelligenceTranscriber.isAboutShortPage("Contents", visionTranscript: "— —"))
    }

    // MARK: What the transcriber is given

    /// Records what it was handed and answers with markdown of the same words.
    private struct RecordingTranscriber: PageTranscribing {
        let record: Record
        var modelName: String { "recording" }
        var skipsPagesWithoutVisionText: Bool { true }

        func transcribe(_ image: CGImage, prompt: String, layout: VisionDocumentLayout?) async throws -> String {
            await record.note(layout?.transcript)
            return "# Heading\n\n" + (layout?.transcript ?? "")
        }
    }

    private actor Record {
        private(set) var transcripts: [String?] = []
        func note(_ transcript: String?) { transcripts.append(transcript) }
    }

    @Test func theTranscriberIsHandedWhatVisionMadeOfThePage() async throws {
        var configuration = OCREngineConfiguration.default
        configuration.kind = .appleIntelligence
        let record = Record()
        let image = Fixtures.scanImage(width: 64, height: 64, columns: [])
        let layout = VisionDocumentLayout(imageWidth: 64, imageHeight: 64, transcript: "what vision read", title: nil, paragraphs: [], tables: [], lists: [], languages: [])

        // Through the circuit breaker, as in an import.
        let recognized = try await OCRService.recognize(image, layout: layout, fileName: "page.jpg", configuration: configuration, transcriber: GuardedTranscriber(RecordingTranscriber(record: record)))
        #expect(await record.transcripts == ["what vision read"])
        #expect(recognized.ocrEngine == "appleintelligence")
        #expect(recognized.text.contains("what vision read"))
        #expect(recognized.visionTranscript == "what vision read")
    }

    @Test func aPageVisionFoundNothingOnIsNotSentToTheModel() async throws {
        var configuration = OCREngineConfiguration.default
        configuration.kind = .appleIntelligence
        let record = Record()
        let image = Fixtures.scanImage(width: 64, height: 64, columns: [])
        let blank = VisionDocumentLayout(imageWidth: 64, imageHeight: 64, transcript: " \n", title: nil, paragraphs: [], tables: [], lists: [], languages: [])

        let recognized = try await OCRService.recognize(image, layout: blank, fileName: "blank.jpg", configuration: configuration, transcriber: RecordingTranscriber(record: record))
        #expect(await record.transcripts.isEmpty)
        // A blank page read by Vision, not a model's failure.
        #expect(recognized.ocrEngine == "vision")
    }

    // MARK: Circuit breaker

    private struct PickyTranscriber: PageTranscribing {
        let error: ModelTranscriptionError
        let counter: Record
        var modelName: String { "picky" }
        func transcribe(_ image: CGImage, prompt: String, layout: VisionDocumentLayout?) async throws -> String {
            await counter.note(nil)
            throw error
        }
    }

    @Test func failuresAboutOnePageDoNotGiveUpOnTheModel() async {
        let image = Fixtures.scanImage(width: 64, height: 64, columns: [])
        let layout = VisionDocumentLayout(imageWidth: 64, imageHeight: 64, transcript: "text", title: nil, paragraphs: [], tables: [], lists: [], languages: [])
        for error in [ModelTranscriptionError.unfaithfulTranscript, .declined, .pageTooLong, .incompleteTranscript, .unsupportedLanguage, .emptyTranscript, .repeatingOutput, .outputLimitReached(whileReasoning: false)] {
            let counter = Record()
            let guarded = GuardedTranscriber(PickyTranscriber(error: error, counter: counter))
            for _ in 0..<6 { _ = try? await guarded.transcribe(image, prompt: "", layout: layout) }
            // Every page was tried: a page the model can't take says nothing about the next.
            #expect(await counter.transcripts.count == 6)
            #expect(!guarded.isSuspended)
        }

        // Apple Intelligence having gone away is about the model, and thinking the whole answer away is about its settings.
        for error in [ModelTranscriptionError.appleIntelligenceUnavailable, .outputLimitReached(whileReasoning: true)] {
            let counter = Record()
            let guarded = GuardedTranscriber(PickyTranscriber(error: error, counter: counter))
            for _ in 0..<6 { _ = try? await guarded.transcribe(image, prompt: "", layout: layout) }
            #expect(await counter.transcripts.count == GuardedTranscriber.failureLimit)
            #expect(guarded.isSuspended)
        }
    }

    // MARK: The system model, for real

    /// A page as a book prints one: a chapter heading and paragraphs of ordinary prose, no sentence twice.
    private static func bookPage() -> (image: CGImage, heading: String, body: [String]) {
        let heading = "CHAPTER SEVEN"
        let body = [
            "The storm had come in from the north-west during the night, and by morning the sea was the colour of slate. Margaret counted the steps as she climbed: one hundred and forty-two, the same as every day for eleven years.",
            "At the top she trimmed the wick, polished the lens, and wrote 14 March 1887 in the log with her usual care. Nobody on the island remembered a winter like it; even old Tobias Crane, who was ninety-one, said so.",
            "Below, the supply boat from Port Ellery was already three days overdue, and the flour was nearly gone. Dr. Hallworth's ledger listed 3 barrels of oil, 12 boxes of candles, and a debt of forty shillings owed to the chandler at Wick.",
        ]
        let width = 1700, height = 2200
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))

        func draw(_ text: String, font: String, size: CGFloat, in rect: CGRect) {
            let attributed = NSAttributedString(string: text, attributes: [
                NSAttributedString.Key(kCTFontAttributeName as String): CTFontCreateWithName(font as CFString, size, nil),
                NSAttributedString.Key(kCTForegroundColorAttributeName as String): CGColor(gray: 0, alpha: 1)
            ])
            CTFrameDraw(CTFramesetterCreateFrame(CTFramesetterCreateWithAttributedString(attributed), CFRange(location: 0, length: 0), CGPath(rect: rect, transform: nil), nil), context)
        }
        draw(heading, font: "Times New Roman Bold", size: 64, in: CGRect(x: 170, y: 1880, width: 1360, height: 120))
        draw(body.joined(separator: "\n\n"), font: "Times New Roman", size: 40, in: CGRect(x: 170, y: 300, width: 1360, height: 1500))
        return (context.makeImage()!, heading, body)
    }

    /// The whole path as it runs by default — Vision for the layout, then the system model reading the page from the picture alone. Runs only where Apple Intelligence is available. **Deliberately loose about the words**: how well the model reads differs by device (see `AppleIntelligenceTranscriber.swift`), and this is here to show that the engine runs and returns a page, not to grade it.
    @Test(.enabled(if: AppleIntelligenceTranscriber.isAvailable), .timeLimit(.minutes(5)))
    func aPageIsReadFromThePictureAlone() async throws {
        let page = Self.bookPage()
        var configuration = OCREngineConfiguration.default
        configuration.kind = .appleIntelligence
        configuration.transformerTimeout = 240
        #expect(!configuration.appleIntelligencePage.usesVisionText)
        let transcriber = try #require(ModelTranscriber.make(for: configuration))

        let recognized = try await OCRService.recognize(page.image, fileName: "page.jpg", configuration: configuration, transcriber: transcriber)

        #expect(recognized.ocrEngine == OCREngineKind.appleIntelligenceProvenance, "the model's text wasn't used: \(recognized.ocrEngine)")
        #expect(recognized.text.contains("CHAPTER SEVEN"), "no heading in: \(recognized.text)")
        // A page's worth of words, give or take what it misread.
        func wordCount(_ text: String) -> Int { text.split(whereSeparator: { $0 == " " || $0 == "\n" }).count }
        let expected = wordCount(recognized.visionTranscript)
        #expect(wordCount(recognized.text) > expected * 7 / 10 && wordCount(recognized.text) < expected * 13 / 10, "\(wordCount(recognized.text)) words against Vision's \(expected): \(recognized.text)")
        // Vision's own reading is kept beside it, for Restore Apple Vision Text.
        #expect(recognized.visionTranscript.contains("Tobias Crane"))

        // PICTURE PLANNER (goes with it): on the model the prepared pictures were measured with, the names — what it got wrong when it was handed the scan as it is ("Tracene Crome", "Port Lilyby") — are read.
        if AppleIntelligence.modelName == "AFM 3 Core Advanced" {
            for name in ["Tobias Crane", "Port Ellery", "Hallworth", "14 March 1887"] {
                #expect(recognized.text.contains(name), "misread \"\(name)\" in: \(recognized.text)")
            }
        }
    }

    /// PICTURE PLANNER (goes with it). The two ways a page can be sent, through the real model: with the switch on, pictures MultiScan prepared — each within what the model takes in whole, and together well inside the context window; with it off, the scan as it is and nothing else.
    @Test(.enabled(if: AppleIntelligenceTranscriber.isAvailable), .timeLimit(.minutes(5)))
    func aPageOfOrdinaryPrintIsSentInPreparedPictures() async throws {
        let page = Self.bookPage()
        let layout = try await VisionDocumentRecognizer.recognize(page.image)
        let geometry = try #require(await AppleIntelligence.imageGeometry())

        let reading = try await AppleIntelligenceTranscriber().read(page.image, prompt: OCREngineConfiguration.defaultPrompt, layout: layout)
        #expect(!reading.pictureSizes.isEmpty)
        for size in reading.pictureSizes {
            #expect(geometry.tiles(width: Int(size.width), height: Int(size.height)) <= geometry.maximumTiles, "\(size) needs more tiles than one picture may have")
        }
        let contextSize = try #require(AppleIntelligence.contextSize)
        #expect(reading.inputTokens + reading.outputTokens < contextSize)
        #expect(reading.text.contains("CHAPTER SEVEN"))

        var plain = AppleIntelligencePageOptions.standard
        plain.plansPictures = false
        // The scan as it is may read badly, loop, or be dropped for leaving most of the page out — which is why the switch is on. What is checked is that nothing was prepared.
        if let untouched = try? await AppleIntelligenceTranscriber(page: plain).read(page.image, prompt: OCREngineConfiguration.defaultPrompt, layout: layout) {
            #expect(untouched.pictureSizes.isEmpty)
        }
    }

    /// The hybrid fallback through the real model: the picture and Vision's text, and the answer held to that text. *Goes when the hybrid does.*
    @Test(.enabled(if: AppleIntelligenceTranscriber.isAvailable), .timeLimit(.minutes(5)))
    func theHybridKeepsVisionsWordsAndAddsTheLayout() async throws {
        let page = Self.bookPage()
        var configuration = OCREngineConfiguration.default
        configuration.kind = .appleIntelligence
        configuration.transformerTimeout = 240
        configuration.appleIntelligencePage.usesVisionText = true
        let transcriber = try #require(ModelTranscriber.make(for: configuration))

        let recognized = try await OCRService.recognize(page.image, fileName: "page.jpg", configuration: configuration, transcriber: transcriber)

        #expect(recognized.ocrEngine == OCREngineKind.appleIntelligenceProvenance, "the model's text wasn't used: \(recognized.ocrEngine)")
        // The words are Vision's — names and numbers included, and its misreadings too (it has read "forty" as "torty" on this page) — whoever laid them out.
        for expected in ["CHAPTER SEVEN", "14 March 1887", "Tobias Crane", "Port Ellery", "Hallworth", "chandler at Wick"] {
            #expect(recognized.text.contains(expected), "missing \"\(expected)\" in: \(recognized.text)")
        }
        #expect(AppleIntelligenceTranscriber.isFaithful(recognized.text, to: recognized.visionTranscript))

        // And the model added what Vision's transcript doesn't have: the heading is a heading.
        let text = RichTextArchiver.attributedString(from: recognized.richTextData)
        let headingRange = (text.string as NSString).range(of: "CHAPTER SEVEN")
        try #require(headingRange.location != NSNotFound)
        let headingFont = text.attribute(.font, at: headingRange.location, effectiveRange: nil) as? PlatformFont
        let bodyRange = (text.string as NSString).range(of: "Tobias Crane")
        let bodyFont = text.attribute(.font, at: bodyRange.location, effectiveRange: nil) as? PlatformFont
        #expect((headingFont?.pointSize ?? 0) > (bodyFont?.pointSize ?? .infinity))
    }
}
