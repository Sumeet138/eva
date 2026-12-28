import EvaCore
import EvaProviders
import Foundation

// `eva set-api-key` and `eva test-api` save and check an Anthropic API key.

/// Asks for an Anthropic API key without showing it and saves it in Eva's config file.
func setApiKey() {
    var buffer = [CChar](repeating: 0, count: 512)
    let prompt = "Paste your Anthropic API key (it stays hidden), then press Return: "
    guard readpassphrase(prompt, &buffer, buffer.count, RPP_ECHO_OFF) != nil else {
        print("Could not read from this terminal. Run this command in the Terminal app.")
        exit(1)
    }
    let key = String(cString: buffer).trimmingCharacters(in: .whitespacesAndNewlines)
    guard !key.isEmpty else {
        print("No key entered. Nothing was changed.")
        return
    }
    var config = AppConfig.load()
    config.byok.anthropicApiKey = key
    do {
        try config.save()
        // The file now holds a secret, so only this user may read it.
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: AppConfig.configPath().path)
        print("Saved to \(AppConfig.configPath().path). Run `eva test-api` to check it.")
    } catch {
        print("Could not save the key: \(error.localizedDescription)")
        exit(1)
    }
}

/// Checks the saved Anthropic key: lists models, then asks the model for a one-word reply.
func testApi() async {
    let config = AppConfig.load()
    let model = "claude-haiku-5-5"
    do {
        let connection = try await testByokConnection(.anthropicByok, byok: config.byok, model: model)
        print("Connection: \(connection)")
        let request = TurnRequest(
            systemPrompt: "You are a connection test.", prompt: "Reply with the single word: ready",
            model: model, effort: .low, newSession: true
        )
        let reply = try await runByokTurn(.anthropicByok, byok: config.byok, req: request)
        print("Model \(model) replied \"\(reply.rawText.trimmed())\" in \(reply.elapsedMs) ms")
    } catch {
        print("Failed: \(error.localizedDescription)")
        exit(1)
    }
}
