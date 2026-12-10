// 由 Condy 创建于 2026/11/17。仅在已知来源关联类型时准备显式转换。
import Foundation

struct FilterAlphaPlan {
    let filters: [C7FilterProtocol]
    let outputType: AlphaType

    init(filters: [C7FilterProtocol], inputType: AlphaType) {
        var current = inputType
        var result: [C7FilterProtocol] = []
        result.reserveCapacity(filters.count + 1)
        for filter in filters {
            let alphaBehavior = filter.defaultAlphaBehavior
            let contract = filter.resolvedOutputContract(alphaBehavior: alphaBehavior)
            let expected = contract.inputAlphaExpectation == .preserveInput
                ? filter.kernelPixelContract.inputAlphaExpectation : contract.inputAlphaExpectation
            if expected == .premultiplied && current == .nonPremultiplied {
                result.append(C7PremultiplyAlpha()); current = .premultiplied
            } else if expected == .nonPremultiplied && current == .premultiplied {
                result.append(C7UnpremultiplyAlpha()); current = .nonPremultiplied
            }
            result.append(filter)
            let declared = contract.alpha == .preserveInput ? filter.kernelPixelContract.outputAlpha : contract.alpha
            if declared == .preserveInput && alphaBehavior == .modifiesAlpha && current == .alphaIsOne {
                // 原始RGBA矩阵不改变关联域，但改变覆盖后不能继续宣称不透明。
                current = .premultiplied
            } else {
                current = declared.expectedAlphaType ?? current
            }
        }
        self.filters = result
        self.outputType = current
    }
}

extension C7FilterProtocol {
    var resolvedOutputContract: RenderOutputContract {
        resolvedOutputContract(alphaBehavior: defaultAlphaBehavior)
    }

    func resolvedOutputContract(alphaBehavior: KernelAlphaBehavior) -> RenderOutputContract {
        let declared: RenderOutputContract
        if let render = self as? RenderProtocol, case .render = render.resolvedModifierDescription {
            declared = render.renderOutputContract
        } else {
            declared = kernelOutputContract
        }
        let alpha = alphaBehavior.renderAlphaContract
        guard alpha != .preserveInput, alpha != declared.alpha else { return declared }
        return RenderOutputContract(
            inputAlphaExpectation: declared.inputAlphaExpectation,
            alpha: alpha,
            colorSpace: declared.colorSpace,
            pixelFormat: declared.pixelFormat,
            additionalAttachments: declared.secondaryAttachments,
            colorTransferPolicy: declared.colorTransferPolicy,
            toneMappingPolicy: declared.toneMappingPolicy,
            pixelFormatFallbackPolicy: declared.pixelFormatFallbackPolicy,
            quantization: declared.quantization,
            allowsLossyConversion: declared.allowsLossyConversion,
            preservesOrientation: declared.preservesOrientation
        )
    }
}

// 共享不可变合同，避免每次查询都重新构造附件数组。
extension RenderOutputContract {
    static let premultipliedColorInput = RenderOutputContract(inputAlphaExpectation: .premultiplied)
    static let premultipliedColorOutput = RenderOutputContract(inputAlphaExpectation: .premultiplied, alpha: .premultiplied)
}
