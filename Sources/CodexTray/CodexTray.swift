import AppKit
import Darwin
import Foundation

private let codexHome: URL = {
    let home = FileManager.default.homeDirectoryForCurrentUser
    if let path = ProcessInfo.processInfo.environment["CODEX_HOME"], !path.isEmpty {
        return URL(fileURLWithPath: path, relativeTo: home).standardizedFileURL
    }
    return home.appendingPathComponent(".codex", isDirectory: true)
}()

private struct RateLimitWindow: Equatable {
    let usedPercent: Int
    let remainingPercent: Int
    let resetDate: Date
}

private struct DailyUsage: Equatable {
    let day: Date
    let officialSpentPercent: Int
    let displaySpentPercent: Double?
    let spentTokens: Int
}

private struct RateLimitSnapshot: Equatable {
    let shortWindow: RateLimitWindow?
    let weeklyWindow: RateLimitWindow?
    let todayUsage: DailyUsage?
}

private struct SessionEvent: Decodable {
    let timestamp: String?
    let payload: Payload?

    struct Payload: Decodable {
        let type: String?
        let rateLimits: RateLimits?
        let info: Info?

        enum CodingKeys: String, CodingKey {
            case type
            case rateLimits = "rate_limits"
            case info
        }
    }

    struct RateLimits: Decodable {
        let primary: Primary?
        let secondary: Primary?
    }

    struct Primary: Decodable {
        let usedPercent: Double?
        let resetsAt: Double?

        enum CodingKeys: String, CodingKey {
            case usedPercent = "used_percent"
            case resetsAt = "resets_at"
        }
    }

    struct Info: Decodable {
        let totalTokenUsage: TokenUsage?
        let lastTokenUsage: TokenUsage?

        enum CodingKeys: String, CodingKey {
            case totalTokenUsage = "total_token_usage"
            case lastTokenUsage = "last_token_usage"
        }
    }

    struct TokenUsage: Decodable {
        let totalTokens: Int?

        enum CodingKeys: String, CodingKey {
            case totalTokens = "total_tokens"
        }
    }
}

private struct TodayProgressSample: Equatable {
    let date: Date
    let usedPercent: Double
    let tokenIncrement: Int
}

private enum DateParsers {
    static let dayFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter
    }()

    static func parseISO8601Date(_ value: String) -> Date? {
        let fractionalISO8601 = ISO8601DateFormatter()
        fractionalISO8601.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractionalISO8601.date(from: value) {
            return date
        }

        let standardISO8601 = ISO8601DateFormatter()
        standardISO8601.formatOptions = [.withInternetDateTime]
        return standardISO8601.date(from: value)
    }
}

private enum RateLimitMath {
    static func makeWindow(from raw: SessionEvent.Primary?) -> RateLimitWindow? {
        guard let raw,
              let usedPercent = raw.usedPercent,
              let resetsAt = raw.resetsAt else {
            return nil
        }

        let used = Int(usedPercent.rounded())
        return RateLimitWindow(
            usedPercent: used,
            remainingPercent: max(0, 100 - used),
            resetDate: Date(timeIntervalSince1970: resetsAt)
        )
    }

    static func makeTokenIncrement(info: SessionEvent.Info?, previousTotalTokens: inout Int?) -> Int {
        if let totalTokens = info?.totalTokenUsage?.totalTokens {
            defer { previousTotalTokens = totalTokens }

            guard let previousTotalTokens else {
                return max(0, totalTokens)
            }

            return totalTokens >= previousTotalTokens ? (totalTokens - previousTotalTokens) : totalTokens
        }

        if let lastTokens = info?.lastTokenUsage?.totalTokens {
            return max(0, lastTokens)
        }

        return 0
    }

    static func makeEstimateText(for weeklyWindow: RateLimitWindow?, now: Date = Date()) -> String? {
        guard let weeklyWindow else { return nil }

        let remainingSeconds = max(0, weeklyWindow.resetDate.timeIntervalSince(now))
        let totalMinutes = Int(ceil(remainingSeconds / 60))
        let days = totalMinutes / 1440
        let hours = totalMinutes / 60 % 24
        let minutes = totalMinutes % 60

        let daysForBudget = max(Int(ceil(remainingSeconds / 86400)), 1)
        let perDay = max(0, Int(Double(weeklyWindow.remainingPercent) / Double(daysForBudget)))

        return "\(perDay)%  \(days)d \(hours)h \(minutes)m"
    }

    static func buildTodayUsage(
        from weeklyUsedByDay: [String: (date: Date, usedPercent: Double)],
        tokensByDay: [String: Int],
        todaySamples: [TodayProgressSample]
    ) -> DailyUsage? {
        let ordered = weeklyUsedByDay.values.sorted { $0.date < $1.date }
        guard !ordered.isEmpty else { return nil }

        var result: [DailyUsage] = []
        var previousUsed: Double?

        for entry in ordered {
            let spent: Double
            if let previousUsed {
                spent = entry.usedPercent >= previousUsed ? (entry.usedPercent - previousUsed) : entry.usedPercent
            } else {
                spent = entry.usedPercent
            }

            let dayKey = DateParsers.dayFormatter.string(from: entry.date)
            let officialSpentPercent = max(0, Int(spent.rounded(.down)))

            result.append(
                DailyUsage(
                    day: entry.date,
                    officialSpentPercent: officialSpentPercent,
                    displaySpentPercent: nil,
                    spentTokens: max(0, tokensByDay[dayKey] ?? 0)
                )
            )
            previousUsed = entry.usedPercent
        }

        let todayKey = DateParsers.dayFormatter.string(from: Date())
        guard let todayIndex = result.lastIndex(where: { DateParsers.dayFormatter.string(from: $0.day) == todayKey }) else {
            return nil
        }

        let displaySpentPercent = makeDisplayTodayPercent(
            todayUsage: result[todayIndex],
            previousDayUsedPercent: previousDayUsedPercent(from: ordered, todayKey: todayKey),
            todaySamples: todaySamples
        )

        return DailyUsage(
            day: result[todayIndex].day,
            officialSpentPercent: result[todayIndex].officialSpentPercent,
            displaySpentPercent: displaySpentPercent,
            spentTokens: result[todayIndex].spentTokens
        )
    }

