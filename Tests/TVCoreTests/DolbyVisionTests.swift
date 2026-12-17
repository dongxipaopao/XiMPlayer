import CoreVideo
import Foundation
import Testing
import TVMedia
@testable import TVCore

/// Dolby Vision 5 reshaped into BT.2020 PQ: `tvm_dovi_pixel` on the CPU, `tvm_compose` on the GPU.
struct DolbyVisionTests {
    /// A mapping that keeps its reshaped samples as they are: no offset, LMS and RGB unchanged.
    private func passThrough() -> TVMReshaping {
        var mapping = TVMReshaping()
        for i in [0, 4, 8] { mapping.set(\.toLMS, i, Float(1)); mapping.set(\.toRGB, i, Float(1)) }
        return mapping
    }

    private func pixel(_ mapping: TVMReshaping, _ y: Float, _ cb: Float, _ cr: Float) -> [Float] {
        var mapping = mapping
        let ycc = [y, cb, cr]
        var rgb = [Float](repeating: 0, count: 3)
        tvm_dovi_pixel(&mapping, ycc, &rgb)
        return rgb
    }

    @Test func samplesAreReshapedPieceByPiece() {
        var mapping = passThrough()
        // Y: x below 0.5, 0.1 + 0.5x + 0.4x² from there to 0.9.
        mapping.set(\.pieces, 0, Int32(2))
        for (i, pivot) in [Float(0), 0.5, 0.9].enumerated() { mapping.set(\.pivots, i, pivot) }
        mapping.set(\.poly, 1, Float(1))
        for (k, value) in [Float(0.1), 0.5, 0.4].enumerated() { mapping.set(\.poly, 3 + k, value) }
        // Cb: a regression on all three, of order 2: 0.2 + 0.1y + 0.2cb + 0.3cr + 0.5y².
        mapping.set(\.pieces, 1, Int32(1))
        mapping.set(\.pivots, 9 + 1, Float(1))
        mapping.set(\.method, 8, Int32(1))
        mapping.set(\.order, 8, Int32(2))
        mapping.set(\.mmrConstant, 8, Float(0.2))
        for (k, value) in [Float(0.1), 0.2, 0.3].enumerated() { mapping.set(\.mmr, 8 * 3 * 7 + k, value) }
        mapping.set(\.mmr, 8 * 3 * 7 + 7, Float(0.5))
        // Cr: 0.3 whatever it was.
        mapping.set(\.pieces, 2, Int32(1))
        mapping.set(\.pivots, 18 + 1, Float(1))
        mapping.set(\.poly, 16 * 3, Float(0.3))
        func close(_ a: [Float], _ b: [Float]) -> Bool { zip(a, b).allSatisfy { abs($0 - $1) < 0.001 } }
        #expect(close(pixel(mapping, 0.25, 0.5, 0.25), [0.25, 0.43125, 0.3]))
        // Y is held at its last pivot, also where Cb's regression reads it.
        #expect(close(pixel(mapping, 0.95, 0.5, 0.25), [0.874, 0.87, 0.3]))
        #expect(close(pixel(mapping, 0.75, 0.5, 0.25), [0.7, 0.73125, 0.3]))
    }

