// 由 Condy 创建于 2026/11/17。仅在已知来源关联类型时准备显式转换。
import Foundation

struct FilterAlphaPlan {
    let filters: [C7FilterProtocol]
    let outputType: AlphaType

    init(filters: [C7FilterProtocol], inputType: AlphaType) {
        var current = inputType
        var result: [C7FilterProtocol] = []
        result.reserveCapacity(filters.count + 1)
        for (index, filter) in filters.enumerated() {
            let alphaBehavior = filter.defaultAlphaBehavior
            let contract = filter.resolvedOutputContract(alphaBehavior: alphaBehavior)
            let pixels = filter.kernelPixelContract
            var expected = contract.inputAlphaExpectation == .preserveInput
                ? pixels.inputAlphaExpectation : contract.inputAlphaExpectation
            // 传递曲线与预乘不可交换。若紧随其后明确要求将直通色预乘，
            // 把本就需要的反预乘提前到曲线之前，避免把覆盖率也按颜色编码。
            if current == .premultiplied, expected == .preserveInput,
               contract.alpha == .preserveInput, pixels.outputAlpha == .preserveInput,
               index + 1 < filters.count,
               pixels.outputColorSpace.transferConversionMode(from: pixels.inputColorSpace) != nil {
                let next = filters[index + 1].kernelPixelContract
                if next.inputAlphaExpectation == .nonPremultiplied && next.outputAlpha == .premultiplied {
                    expected = .nonPremultiplied
                }
            }
            if expected == .premultiplied && current == .nonPremultiplied {
                result.append(C7PremultiplyAlpha()); current = .premultiplied
            } else if expected == .nonPremultiplied && current == .premultiplied {
                result.append(C7UnpremultiplyAlpha()); current = .nonPremultiplied
            }
            result.append(filter)
            let declared = contract.alpha == .preserveInput ? pixels.outputAlpha : contract.alpha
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
