import AppKit
import CryptoKit
import Foundation
import Network

enum ReleaseFeedProbeResult: Equatable {
    case unchanged
    case changed(validator: String?)
    case unreachable
}

@MainActor
protocol ReleaseFeedProbe: AnyObject {
    func probe(feed: URL, validator: String?) async -> ReleaseFeedProbeResult
}


struct ReleaseWatchPolicy: Equatable {
    static let activeInterval: TimeInterval = 90
    static let backgroundInterval: TimeInterval = 15 * 60
    static let minimumSpacing: TimeInterval = 20

    var isAppActive = false
    var isLowPower = false
    var hasNetwork = true

    var interval: TimeInterval? {
        guard hasNetwork else { return nil }
        if isLowPower { return isAppActive ? Self.backgroundInterval : nil }
        return isAppActive ? Self.activeInterval : Self.backgroundInterval
    }
}


@MainActor
final class ReleaseWatch {
    private enum ProbeReason {
        case scheduled
        case event
    }

    var onFeedChanged: (() -> Void)?

    private(set) var completedProbeCount = 0
    private(set) var lastResult: ReleaseFeedProbeResult?
    private(set) var hasBaseline = false

    private let feed: URL
    private let prober: any ReleaseFeedProbe
    private(set) var policy = ReleaseWatchPolicy()

    private var isRunning = false
    private var isProbing = false
    private var validator: String?
    private var lastProbeDate: Date?
    private var pending: DispatchWorkItem?
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    private var pathMonitor: NWPathMonitor?

    init(feed: URL, prober: (any ReleaseFeedProbe)? = nil) {
        self.feed = feed
        self.prober = prober ?? ReleaseFeedURLProbe()
    }

    deinit {
        pending?.cancel()
        pathMonitor?.cancel()
        for (center, observer) in observers { center.removeObserver(observer) }
    }


    func start(observingSystemEvents: Bool = true) {
        guard !isRunning else { return }
        isRunning = true
        policy.isAppActive = NSApp?.isActive ?? false
        policy.isLowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        if observingSystemEvents { observeSystemEvents() }
        probe(reason: .event)
    }

    func stop() {
        isRunning = false
        pending?.cancel()
        pending = nil
        pathMonitor?.cancel()
        pathMonitor = nil
        for (center, observer) in observers { center.removeObserver(observer) }
        observers = []
    }


    func applicationDidChangeActivation(isActive: Bool) {
        guard policy.isAppActive != isActive else { return }
        policy.isAppActive = isActive
        if isActive { probe(reason: .event) } else { scheduleNext() }
    }

    func systemDidWake() {
        probe(reason: .event)
    }

    func powerStateDidChange(isLowPower: Bool) {
        guard policy.isLowPower != isLowPower else { return }
        policy.isLowPower = isLowPower
        scheduleNext()
    }

    func networkAvailabilityDidChange(hasNetwork: Bool) {
        guard policy.hasNetwork != hasNetwork else { return }
        policy.hasNetwork = hasNetwork
        if hasNetwork { probe(reason: .event) } else { scheduleNext() }
    }

    func probeNow() {
        lastProbeDate = nil
        probe(reason: .event)
    }


    private func scheduleNext() {
        pending?.cancel()
        pending = nil
        guard isRunning, let interval = policy.interval else { return }
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.probe(reason: .scheduled) }
        }
        pending = work
        DispatchQueue.main.asyncAfter(deadline: .now() + interval, execute: work)
    }

    private func probe(reason: ProbeReason) {
        guard isRunning, policy.interval != nil, !isProbing else { return }
        if reason == .event, let last = lastProbeDate,
           Date().timeIntervalSince(last) < ReleaseWatchPolicy.minimumSpacing {
            if pending == nil { scheduleNext() }
            return
        }
        isProbing = true
        lastProbeDate = Date()
        pending?.cancel()
        pending = nil
        let feed = self.feed
        let validator = self.validator
        let prober = self.prober
        Task { @MainActor [weak self] in
            let result = await prober.probe(feed: feed, validator: validator)
            self?.probeDidFinish(result)
        }
    }

    private func probeDidFinish(_ result: ReleaseFeedProbeResult) {
        isProbing = false
        completedProbeCount += 1
        lastResult = result
        if case .changed(let newValidator) = result {
            validator = newValidator
            if hasBaseline {
                onFeedChanged?()
            } else {
                hasBaseline = true
            }
        }
        scheduleNext()
    }


    private func observeSystemEvents() {
        let center = NotificationCenter.default
        observers.append((center, center.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.applicationDidChangeActivation(isActive: true) }
        }))
        observers.append((center, center.addObserver(
            forName: NSApplication.didResignActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.applicationDidChangeActivation(isActive: false) }
        }))
        observers.append((center, center.addObserver(
            forName: Notification.Name.NSProcessInfoPowerStateDidChange, object: nil, queue: .main
        ) { [weak self] _ in
            let low = ProcessInfo.processInfo.isLowPowerModeEnabled
            MainActor.assumeIsolated { self?.powerStateDidChange(isLowPower: low) }
        }))
        let workspace = NSWorkspace.shared.notificationCenter
        observers.append((workspace, workspace.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.systemDidWake() }
        }))

        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { [weak self] path in
            let satisfied = path.status == .satisfied
            Task { @MainActor [weak self] in
                self?.networkAvailabilityDidChange(hasNetwork: satisfied)
            }
        }
        monitor.start(queue: .main)
        pathMonitor = monitor
    }
}


final class ReleaseFeedURLProbe: ReleaseFeedProbe {
    private static let maximumBodyBytes = 4 * 1024 * 1024

    private let session: URLSession

    init(session: URLSession = URLSession(configuration: ReleaseFeedURLProbe.makeConfiguration())) {
        self.session = session
    }

    nonisolated private static func makeConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.timeoutIntervalForRequest = 15
        configuration.waitsForConnectivity = false
        return configuration
    }

    func probe(feed: URL, validator: String?) async -> ReleaseFeedProbeResult {
        var request = URLRequest(url: feed)
        request.httpMethod = "GET"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        if let validator, validator.hasPrefix(Self.etagPrefix) {
            request.setValue(
                String(validator.dropFirst(Self.etagPrefix.count)),
                forHTTPHeaderField: "If-None-Match"
            )
        } else if let validator, validator.hasPrefix(Self.lastModifiedPrefix) {
            request.setValue(
                String(validator.dropFirst(Self.lastModifiedPrefix.count)),
                forHTTPHeaderField: "If-Modified-Since"
            )
        }
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse
        else {
            return .unreachable
        }
        if http.statusCode == 304 { return .unchanged }
        guard (200..<300).contains(http.statusCode) else { return .unreachable }
        guard data.count <= Self.maximumBodyBytes else { return .unreachable }

        let fresh = Self.validator(for: http, body: data)
        return fresh == validator ? .unchanged : .changed(validator: fresh)
    }

    private static let etagPrefix = "etag:"
    private static let lastModifiedPrefix = "lastModified:"

    private static func validator(for response: HTTPURLResponse, body: Data) -> String {
        if let etag = response.value(forHTTPHeaderField: "ETag"), !etag.isEmpty {
            return etagPrefix + etag
        }
        if let lastModified = response.value(forHTTPHeaderField: "Last-Modified"),
           !lastModified.isEmpty {
            return lastModifiedPrefix + lastModified
        }
        let digest = SHA256.hash(data: body)
        return "sha256:" + digest.map { String(format: "%02x", $0) }.joined()
    }
}
