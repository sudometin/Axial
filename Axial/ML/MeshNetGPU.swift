import Foundation
import Metal
import MetalPerformanceShaders
import MetalPerformanceShadersGraph

enum MeshNetError: LocalizedError {
    case noGPU
    case weightsMissing(String)
    case weightsCorrupt(String)
    case gpuFailed

    var errorDescription: String? {
        switch self {
        case .noGPU: "No Metal GPU is available."
        case .weightsMissing(let name): "The \(name) weights aren't in the app bundle."
        case .weightsCorrupt(let name): "The \(name) weights have an unexpected size."
        case .gpuFailed: "The GPU computation failed."
        }
    }
}

/// MeshNet (BrainChop) inference on the GPU with Metal Performance Shaders Graph.
///
/// Every hidden layer is: dilated 3×3×3 convolution (no bias) → per-channel instance
/// normalisation (ε = 1e-5, optional per-channel scale/bias) → GELU (tanh form).
/// A 1×1×1 classifier with bias and an argmax produce the labels.
/// Layers run one at a time so only two activation volumes live on the GPU at once.
/// Activations are stored in float16; normalisation statistics are computed in float32.
final class MeshNetGPU {
    struct Layer {
        let inChannels: Int
        let dilation: Int
        let weights: Data   // float32, layout [out][in][z][y][x]
        let scale: Data     // float32 [out]
        let bias: Data      // float32 [out]
    }

    let model: SegmentationModel
    let spec: SegmentationModel.Spec
    let layers: [Layer]
    let classifierWeights: Data // float32 [classes][channels]
    let classifierBias: Data    // float32 [classes]

    private let device: MTLDevice
    private let graphDevice: MPSGraphDevice
    private let queue: MTLCommandQueue
    private let dim: Int
    private var layerGraphs: [String: LayerGraph] = [:]

    var deviceName: String { device.name }