    @Test func theGPUMapsAsTheCPUDoes() throws {
        let file = try #require(Bundle.module.url(forResource: "remux-dv5-reshape", withExtension: "mkv", subdirectory: "Fixtures"))
        var error = [CChar](repeating: 0, count: 256)
        let input = try #require(tvm_open_file(file.path, &error, Int32(error.count)))
        defer { tvm_close(input) }
        var mapping = TVMReshaping()
        #expect(tvm_dovi_first(input, 0, &mapping) == 0)
        #expect(mapping.pieces.0 > 0 && mapping.pieces.1 > 0 && mapping.pieces.2 > 0 && mapping.offset.1 > 0.4)
        let composer = try #require(tvm_composer_create())
        defer { tvm_composer_free(composer) }
        let (width, height) = (64, 32)
        // A ramp of Y in each picture, its chroma the same throughout (so sampling it can't differ).
        for (cb, cr) in [(512, 512), (400, 600), (620, 450), (300, 300)] {
            let source = try buffer(width, height), target = try buffer(width, height)
            fill(source) { plane, x, y in plane == 0 ? 64 + (x + y * width) * 876 / (width * height - 1) : x % 2 == 0 ? cb : cr }
            #expect(tvm_compose(composer, &mapping, Unmanaged.passUnretained(source).toOpaque(), Unmanaged.passUnretained(target).toOpaque()) == 0)
            var worst = 0
            read(target) { luma, chroma in
                for y in 0..<height {
                    for x in 0..<width {
                        let rgb = pixel(mapping, Float(64 + (x + y * width) * 876 / (width * height - 1)) / 1024, Float(cb) / 1024, Float(cr) / 1024)
                        let expected = 0.2627 * rgb[0] + 0.678 * rgb[1] + 0.0593 * rgb[2]
                        worst = max(worst, abs(luma(x, y) - Int((64 + 876 * expected).rounded())))
                        if x % 2 == 0, y % 2 == 0 {
                            // Its chroma is the 2×2 block's average; a flat Cb and Cr give the same at each pixel only
                            // where Y is flat too, so the block's own four are averaged.
                            var sums: (Float, Float) = (0, 0)
                            for (dx, dy) in [(0, 0), (1, 0), (0, 1), (1, 1)] {
                                let value = Float(64 + (x + dx + (y + dy) * width) * 876 / (width * height - 1)) / 1024
                                let c = pixel(mapping, value, Float(cb) / 1024, Float(cr) / 1024)
                                let luma = 0.2627 * c[0] + 0.678 * c[1] + 0.0593 * c[2]
                                sums.0 += (c[2] - luma) / 1.8814 / 4; sums.1 += (c[0] - luma) / 1.4746 / 4
                            }
                            worst = max(worst, abs(chroma(x / 2, y / 2, 0) - Int((512 + 896 * sums.0).rounded())))
                            worst = max(worst, abs(chroma(x / 2, y / 2, 1) - Int((512 + 896 * sums.1).rounded())))
                        }
                    }
                }
            }
            // Within a few 10-bit codes: the GPU's arithmetic is its own.
            #expect(worst <= 3, "cb=\(cb) cr=\(cr) worst=\(worst)")
        }
    }

