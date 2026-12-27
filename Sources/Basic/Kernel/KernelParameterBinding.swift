//
//  KernelParameterBinding.swift
//  Harbeth
//
//  Created by Condy on 2026/6/22.
//

import CryptoKit
import Foundation
import Metal
import simd

public enum KernelBindingStage: String, Sendable, Codable, Equatable, Hashable {
    case compute
    case renderVertex
    case renderFragment
}

public enum KernelParameterBindingValue: Sendable, Codable, Equatable, Hashable {
    case float(Float)
    case int(Int)
    case bool(Bool)
    case float2(SIMD2<Float>)
    case float3(SIMD3<Float>)
    case float4(SIMD4<Float>)
    /// 保留原始向量到编码阶段，先校验形状再转换 SIMD。
    case vector4(Vector4)
    case floatArray([Float])
    case matrix3x3(Matrix3x3)
    case matrix4x4(Matrix4x4)
    case bytes([UInt8], dataType: KernelArgumentDataType)

    public var fingerprint: String {
        switch self {
        case .float(let value):
            return "floatBits:\(value.bitPattern)"
        case .int(let value):
            return "int:\(value)"
        case .bool(let value):
            return "bool:\(value ? 1 : 0)"
        case .float2(let value):
            return "float2:\(Self.floatArrayFingerprint([value.x, value.y]))"
        case .float3(let value):
            return "float3:\(Self.floatArrayFingerprint([value.x, value.y, value.z]))"
        case .float4(let value):
            return "float4:\(Self.floatArrayFingerprint([value.x, value.y, value.z, value.w]))"
        case .vector4(let value):
            return "vector4:\(Self.floatArrayFingerprint(value.values))"
        case .floatArray(let values):
            return Self.floatArrayFingerprint(values)
        case .matrix3x3(let value):
            return "matrix3x3:\(Self.floatArrayFingerprint(value.values))"
        case .matrix4x4(let value):
            return "matrix4x4:\(Self.floatArrayFingerprint(value.values))"
        case .bytes(let bytes, let dataType):
            return "bytes:\(dataType.rawValue):\(bytes.count):\(Data(bytes).base64EncodedString())"
        }
    }

    /// 使用规范的小端Float32位模式，避免格式化开销以及舍入导致的参数身份碰撞。
    static func floatArrayFingerprint(_ values: [Float]) -> String {
        let words = values.map { $0.bitPattern.littleEndian }
        return words.withUnsafeBytes { "floatArrayBitsLE:" + Data($0).base64EncodedString() }
    }

    public var argumentDataType: KernelArgumentDataType {
        switch self {
        case .float:
            return .float
        case .int:
            return .int
        case .bool:
            return .bool
        case .float2:
            return .float2
        case .float3:
            return .float3
        case .float4, .vector4:
            return .float4
        case .floatArray:
            return .floatArray
        case .matrix3x3:
            return .matrix3x3
        case .matrix4x4:
            return .matrix4x4
        case .bytes(_, let dataType):
            return dataType
        }
    }

    var byteCount: Int {
        switch self {
        case .float:
            return MemoryLayout<Float>.size
        case .int:
            return MemoryLayout<Int32>.size
        case .bool:
            return MemoryLayout<Bool>.size
        case .float2:
            return MemoryLayout<SIMD2<Float>>.stride
        case .float3:
            return MemoryLayout<SIMD3<Float>>.stride
        case .float4, .vector4:
            return MemoryLayout<SIMD4<Float>>.stride
        case .floatArray(let values):
            return values.count * MemoryLayout<Float>.stride
        case .matrix3x3:
            return Matrix3x3.size
        case .matrix4x4:
            return Matrix4x4.size
        case .bytes(let bytes, _):
            return bytes.count
        }
    }
}

public struct KernelParameterBinding: Sendable, Codable, Equatable, Hashable {
    public let name: String
    public let index: Int
    public let stage: KernelBindingStage
    public let value: KernelParameterBindingValue
    public let required: Bool
    private var reusableBuffer: KernelParameterBufferReference? = nil

    private enum CodingKeys: String, CodingKey {
        case name, index, stage, value, required
    }

    public init(name: String, index: Int, stage: KernelBindingStage, value: KernelParameterBindingValue, required: Bool = true) {
        self.name = name
        self.index = index
        self.stage = stage
        self.value = value
        self.required = required
    }