    private static func previousDayUsedPercent(
        from ordered: [(date: Date, usedPercent: Double)],
        todayKey: String
    ) -> Double? {
        let previousDay = ordered.last { DateParsers.dayFormatter.string(from: $0.date) != todayKey }
        return previousDay?.usedPercent
    }

    private static func makeDisplayTodayPercent(
        todayUsage: DailyUsage,
        previousDayUsedPercent: Double?,
        todaySamples: [TodayProgressSample]
    ) -> Double? {
        guard todayUsage.officialSpentPercent > 0 || todayUsage.spentTokens > 0 else {
            return Double(todayUsage.officialSpentPercent)
        }

        let sortedSamples = todaySamples.sorted { $0.date < $1.date }
        guard !sortedSamples.isEmpty else {
            return Double(todayUsage.officialSpentPercent)
        }

        let baselineUsedPercent = previousDayUsedPercent ?? sortedSamples.first!.usedPercent
        var stepTokenBuckets: [Int] = []
        var currentUsedPercent = sortedSamples.first!.usedPercent
        var currentStepTokens = 0

        for sample in sortedSamples {
            if sample.usedPercent > currentUsedPercent {
                if currentStepTokens > 0 {
                    stepTokenBuckets.append(currentStepTokens)
                }

                currentUsedPercent = sample.usedPercent
                currentStepTokens = sample.tokenIncrement
            } else {
                currentStepTokens += sample.tokenIncrement
            }
        }

        let officialTodayPercent = todayUsage.officialSpentPercent
        let currentRawStep = Int(max(0, floor(currentUsedPercent - baselineUsedPercent)))
        guard currentRawStep == officialTodayPercent else {
            return Double(officialTodayPercent)
        }

        guard let previousCompletedStepTokens = stepTokenBuckets.last, previousCompletedStepTokens > 0 else {
            return Double(officialTodayPercent)
        }

        let progress = min(max(Double(currentStepTokens) / Double(previousCompletedStepTokens), 0), 0.9)
        return Double(officialTodayPercent) + progress
    }
}

private enum RefreshReason: String {
    case startup
    case fileSystemEvent = "fs-event"
    case fallbackTimer = "fallback-timer"
    case manual
    case menuOpen = "menu-open"
}

private struct RefreshDiagnostics {
    var reason: RefreshReason
    var indexedFiles = 0
    var trackedFiles = 0
    var parsedFiles = 0
    var bytesRead: UInt64 = 0
    let startedAt = CFAbsoluteTimeGetCurrent()

    mutating func markParsed(bytesRead: UInt64) {
        parsedFiles += 1
        self.bytesRead += bytesRead
    }

    func log() {
        let durationMs = Int((CFAbsoluteTimeGetCurrent() - startedAt) * 1000)
        print(
            "[CodexTray] refresh=\(reason.rawValue) files=\(indexedFiles) tracked=\(trackedFiles) " +
                "parsed=\(parsedFiles) bytes=\(bytesRead) durationMs=\(durationMs)"
        )
    }
}

private struct SessionFileMetadata {
    let url: URL
    let modifiedAt: Date
    let size: UInt64
}

private struct SessionFileAggregate {
    var latestEventDate: Date?
    var latestShortWindow: RateLimitWindow?
    var latestWeeklyWindow: RateLimitWindow?
    var dailyLatestUsedByDay: [String: (date: Date, usedPercent: Double)] = [:]
    var tokensByDay: [String: Int] = [:]
    var todaySamples: [TodayProgressSample] = []
    var previousTotalTokens: Int?
    var lastOffset: UInt64 = 0
    var pendingFragment = Data()

    mutating func reset() {
        self = SessionFileAggregate()
    }
}

private final class DirectoryWatcher {
    private let source: DispatchSourceFileSystemObject
    private let fileDescriptor: Int32

    init?(url: URL, queue: DispatchQueue, onChange: @escaping () -> Void) {
        fileDescriptor = open(url.path, O_EVTONLY)
        guard fileDescriptor >= 0 else {
            return nil
        }

        source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fileDescriptor,
            eventMask: [.write, .delete, .rename, .extend, .attrib],
            queue: queue
        )

        source.setEventHandler(handler: onChange)
        source.setCancelHandler { [fileDescriptor] in
            close(fileDescriptor)
        }
        source.resume()
    }

    deinit {
        source.cancel()
    }
}

