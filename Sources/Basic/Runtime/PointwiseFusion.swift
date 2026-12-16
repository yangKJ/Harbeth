//
//  PointwiseFusion.swift
//  Harbeth
//
//  Created by Condy on 2026/7/28.
//

import Foundation

protocol FusedKernelProtocol {
    var fusedOperationCount: Int { get }
}

struct C7FusedPointOperations: C7FilterProtocol, FusedKernelProtocol {
    struct Operation: Sendable, Equatable {
        enum Kind: Float, Sendable {
            case brightness = 0
            case contrast = 1
            case saturation = 2
            case exposure = 3
            case gamma = 4
            case opacity = 5
            case whiteBalance = 6
        }

        let kind: Kind
        let value: Float
        var secondaryValue: Float = 0
    }

    let operations: [Operation]

    var modifier: ModifierEnum {
        .compute(kernel: usesSpecializedKernel ? "C7FusedPointOperationsSpecialized" : "C7FusedPointOperations")
    }

    let kernelParameterBindings: [KernelParameterBinding]

    /// 七种操作中选择 2 至 6 种严格递增的子序列，共 119 种，数值不进入变体键。
    /// 其余顺序和重复操作继续使用通用内核，避免管线变体随配方无界增长。
    var computeKernelFunctionConstants: [KernelFunctionConstantDescriptor] {
        guard usesSpecializedKernel else { return [] }
        let kinds = operations.enumerated().reduce(0) { $0 | (Int($1.element.kind.rawValue) << ($1.offset * 3)) }
        return [
            .init(name: "pointwiseKinds", index: 0, value: .int(kinds)),
            .init(name: "pointwiseCount", index: 1, value: .int(operations.count))
        ]
    }

    var usesSpecializedKernel: Bool {
        operations.count >= 2 && operations.count <= 6
            && zip(operations, operations.dropFirst()).allSatisfy { $0.kind.rawValue < $1.kind.rawValue }
    }

    init(operations: [Operation]) {
        self.operations = operations
        self.kernelParameterBindings = [
            KernelParameterBinding(
                name: "operations",
                index: 0,
                stage: .compute,
                value: .floatArray(operations.flatMap { [$0.kind.rawValue, $0.value, $0.secondaryValue] })
            ),
            KernelParameterBinding(
                name: "operationCount",
                index: 1,
                stage: .compute,
                value: .int(operations.count)
            )
        ]
    }

    var memoryAccessPattern: MemoryAccessPattern { .point }

    var kernelPixelContract: KernelPixelContract {
        KernelPixelContract(
            workingColorSpace: operations.contains(where: { $0.kind == .brightness || $0.kind == .exposure }) ? .extendedLinearDisplayP3 : .preserveInput,
            inputAlphaExpectation: .premultiplied, outputAlpha: alphaOutput, precision: .float32,
            dynamicRangeBehavior: .unspecified,
            samplingFootprint: .point,
            fusionPolicy: .pointwise
        )
    }

    private var alphaOutput: ImageAlphaContract { operations.contains { $0.kind == .opacity } ? .premultiplied : .preserveInput }
    var kernelOutputContract: RenderOutputContract { .init(inputAlphaExpectation: .premultiplied, alpha: alphaOutput) }

    var fusedOperationCount: Int { operations.count }
}

enum PointwiseFusionPlanner {
    static let maximumOperationCount = 16

    // 只有数值可变的内置点运算共用类型模板。这里不保存滤镜实例、纹理或用户参数。
    private static let primitives: [ObjectIdentifier: (kind: C7FusedPointOperations.Operation.Kind, recipe: FilterRecipeDescriptor)] = {
        let entries: [(C7FilterProtocol, C7FusedPointOperations.Operation.Kind)] = [
            (C7Brightness(), .brightness), (C7Contrast(), .contrast), (C7Saturation(), .saturation),
            (C7Exposure(), .exposure), (C7Gamma(), .gamma), (C7Opacity(), .opacity), (C7WhiteBalance(), .whiteBalance)
        ]
        return Dictionary(uniqueKeysWithValues: entries.map { filter, kind in
            (ObjectIdentifier(type(of: filter)), (kind, filter.uncachedRecipeDescriptor))
        })
    }()

    static func recipeTemplate(for filter: C7FilterProtocol) -> FilterRecipeDescriptor? {
        primitives[ObjectIdentifier(type(of: filter))]?.recipe
    }

    /// 仅内置点运算可以忽略数值。固定邻域保留完整参数，未知算子按原有配方处理。
    static func layoutKey(_ filters: [C7FilterProtocol]) -> String? {
        guard !filters.isEmpty else { return nil }
        var key = "point-layout:"
        var hasPoint = false
        for filter in filters {
            if let kind = primitives[ObjectIdentifier(type(of: filter))]?.kind {
                key += String(Int(kind.rawValue))
                hasPoint = true
            } else if let blur = filter as? C7GaussianBlur {
                key += "|gaussian:\(blur.radius.bitPattern)|"
            } else {
                return nil
            }
        }
        return hasPoint ? key : nil
    }

    static func isBuiltInPointOperation(_ filter: C7FilterProtocol) -> Bool {
        primitives[ObjectIdentifier(type(of: filter))] != nil
    }

    static func makeExecutionFilters(_ filters: [C7FilterProtocol]) -> [C7FilterProtocol] {
        guard filters.count > 1 else { return filters }
        var result: [C7FilterProtocol] = []
        var pending: [C7FusedPointOperations.Operation] = []
        var originalPendingFilter: C7FilterProtocol?

        func flushPending() {
            guard pending.isEmpty == false else { return }
            if pending.count == 1, let originalPendingFilter {
                result.append(originalPendingFilter)
            } else {
                result.append(C7FusedPointOperations(operations: pending))
            }
            pending.removeAll(keepingCapacity: true)
            originalPendingFilter = nil
        }

        for filter in filters {
            guard let operation = operation(for: filter) else {
                flushPending()
                result.append(filter)
                continue
            }
            if pending.count == maximumOperationCount {
                flushPending()
            }
            if pending.isEmpty { originalPendingFilter = filter }
            pending.append(operation)
        }
        flushPending()
        return result
    }

    private static func operation(for filter: C7FilterProtocol) -> C7FusedPointOperations.Operation? {
        guard let kind = primitives[ObjectIdentifier(type(of: filter))]?.kind,
              filter.otherInputTextures.isEmpty, filter.samplingFootprint == .point else { return nil }
        if let balance = filter as? C7WhiteBalance {
            let parameters = balance.pointwiseParameters
            return .init(kind: kind, value: parameters.x, secondaryValue: parameters.y)
        }
        return .init(kind: kind, value: filter.factors[0])
    }
}
