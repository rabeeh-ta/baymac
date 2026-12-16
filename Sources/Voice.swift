import AppKit
import AVFoundation

/// Agents talking to the person: words spoken in a system voice, and audio agents send (whole files, or raw PCM
/// in chunks as a text-to-speech service streams it). Everything plays in order, one thing at a time, so two
/// agents never talk over each other; clips that follow each other play without gaps.
final class Voice: NSObject, AVSpeechSynthesizerDelegate {
    static let shared = Voice()

    /// One thing to say or play. Its semaphore opens once it has played, or was stopped.
    final class Ticket {
        private let lock = NSLock()
        private var done = false
        private let semaphore = DispatchSemaphore(value: 0)
        private(set) var stopped = false

        func finish(stopped: Bool = false) {
            lock.lock()
            defer { lock.unlock() }
            guard !done else { return }
            done = true
            self.stopped = stopped
            semaphore.signal()
        }

        /// Waits until it has played. False when it timed out.
        func wait(timeout: TimeInterval) -> Bool {
            semaphore.wait(timeout: .now() + timeout) == .success
        }
    }

    private enum Work {
        case speech(AVSpeechUtterance, caption: String?)
        case clip([AVAudioPCMBuffer], caption: String?)
    }

    private struct Item {
        let work: Work
        let ticket: Ticket
    }

