import Foundation
import AppKit
import ApplicationServices
import CoreGraphics
import CloudglideCore

public enum SpotifyControllerError: Error, LocalizedError, Sendable {
    case accessibilityDenied
    case spotifyNotInstalled
    case spotifyNotRunning
    case invalidSearchQuery(String)
    case focusFailed(String)
    case focusLost
    case windowNotVisible
    case searchTimedOut(String)
    case trackNotFound(String)
    case trackNotVisible(String)
    case playbackControlNotFound
    case targetInvalidated(String)
    case clickFailed(String)
    case verificationFailed(String)

    public var errorDescription: String? {
        switch self {
        case .accessibilityDenied:
            return "Accessibility permission is required to control Spotify. Enable Cloudglide in System Settings > Privacy & Security > Accessibility."
        case .spotifyNotInstalled:
            return "Spotify is not installed on this Mac."
        case .spotifyNotRunning:
            return "Spotify is not running right now."
        case .invalidSearchQuery(let query):
            return "Could not prepare Spotify search for \"\(query)\"."
        case .focusFailed(let detail):
            return "Could not focus Spotify: \(detail)"
        case .focusLost:
            return "Spotify lost focus before acting, so the action was stopped for safety."
        case .windowNotVisible:
            return "Spotify is running but has no visible window."
        case .searchTimedOut(let query):
            return "Spotify did not show results for \"\(query)\" in time."
        case .trackNotFound(let query):
            return "Could not find a matching track for \"\(query)\" on Spotify."
        case .trackNotVisible(let query):
            return "Found \"\(query)\" on Spotify, but its row is not visible on screen."
        case .playbackControlNotFound:
            return "Could not find the play/pause button in Spotify's bottom bar."
        case .targetInvalidated(let detail):
            return "Spotify control changed before clicking: \(detail)"
        case .clickFailed(let detail):
            return "Could not complete click in Spotify: \(detail)"
        case .verificationFailed(let detail):
            return detail
        }
    }
}

public enum SpotifyController {
    private static let spotifyBundleID = "com.spotify.client"
    private static let moveSettleDelayMs: Int = 210

    @MainActor
    public static func perform(
        _ request: MusicRequest,
        onMove: @escaping @MainActor @Sendable (Point2D, String) -> Void,
        onClick: @escaping @MainActor @Sendable () -> Void
    ) async throws -> String {
        try Task.checkCancellation()
        guard AXIsProcessTrusted() else {
            throw SpotifyControllerError.accessibilityDenied
        }
        guard let spotifyAppURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: spotifyBundleID) else {
            throw SpotifyControllerError.spotifyNotInstalled
        }

