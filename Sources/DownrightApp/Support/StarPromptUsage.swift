import Foundation

struct StarPromptUsage: Codable, Equatable {
    static let requiredOpens = 5
    static let requiredForegroundSeconds: TimeInterval = 10 * 60
    /// Updates can ship days apart. Asking after each one would be nagging.
    static let minimumSecondsBetweenAsks: TimeInterval = 14 * 24 * 60 * 60

    enum OpenOrigin {
        case user, restoration, tour, externalLink
    }

    private(set) var documentOpens = 0
    private(set) var foregroundSeconds: TimeInterval = 0
    private(set) var hasBeenOffered = false
    private(set) var hasOpenedRepository = false
    private(set) var awaitsUpdateAsk = false
    private(set) var lastAsked: Date?

    var isEligible: Bool {
        !hasBeenOffered && documentOpens >= Self.requiredOpens
            && foregroundSeconds >= Self.requiredForegroundSeconds
    }

    init() {}

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        documentOpens = min(Self.requiredOpens, max(0,
            try values.decodeIfPresent(Int.self, forKey: .documentOpens) ?? 0
        ))
        let seconds = try values.decodeIfPresent(TimeInterval.self, forKey: .foregroundSeconds) ?? 0
        foregroundSeconds = seconds.isFinite ? min(Self.requiredForegroundSeconds, max(0, seconds)) : 0
        hasBeenOffered = try values.decodeIfPresent(Bool.self, forKey: .hasBeenOffered) ?? false
        hasOpenedRepository = try values.decodeIfPresent(Bool.self, forKey: .hasOpenedRepository) ?? false
        awaitsUpdateAsk = try values.decodeIfPresent(Bool.self, forKey: .awaitsUpdateAsk) ?? false
        lastAsked = try values.decodeIfPresent(Date.self, forKey: .lastAsked)
    }

    mutating func recordOpen(origin: OpenOrigin) {
        guard !hasBeenOffered, origin == .user else { return }
        documentOpens = min(Self.requiredOpens, documentOpens + 1)
    }

    mutating func recordForegroundTime(_ seconds: TimeInterval) {
        guard !hasBeenOffered, seconds.isFinite, seconds > 0 else { return }
        foregroundSeconds = min(Self.requiredForegroundSeconds, foregroundSeconds + seconds)
    }

    mutating func recordUpdate(at now: Date) {
        let elapsed = lastAsked.map { now.timeIntervalSince($0) }
        // A clock set back must not silence the ask until it catches up.
        let isDue = elapsed.map { $0 < 0 || $0 >= Self.minimumSecondsBetweenAsks } ?? true
        awaitsUpdateAsk = !hasOpenedRepository && isDue
    }

    /// Either ask uses up the one-time offer.
    mutating func recordAsk(at now: Date) {
        hasBeenOffered = true
        awaitsUpdateAsk = false
        lastAsked = now
    }

    mutating func recordRepositoryOpened() {
        hasBeenOffered = true
        hasOpenedRepository = true
        awaitsUpdateAsk = false
    }
}

struct StarPromptReadingClock {
    /// One five-second sample plus timer tolerance. Event-tracking loops can
    /// suspend the timer for minutes; a longer gap earns at most one sample.
    static let maximumSampleSeconds: TimeInterval = 6
    private var previous: (time: TimeInterval, isReading: Bool)?

    mutating func sample(at time: TimeInterval, isReading: Bool) -> TimeInterval {
        defer { previous = (time, isReading) }
        guard let previous, previous.isReading, isReading else { return 0 }
        return min(Self.maximumSampleSeconds, max(0, time - previous.time))
    }
}
