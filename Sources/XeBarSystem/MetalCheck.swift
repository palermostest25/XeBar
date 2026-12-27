import Foundation
import IOKit
import Metal
import XeBarCore

/// Runs real GPU work and compares the results with the CPU.
public enum MetalCheck {
    static let source = """
    #include <metal_stdlib>
    using namespace metal;
    kernel void mix(device const uint *input [[buffer(0)]], device uint *output [[buffer(1)]], uint i [[thread_position_in_grid]]) {
        uint v = input[i];
        for (uint n = 0; n < 32; n++) { v = v * 1664525u + 1013904223u; v ^= v >> 13; }
        output[i] = v;
    }
    struct V { float4 position [[position]]; };
    vertex V corner(uint id [[vertex_id]]) { V o; o.position = float4(id == 1 ? 3.0 : -1.0, id == 2 ? 3.0 : -1.0, 0, 1); return o; }
    fragment float4 color(V in [[stage_in]]) { return float4(in.position.x / 64.0, in.position.y / 64.0, 0.25, 1); }
    """

    public static func defaultDeviceName() -> String? { MTLCreateSystemDefaultDevice()?.name }

    static func isIntel(_ device: MTLDevice) -> Bool {
        guard let match = IORegistryEntryIDMatching(device.registryID) else { return false }
        let entry = IOServiceGetMatchingService(kIOMainPortDefault, match)
        guard entry != 0 else { return false }
        defer { IOObjectRelease(entry) }
        let options = IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents)
        let vendor = IORegistryEntrySearchCFProperty(entry, kIOServicePlane, "vendor-id" as CFString, kCFAllocatorDefault, options) as? Data
        return Parsers.littleEndian(vendor).map { $0 & 0xFFFF == 0x8086 } ?? false
    }

    public static func run() -> MetalReport {
        guard let device = MTLCreateSystemDefaultDevice() else { return MetalReport(deviceName: "None", isIntel: false, workloadPassed: false, detail: "macOS did not offer a Metal device.") }
        func report(_ passed: Bool, _ detail: String) -> MetalReport { MetalReport(deviceName: device.name, isIntel: isIntel(device), workloadPassed: passed, detail: detail) }
        do {
            let library = try device.makeLibrary(source: source, options: nil), count = 65_536
            guard let queue = device.makeCommandQueue(), let function = library.makeFunction(name: "mix") else { return report(false, "The test program could not be prepared.") }
            let pipeline = try device.makeComputePipelineState(function: function)
            let input = (0..<count).map { UInt32($0) &* 2_654_435_761 }
            let shared: MTLResourceOptions = .storageModeShared
            guard let a = device.makeBuffer(bytes: input, length: count * 4, options: shared), let b = device.makeBuffer(length: count * 4, options: shared),
                  let command = queue.makeCommandBuffer(), let compute = command.makeComputeCommandEncoder() else { return report(false, "GPU memory could not be reserved.") }
            compute.setComputePipelineState(pipeline)
            compute.setBuffer(a, offset: 0, index: 0)
            compute.setBuffer(b, offset: 0, index: 1)
            compute.dispatchThreadgroups(MTLSize(width: count / 64, height: 1, depth: 1), threadsPerThreadgroup: MTLSize(width: 64, height: 1, depth: 1))
            compute.endEncoding()

            let size = 64
            let texture = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba8Unorm, width: size, height: size, mipmapped: false)
            texture.usage = .renderTarget
            texture.storageMode = .private
            let render = MTLRenderPipelineDescriptor()
            render.vertexFunction = library.makeFunction(name: "corner")
            render.fragmentFunction = library.makeFunction(name: "color")
            render.colorAttachments[0].pixelFormat = .rgba8Unorm
            let pass = MTLRenderPassDescriptor()
            guard let target = device.makeTexture(descriptor: texture), let pixels = device.makeBuffer(length: size * size * 4, options: shared) else { return report(false, "GPU memory could not be reserved.") }
            pass.colorAttachments[0].texture = target
            pass.colorAttachments[0].loadAction = .clear
            pass.colorAttachments[0].storeAction = .store
            guard let draw = command.makeRenderCommandEncoder(descriptor: pass) else { return report(false, "Drawing could not start.") }
            draw.setRenderPipelineState(try device.makeRenderPipelineState(descriptor: render))
            draw.drawPrimitives(type: .triangle, vertexStart: 0, vertexCount: 3)
            draw.endEncoding()
            guard let copy = command.makeBlitCommandEncoder() else { return report(false, "The picture could not be read back.") }
            copy.copy(from: target, sourceSlice: 0, sourceLevel: 0, sourceOrigin: .init(), sourceSize: MTLSize(width: size, height: size, depth: 1), to: pixels, destinationOffset: 0, destinationBytesPerRow: size * 4, destinationBytesPerImage: size * size * 4)
            copy.endEncoding()

            let done = DispatchSemaphore(value: 0)
            command.addCompletedHandler { _ in done.signal() }
            command.commit()
            guard done.wait(timeout: .now() + 15) == .success else { return report(false, "The GPU did not finish within 15 seconds.") }
            if let error = command.error { return report(false, error.localizedDescription) }

            let output = b.contents().bindMemory(to: UInt32.self, capacity: count)
            for i in 0..<count {
                var v = input[i]
                for _ in 0..<32 { v = v &* 1_664_525 &+ 1_013_904_223; v ^= v >> 13 }
                if output[i] != v { return report(false, "A calculation returned a wrong result.") }
            }
            let bytes = pixels.contents().bindMemory(to: UInt8.self, capacity: size * size * 4)
            for y in 0..<size { for x in 0..<size {
                let p = (y * size + x) * 4
                let expected = [(Double(x) + 0.5) / 64 * 255, (Double(y) + 0.5) / 64 * 255, 63.75, 255]
                for c in 0..<4 where abs(Double(bytes[p + c]) - expected[c]) > 2 { return report(false, "A drawing test returned wrong pixels.") }
            } }
            return report(true, "Calculated 65,536 values and drew a test picture correctly.")
        } catch { return report(false, error.localizedDescription) }
    }
}
