//
//  AudioService.swift
//  NoNonsenseMeditation
//
//  Created on 2026-01-05.
//  Updated on 2026-01-06 - Added background sound support
//

import Foundation
import AVFoundation
import MediaPlayer
import UIKit
/// Protocol for AudioService to enable mocking
protocol AudioServiceProtocol: Actor {
    func configureAudioSession(overrideSilent: Bool) async throws
    func playBell(soundName: String) async throws
    func playStartSound() async throws
    func playPauseSound() async throws
    func playResumeSound() async throws
    func playCompletionSound()
    func playNudgeSound(_ sound: NudgeSound)

    func startBackgroundSound(_ sound: AmbianceSound) async throws
    func startUserLibraryMusic(_ item: MusicLibraryItem) async throws
    func pauseBackgroundSound()
    func resumeBackgroundSound()
    func stopBackgroundSound()

    func previewBackgroundSound(_ sound: AmbianceSound, duration: TimeInterval) async throws
    func stopPreview()

    func setSilentModeOverride(_ override: Bool)

    func updateNowPlayingInfo(title: String, artist: String, duration: TimeInterval?, elapsed: TimeInterval?, playbackRate: Float)
}

/// Actor responsible for playing meditation bell sounds and background audio
/// Manages audio session configuration and sound playback
actor AudioService: AudioServiceProtocol {

    // MARK: - Types

    /// Audio service errors
    enum AudioError: Error, LocalizedError {
        case soundNotFound
        case playbackFailed(Error)

        var errorDescription: String? {
            switch self {
            case .soundNotFound:
                return "Sound file not found"
            case .playbackFailed(let error):
                return "Failed to play sound: \(error.localizedDescription)"
            }
        }
    }

    // MARK: - Properties

    /// Audio player for bell sounds (one-shot playback)
    private var bellPlayer: AVAudioPlayer?

    /// Audio player for interval nudges, kept separate so a nudge never cuts off a ringing bell
    private var nudgePlayer: AVAudioPlayer?

    /// Audio player for background sounds (looping playback)
    private var backgroundPlayer: AVAudioPlayer?

    /// Currently playing background sound
    private var currentBackgroundSound: AmbianceSound = AmbianceSoundLoader.none

    /// Whether to override silent mode
    private var overrideSilentMode: Bool = false

    /// Preview player for sound selection
    private var previewPlayer: AVAudioPlayer?
    
    /// Music library service for user library playback
    private let musicLibraryService = MusicLibraryService.shared
    
    /// Whether user library music is currently playing
    private var isPlayingUserLibraryMusic: Bool = false
    
    /// Currently playing music library item
    private var currentMusicLibraryItem: MusicLibraryItem?

    // MARK: - Remote Control Callbacks

    /// Callback for remote pause command from lockscreen
    private var onRemotePauseRequested: (() async -> Void)?

    /// Callback for remote play command from lockscreen
    private var onRemotePlayRequested: (() async -> Void)?

    /// Set the callbacks for remote control commands
    func setRemoteCommandCallbacks(
        onPause: @escaping () async -> Void,
        onPlay: @escaping () async -> Void
    ) {
        self.onRemotePauseRequested = onPause
        self.onRemotePlayRequested = onPlay
    }

    // MARK: - Singleton
    
    static let shared = AudioService()

    // MARK: - Initialization

    private init() {
        // Setup lockscreen controls once on initialization
        Task {
            await setupRemoteTransportControls()
        }
    }

    // MARK: - Configuration

    /// Configure audio session settings
    /// - Parameter overrideSilent: Whether to play sound even in silent mode
    func configureAudioSession(overrideSilent: Bool) async throws {
        self.overrideSilentMode = overrideSilent

        let session = AVAudioSession.sharedInstance()

        do {
            // Use .playback category with mixWithOthers to allow simultaneous playback
            // of background music and sound effects (bells)
            // This prevents the bell sounds from ducking/overriding the music
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
        } catch {
            throw AudioError.playbackFailed(error)
        }
    }

    // MARK: - Bell Sound Playback

    /// Play the meditation bell sound
    /// - Parameter soundName: Name of the sound file (without extension)
    /// - Throws: AudioError if playback fails
    func playBell(soundName: String = "bowl_start") async throws {
        bellPlayer = try await makeOneShotPlayer(soundName: soundName, volume: 1.0)
    }

    /// Play an interval nudge on its own player so it can overlap a ringing bell
    /// - Parameters:
    ///   - sound: The nudge sound to play
    ///   - volume: Playback volume (nudges are meant to be gentle)
    func playNudge(_ sound: NudgeSound, volume: Float = 0.8) async throws {
        nudgePlayer = try await makeOneShotPlayer(soundName: sound.rawValue, volume: volume)
    }

    /// Create and start a one-shot player for a bundled sound
    /// (AAC .m4a preferred, .wav as fallback, e.g. for the classic bells)
    private func makeOneShotPlayer(soundName: String, volume: Float) async throws -> AVAudioPlayer {
        // Configure audio session - use mixWithOthers to allow simultaneous playback
        try await configureAudioSession(overrideSilent: overrideSilentMode)

        // Locate sound file in bundle
        guard let soundURL = Bundle.main.url(forResource: soundName, withExtension: "m4a")
                ?? Bundle.main.url(forResource: soundName, withExtension: "wav") else {
            throw AudioError.soundNotFound
        }

        do {
            let player = try AVAudioPlayer(contentsOf: soundURL)
            player.volume = volume
            player.prepareToPlay()
            player.play()
            return player
        } catch {
            throw AudioError.playbackFailed(error)
        }
    }

    /// Stop any currently playing bell sound
    func stopBellPlayback() {
        bellPlayer?.stop()
        bellPlayer = nil
        nudgePlayer?.stop()
        nudgePlayer = nil
    }

    // MARK: - Background Sound Playback

    /// Start playing a background sound with infinite looping
    /// - Parameter sound: The background sound to play
    /// - Throws: AudioError if playback fails
    func startBackgroundSound(_ sound: AmbianceSound) async throws {
        // Stop any currently playing background sound
        stopBackgroundSound()

        // Configure audio session and ACTIVE it immediately before playing
        try await configureAudioSession(overrideSilent: overrideSilentMode)

        // Determine the file to play
        let filename: String
        let fileExtension: String
        let volume: Float

        if sound.requiresFile, let soundFilename = sound.filename, let soundExtension = sound.fileExtension {
            // Use the selected sound file
            filename = soundFilename
            fileExtension = soundExtension
            volume = 0.7 // Slightly quieter than bells
        } else if !sound.usesUserLibrary {
            // "None" selected - play silent audio to keep session active for bells
            // This ensures the end bell can play even when screen is off
            filename = "silence"
            fileExtension = "m4a"
            volume = 0.0 // Completely silent
        } else {
            // User library - handled separately
            currentBackgroundSound = AmbianceSoundLoader.none
            return
        }

        // Locate sound file in bundle
        guard let soundURL = Bundle.main.url(forResource: filename, withExtension: fileExtension) else {
            throw AudioError.soundNotFound
        }

        do {
            // Create and configure audio player for looping
            let player = try AVAudioPlayer(contentsOf: soundURL)
            player.numberOfLoops = -1 // Infinite looping
            player.volume = volume
            player.prepareToPlay()
            player.play()

            self.backgroundPlayer = player
            self.currentBackgroundSound = sound
        } catch {
            throw AudioError.playbackFailed(error)
        }
    }

    /// Start playing music from the user's library
    /// - Parameter item: The music library item to play
    /// - Throws: Error if playback fails
    func startUserLibraryMusic(_ item: MusicLibraryItem) async throws {
        // Stop any currently playing background sound
        stopBackgroundSound()
        
        // Configure audio session
        try await configureAudioSession(overrideSilent: overrideSilentMode)
        
        // Start playback via music library service
        try await musicLibraryService.startPlayback(item: item)
        
        self.currentBackgroundSound = AmbianceSoundLoader.userLibrary ?? AmbianceSoundLoader.none
        self.isPlayingUserLibraryMusic = true
        self.currentMusicLibraryItem = item
    }

    /// Stop the currently playing background sound
    func stopBackgroundSound() {
        // Stop AVAudioPlayer-based background sounds
        backgroundPlayer?.stop()
        backgroundPlayer = nil
        
        // Stop user library music if playing or if it was paused
        if isPlayingUserLibraryMusic {
            Task {
                await musicLibraryService.stopPlayback()
            }
            isPlayingUserLibraryMusic = false
            currentMusicLibraryItem = nil
        }
        
        currentBackgroundSound = AmbianceSoundLoader.none
        clearNowPlayingInfo()
    }

    /// Pause the currently playing background sound
    func pauseBackgroundSound() {
        if isPlayingUserLibraryMusic {
            Task {
                await musicLibraryService.pausePlayback()
            }
        } else {
            backgroundPlayer?.pause()
        }
    }

    /// Resume the currently playing background sound
    func resumeBackgroundSound() {
        if isPlayingUserLibraryMusic {
            Task {
                await musicLibraryService.resumePlayback()
            }
        } else {
            backgroundPlayer?.play()
        }
    }

    /// Get the currently playing background sound
    /// - Returns: The current background sound, or .none if not playing
    func getCurrentBackgroundSound() -> AmbianceSound {
        return currentBackgroundSound
    }

    // MARK: - Preview Playback

    /// Preview a background sound (plays for a few seconds then stops)
    /// - Parameters:
    ///   - sound: The background sound to preview
    ///   - duration: How long to play the preview (default: 3 seconds)
    /// - Throws: AudioError if playback fails
    func previewBackgroundSound(_ sound: AmbianceSound, duration: TimeInterval = 3.0) async throws {
        // Stop any existing preview
        stopPreview()

        // If "none" is selected, just return
        guard sound.requiresFile, let filename = sound.filename, let fileExtension = sound.fileExtension else {
            return
        }

        // Locate sound file in bundle
        guard let soundURL = Bundle.main.url(forResource: filename, withExtension: fileExtension) else {
            throw AudioError.soundNotFound
        }

        do {
            // Configure audio session
            try await configureAudioSession(overrideSilent: overrideSilentMode)

            // Create and configure audio player for preview
            let player = try AVAudioPlayer(contentsOf: soundURL)
            player.volume = 0.5 // Quieter for preview
            player.prepareToPlay()
            player.play()

            self.previewPlayer = player

            // Schedule automatic stop after duration
            Task {
                try? await Task.sleep(for: .seconds(duration))
                await stopPreview()
            }
        } catch {
            throw AudioError.playbackFailed(error)
        }
    }

    /// Stop any preview playback
    func stopPreview() {
        previewPlayer?.stop()
        previewPlayer = nil
    }

    // MARK: - General Controls

    /// Set whether to override silent mode
    /// - Parameter override: True to play sound even in silent mode
    func setSilentModeOverride(_ override: Bool) {
        self.overrideSilentMode = override
    }

    /// Stop all audio playback (bells, background, and preview)
    func stopAllPlayback() {
        stopBellPlayback()
        stopBackgroundSound()
        stopPreview()
    }

    // MARK: - Convenience Methods for Timer Events

    /// Play the bell for a session event using the style chosen in Settings
    /// (does nothing when bells are turned off)
    private func playBell(for event: BellEvent) {
        guard let name = BellStyle.current.soundName(for: event) else { return }
        Task {
            try? await playBell(soundName: name)
        }
    }

    /// Play start sound when timer begins
    func playStartSound() {
        playBell(for: .start)
    }

    /// Play pause sound when timer is paused
    func playPauseSound() {
        playBell(for: .pause)
    }

    /// Play resume sound when timer is resumed
    func playResumeSound() {
        playBell(for: .resume)
    }

    /// Play completion sound when timer finishes
    func playCompletionSound() {
        playBell(for: .completion)
    }

    /// Play an interval nudge during a running session
    func playNudgeSound(_ sound: NudgeSound) {
        Task {
            try? await playNudge(sound)
        }
    }

    /// Preview a bell style from Settings (plays its start bell)
    func previewBellStyle(_ style: BellStyle) {
        guard let name = style.soundName(for: .start) else {
            stopBellPlayback()
            return
        }
        Task {
            try? await playBell(soundName: name)
        }
    }

    // MARK: - Lockscreen Controls

    /// Configure lockscreen media controls
    private func setupRemoteTransportControls() {
        let commandCenter = MPRemoteCommandCenter.shared()

        // Clear existing targets to prevent duplicates/leaks
        commandCenter.playCommand.removeTarget(nil)
        commandCenter.pauseCommand.removeTarget(nil)

        // Enable Play command
        commandCenter.playCommand.isEnabled = true
        commandCenter.playCommand.addTarget { [weak self] _ in
            guard let self = self else { return .commandFailed }
            if let onPlay = self.onRemotePlayRequested {
                Task {
                    await onPlay()
                }
            }
            return .success
        }

        // Enable Pause command
        commandCenter.pauseCommand.isEnabled = true
        commandCenter.pauseCommand.addTarget { [weak self] _ in
            guard let self = self else { return .commandFailed }
            if let onPause = self.onRemotePauseRequested {
                Task {
                    await onPause()
                }
            }
            return .success
        }
    }

    /// Update lockscreen media info
    /// - Parameters:
    ///   - title: Title to display
    ///   - artist: Artist/Subtitle to display (default: "No Nonsense Meditation")
    /// Update lockscreen media info
    func updateNowPlayingInfo(title: String, artist: String = "No Nonsense Meditation", duration: TimeInterval? = nil, elapsed: TimeInterval? = nil, playbackRate: Float = 1.0) {
        var nowPlayingInfo = [String: Any]()
        nowPlayingInfo[MPMediaItemPropertyTitle] = title
        nowPlayingInfo[MPMediaItemPropertyArtist] = artist
        nowPlayingInfo[MPNowPlayingInfoPropertyPlaybackRate] = playbackRate

        if let duration = duration {
            nowPlayingInfo[MPMediaItemPropertyPlaybackDuration] = duration
        }

        if let elapsed = elapsed {
            nowPlayingInfo[MPNowPlayingInfoPropertyElapsedPlaybackTime] = elapsed
        }

        if let image = UIImage(named: "AppIcon") {
            nowPlayingInfo[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: image.size) { size in
                return image
            }
        }

        // MPNowPlayingInfoCenter must be updated on main thread
        Task { @MainActor in
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nowPlayingInfo
        }
    }

    /// Clear lockscreen media info
    func clearNowPlayingInfo() {
        // MPNowPlayingInfoCenter must be updated on main thread
        Task { @MainActor in
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        }
    }
}