    init(model: SegmentationModel, dim: Int) throws {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
            throw MeshNetError.noGPU
        }
        self.model = model
        self.spec = model.spec
        self.device = device
        self.graphDevice = MPSGraphDevice(mtlDevice: device)
        self.queue = queue
        self.dim = dim
        let loaded = try MeshNetGPU.loadWeights(model)
        layers = loaded.0
        classifierWeights = loaded.1
        classifierBias = loaded.2
    }

    // MARK: Weights

    /// Parses BrainChop's raw float32 weight file (same layout as Tools/meshnet_spec.py).
    static func loadWeights(_ model: SegmentationModel) throws -> ([Layer], Data, Data) {
        guard let url = Bundle.main.url(forResource: model.rawValue, withExtension: "bin") else {
            throw MeshNetError.weightsMissing(model.rawValue)
        }
        let raw = try Data(contentsOf: url)
        let floats: [Float] = raw.withUnsafeBytes { buffer in
            (0..<(raw.count / 4)).map { Float(bitPattern: UInt32(littleEndian: buffer.loadUnaligned(fromByteOffset: $0 * 4, as: UInt32.self))) }
        }
        let spec = model.spec
        let chan = spec.channels, ncls = spec.classes
        var offset = 0
        func take(_ n: Int) throws -> ArraySlice<Float> {
            guard offset + n <= floats.count else { throw MeshNetError.weightsCorrupt(model.rawValue) }
            defer { offset += n }
            return floats[offset..<(offset + n)]
        }
        func data(_ values: [Float]) -> Data { values.withUnsafeBufferPointer { Data(buffer: $0) } }

        var layers: [Layer] = []
        for (index, dilation) in spec.dilations.enumerated() {
            let cin = index == 0 ? 1 : chan
            let src = Array(try take(27 * cin * chan))
            // Source: [tap][in][out]; tap = dz·9 + dy·3 + dx, or dx·9 + dy·3 + dz when transposed.
            var w = [Float](repeating: 0, count: src.count)
            for o in 0..<chan {
                for i in 0..<cin {
                    for dz in 0..<3 {
                        for dy in 0..<3 {
                            for dx in 0..<3 {
                                let tap = spec.transposeTaps ? dx * 9 + dy * 3 + dz : dz * 9 + dy * 3 + dx
                                let dst = (((o * cin + i) * 3 + dz) * 3 + dy) * 3 + dx
                                w[dst] = src[(tap * cin + i) * chan + o]
                            }
                        }
                    }
                }
            }
            var scale = [Float](repeating: 1, count: chan)
            var bias = [Float](repeating: 0, count: chan)
            if spec.hasAffine {
                let affine = Array(try take(chan * chan))
                bias = Array(try take(chan))
                scale = (0..<chan).map { affine[$0 * chan + $0] }
            }
            layers.append(Layer(inChannels: cin, dilation: dilation, weights: data(w), scale: data(scale), bias: data(bias)))
        }
        let cw = Array(try take(chan * ncls)) // [chan][ncls]
        let cb = Array(try take(ncls))
        guard offset == floats.count else { throw MeshNetError.weightsCorrupt(model.rawValue) }
        var classifier = [Float](repeating: 0, count: chan * ncls) // [ncls][chan]
        for k in 0..<ncls { for c in 0..<chan { classifier[k * chan + c] = cw[c * ncls + k] } }
        return (layers, data(classifier), data(cb))
    }

    // MARK: Inference

    /// `input`: normalised intensities, dim³, index = x + dim·y + dim²·z. Returns labels in the same order.
    func run(_ input: [Float], progress: (Int, Int) -> Void) throws -> [UInt8] {
        let d = NSNumber(value: dim)
        var current = MPSGraphTensorData(device: graphDevice,
                                         data: input.withUnsafeBufferPointer { Data(buffer: $0) },
                                         shape: [1, 1, d, d, d], dataType: .float32)
        let total = layers.count + 1
        for (index, layer) in layers.enumerated() {
            progress(index + 1, total)
            let key = "\(layer.inChannels)-\(layer.dilation)-\(index == 0)"
            let lg: LayerGraph
            if let cached = layerGraphs[key] {
                lg = cached
            } else {
                lg = LayerGraph(inChannels: layer.inChannels, outChannels: spec.channels, dilation: layer.dilation,
                                dim: dim, inputIsFloat32: index == 0)
                layerGraphs[key] = lg
            }
            let c = NSNumber(value: spec.channels)
            let feeds: [MPSGraphTensor: MPSGraphTensorData] = [
                lg.input: current,
                lg.weights: MPSGraphTensorData(device: graphDevice, data: layer.weights,
                                               shape: [c, NSNumber(value: layer.inChannels), 3, 3, 3], dataType: .float32),
                lg.scale: MPSGraphTensorData(device: graphDevice, data: layer.scale, shape: [1, c, 1, 1, 1], dataType: .float32),
                lg.bias: MPSGraphTensorData(device: graphDevice, data: layer.bias, shape: [1, c, 1, 1, 1], dataType: .float32),
            ]
            let results = lg.graph.run(with: queue, feeds: feeds, targetTensors: [lg.output], targetOperations: nil)
            guard let next = results[lg.output] else { throw MeshNetError.gpuFailed }
            current = next
        }

        progress(total, total)
        let classifier = ClassifierGraph(channels: spec.channels, classes: spec.classes, dim: dim)
        let feeds: [MPSGraphTensor: MPSGraphTensorData] = [
            classifier.input: current,
            classifier.weights: MPSGraphTensorData(device: graphDevice, data: classifierWeights,
                                                   shape: [NSNumber(value: spec.classes), NSNumber(value: spec.channels), 1, 1, 1],
                                                   dataType: .float32),
            classifier.bias: MPSGraphTensorData(device: graphDevice, data: classifierBias,
                                                shape: [1, NSNumber(value: spec.classes), 1, 1, 1], dataType: .float32),
        ]
        let results = classifier.graph.run(with: queue, feeds: feeds, targetTensors: [classifier.output], targetOperations: nil)
        guard let labels = results[classifier.output] else { throw MeshNetError.gpuFailed }
        var out = [UInt8](repeating: 0, count: dim * dim * dim)
        out.withUnsafeMutableBytes { buffer in
            labels.mpsndarray().readBytes(buffer.baseAddress!, strideBytes: nil)
        }
        return out
    }
}

/// conv → instance norm → affine → GELU, for one (in channels, dilation) combination.
private final class LayerGraph {
    let graph = MPSGraph()
    let input: MPSGraphTensor
    let weights: MPSGraphTensor
    let scale: MPSGraphTensor
    let bias: MPSGraphTensor
    let output: MPSGraphTensor