    private let lock = NSLock()
    private var items: [Item] = []
    private var running = false
    /// Changes on stop, so work queued before it is dropped.
    private var generation = 0
    private let runner = DispatchQueue(label: "baymac.voice", qos: .userInitiated)

    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    /// Everything is converted to this before it plays.
    private let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2)!
    private var engineReady = false
    /// Buffers handed to the player that haven't finished, and the tickets of the clips they belong to.
    private var scheduled = 0
    private var playingClips: [Ticket] = []

    private var synthesizer: AVSpeechSynthesizer?
    private var speechDone: DispatchSemaphore?

    private override init() {
        super.init()
    }

    // MARK: Queue

    /// Speaks `text`. Returns at once; wait on the ticket to know when it has been said.
    func say(_ text: String, voice: AVSpeechSynthesisVoice?, rate: Double?, caption: Bool) -> Ticket {
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = voice ?? Self.defaultVoice()
        if let rate {
            let scaled = AVSpeechUtteranceDefaultSpeechRate * Float(rate)
            utterance.rate = min(max(scaled, AVSpeechUtteranceMinimumSpeechRate), AVSpeechUtteranceMaximumSpeechRate)
        }
        return enqueue(.speech(utterance, caption: caption ? text : nil))
    }

    /// Plays decoded audio. Clips queued one after another play back to back.
    func play(_ buffers: [AVAudioPCMBuffer], caption: String?) -> Ticket {
        enqueue(.clip(buffers, caption: caption))
    }

    /// Stops what's playing and drops everything queued.
    func stop() {
        lock.lock()
        generation += 1
        let dropped = items
        items.removeAll()
        let clips = playingClips
        playingClips.removeAll()
        scheduled = 0
        let speech = speechDone
        lock.unlock()
        dropped.forEach { $0.ticket.finish(stopped: true) }
        clips.forEach { $0.finish(stopped: true) }
        // The next clip starts the player again. (play() here would throw if the engine had stopped.)
        if engineReady { player.stop() }
        DispatchQueue.main.async { self.synthesizer?.stopSpeaking(at: .immediate) }
        speech?.signal()
        Captions.shared.hide()
    }

    var isBusy: Bool {
        lock.lock()
        defer { lock.unlock() }
        return running || scheduled > 0 || !items.isEmpty
    }

    private func enqueue(_ work: Work) -> Ticket {
        let ticket = Ticket()
        lock.lock()
        items.append(Item(work: work, ticket: ticket))
        let start = !running
        running = true
        lock.unlock()
        if start { runner.async { self.drain() } }
        return ticket
    }

    private func drain() {
        while true {
            lock.lock()
            guard !items.isEmpty else {
                running = false
                lock.unlock()
                return
            }
            let item = items.removeFirst()
            let generation = self.generation
            lock.unlock()
            switch item.work {
            case let .clip(buffers, caption):
                schedule(buffers, ticket: item.ticket, caption: caption, generation: generation)
            case let .speech(utterance, caption):
                // Speech waits for the clips ahead of it.
                waitForClips(generation: generation)
                speak(utterance, caption: caption, ticket: item.ticket, generation: generation)
            }
        }
    }

    // MARK: Clips

    private func schedule(_ buffers: [AVAudioPCMBuffer], ticket: Ticket, caption: String?, generation: Int) {
        guard startEngine() else { return ticket.finish(stopped: true) }
        let converted = buffers.compactMap(convert)
        guard !converted.isEmpty else { return ticket.finish() }
        lock.lock()
        guard generation == self.generation else {
            lock.unlock()
            return ticket.finish(stopped: true)
        }
        scheduled += converted.count
        playingClips.append(ticket)
        lock.unlock()
        if let caption { Captions.shared.show(caption) }
        for (index, buffer) in converted.enumerated() {
            let isLast = index == converted.count - 1
            player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
                guard let self else { return }
                self.lock.lock()
                let current = generation == self.generation
                if current { self.scheduled = max(0, self.scheduled - 1) }
                if isLast { self.playingClips.removeAll { $0 === ticket } }
                let idle = self.scheduled == 0
                self.lock.unlock()
                if isLast {
                    ticket.finish()
                    if current, idle, caption != nil { Captions.shared.hide(after: 0.6) }
                }
            }
        }
        if !player.isPlaying { player.play() }
    }

    private func waitForClips(generation: Int) {
        while true {
            lock.lock()
            let busy = scheduled > 0 && generation == self.generation
            lock.unlock()
            if !busy { return }
            delay(0.02)
        }
    }

    private func startEngine() -> Bool {
        if !engineReady {
            engine.attach(player)
            engine.connect(player, to: engine.mainMixerNode, format: format)
            engineReady = true
            // A new output device stops the engine; start it again for the next clip.
            // Whatever was playing is cut off, and its buffers may never report back: let go of them, so speech
            // queued behind them doesn't wait forever.
            NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { [weak self] _ in
                guard let self else { return }
                self.lock.lock()
                let clips = self.playingClips
                self.playingClips.removeAll()
                self.scheduled = 0
                self.lock.unlock()
                clips.forEach { $0.finish(stopped: true) }
                self.runner.async { _ = self.startEngine() }
            }
        }
        if !engine.isRunning {
            do {
                try engine.start()
            } catch {
                return false
            }
            player.play()
        }
        return true
    }

    /// One buffer in the player's format.
    private func convert(_ buffer: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard buffer.frameLength > 0 else { return nil }
        if buffer.format == format { return buffer }
        guard let converter = AVAudioConverter(from: buffer.format, to: format) else { return nil }
        let ratio = format.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 1024
        guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else { return nil }
        var fed = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, inputStatus in
            if fed {
                inputStatus.pointee = .endOfStream
                return nil
            }
            fed = true
            inputStatus.pointee = .haveData
            return buffer
        }
        guard status != .error, output.frameLength > 0 else { return nil }
        return output
    }

    // MARK: Speech

    private func speak(_ utterance: AVSpeechUtterance, caption: String?, ticket: Ticket, generation: Int) {
        lock.lock()
        guard generation == self.generation else {
            lock.unlock()
            return ticket.finish(stopped: true)
        }
        let done = DispatchSemaphore(value: 0)
        speechDone = done
        lock.unlock()

        DispatchQueue.main.async {
            if self.synthesizer == nil {
                let synthesizer = AVSpeechSynthesizer()
                synthesizer.delegate = self
                self.synthesizer = synthesizer
            }
            if let caption { Captions.shared.show(caption) }
            self.synthesizer?.speak(utterance)
        }
        // A generous ceiling in case the delegate never calls back.
        let limit = min(600, 8 + Double(utterance.speechString.count) * 0.2)
        _ = done.wait(timeout: .now() + limit)

        lock.lock()
        let stopped = generation != self.generation
        if speechDone === done { speechDone = nil }
        let more = items.contains { if case .speech = $0.work { return true } else { return false } }
        lock.unlock()
        if caption != nil, !stopped, !more { Captions.shared.hide(after: 0.6) }
        ticket.finish(stopped: stopped)
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        finishSpeech()
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        finishSpeech()
    }

    private func finishSpeech() {
        lock.lock()
        let done = speechDone
        lock.unlock()
        done?.signal()
    }

    // MARK: Voices

    /// The best installed voice for the person's language: premium, then enhanced, then the default.
    static func defaultVoice() -> AVSpeechSynthesisVoice? {
        let language = AVSpeechSynthesisVoice.currentLanguageCode()
        return best(AVSpeechSynthesisVoice.speechVoices().filter { $0.language == language })
            ?? AVSpeechSynthesisVoice(language: language)
    }

    /// Premium, then enhanced, then any.
    private static func best(_ voices: [AVSpeechSynthesisVoice]) -> AVSpeechSynthesisVoice? {
        voices.max { rank($0) < rank($1) }
    }

    private static func rank(_ voice: AVSpeechSynthesisVoice) -> Int {
        if #available(macOS 13.0, *), voice.quality == .premium { return 2 }
        return voice.quality == .enhanced ? 1 : 0
    }

    private static func qualityName(_ voice: AVSpeechSynthesisVoice) -> String {
        ["default", "enhanced", "premium"][rank(voice)]
    }

    /// A voice by name ("Samantha"), identifier, or language ("en-GB").
    static func voice(named query: String) -> AVSpeechSynthesisVoice? {
        let all = AVSpeechSynthesisVoice.speechVoices()
        let lower = query.lowercased()
        if let voice = all.first(where: { $0.identifier.lowercased() == lower || $0.name.lowercased() == lower }) { return voice }
        let language = all.filter { $0.language.lowercased() == lower || $0.language.lowercased().hasPrefix(lower + "-") }
        if let voice = best(language) { return voice }
        return all.first { $0.name.lowercased().hasPrefix(lower) }
    }

    static func describeVoices() -> String {
        let voices = AVSpeechSynthesisVoice.speechVoices().sorted {
            ($0.language, -rank($0), $0.name) < ($1.language, -rank($1), $1.name)
        }
        let current = AVSpeechSynthesisVoice.currentLanguageCode()
        var lines = ["Voices on this Mac (name · language · quality). The person's language is \(current). "
            + "Premium and enhanced voices sound the most natural; more can be downloaded in System Settings › "
            + "Accessibility › Spoken Content › System Voice › Manage Voices."]
        for voice in voices {
            lines.append("\(voice.name) · \(voice.language) · \(qualityName(voice))")
        }
        return lines.joined(separator: "\n")
    }

    // MARK: Decoding

    /// Decodes audio an agent sent: a file's bytes (WAV, MP3, M4A/AAC, AIFF, CAF, FLAC), or raw 16-bit PCM.
    static func decode(_ data: Data, format: String?, sampleRate: Double?, channels: Int?) throws -> [AVAudioPCMBuffer] {
        let kind = (format ?? "auto").lowercased()
        if kind == "pcm16" || kind == "pcm" || kind == "s16le" {
            return [try pcm16(data, sampleRate: sampleRate ?? 24_000, channels: channels ?? 1)]
        }
        let ext = kind == "auto" ? sniff(data) : kind
        guard let ext else {
            throw ToolError("Couldn't tell what kind of audio this is. Pass format: wav, mp3, m4a, aac, aiff, caf, flac or pcm16.")
        }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("baymac-audio-\(UUID().uuidString).\(ext)")
        defer { try? FileManager.default.removeItem(at: file) }
        try data.write(to: file)
        do {
            let audio = try AVAudioFile(forReading: file)
            guard audio.length > 0,
                  let buffer = AVAudioPCMBuffer(pcmFormat: audio.processingFormat, frameCapacity: AVAudioFrameCount(audio.length)) else {
                throw ToolError("The audio is empty.")
            }
            try audio.read(into: buffer)
            return [buffer]
        } catch let error as ToolError {
            throw error
        } catch {
            throw ToolError("Couldn't decode the audio as \(ext): \(error.localizedDescription)")
        }
    }

    private static func pcm16(_ data: Data, sampleRate: Double, channels: Int) throws -> AVAudioPCMBuffer {
        let channels = min(max(channels, 1), 8)
        let frames = data.count / (2 * channels)
        guard frames > 0, sampleRate >= 4_000, sampleRate <= 192_000,
              let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate,
                                         channels: AVAudioChannelCount(channels), interleaved: false),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)),
              let output = buffer.floatChannelData else {
            throw ToolError("The PCM audio is empty or its sample_rate isn't valid.")
        }
        buffer.frameLength = AVAudioFrameCount(frames)
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            // Byte by byte: the data needn't be aligned for Int16.
            for frame in 0..<frames {
                for channel in 0..<channels {
                    let at = (frame * channels + channel) * 2
                    let sample = Int16(bitPattern: UInt16(raw[at]) | UInt16(raw[at + 1]) << 8)
                    output[channel][frame] = Float(sample) / 32_768
                }
            }
        }
        return buffer
    }

    /// A file extension from the first bytes.
    private static func sniff(_ data: Data) -> String? {
        let bytes = [UInt8](data.prefix(12))
        func ascii(_ range: Range<Int>) -> String {
            guard bytes.count >= range.upperBound else { return "" }
            return String(decoding: bytes[range], as: UTF8.self)
        }
        if ascii(0..<4) == "RIFF", ascii(8..<12) == "WAVE" { return "wav" }
        if ascii(0..<4) == "FORM" { return "aiff" }
        if ascii(0..<4) == "caff" { return "caf" }
        if ascii(0..<4) == "fLaC" { return "flac" }
        if ascii(4..<8) == "ftyp" { return "m4a" }
        if ascii(0..<3) == "ID3" { return "mp3" }
        if bytes.count >= 2, bytes[0] == 0xFF, bytes[1] & 0xF6 == 0xF0 { return "aac" }   // ADTS
        if bytes.count >= 2, bytes[0] == 0xFF, bytes[1] & 0xE0 == 0xE0 { return "mp3" }   // MPEG frame sync
        return nil
    }
}