private final class RateLimitMonitor: @unchecked Sendable {
    private let sessionsRoot = codexHome.appendingPathComponent("sessions", isDirectory: true)
    private let queue = DispatchQueue(label: "local.codex.tray.monitor", qos: .utility)
    private var refreshTimer: DispatchSourceTimer?
    private var pendingRefresh: DispatchWorkItem?
    private var fileMetadataByPath: [String: SessionFileMetadata] = [:]
    private var fileAggregatesByPath: [String: SessionFileAggregate] = [:]
    private var directoryWatchers: [String: DirectoryWatcher] = [:]
    private var lastDeliveredSnapshot: RateLimitSnapshot?
    private var deliveredAtLeastOnce = false
    private let decoder = JSONDecoder()
    private let maxTrackedFiles = 14
    private let fallbackRefreshInterval: TimeInterval = 300
    private let coldStartReadLimit: UInt64 = 1 * 1024 * 1024
    private let onSnapshot: @MainActor (RateLimitSnapshot?) -> Void

    init(onSnapshot: @escaping @MainActor (RateLimitSnapshot?) -> Void) {
        self.onSnapshot = onSnapshot
    }

    func start() {
        queue.async { [weak self] in
            guard let self else { return }
            self.installFallbackTimerIfNeeded()
            self.scheduleRefresh(reason: .startup, debounce: 0)
        }
    }

    func stop() {
        queue.sync {
            pendingRefresh?.cancel()
            refreshTimer?.cancel()
            refreshTimer = nil
            directoryWatchers.removeAll()
        }
    }

    func scheduleRefresh(reason: RefreshReason, debounce: TimeInterval = 0.35) {
        queue.async { [weak self] in
            guard let self else { return }

            self.pendingRefresh?.cancel()
            let item = DispatchWorkItem { [weak self] in
                self?.refreshOnQueue(reason: reason)
            }
            self.pendingRefresh = item
            self.queue.asyncAfter(deadline: .now() + debounce, execute: item)
        }
    }

