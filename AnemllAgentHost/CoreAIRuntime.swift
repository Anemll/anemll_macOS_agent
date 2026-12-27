import Combine
import Darwin
import Foundation

/// Lightweight Apple Silicon chip detection for safe Core AI compute-unit defaults.
enum CoreAIHardware {
    static let cpuBrand: String = {
        var size = 0
        guard sysctlbyname("machdep.cpu.brand_string", nil, &size, nil, 0) == 0, size > 1 else { return "" }
        var buf = [CChar](repeating: 0, count: size)
        guard sysctlbyname("machdep.cpu.brand_string", &buf, &size, nil, 0) == 0 else { return "" }
        return String(cString: buf)
    }()

    /// Apple M1 / M1 Pro / M1 Max / M1 Ultra (H13G/H13C ANE).
    static var isAppleM1Family: Bool {
        cpuBrand.contains("Apple M1")
    }
}

/// Tracks in-process Core AI model loads so first-run ANE cache compilation (>2 s)
/// is clearly surfaced in the UI instead of appearing frozen.
@MainActor
final class CoreAIWarmupMonitor: ObservableObject {
    static let shared = CoreAIWarmupMonitor()

    @Published private(set) var activeModel: String?
    @Published private(set) var elapsedSeconds: Int = 0

    private var activeLoads: [UUID: (name: String, started: Date)] = [:]
    private var tickTask: Task<Void, Never>?

    var isCompilingCache: Bool {
        activeModel != nil && elapsedSeconds >= 2
    }

    var statusLabel: String? {
        guard let model = activeModel, elapsedSeconds >= 2 else { return nil }
        return "Compiling \(model) cache… (\(elapsedSeconds)s)"
    }

    nonisolated static func begin(_ modelName: String) -> UUID {
        let token = UUID()
        let started = Date()
        Task { @MainActor in
            CoreAIWarmupMonitor.shared.registerLoad(token: token, name: modelName, started: started)
        }
        return token
    }

    nonisolated static func end(_ token: UUID) {
        Task { @MainActor in
            CoreAIWarmupMonitor.shared.finishLoad(token: token)
        }
    }

    private func registerLoad(token: UUID, name: String, started: Date) {
        activeLoads[token] = (name, started)
        refreshPublished()
        if tickTask == nil {
            tickTask = Task { @MainActor [weak self] in
                while let self, !self.activeLoads.isEmpty, !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(1))
                    self.refreshPublished()
                }
                self?.tickTask = nil
            }
        }
    }

    private func finishLoad(token: UUID) {
        activeLoads.removeValue(forKey: token)
        refreshPublished()
        if activeLoads.isEmpty {
            tickTask?.cancel()
            tickTask = nil
        }
    }

    private func refreshPublished() {
        guard let oldest = activeLoads.values.min(by: { $0.started < $1.started }) else {
            activeModel = nil
            elapsedSeconds = 0
            return
        }
        activeModel = oldest.name
        elapsedSeconds = max(0, Int(Date().timeIntervalSince(oldest.started)))
    }
}

#if canImport(CoreAI) && !COMMAND_PANEL_TESTS
import CoreAI
import IOSurface

/// Lightweight in-process Core AI tensor and function wrappers shared by
/// `InProcessWhisper` and `InProcessLabels` (no C bridge or helper subprocess).
@available(macOS 27, *)
struct CoreAIEngineError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

@available(macOS 27, *)
enum CoreAIDtype {
    static func size(_ type: NDArray.ScalarType) -> Int {
        switch type {
        case .float16, .bfloat16, .int16, .uint16: return 2
        case .float32, .int32: return 4
        case .int8, .uint8, .bool: return 1
        case .int64, .float64: return 8
        @unknown default: return 4
        }
    }
}

@available(macOS 27, *)
struct CoreAIValueSpec {
    let name: String
    let type: NDArray.ScalarType
    let shape: [Int]
    let strides: [Int]
    let dynamic: Bool

    init?(_ name: String, _ descriptor: InferenceValue.Descriptor?) {
        guard let descriptor else { return nil }
        switch descriptor {
        case .ndArray(let d):
            self.name = name
            self.type = d.scalarType
            self.shape = d.shape
            self.strides = d.preferredStrides
            self.dynamic = d.hasDynamicShape
        case .image:
            return nil
        @unknown default:
            return nil
        }
    }
}

