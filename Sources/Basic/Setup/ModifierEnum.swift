//
//  ModifierEnum.swift
//  Harbeth
//
//  Created by Condy on 2021/8/8.
//

///`Metal`官网文档
/// https://developer.apple.com/documentation/metal
/// MPSCnn See: https://developer.apple.com/documentation/metalperformanceshaders/mpscnnconvolution
///

import Foundation
import MetalKit
import MetalPerformanceShaders

public enum ModifierEnum: Equatable, Hashable {
    /// 基于`MTLComputeCommandEncoder`并行计算编码器，可直接生成图片
    /// Based on parallel computing encoder, Pictures can be generated directly.
    case compute(kernel: String)
    /// 基于`MTLRenderCommandEncoder`渲染 3D 编码器，需配合`MTKView`方能显示
    /// Render based 3D encoder, Need to cooperate with MTKView to display.
    case render(vertex: String, fragment: String)
    /// 基于`MTLBlitCommandEncoder`位图复制编码器，拷贝纹理同时也能生成贴图
    /// Based on bitmap copy encoder, copy buffer textures and generate mipmap.
    case blit
    /// 基于`MetalPerformanceShaders`着色器
    /// Based on the MetalPerformanceShaders shader.
    case mps(performance: MPSKernel)
    /// 标准滤镜协议无法表达时，由具体滤镜接管一次 Metal command buffer 编码。
    /// Filter-owned Metal command encoding for execution that standard filter contracts cannot express.
    case metalCommand(label: String)

    public static func == (lhs: ModifierEnum, rhs: ModifierEnum) -> Bool {
        switch (lhs, rhs) {
        case (.compute(let lhsKernel), .compute(let rhsKernel)):
            return lhsKernel == rhsKernel
        case (.render(let lhsVertex, let lhsFragment), .render(let rhsVertex, let rhsFragment)):
            return lhsVertex == rhsVertex && lhsFragment == rhsFragment
        case (.blit, .blit):
            return true
        case (.mps(let lhsKernel), .mps(let rhsKernel)):
            return lhsKernel === rhsKernel
        case (.metalCommand(let lhsFunction), .metalCommand(let rhsFunction)):
            return lhsFunction == rhsFunction
        default:
            return false
        }
    }

    var name: String { FilterModifierDescription(self).name }
    var recipeName: String { FilterModifierDescription(self).recipeName }
}

protocol FilterModifierDescribing {
    var modifierDescription: FilterModifierDescription { get }
}

/// 规划和分派只需要内核身份，实际 MPS 内核由滤镜在编码时创建。
enum FilterModifierDescription {
    case compute(kernel: String)
    case render(vertex: String, fragment: String)
    case blit
    case mps(name: String)
    case metalCommand(label: String)

    init(_ modifier: ModifierEnum) {
        switch modifier {
        case .compute(let kernel):
            self = .compute(kernel: kernel)
        case .render(let vertex, let fragment):
            self = .render(vertex: vertex, fragment: fragment)
        case .blit:
            self = .blit
        case .mps(let kernel):
            self = .mps(name: kernel.label ?? String(describing: Swift.type(of: kernel)))
        case .metalCommand(let label):
            self = .metalCommand(label: label)
        }
    }

    var name: String {
        switch self {
        case .compute(let kernel):
            return kernel
        case .render(let vertex, let fragment):
            return vertex + "_" + fragment
        case .blit:
            return "blit_"
        case .mps(let name):
            return name
        case .metalCommand(let function):
            return function
        }
    }

    var recipeName: String {
        switch self {
        case .compute(let kernel):
            return "compute:\(kernel)"
        case .render(let vertex, let fragment):
            return "render:\(vertex)|\(fragment)"
        case .blit:
            return "blit"
        case .mps:
            return "mps"
        case .metalCommand(let function):
            return "metalCommand:\(function)"
        }
    }
}

extension C7FilterProtocol {
    var resolvedModifierDescription: FilterModifierDescription {
        if let filter = self as? FilterModifierDescribing {
            return filter.modifierDescription
        }
        return FilterModifierDescription(modifier)
    }
}
