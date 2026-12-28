import Testing

/// Settings exported under the product's old `NOTCHBRAIN_*` names keep working.
struct MacBrainEnvironmentTests {
    @Test
    func legacyVariableIsReadUnderTheNewName() {
        let environment = MacBrainEnvironment.resolved([
            "NOTCHBRAIN_LIVE_OLLAMA": "1",
            "NOTCHBRAIN_EVAL_DATA_DIR": "/tmp/snapshot",
            "PATH": "/usr/bin",
        ])
        #expect(environment["MACBRAIN_LIVE_OLLAMA"] == "1")
        #expect(environment["MACBRAIN_EVAL_DATA_DIR"] == "/tmp/snapshot")
        #expect(environment["PATH"] == "/usr/bin")
    }

    @Test
    func newNameWinsOverTheLegacyName() {
        let environment = MacBrainEnvironment.resolved([
            "MACBRAIN_LIVE_CHAT_MODEL": "new-model",
            "NOTCHBRAIN_LIVE_CHAT_MODEL": "old-model",
        ])
        #expect(environment["MACBRAIN_LIVE_CHAT_MODEL"] == "new-model")
    }

    @Test
    func evalPreparationAcceptsTheLegacyNames() throws {
        let legacy = try EvalPreparationOptions.parse(environment: [
            "NOTCHBRAIN_EVAL_PREPARE": "rechunk",
            "NOTCHBRAIN_EVAL_PREPARED_CACHE": "1",
        ])
        #expect(legacy.steps == [.rechunk])
        #expect(legacy.usesCache)

        let mixed = try EvalPreparationOptions.parse(environment: [
            "MACBRAIN_EVAL_PREPARE": "embed",
            "NOTCHBRAIN_EVAL_PREPARE": "rechunk",
        ])
        #expect(mixed.steps == [.embed])
    }
}