/// Subtitles at the bottom of the screen while an agent talks, so the person can read along.
final class Captions {
    static let shared = Captions()

    private var panel: NSPanel?
    private var label: NSTextField?
    private var hideGeneration = 0

    private init() {}

    func show(_ text: String) {
        guard Settings.shared.showCaptions else { return }
        DispatchQueue.main.async { [self] in
            hideGeneration += 1
            let panel = self.panel ?? makePanel()
            label?.stringValue = text.count > 400 ? String(text.prefix(400)) + "…" : text
            place(panel)
            panel.alphaValue = 1
            panel.orderFrontRegardless()
        }
    }

    func hide(after seconds: TimeInterval = 0) {
        DispatchQueue.main.async { [self] in
            hideGeneration += 1
            let generation = hideGeneration
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
                guard let self, let panel = self.panel, generation == self.hideGeneration else { return }
                NSAnimationContext.runAnimationGroup({ $0.duration = 0.3; panel.animator().alphaValue = 0 },
                                                     completionHandler: { [weak self] in
                    guard let self, generation == self.hideGeneration else { return }
                    panel.orderOut(nil)
                })
            }
        }
    }

    private func place(_ panel: NSPanel) {
        guard let label else { return }
        let screen = NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) } ?? NSScreen.main
        guard let frame = screen?.visibleFrame else { return }
        let width = min(760, frame.width - 80)
        label.preferredMaxLayoutWidth = width - 36
        let textSize = label.sizeThatFits(NSSize(width: width - 36, height: .greatestFiniteMagnitude))
        let size = NSSize(width: min(width, ceil(textSize.width) + 36), height: ceil(textSize.height) + 22)
        panel.setFrame(NSRect(x: frame.midX - size.width / 2, y: frame.minY + 48, width: size.width, height: size.height), display: true)
        label.frame = NSRect(x: 18, y: 11, width: size.width - 36, height: size.height - 22)
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 400, height: 60), styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: false)
        let background = NSVisualEffectView()
        background.material = .hudWindow
        background.state = .active
        background.blendingMode = .behindWindow
        background.wantsLayer = true
        background.layer?.cornerRadius = 14
        background.layer?.masksToBounds = true
        panel.contentView = background
        let label = NSTextField(wrappingLabelWithString: "")
        label.font = NSFont.systemFont(ofSize: 17, weight: .medium)
        label.textColor = .white
        label.alignment = .center
        label.maximumNumberOfLines = 6
        background.addSubview(label)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.ignoresMouseEvents = true
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.level = .screenSaver
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        // Agents' screenshots leave it out, as they do the Baymac pointer.
        panel.sharingType = .none
        panel.appearance = NSAppearance(named: .darkAqua)
        self.panel = panel
        self.label = label
        return panel
    }
}
