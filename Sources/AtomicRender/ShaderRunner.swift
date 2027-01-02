#if os(macOS)
import CoreGraphics
import Foundation
import Metal

/// Calls the functions of the app for each pixel of a bitmap.
///
/// Metal puts the function together with those that read its arguments, and in doing so finds out whether it takes them: one
/// called with others is not run.
@MainActor final class ShaderRunner {
    static let shared: ShaderRunner? = MTLCreateSystemDefaultDevice().flatMap { ShaderRunner(device: $0) }

    /// What the function is asked for: the color of a pixel from the one it has, the place a pixel is taken from, the color
    /// of a pixel from those around, or the color of a pixel of nothing.
    enum Use: String { case color, distortion, layer, fill }

    private struct Key: Hashable {
        let library: RenderShader.Library
        let name: String
        let use: Use
        let readers: [String]
    }

    private let device: any MTLDevice
    private let queue: any MTLCommandQueue
    private let readers: any MTLLibrary
    private var libraries: [RenderShader.Library: (any MTLLibrary)?] = [:]
    private var kernels: [String: any MTLFunction] = [:]
    private var pipelines: [Key: (any MTLComputePipelineState)?] = [:]
    /// The latest images that were given to a function.
    private var textures: [(argument: RenderShader.Argument, space: CGColorSpace, texture: any MTLTexture)] = []

    init?(device: any MTLDevice, queue: (any MTLCommandQueue)? = nil) {
        guard let queue = queue ?? device.makeCommandQueue(),
              let readers = try? device.makeLibrary(source: Self.readerSource, options: nil)
        else { return nil }
        (self.device, self.queue, self.readers) = (device, queue, readers)
    }

    /// Runs `shader` directly on GPU textures in the shared command queue without CPU readback.
    /// `transform` maps local coordinates to root device pixels (y down), and `(originX, originY)` is the top-left of
    /// `source` and the returned texture in root device pixels.
    func runOnGPU(_ shader: RenderShader, as use: Use, source: (any MTLTexture)?, width: Int, height: Int,
                  originX: Int, originY: Int, transform: CGAffineTransform, space: CGColorSpace,
                  images: (RenderDisplayList, Double, Double, Double) -> CGImage?) -> (any MTLTexture)? {
        guard width > 0, height > 0, width <= 16384, height <= 16384 else { return nil }
        if use != .fill, source == nil { return nil }
        let place = shader.place
        let toPixels = CGAffineTransform(a: place.a, b: place.b, c: place.c, d: place.d, tx: place.tx, ty: place.ty)
            .concatenating(transform)
            .concatenating(CGAffineTransform(translationX: -Double(originX), y: -Double(originY)))
        guard abs(toPixels.a * toPixels.d - toPixels.b * toPixels.c) > 1e-12 else { return nil }
        guard let arguments = Arguments(shader, space: space, images: { argument in
            self.texture(of: argument, space: space, images: images)
        }), let pipeline = pipeline(for: shader, use: use, readers: arguments.readers) else { return nil }

        let description = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: width, height: height, mipmapped: false)
        description.usage = [.shaderRead, .shaderWrite]
        description.storageMode = .private
        guard let result = device.makeTexture(descriptor: description) else { return nil }