    private func installFallbackTimerIfNeeded() {
        guard refreshTimer == nil else { return }

        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + fallbackRefreshInterval, repeating: fallbackRefreshInterval)
        timer.setEventHandler { [weak self] in
            self?.scheduleRefresh(reason: .fallbackTimer, debounce: 0)
        }
        timer.resume()
        refreshTimer = timer
    }

    private func refreshOnQueue(reason: RefreshReason) {
        var diagnostics = RefreshDiagnostics(reason: reason)
        rescanMetadata()
        diagnostics.indexedFiles = fileMetadataByPath.count

        let trackedFiles = fileMetadataByPath.values
            .sorted { $0.modifiedAt > $1.modifiedAt }
            .prefix(maxTrackedFiles)
        diagnostics.trackedFiles = trackedFiles.count

        for metadata in trackedFiles {
            if parseChangesIfNeeded(for: metadata, diagnostics: &diagnostics) {
                continue
            }
        }

        let snapshot = buildSnapshot(from: Array(trackedFiles))
        diagnostics.log()

        let shouldDeliver = !deliveredAtLeastOnce || snapshot != lastDeliveredSnapshot
        guard shouldDeliver else { return }

        lastDeliveredSnapshot = snapshot
        deliveredAtLeastOnce = true
        Task { @MainActor [snapshot, onSnapshot] in
            onSnapshot(snapshot)
        }
    }

    private func rescanMetadata() {
        var nextFiles: [String: SessionFileMetadata] = [:]
        var nextDirectories = Set([sessionsRoot.path])

        guard FileManager.default.fileExists(atPath: sessionsRoot.path) else {
            fileMetadataByPath.removeAll()
            fileAggregatesByPath.removeAll()
            updateDirectoryWatchers(with: nextDirectories)
            return
        }

        if let enumerator = FileManager.default.enumerator(
            at: sessionsRoot,
            includingPropertiesForKeys: [.isDirectoryKey, .isRegularFileKey, .contentModificationDateKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) {
            for case let url as URL in enumerator {
                guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .contentModificationDateKey, .fileSizeKey]) else {
                    continue
                }

                if values.isDirectory == true {
                    nextDirectories.insert(url.path)
                    continue
                }

                guard values.isRegularFile == true,
                      url.pathExtension == "jsonl" else {
                    continue
                }

                let modifiedAt = values.contentModificationDate ?? .distantPast
                let size = UInt64(values.fileSize ?? 0)
                nextFiles[url.path] = SessionFileMetadata(url: url, modifiedAt: modifiedAt, size: size)
            }
        }

        fileMetadataByPath = nextFiles
        fileAggregatesByPath = fileAggregatesByPath.filter { nextFiles[$0.key] != nil }
        updateDirectoryWatchers(with: nextDirectories)
    }

    private func updateDirectoryWatchers(with directories: Set<String>) {
        for path in directoryWatchers.keys where !directories.contains(path) {
            directoryWatchers.removeValue(forKey: path)
        }

        for path in directories where directoryWatchers[path] == nil {
            let url = URL(fileURLWithPath: path, isDirectory: true)
            directoryWatchers[path] = DirectoryWatcher(url: url, queue: queue) { [weak self] in
                self?.scheduleRefresh(reason: .fileSystemEvent)
            }
        }
    }

    @discardableResult
    private func parseChangesIfNeeded(for metadata: SessionFileMetadata, diagnostics: inout RefreshDiagnostics) -> Bool {
        var aggregate = fileAggregatesByPath[metadata.url.path] ?? SessionFileAggregate()
        if metadata.size < aggregate.lastOffset {
            aggregate.reset()
        }

        guard metadata.size > aggregate.lastOffset || !aggregate.pendingFragment.isEmpty else {
            fileAggregatesByPath[metadata.url.path] = aggregate
            return false
        }

        let startOffset = aggregate.lastOffset
        let bytesRead = metadata.size >= startOffset ? (metadata.size - startOffset) : metadata.size

        do {
            try parseFile(metadata.url, aggregate: &aggregate, startingAt: startOffset)
            diagnostics.markParsed(bytesRead: bytesRead)
            fileAggregatesByPath[metadata.url.path] = aggregate
            return true
        } catch {
            aggregate.reset()
            fileAggregatesByPath[metadata.url.path] = aggregate
            return false
        }
    }

    private func parseFile(_ url: URL, aggregate: inout SessionFileAggregate, startingAt startOffset: UInt64) throws {
        let handle = try FileHandle(forReadingFrom: url)
        defer {
            try? handle.close()
        }

        let fileEnd = try handle.seekToEnd()
        var effectiveOffset = startOffset
        if startOffset == 0, fileEnd > coldStartReadLimit {
            effectiveOffset = fileEnd - coldStartReadLimit
        }

        try handle.seek(toOffset: effectiveOffset)
        if effectiveOffset > 0 {
            _ = try handle.read(upToCount: 1)
            discardPartialLine(handle: handle)
        }

        var buffer = aggregate.pendingFragment
        let chunkSize = 64 * 1024

        while true {
            let chunk = try handle.read(upToCount: chunkSize) ?? Data()
            if chunk.isEmpty {
                break
            }

            buffer.append(chunk)
            consumeCompleteLines(from: &buffer, aggregate: &aggregate)
        }

        aggregate.pendingFragment = buffer
        aggregate.lastOffset = try handle.offset()
    }

    private func discardPartialLine(handle: FileHandle) {
        while true {
            guard let byte = try? handle.read(upToCount: 1), !byte.isEmpty else {
                return
            }

            if byte[byte.startIndex] == 0x0A {
                return
            }
        }
    }

    private func consumeCompleteLines(from buffer: inout Data, aggregate: inout SessionFileAggregate) {
        while let newlineIndex = buffer.firstIndex(of: 0x0A) {
            let lineData = buffer[..<newlineIndex]
            let nextIndex = buffer.index(after: newlineIndex)
            buffer.removeSubrange(..<nextIndex)
            parseLine(Data(lineData), aggregate: &aggregate)
        }
    }

    private func parseLine(_ lineData: Data, aggregate: inout SessionFileAggregate) {
        guard !lineData.isEmpty else { return }

        let normalizedData: Data
        if lineData.last == 0x0D {
            normalizedData = lineData.dropLast()
        } else {
            normalizedData = lineData
        }

        guard let event = try? decoder.decode(SessionEvent.self, from: normalizedData),
              event.payload?.type == "token_count",
              let rateLimits = event.payload?.rateLimits else {
            return
        }

        let eventDate = event.timestamp.flatMap(DateParsers.parseISO8601Date) ?? Date()
        aggregate.latestEventDate = maxDate(aggregate.latestEventDate, eventDate)
        aggregate.latestShortWindow = RateLimitMath.makeWindow(from: rateLimits.primary)
        aggregate.latestWeeklyWindow = RateLimitMath.makeWindow(from: rateLimits.secondary ?? rateLimits.primary)

        if let weeklyUsedPercent = (rateLimits.secondary ?? rateLimits.primary)?.usedPercent {
            let dayKey = DateParsers.dayFormatter.string(from: eventDate)
            if let existing = aggregate.dailyLatestUsedByDay[dayKey] {
                if eventDate >= existing.date {
                    aggregate.dailyLatestUsedByDay[dayKey] = (eventDate, weeklyUsedPercent)
                }
            } else {
                aggregate.dailyLatestUsedByDay[dayKey] = (eventDate, weeklyUsedPercent)
            }

            let tokenIncrement = RateLimitMath.makeTokenIncrement(
                info: event.payload?.info,
                previousTotalTokens: &aggregate.previousTotalTokens
            )
            if tokenIncrement > 0 {
                aggregate.tokensByDay[dayKey, default: 0] += tokenIncrement
            }

            let todayKey = DateParsers.dayFormatter.string(from: Date())
            if dayKey == todayKey {
                aggregate.todaySamples.append(
                    TodayProgressSample(
                        date: eventDate,
                        usedPercent: weeklyUsedPercent,
                        tokenIncrement: max(0, tokenIncrement)
                    )
                )
            }
        }
    }

    private func buildSnapshot(from trackedFiles: [SessionFileMetadata]) -> RateLimitSnapshot? {
        let topFiles = trackedFiles.sorted { $0.modifiedAt > $1.modifiedAt }
        let latestForWindows = topFiles.prefix(5)

        var bestWindows: (shortWindow: RateLimitWindow?, weeklyWindow: RateLimitWindow?, eventTimestamp: Date)?
        for metadata in latestForWindows {
            guard let aggregate = fileAggregatesByPath[metadata.url.path],
                  let eventDate = aggregate.latestEventDate else {
                continue
            }

            if bestWindows == nil || eventDate > bestWindows!.eventTimestamp {
                bestWindows = (aggregate.latestShortWindow, aggregate.latestWeeklyWindow, eventDate)
            }
        }

        var weeklyUsedByDay: [String: (date: Date, usedPercent: Double)] = [:]
        var tokensByDay: [String: Int] = [:]
        var todaySamples: [TodayProgressSample] = []

        for metadata in topFiles {
            guard let aggregate = fileAggregatesByPath[metadata.url.path] else {
                continue
            }

            for (dayKey, value) in aggregate.dailyLatestUsedByDay {
                if let existing = weeklyUsedByDay[dayKey] {
                    if value.date >= existing.date {
                        weeklyUsedByDay[dayKey] = value
                    }
                } else {
                    weeklyUsedByDay[dayKey] = value
                }
            }

            for (dayKey, value) in aggregate.tokensByDay {
                tokensByDay[dayKey, default: 0] += value
            }

            todaySamples.append(contentsOf: aggregate.todaySamples)
        }

        let todayUsage = RateLimitMath.buildTodayUsage(
            from: weeklyUsedByDay,
            tokensByDay: tokensByDay,
            todaySamples: todaySamples
        )

        guard let bestWindows else {
            return nil
        }

        return RateLimitSnapshot(
            shortWindow: bestWindows.shortWindow,
            weeklyWindow: bestWindows.weeklyWindow,
            todayUsage: todayUsage
        )
    }

    private func maxDate(_ lhs: Date?, _ rhs: Date) -> Date {
        guard let lhs else { return rhs }
        return max(lhs, rhs)
    }
}

