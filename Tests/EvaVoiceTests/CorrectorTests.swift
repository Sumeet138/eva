import Testing

@testable import EvaVoice

@Suite struct CorrectorTests {
    @Test func normalizesTechnicalNamesAndPreservesRawTranscript() {
        let corr = ContextSpeechCorrector()
        let out = corr.correct("Open X Cali draw and find Niko om lhew")
        #expect(out.rawTranscript == "Open X Cali draw and find Niko om lhew")
        #expect(out.corrected == "Open Excalidraw and find Niko Omilana")
        #expect(out.wasModified)
        #expect(out.appliedReplacements.count == 2)
    }

    @Test func neverRewritesQuotedTextDictatedMessagesOrCredentials() {
        let corr = ContextSpeechCorrector()

        // Dictated comment payload stays 100% verbatim!
        let c1 = corr.correct("Open You Tube and comment 'x cali draw is awesome'")
        #expect(c1.corrected == "Open YouTube and comment 'x cali draw is awesome'")

        // Message after "type " stays 100% verbatim!
        let c2 = corr.correct("Go to Whats App and type get hub code x")
        #expect(c2.corrected == "Go to WhatsApp and type get hub code x")

        // Credential context is never touched
        let c3 = corr.correct("Enter my password x cali draw")
        #expect(!c3.wasModified)
        #expect(c3.corrected == c3.rawTranscript)
    }

    @Test func russianWordFormsAndDictationStayVerbatim() {
        let corr = ContextSpeechCorrector()
        corr.setInstalledApps(["Проводник"])
        for text in ["Открой проводники", "Перенапиши это письмо", "Напиши x cali draw", "Введи мой пароль x cali draw"] {
            #expect(corr.correct(text).corrected == text)
        }
        #expect(corr.correct("Открой x cali draw").corrected == "Открой Excalidraw")
        // The same boundary in English, with a non-empty vocabulary.
        #expect(corr.correct("type hello there").corrected == "type hello there")
    }

    @Test func usesLiveContextVocabularyForTightSingleEditTypos() {
        let corr = ContextSpeechCorrector()
        corr.setInstalledApps(["Blender", "Audacity", "Spotless"])
        let out = corr.correct("Open Blendar")
        #expect(out.corrected == "Open Blender")
        #expect(out.rawTranscript == "Open Blendar")
    }

    @Test func repairsRealAsrSplitsForAnthropicExcalidrawT3codeAndCanvasLine() {
        let corr = ContextSpeechCorrector()
        corr.setVisibleLabels(windowTitle: "Main: Excalidraw Whiteboard", labels: [])

        let c1 = corr.correct(
            "Okay now built two boxes in which sayOpenAI in the other say and draw a pic and then make them be joined with a nine"
        )
        #expect(c1.corrected.contains("say OpenAI"), "got: \(c1.corrected)")
        #expect(c1.corrected.contains("say Anthropic"), "got: \(c1.corrected)")
        #expect(c1.corrected.contains("joined with a line"), "got: \(c1.corrected)")

        #expect(corr.correct("go to xkly draw").corrected == "go to Excalidraw")
        #expect(corr.correct("open d3 code").corrected == "open T3 Code")
    }
}
