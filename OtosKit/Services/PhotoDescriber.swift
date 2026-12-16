import CoreGraphics
import Foundation
import FoundationModels

/// Photo describer guide (ADR 0053)
///
/// The one call to Apple's on-device language model (`SystemLanguageModel.default`, Foundation
/// Models) that writes a still's description: the photo's own instructions, then the picture and
/// its facts in one prompt, a typed
/// answer back (`GeneratedPhotoDescription`). Each request is its own session, so no photo's
/// answer is read with another's in context. An answer has a token limit, and one that reaches
/// it never ended: it is asked for once more in other words (`outcome`). The model runs on the
/// Mac, offline, and costs the user nothing; Private Cloud Compute is not used.
///
/// What a request comes to is classified by the framework's typed errors, never by their text:
/// the model's guardrails or a refusal are a verdict on these facts (`declined`). A request that
/// fails is classified by whom it is about (`Failure`): only an error the framework attributes
/// to this request — its context too large, its answer undecodable, its time run out — is about
/// the photo; a rate limit or a concurrent request is the model being busy; a state the
/// framework names — Apple Intelligence off, the Mac not eligible, the model not downloaded, a
/// capability it lacks — is the model, which can answer no request now; and an error no public
/// case names is a failure in its service, which says by itself neither. The service failed
/// every request on a test Mac whose asset lock could not be taken (`ModelManagerError` 1026),
/// and one request in about 600 on a test Mac whose Neural Engine aborted it
/// (`ModelManagerError` 1001), the next answering; so the writer reads one such failure as the
/// photo's and two in a row as the model's.
nonisolated enum PhotoDescriber {
    /// What the model wrote.
    enum Outcome: Equatable, Sendable {
        case written(String)
        /// The model declined to describe this photo with these facts.
        case declined
    }

    /// No request can be made: the model is not available on this Mac now, for `availability`.
    struct ModelUnavailable: Error, Sendable {
        let availability: PhotoDescriptionAvailability
    }

    /// How the model chooses its words.
    enum Wording: String, Sendable {
        /// Greedy: the most likely words, the same answer for the same photo and facts, and no
        /// sampled embellishment.
        case likeliest
        /// Sampled with a fixed seed: other words than the likeliest, and still the same answer
        /// for the same photo and facts.
        case varied

        var sampling: GenerationOptions.SamplingMode {
            switch self {
            case .likeliest: .greedy
            case .varied: .random(probabilityThreshold: 0.9, seed: 1)
            }
        }
    }

    /// One answer, and the tokens the model wrote for it.
    struct Answer: Equatable, Sendable {
        let text: String
        let tokens: Int

        /// The model was stopped at the limit. The framework returns such an answer as if it
        /// were whole, so its token count is the only thing that says so.
        var neverEnded: Bool {
            tokens >= maximumAnswerTokens
        }
    }

    /// The most tokens an answer may take. The longest of 49,192 stored descriptions is 356
    /// characters, and one of 131 took 43 tokens. Without a limit, an answer whose likeliest next words are the ones it
    /// just wrote repeats them until the model's context is full, 80 to 110 s against 3 s, and
    /// does so again each time it is asked
    /// (`docs/research/2026-12-16-descriptions-that-never-end.md`).
    static let maximumAnswerTokens = 256

    /// What `ask` comes to: its likeliest answer, or, when that never ended, one varied answer.
    /// A photo neither ends for is declined, so it is not asked again until its facts change.
    static func outcome(asking ask: (Wording) async throws -> Answer) async throws -> Outcome {
        for wording in [Wording.likeliest, .varied] {
            let answer = try await ask(wording)
            guard !answer.neverEnded else {
                OtosLog.metadata.noticeOperation("description", phase: "neverEnded", fields: [
                    "wording": wording.rawValue, "tokens": "\(answer.tokens)",
                ])
                continue
            }
            let text = answer.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? .declined : .written(text)
        }
        return .declined
    }

    /// Describes `image` with `prompt` through the system model.
    static func live(_ image: CGImage, _ prompt: PhotoDescriptionPrompt) async throws -> Outcome {
        let model = SystemLanguageModel.default
        if case let .unavailable(reason) = model.availability {
            throw ModelUnavailable(availability: availability(reason))
        }
        do {
            return try await outcome { wording in
                // A session each: an answer that never ended is not in the second one's context.
                let session = LanguageModelSession(model: model, instructions: prompt.instructions)
                let response = try await session.respond(
                    generating: GeneratedPhotoDescription.self,
                    options: GenerationOptions(sampling: wording.sampling, maximumResponseTokens: maximumAnswerTokens)
                ) {
                    prompt.facts
                    Attachment(image)
                }
                return Answer(text: response.content.description, tokens: response.usage.output.totalTokenCount)
            }
        } catch let error as LanguageModelSession.GenerationError {
            switch error {
            case .guardrailViolation, .refusal:
                return .declined
            case .assetsUnavailable:
                throw ModelUnavailable(availability: .notReady)
            default:
                throw error
            }
        } catch let error as LanguageModelError {
            switch error {
            case .guardrailViolation, .refusal:
                return .declined
            default:
                throw error
            }
        }
    }

    /// Whom a failed request is about, read from the framework's typed errors.
    enum Failure: Equatable, Sendable {
        /// The request failed over this photo and its facts: another photo may be answered.
        case photo
        /// The model can answer no request now: not available, or lacking a capability every
        /// request needs.
        case model
        /// The model's service failed the request with an error no public case names: one
        /// request aborted, or a service that fails every request, which only the next
        /// request tells apart.
        case service
        /// The model is rate-limited or answering another request.
        case busy

        init(_ error: any Error) {
            if error is ModelUnavailable {
                self = .model
            } else if let error = error as? LanguageModelSession.GenerationError {
                switch error {
                case .rateLimited, .concurrentRequests: self = .busy
                case .exceededContextWindowSize, .decodingFailure, .guardrailViolation, .refusal: self = .photo
                case .assetsUnavailable, .unsupportedGuide, .unsupportedLanguageOrLocale: self = .model
                @unknown default: self = .service
                }
            } else if let error = error as? LanguageModelError {
                switch error {
                case .rateLimited: self = .busy
                case .contextSizeExceeded, .timeout, .guardrailViolation, .refusal: self = .photo
                case .unsupportedCapability, .unsupportedTranscriptContent, .unsupportedGenerationGuide,
                     .unsupportedLanguageOrLocale: self = .model
                @unknown default: self = .service
                }
            } else {
                // No public case names it: the framework attributes it neither to the request
                // nor to a state of the model.
                self = .service
            }
        }
    }

    /// The domain and code of `error` and of each error under it, outermost first
    /// (`FoundationModels.LanguageModelError:-1,ModelManagerServices.ModelManagerError:1026`):
    /// what a failure's log line names it by.
    static func causes(of error: any Error) -> String {
        var causes: [String] = []
        var pending: [NSError] = [error as NSError]
        while !pending.isEmpty {
            let next = pending.removeFirst()
            causes.append("\(next.domain):\(next.code)")
            pending += next.underlyingErrors.map { $0 as NSError }
        }
        return causes.joined(separator: ",")
    }

    /// Whether the system model can take a request now, as the Info pane says it.
    static var liveAvailability: PhotoDescriptionAvailability {
        switch SystemLanguageModel.default.availability {
        case .available: .available
        case let .unavailable(reason): availability(reason)
        }
    }

    /// What an unavailable reason means for a request, as the Info pane and the Activity surface say it.
    static func availability(_ reason: SystemLanguageModel.Availability.UnavailableReason) -> PhotoDescriptionAvailability {
        switch reason {
        case .appleIntelligenceNotEnabled: .appleIntelligenceOff
        case .deviceNotEligible: .notEligible
        default: .notReady
        }
    }

    /// What stops every request after a failure that is the model's (`Failure.model`, or
    /// `Failure.service` twice in a row): the availability the framework reported, or, for a
    /// model that says it is available, a service that failed the request.
    static func unavailability(of error: any Error) -> OwnerTrouble.Cause {
        switch (error as? ModelUnavailable)?.availability {
        case .appleIntelligenceOff: .appleIntelligenceOff
        case .notEligible: .appleIntelligenceUnsupported
        case .notReady: .appleIntelligenceNotReady
        case .available, nil: .appleIntelligenceNotResponding
        }
    }
}

/// Whether descriptions can be written on this Mac: what the Info pane says for a still still
/// owed one.
nonisolated enum PhotoDescriptionAvailability: Equatable, Sendable {
    case available
    /// Apple Intelligence is turned off in System Settings.
    case appleIntelligenceOff
    /// This Mac cannot run Apple Intelligence.
    case notEligible
    /// The model is still downloading or the system is not ready.
    case notReady
}

/// The model's typed answer for one photo.
@Generable
nonisolated struct GeneratedPhotoDescription {
    @Guide(description: "One short, plain, matter-of-fact sentence saying what the photo shows.")
    var description: String
}

/// Writes a still's description: the live model in the app, a fake in tests.
typealias PhotoDescribing = @Sendable (CGImage, PhotoDescriptionPrompt) async throws -> PhotoDescriber.Outcome
