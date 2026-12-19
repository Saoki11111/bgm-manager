// BGM Manager - menu bar BGM player (rewritten 2026-12-19)
//
// Design: YouTube is touched only when a song is added (audio-only download
// into a local cache) or when a live stream is played (URL resolution).
// Normal playback is a local file through AVPlayer, so it starts instantly
// and cannot break because YouTube changed its player again. mpv and
// Homebrew are no longer needed; yt-dlp / deno are maintained by the app.

import Cocoa
import AVFoundation

// MARK: - Song model

struct Song: Codable {
    var label: String
    var url: String
    var videoID: String?
    var isLive: Bool
    var direct: Bool      // non-YouTube direct link (mp3 / m4a / HLS)
    var checked: Bool     // metadata (id / is_live) already fetched
    var duration: Double?

    init(label: String, url: String, videoID: String? = nil, isLive: Bool = false,
         direct: Bool = false, checked: Bool = false, duration: Double? = nil) {
        self.label = label
        self.url = url
        self.videoID = videoID
        self.isLive = isLive
        self.direct = direct
        self.checked = checked
        self.duration = duration
    }

    enum CodingKeys: String, CodingKey {
        case label, url, videoID, isLive, direct, checked, duration
    }

    // Tolerates the old [{label, url}] format so an old list migrates as-is.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        url = try c.decode(String.self, forKey: .url)
        label = try c.decodeIfPresent(String.self, forKey: .label) ?? url
        videoID = try c.decodeIfPresent(String.self, forKey: .videoID)
        isLive = try c.decodeIfPresent(Bool.self, forKey: .isLive) ?? false
        direct = try c.decodeIfPresent(Bool.self, forKey: .direct) ?? false
        checked = try c.decodeIfPresent(Bool.self, forKey: .checked) ?? false
        duration = try c.decodeIfPresent(Double.self, forKey: .duration)
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(label, forKey: .label)
        try c.encode(url, forKey: .url)
        try c.encodeIfPresent(videoID, forKey: .videoID)
        try c.encode(isLive, forKey: .isLive)
        try c.encode(direct, forKey: .direct)
        try c.encode(checked, forKey: .checked)
        try c.encodeIfPresent(duration, forKey: .duration)
    }
}

struct Metadata {
    var videoID: String?
    var title: String?
    var isLive: Bool
    var duration: Double?
}

