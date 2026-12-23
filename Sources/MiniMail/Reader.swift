import AVFoundation
import Foundation
import Observation

/// Vorlesen mit Piper (lokal). Der Ton wird als Rohdaten gestreamt und läuft schon,
/// während Piper die nächsten Sätze noch berechnet.
@MainActor
@Observable
final class Reader {
    var speaking = false
    var paused = false
    var error: String?

    @ObservationIgnored private var process: Process?
    @ObservationIgnored private var sink: AudioSink?

    static var voicesDir: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MiniMail/piper", isDirectory: true)
    }

    static var piperPath: String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return ["\(home)/.local/bin/piper", "/opt/homebrew/bin/piper", "/usr/local/bin/piper"]
            .first(where: FileManager.default.isExecutableFile(atPath:))
    }

    /// Installierte Stimmen (Dateiname ohne .onnx).
    static func voices() -> [String] {
        let files = (try? FileManager.default.contentsOfDirectory(atPath: voicesDir.path)) ?? []
        return files.filter { $0.hasSuffix(".onnx") }.map { String($0.dropLast(5)) }.sorted()
    }

    static func label(_ voice: String) -> String {
        switch voice {
        case "de_DE-thorsten-high": "Thorsten (männlich, beste Qualität)"
        case "de_DE-kerstin-low": "Kerstin (weiblich, schnell)"
        default: voice
        }
    }

    func speak(_ text: String, voice: String, rate: Double) {
        stop()
        error = nil
        guard let piper = Self.piperPath else { error = "Piper ist nicht installiert."; return }
        let model = Self.voicesDir.appendingPathComponent("\(voice).onnx")
        guard FileManager.default.fileExists(atPath: model.path) else { error = "Stimme \(voice) fehlt."; return }

        var sampleRate = 22050.0
        if let d = try? Data(contentsOf: model.appendingPathExtension("json")),
           let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
           let audio = j["audio"] as? [String: Any], let sr = audio["sample_rate"] as? Double
        {
            sampleRate = sr
        }

        let sink: AudioSink
        do {
            sink = try AudioSink(sampleRate: sampleRate) { [weak self] in
                Task { @MainActor in
                    self?.speaking = false
                    self?.paused = false
                }
            }
        } catch {
            self.error = "Tonausgabe konnte nicht gestartet werden: \(error.localizedDescription)"
            return
        }
        self.sink = sink

        let p = Process()
        p.executableURL = URL(fileURLWithPath: piper)
        p.arguments = ["-m", model.path, "--output-raw", "--length-scale", String(format: "%.2f", 1 / max(rate, 0.5)),
                       "--sentence-silence", "0.25"]
        let input = Pipe(), output = Pipe()
        p.standardInput = input
        p.standardOutput = output
        p.standardError = FileHandle.nullDevice
        output.fileHandleForReading.readabilityHandler = { h in
            let data = h.availableData
            if data.isEmpty {
                h.readabilityHandler = nil
                sink.finishInput()
            } else {
                sink.append(data)
            }
        }
        do { try p.run() } catch {
            self.error = "Piper konnte nicht gestartet werden: \(error.localizedDescription)"
            return
        }
        process = p
        speaking = true
        paused = false

        // Ein Satz bzw. Absatz pro Zeile, damit Piper satzweise liefert.
        let lines = text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n") + "\n"
        let handle = input.fileHandleForWriting
        DispatchQueue.global(qos: .userInitiated).async {
            handle.write(Data(lines.utf8))
            try? handle.close()
        }
    }

    func togglePause() {
        guard speaking, let sink else { return }
        if paused { sink.resume() } else { sink.pause() }
        paused.toggle()
    }

    func stop() {
        process?.terminate()
        process = nil
        sink?.stop()
        sink = nil
        speaking = false
        paused = false
    }
}

/// Nimmt Piper-Rohdaten (16 Bit, mono) entgegen und spielt sie lückenlos ab. Läuft außerhalb des MainActor.
final class AudioSink: @unchecked Sendable {
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let format: AVAudioFormat
    private let lock = NSLock()
    private var leftover = Data()
    private var scheduled = 0
    private var inputDone = false
    private var stopped = false
    private let onFinished: () -> Void

    init(sampleRate: Double, onFinished: @escaping () -> Void) throws {
        format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false)!
        self.onFinished = onFinished
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: format)
        try engine.start()
        player.play()
    }

    func append(_ data: Data) {
        lock.lock()
        var bytes = leftover + data
        if bytes.count % 2 == 1 { leftover = bytes.suffix(1); bytes.removeLast() } else { leftover = Data() }
        let frames = bytes.count / 2
        guard frames > 0, !stopped, let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)) else {
            lock.unlock(); return
        }
        buf.frameLength = AVAudioFrameCount(frames)
        let out = buf.floatChannelData![0]
        bytes.withUnsafeBytes { raw in
            let src = raw.bindMemory(to: Int16.self)
            for i in 0..<frames { out[i] = Float(Int16(littleEndian: src[i])) / 32768 }
        }
        scheduled += 1
        lock.unlock()
        player.scheduleBuffer(buf) { [weak self] in self?.bufferDone() }
    }

    func finishInput() {
        lock.lock(); inputDone = true; let idle = scheduled == 0; lock.unlock()
        if idle { finish() }
    }

    private func bufferDone() {
        lock.lock(); scheduled -= 1; let idle = scheduled == 0 && inputDone; lock.unlock()
        if idle { finish() }
    }

    private func finish() {
        lock.lock(); let already = stopped; stopped = true; lock.unlock()
        guard !already else { return }
        onFinished()
    }

    func pause() { player.pause() }
    func resume() { player.play() }

    func stop() {
        lock.lock(); stopped = true; lock.unlock()
        player.stop()
        engine.stop()
    }
}