    init(inChannels: Int, outChannels: Int, dilation d: Int, dim: Int, inputIsFloat32: Bool) {
        let n = NSNumber(value: dim)
        let cin = NSNumber(value: inChannels), cout = NSNumber(value: outChannels)
        input = graph.placeholder(shape: [1, cin, n, n, n], dataType: inputIsFloat32 ? .float32 : .float16, name: "input")
        weights = graph.placeholder(shape: [cout, cin, 3, 3, 3], dataType: .float32, name: "weights")
        scale = graph.placeholder(shape: [1, cout, 1, 1, 1], dataType: .float32, name: "scale")
        bias = graph.placeholder(shape: [1, cout, 1, 1, 1], dataType: .float32, name: "bias")

        let x16 = inputIsFloat32 ? graph.cast(input, to: .float16, name: "x16") : input
        let w16 = graph.cast(weights, to: .float16, name: "w16")
        let maybeDescriptor: MPSGraphConvolution3DOpDescriptor? = MPSGraphConvolution3DOpDescriptor(
            strideInX: 1, strideInY: 1, strideInZ: 1,
            dilationRateInX: d, dilationRateInY: d, dilationRateInZ: d,
            groups: 1,
            paddingLeft: d, paddingRight: d, paddingTop: d, paddingBottom: d, paddingFront: d, paddingBack: d,
            paddingStyle: .explicit, dataLayout: .NCDHW, weightsLayout: .OIDHW
        )
        let descriptor = maybeDescriptor!
        let conv = graph.convolution3D(x16, weights: w16, descriptor: descriptor, name: "conv")

        // Statistics in float32 over the whole volume (instance norm).
        let conv32 = graph.cast(conv, to: .float32, name: "conv32")
        let axes: [NSNumber] = [2, 3, 4]
        let mean32 = graph.mean(of: conv32, axes: axes, name: "mean")
        let variance32 = graph.variance(of: conv32, mean: mean32, axes: axes, name: "variance")
        let epsilon = graph.constant(1e-5, dataType: .float32)
        let invStd32 = graph.reciprocal(with: graph.squareRoot(with: graph.addition(variance32, epsilon, name: nil), name: nil), name: nil)
        let gain16 = graph.cast(graph.multiplication(invStd32, scale, name: nil), to: .float16, name: nil)
        let shift16 = graph.cast(graph.subtraction(bias, graph.multiplication(mean32, graph.multiplication(invStd32, scale, name: nil), name: nil), name: nil),
                                 to: .float16, name: nil)
        // y = conv · gain + shift   (≡ (conv − mean)/std · scale + bias)
        let y = graph.addition(graph.multiplication(conv, gain16, name: nil), shift16, name: "normalised")

        // GELU, tanh approximation: 0.5·y·(1 + tanh(√(2/π)·(y + 0.044715·y³)))
        let half = graph.constant(0.5, dataType: .float16)
        let one = graph.constant(1, dataType: .float16)
        let k0 = graph.constant(0.7978845608, dataType: .float16)
        let k1 = graph.constant(0.044715, dataType: .float16)
        let cube = graph.multiplication(graph.multiplication(y, y, name: nil), y, name: nil)
        let inner = graph.multiplication(k0, graph.addition(y, graph.multiplication(k1, cube, name: nil), name: nil), name: nil)
        let gate = graph.addition(one, graph.tanh(with: inner, name: nil), name: nil)
        output = graph.multiplication(graph.multiplication(half, y, name: nil), gate, name: "gelu")
    }
}

/// 1×1×1 classifier + argmax, processed in slabs so the full logit volume is never materialised.
private final class ClassifierGraph {
    let graph = MPSGraph()
    let input: MPSGraphTensor
    let weights: MPSGraphTensor
    let bias: MPSGraphTensor
    let output: MPSGraphTensor

    init(channels: Int, classes: Int, dim: Int, slab: Int = 32) {
        let n = NSNumber(value: dim)
        input = graph.placeholder(shape: [1, NSNumber(value: channels), n, n, n], dataType: .float16, name: "hidden")
        weights = graph.placeholder(shape: [NSNumber(value: classes), NSNumber(value: channels), 1, 1, 1], dataType: .float32, name: "weights")
        bias = graph.placeholder(shape: [1, NSNumber(value: classes), 1, 1, 1], dataType: .float32, name: "bias")
        let w16 = graph.cast(weights, to: .float16, name: nil)
        let b16 = graph.cast(bias, to: .float16, name: nil)
        let maybeDescriptor: MPSGraphConvolution3DOpDescriptor? = MPSGraphConvolution3DOpDescriptor(
            strideInX: 1, strideInY: 1, strideInZ: 1,
            dilationRateInX: 1, dilationRateInY: 1, dilationRateInZ: 1,
            groups: 1,
            paddingLeft: 0, paddingRight: 0, paddingTop: 0, paddingBottom: 0, paddingFront: 0, paddingBack: 0,
            paddingStyle: .explicit, dataLayout: .NCDHW, weightsLayout: .OIDHW
        )
        let descriptor = maybeDescriptor!
        var parts: [MPSGraphTensor] = []
        var start = 0
        while start < dim {
            let length = min(slab, dim - start)
            let part = graph.sliceTensor(input, dimension: 2, start: start, length: length, name: nil)
            let logits = graph.addition(graph.convolution3D(part, weights: w16, descriptor: descriptor, name: nil), b16, name: nil)
            parts.append(graph.reductionArgMaximum(with: logits, axis: 1, name: nil))
            start += length
        }
        let labels = parts.count == 1 ? parts[0] : graph.concatTensors(parts, dimension: 2, name: "labels")
        output = graph.cast(labels, to: .uInt8, name: "labels8")
    }
}
