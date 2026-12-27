import Accelerate
import Foundation

/// Whisper small.en frontend. Accepts mono 16 kHz signed Int16 PCM, with
/// the filter bank supplied separately as 80 × 201 little-endian Float32.
final class WhisperMel {
    enum Failure: Error { case invalidFilters, invalidPCM }
    private let filters: [Float]
    private let basis: [Float]

    init(filters: Data) throws {
        guard filters.count == 80 * 201 * 4 else { throw Failure.invalidFilters }
        let bank = filters.withUnsafeBytes { bytes in
            stride(from: 0, to: bytes.count, by: 4).map {
                Float(bitPattern: UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: $0, as: UInt32.self)))
            }
        }
        guard bank.allSatisfy({ (0...1).contains($0) }),
              (0..<80).allSatisfy({ bank[($0 * 201)..<(($0 + 1) * 201)].contains { $0 > 0 } })
        else { throw Failure.invalidFilters }
        self.filters = bank

        // Fold the periodic Hann window and Int16 scale into a fixed real
        // Fourier transform. A single Accelerate matrix multiply handles
        // all live frames, preserving Whisper's exact 400-point frequency grid.
        var matrix = [Float](repeating: 0, count: 400 * 402)
        for t in 0..<400 {
            let angle = Double(t) * (2 * Double.pi / 400)
            let scale = (1 - cos(angle)) / 65536
            for bin in 0...200 {
                let phase = angle * Double(bin)
                let i = t * 402 + bin * 2
                matrix[i] = Float(scale * cos(phase))
                matrix[i + 1] = Float(-scale * sin(phase))
            }
        }
        basis = matrix
    }

    /// Output is [1, 80, 3000] in contiguous row-major order. The remaining
    /// part of the 30-second model input is silence, including its log floor.
    func compute(pcm: Data) throws -> [Float16] {
        guard !pcm.isEmpty, pcm.count.isMultiple(of: 2), pcm.count <= 24 * 16000 * 2
        else { throw Failure.invalidPCM }
        let length = pcm.count / 2
        let frames = min(3000, (length + 200 + 159) / 160)
        var padded = [Float](repeating: 0, count: length + 600)
        pcm.withUnsafeBytes { bytes in
            for i in 0..<length {
                padded[200 + i] = Float(Int16(littleEndian: bytes.loadUnaligned(fromByteOffset: 2 * i, as: Int16.self)))
            }
        }
        // STFT centers frame zero on the first sample after right-padding
        // the clip to 30 seconds. Reflect without repeating that sample.
        for j in 1...200 { padded[200 - j] = padded[200 + j] }
        var windows = [Float](repeating: 0, count: frames * 400)
        windows.withUnsafeMutableBufferPointer { destination in
            padded.withUnsafeBufferPointer { source in
                for i in 0..<frames {
                    (destination.baseAddress! + i * 400).update(from: source.baseAddress! + i * 160, count: 400)
                }
            }
        }
        var spectrum = [Float](repeating: 0, count: frames * 402)
        cblas_sgemm(CblasRowMajor, CblasNoTrans, CblasNoTrans, Int32(frames), 402, 400,
                    1, windows, 400, basis, 402, 0, &spectrum, 402)
        var power = [Float](repeating: 0, count: frames * 201)
        for i in power.indices {
            let real = spectrum[2 * i], imag = spectrum[2 * i + 1]
            power[i] = real * real + imag * imag
        }
        var mel = [Float](repeating: 0, count: 80 * 3000)
        cblas_sgemm(CblasRowMajor, CblasNoTrans, CblasTrans, 80, Int32(frames), 201,
                    1, filters, 201, power, 201, 0, &mel, 3000)
        var floor: Float = 1e-10
        var count = Int32(mel.count)
        mel.withUnsafeMutableBufferPointer { buffer in
            let x = buffer.baseAddress!
            vDSP_vthr(x, 1, &floor, x, 1, vDSP_Length(buffer.count))
            vvlog10f(x, x, &count)
            vDSP_maxv(x, 1, &floor, vDSP_Length(buffer.count))
        }
        floor -= 8
        return mel.map { Float16((max(floor, $0) + 4) * 0.25) }
    }
}
