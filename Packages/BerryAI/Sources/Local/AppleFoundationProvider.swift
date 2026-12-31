import Foundation

// The framework came with the SDK of macOS 26. The package also builds with
// older ones, where the model counts as unavailable.
#if canImport(FoundationModels)
import FoundationModels
#endif

public struct AppleFoundationProvider: LocalCompletionProvider {
    public init() {}

    public static func isAvailable() -> Bool {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, iOS 26.0, *) {
            if case .available = SystemLanguageModel.default.availability { return true }
        }
        #endif
        return false
    }

    /// What keeps the model from running, for a message that says what to do.
    public enum Readiness: Sendable {
        case ready
        /// Apple Intelligence is off in System Settings.
        case turnedOff
        /// Such as while macOS still downloads the model.
        case notReady
        /// Not on this Mac or this version of macOS.
        case unsupported
    }

    public static func readiness() -> Readiness {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, iOS 26.0, *) {
            switch SystemLanguageModel.default.availability {
            case .available: return .ready
            case .unavailable(.appleIntelligenceNotEnabled): return .turnedOff
            case .unavailable(.deviceNotEligible): return .unsupported
            default: return .notReady
            }
        }
        #endif
        return .unsupported
    }

    public func stream(_ request: LocalRequest, runTool: @escaping LocalToolRunner) -> AsyncThrowingStream<LocalPiece, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                #if canImport(FoundationModels)
                if #available(macOS 26.0, iOS 26.0, *) {
                    do {
                        try await Self.answer(request, runTool: { name, arguments in
                            continuation.yield(.toolCall)
                            return try await runTool(name, arguments)
                        }) { continuation.yield(.text($0)) }
                        continuation.finish()
                    } catch {
                        continuation.finish(throwing: Self.failure(for: error))
                    }
                    return
                }
                #endif
                continuation.finish(throwing: LocalModelFailure.unavailable)
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

#if canImport(FoundationModels)
@available(macOS 26.0, iOS 26.0, *)
extension AppleFoundationProvider {
    /// A tool of the app. Its arguments are described while the app runs, so
    /// they arrive as `GeneratedContent` and not as a type of their own.
    private struct AppTool: Tool {
        let name: String
        let description: String
        let parameters: GenerationSchema
        let run: LocalToolRunner

        func call(arguments: GeneratedContent) async throws -> String {
            try await run(name, arguments.jsonString)
        }
    }

    private static func answer(
        _ request: LocalRequest, runTool: @escaping LocalToolRunner, onText: (String) -> Void
    ) async throws {
        let tools = try request.tools.map {
            AppTool(name: $0.name, description: $0.description, parameters: try parameters(of: $0), run: runTool)
        }
        let session = LanguageModelSession(tools: tools, instructions: request.instructions)
        // The likeliest answer each time, which calls tools more reliably. The
        // limit ends an answer that repeats itself.
        var options = GenerationOptions(maximumResponseTokens: 800)
        #if compiler(>=6.4)
        options.samplingMode = .greedy
        #else
        // The name in the SDK before Xcode 27.
        options.sampling = .greedy
        #endif
        var last = ""
        // A snapshot has the whole text so far. It starts anew when the model
        // goes on writing after a tool.
        for try await snapshot in session.streamResponse(to: request.prompt, options: options) {
            let whole = snapshot.content
            if whole.hasPrefix(last) {
                onText(String(whole.dropFirst(last.count)))
            } else {
                onText("\n\n" + whole)
            }
            last = whole
        }
    }

    // MARK: - Arguments of a tool

    static func parameters(of tool: AIToolSpec) throws -> GenerationSchema {
        let schema = (try? JSONSerialization.jsonObject(with: Data(tool.parametersJSON.utf8))) as? [String: Any]
        let properties = schema?["properties"] as? [String: [String: Any]] ?? [:]
        let required = Set(schema?["required"] as? [String] ?? [])
        return try GenerationSchema(root: DynamicGenerationSchema(
            name: tool.name,
            properties: properties.sorted { $0.key < $1.key }.map { name, value in
                DynamicGenerationSchema.Property(
                    name: name, description: value["description"] as? String,
                    schema: argument(value, name: "\(tool.name)_\(name)"), isOptional: !required.contains(name)
                )
            }
        ), dependencies: [])
    }

    private static func argument(_ schema: [String: Any], name: String) -> DynamicGenerationSchema {
        if let choices = schema["enum"] as? [String] { return DynamicGenerationSchema(name: name, anyOf: choices) }
        switch schema["type"] as? String {
        case "integer": return DynamicGenerationSchema(type: Int.self)
        case "number": return DynamicGenerationSchema(type: Double.self)
        case "boolean": return DynamicGenerationSchema(type: Bool.self)
        case "array":
            return DynamicGenerationSchema(arrayOf: argument(schema["items"] as? [String: Any] ?? [:], name: name + "_item"))
        default: return DynamicGenerationSchema(type: String.self)
        }
    }

    // MARK: - Errors

    static func failure(for error: any Error) -> any Error {
        if let error = error as? LanguageModelSession.ToolCallError { return failure(for: error.underlyingError) }
        return reason(of: error) ?? error
    }

    /// An app built with the SDK of macOS 27 gets `LanguageModelError` there,
    /// and `GenerationError` on macOS 26.
    private static func reason(of error: any Error) -> LocalModelFailure? {
        #if compiler(>=6.4)
        if #available(macOS 27.0, iOS 27.0, *), let error = error as? LanguageModelError {
            switch error {
            case .contextSizeExceeded: return .tooLong
            case .guardrailViolation, .refusal: return .declined
            case .unsupportedLanguageOrLocale: return .language
            default: return nil
            }
        }
        #endif
        // With tools, macOS 27.3 throws an error of a type that is not public,
        // here for more tokens than the model holds.
        let system = error as NSError
        if system.domain == "com.apple.GenerativeFunctionsFoundation.GenerativeError", system.code == 4_050_000 { return .tooLong }
        switch error as? LanguageModelSession.GenerationError {
        case .exceededContextWindowSize: return .tooLong
        case .guardrailViolation, .refusal: return .declined
        case .unsupportedLanguageOrLocale: return .language
        default: return nil
        }
    }
}
#endif