// MARK: - App delegate

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private var statusMenu: NSMenu?
    private var songs: [Song] = []

    // Playback state
    private var player: AVPlayer?
    private var currentIndex: Int?
    private var currentTitle: String?
    private var currentIsStream = false   // live / HLS: cannot seek-loop
    private var shuffleLoop = false
    private var paused = false
    private var startedAt: Date?
    private var playerStartedAt: Date?
    private var pausedAt: Date?
    private var accumulatedPaused: TimeInterval = 0
    private var streamRetryUsed = false
    private var playGeneration = 0
    private var endObserver: NSObjectProtocol?
    private var failObserver: NSObjectProtocol?
    private var statusObservation: NSKeyValueObservation?

    // Crossfade loop (local cache files only): near the end of the track a
    // second player starts the same file from the top and the volumes
    // cross, so the loop has no gap. The fade player becomes the main
    // player when the fade completes, so every loop crossfades.
    private var currentLocalURL: URL?    // set only for cached files
    private var fadePlayer: AVPlayer?
    private var fadeStatusObservation: NSKeyValueObservation?
    private var crossfadeCheckTimer: Timer?
    private var fadeTimer: Timer?
    private var fadeDuration: TimeInterval = 6
    private var fadeProgress: Double = 0

    // Timer (default: 3 hours, looping)
    private var timerEnabled = true
    private var timerDuration: TimeInterval = 10800
    private var stopTimer: Timer?
    private var refreshTimer: Timer?

    // Background work (yt-dlp / downloads). Serial so tools never race.
    private let workQueue = DispatchQueue(label: "local.bgm-manager.work")
    private var busyMessage: String?
    private var toolsBusy = false
    private var toolWaiters: [(Bool, String?) -> Void] = []

    // Menu items updated once a second while playback runs.
    private var nowPlayingItem: NSMenuItem?
    private var remainingItem: NSMenuItem?
    private var progressItem: NSMenuItem?

    // MARK: Paths

    private var supportDir: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let dir = base.appendingPathComponent("BGMManager", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
    private var songsURL: URL { supportDir.appendingPathComponent("songs.json") }
    private var cacheDir: URL {
        let dir = supportDir.appendingPathComponent("cache", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
    private var binDir: URL {
        let dir = supportDir.appendingPathComponent("bin", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func cacheURL(for videoID: String) -> URL {
        let safe = videoID.unicodeScalars.filter {
            CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_"
        }
        return cacheDir.appendingPathComponent(String(String.UnicodeScalarView(safe)) + ".m4a")
    }

    private func isCached(_ song: Song) -> Bool {
        guard let id = song.videoID ?? Self.videoID(from: song.url) else { return false }
        return FileManager.default.fileExists(atPath: cacheURL(for: id).path)
    }

    // MARK: Lifecycle

    func applicationDidFinishLaunching(_ notification: Notification) {
        setupMainMenu()
        loadSongs()
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.title = "♫"
        // Left click toggles playback; right click (or Control-click) opens
        // the menu. statusItem.menu stays nil so a left click never opens it.
        if let button = statusItem.button {
            button.target = self
            button.action = #selector(statusButtonClicked)
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        }
        rebuildMenu()
        let timer = Timer(timeInterval: 1, target: self, selector: #selector(refreshTick),
                          userInfo: nil, repeats: true)
        RunLoop.main.add(timer, forMode: .common)
        refreshTimer = timer
        // Keep yt-dlp / deno fresh in the background; local playback never
        // waits for this.
        ensureTools(force: false) { _, _ in }
    }

    func applicationWillTerminate(_ notification: Notification) {
        stopPlayback()
    }

    private func setupMainMenu() {
        // Needed so Cmd+V works inside the Add URL / Rename text fields.
        let mainMenu = NSMenu(title: "")
        let editItem = NSMenuItem(title: "Edit", action: nil, keyEquivalent: "")
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(NSMenuItem(title: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x"))
        editMenu.addItem(NSMenuItem(title: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c"))
        editMenu.addItem(NSMenuItem(title: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v"))
        editMenu.addItem(NSMenuItem(title: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a"))
        editItem.submenu = editMenu
        mainMenu.addItem(editItem)
        NSApp.mainMenu = mainMenu
    }

    // MARK: Song list storage / migration

    private func loadSongs() {
        if let data = try? Data(contentsOf: songsURL),
           let decoded = try? JSONDecoder().decode([Song].self, from: data) {
            songs = decoded.filter { !$0.url.isEmpty }
            return
        }
        // First launch of the new version: adopt the old data/bgm-list.json
        // if it can be found in a usual place.
        var candidates: [URL] = []
        if let repo = Bundle.main.object(forInfoDictionaryKey: "RepositoryPath") as? String {
            candidates.append(URL(fileURLWithPath: repo).appendingPathComponent("data/bgm-list.json"))
        }
        let home = FileManager.default.homeDirectoryForCurrentUser
        for rel in ["workspace/bgm-manager", "bgm-manager", "Documents/bgm-manager", "Developer/bgm-manager"] {
            candidates.append(home.appendingPathComponent(rel).appendingPathComponent("data/bgm-list.json"))
        }
        for candidate in candidates {
            if let data = try? Data(contentsOf: candidate),
               let decoded = try? JSONDecoder().decode([Song].self, from: data),
               !decoded.isEmpty {
                songs = decoded.filter { !$0.url.isEmpty }
                saveSongs()
                return
            }
        }
        songs = []
        saveSongs()
    }

    private func saveSongs() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted]
        if let data = try? encoder.encode(songs) {
            try? data.write(to: songsURL, options: [.atomic])
        }
    }

    // MARK: Menu

    private func menuItem(_ title: String, symbol: String, action: Selector?) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        if let image = NSImage(systemSymbolName: symbol, accessibilityDescription: title) {
            image.isTemplate = true
            item.image = image
        }
        return item
    }

    private func rebuildMenu() {
        let menu = NSMenu()
        menu.autoenablesItems = false
        nowPlayingItem = nil
        remainingItem = nil
        progressItem = nil

        if let busy = busyMessage {
            let item = NSMenuItem(title: busy, action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
            menu.addItem(.separator())
        }

        if currentTitle != nil {
            nowPlayingItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
            nowPlayingItem?.isEnabled = false
            menu.addItem(nowPlayingItem!)
            remainingItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
            remainingItem?.isEnabled = false
            menu.addItem(remainingItem!)
            progressItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
            progressItem?.isEnabled = false
            menu.addItem(progressItem!)
            menu.addItem(.separator())
        }

        let shuffle = menuItem("Shuffle", symbol: "shuffle", action: #selector(playShuffle))
        shuffle.isEnabled = !songs.isEmpty
        menu.addItem(shuffle)

        let songsItem = menuItem("Songs", symbol: "music.note.list", action: nil)
        songsItem.submenu = songsMenu()
        songsItem.isEnabled = !songs.isEmpty
        menu.addItem(songsItem)

        let editItem = menuItem("Edit Songs", symbol: "slider.horizontal.3", action: nil)
        editItem.submenu = editSongsMenu()
        editItem.isEnabled = !songs.isEmpty
        menu.addItem(editItem)

        menu.addItem(.separator())

        let durationTitle = timerEnabled ? formatDurationLabel(timerDuration) : "Auto"
        let durationItem = menuItem(durationTitle, symbol: "timer", action: nil)
        durationItem.submenu = durationMenu()
        menu.addItem(durationItem)

        let pauseItem = menuItem(paused ? "Play" : "Pause",
                                 symbol: paused ? "play.fill" : "pause.fill",
                                 action: #selector(togglePause))
        pauseItem.isEnabled = player != nil
        menu.addItem(pauseItem)

        let stopItem = menuItem("Stop", symbol: "stop.fill", action: #selector(stopAction))
        stopItem.isEnabled = player != nil || busyMessage != nil
        menu.addItem(stopItem)

        menu.addItem(.separator())
        menu.addItem(menuItem("Add URL...", symbol: "plus", action: #selector(addURL)))
        menu.addItem(menuItem("Quit", symbol: "power", action: #selector(quit)))

        statusMenu = menu
        updateStatusTitle()
        updatePlaybackMenuItems()
    }

    /// Left click: pause / resume, or start a shuffle pick when idle.
    /// Right click or Control-click: show the menu.
    @objc private func statusButtonClicked() {
        let event = NSApp.currentEvent
        let wantsMenu = event?.type == .rightMouseUp
            || event?.modifierFlags.contains(.control) == true
        if wantsMenu {
            rebuildMenu()
            statusItem.menu = statusMenu
            statusItem.button?.performClick(nil)
            statusItem.menu = nil
            return
        }
        if player != nil {
            togglePause()
        } else if busyMessage == nil {
            playShuffle()
        }
    }

    private func songsMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        if songs.isEmpty {
            let empty = NSMenuItem(title: "No songs", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
            return menu
        }
        for (index, song) in songs.enumerated() {
            var title = song.label
            if song.isLive {
                title += " · live"
            } else if !song.direct && !isCached(song) {
                title += " · not downloaded"
            }
            let item = NSMenuItem(title: title, action: #selector(playSongItem(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = NSNumber(value: index)
            item.state = (index == currentIndex) ? .on : .off
            menu.addItem(item)
        }
        return menu
    }

    private func editSongsMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        if songs.isEmpty {
            let empty = NSMenuItem(title: "No songs", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            menu.addItem(empty)
            return menu
        }
        for (index, song) in songs.enumerated() {
            let item = NSMenuItem(title: song.label, action: nil, keyEquivalent: "")
            let submenu = NSMenu()
            submenu.autoenablesItems = false
            let rename = NSMenuItem(title: "Rename...", action: #selector(renameSongItem(_:)), keyEquivalent: "")
            rename.target = self
            rename.representedObject = NSNumber(value: index)
            submenu.addItem(rename)
            let delete = NSMenuItem(title: "Delete...", action: #selector(deleteSongItem(_:)), keyEquivalent: "")
            delete.target = self
            delete.representedObject = NSNumber(value: index)
            submenu.addItem(delete)
            item.submenu = submenu
            menu.addItem(item)
        }
        return menu
    }

    private func durationMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        let auto = NSMenuItem(title: "Auto", action: #selector(chooseDuration(_:)), keyEquivalent: "")
        auto.target = self
        auto.representedObject = NSNumber(value: 0)
        auto.state = timerEnabled ? .off : .on
        menu.addItem(auto)
        menu.addItem(.separator())
        for (title, seconds) in [("1 hour", 3600), ("2 hours", 7200), ("3 hours", 10800)] {
            let item = NSMenuItem(title: title, action: #selector(chooseDuration(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = NSNumber(value: seconds)
            item.state = (timerEnabled && timerDuration == TimeInterval(seconds)) ? .on : .off
            menu.addItem(item)
        }
        return menu
    }

    // MARK: Status display

    @objc private func refreshTick() {
        updateStatusTitle()
        updatePlaybackMenuItems()
        // A stream that survived a minute earns a fresh retry budget.
        if let since = playerStartedAt, Date().timeIntervalSince(since) > 60 {
            streamRetryUsed = false
        }
    }

    private func progressPercent() -> Int {
        let total: TimeInterval
        let elapsed: TimeInterval
        if timerEnabled {
            total = timerDuration
            elapsed = playbackElapsed()
        } else if let item = player?.currentItem {
            let duration = item.duration.seconds
            guard duration.isFinite, duration > 0 else { return 0 }
            total = duration
            elapsed = item.currentTime().seconds
        } else {
            return 0
        }
        guard total > 0 else { return 0 }
        return Int((min(max(elapsed, 0), total) / total * 100).rounded())
    }

    private func updateStatusTitle() {
        guard let button = statusItem?.button else { return }
        if busyMessage != nil {
            button.title = "♫ ↓"
        } else if currentTitle != nil {
            // Two marks only. While playing the second mark shows rough
            // progress (◔ <25%, ◑ <50%, ◕ <75%, ● after that); paused is ❚❚.
            if paused {
                button.title = "♫ ❚❚"
            } else {
                let percent = progressPercent()
                let glyph = percent < 25 ? "◔" : percent < 50 ? "◑" : percent < 75 ? "◕" : "●"
                button.title = "♫ \(glyph)"
            }
        } else {
            button.title = "♫"
        }
    }

    private func updatePlaybackMenuItems() {
        guard let title = currentTitle else { return }
        let elapsed = playbackElapsed()
        var position: TimeInterval = elapsed
        var mediaDuration: TimeInterval = 0
        if let item = player?.currentItem {
            let pos = item.currentTime().seconds
            if pos.isFinite { position = pos }
            let dur = item.duration.seconds
            if dur.isFinite && dur > 0 { mediaDuration = dur }
        }
        nowPlayingItem?.title = "Playing: \(title)" + (paused ? " (paused)" : "")
        if timerEnabled {
            let remaining = max(0, timerDuration - elapsed)
            remainingItem?.title = "Time: \(formatTime(elapsed)) / \(formatTime(timerDuration))"
                + "  \(progressPercent())%  Left: \(formatTime(remaining))"
        } else {
            let total = mediaDuration > 0 ? formatTime(mediaDuration) : "--:--"
            remainingItem?.title = "Time: \(formatTime(position)) / \(total)  \(progressPercent())%"
        }
        if currentIsStream {
            progressItem?.title = "Track: live"
        } else if mediaDuration > 0 {
            progressItem?.title = "Track: \(formatTime(position)) / \(formatTime(mediaDuration))"
        } else {
            progressItem?.title = "Track: \(formatTime(position))"
        }
    }

    private func playbackElapsed() -> TimeInterval {
        guard let startedAt = startedAt else { return 0 }
        var elapsed = Date().timeIntervalSince(startedAt) - accumulatedPaused
        if let pausedAt = pausedAt {
            elapsed -= Date().timeIntervalSince(pausedAt)
        }
        return max(0, elapsed)
    }

    private func formatTime(_ value: TimeInterval) -> String {
        let seconds = max(0, Int(value))
        let hours = seconds / 3600
        let minutes = (seconds % 3600) / 60
        let rest = seconds % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, rest)
        }
        return String(format: "%02d:%02d", minutes, rest)
    }

    private func formatDurationLabel(_ value: TimeInterval) -> String {
        let seconds = Int(value)
        if seconds % 3600 == 0 {
            let hours = seconds / 3600
            return hours == 1 ? "1 hour" : "\(hours) hours"
        }
        return formatTime(value)
    }

    // MARK: Playback

    private var loopCurrent: Bool { timerEnabled || shuffleLoop }

    @objc private func playShuffle() {
        guard !songs.isEmpty else { return }
        let index = Int.random(in: 0..<songs.count)
        shuffleLoop = true
        playSong(at: index)
    }

    @objc private func playSongItem(_ sender: NSMenuItem) {
        guard let index = (sender.representedObject as? NSNumber)?.intValue,
              songs.indices.contains(index) else { return }
        shuffleLoop = false
        playSong(at: index)
    }

    private func playSong(at index: Int) {
        playGeneration += 1
        let generation = playGeneration
        teardownPlayer()
        currentIndex = index
        currentTitle = songs[index].label
        currentIsStream = false
        paused = false
        pausedAt = nil
        accumulatedPaused = 0
        startedAt = nil
        streamRetryUsed = false
        busyMessage = nil
        prepareAndPlay(index: index, generation: generation, liveAttempt: 0)
        rebuildMenu()
    }

    /// Routes a song to local file / direct link / live resolution,
    /// downloading first when needed. Never fails silently.
    private func prepareAndPlay(index: Int, generation: Int, liveAttempt: Int) {
        guard songs.indices.contains(index) else { return }
        let song = songs[index]

        if song.direct {
            let isHLS = URL(string: song.url)?.pathExtension.lowercased() == "m3u8"
            if let url = URL(string: song.url) {
                startPlayer(url: url, isStream: isHLS, generation: generation)
            } else {
                failPlayback("Invalid URL: \(song.url)", generation: generation)
            }
            return
        }

        if song.checked && !song.isLive && isCached(song),
           let id = song.videoID ?? Self.videoID(from: song.url) {
            startPlayer(url: cacheURL(for: id), isStream: false, isLocalCache: true,
                        generation: generation)
            return
        }

        // Needs yt-dlp: metadata first if unknown, then download or resolve.
        busyMessage = song.isLive ? "Resolving live stream…" : "Downloading: \(song.label)"
        rebuildMenu()
        ensureTools(force: false) { [weak self] ok, error in
            guard let self = self, generation == self.playGeneration else { return }
            guard ok else {
                self.failPlayback(error ?? "Could not prepare yt-dlp.", generation: generation)
                return
            }
            self.workQueue.async { [weak self] in
                guard let self = self else { return }
                var song = song
                if !song.checked {
                    let (metadata, metaError) = self.fetchMetadata(url: song.url)
                    guard let metadata = metadata else {
                        DispatchQueue.main.async {
                            self.failPlayback(metaError ?? "Could not read video info.",
                                              generation: generation)
                        }
                        return
                    }
                    song.videoID = metadata.videoID ?? song.videoID
                    song.isLive = metadata.isLive
                    song.duration = metadata.duration
                    song.checked = true
                    let updated = song
                    DispatchQueue.main.async {
                        if self.songs.indices.contains(index),
                           self.songs[index].url == updated.url {
                            self.songs[index] = updated
                            self.saveSongs()
                        }
                    }
                }
                if song.isLive {
                    let (streamURL, resolveError) = self.resolveLiveURL(url: song.url)
                    DispatchQueue.main.async {
                        guard generation == self.playGeneration else { return }
                        if let streamURL = streamURL {
                            self.busyMessage = nil
                            self.startPlayer(url: streamURL, isStream: true, generation: generation)
                            self.rebuildMenu()
                        } else if liveAttempt == 0 {
                            // One automatic re-resolve after a forced tool update.
                            self.ensureTools(force: true) { [weak self] _, _ in
                                guard let self = self, generation == self.playGeneration else { return }
                                self.prepareAndPlay(index: index, generation: generation, liveAttempt: 1)
                            }
                        } else {
                            self.failPlayback(resolveError ?? "Could not resolve the live stream.",
                                              generation: generation)
                        }
                    }
                    return
                }
                guard let videoID = song.videoID ?? Self.videoID(from: song.url) else {
                    DispatchQueue.main.async {
                        self.failPlayback("Could not determine the video ID.", generation: generation)
                    }
                    return
                }
                if !self.isCached(song) {
                    if let downloadError = self.downloadAudio(url: song.url, videoID: videoID) {
                        DispatchQueue.main.async {
                            self.failPlayback(downloadError, generation: generation)
                        }
                        return
                    }
                }
                DispatchQueue.main.async {
                    guard generation == self.playGeneration else { return }
                    self.busyMessage = nil
                    self.startPlayer(url: self.cacheURL(for: videoID),
                                     isStream: false, isLocalCache: true, generation: generation)
                    self.rebuildMenu()
                }
            }
        }
    }

    private func startPlayer(url: URL, isStream: Bool, isLocalCache: Bool = false,
                             generation: Int) {
        guard generation == playGeneration else { return }
        teardownPlayer()
        let item = AVPlayerItem(url: url)
        let newPlayer = AVPlayer(playerItem: item)
        player = newPlayer
        currentIsStream = isStream
        currentLocalURL = isLocalCache ? url : nil
        playerStartedAt = Date()
        if startedAt == nil {
            startedAt = Date()
            accumulatedPaused = 0
            pausedAt = nil
            paused = false
        }
        attachObservers(to: item, generation: generation)
        newPlayer.play()
        if isLocalCache {
            startCrossfadeCheck(generation: generation)
        }
        scheduleStopTimer()
        rebuildMenu()
    }

    private func attachObservers(to item: AVPlayerItem, generation: Int) {
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main
        ) { [weak self] _ in
            self?.itemDidEnd(generation: generation)
        }
        failObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime, object: item, queue: .main
        ) { [weak self] note in
            let error = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error
            self?.itemDidFail(message: error?.localizedDescription, generation: generation)
        }
        statusObservation = item.observe(\.status, options: [.new]) { [weak self] observed, _ in
            guard observed.status == .failed else { return }
            let message = observed.error?.localizedDescription
            DispatchQueue.main.async {
                self?.itemDidFail(message: message, generation: generation)
            }
        }
    }

    private func removeMainObservers() {
        if let observer = endObserver {
            NotificationCenter.default.removeObserver(observer)
            endObserver = nil
        }
        if let observer = failObserver {
            NotificationCenter.default.removeObserver(observer)
            failObserver = nil
        }
        statusObservation?.invalidate()
        statusObservation = nil
    }

    // MARK: Crossfade loop

    /// Watches the cached track's position; when the remaining time drops
    /// to the fade length, the next loop starts underneath and the volumes
    /// cross. Runs for the whole playback so it also works when looping is
    /// switched on mid-track.
    private func startCrossfadeCheck(generation: Int) {
        crossfadeCheckTimer?.invalidate()
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            self?.crossfadeCheck(generation: generation)
        }
        RunLoop.main.add(timer, forMode: .common)
        crossfadeCheckTimer = timer
    }

    private func crossfadeCheck(generation: Int) {
        guard generation == playGeneration, !paused, loopCurrent,
              fadePlayer == nil, let url = currentLocalURL,
              let item = player?.currentItem else { return }
        let duration = item.duration.seconds
        let position = item.currentTime().seconds
        guard duration.isFinite, duration > 0, position.isFinite else { return }
        // About 6 seconds, shortened for short tracks.
        let fade = min(6.0, duration / 4)
        let remaining = duration - position
        guard remaining <= fade, remaining > 0.2 else { return }
        beginCrossfade(url: url, fadeLength: remaining, generation: generation)
    }

    private func beginCrossfade(url: URL, fadeLength: TimeInterval, generation: Int) {
        let item = AVPlayerItem(url: url)
        let next = AVPlayer(playerItem: item)
        next.volume = 0
        fadePlayer = next
        fadeDuration = max(0.5, fadeLength)
        fadeProgress = 0
        fadeStatusObservation = item.observe(\.status, options: [.new]) { [weak self] observed, _ in
            guard observed.status == .failed else { return }
            DispatchQueue.main.async {
                // The next loop could not start; keep the current one at
                // full volume and let the plain seek-loop handle the end.
                self?.cancelCrossfade()
            }
        }
        next.play()
        fadeTimer?.invalidate()
        let timer = Timer(timeInterval: 0.1, repeats: true) { [weak self] _ in
            self?.crossfadeTick(generation: generation)
        }
        RunLoop.main.add(timer, forMode: .common)
        fadeTimer = timer
    }

    private func crossfadeTick(generation: Int) {
        guard generation == playGeneration else {
            cancelCrossfade()
            return
        }
        if paused { return }   // both players are paused; fade waits too
        if !loopCurrent {
            cancelCrossfade()
            return
        }
        fadeProgress += 0.1 / fadeDuration
        let progress = min(1, fadeProgress)
        player?.volume = Float(1 - progress)
        fadePlayer?.volume = Float(progress)
        if progress >= 1 {
            finishCrossfade(generation: generation)
        }
    }

    /// The fade player becomes the main player; the check timer keeps
    /// running, so the next loop crossfades again.
    private func finishCrossfade(generation: Int) {
        guard let next = fadePlayer, let item = next.currentItem else {
            cancelCrossfade()
            return
        }
        fadeTimer?.invalidate()
        fadeTimer = nil
        fadeStatusObservation?.invalidate()
        fadeStatusObservation = nil
        removeMainObservers()
        player?.pause()
        player = next
        fadePlayer = nil
        next.volume = 1
        if !paused { next.play() }
        attachObservers(to: item, generation: generation)
    }

    private func cancelCrossfade() {
        fadeTimer?.invalidate()
        fadeTimer = nil
        fadeStatusObservation?.invalidate()
        fadeStatusObservation = nil
        fadePlayer?.pause()
        fadePlayer = nil
        fadeProgress = 0
        player?.volume = 1
    }

    private func itemDidEnd(generation: Int) {
        guard generation == playGeneration, player != nil else { return }
        if fadePlayer != nil {
            // The old track ended mid-fade: the next loop is already
            // playing underneath, so just promote it.
            finishCrossfade(generation: generation)
            return
        }
        if !loopCurrent {
            stopPlayback()
            return
        }
        if currentIsStream {
            restartStream(generation: generation, reason: "The stream ended.")
        } else if let item = player?.currentItem {
            item.seek(to: .zero, completionHandler: nil)
            player?.play()
        }
    }

    private func itemDidFail(message: String?, generation: Int) {
        guard generation == playGeneration, player != nil else { return }
        if currentIsStream {
            restartStream(generation: generation,
                          reason: message ?? "The stream could not be played.")
        } else {
            failPlayback(message ?? "Playback failed.", generation: generation)
        }
    }

    /// Live/HLS streams drop sometimes; re-resolve once, then report.
    private func restartStream(generation: Int, reason: String) {
        guard let index = currentIndex, songs.indices.contains(index) else {
            failPlayback(reason, generation: generation)
            return
        }
        if streamRetryUsed {
            failPlayback(reason, generation: generation)
            return
        }
        streamRetryUsed = true
        teardownPlayer()
        prepareAndPlay(index: index, generation: generation, liveAttempt: 1)
        rebuildMenu()
    }

    private func failPlayback(_ message: String, generation: Int) {
        guard generation == playGeneration else { return }
        stopPlayback()
        showMessage("Playback Failed", info: message)
    }

    private func teardownPlayer() {
        crossfadeCheckTimer?.invalidate()
        crossfadeCheckTimer = nil
        cancelCrossfade()
        removeMainObservers()
        player?.pause()
        player = nil
        currentLocalURL = nil
        playerStartedAt = nil
    }

    private func stopPlayback() {
        playGeneration += 1
        teardownPlayer()
        stopTimer?.invalidate()
        stopTimer = nil
        currentIndex = nil
        currentTitle = nil
        currentIsStream = false
        paused = false
        pausedAt = nil
        accumulatedPaused = 0
        startedAt = nil
        busyMessage = nil
        rebuildMenu()
    }

    @objc private func stopAction() {
        stopPlayback()
    }

    @objc private func togglePause() {
        guard let player = player else { return }
        if paused {
            if let pausedAt = pausedAt {
                accumulatedPaused += Date().timeIntervalSince(pausedAt)
            }
            pausedAt = nil
            paused = false
            player.play()
            fadePlayer?.play()
            scheduleStopTimer()
        } else {
            paused = true
            pausedAt = Date()
            player.pause()
            fadePlayer?.pause()
            stopTimer?.invalidate()
            stopTimer = nil
        }
        rebuildMenu()
    }

    private func scheduleStopTimer() {
        stopTimer?.invalidate()
        stopTimer = nil
        guard timerEnabled, !paused, startedAt != nil else { return }
        let remaining = max(1, timerDuration - playbackElapsed())
        let timer = Timer(timeInterval: remaining, target: self,
                          selector: #selector(stopAction), userInfo: nil, repeats: false)
        RunLoop.main.add(timer, forMode: .common)
        stopTimer = timer
    }

    @objc private func chooseDuration(_ sender: NSMenuItem) {
        let seconds = (sender.representedObject as? NSNumber)?.doubleValue ?? 0
        if seconds == 0 {
            timerEnabled = false
            stopTimer?.invalidate()
            stopTimer = nil
        } else {
            if startedAt != nil && seconds <= playbackElapsed() {
                showMessage("Can't Shorten Timer",
                            info: "Select a duration longer than the elapsed playback time.")
                rebuildMenu()
                return
            }
            timerEnabled = true
            timerDuration = seconds
            scheduleStopTimer()
        }
        rebuildMenu()
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }

    // MARK: Add / rename / delete

    @objc private func addURL() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Add URL"
        alert.informativeText = "Enter a YouTube URL, or a direct mp3 / m4a / HLS link. A copied URL is added here."
        alert.addButton(withTitle: "Add")
        alert.addButton(withTitle: "Cancel")
        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 420, height: 24))
        input.placeholderString = "https://www.youtube.com/watch?v=..."
        if let clipboard = NSPasteboard.general.string(forType: .string)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           clipboard.hasPrefix("http://") || clipboard.hasPrefix("https://") {
            input.stringValue = clipboard
        }
        alert.accessoryView = input
        alert.window.initialFirstResponder = input
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let urlString = input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        addURLString(urlString)
    }

    private func addURLString(_ urlString: String) {
        guard let url = URL(string: urlString),
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host?.lowercased() else {
            showMessage("Can't Add URL", info: "Enter an http(s) URL.")
            return
        }
        if songs.contains(where: { $0.url == urlString }) {
            showMessage("Already Added", info: "This URL is already in the song list.")
            return
        }

        if !Self.isYouTubeHost(host) {
            // Direct link: no download, AVPlayer streams it as-is.
            var label = url.deletingPathExtension().lastPathComponent
            if label.isEmpty || label == "/" { label = host }
            songs.append(Song(label: label, url: urlString, direct: true, checked: true))
            saveSongs()
            rebuildMenu()
            return
        }

        busyMessage = "Adding…"
        rebuildMenu()
        ensureTools(force: false) { [weak self] ok, error in
            guard let self = self else { return }
            guard ok else {
                self.busyMessage = nil
                self.rebuildMenu()
                self.showMessage("Can't Add URL", info: error ?? "Could not prepare yt-dlp.")
                return
            }
            self.workQueue.async { [weak self] in
                guard let self = self else { return }
                let (metadata, metaError) = self.fetchMetadata(url: urlString)
                guard let metadata = metadata else {
                    DispatchQueue.main.async {
                        self.busyMessage = nil
                        self.rebuildMenu()
                        self.showMessage("Can't Add URL",
                                         info: metaError ?? "Could not read video info.")
                    }
                    return
                }
                let song = Song(label: metadata.title ?? urlString,
                                url: urlString,
                                videoID: metadata.videoID ?? Self.videoID(from: urlString),
                                isLive: metadata.isLive,
                                checked: true,
                                duration: metadata.duration)
                DispatchQueue.main.async {
                    self.songs.append(song)
                    self.saveSongs()
                    if song.isLive {
                        self.busyMessage = nil
                        self.rebuildMenu()
                    } else {
                        self.busyMessage = "Downloading: \(song.label)"
                        self.rebuildMenu()
                        self.downloadInBackground(song: song)
                    }
                }
            }
        }
    }

    /// Downloads the audio cache for a freshly added song. The song stays
    /// in the list even if this fails; playing it retries the download.
    private func downloadInBackground(song: Song) {
        guard let videoID = song.videoID ?? Self.videoID(from: song.url) else {
            busyMessage = nil
            rebuildMenu()
            return
        }
        workQueue.async { [weak self] in
            guard let self = self else { return }
            let error = self.isCached(song) ? nil : self.downloadAudio(url: song.url, videoID: videoID)
            DispatchQueue.main.async {
                if self.busyMessage?.hasPrefix("Downloading:") == true {
                    self.busyMessage = nil
                }
                self.rebuildMenu()
                if let error = error {
                    self.showMessage("Download Failed",
                                     info: error + "\n\nThe song was added; playing it will retry.")
                }
            }
        }
    }

    @objc private func renameSongItem(_ sender: NSMenuItem) {
        guard let index = (sender.representedObject as? NSNumber)?.intValue,
              songs.indices.contains(index) else { return }
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Rename"
        alert.informativeText = "Enter a song name."
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 420, height: 24))
        input.stringValue = songs[index].label
        alert.accessoryView = input
        alert.window.initialFirstResponder = input
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let label = input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !label.isEmpty else { return }
        songs[index].label = label
        if index == currentIndex { currentTitle = label }
        saveSongs()
        rebuildMenu()
    }

    @objc private func deleteSongItem(_ sender: NSMenuItem) {
        guard let index = (sender.representedObject as? NSNumber)?.intValue,
              songs.indices.contains(index) else { return }
        let song = songs[index]
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Delete Song"
        alert.informativeText = "Delete \"\(song.label)\" from the list? Its downloaded audio is also removed. Music will keep playing."
        alert.addButton(withTitle: "Delete")
        alert.addButton(withTitle: "Cancel")
        alert.alertStyle = .warning
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        songs.remove(at: index)
        if let current = currentIndex {
            if current == index {
                currentIndex = nil
            } else if current > index {
                currentIndex = current - 1
            }
        }
        if let videoID = song.videoID ?? Self.videoID(from: song.url),
           !songs.contains(where: { ($0.videoID ?? Self.videoID(from: $0.url)) == videoID }) {
            try? FileManager.default.removeItem(at: cacheURL(for: videoID))
        }
        saveSongs()
        rebuildMenu()
    }

    private func showMessage(_ message: String, info: String) {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = message
        alert.informativeText = info
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    // MARK: URL helpers

    static func isYouTubeHost(_ host: String) -> Bool {
        return host == "youtube.com" || host.hasSuffix(".youtube.com") || host == "youtu.be"
    }

    static func videoID(from urlString: String) -> String? {
        guard let components = URLComponents(string: urlString),
              let host = components.host?.lowercased(), isYouTubeHost(host) else { return nil }
        if host == "youtu.be" {
            let id = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            return id.isEmpty ? nil : id
        }
        if let v = components.queryItems?.first(where: { $0.name == "v" })?.value, !v.isEmpty {
            return v
        }
        let parts = components.path.split(separator: "/").map(String.init)
        if parts.count >= 2, ["live", "shorts", "embed"].contains(parts[0]) {
            return parts[1]
        }
        return nil
    }

    // MARK: - Playback tools (yt-dlp / deno) self-maintenance
    //
    // The app keeps its own copies under Application Support/BGMManager/bin
    // (reusing whatever the old version already downloaded there), checks
    // weekly for updates, and force-updates after a resolution failure.
    // The user never runs brew anything. These tools are only used when
    // adding a song or starting a live stream.

    private func ensureTools(force: Bool, completion: @escaping (Bool, String?) -> Void) {
        if toolsBusy {
            toolWaiters.append(completion)
            return
        }
        toolsBusy = true
        workQueue.async { [weak self] in
            guard let self = self else { return }
            let error = self.maintainTools(force: force)
            DispatchQueue.main.async {
                self.toolsBusy = false
                let waiters = self.toolWaiters
                self.toolWaiters = []
                completion(error == nil, error)
                for waiter in waiters {
                    waiter(error == nil, error)
                }
            }
        }
    }

    /// Runs on workQueue. Returns an error message, or nil when yt-dlp is usable.
    private func maintainTools(force: Bool) -> String? {
        let fm = FileManager.default
        let ytDlp = binDir.appendingPathComponent("yt-dlp")
        if !fm.isExecutableFile(atPath: ytDlp.path) {
            if !downloadTool(url: "https://github.com/yt-dlp/yt-dlp/releases/latest/download/yt-dlp_macos",
                             name: "yt-dlp") {
                // A Homebrew yt-dlp also works; only fail when there is none.
                if ytDlpPath() == nil {
                    return "Could not download yt-dlp. Check the network connection and try again."
                }
                ensureDeno()
                return nil
            }
        }
        let lastCheck = UserDefaults.standard.object(forKey: "BGMToolsLastCheck") as? Date
        let stale = lastCheck == nil || Date().timeIntervalSince(lastCheck!) > 7 * 24 * 3600
        if force || stale {
            let result = runProcess(path: ytDlp.path, arguments: ["-U"])
            if result.status != 0 {
                try? fm.removeItem(at: ytDlp)
                _ = downloadTool(url: "https://github.com/yt-dlp/yt-dlp/releases/latest/download/yt-dlp_macos",
                                 name: "yt-dlp")
            }
            UserDefaults.standard.set(Date(), forKey: "BGMToolsLastCheck")
        }
        ensureDeno()
        return ytDlpPath() == nil ? "yt-dlp is not available." : nil
    }

    private func ensureDeno() {
        let fm = FileManager.default
        let deno = binDir.appendingPathComponent("deno")
        if fm.isExecutableFile(atPath: deno.path) {
            if let version = denoVersion(at: deno.path),
               version.compare("2.3.0", options: .numeric) != .orderedAscending {
                return
            }
            _ = runProcess(path: deno.path, arguments: ["upgrade"])
            if let version = denoVersion(at: deno.path),
               version.compare("2.3.0", options: .numeric) != .orderedAscending {
                return
            }
            try? fm.removeItem(at: deno)
            downloadDeno()
            return
        }
        // A Homebrew deno satisfies yt-dlp; only fetch our own when absent.
        if executablePath(named: "deno") != nil { return }
        downloadDeno()
    }

    private func denoVersion(at path: String) -> String? {
        let result = runProcess(path: path, arguments: ["--version"])
        guard result.status == 0 else { return nil }
        let firstLine = result.stdout.split(separator: "\n").first.map(String.init) ?? ""
        guard firstLine.hasPrefix("deno ") else { return nil }
        let version = firstLine.dropFirst(5).split(separator: " ").first.map(String.init)
        return (version?.isEmpty == false) ? version : nil
    }

    private func downloadDeno() {
        #if arch(arm64)
        let asset = "deno-aarch64-apple-darwin.zip"
        #else
        let asset = "deno-x86_64-apple-darwin.zip"
        #endif
        let fm = FileManager.default
        let zip = binDir.appendingPathComponent(".deno-download.zip")
        let extractDir = binDir.appendingPathComponent(".deno-extract", isDirectory: true)
        try? fm.removeItem(at: zip)
        try? fm.removeItem(at: extractDir)
        defer {
            try? fm.removeItem(at: zip)
            try? fm.removeItem(at: extractDir)
        }
        let curl = runProcess(path: "/usr/bin/curl",
                              arguments: ["-fsSL", "--retry", "2", "-o", zip.path,
                                          "https://github.com/denoland/deno/releases/latest/download/\(asset)"])
        guard curl.status == 0 else { return }
        let ditto = runProcess(path: "/usr/bin/ditto",
                               arguments: ["-x", "-k", zip.path, extractDir.path])
        guard ditto.status == 0 else { return }
        _ = installTool(from: extractDir.appendingPathComponent("deno"), name: "deno")
    }

    private func downloadTool(url: String, name: String) -> Bool {
        let temp = binDir.appendingPathComponent(".\(name)-download")
        try? FileManager.default.removeItem(at: temp)
        let curl = runProcess(path: "/usr/bin/curl",
                              arguments: ["-fsSL", "--retry", "2", "-o", temp.path, url])
        guard curl.status == 0 else { return false }
        let ok = installTool(from: temp, name: name)
        try? FileManager.default.removeItem(at: temp)
        return ok
    }

    private func installTool(from source: URL, name: String) -> Bool {
        let fm = FileManager.default
        let destination = binDir.appendingPathComponent(name)
        try? fm.removeItem(at: destination)
        do {
            try fm.moveItem(at: source, to: destination)
            try fm.setAttributes([.posixPermissions: NSNumber(value: 0o755)],
                                 ofItemAtPath: destination.path)
        } catch {
            return false
        }
        _ = runProcess(path: "/usr/bin/xattr",
                       arguments: ["-d", "com.apple.quarantine", destination.path])
        return fm.isExecutableFile(atPath: destination.path)
    }

    private func executablePath(named name: String) -> String? {
        let fm = FileManager.default
        for dir in [binDir.path, "/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"] {
            let path = (dir as NSString).appendingPathComponent(name)
            if fm.isExecutableFile(atPath: path) { return path }
        }
        return nil
    }

    private func ytDlpPath() -> String? {
        executablePath(named: "yt-dlp")
    }

    // MARK: Process helper

    private struct ProcessResult {
        var status: Int32
        var stdout: String
        var stderr: String
    }

    /// Runs a tool with output to temp files (no pipe deadlock on chatty tools).
    private func runProcess(path: String, arguments: [String]) -> ProcessResult {
        let fm = FileManager.default
        let stamp = UUID().uuidString
        let outURL = fm.temporaryDirectory.appendingPathComponent("bgm-\(stamp).out")
        let errURL = fm.temporaryDirectory.appendingPathComponent("bgm-\(stamp).err")
        _ = fm.createFile(atPath: outURL.path, contents: nil)
        _ = fm.createFile(atPath: errURL.path, contents: nil)
        defer {
            try? fm.removeItem(at: outURL)
            try? fm.removeItem(at: errURL)
        }
        guard let outHandle = try? FileHandle(forWritingTo: outURL),
              let errHandle = try? FileHandle(forWritingTo: errURL) else {
            return ProcessResult(status: -1, stdout: "", stderr: "Could not create temp files.")
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        var environment = ProcessInfo.processInfo.environment
        environment["PATH"] = "\(binDir.path):/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        process.environment = environment
        process.standardOutput = outHandle
        process.standardError = errHandle
        do {
            try process.run()
        } catch {
            return ProcessResult(status: -1, stdout: "", stderr: error.localizedDescription)
        }
        process.waitUntilExit()
        try? outHandle.close()
        try? errHandle.close()
        let stdout = (try? String(contentsOf: outURL, encoding: .utf8)) ?? ""
        let stderr = (try? String(contentsOf: errURL, encoding: .utf8)) ?? ""
        return ProcessResult(status: process.terminationStatus, stdout: stdout, stderr: stderr)
    }

    private func errorTail(_ result: ProcessResult) -> String {
        let text = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.isEmpty {
            return "yt-dlp exited with status \(result.status)."
        }
        return String(text.suffix(800))
    }

    // MARK: yt-dlp operations (all run on workQueue)

    private func fetchMetadata(url: String) -> (Metadata?, String?) {
        guard let ytDlp = ytDlpPath() else { return (nil, "yt-dlp is not available.") }
        let result = runProcess(path: ytDlp, arguments: [
            "--no-playlist", "--socket-timeout", "20", "--dump-single-json", url
        ])
        guard result.status == 0,
              let data = result.stdout.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data),
              let dict = object as? [String: Any] else {
            return (nil, errorTail(result))
        }
        let isLive = (dict["is_live"] as? Bool) ?? ((dict["live_status"] as? String) == "is_live")
        let metadata = Metadata(videoID: dict["id"] as? String,
                                title: dict["title"] as? String,
                                isLive: isLive,
                                duration: (dict["duration"] as? NSNumber)?.doubleValue)
        return (metadata, nil)
    }

    /// Downloads audio only (m4a, 128kbps or below preferred) into the cache.
    /// Returns an error message, or nil on success.
    private func downloadAudio(url: String, videoID: String) -> String? {
        guard let ytDlp = ytDlpPath() else { return "yt-dlp is not available." }
        let fm = FileManager.default
        let temp = cacheDir.appendingPathComponent(".\(videoID).download.m4a")
        try? fm.removeItem(at: temp)
        let result = runProcess(path: ytDlp, arguments: [
            "--no-playlist", "--socket-timeout", "30", "--retries", "3",
            "-f", "ba[ext=m4a][abr<=128]/ba[ext=m4a]",
            "-o", temp.path, url
        ])
        guard result.status == 0, fm.fileExists(atPath: temp.path) else {
            try? fm.removeItem(at: temp)
            return errorTail(result)
        }
        let destination = cacheURL(for: videoID)
        try? fm.removeItem(at: destination)
        do {
            try fm.moveItem(at: temp, to: destination)
        } catch {
            return error.localizedDescription
        }
        return nil
    }

    /// Resolves a live stream to a playable URL: audio-only first, then a
    /// 144p combined format (video is simply not shown), then anything.
    private func resolveLiveURL(url: String) -> (URL?, String?) {
        guard let ytDlp = ytDlpPath() else { return (nil, "yt-dlp is not available.") }
        let result = runProcess(path: ytDlp, arguments: [
            "--no-playlist", "--socket-timeout", "20",
            "-f", "ba/b[height<=144]/b", "-g", url
        ])
        guard result.status == 0 else { return (nil, errorTail(result)) }
        let firstLine = result.stdout.split(separator: "\n").first.map(String.init)?
            .trimmingCharacters(in: .whitespaces)
        guard let line = firstLine, let streamURL = URL(string: line) else {
            return (nil, "yt-dlp returned no stream URL.")
        }
        return (streamURL, nil)
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.run()
