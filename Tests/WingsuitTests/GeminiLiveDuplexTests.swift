import Foundation
import Testing
import WingsuitCore
@testable import WingsuitEngines
import WingsuitKernel

@Suite("Gemini Live Duplex 1 Support")
struct GeminiLiveDuplexTests {
    @Test("ProviderManager preset, legacy migration, and autodetection include gemini-live-duplex-1 & gemini-live-1")
    func geminiLivePresetMigrationAndDiscovery() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("wingsuit-gemini-live-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // 1. Fresh preset seeding
        let freshPM = ProviderManager(
            fileURL: tempDir.appendingPathComponent("fresh-providers.json"),
            secretStore: InMemorySecretStore()
        )
        let freshGem = try #require(freshPM.profile(id: "google-gemini"))
        #expect(freshGem.availableModels.contains("gemini-live-duplex-1"))
        #expect(freshGem.availableModels.contains("gemini-live-1"))
        let duplexInfo = try #require(freshGem.availableModelCatalog.first(where: { $0.id == "gemini-live-duplex-1" }))
        #expect(duplexInfo.family == "Gemini Live")
        #expect(duplexInfo.supportsSystem1)
        #expect(duplexInfo.supportsSystem2)
        #expect(duplexInfo.supportsVision)
        #expect(duplexInfo.supportsVoice)
        #expect(duplexInfo.inputModalities.contains("audio"))
        #expect(duplexInfo.inputModalities.contains("video"))
        #expect(duplexInfo.outputModalities.contains("audio"))

        // 2. Existing legacy google-gemini profile gets gemini-live-duplex-1 prepended cleanly without clobbering user choice
        let legacyJSON = Data(#"""
        [
          {
            "id": "google-gemini",
            "name": "Google Gemini",
            "subtitle": "API Key",
            "kind": "google_gemini",
            "category": "api_key",
            "protocol": "openai_chat",
            "role": "both",
            "base_url": "https://generativelanguage.googleapis.com/v1beta/openai",
            "default_model": "gemini-2.5-pro",
            "system1_model": "gemini-2.5-flash",
            "voice_model": "gemini-2.5-flash-preview-tts",
            "available_models": ["gemini-2.5-pro", "gemini-2.5-flash"],
            "available_model_catalog": [
              {"id": "gemini-2.5-pro", "display_name": "Gemini 2.5 Pro", "family": "Gemini", "capabilities": ["system2", "vision"]}
            ],
            "auth_method": "api_key",
            "timeout_ms": 15000,
            "enabled": true
          }
        ]
        """#.utf8)
        let migURL = tempDir.appendingPathComponent("migrated-providers.json")
        try legacyJSON.write(to: migURL)
        let migratedPM = ProviderManager(fileURL: migURL, secretStore: InMemorySecretStore())
        let migratedGem = try #require(migratedPM.profile(id: "google-gemini"))
        #expect(migratedGem.availableModels.contains("gemini-live-duplex-1"))
        #expect(migratedGem.availableModelCatalog.contains(where: { $0.id == "gemini-live-duplex-1" && $0.family == "Gemini Live" }))
        #expect(migratedGem.defaultModel == "gemini-2.5-pro")

        // 3. Google AI Studio /v1beta/models discovery parsing
        let apiPayload = Data(#"""
        {
          "models": [
            {
              "name": "models/gemini-live-duplex-1",
              "displayName": "Gemini Live Duplex 1",
              "description": "Full-duplex audio-visual model with async tools",
              "supportedGenerationMethods": ["bidiGenerateContent", "liveInteractions"]
            },
            {
              "name": "models/gemini-live-1",
              "displayName": "Gemini Live 1",
              "supportedGenerationMethods": ["bidiGenerateContent"]
            }
          ]
        }
        """#.utf8)
        let parsed = ProviderManager.parseRichModelsPayload(from: apiPayload)
        #expect(parsed.map(\.id) == ["gemini-live-duplex-1", "gemini-live-1"])
        #expect(parsed[0].family == "Gemini Live")
        #expect(parsed[0].supportsSystem1 && parsed[0].supportsSystem2 && parsed[0].supportsVision && parsed[0].supportsVoice)
    }

    @Test("GeminiLiveDuplexClient builds compliant Live Interactions payloads and parses duplex & bidi events")
    func clientPayloadAndEventParsing() throws {
        // Endpoint URL check
        let wsURL = GeminiLiveDuplexClient.liveInteractionsWebSocketURL(apiKey: "test-key")
        #expect(wsURL.absoluteString.contains("/v1beta/interactions/live"))
        #expect(wsURL.absoluteString.contains("key=test-key"))

        // Setup payload must set store: false and support resumeInteractionId
        let initData = GeminiLiveDuplexClient.makeInitPayload(
            model: "gemini-live-duplex-1",
            systemInstruction: "Be concise.",
            voiceName: "Puck",
            resumeInteractionId: "ix_prev_123",
            responseModalities: ["AUDIO", "TEXT"]
        )
        let initJSON = try #require(try JSONSerialization.jsonObject(with: initData) as? [String: Any])
        let setup = try #require(initJSON["setup"] as? [String: Any])
        #expect(setup["model"] as? String == "models/gemini-live-duplex-1")
        #expect(setup["store"] as? Bool == false)
        #expect(setup["interaction_id"] as? String == "ix_prev_123")

        // 16 kHz PCM & 1 FPS JPEG realtime frames
        let audioData = GeminiLiveDuplexClient.makeRealtimeAudioPayload(pcm16kData: Data([0x01, 0x02]))
        let audioJSON = try #require(try JSONSerialization.jsonObject(with: audioData) as? [String: Any])
        let rtAudio = try #require((audioJSON["realtime_input"] as? [String: Any])?["media_chunks"] as? [[String: Any]])
        #expect(rtAudio.first?["mime_type"] as? String == "audio/pcm;rate=16000")

        let imgData = GeminiLiveDuplexClient.makeRealtimeImagePayload(jpegData: Data([0xFF, 0xD8]))
        let imgJSON = try #require(try JSONSerialization.jsonObject(with: imgData) as? [String: Any])
        let rtImg = try #require((imgJSON["realtime_input"] as? [String: Any])?["media_chunks"] as? [[String: Any]])
        #expect(rtImg.first?["mime_type"] as? String == "image/jpeg")

        // Server events: Live Interactions format
        let transcriptEvt = GeminiLiveDuplexClient.parseServerEvent(from: Data(#"{"type":"output.transcript.delta","transcript_id":"t1","text":"Joining Zoom"}"#.utf8))
        #expect(transcriptEvt == .transcriptDelta(id: "t1", text: "Joining Zoom"))

        let fnEvt = GeminiLiveDuplexClient.parseServerEvent(from: Data(#"{"type":"step.function_call","call_id":"call_42","name":"calendar.join_next_meeting","arguments":{"confirm":true}}"#.utf8))
        #expect(fnEvt == .functionCall(callId: "call_42", name: "calendar.join_next_meeting", arguments: ["confirm": .bool(true)]))

        let reconnectEvt = GeminiLiveDuplexClient.parseServerEvent(from: Data(#"{"type":"interaction.requires_reconnection","interaction":{"id":"ix_999"}}"#.utf8))
        #expect(reconnectEvt == .requiresReconnection(interactionId: "ix_999"))

        // Server events: BidiGenerateContent fallback format
        let bidiAudio = Data([0xAA, 0xBB]).base64EncodedString()
        let bidiEvt = GeminiLiveDuplexClient.parseServerEvent(from: Data("{\"serverContent\":{\"modelTurn\":{\"parts\":[{\"inlineData\":{\"mimeType\":\"audio/pcm;rate=24000\",\"data\":\"\(bidiAudio)\"}}]}}}".utf8))
        #expect(bidiEvt == .audioChunk(pcm24k: Data([0xAA, 0xBB])))
    }

    @Test("GeminiLiveDuplexSession gates stale function_result payloads after user barge-in")
    func staleFunctionResultGatingOnBargeIn() async throws {
        let session = GeminiLiveDuplexSession(model: "gemini-live-duplex-1")
        let gen1 = session.currentGenerationToken()
        #expect(session.canSendFunctionResult(forGeneration: gen1) == true)

        // Simulate user interrupting mid-tool-execution
        let gen2 = session.markUserBargeInOrCancel()
        #expect(gen2 != gen1)
        #expect(session.canSendFunctionResult(forGeneration: gen1) == false)
        #expect(session.canSendFunctionResult(forGeneration: gen2) == true)

        // Sending the stale gen1 tool result must be dropped cleanly without throwing or transmitting
        let sent = try await session.sendFunctionResult(callId: "call_old", result: ["ok": true], forGeneration: gen1)
        #expect(sent == false)
    }
}
