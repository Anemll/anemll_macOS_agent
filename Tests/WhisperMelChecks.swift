import Foundation

/// Compare native mel tensors with a local torch.stft reference. Run from
/// the repo root using the synthetic WAVs prepared by check-whisper.py.
/// swiftc -O -Xcc -DACCELERATE_NEW_LAPACK Gemma/WhisperMel.swift Tests/WhisperMelChecks.swift -o build/check-mel
/// build/check-mel build/reference-mel /path/to/python /path/to/ggml-small.en.bin
/// The last two arguments can be omitted when rechecking existing references.
@main
struct WhisperMelChecks {
    // Test code only. No Python dependencies are required by the Swift worker.
    static func generate(_ root: URL, python: String, model: String) throws {
        let process = Process()
        let cwd = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
        process.executableURL = URL(fileURLWithPath: python, relativeTo: cwd).standardizedFileURL
        process.arguments = ["-B", "-c", #"""
        from pathlib import Path
        import numpy as np
        import sys, torch, wave
        torch.set_num_threads(4)
        root = Path(sys.argv[1])
        root.mkdir(parents=True, exist_ok=True)
        with open(sys.argv[2], 'rb') as model:
            model.seek(56)
            raw = model.read(80 * 201 * 4)
        bank = torch.from_numpy(np.frombuffer(raw, dtype='<f4').copy().reshape(80, 201))
        (root / 'filters.f32').write_bytes(raw)
        def reference(name, pcm):
            x = torch.from_numpy(np.frombuffer(pcm, dtype='<i2').astype(np.float32) / 32768)
            x = torch.nn.functional.pad(x, (0, 480000 - len(x)))
            fft = torch.stft(x, 400, hop_length=160, window=torch.hann_window(400), return_complex=True)
            energy = bank @ fft[:, :-1].abs().square()
            logmel = energy.clamp_min(1e-10).log10()
            mel = (torch.maximum(logmel, logmel.max() - 8) + 4) / 4
            (root / f'{name}.pcm').write_bytes(pcm)
            mel.half().numpy().tofile(root / f'{name}.f16')
        clips = sorted(Path('build/whisper-fixtures').glob('*.wav'))
        assert clips, "Run Tests/check-whisper.py first"
        for path in clips:
            with wave.open(str(path)) as f:
                assert (f.getnchannels(), f.getsampwidth(), f.getframerate()) == (1, 2, 16000)
                reference(path.stem, f.readframes(f.getnframes()))
        reference('silence', bytes(32000))
        reference('one', np.array([10000], dtype='<i2').tobytes())
        edge = np.zeros(161, dtype='<i2')
        edge[0], edge[-1] = 32767, -32768
        reference('edges', edge.tobytes())
        rng = np.random.default_rng(42)
        reference('long', rng.integers(-32768, 32768, 24 * 16000, dtype='<i2').tobytes())
        reference('noise', rng.integers(-2, 3, 7153, dtype='<i2').tobytes())
        """#, root.path, model]
        try process.run()
        process.waitUntilExit()
        precondition(process.terminationStatus == 0, "Reference generation failed")
    }

    static func main() throws {
        let args = CommandLine.arguments
        guard args.count == 2 || args.count == 4 else {
            print("Usage: check-mel REFERENCE_DIRECTORY [PYTHON GGML_SMALL_EN]")
            exit(2)
        }
        let root = URL(fileURLWithPath: args[1])
        if args.count == 4 { try generate(root, python: args[2], model: args[3]) }
        let filters = try Data(contentsOf: root.appendingPathComponent("filters.f32"))
        let frontend = try WhisperMel(filters: filters)
        for invalid in [Data(), filters.dropLast(), Data(count: filters.count)] {
            do {
                _ = try WhisperMel(filters: invalid)
                fatalError("Invalid filter bank accepted")
            } catch WhisperMel.Failure.invalidFilters {}
        }
        for invalid in [Data(), Data(count: 33), Data(count: 24 * 32000 + 2)] {
            do {
                _ = try frontend.compute(pcm: invalid)
                fatalError("Invalid PCM accepted")
            } catch WhisperMel.Failure.invalidPCM {}
        }
        let clips = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "pcm" }.sorted { $0.path < $1.path }
        precondition(!clips.isEmpty, "Missing synthetic references")
        var latency = [Double]()
        var worst: Float = 0
        for clip in clips {
            let pcm = try Data(contentsOf: clip)
            let expected = try Data(contentsOf: clip.deletingPathExtension().appendingPathExtension("f16"))
            let start = ContinuousClock.now
            let actual = try frontend.compute(pcm: pcm)
            let time = start.duration(to: .now).components
            let ms = Double(time.seconds) * 1000 + Double(time.attoseconds) * 1e-15
            latency.append(ms)
            precondition(actual.count == 80 * 3000 && expected.count == actual.count * 2)
            var peak: Float = 0
            var total: Double = 0
            var changes = 0
            expected.withUnsafeBytes { bytes in
                for i in actual.indices {
                    let reference = Float(bytes.loadUnaligned(fromByteOffset: i * 2, as: Float16.self))
                    let error = abs(Float(actual[i]) - reference)
                    precondition(error.isFinite)
                    peak = max(peak, error)
                    total += Double(error)
                    if error != 0 { changes += 1 }
                }
            }
            worst = max(peak, worst)
            let mean = total / Double(actual.count)
            print(clip.lastPathComponent, "ms", ms, "max", peak, "mean", mean, "different", changes)
            precondition(peak <= 0.002 && mean < 0.00001, "Mel reference mismatch")
        }
        print("Checked", clips.count, "clips, max error", worst, "median ms", latency.sorted()[clips.count / 2])
    }
}