@MainActor
private final class StatusBadgeView: NSView {
    private let label = "CODEX"
    private let contentWidth: CGFloat = 31
    private let contentHeight: CGFloat = 19

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override var intrinsicContentSize: NSSize {
        NSSize(width: contentWidth, height: contentHeight)
    }

    func makeImage(value: String) -> NSImage {
        let image = NSImage(size: intrinsicContentSize)
        image.lockFocus()
        drawBadge(value: value)
        image.unlockFocus()
        image.isTemplate = false
        return image
    }

    private func drawBadge(value: String) {
        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.alignment = .center

        let labelAttributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 7, weight: .light),
            .foregroundColor: NSColor.black,
            .paragraphStyle: paragraphStyle,
        ]
        let valueAttributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: 12, weight: .regular),
            .foregroundColor: NSColor.black,
            .paragraphStyle: paragraphStyle,
        ]

        NSAttributedString(string: label, attributes: labelAttributes)
            .draw(with: CGRect(x: 0, y: 13, width: contentWidth, height: 7))
        NSAttributedString(string: value, attributes: valueAttributes)
            .draw(with: CGRect(x: 0, y: 2, width: contentWidth, height: 13))
    }
}

@MainActor
private final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem?
    private let statusBadgeView = StatusBadgeView()
    private let menu = NSMenu()
    private lazy var monitor: RateLimitMonitor = {
        RateLimitMonitor { [weak self] snapshot in
            self?.consumeSnapshot(snapshot)
        }
    }()
    private var lastSnapshot: RateLimitSnapshot?
    private let menuWidth: CGFloat = 248
    private let catalogCacheKey = "modelCatalog.v2"
    private let catalogRefreshInterval: TimeInterval = 3600
    private var modelCatalog: CodexModelCatalog?
    private var catalogTask: Task<Void, Never>?
    private var lastCatalogAttempt: Date?
    private var menuIsOpen = false
    private var menuNeedsRebuild = false
    private var estimateField: NSTextField?
    private var estimateTimer: Timer?
    private let configURL = codexHome.appendingPathComponent("config.toml")
    private let resetFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "MMM d"
        return formatter
    }()
    private let clockFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "h:mm a"
        return formatter
    }()
    private let integerFormatter: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.minimumIntegerDigits = 1
        return formatter
    }()
    private let tokenFormatter: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.locale = Locale.current
        formatter.groupingSeparator = ","
        formatter.usesGroupingSeparator = true
        formatter.maximumFractionDigits = 0
        return formatter
    }()

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard !shouldTerminateAsDuplicate() else {
            NSApp.terminate(nil)
            return
        }

        NSApp.setActivationPolicy(.accessory)

        let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        self.statusItem = statusItem

        if let button = statusItem.button {
            button.image = statusBadgeView.makeImage(value: "0%")
            button.imagePosition = .imageOnly
            button.appearsDisabled = false
            button.alignment = .center
            button.lineBreakMode = .byClipping
            button.title = ""
            button.attributedTitle = NSAttributedString(string: "")
        }

        menu.autoenablesItems = false
        menu.delegate = self
        statusItem.menu = menu

        if let data = UserDefaults.standard.data(forKey: catalogCacheKey) {
            modelCatalog = try? JSONDecoder().decode(CodexModelCatalog.self, from: data)
        }
        rebuildMenu(snapshot: nil)
        monitor.start()
        refreshCatalogIfNeeded(force: true)
    }

    func applicationWillTerminate(_ notification: Notification) {
        monitor.stop()
        estimateTimer?.invalidate()
        catalogTask?.cancel()
    }

    func menuWillOpen(_ menu: NSMenu) {
        rebuildMenu(snapshot: lastSnapshot)
        menuIsOpen = true
        scheduleEstimateUpdate()
        monitor.scheduleRefresh(reason: .menuOpen, debounce: 0)
        refreshCatalogIfNeeded()
    }

    func menuDidClose(_ menu: NSMenu) {
        menuIsOpen = false
        estimateTimer?.invalidate()
        estimateTimer = nil
        if menuNeedsRebuild { rebuildMenu(snapshot: lastSnapshot) }
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }

    private func consumeSnapshot(_ snapshot: RateLimitSnapshot?) {
        guard snapshot != lastSnapshot else { return }
        let previousReset = lastSnapshot?.weeklyWindow?.resetDate
        lastSnapshot = snapshot
        updateButton(snapshot: snapshot)
        updateMenu()
        if menuIsOpen, previousReset != snapshot?.weeklyWindow?.resetDate {
            scheduleEstimateUpdate()
        }
    }

    private func updateMenu() {
        if menuIsOpen {
            menuNeedsRebuild = true
            updateEstimate()
        } else {
            rebuildMenu(snapshot: lastSnapshot)
        }
    }

    private func updateEstimate() {
        estimateField?.stringValue = RateLimitMath.makeEstimateText(for: lastSnapshot?.weeklyWindow) ?? "--"
    }

    private func scheduleEstimateUpdate() {
        estimateTimer?.invalidate()
        estimateTimer = nil
        updateEstimate()
        guard let reset = lastSnapshot?.weeklyWindow?.resetDate else { return }
        let remaining = reset.timeIntervalSinceNow
        guard remaining > 0 else { return }
        let delay = remaining - (ceil(remaining / 60) - 1) * 60
        let timer = Timer(timeInterval: delay + 0.02, target: self,
                          selector: #selector(estimateTimerFired(_:)), userInfo: nil, repeats: false)
        timer.tolerance = 0.1
        RunLoop.main.add(timer, forMode: .eventTracking)
        RunLoop.main.add(timer, forMode: .default)
        estimateTimer = timer
    }

    @objc private func estimateTimerFired(_ timer: Timer) {
        if menuIsOpen { scheduleEstimateUpdate() }
    }

    private func refreshCatalogIfNeeded(force: Bool = false) {
        guard catalogTask == nil else { return }
        if !force {
            if let fetchedAt = modelCatalog?.fetchedAt,
               Date().timeIntervalSince(fetchedAt) < catalogRefreshInterval { return }
            if let lastCatalogAttempt, Date().timeIntervalSince(lastCatalogAttempt) < 60 { return }
        }
        lastCatalogAttempt = Date()
        catalogTask = Task { [weak self] in
            let catalog = await Task.detached(priority: .utility) {
                try? CodexModelCatalog.load()
            }.value
            guard let self, !Task.isCancelled else { return }
            catalogTask = nil
            if let catalog {
                modelCatalog = catalog
                if let data = try? JSONEncoder().encode(catalog) {
                    UserDefaults.standard.set(data, forKey: catalogCacheKey)
                }
            }
            updateMenu()
        }
        updateMenu()
    }

    private func rebuildMenu(snapshot: RateLimitSnapshot?) {
        menuNeedsRebuild = false
        estimateField = nil
        menu.removeAllItems()

        if let snapshot {
            addSectionTitle("Rate limits remaining")

            addStatLine(
                label: "5h",
                value: snapshot.shortWindow.map { "\($0.remainingPercent)%  \(clockFormatter.string(from: $0.resetDate))" } ?? "--"
            )
            addStatLine(
                label: "Weekly",
                value: snapshot.weeklyWindow.map { "\($0.remainingPercent)%  \(resetFormatter.string(from: $0.resetDate))" } ?? "--"
            )
            estimateField = addStatLine(
                label: "Estimate",
                value: RateLimitMath.makeEstimateText(for: snapshot.weeklyWindow) ?? "--"
            )
            addStatLine(label: "Today", value: formatTodayUsage(snapshot.todayUsage))

            menu.addItem(.separator())
        } else {
            addSectionTitle("No Codex stats found")
            menu.addItem(.separator())
        }

        addReasoningMenu()
        menu.addItem(.separator())
        addSectionTitle("Multiagent")
        addMultiagentItems()
        menu.addItem(.separator())
        addSectionTitle("Select model")
        addModelItems()
        menu.addItem(.separator())

        let refreshItem = NSMenuItem(title: "Refresh", action: #selector(handleRefresh), keyEquivalent: "r")
        refreshItem.target = self
        menu.addItem(refreshItem)

        let quitItem = NSMenuItem(title: "Quit", action: #selector(quit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
    }

    @objc private func handleRefresh() {
        monitor.scheduleRefresh(reason: .manual, debounce: 0)
        refreshCatalogIfNeeded(force: true)
    }

    @objc private func selectModel(_ sender: NSMenuItem) {
        guard let model = sender.representedObject as? String else { return }
        guard model.range(of: #"^[A-Za-z0-9][A-Za-z0-9._:/+\-]*$"#, options: .regularExpression) != nil else {
            return
        }
        updateOrInsertTopLevelKey("model", value: #""\#(model)""#)
        updateMenu()
    }

    @objc private func selectEffort(_ sender: NSMenuItem) {
        guard let effort = sender.representedObject as? String else { return }
        writeReasoningEffort(effort)
        rebuildMenu(snapshot: lastSnapshot)
    }

    @objc private func selectMultiagent(_ sender: NSMenuItem) {
        guard let enabled = sender.representedObject as? Bool else { return }
        writeMultiAgent(enabled)
        rebuildMenu(snapshot: lastSnapshot)
    }

    private func updateButton(snapshot: RateLimitSnapshot?) {
        guard let button = statusItem?.button else { return }
        let value = "\(snapshot?.weeklyWindow?.remainingPercent ?? 0)%"
        button.image = statusBadgeView.makeImage(value: value)
        button.imagePosition = .imageOnly
        button.title = ""
        button.attributedTitle = NSAttributedString(string: "")
        statusItem?.length = statusBadgeView.intrinsicContentSize.width + 12
        button.toolTip = snapshot.map {
            let weeklyText = $0.weeklyWindow.map { "Weekly left: \($0.remainingPercent)%\nResets \(resetFormatter.string(from: $0.resetDate))" } ?? "Weekly left: unavailable"
            let shortText = $0.shortWindow.map { "5h left: \($0.remainingPercent)%\nResets \(clockFormatter.string(from: $0.resetDate))" } ?? "5h left: unavailable"
            return "\(shortText)\n\(weeklyText)"
        } ?? "Codex weekly remaining: unavailable"
    }

    private func formatTodayUsage(_ usage: DailyUsage?) -> String {
        guard let usage else {
            return "0%  ~0t"
        }

        return "\(formatPercent(usage.displaySpentPercent, fallback: usage.officialSpentPercent))  ~\(formatTokens(usage.spentTokens))t"
    }

    private func formatPercent(_ value: Double?, fallback: Int) -> String {
        guard let value else {
            return "\(fallback)%"
        }

        let roundedToTenth = (value * 10).rounded() / 10
        let integerPart = Int(roundedToTenth.rounded(.down))
        let decimalDigit = Int(((roundedToTenth - Double(integerPart)) * 10).rounded())

        if decimalDigit <= 0 {
            return "\(integerPart)%"
        }

        let integerText = integerFormatter.string(from: NSNumber(value: integerPart)) ?? "\(integerPart)"
        return "\(integerText).\(decimalDigit)%"
    }

    private func formatTokens(_ value: Int) -> String {
        tokenFormatter.string(from: NSNumber(value: value)) ?? "\(value)"
    }

    private func shouldTerminateAsDuplicate() -> Bool {
        guard let bundleIdentifier = Bundle.main.bundleIdentifier else {
            return false
        }

        let currentPID = ProcessInfo.processInfo.processIdentifier
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier)
        return running.contains { Int32($0.processIdentifier) != currentPID }
    }

    private func addSectionTitle(_ text: String) {
        let item = NSMenuItem()
        item.isEnabled = false
        item.view = makeSectionTitleView(text: text)
        menu.addItem(item)
    }

    @discardableResult
    private func addStatLine(label: String, value: String) -> NSTextField {
        let item = NSMenuItem()
        item.isEnabled = false
        let (view, field) = makeStatLineView(label: label, value: value)
        item.view = view
        menu.addItem(item)
        return field
    }

    private func addModelItems() {
        let models = modelCatalog?.models ?? []
        let configuredModel = readTopLevelStringValue(for: "model")
        let selectedModel = configuredModel ?? models.first(where: { $0.isDefault == true })?.model

        if models.isEmpty {
            addSectionTitle(catalogTask != nil ? "Loading from Codex CLI…" :
                (modelCatalog == nil ? "Codex CLI list unavailable" : "No models from Codex CLI"))
        } else if let catalog = modelCatalog,
                  Date().timeIntervalSince(catalog.fetchedAt) >= catalogRefreshInterval {
            addSectionTitle("Cached list from Codex CLI")
        }

        if let configuredModel, !models.contains(where: { $0.model == configuredModel }) {
            addSectionTitle("Configured: \(configuredModel)")
        }

        for model in models {
            let item = NSMenuItem(title: model.displayName, action: #selector(selectModel(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = model.model
            item.state = model.model == selectedModel ? .on : .off
            menu.addItem(item)
        }
    }

    private var activeModel: CodexModel? {
        let configured = readTopLevelStringValue(for: "model")
        return modelCatalog?.models.first { model in
            configured.map { $0 == model.model } ?? (model.isDefault == true)
        }
    }

    private func addReasoningMenu() {
        guard let model = activeModel, let options = model.supportedReasoningEfforts,
              !options.isEmpty else { return }
        let selected = readReasoningEffort() ?? model.defaultReasoningEffort
        let submenu = NSMenu(title: "Reasoning")
        for option in options {
            let effort = option.reasoningEffort
            guard effort.range(of: #"^[a-z0-9_-]+$"#, options: .regularExpression) != nil else { continue }
            let item = NSMenuItem(title: effort.capitalized, action: #selector(selectEffort(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = effort
            item.toolTip = option.description
            item.state = effort == selected ? .on : .off
            submenu.addItem(item)
        }
        let parent = NSMenuItem(title: "Reasoning · " + (selected?.capitalized ?? "Default"), action: nil, keyEquivalent: "")
        parent.submenu = submenu
        menu.addItem(parent)
    }

    private var agentKey: String {
        activeModel?.multiAgentVersion == "v2" ? "multi_agent_v2" : "multi_agent"
    }

    private func addMultiagentItems() {
        let selected = readMultiAgent()

        for option in [true, false] {
            let item = NSMenuItem(title: option ? "On" : "Off", action: #selector(selectMultiagent(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = option
            item.state = option == selected ? .on : .off
            menu.addItem(item)
        }
    }

    private func readReasoningEffort() -> String? {
        readTopLevelStringValue(for: "model_reasoning_effort")
    }

    private func writeReasoningEffort(_ effort: String) {
        updateOrInsertTopLevelKey("model_reasoning_effort", value: #""\#(effort)""#)
    }

    private func readMultiAgent() -> Bool {
        guard let content = try? String(contentsOf: configURL, encoding: .utf8),
              let featuresRange = featuresSectionRange(in: content) else {
            return agentKey == "multi_agent"
        }

        guard let regex = try? NSRegularExpression(pattern: #"(?m)^[ \t]*\#(agentKey)\s*=\s*(true|false)"#) else {
            return agentKey == "multi_agent"
        }

        guard let match = regex.firstMatch(in: content, options: [], range: featuresRange),
              match.numberOfRanges > 1,
              let valueRange = Range(match.range(at: 1), in: content) else {
            return agentKey == "multi_agent"
        }

        return String(content[valueRange]) == "true"
    }

    private func writeMultiAgent(_ enabled: Bool) {
        guard let original = try? String(contentsOf: configURL, encoding: .utf8) else { return }
        let replacement = "\(agentKey) = \(enabled ? "true" : "false")"

        if let featuresRange = featuresSectionRange(in: original),
           let regex = try? NSRegularExpression(pattern: #"(?m)^[ \t]*\#(agentKey)\s*=\s*(true|false)"#) {
            if regex.firstMatch(in: original, options: [], range: featuresRange) != nil {
                let updated = regex.stringByReplacingMatches(in: original, options: [], range: featuresRange, withTemplate: replacement)
                try? updated.write(to: configURL, atomically: true, encoding: .utf8)
                return
            }

            if let insertRange = Range(featuresRange, in: original) {
                var updated = original
                let prefix = insertRange.lowerBound == original.endIndex && !original.hasSuffix("\n") ? "\n" : ""
                updated.insert(contentsOf: prefix + replacement + "\n", at: insertRange.lowerBound)
                try? updated.write(to: configURL, atomically: true, encoding: .utf8)
                return
            }
        }

        let separator = original.isEmpty || original.hasSuffix("\n") ? "" : "\n"
        let updated = original + separator + "[features]\n" + replacement + "\n"
        try? updated.write(to: configURL, atomically: true, encoding: .utf8)
    }

    private func readTopLevelStringValue(for key: String) -> String? {
        guard let content = try? String(contentsOf: configURL, encoding: .utf8) else {
            return nil
        }

        let pattern = #"(?m)^[ \t]*\#(key)[ \t]*=[ \t]*(?:"([^"\r\n]*)"|'([^'\r\n]*)')"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else {
            return nil
        }

        guard let match = regex.firstMatch(in: content, range: topLevelRange(in: content)),
              let valueRange = Range(match.range(at: 1), in: content) ??
                               Range(match.range(at: 2), in: content) else {
            return nil
        }

        return String(content[valueRange])
    }

    private func updateOrInsertTopLevelKey(_ key: String, value: String) {
        guard let original = try? String(contentsOf: configURL, encoding: .utf8) else { return }
        let pattern = #"(?m)^[ \t]*\#(key)[ \t]*=[ \t]*(?:"[^"\r\n]*"|'[^'\r\n]*')"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else {
            return
        }

        let replacement = "\(key) = \(value)"
        var updated = original
        if let match = regex.firstMatch(in: original, range: topLevelRange(in: original)),
           let matchRange = Range(match.range, in: original) {
            updated.replaceSubrange(matchRange, with: replacement)
        } else {
            updated = replacement + "\n" + original
        }

        try? updated.write(to: configURL, atomically: true, encoding: .utf8)
    }

    private func topLevelRange(in content: String) -> NSRange {
        let whole = NSRange(content.startIndex..., in: content)
        let table = content.range(of: #"(?m)^[ \t]*\["#, options: .regularExpression)
        return table.map { NSRange(location: 0, length: NSRange($0, in: content).location) } ?? whole
    }

    private func featuresSectionRange(in content: String) -> NSRange? {
        guard let header = content.range(of: #"(?m)^[ \t]*\[features\][ \t]*(?:#[^\r\n]*)?(?:\r?\n|$)"#, options: .regularExpression) else { return nil }
        let body = header.upperBound..<content.endIndex
        let next = content.range(of: #"(?m)^[ \t]*\["#, options: .regularExpression, range: body)
        return NSRange(header.upperBound..<(next?.lowerBound ?? content.endIndex), in: content)
    }

    private func makeSectionTitleView(text: String) -> NSView {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: menuWidth, height: 24))

        let titleLabel = NSTextField(labelWithString: text)
        titleLabel.font = .menuFont(ofSize: 13)
        titleLabel.textColor = .secondaryLabelColor
        titleLabel.frame = NSRect(x: 14, y: 3, width: menuWidth - 28, height: 17)
        container.addSubview(titleLabel)

        return container
    }

    private func makeStatLineView(label: String, value: String) -> (NSView, NSTextField) {
        let container = NSView(frame: NSRect(x: 0, y: 0, width: menuWidth, height: 24))

        let labelField = NSTextField(labelWithString: label)
        labelField.font = .menuFont(ofSize: 13)
        labelField.textColor = .labelColor
        labelField.lineBreakMode = .byTruncatingTail
        labelField.frame = NSRect(x: 14, y: 3, width: 64, height: 17)

        let valueField = NSTextField(labelWithString: value)
        valueField.font = .menuFont(ofSize: 13)
        valueField.textColor = .secondaryLabelColor
        valueField.alignment = .right
        valueField.frame = NSRect(x: 84, y: 3, width: menuWidth - 98, height: 17)

        container.addSubview(labelField)
        container.addSubview(valueField)
        return (container, valueField)
    }
}

@main
enum CodexTray {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.run()
    }
}
