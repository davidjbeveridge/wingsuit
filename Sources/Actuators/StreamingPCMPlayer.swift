@preconcurrency import AVFoundation
import Foundation
import os
import WingsuitCore

/// Low-latency 24 kHz mono Int16-to-Float32 streaming PCM player with <15ms barge-in interruption.
public final class StreamingPCMPlayer: @unchecked Sendable {
    private struct AudioSetup: @unchecked Sendable {
        let player: AVAudioPlayerNode
        let format: AVAudioFormat
    }

    private struct State: @unchecked Sendable {
        var engine: AVAudioEngine?
        var playerNode: AVAudioPlayerNode?
        var format: AVAudioFormat?
        var activeBufferCount: Int = 0
        var playbackEpoch: UInt64 = 0
        var onPlaybackStateChanged: (@Sendable (Bool) -> Void)?
    }

    private let lock = OSAllocatedUnfairLock<State>(initialState: State())

    public init() {}

    public func setOnPlaybackStateChanged(_ handler: (@Sendable (Bool) -> Void)?) {
        lock.withLock { $0.onPlaybackStateChanged = handler }
    }

    public func isPlaying() -> Bool {
        lock.withLock { $0.activeBufferCount > 0 }
    }

    /// Enqueues 24 kHz signed little-endian Int16 mono PCM bytes for immediate playback.
    public func enqueuePCM24k(_ data: Data) {
        let frameCount = data.count / 2
        guard frameCount > 0 else { return }

        guard let setup = ensureEngineStarted() else { return }
        guard let pcmBuffer = AVAudioPCMBuffer(pcmFormat: setup.format, frameCapacity: AVAudioFrameCount(frameCount)) else {
            return
        }
        pcmBuffer.frameLength = AVAudioFrameCount(frameCount)
        guard let channelData = pcmBuffer.floatChannelData?[0] else { return }

        data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            let int16Ptr = base.assumingMemoryBound(to: Int16.self)
            for i in 0..<frameCount {
                let sample = Int16(littleEndian: int16Ptr[i])
                channelData[i] = max(-1.0 as Float, min(1.0 as Float, Float(sample) / 32768.0))
            }
        }

        let (epoch, shouldNotifyStart, callback) = lock.withLock { state -> (UInt64, Bool, (@Sendable (Bool) -> Void)?) in
            let wasIdle = state.activeBufferCount == 0
            state.activeBufferCount += 1
            return (state.playbackEpoch, wasIdle, state.onPlaybackStateChanged)
        }

        if shouldNotifyStart {
            callback?(true)
        }

        if !setup.player.isPlaying {
            setup.player.play()
        }

        setup.player.scheduleBuffer(pcmBuffer) { [weak self] in
            guard let self else { return }
            let notifyStop = self.lock.withLock { state -> (@Sendable (Bool) -> Void)? in
                guard state.playbackEpoch == epoch else { return nil }
                state.activeBufferCount = max(0, state.activeBufferCount - 1)
                if state.activeBufferCount == 0 {
                    return state.onPlaybackStateChanged
                }
                return nil
            }
            notifyStop?(false)
        }
    }

    /// Flushes queued buffers immediately on user barge-in without tearing down the audio graph.
    public func interruptImmediately() {
        let (player, wasPlaying, callback) = lock.withLock { state -> (AVAudioPlayerNode?, Bool, (@Sendable (Bool) -> Void)?) in
            state.playbackEpoch &+= 1
            let active = state.activeBufferCount > 0
            state.activeBufferCount = 0
            return (state.playerNode, active, state.onPlaybackStateChanged)
        }
        if let player {
            player.stop()
            player.play()
        }
        if wasPlaying {
            callback?(false)
        }
    }

    public func stop() {
        let (engine, player, wasPlaying, callback) = lock.withLock { state -> (AVAudioEngine?, AVAudioPlayerNode?, Bool, (@Sendable (Bool) -> Void)?) in
            state.playbackEpoch &+= 1
            let active = state.activeBufferCount > 0
            state.activeBufferCount = 0
            let e = state.engine
            let p = state.playerNode
            state.engine = nil
            state.playerNode = nil
            state.format = nil
            return (e, p, active, state.onPlaybackStateChanged)
        }
        player?.stop()
        engine?.stop()
        if wasPlaying {
            callback?(false)
        }
    }

    private func ensureEngineStarted() -> AudioSetup? {
        if let existing = lock.withLock({ state -> AudioSetup? in
            guard let p = state.playerNode, let f = state.format, state.engine?.isRunning == true else { return nil }
            return AudioSetup(player: p, format: f)
        }) {
            return existing
        }

        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24_000, channels: 1, interleaved: false) else {
            return nil
        }

        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)

        do {
            try engine.start()
            player.play()
            lock.withLock { state in
                state.engine?.stop()
                state.engine = engine
                state.playerNode = player
                state.format = format
            }
            return AudioSetup(player: player, format: format)
        } catch {
            WingsuitLog.app.error("StreamingPCMPlayer failed to start AVAudioEngine: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }
}