@available(macOS 27, *)
final class CoreAIModelBox {
    let model: AIModel
    let path: String
    init(model: AIModel, path: String) {
        self.model = model
        self.path = path
    }
}

@available(macOS 27, *)
final class CoreAIFunction {
    let fn: InferenceFunction
    let model: CoreAIModelBox
    let name: String
    let inputs: [String: CoreAIValueSpec]
    let outputs: [String: CoreAIValueSpec]
    let states: [String: CoreAIValueSpec]
    let inputOrder: [String]
    let outputOrder: [String]
    let stateOrder: [String]

    init(fn: InferenceFunction, model: CoreAIModelBox, name: String) {
        self.fn = fn
        self.model = model
        self.name = name
        let d = fn.descriptor
        inputOrder = d.inputNames
        outputOrder = d.outputNames
        stateOrder = d.stateNames
        var i: [String: CoreAIValueSpec] = [:]
        var o: [String: CoreAIValueSpec] = [:]
        var s: [String: CoreAIValueSpec] = [:]
        for n in d.inputNames { i[n] = CoreAIValueSpec(n, d.inputDescriptor(of: n)) }
        for n in d.outputNames { o[n] = CoreAIValueSpec(n, d.outputDescriptor(of: n)) }
        for n in d.stateNames { s[n] = CoreAIValueSpec(n, d.stateDescriptor(of: n)) }
        inputs = i
        outputs = o
        states = s
    }
}

/// IOSurface-backed tensor obeying Core AI's preferred row strides.
@available(macOS 27, *)
final class CoreAIBuffer {
    let surface: IOSurface
    let type: NDArray.ScalarType
    let shape: [Int]
    let strides: [Int]

    init(type: NDArray.ScalarType, shape: [Int], strides given: [Int]? = nil) throws {
        guard !shape.isEmpty, shape.allSatisfy({ $0 > 0 }) else {
            throw CoreAIEngineError("bad shape \(shape)")
        }
        let es = CoreAIDtype.size(type)
        var st = given ?? []
        if st.isEmpty {
            st = [Int](repeating: 1, count: shape.count)
            for j in stride(from: shape.count - 2, through: 0, by: -1) {
                st[j] = st[j + 1] * shape[j + 1]
            }
        }
        guard st.count == shape.count, st.allSatisfy({ $0 > 0 }), st.last == 1 else {
            throw CoreAIEngineError("bad strides \(st) for \(shape)")
        }
        let width = shape.last!
        let rowStride = shape.count >= 2 ? st[shape.count - 2] : width
        guard rowStride >= width else {
            throw CoreAIEngineError("row stride \(rowStride) < width \(width)")
        }
        let spanElems = zip(shape, st).map { ($0 - 1) * $1 }.reduce(0, +) + 1
        let rowBytes = rowStride * es
        let height = max(1, shape.dropLast().reduce(1, *), (spanElems * es + rowBytes - 1) / rowBytes)
        let alloc = max(rowBytes * height, spanElems * es, 16)
        let props: [IOSurfacePropertyKey: Any] = [
            .width: width,
            .height: height,
            .bytesPerElement: es,
            .bytesPerRow: rowBytes,
            .allocSize: alloc,
            .pixelFormat: 0
        ]
        guard let s = IOSurface(properties: props) else {
            throw CoreAIEngineError("IOSurface(\(width)x\(height), rowBytes=\(rowBytes)) failed")
        }
        guard s.allocationSize >= spanElems * es else {
            throw CoreAIEngineError("IOSurface too small: \(s.allocationSize) < \(spanElems * es)")
        }
        s.lock(options: [], seed: nil)
        memset(s.baseAddress, 0, s.allocationSize)
        s.unlock(options: [], seed: nil)
        surface = s
        self.type = type
        self.shape = shape
        strides = st
    }
}

@available(macOS 27, *)
final class CoreAIBinding {
    let function: CoreAIFunction
    let inNames: [String]
    let ins: [CoreAIBuffer]
    let outNames: [String]
    let outs: [CoreAIBuffer]
    let stNames: [String]
    let sts: [CoreAIBuffer]

