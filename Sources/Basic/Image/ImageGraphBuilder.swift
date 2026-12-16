//
//  ImageGraphBuilder.swift
//  Harbeth
//
//  Created by Condy on 2026/6/23.
//

import Foundation

final class ImageGraphBuilder {
    private let profile: RenderProfile
    private let derivative: ImageDerivativeSpec
    private let sources: ImageNodeSourcePreparation?
    private var nodes: [ImageGraphNode] = []
    private var edges: [ImageGraphEdge] = []
    private var nextID: Int = 0

    init(profile: RenderProfile, derivative: ImageDerivativeSpec, sources: ImageNodeSourcePreparation? = nil) {
        self.profile = profile
        self.derivative = derivative
        self.sources = sources
    }

    func build(from node: ImageNode) throws -> ImageGraph {
        let rootNodeID = try append(node)
        return ImageGraph(
            nodes: nodes,
            edges: edges,
            rootNodeID: rootNodeID,
            profile: profile,
            derivative: derivative
        )
    }

    /// 先收集单输入路径，从来源向输出建图。深层编辑不会为每个父节点保留建图栈帧。
    private func append(_ node: ImageNode) throws -> ImageGraphNodeID {
        var current = node
        var pending: [ImageNode] = []
        var root: ImageGraphNodeID
        traversal: while true {
            switch current.storage {
            case .source(let source):
                root = appendSource(source)
                break traversal
            case .transition(let recipe):
                root = appendTransition(recipe)
                break traversal
            case .layerComposite(let recipe):
                root = appendLayers(recipe)
                break traversal
            case .filters:
                pending.append(current)
                current = current.groupedFilterRoute().input
            case .kernel(let input, _, _), .edit(let input, _, _), .cachePolicy(let input, _), .samplerDescriptor(let input, _):
                pending.append(current)
                current = input
            }
        }
        let sourceKind = try current.resolvedPrimarySource().kindName
        for stage in pending.reversed() { root = appendStage(stage, inputID: root, sourceKind: sourceKind) }
        return root
    }

    private func appendStage(_ node: ImageNode, inputID: ImageGraphNodeID, sourceKind: String) -> ImageGraphNodeID {
        switch node.storage {
        case .filters:
            return appendFilterNodes(node, upstreamID: inputID, sourceKind: sourceKind)
        case .kernel(_, let descriptor, _):
            let nodeID = allocateID()
            nodes.append(
                ImageGraphNode(
                    id: nodeID,
                    kind: .kernel,
                    name: descriptor.filterName,
                    cachePolicy: node.resolvedCachePolicy,
                    samplerDescriptor: node.resolvedSamplerDescriptor,
                    sourceKind: sourceKind,
                    filterCount: 1,
                    fingerprint: descriptor.fingerprint
                )
            )
            edges.append(ImageGraphEdge(from: inputID, to: nodeID))
            return nodeID
        case .edit(let input, let recipe, let mode):
            let nodeID = allocateID()
            let planning = recipe.planningDescriptor(for: mode)
            nodes.append(
                ImageGraphNode(
                    id: nodeID,
                    kind: .recipe,
                    name: "EditRecipe.\(mode.rawValue)",
                    cachePolicy: node.resolvedCachePolicy,
                    samplerDescriptor: node.resolvedSamplerDescriptor,
                    sourceKind: sourceKind,
                    filterCount: planning.filterCount,
                    fingerprint: [
                        "input=\(input.resolutionFingerprint(profile: profile, derivative: derivative, sources: sources))",
                        planning.fingerprint
                    ].joined(separator: "|")
                )
            )
            edges.append(ImageGraphEdge(from: inputID, to: nodeID))
            return nodeID
        case .cachePolicy(_, let policy):
            let nodeID = allocateID()
            nodes.append(
                ImageGraphNode(
                    id: nodeID,
                    kind: .cachePolicy,
                    name: "CachePolicy.\(policy.rawValue)",
                    cachePolicy: policy,
                    samplerDescriptor: node.resolvedSamplerDescriptor,
                    sourceKind: sourceKind,
                    filterCount: 0,
                    fingerprint: node.resolutionFingerprint(profile: profile, derivative: derivative, sources: sources)
                )
            )
            edges.append(ImageGraphEdge(from: inputID, to: nodeID))
            return nodeID
        case .samplerDescriptor(_, let descriptor):
            let nodeID = allocateID()
            nodes.append(
                ImageGraphNode(
                    id: nodeID,
                    kind: .samplerDescriptor,
                    name: "SamplerDescriptor",
                    cachePolicy: node.resolvedCachePolicy,
                    samplerDescriptor: descriptor,
                    sourceKind: sourceKind,
                    filterCount: 0,
                    fingerprint: descriptor.fingerprint
                )
            )
            edges.append(ImageGraphEdge(from: inputID, to: nodeID))
            return nodeID
        case .source, .transition, .layerComposite:
            preconditionFailure("来源节点应当在装配线性路径前完成")
        }
    }

    private func appendSource(_ source: ImageSource) -> ImageGraphNodeID {
        let nodeID = allocateID()
        nodes.append(
            ImageGraphNode(
                id: nodeID,
                kind: .source,
                name: "Source.\(source.kindName)",
                cachePolicy: source.cachePolicy,
                samplerDescriptor: .default,
                sourceKind: source.kindName,
                filterCount: 0,
                fingerprint: source.descriptor.fingerprint
            )
        )
        return nodeID
    }