        let from = toPixels.inverted(), wide = Double(width), high = Double(height)
        let numbers: [Double] = [
            from.a, from.b, from.c, from.d, from.tx, from.ty,
            toPixels.a / wide, toPixels.b / high, toPixels.c / wide, toPixels.d / high, toPixels.tx / wide, toPixels.ty / high,
            0.5 / wide, 0.5 / high, 1 - 0.5 / wide, 1 - 0.5 / high, shader.opacity, 0,
        ]
        let uniforms = numbers.map { Float($0) }
        guard let commands = queue.makeCommandBuffer(), let encoder = commands.makeComputeCommandEncoder() else { return nil }
        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(result, index: 0)
        encoder.setTexture(source, index: 1)
        for (index, texture) in arguments.textures.enumerated() { encoder.setTexture(texture, index: index + 2) }
        encoder.setBytes(uniforms, length: uniforms.count * MemoryLayout<Float>.stride, index: 0)
        if arguments.bytes.count <= 4096 {
            arguments.bytes.withUnsafeBytes { encoder.setBytes($0.baseAddress!, length: $0.count, index: 1) }
        } else {
            guard let data = arguments.bytes.withUnsafeBytes({ device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared) }) else {
                encoder.endEncoding()
                return nil
            }
            encoder.setBuffer(data, offset: 0, index: 1)
        }
        let across = pipeline.threadExecutionWidth, down = max(1, pipeline.maxTotalThreadsPerThreadgroup / across)
        encoder.dispatchThreadgroups(MTLSize(width: (width + across - 1) / across, height: (height + down - 1) / down, depth: 1),
                                     threadsPerThreadgroup: MTLSize(width: across, height: down, depth: 1))
        encoder.endEncoding()
        commands.commit()
        return result
    }

    /// The color each pixel of `area` gets, which is that of `input`; `nil` when the function cannot be run.
    ///
    /// `transform` goes from the coordinates the shader is placed in to those of the pixels, which grow upwards.
    func run(_ shader: RenderShader, as use: Use, on input: CGContext?, over area: CGRect, transform: CGAffineTransform,
             space: CGColorSpace, images: (RenderDisplayList, Double, Double, Double) -> CGImage?) -> CGImage? {
        let width = Int(area.width), height = Int(area.height), place = shader.place
        guard width > 0, height > 0, width <= 16384, height <= 16384 else { return nil }
        let toPixels = CGAffineTransform(a: place.a, b: place.b, c: place.c, d: place.d, tx: place.tx, ty: place.ty)
            .concatenating(transform)
            .concatenating(CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: -area.minX, ty: area.maxY))
        guard abs(toPixels.a * toPixels.d - toPixels.b * toPixels.c) > 1e-12 else { return nil }
        guard let arguments = Arguments(shader, space: space, images: { argument in
            self.texture(of: argument, space: space, images: images)
        }), let pipeline = pipeline(for: shader, use: use, readers: arguments.readers) else { return nil }

        let description = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: width, height: height, mipmapped: false)
        description.usage = [.shaderRead, .shaderWrite]
        guard let result = device.makeTexture(descriptor: description) else { return nil }
        var source: (any MTLTexture)?
        if use != .fill {
            guard let data = input?.data, let input, let texture = device.makeTexture(descriptor: description) else { return nil }
            texture.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0, withBytes: data, bytesPerRow: input.bytesPerRow)
            source = texture
        }

        // From a pixel to its position, from a position to a part of the bitmap, and the first and last of those.
        let from = toPixels.inverted(), wide = Double(width), high = Double(height)
        let numbers: [Double] = [
            from.a, from.b, from.c, from.d, from.tx, from.ty,
            toPixels.a / wide, toPixels.b / high, toPixels.c / wide, toPixels.d / high, toPixels.tx / wide, toPixels.ty / high,
            0.5 / wide, 0.5 / high, 1 - 0.5 / wide, 1 - 0.5 / high, shader.opacity, 0,
        ]
        let uniforms = numbers.map { Float($0) }
        // The rows of a buffer start at whole numbers of these on every device.
        let row = (width * 4 + 255) / 256 * 256
        guard let pixels = device.makeBuffer(length: row * height, options: .storageModeShared),
              let data = arguments.bytes.withUnsafeBytes({ device.makeBuffer(bytes: $0.baseAddress!, length: $0.count, options: .storageModeShared) }),
              let commands = queue.makeCommandBuffer(), let encoder = commands.makeComputeCommandEncoder() else { return nil }
        encoder.setComputePipelineState(pipeline)
        encoder.setTexture(result, index: 0)
        encoder.setTexture(source, index: 1)
        for (index, texture) in arguments.textures.enumerated() { encoder.setTexture(texture, index: index + 2) }
        encoder.setBytes(uniforms, length: uniforms.count * MemoryLayout<Float>.stride, index: 0)
        encoder.setBuffer(data, offset: 0, index: 1)
        let across = pipeline.threadExecutionWidth, down = max(1, pipeline.maxTotalThreadsPerThreadgroup / across)
        encoder.dispatchThreadgroups(MTLSize(width: (width + across - 1) / across, height: (height + down - 1) / down, depth: 1),
                                     threadsPerThreadgroup: MTLSize(width: across, height: down, depth: 1))
        encoder.endEncoding()
        guard let copy = commands.makeBlitCommandEncoder() else { return nil }
        copy.copy(from: result, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(), sourceSize: MTLSize(width: width, height: height, depth: 1),
                  to: pixels, destinationOffset: 0, destinationBytesPerRow: row, destinationBytesPerImage: row * height)
        copy.endEncoding()
        commands.commit()
        commands.waitUntilCompleted()
        guard commands.status == .completed,
              let provider = CGDataProvider(data: Data(bytes: pixels.contents(), count: row * height) as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: row, space: space,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue), provider: provider,
                       decode: nil, shouldInterpolate: false, intent: .defaultIntent)
    }

    // MARK: Functions

    private func library(_ place: RenderShader.Library) -> (any MTLLibrary)? {
        if let known = libraries[place] { return known }
        let library: (any MTLLibrary)?
        do {
            library = switch place {
            case .main: device.makeDefaultLibrary()
            case let .bundle(path): try Bundle(path: path).map { try device.makeDefaultLibrary(bundle: $0) }
            case let .file(url): try device.makeLibrary(URL: url)
            case let .data(data): try data.withUnsafeBytes { try device.makeLibrary(data: DispatchData(bytes: $0) as dispatch_data_t) }
            }
            if library == nil { Self.say("There is no shader library in \(place).") }
        } catch {
            library = nil
            Self.say("The shader library \(place) cannot be read: \(error.localizedDescription)")
        }
        libraries[place] = .some(library)
        return library
    }

    private func pipeline(for shader: RenderShader, use: Use, readers: [String]) -> (any MTLComputePipelineState)? {
        let key = Key(library: shader.library, name: shader.name, use: use, readers: readers)
        if let known = pipelines[key] { return known }
        var pipeline: (any MTLComputePipelineState)?
        if let library = library(shader.library) {
            if let function = library.makeFunction(name: shader.name) {
                do { pipeline = try makePipeline(function, use: use, readers: readers) }
                catch { Self.say("The shader \(shader.name) cannot be called as it is: \(error.localizedDescription)") }
            } else {
                Self.say("There is no shader named \(shader.name).")
            }
        }
        pipelines[key] = .some(pipeline)
        return pipeline
    }

    private func makePipeline(_ function: any MTLFunction, use: Use, readers names: [String]) throws -> any MTLComputePipelineState {
        // What the function put together takes: the position, what its use adds, the arguments and their images.
        var inputs: [String] = ["float2"]
        func input(_ type: String) -> MTLFunctionStitchingInputNode {
            inputs.append(type)
            return MTLFunctionStitchingInputNode(argumentIndex: inputs.count - 1)
        }
        var nodes: [MTLFunctionStitchingFunctionNode] = []
        var used: Set<String> = []
        func call(_ name: String, _ arguments: [any MTLFunctionStitchingNode]) -> MTLFunctionStitchingFunctionNode {
            let node = MTLFunctionStitchingFunctionNode(name: name, arguments: arguments, controlDependencies: [])
            nodes.append(node)
            used.insert(name)
            return node
        }
        var arguments: [any MTLFunctionStitchingNode] = [MTLFunctionStitchingInputNode(argumentIndex: 0)]
        switch use {
        case .color: arguments.append(input("half4"))
        case .layer: arguments.append(call("atomic_layer", [input("texture2d<half>"), input("constant float2 *")]))
        case .distortion, .fill: break
        }
        if names.contains(where: { $0 != Self.imageReader }) {
            let base = input("device const uchar *")
            var place: any MTLFunctionStitchingNode = base
            for (index, name) in names.filter({ $0 != Self.imageReader }).enumerated() {
                if index > 0 { place = call("atomic_next", [place]) }
                arguments.append(call(name, Self.takesBase.contains(name) ? [place, base] : [place]))
            }
        }
        // The images go last in what is passed, but where they are among the arguments.
        var ordered: [any MTLFunctionStitchingNode] = Array(arguments.prefix(use == .color || use == .layer ? 2 : 1))
        var numbers = arguments.dropFirst(ordered.count).makeIterator()
        for name in names { ordered.append(name == Self.imageReader ? input("texture2d<half>") : numbers.next()!) }

        let output = MTLFunctionStitchingFunctionNode(name: function.name, arguments: ordered, controlDependencies: [])
        let description = MTLStitchedLibraryDescriptor()
        description.functions = [function] + used.compactMap { readers.makeFunction(name: $0) }
        description.functionGraphs = [MTLFunctionStitchingGraph(functionName: "atomic_body", nodes: nodes, outputNode: output, attributes: [])]
        let body = try device.makeLibrary(stitchedDescriptor: description).makeFunction(name: "atomic_body")
        let linked = MTLLinkedFunctions()
        linked.privateFunctions = body.map { [$0] }
        let pipeline = MTLComputePipelineDescriptor()
        pipeline.computeFunction = try kernel(use, inputs: inputs)
        pipeline.linkedFunctions = linked
        return try device.makeComputePipelineState(descriptor: pipeline, options: [], reflection: nil)
    }

    /// The function that goes through the pixels, for a body that takes `inputs`.
    private func kernel(_ use: Use, inputs: [String]) throws -> any MTLFunction {
        let key = ([use.rawValue] + inputs).joined(separator: " ")
        if let known = kernels[key] { return known }
        var image = 0
        let passed = inputs.enumerated().map { index, type in
            switch type {
            case "float2": return "p"
            case "half4": return "source.read(id)"
            case "constant float2 *": return "u + 3"
            case "device const uchar *": return "data"
            default:
                if use == .layer, index == 1 { return "source" }
                image += 1
                return "image\(image - 1)"
            }
        }.joined(separator: ", ")
        let images = (0..<image).map { "texture2d<half> image\($0) [[texture(\($0 + 2))]], " }.joined()
        let result = switch use {
        case .color, .layer, .fill: "atomic_body(\(passed))"
        case .distortion: "atomic_layer(source, u + 3).sample(atomic_body(\(passed)))"
        }
        let source = Self.layerSource + """
            [[visible]] \(use == .distortion ? "float2" : "half4") atomic_body(\(inputs.joined(separator: ", ")));
            kernel void atomic_run(texture2d<half, access::write> result [[texture(0)]], texture2d<half> source [[texture(1)]], \(images)
                                   constant float2 *u [[buffer(0)]], device const uchar *data [[buffer(1)]], uint2 id [[thread_position_in_grid]]) {
                if (id.x >= result.get_width() || id.y >= result.get_height()) return;
                float2 at = float2(id) + 0.5;
                float2 p = at.x * u[0] + at.y * u[1] + u[2];
                result.write(\(result) * half(u[8].x), id);
            }
            """
        guard let kernel = try device.makeLibrary(source: source, options: nil).makeFunction(name: "atomic_run") else { throw RenderError.bitmapCreationFailed }
        kernels[key] = kernel
        return kernel
    }

    // MARK: Arguments

    nonisolated static let imageReader = "atomic_image"
    /// The ones that read something told by how far it is from the first argument.
    private static let takesBase: Set = ["atomic_floats", "atomic_colors", "atomic_bytes"]

    /// The arguments of a call as they are in memory: sixteen bytes for each, and the arrays after all of them.
    private struct Arguments {
        let readers: [String]
        let bytes: [UInt8]
        let textures: [any MTLTexture]

        init?(_ shader: RenderShader, space: CGColorSpace, images: (RenderShader.Argument) -> (any MTLTexture)?) {
            var slots: [[UInt8]] = [], arrays: [UInt8] = [], readers: [String] = [], textures: [any MTLTexture] = []
            func bytes<T>(_ values: [T]) -> [UInt8] { values.withUnsafeBytes { Array($0) } }
            func color(_ color: RenderColor) -> [Float] {
                let parts = color.components(in: space)
                return [parts[0] * parts[3], parts[1] * parts[3], parts[2] * parts[3], parts[3]].map { Float($0) }
            }
            let isArray = { (argument: RenderShader.Argument) -> Bool in
                switch argument { case .floatArray, .colorArray, .data: true; default: false }
            }
            let isImage = { (argument: RenderShader.Argument) -> Bool in if case .image = argument { true } else { false } }
            let start = shader.arguments.reduce(0) { $0 + (isImage($1) ? 0 : isArray($1) ? 2 : 1) } * 16
            for argument in shader.arguments {
                func addArray(_ reader: String, _ content: [UInt8], count: Int) {
                    readers += [reader, "atomic_count"]
                    slots += [bytes([UInt32(start + arrays.count)]), bytes([Int32(count)])]
                    arrays += content + [UInt8](repeating: 0, count: (16 - content.count % 16) % 16)
                }
                switch argument {
                case let .floats(values):
                    guard (1...4).contains(values.count) else { return nil }
                    readers.append(["atomic_float", "atomic_float2", "atomic_float3", "atomic_float4"][values.count - 1])
                    slots.append(bytes(values))
                case .boundingRect:
                    readers.append("atomic_float4")
                    slots.append(bytes([Float(shader.box.x), Float(shader.box.y), Float(shader.box.width), Float(shader.box.height)]))
                case let .color(value):
                    readers.append("atomic_color")
                    slots.append(bytes(color(value)))
                case let .floatArray(values): addArray("atomic_floats", bytes(values), count: values.count)
                case let .colorArray(values): addArray("atomic_colors", bytes(values.flatMap(color).map { Float16($0) }), count: values.count)
                case let .data(data): addArray("atomic_bytes", Array(data), count: data.count)
                case .image:
                    guard let texture = images(argument) else { return nil }
                    readers.append(ShaderRunner.imageReader)
                    textures.append(texture)
                }
            }
            // Even an empty array is somewhere.
            self.bytes = slots.flatMap { $0 + [UInt8](repeating: 0, count: 16 - $0.count) } + arrays + [UInt8](repeating: 0, count: 16)
            (self.readers, self.textures) = (readers, textures)
        }
    }

    private func texture(of argument: RenderShader.Argument, space: CGColorSpace,
                         images: (RenderDisplayList, Double, Double, Double) -> CGImage?) -> (any MTLTexture)? {
        if let known = textures.first(where: { $0.space == space && $0.argument == argument }) { return known.texture }
        guard case let .image(image, width, height, scale) = argument, let drawn = images(image, width, height, scale),
              let bitmap = CGContext(data: nil, width: drawn.width, height: drawn.height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                     bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        bitmap.draw(drawn, in: CGRect(x: 0, y: 0, width: drawn.width, height: drawn.height))
        let description = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: drawn.width, height: drawn.height, mipmapped: false)
        guard let data = bitmap.data, let texture = device.makeTexture(descriptor: description) else { return nil }
        texture.replace(region: MTLRegionMake2D(0, 0, drawn.width, drawn.height), mipmapLevel: 0, withBytes: data, bytesPerRow: bitmap.bytesPerRow)
        textures = textures.suffix(15) + [(argument, space, texture)]
        return texture
    }

    private static func say(_ message: String) { FileHandle.standardError.write(Data(("AtomicRender: " + message + "\n").utf8)) }

    // MARK: Sources

    /// What a function that takes a layer knows it as: its name and what is in it are those of the header it is compiled with.
    private static let layerSource = """
        #include <metal_stdlib>
        using namespace metal;
        namespace SwiftUI {
        struct Layer {
            texture2d<half> tex;
            float2 info[5];
            half4 sample(float2 p) const {
                float2 at = p.x * info[0] + p.y * info[1] + info[2];
                return tex.sample(sampler(filter::linear), clamp(at, info[3], info[4]));
            }
        };
        }
        static inline SwiftUI::Layer atomic_layer(texture2d<half> source, constant float2 *u) {
            SwiftUI::Layer layer;
            layer.tex = source;
            for (int i = 0; i < 5; i++) layer.info[i] = u[i];
            return layer;
        }

        """

    private static let readerSource = layerSource.replacingOccurrences(of: "static inline", with: "[[stitchable]]") + """
        [[stitchable]] device const uchar *atomic_next(device const uchar *d) { return d + 16; }
        [[stitchable]] float atomic_float(device const uchar *d) { return *(device const float *)d; }
        [[stitchable]] float2 atomic_float2(device const uchar *d) { return *(device const float2 *)d; }
        [[stitchable]] float3 atomic_float3(device const uchar *d) { return float3(*(device const packed_float3 *)d); }
        [[stitchable]] float4 atomic_float4(device const uchar *d) { return *(device const float4 *)d; }
        [[stitchable]] half4 atomic_color(device const uchar *d) { return half4(*(device const float4 *)d); }
        [[stitchable]] int atomic_count(device const uchar *d) { return *(device const int *)d; }
        [[stitchable]] device const float *atomic_floats(device const uchar *d, device const uchar *base) {
            return (device const float *)(base + *(device const uint *)d);
        }
        [[stitchable]] device const half4 *atomic_colors(device const uchar *d, device const uchar *base) {
            return (device const half4 *)(base + *(device const uint *)d);
        }
        [[stitchable]] device const void *atomic_bytes(device const uchar *d, device const uchar *base) {
            return base + *(device const uint *)d;
        }
        """
}

extension RenderColor {
    /// The red, green, blue and opacity it has in `space`.
    func components(in space: CGColorSpace) -> [Double] {
        guard let parts = cgColor.converted(to: space, intent: .defaultIntent, options: nil)?.components, parts.count == 4 else {
            return [red, green, blue, alpha]
        }
        return parts.map { Double($0) }
    }
}
#endif