    /// 让同一冻结绑定的副本按需共享只读 GPU 参数。序列化身份仍由数值决定。
    public func reusingBuffer() -> Self {
        guard stage == .compute, value.byteCount > 4_096, reusableBuffer == nil else { return self }
        var binding = self
        // 名称、索引与数值均不可变，准备时一并冻结标识，后续不再逐帧散列长表。
        binding.reusableBuffer = KernelParameterBufferReference(fingerprint: fingerprint)
        return binding
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.name == rhs.name && lhs.index == rhs.index && lhs.stage == rhs.stage
            && lhs.value == rhs.value && lhs.required == rhs.required
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(name)
        hasher.combine(index)
        hasher.combine(stage)
        hasher.combine(value)
        hasher.combine(required)
    }

    // 短参数保留原格式。长表只缩短绑定的缓存身份，值本身、编码和 GPU 上传仍使用完整数据。
    private var boundValueFingerprint: String {
        guard value.byteCount > 64 else { return value.fingerprint }
        switch value {
        case .bytes(let bytes, let type):
            return bytes.withUnsafeBytes { Self.digest($0, kind: "bytes:\(type.rawValue)") }
        case .floatArray(let floats):
            // 与值指纹相同，逐位保留 Float32 的小端表示，包括正负零和 NaN 载荷。
            #if _endian(little)
            return floats.withUnsafeBytes { Self.digest($0, kind: "floatArrayBitsLE") }
            #else
            let words = floats.map { $0.bitPattern.littleEndian }
            return words.withUnsafeBytes { Self.digest($0, kind: "floatArrayBitsLE") }
            #endif
        default:
            return value.fingerprint
        }
    }

    private static func digest(_ bytes: UnsafeRawBufferPointer, kind: String) -> String {
        var hash = SHA256()
        hash.update(bufferPointer: bytes)
        return "\(kind):\(bytes.count):sha256:\(Data(hash.finalize()).base64EncodedString())"
    }

    func parameterBuffer(on device: MTLDevice, make: () -> MTLBuffer?) -> MTLBuffer? {
        guard let reusableBuffer else { return make() }
        return reusableBuffer.resolve(on: device, make: make)
    }

    public var fingerprint: String {
        if let reusableBuffer { return reusableBuffer.fingerprint }
        return [
            "binding=\(name)",
            "index=\(index)",
            "stage=\(stage.rawValue)",
            "type=\(value.argumentDataType.rawValue)",
            "required=\(required ? 1 : 0)",
            "value=\(boundValueFingerprint)"
        ].joined(separator: "|")
    }
}

private final class KernelParameterBufferReference: @unchecked Sendable {
    let fingerprint: String
    private let lock = NSLock()
    private var buffer: MTLBuffer?

    init(fingerprint: String) {
        self.fingerprint = fingerprint
    }

    func resolve(on device: MTLDevice, make: () -> MTLBuffer?) -> MTLBuffer? {
        lock.withLock {
            if let buffer, buffer.device === device { return buffer }
            guard let created = make() else { return nil }
            buffer = created
            return created
        }
    }
}

enum KernelBindingEncoder {
    static func encode(
        _ bindings: [KernelParameterBinding],
        stage: KernelBindingStage,
        on encoder: MTLCommandEncoder,
        commandBuffer: MTLCommandBuffer? = nil
    ) throws {
        for binding in bindings where binding.stage == stage {
            try encode(binding, on: encoder, commandBuffer: commandBuffer)
        }
    }