    private func appendTransition(_ recipe: TransitionRecipe) -> ImageGraphNodeID {
        let fromID = appendSource(recipe.from)
        let toID = appendSource(recipe.to)
        let nodeID = allocateID()
        nodes.append(
            ImageGraphNode(
                id: nodeID,
                kind: .transition,
                name: String(describing: type(of: recipe.kernel)),
                cachePolicy: .transient,
                samplerDescriptor: .default,
                sourceKind: recipe.from.kindName,
                filterCount: 1,
                fingerprint: [
                    sources?.fingerprint(for: recipe.from) ?? recipe.from.resolutionFingerprint,
                    sources?.fingerprint(for: recipe.to) ?? recipe.to.resolutionFingerprint,
                    recipe.kernel.fingerprint,
                    "progress=\(recipe.progress)"
                ].joined(separator: "|")
            )
        )
        edges.append(ImageGraphEdge(from: fromID, to: nodeID, label: "from"))
        edges.append(ImageGraphEdge(from: toID, to: nodeID, label: "to"))
        return nodeID
    }

    private func appendLayers(_ recipe: LayerCompositeRecipe) -> ImageGraphNodeID {
        // 相同资源只建一个来源节点，边标签保留每次使用的位置和角色。
        var inputs: [(ImageGraphNodeID, String)] = []
        var ids: [String: ImageGraphNodeID] = [:]
        func addInput(_ fingerprint: String, kind: String, label: String, isRecipe: Bool = false) {
            let key = kind + "|" + fingerprint
            if let existing = ids[key] {
                inputs.append((existing, label))
                return
            }
            let id = allocateID()
            ids[key] = id
            nodes.append(ImageGraphNode(
                id: id, kind: isRecipe ? .recipe : .source, name: "Source." + kind,
                cachePolicy: .transient, samplerDescriptor: .default,
                sourceKind: kind, fingerprint: fingerprint
            ))
            inputs.append((id, label))
        }
        func addSource(_ source: ImageSource, label: String) {
            addInput(sources?.fingerprint(for: source) ?? source.resolutionFingerprint, kind: source.kindName, label: label)
        }
        addSource(recipe.background, label: "background")
        for (index, layer) in recipe.layers.enumerated() {
            addSource(layer.content, label: "layer[\(index)]")
            if let mask = layer.maskGraphDescriptor {
                addInput(mask.fingerprint, kind: mask.kind, label: "mask[\(index)]", isRecipe: layer.maskSource != nil)
            }
            if let mask = layer.compositingMaskGraphDescriptor {
                addInput(mask.fingerprint, kind: mask.kind, label: "compositingMask[\(index)]", isRecipe: layer.compositingMaskSource != nil)
            }
        }
        let nodeID = allocateID()
        nodes.append(
            ImageGraphNode(
                id: nodeID,
                kind: .layerComposite,
                name: "LayerComposite",
                cachePolicy: .transient,
                samplerDescriptor: .default,
                sourceKind: recipe.background.kindName,
                filterCount: recipe.layers.count,
                fingerprint: recipe.fingerprint
            )
        )
        edges.append(contentsOf: inputs.map { ImageGraphEdge(from: $0.0, to: nodeID, label: $0.1) })
        return nodeID
    }

    private func allocateID() -> ImageGraphNodeID {
        defer { nextID += 1 }
        return ImageGraphNodeID(rawValue: nextID)
    }

    /// 连续滤镜节点从源端依次建图，每组配方只读取一次；不跨请求保存可变滤镜状态。
    private func appendFilterNodes(_ node: ImageNode, upstreamID: ImageGraphNodeID, sourceKind: String) -> ImageGraphNodeID {
        let route = node.groupedFilterRoute()
        var inputID = upstreamID
        var inputFingerprint = ImageGraphFingerprint(route.input.nodeFingerprint(sources: sources))
        let cachePolicy = route.input.resolvedCachePolicy
        let resolutionSuffix = ImageGraphFingerprint(" || " + [
            "profile=\(profile)", derivative.fingerprint,
            "cache=\(cachePolicy.rawValue)", "sampler=\(ImageSamplerDescriptor.default.fingerprint)"
        ].joined(separator: " || "))
        let filterPrefix = ImageGraphFingerprint("filters|")
        for filters in route.groups.reversed() {
            let nodeID = allocateID()
            inputFingerprint = ImageGraphFingerprint(parts: [
                filterPrefix, inputFingerprint, ImageGraphFingerprint("|" + filters.chainRecipe.fingerprint)
            ])
            nodes.append(ImageGraphNode(
                id: nodeID,
                kind: .filters,
                name: "Filters",
                cachePolicy: cachePolicy,
                samplerDescriptor: .default,
                sourceKind: sourceKind,
                filterCount: filters.count,
                fingerprintText: ImageGraphFingerprint(parts: [inputFingerprint, resolutionSuffix])
            ))
            edges.append(ImageGraphEdge(from: inputID, to: nodeID))
            inputID = nodeID
        }
        return inputID
    }
}