    /// A 10-bit 4:2:0 picture in limited range (`x420`) the GPU can use.
    private func buffer(_ width: Int, _ height: Int) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let attributes: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary, kCVPixelBufferMetalCompatibilityKey: true]
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange, attributes as CFDictionary, &buffer)
        return try #require(buffer)
    }

    /// Sets each 10-bit code: `value(plane, x, y)`, x counting Cb and Cr apart in the chroma plane.
    private func fill(_ buffer: CVPixelBuffer, _ value: (Int, Int, Int) -> Int) {
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        for plane in 0..<2 {
            let base = CVPixelBufferGetBaseAddressOfPlane(buffer, plane)!, stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, plane)
            let columns = CVPixelBufferGetWidthOfPlane(buffer, plane) * (plane == 0 ? 1 : 2)
            for y in 0..<CVPixelBufferGetHeightOfPlane(buffer, plane) {
                let row = (base + y * stride).assumingMemoryBound(to: UInt16.self)
                for x in 0..<columns { row[x] = UInt16(value(plane, x, y) << 6) }
            }
        }
    }

    /// An RPU NAL unit (its header, then the payload) from Fixtures/dovi-rpu.
    private func rpu(_ name: String) throws -> [UInt8] {
        let file = try #require(Bundle.module.url(forResource: name, withExtension: "bin", subdirectory: "Fixtures/dovi-rpu"))
        return [0x7c, 0x01] + [UInt8](try Data(contentsOf: file)).dropFirst(4)
    }

    private func profile81(_ unit: [UInt8], lengthSize: Int32) -> [UInt8]? {
        var out = [UInt8](repeating: 0, count: unit.count + 1024)
        let size = tvm_dovi_unit_p81(unit, unit.count, lengthSize, &out, out.count)
        return size < 0 ? nil : Array(out.prefix(size))
    }

    /// Dolby Vision 7 as 8.1: the enhancement layer's units go, each RPU becomes what dovi_tool's mode 2 makes of it
    /// (a minimal layer's mapping kept, a full one's made an identity), and every other unit stays as it is.
    @Test func profile7UnitsBecome81AsDoviToolMakesThem() throws {
        let slice: [UInt8] = [0x02, 0x01, 0xd0, 0x2a, 0x80], layer: [UInt8] = [0x7e, 0x01, 0x40, 0x01, 0x0c, 0x01, 0xff, 0xff]
        func lengths(_ units: [[UInt8]]) -> [UInt8] { units.flatMap { [0, 0, UInt8($0.count >> 8), UInt8($0.count & 0xff)] + $0 } }
        func starts(_ units: [[UInt8]]) -> [UInt8] { units.flatMap { [0, 0, 0, 1] + $0 } }
        for name in ["mel", "fel"] {
            let p7 = try rpu("\(name)-p7"), p81 = try rpu("\(name)-p81")
            #expect(profile81(lengths([slice, layer, p7]), lengthSize: 4) == lengths([slice, p81]), "\(name)")
            #expect(profile81(Array(starts([slice, layer, p7]).dropFirst()), lengthSize: 0) == starts([slice, p81]), "\(name) Annex B")
            // Already 8.1: left as it is.
            #expect(profile81(lengths([slice, p81]), lengthSize: 4) == lengths([slice, p81]), "\(name) 8.1")
            // An RPU that doesn't add up (its checksum) is left out, rather than described as 8.1.
            var broken = p7
            broken[20] ^= 0x10
            #expect(profile81(lengths([slice, broken]), lengthSize: 4) == lengths([slice]), "\(name) broken")
        }
        #expect(profile81(Array(lengths([slice]).dropLast()), lengthSize: 4) == nil)
    }


    /// FEL or MEL is told from the access unit alone: a full layer needs its RPU's residual parameters and an
    /// enhancement-layer picture; a dummy type 63 unit (parameter sets only) or either half alone is not FEL.
    @Test func fullAndMinimalLayersAreToldApart() throws {
        let slice: [UInt8] = [0x02, 0x01, 0xd0, 0x2a, 0x80]
        let layerSlice: [UInt8] = [0x7e, 0x01, 0x02, 0x01, 0xd0, 0x2a, 0x80]   // a slice inside type 63
        let layerSets: [UInt8] = [0x7e, 0x01, 0x40, 0x01, 0x0c, 0x01, 0xff, 0xff]   // its VPS alone
        func lengths(_ units: [[UInt8]]) -> [UInt8] { units.flatMap { [0, 0, UInt8($0.count >> 8), UInt8($0.count & 0xff)] + $0 } }
        func probe(_ units: [[UInt8]]) -> TVMDolbyVisionProbe {
            var out = TVMDolbyVisionProbe()
            let unit = lengths(units)
            #expect(tvm_dovi_unit_probe(unit, unit.count, 4, &out) == 0)
            return out
        }
        func layer(_ units: [[UInt8]]) -> DolbyVisionLayer {
            let found = probe(units)
            return .classify(profile: 7, elPresent: true, hasEnhancementSlice: found.enhancementSlice != 0,
                             rpuMinimal: found.rpu != 0 ? found.rpuMinimal != 0 : nil)
        }
        let mel = try rpu("mel-p7"), fel = try rpu("fel-p7")
        #expect(layer([slice, layerSlice, fel]) == .full)
        #expect(layer([slice, layerSlice, mel]) == .minimal)
        #expect(layer([slice, layerSets, mel]) == .minimal)
        // An FEL RPU whose layer brings no picture, and a layer picture with no readable RPU: unknown, so the
        // title plays as profile 8.1 rather than composing nothing under FEL's name.
        #expect(layer([slice, layerSets, fel]) == .unknown)
        #expect(layer([slice, layerSlice]) == .unknown)
        var broken = fel
        broken[20] ^= 0x10
        #expect(layer([slice, layerSlice, broken]) == .unknown)
        // Not profile 7, or no enhancement layer in its configuration: never FEL.
        #expect(DolbyVisionLayer.classify(profile: 8, elPresent: true, hasEnhancementSlice: true, rpuMinimal: false) == .unknown)
        #expect(DolbyVisionLayer.classify(profile: 7, elPresent: false, hasEnhancementSlice: true, rpuMinimal: false) == .unknown)
    }

    /// The enhancement layer unwraps to its own Annex B packet, the RPU converts alone for a composed packet,
    /// and the HDR10 base keeps neither.
    @Test func layersAndRPUComeOutOfTheAccessUnit() throws {
        let slice: [UInt8] = [0x02, 0x01, 0xd0, 0x2a, 0x80]
        let layerSlice: [UInt8] = [0x7e, 0x01, 0x02, 0x01, 0xd0, 0x2a, 0x80]
        func lengths(_ units: [[UInt8]]) -> [UInt8] { units.flatMap { [0, 0, UInt8($0.count >> 8), UInt8($0.count & 0xff)] + $0 } }
        let fel = try rpu("fel-p7"), fel81 = try rpu("fel-p81")
        let unit = lengths([slice, layerSlice, fel])
        var out = [UInt8](repeating: 0, count: unit.count * 2 + 1024)
        var size = tvm_dovi_extract_el(unit, unit.count, 4, &out, out.count)
        #expect(Array(out.prefix(size)) == [0, 0, 0, 1] + Array(layerSlice.dropFirst(2)))
        size = tvm_dovi_rpu_p81(unit, unit.count, 4, &out, out.count)
        #expect(Array(out.prefix(size)) == fel81)
        size = tvm_dovi_unit_base(unit, unit.count, 4, &out, out.count)
        #expect(Array(out.prefix(size)) == lengths([slice]))
        // No enhancement layer and no RPU: nothing to extract, the base is the unit itself.
        let plain = lengths([slice])
        #expect(tvm_dovi_extract_el(plain, plain.count, 4, &out, out.count) == 0)
        #expect(tvm_dovi_rpu_p81(plain, plain.count, 4, &out, out.count) == 0)
    }

    /// An FEL mapping that keeps its base as it is and adds the residual the fixture's NLQ parameters describe:
    /// offset 512, a slope of 1/4096, clamped to ±0.125.
    private func felMapping() -> TVMFelMapping {
        var mapping = TVMFelMapping()
        for c in 0..<3 {
            mapping.curves.set(\.pieces, c, Int32(1))
            mapping.curves.set(\.pivots, c * 9 + 1, Float(1023) / 1024)
            mapping.curves.set(\.poly, c * 8 * 3 + 1, Float(1))
        }
        mapping.nlqOffset = (512, 512, 512)
        mapping.nlqSlope = (1.0 / 4096, 1.0 / 4096, 1.0 / 4096)
        mapping.nlqMax = (0.125, 0.125, 0.125)
        mapping.blBitDepth = 10
        mapping.elBitDepth = 10
        return mapping
    }

    @Test func theResidualIsAddedBackThroughTheNLQ() {
        var mapping = felMapping()
        func pixel(_ base: [Float], _ el: [Float]) -> [Float] {
            var out = [Float](repeating: 0, count: 3)
            tvm_fel_pixel(&mapping, base, el, &out)
            return out
        }
        // At the offset there is no residual; either side of it the residual is the distance over 4096.
        #expect(pixel([0.5, 0.5, 0.5], [512, 768, 256]) == [0.5, 0.5625, 0.4375])
        // Clamped to the range the residual was quantized into, and the picture to 0...1.
        #expect(pixel([0.5, 0.95, 0.05], [1023, 1023, 0]) == [0.625, 1, 0])
        // The dead zone's threshold widens the residual away from the offset, never at it.
        mapping.nlqThreshold = (0.01, 0.01, 0.01)
        let widened = pixel([0.5, 0.5, 0.5], [512, 768, 256])
        #expect(abs(widened[0] - 0.5) < 0.0001 && abs(widened[1] - 0.5725) < 0.0001 && abs(widened[2] - 0.4275) < 0.0001)
        // A disabled residual (a minimal layer) keeps the reshaped base alone.
        mapping.disableResidual = 1
        #expect(pixel([0.5, 0.5, 0.5], [1023, 0, 1023]) == [0.5, 0.5, 0.5])
    }

    /// The GPU composes as the CPU does: flat layers, so the enhancement layer's scaling can't differ.
    @Test func theGPUComposesAsTheCPUDoes() throws {
        let composer = try #require(tvm_composer_create())
        defer { tvm_composer_free(composer) }
        var mapping = felMapping()
        let base = try buffer(64, 32), enhancement = try buffer(32, 16), target = try buffer(64, 32)
        fill(base) { _, _, _ in 512 }
        fill(enhancement) { plane, x, _ in plane == 0 ? 768 : x % 2 == 0 ? 256 : 512 }
        #expect(tvm_compose_fel(composer, &mapping, Unmanaged.passUnretained(base).toOpaque(),
                                Unmanaged.passUnretained(enhancement).toOpaque(),
                                Unmanaged.passUnretained(target).toOpaque(), nil) == 0)
        read(target) { luma, chroma in
            #expect(luma(0, 0) == 576 && luma(63, 31) == 576)
            #expect(chroma(0, 0, 0) == 448 && chroma(0, 0, 1) == 512)
        }
        // Left running, then waited on: the same picture.
        var job: OpaquePointer?
        #expect(tvm_compose_fel(composer, &mapping, Unmanaged.passUnretained(base).toOpaque(),
                                Unmanaged.passUnretained(enhancement).toOpaque(),
                                Unmanaged.passUnretained(target).toOpaque(), &job) == 0)
        #expect(job != nil && tvm_fel_job_wait(job) == 0)
    }

    /// Hands `body` the 10-bit codes of Y at (x, y) and of chroma `component` (0 Cb, 1 Cr) at its own (x, y).
    private func read(_ buffer: CVPixelBuffer, _ body: ((Int, Int) -> Int, (Int, Int, Int) -> Int) -> Void) {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let luma = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)!, lumaStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        let chroma = CVPixelBufferGetBaseAddressOfPlane(buffer, 1)!, chromaStride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 1)
        body({ x, y in Int((luma + y * lumaStride).assumingMemoryBound(to: UInt16.self)[x] >> 6) },
             { x, y, component in Int((chroma + y * chromaStride).assumingMemoryBound(to: UInt16.self)[x * 2 + component] >> 6) })
    }
}

private extension TVMReshaping {
    /// Sets the `index`th value of the (C array) field at `key`, counted as if it were flat.
    mutating func set<Field, Value>(_ key: WritableKeyPath<TVMReshaping, Field>, _ index: Int, _ value: Value) {
        let offset = MemoryLayout<TVMReshaping>.offset(of: key)! + index * MemoryLayout<Value>.stride
        withUnsafeMutableBytes(of: &self) { $0.storeBytes(of: value, toByteOffset: offset, as: Value.self) }
    }
}