    init(
        function: CoreAIFunction,
        inNames: [String],
        ins: [CoreAIBuffer],
        outNames: [String],
        outs: [CoreAIBuffer],
        stNames: [String] = [],
        sts: [CoreAIBuffer] = []
    ) throws {
        func check(_ kind: String, _ names: [String], _ bufs: [CoreAIBuffer], _ specs: [String: CoreAIValueSpec]) throws {
            guard Set(names).count == names.count else {
                throw CoreAIEngineError("\(function.name): duplicate \(kind) names")
            }
            for (n, b) in zip(names, bufs) {
                guard let s = specs[n] else {
                    throw CoreAIEngineError("\(function.name): unknown \(kind) '\(n)'")
                }
                guard s.type == b.type else {
                    throw CoreAIEngineError("\(function.name): \(kind) '\(n)' dtype mismatch")
                }
                if !s.dynamic, s.shape != b.shape {
                    throw CoreAIEngineError("\(function.name): \(kind) '\(n)' shape \(s.shape) != \(b.shape)")
                }
            }
        }
        try check("input", inNames, ins, function.inputs)
        try check("output", outNames, outs, function.outputs)
        try check("state", stNames, sts, function.states)
        let missing = function.inputOrder.filter { !inNames.contains($0) }
        guard missing.isEmpty else {
            throw CoreAIEngineError("\(function.name): unbound inputs \(missing)")
        }
        self.function = function
        self.inNames = inNames
        self.ins = ins
        self.outNames = outNames
        self.outs = outs
        self.stNames = stNames
        self.sts = sts
    }

    func run() async throws {
        var inputs = InferenceFunction.Inputs()
        for i in 0..<ins.count {
            let b = ins[i]
            let s = b.surface
            inputs.insert(
                _overrideLifetime(
                    NDArray.RawView(ioSurface: s, scalarType: b.type, shape: b.shape, strides: b.strides),
                    borrowing: self
                ),
                for: inNames[i]
            )
        }
        var states = InferenceFunction.MutableViews()
        for i in 0..<sts.count {
            let b = sts[i]
            let s = b.surface
            states.insert(
                _overrideLifetime(
                    NDArray.MutableRawView(ioSurface: s, scalarType: b.type, shape: b.shape, strides: b.strides),
                    borrowing: self
                ),
                for: stNames[i]
            )
        }
        var views = InferenceFunction.MutableViews()
        for i in 0..<outs.count {
            let b = outs[i]
            let s = b.surface
            views.insert(
                _overrideLifetime(
                    NDArray.MutableRawView(ioSurface: s, scalarType: b.type, shape: b.shape, strides: b.strides),
                    borrowing: self
                ),
                for: outNames[i]
            )
        }
        _ = try await function.fn.run(inputs: inputs, states: states, outputViews: views)
    }
}

/// Non-reentrant async mutex ensuring exclusive access to shared IOSurfaces
/// inside an actor across suspension points (`await binding.run()`).
final class AsyncSerialGate: @unchecked Sendable {
    private let lock = NSLock()
    private var held = false
    private var waiters = [CheckedContinuation<Void, Never>]()

    func acquire() async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            lock.lock()
            if !held {
                held = true
                lock.unlock()
                cont.resume()
            } else {
                waiters.append(cont)
                lock.unlock()
            }
        }
    }

    func release() {
        lock.lock()
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            lock.unlock()
            next.resume()
        } else {
            held = false
            lock.unlock()
        }
    }
}
/// Serializes Core AI model warm-up in priority order so models never stampede
/// macOS's single-threaded `ANECompilerService` simultaneously on first run.
@available(macOS 27, *)
enum CoreAIWarmupCoordinator {
    private static let lock = NSLock()
    private static var currentTask: Task<Void, Never>?

    static func warmAllInPriorityOrder(includeJeff: Bool) {
        let task = Task.detached(priority: .utility) {
            if Task.isCancelled { return }
            await InProcessWhisper.shared?.warmAndWait()
            if Task.isCancelled { return }
            await InProcessGemmaVision.shared?.warmAndWait()
            if Task.isCancelled { return }
            await InProcessLabels.shared?.warmAndWait()
            if Task.isCancelled { return }
            if includeJeff {
                await InProcessJeff.shared.reload()
            }
        }
        lock.withLock {
            currentTask?.cancel()
            currentTask = task
        }
    }
}
#endif