        switch request {
        case .search(let query, let play):
            return try await performSearch(
                query: query,
                play: play,
                spotifyAppURL: spotifyAppURL,
                onMove: onMove,
                onClick: onClick
            )
        case .pause:
            return try await performTogglePlayback(
                desiredPlaying: false,
                spotifyAppURL: spotifyAppURL,
                onMove: onMove,
                onClick: onClick
            )
        case .resume:
            return try await performTogglePlayback(
                desiredPlaying: true,
                spotifyAppURL: spotifyAppURL,
                onMove: onMove,
                onClick: onClick
            )
        }
    }

    // MARK: - Search & Play Flow

    @MainActor
    private static func performSearch(
        query: String,
        play: Bool,
        spotifyAppURL: URL,
        onMove: @escaping @MainActor @Sendable (Point2D, String) -> Void,
        onClick: @escaping @MainActor @Sendable () -> Void
    ) async throws -> String {
        let trimmedQuery = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedQuery.isEmpty, let searchURL = spotifySearchURL(for: trimmedQuery) else {
            throw SpotifyControllerError.invalidSearchQuery(query)
        }

        let wasRunning = !NSRunningApplication.runningApplications(withBundleIdentifier: spotifyBundleID).isEmpty
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true

        try Task.checkCancellation()
        let runningApp: NSRunningApplication
        do {
            runningApp = try await NSWorkspace.shared.open([searchURL], withApplicationAt: spotifyAppURL, configuration: config)
        } catch {
            throw SpotifyControllerError.focusFailed("Could not open Spotify with the search query.")
        }
        guard runningApp.bundleIdentifier == spotifyBundleID else {
            throw SpotifyControllerError.focusFailed("The opened application is not Spotify.")
        }

        let pid = runningApp.processIdentifier
        try await waitForSpotifyFocus(app: runningApp, timeoutMs: wasRunning ? 3_500 : 8_000)

        let beforeBar = try? await scanPlaybackBar(pid: pid)
        let searchTimeoutMs: Double = wasRunning ? 5_500 : 10_000
        let startedAt = MonotonicClock.nowMs()

        var seenWindow = false
        var seenComboMatch = false
        var seenOffscreenMatch = false
        var bestMatch: TrackRowCandidate?

        while MonotonicClock.nowMs() - startedAt < searchTimeoutMs {
            try Task.checkCancellation()
            try requireSpotifyStillFrontmost(pid: pid)

            let scan = try await scanSearchPage(pid: pid, query: trimmedQuery, barFrame: beforeBar?.barFrame)
            if scan.hasWindow { seenWindow = true }

            let elapsed = MonotonicClock.nowMs() - startedAt
            let comboReady: Bool
            if let comboVal = scan.comboBoxValue {
                comboReady = comboBoxMatchesQuery(comboVal, query: trimmedQuery)
                if comboReady { seenComboMatch = true }
            } else {
                // Fallback if Spotify does not expose AXComboBox in a given view, after a short settle window.
                comboReady = elapsed >= 1_400
            }

            if !play {
                if comboReady && (seenComboMatch || !scan.candidates.isEmpty) {
                    if let top = pickBestCandidate(from: scan.candidates) {
                        return "Searched Spotify for \"\(trimmedQuery)\". Top result: \(top.displayName)."
                    }
                    return "Searched Spotify for \"\(trimmedQuery)\"."
                }
            } else if comboReady {
                if let visibleBest = pickBestVisibleCandidate(from: scan.candidates) {
                    bestMatch = visibleBest
                    break
                }
                if !scan.candidates.isEmpty {
                    seenOffscreenMatch = true
                }
            }

            try await Task.sleep(for: .milliseconds(120))
        }

        if !play {
            guard seenWindow else { throw SpotifyControllerError.windowNotVisible }
            guard seenComboMatch else { throw SpotifyControllerError.searchTimedOut(trimmedQuery) }
            return "Searched Spotify for \"\(trimmedQuery)\"."
        }

        guard let candidate = bestMatch else {
            if !seenWindow { throw SpotifyControllerError.windowNotVisible }
            if !seenComboMatch && !seenOffscreenMatch { throw SpotifyControllerError.searchTimedOut(trimmedQuery) }
            if seenOffscreenMatch { throw SpotifyControllerError.trackNotVisible(trimmedQuery) }
            throw SpotifyControllerError.trackNotFound(trimmedQuery)
        }

        // If the matched row button already indicates Pause, confirm whether this track is already playing.
        if candidate.isPauseButton {
            let currentBar = try? await scanPlaybackBar(pid: pid)
            if currentBar?.isPlaying == true && barMatchesTrack(currentBar, title: candidate.trackTitle, artists: candidate.artists, query: trimmedQuery) {
                return "Already playing \(candidate.displayName) on Spotify."
            }
            throw SpotifyControllerError.targetInvalidated("Row for \"\(candidate.displayName)\" shows Pause instead of Play.")
        }

        let baselineBar = (try? await scanPlaybackBar(pid: pid)) ?? beforeBar

        try await performVerifiedClick(
            pid: pid,
            buttonBox: candidate.buttonBox,
            rowBox: candidate.rowBox,
            initialFrame: candidate.buttonFrame,
            expectPlayAction: true,
            moveLabel: "Play \(candidate.trackTitle)",
            onMove: onMove,
            onClick: onClick
        )

        let verified = try await verifyTrackPlaybackStarted(
            pid: pid,
            candidate: candidate,
            query: trimmedQuery,
            beforeBar: baselineBar,
            timeoutMs: 2_800
        )
        guard verified else {
            throw SpotifyControllerError.verificationFailed(
                "Clicked \"\(candidate.displayName)\", but could not confirm playback started in Spotify's bar."
            )
        }

        return "Playing \(candidate.displayName) on Spotify."
    }

    // MARK: - Pause / Resume Flow

    @MainActor
    private static func performTogglePlayback(
        desiredPlaying: Bool,
        spotifyAppURL: URL,
        onMove: @escaping @MainActor @Sendable (Point2D, String) -> Void,
        onClick: @escaping @MainActor @Sendable () -> Void
    ) async throws -> String {
        let existing = NSRunningApplication.runningApplications(withBundleIdentifier: spotifyBundleID).first
        if !desiredPlaying && existing == nil {
            throw SpotifyControllerError.spotifyNotRunning
        }

        let wasRunning = existing != nil
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true

        try Task.checkCancellation()
        let runningApp: NSRunningApplication
        do {
            runningApp = try await NSWorkspace.shared.openApplication(at: spotifyAppURL, configuration: config)
        } catch {
            throw SpotifyControllerError.focusFailed("Could not activate Spotify.")
        }
        guard runningApp.bundleIdentifier == spotifyBundleID else {
            throw SpotifyControllerError.focusFailed("The active application is not Spotify.")
        }

        let pid = runningApp.processIdentifier
        try await waitForSpotifyFocus(app: runningApp, timeoutMs: wasRunning ? 3_000 : 7_500)

        let timeoutMs: Double = wasRunning ? 2_500 : 7_000
        let startedAt = MonotonicClock.nowMs()
        var barSnapshot: PlaybackBarSnapshot?

        while MonotonicClock.nowMs() - startedAt < timeoutMs {
            try Task.checkCancellation()
            try requireSpotifyStillFrontmost(pid: pid)
            if let snap = try await scanPlaybackBar(pid: pid),
               snap.buttonBox != nil,
               snap.buttonFrame != nil,
               snap.isPlaying != nil {
                barSnapshot = snap
                break
            }
            try await Task.sleep(for: .milliseconds(110))
        }

        guard let bar = barSnapshot,
              let buttonBox = bar.buttonBox,
              let buttonFrame = bar.buttonFrame,
              let currentlyPlaying = bar.isPlaying else {
            throw SpotifyControllerError.playbackControlNotFound
        }

        let trackSuffix = bar.trackTitle.isEmpty ? "" : " (\(bar.trackTitle))"
        if currentlyPlaying == desiredPlaying {
            return desiredPlaying
                ? "Spotify is already playing\(trackSuffix)."
                : "Spotify is already paused\(trackSuffix)."
        }

        let moveLabel = desiredPlaying ? "Resuming Spotify" : "Pausing Spotify"
        try await performVerifiedClick(
            pid: pid,
            buttonBox: buttonBox,
            rowBox: nil,
            initialFrame: buttonFrame,
            expectPlayAction: desiredPlaying,
            moveLabel: moveLabel,
            onMove: onMove,
            onClick: onClick
        )

        let verifyTimeoutMs: Double = desiredPlaying ? 2_400 : 2_000
        let verifyStart = MonotonicClock.nowMs()
        var confirmed = false

        while MonotonicClock.nowMs() - verifyStart < verifyTimeoutMs {
            try Task.checkCancellation()
            if let after = try await scanPlaybackBar(pid: pid), after.isPlaying == desiredPlaying {
                confirmed = true
                break
            }
            try await Task.sleep(for: .milliseconds(120))
        }

        guard confirmed else {
            let detail = desiredPlaying
                ? "Clicked Play, but could not confirm Spotify started playing."
                : "Clicked Pause, but could not confirm Spotify paused."
            throw SpotifyControllerError.verificationFailed(detail)
        }

        return desiredPlaying
            ? "Resumed playback on Spotify\(trackSuffix)."
            : "Paused playback on Spotify\(trackSuffix)."
    }

    // MARK: - Focus Management

    @MainActor
    private static func waitForSpotifyFocus(app: NSRunningApplication, timeoutMs: Double) async throws {
        let pid = app.processIdentifier
        let start = MonotonicClock.nowMs()
        var retriedActivate = false

        while MonotonicClock.nowMs() - start < timeoutMs {
            try Task.checkCancellation()
            guard !app.isTerminated else {
                throw SpotifyControllerError.focusFailed("Spotify closed during activation.")
            }
            if isSpotifyFrontmost(pid: pid) {
                return
            }
            if !retriedActivate && (MonotonicClock.nowMs() - start) >= 350 {
                retriedActivate = true
                _ = app.activate()
            }
            try await Task.sleep(for: .milliseconds(50))
        }

        throw SpotifyControllerError.focusFailed("Spotify did not come to the front.")
    }

    @MainActor
    private static func isSpotifyFrontmost(pid: pid_t) -> Bool {
        guard let front = NSWorkspace.shared.frontmostApplication else { return false }
        return front.processIdentifier == pid && front.bundleIdentifier == spotifyBundleID
    }

    @MainActor
    private static func requireSpotifyStillFrontmost(pid: pid_t) throws {
        guard isSpotifyFrontmost(pid: pid) else {
            throw SpotifyControllerError.focusLost
        }
    }

    // MARK: - Verified Click with Animated Cursor & Guaranteed MouseUp

    @MainActor
    private static func performVerifiedClick(
        pid: pid_t,
        buttonBox: AXElementBox,
        rowBox: AXElementBox?,
        initialFrame: CGRect,
        expectPlayAction: Bool,
        moveLabel: String,
        onMove: @escaping @MainActor @Sendable (Point2D, String) -> Void,
        onClick: @escaping @MainActor @Sendable () -> Void
    ) async throws {
        try Task.checkCancellation()
        try requireSpotifyStillFrontmost(pid: pid)

        let targetPoint = CGPoint(x: initialFrame.midX, y: initialFrame.midY)
        onMove(Point2D(x: targetPoint.x, y: targetPoint.y), moveLabel)

        try await Task.sleep(for: .milliseconds(moveSettleDelayMs))
        try Task.checkCancellation()
        try requireSpotifyStillFrontmost(pid: pid)

        let freshPoint = try await revalidateButtonBeforeClick(
            pid: pid,
            buttonBox: buttonBox,
            rowBox: rowBox,
            expectedCenter: targetPoint,
            expectPlayAction: expectPlayAction
        )

        try Task.checkCancellation()
        try requireSpotifyStillFrontmost(pid: pid)

        onClick()
        try await postTaggedMouseClick(at: freshPoint)
    }

    private static func postTaggedMouseClick(at point: CGPoint) async throws {
        try Task.checkCancellation()
        let src = CGEventSource(stateID: .privateState)
        src?.userData = MacOSInputController.syntheticEventMarker

        func post(_ type: CGEventType, clickCount: Int64 = 1) -> Bool {
            guard let ev = CGEvent(
                mouseEventSource: src,
                mouseType: type,
                mouseCursorPosition: point,
                mouseButton: .left
            ) else {
                return false
            }
            ev.setIntegerValueField(.mouseEventClickState, value: clickCount)
            ev.setIntegerValueField(.eventSourceUserData, value: MacOSInputController.syntheticEventMarker)
            ev.post(tap: .cghidEventTap)
            return true
        }

        _ = post(.mouseMoved)
        try await Task.sleep(for: .milliseconds(24))
        try Task.checkCancellation()

        guard post(.leftMouseDown) else {
            throw SpotifyControllerError.clickFailed("Could not synthesize mouseDown event.")
        }
        defer {
            _ = post(.leftMouseUp)
        }
        try await Task.sleep(for: .milliseconds(26))
    }

    // MARK: - Verification

    private static func verifyTrackPlaybackStarted(
        pid: pid_t,
        candidate: TrackRowCandidate,
        query: String,
        beforeBar: PlaybackBarSnapshot?,
        timeoutMs: Double
    ) async throws -> Bool {
        let start = MonotonicClock.nowMs()
        while MonotonicClock.nowMs() - start < timeoutMs {
            try Task.checkCancellation()
            if let after = try await scanPlaybackBar(pid: pid) {
                if isTrackPlaybackVerified(before: beforeBar, after: after, candidate: candidate, query: query) {
                    return true
                }
            }
            try await Task.sleep(for: .milliseconds(140))
        }
        return false
    }

    private static func isTrackPlaybackVerified(
        before: PlaybackBarSnapshot?,
        after: PlaybackBarSnapshot,
        candidate: TrackRowCandidate,
        query: String
    ) -> Bool {
        guard after.isPlaying == true else { return false }

        let matchesCandidate = barMatchesTrack(
            after,
            title: candidate.trackTitle,
            artists: candidate.artists,
            query: query
        )
        if matchesCandidate {
            return true
        }

        let beforeTitleNorm = MusicRequest.terms(before?.trackTitle ?? "").joined(separator: " ")
        let afterTitleNorm = MusicRequest.terms(after.trackTitle).joined(separator: " ")
        let beforeSummaryNorm = MusicRequest.terms(before?.summaryText ?? "").joined(separator: " ")
        let afterSummaryNorm = MusicRequest.terms(after.summaryText).joined(separator: " ")

        let trackChanged = (!afterTitleNorm.isEmpty && afterTitleNorm != beforeTitleNorm)
            || (!afterSummaryNorm.isEmpty && afterSummaryNorm != beforeSummaryNorm)

        if trackChanged {
            return true
        }

        // If playback transitioned from paused/stopped to playing and the bar does not expose track text,
        // accept the real Play -> Pause transition; if the bar still shows a different previous track, reject.
        if before?.isPlaying == false {
            if afterTitleNorm.isEmpty {
                return true
            }
            if beforeTitleNorm.isEmpty {
                return true
            }
        }

        return false
    }

    private static func barMatchesTrack(
        _ bar: PlaybackBarSnapshot?,
        title: String,
        artists: [String],
        query: String
    ) -> Bool {
        guard let bar else { return false }
        if !bar.trackTitle.isEmpty {
            if MusicRequest.matches(query: title, title: bar.trackTitle, artists: bar.artists) {
                return true
            }
            if MusicRequest.matches(query: query, title: bar.trackTitle, artists: bar.artists) {
                return true
            }
        }
        if !bar.summaryText.isEmpty {
            if MusicRequest.matches(query: title, title: bar.summaryText, artists: []) {
                return true
            }
            if MusicRequest.matches(query: query, title: bar.summaryText, artists: []) {
                return true
            }
        }
        return false
    }

    // MARK: - Off-Main-Thread Bounded AX Scanning

    private struct AXElementBox: @unchecked Sendable {
        let element: AXUIElement
    }

    private struct TrackRowCandidate: Sendable {
        let trackTitle: String
        let artists: [String]
        let buttonLabel: String
        let isPauseButton: Bool
        let isVisible: Bool
        let score: Int
        let buttonFrame: CGRect
        let buttonBox: AXElementBox
        let rowBox: AXElementBox

        var displayName: String {
            if let firstArtist = artists.first, !firstArtist.isEmpty {
                return "\(trackTitle) by \(firstArtist)"
            }
            return trackTitle
        }
    }

    private struct SearchScanResult: Sendable {
        let hasWindow: Bool
        let comboBoxValue: String?
        let candidates: [TrackRowCandidate]
    }

    private struct PlaybackBarSnapshot: Sendable {
        let isPlaying: Bool?
        let buttonLabel: String
        let buttonFrame: CGRect?
        let buttonBox: AXElementBox?
        let barFrame: CGRect?
        let trackTitle: String
        let artists: [String]
        let summaryText: String
        let progressText: String
    }

    private static func runOffMain<T: Sendable>(
        _ work: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try Task.checkCancellation()
        let task = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            return try work()
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private static func scanSearchPage(
        pid: pid_t,
        query: String,
        barFrame: CGRect?
    ) async throws -> SearchScanResult {
        try await runOffMain {
            let axApp = createSpotifyAXApp(pid: pid)
            guard let window = activeSpotifyWindow(axApp: axApp),
                  let windowFrame = axFrame(window),
                  windowFrame.width >= 200, windowFrame.height >= 150 else {
                return SearchScanResult(hasWindow: false, comboBoxValue: nil, candidates: [])
            }

            let displayBounds = activeDisplayBounds()
            let deadline = DispatchTime.now().uptimeNanoseconds + 900_000_000
            let maxNodes = 2_000
            let maxDepth = 34
            let maxRows = 24

            var visited = 0
            var comboValue: String?
            var mainFrame: CGRect?
            var candidates: [TrackRowCandidate] = []

            func walk(_ el: AXUIElement, depth: Int) throws {
                if Task.isCancelled { throw CancellationError() }
                if visited >= maxNodes || depth > maxDepth || DispatchTime.now().uptimeNanoseconds >= deadline {
                    return
                }
                visited += 1

                let role = axString(el, kAXRoleAttribute) ?? ""
                let subrole = axString(el, kAXSubroleAttribute) ?? ""

                // Always skip private library navigation and the bottom complementary bar during search.
                if subrole == "AXLandmarkNavigation" || subrole == "AXLandmarkComplementary" {
                    return
                }
                if shouldSkipPrivateOrIrrelevantLandmark(el) {
                    return
                }

                if subrole == "AXLandmarkMain", mainFrame == nil, let frame = axFrame(el), frame.width > 100, frame.height > 100 {
                    mainFrame = frame
                }

                if comboValue == nil && (role == "AXComboBox" || role == "AXSearchField") {
                    if let val = axString(el, kAXValueAttribute), !val.isEmpty {
                        comboValue = val
                    }
                }

                if role == "AXRow" {
                    if candidates.count < maxRows,
                       let rowCandidate = extractTrackRowCandidate(
                           row: el,
                           query: query,
                           windowFrame: windowFrame,
                           mainFrame: mainFrame,
                           barFrame: barFrame,
                           displayBounds: displayBounds,
                           deadline: deadline
                       ) {
                        candidates.append(rowCandidate)
                    }
                    return
                }

                guard let children = axChildren(el) else { return }
                let limit = subrole == "AXLandmarkMain" ? 120 : 64
                for child in children.prefix(limit) {
                    if visited >= maxNodes || DispatchTime.now().uptimeNanoseconds >= deadline {
                        break
                    }
                    try walk(child, depth: depth + 1)
                }
            }

            try walk(window, depth: 0)
            return SearchScanResult(hasWindow: true, comboBoxValue: comboValue, candidates: candidates)
        }
    }

    private static func extractTrackRowCandidate(
        row: AXUIElement,
        query: String,
        windowFrame: CGRect,
        mainFrame: CGRect?,
        barFrame: CGRect?,
        displayBounds: [CGRect],
        deadline: UInt64
    ) -> TrackRowCandidate? {
        var trackTitle: String?
        var artists: [String] = []
        var playButton: (el: AXUIElement, label: String, isPause: Bool, frame: CGRect)?
        var fallbackTexts: [String] = []
        var rowVisited = 0

        func walkRow(_ el: AXUIElement, depth: Int) {
            if Task.isCancelled || rowVisited >= 90 || depth > 10 || DispatchTime.now().uptimeNanoseconds >= deadline {
                return
            }
            rowVisited += 1

            let role = axString(el, kAXRoleAttribute) ?? ""

            if role == "AXLink" {
                if let urlStr = axURLString(el) {
                    if urlContainsSegment(urlStr, segment: "track") {
                        let text = extractElementText(el)
                        if !text.isEmpty && trackTitle == nil {
                            trackTitle = text
                        }
                        return
                    }
                    if urlContainsSegment(urlStr, segment: "artist") {
                        let text = extractElementText(el)
                        if !text.isEmpty && !artists.contains(text) {
                            artists.append(text)
                        }
                        return
                    }
                    if urlContainsSegment(urlStr, segment: "album")
                        || urlContainsSegment(urlStr, segment: "playlist")
                        || urlContainsSegment(urlStr, segment: "episode")
                        || urlContainsSegment(urlStr, segment: "show") {
                        return
                    }
                }
            } else if role == "AXButton" && playButton == nil {
                if let classified = classifyRowPlaybackButton(el),
                   let frame = axFrame(el) {
                    playButton = (el, classified.label, classified.isPause, frame)
                }
                return
            } else if role == "AXStaticText" {
                if let text = axString(el, kAXValueAttribute) ?? axString(el, kAXTitleAttribute),
                   !text.isEmpty,
                   !isTimestampOrIndex(text) {
                    fallbackTexts.append(text)
                }
                return
            }

            if let children = axChildren(el) {
                for child in children.prefix(32) {
                    walkRow(child, depth: depth + 1)
                }
            }
        }

        walkRow(row, depth: 0)

        guard let button = playButton else { return nil }

        // Require a /track/ link, or at least an /artist/ link plus a track title extracted from the Play button/row.
        let resolvedTitle: String
        if let found = trackTitle, !found.isEmpty {
            resolvedTitle = found
        } else if !artists.isEmpty, let inferred = inferTitleFromPlayButtonLabel(button.label) ?? fallbackTexts.first {
            resolvedTitle = inferred
        } else {
            return nil
        }

        var resolvedArtists = artists
        if resolvedArtists.isEmpty, let inferredArtist = inferArtistFromPlayButtonLabel(button.label) {
            resolvedArtists = [inferredArtist]
        }

        let score = MusicRequest.matchScore(query: query, title: resolvedTitle, artists: resolvedArtists)
        guard score > 0 else { return nil }

        let visible = isButtonFrameVisible(
            button.frame,
            element: button.el,
            windowFrame: windowFrame,
            mainFrame: mainFrame,
            barFrame: barFrame,
            displayBounds: displayBounds
        )

        return TrackRowCandidate(
            trackTitle: resolvedTitle,
            artists: resolvedArtists,
            buttonLabel: button.label,
            isPauseButton: button.isPause,
            isVisible: visible,
            score: score,
            buttonFrame: button.frame,
            buttonBox: AXElementBox(element: button.el),
            rowBox: AXElementBox(element: row)
        )
    }

    private static func scanPlaybackBar(pid: pid_t) async throws -> PlaybackBarSnapshot? {
        try await runOffMain {
            let axApp = createSpotifyAXApp(pid: pid)
            guard let window = activeSpotifyWindow(axApp: axApp),
                  let windowFrame = axFrame(window) else {
                return nil
            }

            let deadline = DispatchTime.now().uptimeNanoseconds + 650_000_000
            let maxNodes = 1_200
            let maxDepth = 26
            var visited = 0
            var candidateBars: [PlaybackBarSnapshot] = []

            func walkForBar(_ el: AXUIElement, depth: Int) throws {
                if Task.isCancelled { throw CancellationError() }
                if visited >= maxNodes || depth > maxDepth || DispatchTime.now().uptimeNanoseconds >= deadline {
                    return
                }
                visited += 1

                let subrole = axString(el, kAXSubroleAttribute) ?? ""
                if subrole == "AXLandmarkNavigation" || subrole == "AXLandmarkMain" {
                    return
                }
                if shouldSkipPrivateOrIrrelevantLandmark(el) {
                    return
                }

                if subrole == "AXLandmarkComplementary" || subrole == "AXLandmarkContentInfo" {
                    if let snap = extractPlaybackBarSnapshot(bar: el, deadline: deadline) {
                        candidateBars.append(snap)
                    }
                    return
                }

                guard let children = axChildren(el) else { return }
                for child in children.prefix(48) {
                    if visited >= maxNodes || DispatchTime.now().uptimeNanoseconds >= deadline {
                        break
                    }
                    try walkForBar(child, depth: depth + 1)
                }
            }

            try walkForBar(window, depth: 0)

            // Prefer the complementary bar that has a real Play/Pause button and sits nearest the bottom of the window.
            let withTransport = candidateBars.filter { $0.isPlaying != nil }
            let pool = withTransport.isEmpty ? candidateBars : withTransport
            return pool.max { lhs, rhs in
                let lhsBottom = lhs.barFrame?.maxY ?? (lhs.buttonFrame?.maxY ?? windowFrame.minY)
                let rhsBottom = rhs.barFrame?.maxY ?? (rhs.buttonFrame?.maxY ?? windowFrame.minY)
                return lhsBottom < rhsBottom
            }
        }
    }

    private static func extractPlaybackBarSnapshot(bar: AXUIElement, deadline: UInt64) -> PlaybackBarSnapshot? {
        let barFrame = axFrame(bar)
        var isPlaying: Bool?
        var buttonLabel = ""
        var buttonFrame: CGRect?
        var buttonBox: AXElementBox?
        var trackTitle = ""
        var artists: [String] = []
        var summaryParts: [String] = []
        var progressText = ""
        var visited = 0

        func walkBar(_ el: AXUIElement, depth: Int) {
            if Task.isCancelled || visited >= 350 || depth > 14 || DispatchTime.now().uptimeNanoseconds >= deadline {
                return
            }
            visited += 1

            let role = axString(el, kAXRoleAttribute) ?? ""

            if role == "AXButton" {
                if isPlaying == nil, let transport = classifyBarTransportButton(el) {
                    isPlaying = transport.isPause
                    buttonLabel = transport.label
                    buttonFrame = axFrame(el)
                    buttonBox = AXElementBox(element: el)
                }
                return
            }

            if role == "AXLink" {
                let urlStr = axURLString(el) ?? ""
                let text = extractElementText(el)
                let desc = axString(el, kAXDescriptionAttribute) ?? ""

                if urlContainsSegment(urlStr, segment: "artist") {
                    if !text.isEmpty && !artists.contains(text) {
                        artists.append(text)
                        summaryParts.append(text)
                    }
                } else if urlContainsSegment(urlStr, segment: "track") || urlContainsSegment(urlStr, segment: "album") {
                    if !text.isEmpty {
                        if trackTitle.isEmpty { trackTitle = text }
                        summaryParts.append(text)
                    }
                }

                if !desc.isEmpty {
                    let lowerDesc = desc.lowercased()
                    if lowerDesc.hasPrefix("now playing:") || lowerDesc.hasPrefix("reproduciendo:") {
                        summaryParts.append(desc)
                        if trackTitle.isEmpty {
                            let stripped = desc.replacingOccurrences(
                                of: #"^(?:now playing|reproduciendo)\s*:\s*"#,
                                with: "",
                                options: [.regularExpression, .caseInsensitive]
                            )
                            if !stripped.isEmpty { trackTitle = stripped }
                        }
                    }
                }
                return
            }

            if role == "AXSlider" && progressText.isEmpty {
                let desc = (axString(el, kAXDescriptionAttribute) ?? axString(el, kAXTitleAttribute) ?? "").lowercased()
                let valDesc = axString(el, kAXValueDescriptionAttribute) ?? axString(el, kAXValueAttribute) ?? ""
                if desc.contains("progress") || desc.contains("progreso") || valDesc.contains(":") {
                    progressText = valDesc
                }
                return
            }

            if role == "AXStaticText" {
                if let text = axString(el, kAXValueAttribute) ?? axString(el, kAXTitleAttribute),
                   !text.isEmpty,
                   !isTimestampOrIndex(text) {
                    summaryParts.append(text)
                }
                return
            }

            if let children = axChildren(el) {
                for child in children.prefix(40) {
                    walkBar(child, depth: depth + 1)
                }
            }
        }

        walkBar(bar, depth: 0)

        guard isPlaying != nil || !trackTitle.isEmpty || !artists.isEmpty else {
            return nil
        }

        let summary = summaryParts.joined(separator: " ")
        return PlaybackBarSnapshot(
            isPlaying: isPlaying,
            buttonLabel: buttonLabel,
            buttonFrame: buttonFrame,
            buttonBox: buttonBox,
            barFrame: barFrame,
            trackTitle: trackTitle,
            artists: artists,
            summaryText: summary,
            progressText: progressText
        )
    }

    // MARK: - Pre-Click Revalidation & AX Hit Test

    private static func revalidateButtonBeforeClick(
        pid: pid_t,
        buttonBox: AXElementBox,
        rowBox: AXElementBox?,
        expectedCenter: CGPoint,
        expectPlayAction: Bool
    ) async throws -> CGPoint {
        try await runOffMain {
            let button = buttonBox.element
            var buttonPid: pid_t = 0
            guard AXUIElementGetPid(button, &buttonPid) == .success, buttonPid == pid else {
                throw SpotifyControllerError.targetInvalidated("Button no longer belongs to Spotify.")
            }

            guard axString(button, kAXRoleAttribute) == "AXButton" else {
                throw SpotifyControllerError.targetInvalidated("Target element is no longer a button.")
            }
            if axBool(button, kAXEnabledAttribute) == false || axBool(button, "AXHidden") == true {
                throw SpotifyControllerError.targetInvalidated("Button is disabled or hidden.")
            }

            // Confirm the button action did not flip unexpectedly during the 210 ms cursor travel.
            if rowBox != nil {
                guard let classified = classifyRowPlaybackButton(button) else {
                    throw SpotifyControllerError.targetInvalidated("Row button label changed.")
                }
                if expectPlayAction && classified.isPause {
                    throw SpotifyControllerError.targetInvalidated("Track already switched to play/pause state.")
                }
                if !expectPlayAction && !classified.isPause {
                    throw SpotifyControllerError.targetInvalidated("Row button is no longer Pause.")
                }
            } else {
                guard let classified = classifyBarTransportButton(button) else {
                    throw SpotifyControllerError.targetInvalidated("Bottom bar button changed.")
                }
                if expectPlayAction && classified.isPause {
                    throw SpotifyControllerError.targetInvalidated("Spotify already started playing before the click.")
                }
                if !expectPlayAction && !classified.isPause {
                    throw SpotifyControllerError.targetInvalidated("Spotify already paused before the click.")
                }
            }

            guard let freshFrame = axFrame(button), freshFrame.width >= 6, freshFrame.height >= 6 else {
                throw SpotifyControllerError.targetInvalidated("Button no longer has a valid on-screen size.")
            }

            let freshCenter = CGPoint(x: freshFrame.midX, y: freshFrame.midY)
            let drift = hypot(freshCenter.x - expectedCenter.x, freshCenter.y - expectedCenter.y)
            let maxAllowedDrift = max(18.0, freshFrame.height * 0.85)
            guard drift <= maxAllowedDrift else {
                throw SpotifyControllerError.targetInvalidated("Button moved before clicking.")
            }

            let axApp = createSpotifyAXApp(pid: pid)
            guard let window = activeSpotifyWindow(axApp: axApp),
                  let windowFrame = axFrame(window),
                  windowFrame.insetBy(dx: 2, dy: 2).contains(freshCenter) else {
                throw SpotifyControllerError.targetInvalidated("Button moved outside Spotify's visible window.")
            }

            let displays = activeDisplayBounds()
            guard displays.contains(where: { $0.contains(freshCenter) }) else {
                throw SpotifyControllerError.targetInvalidated("Button moved outside screen bounds.")
            }

            // System-wide AX hit test at the exact click coordinate.
            let systemWide = AXUIElementCreateSystemWide()
            var hitRef: AXUIElement?
            let hitStatus = AXUIElementCopyElementAtPosition(
                systemWide,
                Float(freshCenter.x),
                Float(freshCenter.y),
                &hitRef
            )
            guard hitStatus == .success, let hit = hitRef else {
                throw SpotifyControllerError.targetInvalidated("Could not verify the element under the cursor.")
            }

            var hitPid: pid_t = 0
            guard AXUIElementGetPid(hit, &hitPid) == .success, hitPid == pid else {
                throw SpotifyControllerError.targetInvalidated("Another window is covering Spotify's button.")
            }

            guard isAcceptableHitTestResult(hit: hit, targetButton: button, targetRow: rowBox?.element) else {
                throw SpotifyControllerError.targetInvalidated("Accessibility hit test points to a different element.")
            }

            return freshCenter
        }
    }

    private static func isAcceptableHitTestResult(
        hit: AXUIElement,
        targetButton: AXUIElement,
        targetRow: AXUIElement?
    ) -> Bool {
        if CFEqual(hit, targetButton) {
            return true
        }

        // Reject immediately if hit is a different clickable link or button.
        let hitRole = axString(hit, kAXRoleAttribute) ?? ""
        if hitRole == "AXLink" || hitRole == "AXButton" {
            return false
        }

        // Walk up from hit: if targetButton is an ancestor (e.g. inner SVG/image), it's a direct hit.
        // If we hit a DIFFERENT button or link before reaching targetButton, reject!
        var current: AXUIElement? = hit
        var matchedRow = false
        for _ in 0..<10 {
            guard let parent = current.flatMap({ axParent($0) }) else { break }
            if CFEqual(parent, targetButton) {
                return true
            }
            let parentRole = axString(parent, kAXRoleAttribute) ?? ""
            if parentRole == "AXButton" || parentRole == "AXLink" {
                return false
            }
            if let targetRow, CFEqual(parent, targetRow) {
                matchedRow = true
                break
            }
            current = parent
        }

        // In Chromium/Spotify rows, a hover-revealed Play button may sit inside a row cell container
        // that answers hit-test until hover occurs. Allow it only when confirmed inside the exact target row
        // and not hitting any unrelated button/link.
        if matchedRow {
            return true
        }

        // Also allow when hit is an immediate wrapper parent of targetButton (within 3 levels).
        var btnAncestor: AXUIElement? = targetButton
        for _ in 0..<3 {
            guard let parent = btnAncestor.flatMap({ axParent($0) }) else { break }
            if CFEqual(parent, hit) {
                return true
            }
            btnAncestor = parent
        }

        return false
    }

    // MARK: - Candidate Ranking & Query Helpers

    private static func pickBestVisibleCandidate(from candidates: [TrackRowCandidate]) -> TrackRowCandidate? {
        let visible = candidates.filter(\.isVisible)
        return pickBestCandidate(from: visible)
    }

    private static func pickBestCandidate(from candidates: [TrackRowCandidate]) -> TrackRowCandidate? {
        candidates.max { lhs, rhs in
            if lhs.isVisible != rhs.isVisible {
                return !lhs.isVisible && rhs.isVisible
            }
            if lhs.score != rhs.score {
                return lhs.score < rhs.score
            }
            // Prefer the topmost row on screen when scores tie.
            return lhs.buttonFrame.minY > rhs.buttonFrame.minY
        }
    }

    private static func spotifySearchURL(for query: String) -> URL? {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        guard let encoded = query.addingPercentEncoding(withAllowedCharacters: allowed), !encoded.isEmpty else {
            return nil
        }
        return URL(string: "spotify:search:\(encoded)")
    }

    private static func comboBoxMatchesQuery(_ rawValue: String, query: String) -> Bool {
        let plusAsSpace = rawValue.replacingOccurrences(of: "+", with: " ")
        let decoded = plusAsSpace.removingPercentEncoding ?? plusAsSpace
        let comboTerms = MusicRequest.terms(decoded)
        let queryTerms = MusicRequest.terms(query)
        guard !queryTerms.isEmpty, !comboTerms.isEmpty else { return false }
        if comboTerms == queryTerms { return true }
        let comboSet = Set(comboTerms)
        return queryTerms.allSatisfy(comboSet.contains)
    }

    // MARK: - Button & Text Classification Helpers

    private static func classifyRowPlaybackButton(_ el: AXUIElement) -> (label: String, isPause: Bool)? {
        let labels = [
            axString(el, kAXDescriptionAttribute),
            axString(el, kAXTitleAttribute)
        ].compactMap { $0 }.filter { !$0.isEmpty }

        for raw in labels {
            let folded = raw.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
                .trimmingCharacters(in: .whitespacesAndNewlines)

            if folded.hasPrefix("play ") || folded == "play" {
                if folded.hasPrefix("play next") || folded.hasPrefix("play queue") || folded.hasPrefix("playlist") {
                    continue
                }
                return (raw, false)
            }
            if folded.hasPrefix("reproducir ") || folded == "reproducir" {
                if folded.hasPrefix("reproducir a continuacion") {
                    continue
                }
                return (raw, false)
            }
            if folded.hasPrefix("pause ") || folded == "pause" {
                return (raw, true)
            }
            if folded.hasPrefix("pausar ") || folded == "pausar" {
                return (raw, true)
            }
        }
        return nil
    }

    private static func classifyBarTransportButton(_ el: AXUIElement) -> (label: String, isPause: Bool)? {
        let labels = [
            axString(el, kAXDescriptionAttribute),
            axString(el, kAXTitleAttribute)
        ].compactMap { $0 }.filter { !$0.isEmpty }

        for raw in labels {
            let folded = raw.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if folded == "play" || folded == "reproducir" {
                return (raw, false)
            }
            if folded == "pause" || folded == "pausar" || folded == "pausa" {
                return (raw, true)
            }
        }
        return nil
    }

    private static func inferTitleFromPlayButtonLabel(_ label: String) -> String? {
        var text = label.replacingOccurrences(
            of: #"^(?:play|pause|reproducir|pausar)\s+"#,
            with: "",
            options: [.regularExpression, .caseInsensitive]
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        if let range = text.range(of: #"\s+(?:by|de)\s+"#, options: [.regularExpression, .caseInsensitive]) {
            text = String(text[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return text.isEmpty ? nil : text
    }

    private static func inferArtistFromPlayButtonLabel(_ label: String) -> String? {
        let stripped = label.replacingOccurrences(
            of: #"^(?:play|pause|reproducir|pausar)\s+"#,
            with: "",
            options: [.regularExpression, .caseInsensitive]
        )
        guard let range = stripped.range(of: #"\s+(?:by|de)\s+"#, options: [.regularExpression, .caseInsensitive]) else {
            return nil
        }
        let artist = String(stripped[range.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        return artist.isEmpty ? nil : artist
    }

    private static func shouldSkipPrivateOrIrrelevantLandmark(_ el: AXUIElement) -> Bool {
        let labels = [
            axString(el, kAXDescriptionAttribute),
            axString(el, kAXTitleAttribute)
        ].compactMap { $0?.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil) }

        for label in labels {
            if label.hasPrefix("your library")
                || label.hasPrefix("tu biblioteca")
                || label.hasPrefix("biblioteca")
                || label.hasPrefix("friends")
                || label.hasPrefix("friend activity")
                || label.hasPrefix("actividad de amigos") {
                return true
            }
        }
        return false
    }

    private static func isTimestampOrIndex(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.range(of: #"^-?\d+:\d{2}(?::\d{2})?$"#, options: .regularExpression) != nil {
            return true
        }
        if trimmed.range(of: #"^\d+$"#, options: .regularExpression) != nil {
            return true
        }
        return false
    }

    private static func isButtonFrameVisible(
        _ frame: CGRect,
        element: AXUIElement,
        windowFrame: CGRect,
        mainFrame: CGRect?,
        barFrame: CGRect?,
        displayBounds: [CGRect]
    ) -> Bool {
        guard frame.width >= 6, frame.height >= 6 else { return false }
        if axBool(element, kAXEnabledAttribute) == false || axBool(element, "AXHidden") == true {
            return false
        }
        let center = CGPoint(x: frame.midX, y: frame.midY)
        guard windowFrame.insetBy(dx: 4, dy: 4).contains(center) else { return false }
        if let mainFrame, !mainFrame.contains(center) {
            return false
        }
        if let barFrame, barFrame.contains(center) {
            return false
        }
        return displayBounds.contains { $0.contains(center) }
    }

    // MARK: - Low-Level AX Utilities

    private static func createSpotifyAXApp(pid: pid_t) -> AXUIElement {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.35)
        return app
    }

    private static func activeSpotifyWindow(axApp: AXUIElement) -> AXUIElement? {
        for attr in [kAXFocusedWindowAttribute, kAXMainWindowAttribute] {
            var ref: CFTypeRef?
            if AXUIElementCopyAttributeValue(axApp, attr as CFString, &ref) == .success, let ref {
                let win = ref as! AXUIElement
                if axBool(win, kAXMinimizedAttribute) != true,
                   let frame = axFrame(win),
                   frame.width >= 200, frame.height >= 150 {
                    return win
                }
            }
        }

        var winsRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &winsRef) == .success,
           let wins = winsRef as? [AXUIElement] {
            for win in wins {
                if axBool(win, kAXMinimizedAttribute) != true,
                   let frame = axFrame(win),
                   frame.width >= 200, frame.height >= 150 {
                    return win
                }
            }
        }
        return nil
    }

    private static func axString(_ el: AXUIElement, _ attr: String) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &ref) == .success,
              let str = ref as? String else {
            return nil
        }
        let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func axBool(_ el: AXUIElement, _ attr: String) -> Bool? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, attr as CFString, &ref) == .success, let ref else {
            return nil
        }
        if let b = ref as? Bool { return b }
        if let n = ref as? NSNumber { return n.boolValue }
        return nil
    }

    private static func axURLString(_ el: AXUIElement) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXURLAttribute as CFString, &ref) == .success, let ref else {
            return nil
        }
        if let url = ref as? URL { return url.absoluteString }
        if let str = ref as? String { return str }
        return nil
    }

    private static func urlContainsSegment(_ urlString: String, segment: String) -> Bool {
        if let url = URL(string: urlString), url.pathComponents.contains(segment) {
            return true
        }
        return urlString.contains("/\(segment)/") || urlString.contains(":\(segment):")
    }

    private static func axChildren(_ el: AXUIElement) -> [AXUIElement]? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXChildrenAttribute as CFString, &ref) == .success else {
            return nil
        }
        return ref as? [AXUIElement]
    }

    private static func axParent(_ el: AXUIElement) -> AXUIElement? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXParentAttribute as CFString, &ref) == .success, let ref else {
            return nil
        }
        return (ref as! AXUIElement)
    }

    private static func axFrame(_ el: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posVal = posRef, let sizeVal = sizeRef else {
            return nil
        }
        var pt = CGPoint.zero
        var sz = CGSize.zero
        guard AXValueGetValue(posVal as! AXValue, .cgPoint, &pt),
              AXValueGetValue(sizeVal as! AXValue, .cgSize, &sz) else {
            return nil
        }
        return CGRect(origin: pt, size: sz)
    }

    private static func extractElementText(_ el: AXUIElement, depth: Int = 0) -> String {
        if let title = axString(el, kAXTitleAttribute), !title.isEmpty {
            return title
        }
        if let val = axString(el, kAXValueAttribute), !val.isEmpty {
            return val
        }
        if let desc = axString(el, kAXDescriptionAttribute), !desc.isEmpty {
            return desc
        }
        guard depth < 3, let children = axChildren(el) else { return "" }
        var parts: [String] = []
        for child in children.prefix(8) {
            let text = extractElementText(child, depth: depth + 1)
            if !text.isEmpty { parts.append(text) }
        }
        return parts.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func activeDisplayBounds() -> [CGRect] {
        var count: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &count) == .success, count > 0 else {
            return [CGDisplayBounds(CGMainDisplayID())]
        }
        var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
        guard CGGetActiveDisplayList(count, &ids, &count) == .success else {
            return [CGDisplayBounds(CGMainDisplayID())]
        }
        return ids.prefix(Int(count)).map { CGDisplayBounds($0) }
    }
}