    private static func encode(_ binding: KernelParameterBinding, on encoder: MTLCommandEncoder, commandBuffer: MTLCommandBuffer?) throws {
        if case .matrix3x3(let matrix) = binding.value, matrix.values.count != 9 {
            throw HarbethError.configurationInvalid("3×3 矩阵必须包含九个元素")
        }
        if case .matrix4x4(let matrix) = binding.value, matrix.values.count != 16 {
            throw HarbethError.configurationInvalid("4×4 矩阵必须包含十六个元素")
        }
        if case .vector4(let vector) = binding.value, vector.values.count != 4 {
            throw HarbethError.configurationInvalid("四维向量必须包含四个元素")
        }
        // Metal 的 inline bytes 上限为 4 KB；长笔触等大参数必须使用独立 buffer。
        var requiresBuffer = false
        var parameterBuffer: MTLBuffer?
        encode(binding.value, index: binding.index) { bytes, length, _ in
            if length > 4_096 {
                requiresBuffer = true
                parameterBuffer = binding.parameterBuffer(on: encoder.device) {
                    encoder.device.makeBuffer(bytes: bytes, length: length, options: .storageModeShared)
                }
            }
        }
        if requiresBuffer {
            guard let parameterBuffer else {
                throw HarbethError.configurationInvalid("无法分配滤镜参数 buffer")
            }
            if let commandBuffer, !commandBuffer.retainedReferences {
                // 计划可能在 GPU 完成前被释放，非保留命令需要自己的资源引用。
                commandBuffer.addCompletedHandler { [parameterBuffer] _ in
                    withExtendedLifetime(parameterBuffer) {}
                }
            }
            switch binding.stage {
            case .compute:
                (encoder as? MTLComputeCommandEncoder)?.setBuffer(parameterBuffer, offset: 0, index: binding.index)
            case .renderVertex:
                (encoder as? MTLRenderCommandEncoder)?.setVertexBuffer(parameterBuffer, offset: 0, index: binding.index)
            case .renderFragment:
                (encoder as? MTLRenderCommandEncoder)?.setFragmentBuffer(parameterBuffer, offset: 0, index: binding.index)
            }
            return
        }
        switch binding.stage {
        case .compute:
            guard let computeEncoder = encoder as? MTLComputeCommandEncoder else { return }
            encode(binding.value, index: binding.index) { bytes, length, index in
                computeEncoder.setBytes(bytes, length: length, index: index)
            }
        case .renderVertex:
            guard let renderEncoder = encoder as? MTLRenderCommandEncoder else { return }
            encode(binding.value, index: binding.index) { bytes, length, index in
                renderEncoder.setVertexBytes(bytes, length: length, index: index)
            }
        case .renderFragment:
            guard let renderEncoder = encoder as? MTLRenderCommandEncoder else { return }
            encode(binding.value, index: binding.index) { bytes, length, index in
                renderEncoder.setFragmentBytes(bytes, length: length, index: index)
            }
        }
    }

    private static func encode(_ value: KernelParameterBindingValue, index: Int, applier: (UnsafeRawPointer, Int, Int) -> Void) {
        switch value {
        case .float(let rawValue):
            var value = rawValue
            withUnsafeBytes(of: &value) { applier($0.baseAddress!, $0.count, index) }
        case .int(let rawValue):
            var value = Int32(rawValue)
            withUnsafeBytes(of: &value) { applier($0.baseAddress!, $0.count, index) }
        case .bool(let rawValue):
            var value = rawValue
            withUnsafeBytes(of: &value) { applier($0.baseAddress!, $0.count, index) }
        case .float2(let rawValue):
            var value = rawValue
            withUnsafeBytes(of: &value) { applier($0.baseAddress!, $0.count, index) }
        case .float3(let rawValue):
            var value = rawValue
            withUnsafeBytes(of: &value) { applier($0.baseAddress!, $0.count, index) }
        case .float4(let rawValue):
            var value = rawValue
            withUnsafeBytes(of: &value) { applier($0.baseAddress!, $0.count, index) }
        case .vector4(let rawValue):
            var value = rawValue.to_factor()
            withUnsafeBytes(of: &value) { applier($0.baseAddress!, $0.count, index) }
        case .floatArray(let rawValue):
            if rawValue.isEmpty {
                // 空数组仍需占用 shader 声明的 buffer 槽位，实际元素数由独立参数提供。
                var placeholder: Float = 0
                withUnsafeBytes(of: &placeholder) { applier($0.baseAddress!, $0.count, index) }
            } else {
                rawValue.withUnsafeBytes { buffer in
                    applier(buffer.baseAddress!, buffer.count, index)
                }
            }
        case .matrix3x3(let rawValue):
            var value = rawValue.to_factor()
            withUnsafeBytes(of: &value) { applier($0.baseAddress!, $0.count, index) }
        case .matrix4x4(let rawValue):
            var value = rawValue.to_factor()
            withUnsafeBytes(of: &value) { applier($0.baseAddress!, $0.count, index) }
        case .bytes(let rawValue, _):
            rawValue.withUnsafeBytes { buffer in
                guard let baseAddress = buffer.baseAddress else { return }
                applier(baseAddress, buffer.count, index)
            }
        }
    }
}
