//
//  InnerShaders.metal
//  Harbeth
//
//  Created by Condy on 2026/6/23.
//

#include <metal_stdlib>
using namespace metal;

kernel void InnerGradientMask(texture2d<half, access::write> outputTexture [[texture(0)]],
                              texture2d<half, access::read> inputTexture [[texture(1)]],
                              constant float *gradientParameters [[buffer(0)]],
                              uint2 grid [[thread_position_in_grid]]) {
    const float2 size = float2(outputTexture.get_width(), outputTexture.get_height());
    const float2 tileUV = (float2(grid) + 0.5f) / size;
    const float2 uv = float2(gradientParameters[0], gradientParameters[1])
        + tileUV * float2(gradientParameters[2], gradientParameters[3]);
    constant float *parameters = gradientParameters + 4;
    const float kind = parameters[0];

    float coverage = 0.0f;
    const float2 point1 = float2(parameters[1], parameters[2]);
    const float2 point2 = float2(parameters[3], parameters[4]);
    if (kind < 0.5f) {
        const float2 startPoint = point1;
        const float2 endPoint = point2;
        const float2 delta = endPoint - startPoint;
        const float denominator = max(dot(delta, delta), 0.000001f);
        coverage = clamp(dot(uv - startPoint, delta) / denominator, 0.0f, 1.0f);
    } else if (kind < 1.5f) {
        const float2 center = point1;
        const float startRadius = max(parameters[5], 0.0f);
        const float endRadius = max(parameters[6], startRadius + 0.000001f);
        const float distanceToCenter = distance(uv, center);
        coverage = 1.0f - smoothstep(startRadius, endRadius, distanceToCenter);
    } else if (kind < 2.5f) {
        const float twoPi = 6.28318530718f;
        float start = parameters[5];
        float span = parameters[6] - start;
        if (parameters[7] > 0.5f) {
            span = -span;
        }
        if (abs(span) < 0.000001f) span = twoPi;
        float angle = atan2(uv.y - point1.y, uv.x - point1.x);
        float delta = parameters[7] > 0.5f ? start - angle : angle - start;
        delta = fmod(delta, twoPi);
        if (delta < 0.0f) delta += twoPi;
        coverage = clamp(delta / max(abs(span), 0.000001f), 0.0f, 1.0f);
    } else if (kind < 3.5f) {
        const float radius = abs(uv.x - point1.x) + abs(uv.y - point1.y);
        coverage = 1.0f - smoothstep(max(parameters[5], 0.0f), max(parameters[6], parameters[5] + 0.000001f), radius);
    } else if (kind < 4.5f) {
        const float2 delta = point2 - point1;
        const float denominator = max(dot(delta, delta), 0.000001f);
        coverage = 1.0f - clamp(abs(dot(uv - point1, delta)) / denominator, 0.0f, 1.0f);
    } else if (kind < 5.5f) {
        const float2 segment = point2 - point1;
        const float t = clamp(dot(uv - point1, segment) / max(dot(segment, segment), 0.000001f), 0.0f, 1.0f);
        const float distanceValue = distance(uv, point1 + segment * t);
        const float halfWidth = max(parameters[5], 0.000001f);
        const float softness = clamp(parameters[6], 0.0f, 1.0f) * halfWidth;
        coverage = 1.0f - smoothstep(max(halfWidth - softness, 0.0f), halfWidth, distanceValue);
    } else if (kind < 6.5f) {
        const float distanceValue = distance(uv, point1);
        const float inner = max(parameters[5], 0.0f);
        const float peak = max(parameters[6], inner + 0.000001f);
        const float outer = max(parameters[7], peak + 0.000001f);
        coverage = smoothstep(inner, peak, distanceValue) * (1.0f - smoothstep(peak, outer, distanceValue));
    } else {
        const float2 delta = point2 - point1;
        float t = clamp(dot(uv - point1, delta) / max(dot(delta, delta), 0.000001f), 0.0f, 1.0f);
        const int curve = int(parameters[8]);
        if (curve == 1) t *= t;
        else if (curve == 2) t = 1.0f - (1.0f - t) * (1.0f - t);
        else if (curve == 3) t = t * t * (3.0f - 2.0f * t);
        else if (curve == 4) t = t * t * t * (t * (t * 6.0f - 15.0f) + 10.0f);
        const int stopCount = clamp(int(parameters[9]), 1, 8);
        coverage = parameters[11];
        for (int index = 0; index < stopCount - 1; ++index) {
            const float location1 = parameters[10 + index * 2];
            const float value1 = parameters[11 + index * 2];
            const float location2 = parameters[12 + index * 2];
            const float value2 = parameters[13 + index * 2];
            if (t >= location1) {
                const float localT = clamp((t - location1) / max(location2 - location1, 0.000001f), 0.0f, 1.0f);
                coverage = mix(value1, value2, localT);
            }
        }
    }

    outputTexture.write(half4(half3(coverage), 1.0h), grid);
}

template<typename T>
static inline T readInnerMaskComponent(vec<T, 4> value, float component) {
    if (component < 0.5) {
        return value.a;
    } else if (component < 1.5) {
        return value.r;
    } else if (component < 2.5) {
        return value.g;
    } else if (component < 3.5) {
        return value.b;
    }
    return T(dot(float3(value.rgb), float3(0.2126, 0.7152, 0.0722)));
}

// 分量模式在直通颜色上保留亮度与饱和度，不能用逐通道混合代替。
static inline float layerLuminosity(float3 c) { return dot(c, float3(0.3, 0.59, 0.11)); }
static inline float layerSaturation(float3 c) { return max(c.r, max(c.g, c.b)) - min(c.r, min(c.g, c.b)); }
static inline float3 layerClipColor(float3 c) {
    const float l = layerLuminosity(c);
    const float n = min(c.r, min(c.g, c.b));
    const float x = max(c.r, max(c.g, c.b));
    if (n < 0.0) c = l + (c - l) * l / max(l - n, 0.000001);
    if (x > 1.0) c = l + (c - l) * (1.0 - l) / max(x - l, 0.000001);
    return c;
}
static inline float3 layerSetLuminosity(float3 c, float l) { return layerClipColor(c + l - layerLuminosity(c)); }
static inline float3 layerSetSaturation(float3 c, float s) {
    const float n = min(c.r, min(c.g, c.b));
    const float x = max(c.r, max(c.g, c.b));
    return x > n ? (c - n) * s / (x - n) : float3(0.0);
}
template<typename T>
static inline vec<T, 3> layerColorBurn(vec<T, 3> b, vec<T, 3> s) {
    const vec<T, 3> divided = vec<T, 3>(1.0) - min(vec<T, 3>(1.0), (vec<T, 3>(1.0) - b) / max(s, vec<T, 3>(0.0001)));
    return select(select(divided, vec<T, 3>(0.0), s <= vec<T, 3>(0.0)), vec<T, 3>(1.0), b >= vec<T, 3>(1.0));
}
template<typename T>
static inline vec<T, 3> layerColorDodge(vec<T, 3> b, vec<T, 3> s) {
    const vec<T, 3> divided = min(vec<T, 3>(1.0), b / max(vec<T, 3>(1.0) - s, vec<T, 3>(0.0001)));
    return select(select(divided, vec<T, 3>(1.0), s >= vec<T, 3>(1.0)), vec<T, 3>(0.0), b <= vec<T, 3>(0.0));
}
template<typename T>
static inline vec<T, 3> layerVividLight(vec<T, 3> b, vec<T, 3> s) {
    return select(layerColorDodge(b, vec<T, 3>(2.0) * s - vec<T, 3>(1.0)), layerColorBurn(b, vec<T, 3>(2.0) * s), s < vec<T, 3>(0.5));
}

template<typename T>
static inline vec<T, 3> blendInnerLayer(vec<T, 3> background, vec<T, 3> layer, float mode) {
    if (mode < 1.5) {
        return layer;
    } else if (mode < 2.5) {
        return min(background + layer, vec<T, 3>(1.0));
    } else if (mode < 3.5) {
        return background * layer;
    } else if (mode < 4.5) {
        return vec<T, 3>(1.0) - (vec<T, 3>(1.0) - background) * (vec<T, 3>(1.0) - layer);
    } else if (mode < 5.5) {
        return select(vec<T, 3>(1.0) - vec<T, 3>(2.0) * (vec<T, 3>(1.0) - background) * (vec<T, 3>(1.0) - layer),
                      vec<T, 3>(2.0) * background * layer,
                      background < vec<T, 3>(0.5));
    } else if (mode < 6.5) {
        return min(background, layer);
    } else if (mode < 7.5) {
        return max(background, layer);
    } else if (mode < 8.5) {
        return abs(background - layer);
    } else if (mode < 9.5) {
        return max(background - layer, vec<T, 3>(0.0));
    } else if (mode < 10.5) {
        return layerColorDodge(background, layer);
    } else if (mode < 11.5) {
        return layerColorBurn(background, layer);
    } else if (mode < 12.5) {
        const vec<T, 3> polynomial = ((vec<T, 3>(16.0) * background - vec<T, 3>(12.0)) * background + vec<T, 3>(4.0)) * background;
        const vec<T, 3> lifted = select(sqrt(max(background, vec<T, 3>(0.0))), polynomial, background <= vec<T, 3>(0.25));
        const vec<T, 3> darkened = background - (vec<T, 3>(1.0) - vec<T, 3>(2.0) * layer) * background * (vec<T, 3>(1.0) - background);
        const vec<T, 3> lightened = background + (vec<T, 3>(2.0) * layer - vec<T, 3>(1.0)) * (lifted - background);
        return select(darkened, lightened, layer > vec<T, 3>(0.5));
    } else if (mode < 13.5) {
        return select(vec<T, 3>(1.0) - vec<T, 3>(2.0) * (vec<T, 3>(1.0) - background) * (vec<T, 3>(1.0) - layer),
                      vec<T, 3>(2.0) * background * layer,
                      layer < vec<T, 3>(0.5));
    } else if (mode < 14.5) {
        return background + layer - vec<T, 3>(2.0) * background * layer;
    }
    if (mode < 15.5) return max(background + layer - vec<T, 3>(1.0), vec<T, 3>(0.0));
    if (mode < 16.5) return select(min(vec<T, 3>(1.0), background / max(layer, vec<T, 3>(0.0001))), vec<T, 3>(1.0), layer <= vec<T, 3>(0.0));
    if (mode < 17.5) return layerVividLight(background, layer);
    if (mode < 18.5) return clamp(background + vec<T, 3>(2.0) * layer - vec<T, 3>(1.0), vec<T, 3>(0.0), vec<T, 3>(1.0));
    if (mode < 19.5) return select(max(background, vec<T, 3>(2.0) * layer - vec<T, 3>(1.0)), min(background, vec<T, 3>(2.0) * layer), layer < vec<T, 3>(0.5));
    if (mode < 20.5) return step(vec<T, 3>(0.5), layerVividLight(background, layer));
    if (mode < 21.5) return vec<T, 3>(layerSetLuminosity(layerSetSaturation(float3(layer), layerSaturation(float3(background))), layerLuminosity(float3(background))));
    if (mode < 22.5) return vec<T, 3>(layerSetLuminosity(layerSetSaturation(float3(background), layerSaturation(float3(layer))), layerLuminosity(float3(background))));
    if (mode < 23.5) return vec<T, 3>(layerSetLuminosity(float3(layer), layerLuminosity(float3(background))));
    if (mode < 24.5) return vec<T, 3>(layerSetLuminosity(float3(background), layerLuminosity(float3(layer))));
    return layer;
}

template<typename T>
static inline T combineInnerMaskCoverage(T current, T maskValue, int blendMode, bool hasExistingMask) {
    const T clampedMask = clamp(maskValue, T(0.0), T(1.0));
    if (!hasExistingMask) {
        if (blendMode == 4) {
            return T(1.0) - clampedMask;
        }
        return clampedMask;
    }

    switch (blendMode) {
        case 2:
            return clamp(current + clampedMask, T(0.0), T(1.0));
        case 3:
            return clamp(current * clampedMask, T(0.0), T(1.0));
        case 4:
            return clamp(current * (T(1.0) - clampedMask), T(0.0), T(1.0));
        case 1:
        case 0:
        default:
            return clampedMask;
    }
}

static inline half4 sampleInnerLayer(texture2d<half, access::sample> source, sampler filter, float2 uv) {
    return source.sample(filter, uv);
}

static inline float4 sampleInnerLayer(texture2d<float, access::sample> source, sampler, float2 uv) {
    const int2 size = int2(source.get_width(), source.get_height());
    const float2 coordinate = clamp(uv, float2(0), float2(1)) * float2(size) - .5f;
    const int2 base = int2(floor(coordinate));
    const float2 fraction = fract(coordinate);
    const float4 upperLeft = source.read(uint2(clamp(base, int2(0), size - 1)));
    const float4 upperRight = source.read(uint2(clamp(base + int2(1, 0), int2(0), size - 1)));
    const float4 lowerLeft = source.read(uint2(clamp(base + int2(0, 1), int2(0), size - 1)));
    const float4 lowerRight = source.read(uint2(clamp(base + int2(1, 1), int2(0), size - 1)));
    return mix(mix(upperLeft, upperRight, fraction.x), mix(lowerLeft, lowerRight, fraction.x), fraction.y);
}

template<typename T>
static void compositeInnerLayer(texture2d<T, access::write> outputTexture,
                                texture2d<T, access::read> backgroundTexture,
                                texture2d<T, access::sample> layerTexture,
                                texture2d<T, access::sample> maskTexture,
                                texture2d<T, access::sample> compositingMaskTexture,
                                constant float4 &normalizedFrame,
                                constant float4 &contentRegion,
                                constant float4 &layerOptions,
                                constant float4 &maskOptions,
                                constant float2 &maskCoverage,
                                constant float4 &compositingMaskOptions,
                                constant float2 &compositingMaskCoverage,
                                constant float4 &tint,
                                constant bool &hasTint,
                                uint2 grid) {
    const vec<T, 4> background = backgroundTexture.read(grid);
    const float outputWidth = float(outputTexture.get_width());
    const float outputHeight = float(outputTexture.get_height());
    // 使用像素中心，完整同尺寸图层不发生随 tile 尺寸变化的重采样。
    const float2 outputUV = (float2(grid) + 0.5) / float2(outputWidth, outputHeight);

    const float2 origin = normalizedFrame.xy;
    const float2 size = max(normalizedFrame.zw, float2(0.0001));
    const float2 regionUV = (outputUV - origin) / size;

    if (regionUV.x < 0.0 || regionUV.x > 1.0 || regionUV.y < 0.0 || regionUV.y > 1.0) {
        outputTexture.write(background, grid);
        return;
    }

    constexpr sampler quadSampler(coord::normalized, address::clamp_to_edge, filter::linear);
    const float2 contentOrigin = contentRegion.xy;
    const float2 contentSize = max(contentRegion.zw, float2(0.0001));
    const float2 layerUV = contentOrigin + regionUV * contentSize;
    const vec<T, 4> layer = sampleInnerLayer(layerTexture, quadSampler, layerUV);
    // 图层纹理为预乘 alpha；混合公式在直通颜色上计算，最终再按覆盖率合成预乘结果。
    const T backgroundAlpha = clamp(background.a, T(0.0), T(1.0));
    const vec<T, 3> backgroundColor = backgroundAlpha > (sizeof(T) == sizeof(float) ? T(0) : T(0.0001)) ? background.rgb / backgroundAlpha : vec<T, 3>(0.0);
    T layerAlpha = clamp(layer.a, T(0.0), T(1.0));
    vec<T, 3> layerColor = layerAlpha > (sizeof(T) == sizeof(float) ? T(0) : T(0.0001)) ? layer.rgb / layerAlpha : vec<T, 3>(0.0);
    if (hasTint && tint.a > 0.0) {
        layerColor = vec<T, 3>(tint.rgb);
        layerAlpha *= T(clamp(tint.a, 0.0, 1.0));
    }

    T coverage = T(clamp(layerOptions.x, 0.0, 1.0));
    coverage *= layerAlpha;
    T combinedMaskCoverage = T(1.0);
    bool hasCombinedMask = false;

    if (maskOptions.x > 0.5) {
        T maskValue = readInnerMaskComponent(sampleInnerLayer(maskTexture, quadSampler, regionUV), maskOptions.y);
        if (maskOptions.w > 0.5) {
            maskValue = T(1.0) - maskValue;
        }
        const T feather = T(clamp(maskCoverage.y, 0.0, 1.0));
        if (feather > T(0.0)) {
            const T low = max(T(0.0), T(0.5) - feather * T(0.5));
            const T high = min(T(1.0), T(0.5) + feather * T(0.5));
            maskValue = smoothstep(low, high, maskValue);
        }
        maskValue *= T(clamp(maskCoverage.x, 0.0, 1.0));
        combinedMaskCoverage = combineInnerMaskCoverage(combinedMaskCoverage,
                                                        maskValue,
                                                        int(maskOptions.z),
                                                        hasCombinedMask);
        hasCombinedMask = true;
    }

    if (compositingMaskOptions.x > 0.5) {
        T maskValue = readInnerMaskComponent(sampleInnerLayer(compositingMaskTexture, quadSampler, outputUV), compositingMaskOptions.y);
        if (compositingMaskOptions.w > 0.5) {
            maskValue = T(1.0) - maskValue;
        }
        const T feather = T(clamp(compositingMaskCoverage.y, 0.0, 1.0));
        if (feather > T(0.0)) {
            const T low = max(T(0.0), T(0.5) - feather * T(0.5));
            const T high = min(T(1.0), T(0.5) + feather * T(0.5));
            maskValue = smoothstep(low, high, maskValue);
        }
        maskValue *= T(clamp(compositingMaskCoverage.x, 0.0, 1.0));
        combinedMaskCoverage = combineInnerMaskCoverage(combinedMaskCoverage,
                                                        maskValue,
                                                        int(compositingMaskOptions.z),
                                                        hasCombinedMask);
        hasCombinedMask = true;
    }

    if (hasCombinedMask) {
        coverage *= combinedMaskCoverage;
    }

    const float radius = max(layerOptions.z, 0.0);
    if (radius > 0.0) {
        const float2 pixelInLayer = regionUV * float2(outputWidth * size.x, outputHeight * size.y);
        const float2 layerPixelSize = float2(outputWidth * size.x, outputHeight * size.y);
        const float2 distanceToEdge = min(pixelInLayer, layerPixelSize - pixelInLayer);
        const float softness = layerOptions.w > 0.5 ? 1.5 : 1.0;
        const float cornerCoverage = smoothstep(0.0, softness, min(distanceToEdge.x, distanceToEdge.y) / radius);
        coverage *= T(cornerCoverage);
    }

    const vec<T, 3> blended = blendInnerLayer(backgroundColor, layerColor, layerOptions.y);
    const vec<T, 3> rgb = background.rgb * (T(1.0) - coverage)
        + coverage * ((T(1.0) - backgroundAlpha) * layerColor + backgroundAlpha * blended);
    const T alpha = backgroundAlpha + (T(1.0) - backgroundAlpha) * coverage;
    outputTexture.write(vec<T, 4>(rgb, alpha), grid);
}

kernel void InnerLayerComposite(texture2d<half, access::write> outputTexture [[texture(0)]],
                                texture2d<half, access::read> backgroundTexture [[texture(1)]],
                                texture2d<half, access::sample> layerTexture [[texture(2)]],
                                texture2d<half, access::sample> maskTexture [[texture(3)]],
                                texture2d<half, access::sample> compositingMaskTexture [[texture(4)]],
                                constant float4 &normalizedFrame [[buffer(0)]],
                                constant float4 &contentRegion [[buffer(1)]],
                                constant float4 &layerOptions [[buffer(2)]],
                                constant float4 &maskOptions [[buffer(3)]],
                                constant float2 &maskCoverage [[buffer(4)]],
                                constant float4 &compositingMaskOptions [[buffer(5)]],
                                constant float2 &compositingMaskCoverage [[buffer(6)]],
                                constant float4 &tint [[buffer(7)]],
                                constant bool &hasTint [[buffer(8)]],
                                uint2 grid [[thread_position_in_grid]]) {
    compositeInnerLayer(outputTexture, backgroundTexture, layerTexture, maskTexture, compositingMaskTexture,
        normalizedFrame, contentRegion, layerOptions, maskOptions, maskCoverage, compositingMaskOptions,
        compositingMaskCoverage, tint, hasTint, grid);
}

kernel void InnerLayerCompositeFloat32(texture2d<float, access::write> outputTexture [[texture(0)]],
                                texture2d<float, access::read> backgroundTexture [[texture(1)]],
                                texture2d<float, access::sample> layerTexture [[texture(2)]],
                                texture2d<float, access::sample> maskTexture [[texture(3)]],
                                texture2d<float, access::sample> compositingMaskTexture [[texture(4)]],
                                constant float4 &normalizedFrame [[buffer(0)]],
                                constant float4 &contentRegion [[buffer(1)]],
                                constant float4 &layerOptions [[buffer(2)]],
                                constant float4 &maskOptions [[buffer(3)]],
                                constant float2 &maskCoverage [[buffer(4)]],
                                constant float4 &compositingMaskOptions [[buffer(5)]],
                                constant float2 &compositingMaskCoverage [[buffer(6)]],
                                constant float4 &tint [[buffer(7)]],
                                constant bool &hasTint [[buffer(8)]],
                                uint2 grid [[thread_position_in_grid]]) {
    compositeInnerLayer(outputTexture, backgroundTexture, layerTexture, maskTexture, compositingMaskTexture,
        normalizedFrame, contentRegion, layerOptions, maskOptions, maskCoverage, compositingMaskOptions,
        compositingMaskCoverage, tint, hasTint, grid);
}

static inline half innerCoverageMaskComponentValue(half4 color, int component) {
    switch (component) {
        case 0: return color.a;
        case 1: return color.r;
        case 2: return color.g;
        case 3: return color.b;
        case 4: return dot(color.rgb, half3(0.299h, 0.587h, 0.114h));
        default: return color.a;
    }
}

static inline half normalizedInnerMaskValue(half4 color,
                                            int component,
                                            bool invert,
                                            half opacity,
                                            half feather) {
    half value = innerCoverageMaskComponentValue(color, component);
    if (invert) {
        value = 1.0h - value;
    }
    if (feather > 0.0h) {
        const half low = max(0.0h, 0.5h - feather * 0.5h);
        const half high = min(1.0h, 0.5h + feather * 0.5h);
        value = smoothstep(low, high, value);
    }
    return clamp(value * opacity, 0.0h, 1.0h);
}

static inline half combineInnerCoverage(half baseCoverage, half maskCoverage, int blendMode) {
    switch (blendMode) {
        case 2:
            return clamp(baseCoverage + maskCoverage, 0.0h, 1.0h);
        case 3:
            return clamp(baseCoverage * maskCoverage, 0.0h, 1.0h);
        case 4:
            return clamp(baseCoverage * (1.0h - maskCoverage), 0.0h, 1.0h);
        case 5:
            return clamp(baseCoverage * (1.0h - maskCoverage) + maskCoverage * (1.0h - baseCoverage), 0.0h, 1.0h);
        case 6:
            // cappedAdd 需要同时读取 cap 与原始 brush coverage，只能走下方专用分支。
            return baseCoverage;
        case 1:
        case 0:
        default:
            return maskCoverage;
    }
}

kernel void InnerMaskCoverageBlend(texture2d<half, access::write> outputTexture [[texture(0)]],
                                   texture2d<half, access::read> baseTexture [[texture(1)]],
                                   texture2d<half, access::read> maskTexture [[texture(2)]],
                                   constant float4 &baseMask [[buffer(0)]],
                                   constant float4 &overlayMask [[buffer(1)]],
                                   constant float &overlayFeather [[buffer(2)]],
                                   uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= outputTexture.get_width() || gid.y >= outputTexture.get_height()) {
        return;
    }

    const half4 baseColor = baseTexture.read(gid);
    const half4 maskColor = maskTexture.read(gid);
    const half baseCoverage = normalizedInnerMaskValue(baseColor,
                                                       int(baseMask.z),
                                                       baseMask.y > 0.5f,
                                                       half(baseMask.x),
                                                       half(baseMask.w));
    const half maskCoverage = normalizedInnerMaskValue(maskColor,
                                                       int(overlayMask.z),
                                                       overlayMask.y > 0.5f,
                                                       overlayMask.w == 6.0f ? half(1.0h) : half(overlayMask.x),
                                                       half(overlayFeather));
    const half combinedCoverage = overlayMask.w == 6.0f
        ? clamp(baseCoverage + max(half(overlayMask.x) - baseCoverage, half(0.0)) * maskCoverage, half(0.0), half(1.0))
        : combineInnerCoverage(baseCoverage, maskCoverage, int(overlayMask.w));
    const half4 output = half4(combinedCoverage, combinedCoverage, combinedCoverage, 1.0h);
    outputTexture.write(output, gid);
}

kernel void InnerMaskCoverageBlendBatch4(texture2d<half, access::write> outputTexture [[texture(0)]],
                                         texture2d<half, access::read> baseTexture [[texture(1)]],
                                         texture2d<half, access::read> mask0 [[texture(2)]],
                                         texture2d<half, access::read> mask1 [[texture(3)]],
                                         texture2d<half, access::read> mask2 [[texture(4)]],
                                         texture2d<half, access::read> mask3 [[texture(5)]],
                                         constant float4 &baseMask [[buffer(0)]],
                                         constant int &maskCount [[buffer(1)]],
                                         constant float *maskParameters0 [[buffer(2)]],
                                         constant float *maskParameters1 [[buffer(3)]],
                                         constant float *maskParameters2 [[buffer(4)]],
                                         constant float *maskParameters3 [[buffer(5)]],
                                         uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= outputTexture.get_width() || gid.y >= outputTexture.get_height()) return;
    half coverage = normalizedInnerMaskValue(baseTexture.read(gid), int(baseMask.z), baseMask.y > 0.5f, half(baseMask.x), half(baseMask.w));
    const int count = clamp(maskCount, 0, 4);
    if (count > 0) {
        const half value = normalizedInnerMaskValue(mask0.read(gid), int(maskParameters0[2]), maskParameters0[1] > 0.5f, maskParameters0[3] == 6.0f ? half(1.0h) : half(maskParameters0[0]), half(maskParameters0[4]));
        coverage = maskParameters0[3] == 6.0f ? clamp(coverage + max(half(maskParameters0[0]) - coverage, half(0.0)) * value, half(0.0), half(1.0)) : combineInnerCoverage(coverage, value, int(maskParameters0[3]));
    }
    if (count > 1) {
        const half value = normalizedInnerMaskValue(mask1.read(gid), int(maskParameters1[2]), maskParameters1[1] > 0.5f, maskParameters1[3] == 6.0f ? half(1.0h) : half(maskParameters1[0]), half(maskParameters1[4]));
        coverage = maskParameters1[3] == 6.0f ? clamp(coverage + max(half(maskParameters1[0]) - coverage, half(0.0)) * value, half(0.0), half(1.0)) : combineInnerCoverage(coverage, value, int(maskParameters1[3]));
    }
    if (count > 2) {
        const half value = normalizedInnerMaskValue(mask2.read(gid), int(maskParameters2[2]), maskParameters2[1] > 0.5f, maskParameters2[3] == 6.0f ? half(1.0h) : half(maskParameters2[0]), half(maskParameters2[4]));
        coverage = maskParameters2[3] == 6.0f ? clamp(coverage + max(half(maskParameters2[0]) - coverage, half(0.0)) * value, half(0.0), half(1.0)) : combineInnerCoverage(coverage, value, int(maskParameters2[3]));
    }
    if (count > 3) {
        const half value = normalizedInnerMaskValue(mask3.read(gid), int(maskParameters3[2]), maskParameters3[1] > 0.5f, maskParameters3[3] == 6.0f ? half(1.0h) : half(maskParameters3[0]), half(maskParameters3[4]));
        coverage = maskParameters3[3] == 6.0f ? clamp(coverage + max(half(maskParameters3[0]) - coverage, half(0.0)) * value, half(0.0), half(1.0)) : combineInnerCoverage(coverage, value, int(maskParameters3[3]));
    }
    outputTexture.write(half4(coverage, coverage, coverage, 1.0h), gid);
}

static inline half extractInnerMaskComponentValue(half4 color, int component) {
    switch (component) {
        case 0: return color.a;
        case 1: return color.r;
        case 2: return color.g;
        case 3: return color.b;
        case 4: return dot(color.rgb, half3(0.299h, 0.587h, 0.114h));
        default: return color.a;
    }
}

kernel void InnerMaskCoverageExtract(texture2d<half, access::write> outputTexture [[texture(0)]],
                                     texture2d<half, access::read> inputTexture [[texture(1)]],
                                     constant float *opacityPointer [[buffer(0)]],
                                     constant float *invertPointer [[buffer(1)]],
                                     constant float *componentPointer [[buffer(2)]],
                                     constant float *featherPointer [[buffer(3)]],
                                     uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= outputTexture.get_width() || gid.y >= outputTexture.get_height()) {
        return;
    }

    const half4 input = inputTexture.read(gid);
    half coverage = extractInnerMaskComponentValue(input, int(*componentPointer));
    if (*invertPointer > 0.5f) {
        coverage = 1.0h - coverage;
    }
    const half feather = half(*featherPointer);
    if (feather > 0.0h) {
        const half low = max(0.0h, 0.5h - feather * 0.5h);
        const half high = min(1.0h, 0.5h + feather * 0.5h);
        coverage = smoothstep(low, high, coverage);
    }
    coverage = clamp(coverage * half(*opacityPointer), 0.0h, 1.0h);
    outputTexture.write(half4(coverage, coverage, coverage, 1.0h), gid);
}

static inline half innerMaskComponentValue(half4 color, int component) {
    switch (component) {
        case 0: return color.a;
        case 1: return color.r;
        case 2: return color.g;
        case 3: return color.b;
        case 4: return dot(color.rgb, half3(0.299h, 0.587h, 0.114h));
        default: return color.a;
    }
}

kernel void InnerMaskRegionBlend(texture2d<half, access::write> outputTexture [[texture(0)]],
                                 texture2d<half, access::read> inputTexture [[texture(1)]],
                                 texture2d<half, access::read> effectTexture [[texture(2)]],
                                 texture2d<half, access::read> maskTexture [[texture(3)]],
                                 constant float *opacityPointer [[buffer(0)]],
                                 constant float *invertPointer [[buffer(1)]],
                                 constant float *componentPointer [[buffer(2)]],
                                 constant float *blendModePointer [[buffer(3)]],
                                 constant float *featherPointer [[buffer(4)]],
                                 uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= outputTexture.get_width() || gid.y >= outputTexture.get_height()) {
        return;
    }

    const half4 base = inputTexture.read(gid);
    const half4 effect = effectTexture.read(gid);
    const half4 maskColor = maskTexture.read(gid);

    half mask = innerMaskComponentValue(maskColor, int(*componentPointer));
    if (*invertPointer > 0.5f) {
        mask = 1.0h - mask;
    }
    const half feather = half(*featherPointer);
    if (feather > 0.0h) {
        const half low = max(0.0h, 0.5h - feather * 0.5h);
        const half high = min(1.0h, 0.5h + feather * 0.5h);
        mask = smoothstep(low, high, mask);
    }
    mask *= half(*opacityPointer);

    half4 output = mix(base, effect, mask);
    switch (int(*blendModePointer)) {
        case 1:
            output = base * (1.0h - mask) + effect * mask;
            break;
        case 2:
            output = base + effect * mask;
            break;
        case 3:
            output = base * mix(half4(1.0h), effect, mask);
            break;
        case 4:
            output = mix(base, max(base - effect, half4(0.0h)), mask);
            break;
        default:
            break;
    }
    outputTexture.write(output, gid);
}

kernel void InnerShapeMask(texture2d<half, access::write> outputTexture [[texture(0)]],
                           texture2d<half, access::read> inputTexture [[texture(1)]],
                           constant int &kind [[buffer(0)]],
                           constant float4 &frame [[buffer(1)]],
                           constant float2 &appearance [[buffer(2)]],
                           constant float2 &translation [[buffer(3)]],
                           constant float2 &scale [[buffer(4)]],
                           constant float2 &rotation [[buffer(5)]],
                           constant float2 &anchor [[buffer(6)]],
                           uint2 grid [[thread_position_in_grid]]) {
    const float2 rawUV = (float2(grid) + 0.5f) / float2(outputTexture.get_width(), outputTexture.get_height());
    const float2 origin = frame.xy;
    const float2 size = max(frame.zw, float2(0.000001f));
    const float feather = clamp(appearance.x, 0.0f, 1.0f);
    const float cornerRadius = clamp(appearance.y, 0.0f, 0.5f);
    const float2 scaleValue = scale;
    const float rotationRadians = rotation.x;
    const float2 shifted = rawUV - anchor - translation;
    const float rotationAspect = max(abs(rotation.y), 0.000001f);
    const float2 aspectAdjusted = float2(shifted.x * rotationAspect, shifted.y);
    const float c = cos(-rotationRadians);
    const float s = sin(-rotationRadians);
    const float2 unrotated = float2(
        aspectAdjusted.x * c - aspectAdjusted.y * s,
        aspectAdjusted.x * s + aspectAdjusted.y * c
    );
    const float2 normalizedRotation = float2(unrotated.x / rotationAspect, unrotated.y);
    const float2 uv = normalizedRotation / max(abs(scaleValue), float2(0.000001f)) + anchor;

    float coverage = 0.0f;
    if (kind == 0) {
        const float2 local = (uv - origin) / size;
        const float2 edgeDistance = min(local, 1.0f - local);
        const float minEdge = min(edgeDistance.x, edgeDistance.y);
        const float featherWidth = max(feather * 0.5f, 0.000001f);
        coverage = smoothstep(0.0f, featherWidth, minEdge);
        coverage *= step(0.0f, local.x) * step(0.0f, local.y) * step(local.x, 1.0f) * step(local.y, 1.0f);
    } else if (kind == 1) {
        const float2 center = origin + size * 0.5f;
        const float2 radius = size * 0.5f;
        const float2 normalized = (uv - center) / max(radius, float2(0.000001f));
        const float distanceValue = length(normalized);
        const float featherWidth = max(feather, 0.000001f);
        coverage = 1.0f - smoothstep(1.0f - featherWidth, 1.0f, distanceValue);
    } else {
        const float2 local = (uv - origin) / size;
        const float2 center = local - 0.5f;
        const float2 q = abs(center) - 0.5f + cornerRadius;
        const float outsideDistance = length(float2(max(q.x, 0.0f), max(q.y, 0.0f)));
        const float insideDistance = min(max(q.x, q.y), 0.0f);
        const float sdf = outsideDistance + insideDistance;
        const float featherWidth = max(feather * 0.5f, 0.000001f);
        coverage = 1.0f - smoothstep(-featherWidth, featherWidth, sdf);
    }

    outputTexture.write(half4(half3(clamp(coverage, 0.0f, 1.0f)), 1.0h), grid);
}

static inline bool innerPathEdgeCrossesRay(float2 point, float2 a, float2 b) {
    return ((a.y > point.y) != (b.y > point.y));
}

static inline float innerPathRayIntersectionX(float2 point, float2 a, float2 b) {
    const float denominator = b.y - a.y;
    return (b.x - a.x) * (point.y - a.y) / (abs(denominator) < 0.0000001f ? 0.0000001f : denominator) + a.x;
}

static inline float innerPathDistanceToSegment(float2 point, float2 a, float2 b) {
    const float2 ab = b - a;
    const float t = clamp(dot(point - a, ab) / max(dot(ab, ab), 0.0000001f), 0.0f, 1.0f);
    return distance(point, a + ab * t);
}

kernel void InnerPathMask(texture2d<half, access::write> outputTexture [[texture(0)]],
                          texture2d<half, access::read> inputTexture [[texture(1)]],
                          constant float *metadata [[buffer(0)]],
                          constant float2 *points [[buffer(1)]],
                          constant float2 *ranges [[buffer(2)]],
                          uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= outputTexture.get_width() || gid.y >= outputTexture.get_height()) {
        return;
    }

    const int pointCount = int(metadata[0]);
    const int subpathCount = int(metadata[1]);
    const bool useEvenOdd = metadata[2] > 0.5f;
    const float feather = max(metadata[3], 0.0f);
    if (pointCount < 3 || subpathCount < 1) {
        outputTexture.write(half4(0.0h, 0.0h, 0.0h, 1.0h), gid);
        return;
    }

    const float2 size = float2(outputTexture.get_width(), outputTexture.get_height());
    const float2 uv = (float2(gid) + 0.5f) / size;
    const float shortEdge = max(min(size.x, size.y), 1.0f);
    const float2 distanceMetric = size / shortEdge;
    bool evenOddInside = false;
    int windingNumber = 0;

    for (int subpathIndex = 0; subpathIndex < subpathCount; ++subpathIndex) {
        const int start = int(ranges[subpathIndex].x);
        const int count = int(ranges[subpathIndex].y);
        if (count < 3 || start < 0 || start + count > pointCount) {
            continue;
        }

        for (int edgeIndex = 0; edgeIndex < count; ++edgeIndex) {
            const float2 a = points[start + edgeIndex];
            const float2 b = points[start + ((edgeIndex + 1) % count)];
            if (!innerPathEdgeCrossesRay(uv, a, b)) {
                continue;
            }
            const float intersectionX = innerPathRayIntersectionX(uv, a, b);
            if (uv.x >= intersectionX) {
                continue;
            }
            if (useEvenOdd) {
                evenOddInside = !evenOddInside;
            } else if (b.y > a.y) {
                windingNumber += 1;
            } else {
                windingNumber -= 1;
            }
        }
    }

    const bool inside = useEvenOdd ? evenOddInside : windingNumber != 0;
    float coverage = inside ? 1.0f : 0.0f;
    if (feather > 0.0f) {
        float minDistance = INFINITY;
        for (int subpathIndex = 0; subpathIndex < subpathCount; ++subpathIndex) {
            const int start = int(ranges[subpathIndex].x);
            const int count = int(ranges[subpathIndex].y);
            if (count < 3 || start < 0 || start + count > pointCount) {
                continue;
            }
            for (int edgeIndex = 0; edgeIndex < count; ++edgeIndex) {
                const float2 a = points[start + edgeIndex];
                const float2 b = points[start + ((edgeIndex + 1) % count)];
                minDistance = min(minDistance, innerPathDistanceToSegment(uv * distanceMetric, a * distanceMetric, b * distanceMetric));
            }
        }
        if (!isinf(minDistance)) {
            coverage = inside ? 1.0f : (1.0f - smoothstep(0.0f, max(feather, 0.000001f), minDistance));
        }
    }
    outputTexture.write(half4(half3(clamp(coverage, 0.0f, 1.0f)), 1.0h), gid);
}

// 新配方按作品空间距离沉积；虚拟笔尖跨输入分段保持相位，旧配方仍走最大覆盖。
static inline float innerFlowStamp(float2 point, float2 center, float radius, float hardness, float pixelRadius) {
    return 1.0f - smoothstep(max(radius * hardness - pixelRadius, 0.0f), radius + pixelRadius, distance(point, center));
}

static inline float innerAccumulatedBrushFlow(constant float *metadata, constant float4 *points,
                                              int pointCount, float2 point, float2 metric,
                                              float baseRadius, float hardness, float pixelRadius) {
    const float flow = clamp(metadata[5], 0.0f, 1.0f);
    const float spacing = max(metadata[1] * metadata[3], 0.00001f);
    float coverage = innerFlowStamp(point, points[0].xy * metric,
        baseRadius * clamp(points[0].z, 0.05f, 1.0f), hardness, pixelRadius) * flow;
    float pathDistance = 0.0f;
    for (int index = 0; index < pointCount - 1 && coverage < 0.99999f; ++index) {
        const float2 start = points[index].xy * metric;
        const float2 delta = (points[index + 1].xy - points[index].xy) * metric;
        const float length = metal::length(delta);
        if (length <= 0.000001f) continue;
        const float projection = dot(point - start, delta) / length;
        const float radius = baseRadius * max(points[index].z, points[index + 1].z) + pixelRadius;
        const float lower = max(0.0f, projection - radius);
        const float upper = min(length, projection + radius);
        const float first = max(1.0f, ceil((pathDistance + lower) / spacing));
        // 段尾只由下一段拥有，避免输入事件拆分改变叠涂次数。
        const float last = min(floor((pathDistance + upper) / spacing),
            index == pointCount - 2 ? floor((pathDistance + length) / spacing) : ceil((pathDistance + length) / spacing) - 1.0f);
        if (isfinite(first) && isfinite(last) && lower <= upper && distance(point, start + delta * clamp(projection / length, 0.0f, 1.0f)) <= radius) {
            const int stampCount = int(clamp(last - first + 1.0f, 0.0f, 1024.0f));
            for (int stampIndex = 0; stampIndex < stampCount; ++stampIndex) {
                const float stamp = first + float(stampIndex);
                const float t = clamp((stamp * spacing - pathDistance) / length, 0.0f, 1.0f);
                const float pressure = clamp(mix(points[index].z, points[index + 1].z, t), 0.05f, 1.0f);
                const float amount = innerFlowStamp(point, start + delta * t, baseRadius * pressure, hardness, pixelRadius) * flow;
                coverage += (1.0f - coverage) * amount;
            }
        }
        pathDistance += length;
    }
    return min(coverage, clamp(metadata[6], 0.0f, 1.0f));
}

kernel void InnerBrushMask(texture2d<half, access::write> outputTexture [[texture(0)]],
                           texture2d<half, access::read> inputTexture [[texture(1)]],
                           constant float *metadata [[buffer(0)]],
                           constant float4 *points [[buffer(1)]],
                           uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= outputTexture.get_width() || gid.y >= outputTexture.get_height()) return;
    const int pointCount = min(max(int(metadata[0]), 0), 512);
    if (pointCount == 0) {
        outputTexture.write(half4(0.0h, 0.0h, 0.0h, 1.0h), gid);
        return;
    }
    const float2 size = float2(outputTexture.get_width(), outputTexture.get_height());
    const float shortEdge = max(min(size.x, size.y), 1.0f);
    const float2 metric = size / shortEdge;
    const float2 point = ((float2(gid) + 0.5f) / size) * metric;
    const float baseRadius = max(metadata[1] * 0.5f, 0.0005f);
    const float pixelRadius = 0.5f / shortEdge;
    const float hardness = clamp(metadata[2], 0.0f, 1.0f);
    if (metadata[7] > 0.5f) {
        const float coverage = innerAccumulatedBrushFlow(metadata, points, pointCount, point, metric, baseRadius, hardness, pixelRadius);
        outputTexture.write(half4(half3(clamp(coverage, 0.0f, 1.0f)), 1.0h), gid);
        return;
    }
    float coverage = 0.0f;
    if (pointCount == 1) {
        const float radius = baseRadius * clamp(points[0].z, 0.05f, 1.0f);
        const float distanceValue = distance(point, points[0].xy * metric);
        coverage = 1.0f - smoothstep(max(radius * hardness - pixelRadius, 0.0f), radius + pixelRadius, distanceValue);
    } else {
        for (int index = 0; index < pointCount - 1; ++index) {
            const float2 a = points[index].xy * metric;
            const float2 b = points[index + 1].xy * metric;
            const float2 segment = b - a;
            const float t = clamp(dot(point - a, segment) / max(dot(segment, segment), 0.0000001f), 0.0f, 1.0f);
            const float pressure = mix(points[index].z, points[index + 1].z, t);
            const float radius = baseRadius * clamp(pressure, 0.05f, 1.0f);
            const float distanceValue = distance(point, a + segment * t);
            coverage = max(coverage, 1.0f - smoothstep(max(radius * hardness - pixelRadius, 0.0f), radius + pixelRadius, distanceValue));
        }
    }
    coverage = min(coverage * clamp(metadata[5], 0.0f, 1.0f), clamp(metadata[6], 0.0f, 1.0f));
    outputTexture.write(half4(half3(clamp(coverage, 0.0f, 1.0f)), 1.0h), gid);
}

kernel void InnerIncrementalMaskClear(texture2d<half, access::read_write> canvas [[texture(0)]],
                                      uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= canvas.get_width() || gid.y >= canvas.get_height()) return;
    canvas.write(half4(0.0h, 0.0h, 0.0h, 1.0h), gid);
}

static inline float innerIncrementalBrushStroke(constant float *metadata, constant float4 *points, uint2 gid, uint width, uint height) {
    const int pointCount = min(max(int(metadata[0]), 0), 512);
    const float2 size = float2(width, height);
    const float shortEdge = max(min(size.x, size.y), 1.0f);
    const float2 metric = size / shortEdge;
    const float2 point = ((float2(gid) + 0.5f) / size) * metric;
    const float baseRadius = max(metadata[1] * 0.5f, 0.0005f);
    const float pixelRadius = 0.5f / shortEdge;
    const float hardness = clamp(metadata[2], 0.0f, 1.0f);
    float stroke = 0.0f;
    if (pointCount == 1) {
        const float radius = baseRadius * clamp(points[0].z, 0.05f, 1.0f);
        return 1.0f - smoothstep(
            max(radius * hardness - pixelRadius, 0.0f),
            radius + pixelRadius,
            distance(point, points[0].xy * metric)
        );
    }
    for (int index = 0; index < pointCount - 1; ++index) {
        const float2 a = points[index].xy * metric;
        const float2 b = points[index + 1].xy * metric;
        const float2 segment = b - a;
        const float t = clamp(dot(point - a, segment) / max(dot(segment, segment), 0.0000001f), 0.0f, 1.0f);
        const float pressure = mix(points[index].z, points[index + 1].z, t);
        const float radius = baseRadius * clamp(pressure, 0.05f, 1.0f);
        stroke = max(
            stroke,
            1.0f - smoothstep(
                max(radius * hardness - pixelRadius, 0.0f),
                radius + pixelRadius,
                distance(point, a + segment * t)
            )
        );
    }
    return stroke;
}

static inline float innerIncrementalBrushOutput(float current, float stroke, float flow, float density, bool erase) {
    stroke = clamp(stroke * clamp(flow, 0.0f, 1.0f), 0.0f, 1.0f);
    density = clamp(density, 0.0f, 1.0f);
    if (erase) {
        const float eraseTarget = max(current * (1.0f - stroke), 1.0f - density);
        return min(current, eraseTarget);
    }
    const float paintTarget = min(1.0f - (1.0f - current) * (1.0f - stroke), density);
    return max(current, paintTarget);
}

kernel void InnerIncrementalBrushMask(texture2d<half, access::read_write> canvas [[texture(0)]],
                                      constant float *metadata [[buffer(0)]],
                                      constant float4 *points [[buffer(1)]],
                                      uint2 localID [[thread_position_in_grid]]) {
    const uint2 origin = uint2(max(metadata[6], 0.0f), max(metadata[7], 0.0f));
    const uint2 gid = origin + localID;
    if (gid.x >= canvas.get_width() || gid.y >= canvas.get_height()) return;
    const int pointCount = min(max(int(metadata[0]), 0), 512);
    if (pointCount == 0) return;
    const float current = float(canvas.read(gid).r);
    const float stroke = innerIncrementalBrushStroke(
        metadata, points, gid, canvas.get_width(), canvas.get_height()
    );
    const float output = innerIncrementalBrushOutput(
        current, stroke, metadata[3], metadata[4], metadata[5] > 0.5f
    );
    const half value = half(clamp(output, 0.0f, 1.0f));
    canvas.write(half4(value, value, value, 1.0h), gid);
}

kernel void InnerIncrementalBrushMaskFromBaseline(texture2d<half, access::read_write> canvas [[texture(0)]],
                                                  texture2d<half, access::read> baseline [[texture(1)]],
                                                  constant float *metadata [[buffer(0)]],
                                                  constant float4 *points [[buffer(1)]],
                                                  uint2 localID [[thread_position_in_grid]]) {
    const uint2 origin = uint2(max(metadata[6], 0.0f), max(metadata[7], 0.0f));
    const uint2 gid = origin + localID;
    if (gid.x >= canvas.get_width() || gid.y >= canvas.get_height()) return;
    const int pointCount = min(max(int(metadata[0]), 0), 512);
    if (pointCount == 0) return;
    const bool erase = metadata[5] > 0.5f;
    const float baselineValue = float(baseline.read(gid).r);
    const float stroke = innerIncrementalBrushStroke(
        metadata, points, gid, canvas.get_width(), canvas.get_height()
    );
    const float candidate = innerIncrementalBrushOutput(
        baselineValue, stroke, metadata[3], metadata[4], erase
    );
    const float current = float(canvas.read(gid).r);
    const float output = erase ? min(current, candidate) : max(current, candidate);
    const half value = half(clamp(output, 0.0f, 1.0f));
    canvas.write(half4(value, value, value, 1.0h), gid);
}

kernel void InnerStrokeSurfaceAccumulate(texture2d<float, access::read> baseline [[texture(0)]],
                                         texture2d<float, access::write> canvas [[texture(1)]],
                                         constant float *metadata [[buffer(0)]],
                                         constant float4 *points [[buffer(1)]],
                                         uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= canvas.get_width() || gid.y >= canvas.get_height()) return;
    const int pointCount = min(max(int(metadata[0]), 0), 512);
    const float4 current = baseline.read(gid);
    if (pointCount == 0) {
        canvas.write(current, gid);
        return;
    }
    const float stroke = innerIncrementalBrushStroke(metadata, points, gid, canvas.get_width(), canvas.get_height());
    const float coverage = clamp(stroke * clamp(metadata[3], 0.0f, 1.0f) * clamp(metadata[7], 0.0f, 1.0f), 0.0f, 1.0f);
    if (metadata[8] > 0.5f) {
        canvas.write(float4(current.rgb, current.a * (1.0f - coverage)), gid);
        return;
    }
    const float4 source = float4(metadata[4], metadata[5], metadata[6], 1.0f) * coverage;
    const float4 output = source + current * (1.0f - source.a);
    canvas.write(clamp(output, 0.0f, 1.0f), gid);
}

kernel void InnerStrokeSurfaceTransient(texture2d<float, access::write> canvas [[texture(0)]],
                                        constant float *metadata [[buffer(0)]],
                                        constant float4 *points [[buffer(1)]],
                                        uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= canvas.get_width() || gid.y >= canvas.get_height()) return;
    const int pointCount = min(max(int(metadata[0]), 0), 512);
    if (pointCount == 0 || metadata[8] > 0.5f) {
        canvas.write(float4(0.0f), gid);
        return;
    }
    const float stroke = innerIncrementalBrushStroke(metadata, points, gid, canvas.get_width(), canvas.get_height());
    const float coverage = clamp(stroke * clamp(metadata[3], 0.0f, 1.0f) * clamp(metadata[7], 0.0f, 1.0f), 0.0f, 1.0f);
    canvas.write(float4(metadata[4], metadata[5], metadata[6], coverage), gid);
}

kernel void InnerStrokeSurfaceClear(texture2d<float, access::write> canvas [[texture(0)]],
                                    uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= canvas.get_width() || gid.y >= canvas.get_height()) return;
    canvas.write(float4(0.0f), gid);
}

static inline int innerMaskMirrorCoordinate(int value, int size) {
    if (size <= 1) return 0;
    const int period = 2 * size - 2;
    int mirrored = value % period;
    if (mirrored < 0) mirrored += period;
    return mirrored < size ? mirrored : period - mirrored;
}

static inline float innerMaskReadCoverage(texture2d<half, access::read> texture,
                                          int2 coordinate,
                                          int edgeMode) {
    const int width = int(texture.get_width());
    const int height = int(texture.get_height());
    if (edgeMode == 0 && (coordinate.x < 0 || coordinate.y < 0 || coordinate.x >= width || coordinate.y >= height)) {
        return 0.0f;
    }
    if (edgeMode == 2) {
        coordinate = int2(innerMaskMirrorCoordinate(coordinate.x, width), innerMaskMirrorCoordinate(coordinate.y, height));
    } else {
        coordinate = clamp(coordinate, int2(0), int2(max(width - 1, 0), max(height - 1, 0)));
    }
    return float(texture.read(uint2(coordinate)).r);
}

kernel void InnerMaskCoverageResample(texture2d<half, access::write> outputTexture [[texture(0)]],
                                      texture2d<half, access::read> inputTexture [[texture(1)]],
                                      constant float *filterPointer [[buffer(0)]],
                                      constant float *edgeModePointer [[buffer(1)]],
                                      constant float *thresholdPointer [[buffer(2)]],
                                      uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= outputTexture.get_width() || gid.y >= outputTexture.get_height()) return;
    const int filterMode = int(*filterPointer);
    const int edgeMode = int(*edgeModePointer);
    const float2 sourceSize = float2(inputTexture.get_width(), inputTexture.get_height());
    const float2 outputSize = float2(outputTexture.get_width(), outputTexture.get_height());
    float coverage = 0.0f;

    if (filterMode == 0) {
        const float2 source = (float2(gid) + 0.5f) * sourceSize / outputSize - 0.5f;
        coverage = innerMaskReadCoverage(inputTexture, int2(round(source)), edgeMode);
    } else if (filterMode == 2 && (sourceSize.x > outputSize.x || sourceSize.y > outputSize.y)) {
        const float2 lower = float2(gid) * sourceSize / outputSize;
        const float2 upper = float2(gid + 1u) * sourceSize / outputSize;
        const int2 first = int2(floor(lower));
        const int2 last = int2(ceil(upper));
        float weightSum = 0.0f;
        for (int y = first.y; y < last.y; ++y) {
            const float wy = max(min(upper.y, float(y + 1)) - max(lower.y, float(y)), 0.0f);
            for (int x = first.x; x < last.x; ++x) {
                const float wx = max(min(upper.x, float(x + 1)) - max(lower.x, float(x)), 0.0f);
                const float weight = wx * wy;
                coverage += innerMaskReadCoverage(inputTexture, int2(x, y), edgeMode) * weight;
                weightSum += weight;
            }
        }
        coverage /= max(weightSum, 0.000001f);
    } else {
        const float2 source = (float2(gid) + 0.5f) * sourceSize / outputSize - 0.5f;
        const int2 base = int2(floor(source));
        const float2 fraction = source - float2(base);
        const float top = mix(
            innerMaskReadCoverage(inputTexture, base, edgeMode),
            innerMaskReadCoverage(inputTexture, base + int2(1, 0), edgeMode),
            fraction.x
        );
        const float bottom = mix(
            innerMaskReadCoverage(inputTexture, base + int2(0, 1), edgeMode),
            innerMaskReadCoverage(inputTexture, base + int2(1, 1), edgeMode),
            fraction.x
        );
        coverage = mix(top, bottom, fraction.y);
    }

    if (*thresholdPointer >= 0.0f) coverage = coverage >= *thresholdPointer ? 1.0f : 0.0f;
    const half value = half(clamp(coverage, 0.0f, 1.0f));
    outputTexture.write(half4(value, value, value, 1.0h), gid);
}

kernel void InnerMaskSignedDistanceCombine(texture2d<half, access::write> outputTexture [[texture(0)]],
                                           texture2d<half, access::read> distanceToInside [[texture(1)]],
                                           texture2d<half, access::read> distanceToOutside [[texture(2)]],
                                           constant float *maxDistancePointer [[buffer(0)]],
                                           uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= outputTexture.get_width() || gid.y >= outputTexture.get_height()) return;
    const float maxDistance = max(*maxDistancePointer, 1.0f);
    const float signedDistance = clamp(
        float(distanceToInside.read(gid).r) - float(distanceToOutside.read(gid).r),
        -maxDistance,
        maxDistance
    );
    const half normalized = half(signedDistance / (2.0f * maxDistance) + 0.5f);
    outputTexture.write(half4(normalized, normalized, normalized, 1.0h), gid);
}

kernel void InnerMaskSignedDistanceCoverage(texture2d<half, access::write> outputTexture [[texture(0)]],
                                            texture2d<half, access::read> inputTexture [[texture(1)]],
                                            constant float *shiftPointer [[buffer(0)]],
                                            constant float *innerPointer [[buffer(1)]],
                                            constant float *outerPointer [[buffer(2)]],
                                            constant float *maxDistancePointer [[buffer(3)]],
                                            uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= outputTexture.get_width() || gid.y >= outputTexture.get_height()) return;
    const float maxDistance = max(*maxDistancePointer, 1.0f);
    const float signedDistance = (float(inputTexture.read(gid).r) - 0.5f) * 2.0f * maxDistance - *shiftPointer;
    const float inner = max(*innerPointer, 0.0f);
    const float outer = max(*outerPointer, 0.0f);
    float coverage;
    if (inner + outer < 0.000001f) {
        coverage = signedDistance <= 0.0f ? 1.0f : 0.0f;
    } else {
        coverage = 1.0f - smoothstep(-inner, max(outer, -inner + 0.000001f), signedDistance);
    }
    const half value = half(clamp(coverage, 0.0f, 1.0f));
    outputTexture.write(half4(value, value, value, 1.0h), gid);
}

kernel void InnerMaskForegroundColorDecontamination(texture2d<half, access::write> outputTexture [[texture(0)]],
                                                     texture2d<half, access::read> sourceTexture [[texture(1)]],
                                                     texture2d<half, access::read> coverageTexture [[texture(2)]],
                                                     constant float *radiusPointer [[buffer(0)]],
                                                     constant float *strengthPointer [[buffer(1)]],
                                                     constant float *opaqueThresholdPointer [[buffer(2)]],
                                                     uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= outputTexture.get_width() || gid.y >= outputTexture.get_height()) return;
    const half4 source = sourceTexture.read(gid);
    const float coverage = float(coverageTexture.read(gid).r);
    if (coverage <= 0.0f || coverage >= *opaqueThresholdPointer || *strengthPointer <= 0.0f) {
        outputTexture.write(source, gid);
        return;
    }
    const int radius = min(max(int(*radiusPointer), 1), 32);
    float nearestDistance = INFINITY;
    half3 replacement = source.rgb;
    for (int y = -radius; y <= radius; ++y) {
        for (int x = -radius; x <= radius; ++x) {
            const int2 location = int2(gid) + int2(x, y);
            if (location.x < 0 || location.y < 0 ||
                location.x >= int(sourceTexture.get_width()) || location.y >= int(sourceTexture.get_height())) continue;
            if (float(coverageTexture.read(uint2(location)).r) < *opaqueThresholdPointer) continue;
            const float distanceSquared = float(x * x + y * y);
            if (distanceSquared < nearestDistance) {
                nearestDistance = distanceSquared;
                replacement = sourceTexture.read(uint2(location)).rgb;
            }
        }
    }
    const half amount = half(clamp((1.0f - coverage) * *strengthPointer, 0.0f, 1.0f));
    outputTexture.write(half4(mix(source.rgb, replacement, amount), source.a), gid);
}

static inline float innerMaskAuxiliaryComponent(half4 value, int component) {
    switch (component) {
        case 0: return float(value.r);
        case 1: return float(value.g);
        case 2: return float(value.b);
        case 3: return float(value.a);
        default: return float(value.r);
    }
}

kernel void InnerMaskAuxiliaryRange(texture2d<half, access::write> outputTexture [[texture(0)]],
                                    texture2d<half, access::read> auxiliaryTexture [[texture(1)]],
                                    texture2d<half, access::read> confidenceTexture [[texture(2)]],
                                    constant int &component [[buffer(0)]],
                                    constant float3 &range [[buffer(1)]],
                                    constant float2 &flags [[buffer(2)]],
                                    uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= outputTexture.get_width() || gid.y >= outputTexture.get_height()) return;
    const float value = innerMaskAuxiliaryComponent(auxiliaryTexture.read(gid), component);
    const float low = min(range.x, range.y);
    const float high = max(range.x, range.y);
    const float softness = max(range.z, 0.000001f);
    float coverage = isfinite(value)
        ? smoothstep(low - softness, low + softness, value) * (1.0f - smoothstep(high - softness, high + softness, value))
        : 0.0f;
    if (flags.x > 0.5f) coverage = 1.0f - coverage;
    if (flags.y > 0.5f) coverage *= float(confidenceTexture.read(gid).r);
    const half output = half(clamp(coverage, 0.0f, 1.0f));
    outputTexture.write(half4(output, output, output, 1.0h), gid);
}

kernel void InnerMaskFlowWarp(texture2d<half, access::write> outputTexture [[texture(0)]],
                              texture2d<half, access::read> maskTexture [[texture(1)]],
                              texture2d<half, access::read> flowTexture [[texture(2)]],
                              texture2d<half, access::read> confidenceTexture [[texture(3)]],
                              constant float *scalePointer [[buffer(0)]],
                              constant float *normalizedPointer [[buffer(1)]],
                              constant float *usesConfidencePointer [[buffer(2)]],
                              constant float *edgeModePointer [[buffer(3)]],
                              uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= outputTexture.get_width() || gid.y >= outputTexture.get_height()) return;
    const float2 size = float2(maskTexture.get_width(), maskTexture.get_height());
    float2 displacement = float2(flowTexture.read(gid).rg) * *scalePointer;
    if (*normalizedPointer > 0.5f) displacement *= size;
    const float2 source = float2(gid) + displacement;
    const int2 base = int2(floor(source));
    const float2 fraction = source - float2(base);
    const int edgeMode = int(*edgeModePointer);
    const float top = mix(
        innerMaskReadCoverage(maskTexture, base, edgeMode),
        innerMaskReadCoverage(maskTexture, base + int2(1, 0), edgeMode),
        fraction.x
    );
    const float bottom = mix(
        innerMaskReadCoverage(maskTexture, base + int2(0, 1), edgeMode),
        innerMaskReadCoverage(maskTexture, base + int2(1, 1), edgeMode),
        fraction.x
    );
    float coverage = mix(top, bottom, fraction.y);
    if (*usesConfidencePointer > 0.5f) coverage *= float(confidenceTexture.read(gid).r);
    const half output = half(clamp(coverage, 0.0f, 1.0f));
    outputTexture.write(half4(output, output, output, 1.0h), gid);
}

static inline float3 innerRGBToHSV(float3 color) {
    float4 K = float4(0.0f, -1.0f / 3.0f, 2.0f / 3.0f, -1.0f);
    float4 p = mix(float4(color.bg, K.wz), float4(color.gb, K.xy), step(color.b, color.g));
    float4 q = mix(float4(p.xyw, color.r), float4(color.r, p.yzx), step(p.x, color.r));
    float d = q.x - min(q.w, q.y);
    float e = 1.0e-10f;
    return float3(abs(q.z + (q.w - q.y) / (6.0f * d + e)), d / (q.x + e), q.x);
}

static inline float innerRangeBand(float value, float lower, float upper, float softness) {
    const float low = min(lower, upper);
    const float high = max(lower, upper);
    const float feather = max(softness, 0.000001f);
    return smoothstep(low - feather, low + feather, value) * (1.0f - smoothstep(high - feather, high + feather, value));
}

kernel void InnerRangeMask(texture2d<half, access::write> outputTexture [[texture(0)]],
                           texture2d<half, access::read> inputTexture [[texture(1)]],
                           constant float *parameters [[buffer(0)]],
                           uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= outputTexture.get_width() || gid.y >= outputTexture.get_height()) return;
    const float3 rgb = float3(inputTexture.read(gid).rgb);
    const int kind = int(parameters[0]);
    float coverage = 0.0f;
    if (kind == 0) {
        const float luma = dot(rgb, float3(0.2126f, 0.7152f, 0.0722f));
        coverage = innerRangeBand(luma, parameters[1], parameters[2], parameters[3]);
    } else if (kind == 1) {
        const float luma = dot(rgb, float3(0.2126f, 0.7152f, 0.0722f));
        coverage = smoothstep(parameters[1] - parameters[3], parameters[1] + parameters[3], luma);
    } else if (kind == 2) {
        const float luma = dot(rgb, float3(0.2126f, 0.7152f, 0.0722f));
        coverage = 1.0f - smoothstep(parameters[1] - parameters[3], parameters[1] + parameters[3], luma);
    } else if (kind == 3) {
        const float hue = innerRGBToHSV(rgb).x;
        const float delta = min(abs(hue - parameters[1]), 1.0f - abs(hue - parameters[1]));
        coverage = 1.0f - smoothstep(max(parameters[2] - parameters[3], 0.0f), parameters[2] + parameters[3], delta);
    } else if (kind == 4) {
        coverage = innerRangeBand(innerRGBToHSV(rgb).y, parameters[1], parameters[2], parameters[3]);
    } else {
        const float distanceValue = distance(rgb, float3(parameters[1], parameters[2], parameters[3])) / 1.7320508f;
        coverage = 1.0f - smoothstep(max(parameters[4] - parameters[5], 0.0f), parameters[4] + parameters[5], distanceValue);
    }
    outputTexture.write(half4(half3(clamp(coverage, 0.0f, 1.0f)), 1.0h), gid);
}

kernel void InnerMaskPointThreshold(texture2d<half, access::write> outputTexture [[texture(0)]],
                                    texture2d<half, access::read> inputTexture [[texture(1)]],
                                    constant float *threshold [[buffer(0)]],
                                    uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= outputTexture.get_width() || gid.y >= outputTexture.get_height()) return;
    const half value = inputTexture.read(gid).r >= half(*threshold) ? 1.0h : 0.0h;
    outputTexture.write(half4(value, value, value, 1.0h), gid);
}

kernel void InnerMaskEdgeCleanup(texture2d<half, access::write> outputTexture [[texture(0)]],
                                 texture2d<half, access::read> inputTexture [[texture(1)]],
                                 constant float *blackPoint [[buffer(0)]],
                                 constant float *whitePoint [[buffer(1)]],
                                 uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= outputTexture.get_width() || gid.y >= outputTexture.get_height()) return;
    const float low = min(*blackPoint, *whitePoint);
    const float high = max(*whitePoint, low + 0.000001f);
    const half value = half(smoothstep(low, high, float(inputTexture.read(gid).r)));
    outputTexture.write(half4(value, value, value, 1.0h), gid);
}

kernel void MaskAnalyzeCoverageBlocks(texture2d<half, access::read> inputTexture [[texture(0)]],
                                      device uint *partials [[buffer(0)]],
                                      constant uint *parameters [[buffer(1)]],
                                      uint2 blockIndex [[threadgroup_position_in_grid]],
                                      uint2 localIndex [[thread_position_in_threadgroup]],
                                      uint lane [[thread_index_in_threadgroup]]) {
    const uint blockSize = parameters[0];
    const uint blockCountX = parameters[1];
    const uint width = parameters[2];
    const uint height = parameters[3];
    const float threshold = as_type<float>(parameters[4]);
    const uint outputIndex = (blockIndex.y * blockCountX + blockIndex.x) * 9u;
    const uint2 origin = blockIndex * blockSize;
    threadgroup uint active[256], minValuesX[256], minValuesY[256], maxValuesX[256], maxValuesY[256];
    threadgroup uint sumsX[256], sumsY[256], edges[256];
    threadgroup float coverages[256];
    const uint x = origin.x + localIndex.x;
    const uint y = origin.y + localIndex.y;
    uint activeCount = 0u, minX = width, minY = height, maxX = 0u, maxY = 0u;
    uint sumX = 0u, sumY = 0u, edgeCount = 0u;
    float coverageSum = 0.0f;
    if (x < width && y < height) {
        const float coverage = float(inputTexture.read(uint2(x, y)).r);
        coverageSum = coverage;
        if (coverage >= threshold) {
            activeCount = 1u; minX = maxX = x; minY = maxY = y; sumX = x; sumY = y;
            bool edge = false;
            if (x + 1u < width) edge = edge || (float(inputTexture.read(uint2(x + 1u, y)).r) < threshold);
            if (y + 1u < height) edge = edge || (float(inputTexture.read(uint2(x, y + 1u)).r) < threshold);
            if (x > 0u) edge = edge || (float(inputTexture.read(uint2(x - 1u, y)).r) < threshold);
            if (y > 0u) edge = edge || (float(inputTexture.read(uint2(x, y - 1u)).r) < threshold);
            edgeCount = edge ? 1u : 0u;
        }
    }
    active[lane] = activeCount; minValuesX[lane] = minX; minValuesY[lane] = minY;
    maxValuesX[lane] = maxX; maxValuesY[lane] = maxY; sumsX[lane] = sumX; sumsY[lane] = sumY;
    edges[lane] = edgeCount; coverages[lane] = coverageSum;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    for (uint stride = 128u; stride > 0u; stride >>= 1u) {
        if (lane < stride) {
            active[lane] += active[lane + stride];
            minValuesX[lane] = min(minValuesX[lane], minValuesX[lane + stride]);
            minValuesY[lane] = min(minValuesY[lane], minValuesY[lane + stride]);
            maxValuesX[lane] = max(maxValuesX[lane], maxValuesX[lane + stride]);
            maxValuesY[lane] = max(maxValuesY[lane], maxValuesY[lane + stride]);
            sumsX[lane] += sumsX[lane + stride]; sumsY[lane] += sumsY[lane + stride];
            edges[lane] += edges[lane + stride]; coverages[lane] += coverages[lane + stride];
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
    }
    if (lane != 0u) return;
    partials[outputIndex] = active[0];
    partials[outputIndex + 1u] = minValuesX[0];
    partials[outputIndex + 2u] = minValuesY[0];
    partials[outputIndex + 3u] = maxValuesX[0];
    partials[outputIndex + 4u] = maxValuesY[0];
    partials[outputIndex + 5u] = sumsX[0];
    partials[outputIndex + 6u] = sumsY[0];
    partials[outputIndex + 7u] = as_type<uint>(coverages[0]);
    partials[outputIndex + 8u] = edges[0];
}

// 第二阶段 ABI：跨 block 的计数和坐标和使用 ulong，避免大图在 CPU 合并前溢出。
// 输出仍为 9 个槽位；第 8 槽 coverage 以 float 位模式零扩展为 ulong。
kernel void MaskAnalyzeCoverageFinalize(device const uint *partials [[buffer(0)]],
                                        device ulong *result [[buffer(1)]],
                                        constant uint *parameters [[buffer(2)]],
                                        uint lane [[thread_index_in_threadgroup]]) {
    const uint blockCount = parameters[0];
    const uint width = parameters[1];
    const uint height = parameters[2];
    threadgroup ulong active[256], sumX[256], sumY[256], edges[256];
    threadgroup uint minX[256], minY[256], maxX[256], maxY[256];
    threadgroup float coverage[256];
    ulong a = 0, sx = 0, sy = 0, e = 0;
    uint loX = width, loY = height, hiX = 0, hiY = 0;
    float c = 0.0f;
    for (uint index = lane; index < blockCount; index += 256u) {
        const uint offset = index * 9u;
        const uint count = partials[offset];
        a += ulong(count); sx += ulong(partials[offset + 5u]); sy += ulong(partials[offset + 6u]);
        e += ulong(partials[offset + 8u]);
        if (count > 0u) {
            loX = min(loX, partials[offset + 1u]); loY = min(loY, partials[offset + 2u]);
            hiX = max(hiX, partials[offset + 3u]); hiY = max(hiY, partials[offset + 4u]);
        }
        c += as_type<float>(partials[offset + 7u]);
    }
    active[lane] = a; sumX[lane] = sx; sumY[lane] = sy; edges[lane] = e;
    minX[lane] = loX; minY[lane] = loY; maxX[lane] = hiX; maxY[lane] = hiY; coverage[lane] = c;
    threadgroup_barrier(mem_flags::mem_threadgroup);
    for (uint stride = 128u; stride > 0u; stride >>= 1u) {
        if (lane < stride) {
            active[lane] += active[lane + stride]; sumX[lane] += sumX[lane + stride]; sumY[lane] += sumY[lane + stride]; edges[lane] += edges[lane + stride];
            minX[lane] = min(minX[lane], minX[lane + stride]); minY[lane] = min(minY[lane], minY[lane + stride]);
            maxX[lane] = max(maxX[lane], maxX[lane + stride]); maxY[lane] = max(maxY[lane], maxY[lane + stride]); coverage[lane] += coverage[lane + stride];
        }
        threadgroup_barrier(mem_flags::mem_threadgroup);
    }
    if (lane == 0u) {
        result[0] = active[0]; result[1] = ulong(minX[0]); result[2] = ulong(minY[0]);
        result[3] = ulong(maxX[0]); result[4] = ulong(maxY[0]); result[5] = sumX[0]; result[6] = sumY[0];
        result[7] = ulong(as_type<uint>(coverage[0])); result[8] = edges[0];
    }
}

static inline uint2 InnerYCbCrScaleCoordinate(uint2 outputCoordinate,
                                              texture2d<half, access::read> planeTexture,
                                              texture2d<half, access::write> outputTexture) {
    uint planeWidth = max(planeTexture.get_width(), 1u);
    uint planeHeight = max(planeTexture.get_height(), 1u);
    uint outputWidth = max(outputTexture.get_width(), 1u);
    uint outputHeight = max(outputTexture.get_height(), 1u);
    return uint2(min((outputCoordinate.x * planeWidth) / outputWidth, planeWidth - 1),
                 min((outputCoordinate.y * planeHeight) / outputHeight, planeHeight - 1));
}

static inline half4 InnerYCbCrConvertToRGBA(float3x3 conversionMatrix,
                                            float3 conversionOffset,
                                            half y,
                                            half u,
                                            half v) {
    float3 yuv = float3(float(y), float(u), float(v)) + conversionOffset;
    float3 rgb = conversionMatrix * yuv;
    rgb = clamp(rgb, float3(0.0f), float3(1.0f));
    return half4(half3(rgb), 1.0h);
}

kernel void InnerYCbCrBiPlanarToRGBA(texture2d<half, access::write> outputTexture [[texture(0)]],
                                     texture2d<half, access::read> lumaTexture [[texture(1)]],
                                     texture2d<half, access::read> chromaTexture [[texture(2)]],
                                     constant float3x3 &conversionMatrix [[buffer(0)]],
                                     constant float3 &conversionOffset [[buffer(1)]],
                                     uint2 grid [[thread_position_in_grid]]) {
    if (grid.x >= outputTexture.get_width() || grid.y >= outputTexture.get_height()) {
        return;
    }
    uint2 lumaCoordinate = InnerYCbCrScaleCoordinate(grid, lumaTexture, outputTexture);
    uint2 chromaCoordinate = InnerYCbCrScaleCoordinate(grid, chromaTexture, outputTexture);
    half y = lumaTexture.read(lumaCoordinate).r;
    half2 uv = chromaTexture.read(chromaCoordinate).rg;
    outputTexture.write(InnerYCbCrConvertToRGBA(conversionMatrix, conversionOffset, y, uv.x, uv.y), grid);
}

kernel void InnerYCbCrTriPlanarToRGBA(texture2d<half, access::write> outputTexture [[texture(0)]],
                                      texture2d<half, access::read> lumaTexture [[texture(1)]],
                                      texture2d<half, access::read> chromaUTexture [[texture(2)]],
                                      texture2d<half, access::read> chromaVTexture [[texture(3)]],
                                      constant float3x3 &conversionMatrix [[buffer(0)]],
                                      constant float3 &conversionOffset [[buffer(1)]],
                                      uint2 grid [[thread_position_in_grid]]) {
    if (grid.x >= outputTexture.get_width() || grid.y >= outputTexture.get_height()) {
        return;
    }
    uint2 lumaCoordinate = InnerYCbCrScaleCoordinate(grid, lumaTexture, outputTexture);
    uint2 uCoordinate = InnerYCbCrScaleCoordinate(grid, chromaUTexture, outputTexture);
    uint2 vCoordinate = InnerYCbCrScaleCoordinate(grid, chromaVTexture, outputTexture);
    half y = lumaTexture.read(lumaCoordinate).r;
    half u = chromaUTexture.read(uCoordinate).r;
    half v = chromaVTexture.read(vCoordinate).r;
    outputTexture.write(InnerYCbCrConvertToRGBA(conversionMatrix, conversionOffset, y, u, v), grid);
}

// 相同尺寸保持整数读取；不同画布统一映射像素中心，辅助数据使用同一坐标。
static inline half4 transitionRead(texture2d<half, access::read> texture, uint2 gid, uint2 canvas) {
    const int2 size = int2(texture.get_width(), texture.get_height());
    if (all(uint2(size) == canvas)) return texture.read(min(gid, uint2(size - 1)));
    const float2 point = (float2(gid) + 0.5f) / float2(canvas) * float2(size) - 0.5f;
    const int2 base = int2(floor(point));
    const float2 fraction = fract(point);
    const float4 a = float4(texture.read(uint2(clamp(base, int2(0), size - 1))));
    const float4 b = float4(texture.read(uint2(clamp(base + int2(1, 0), int2(0), size - 1))));
    const float4 c = float4(texture.read(uint2(clamp(base + int2(0, 1), int2(0), size - 1))));
    const float4 d = float4(texture.read(uint2(clamp(base + int2(1, 1), int2(0), size - 1))));
    return half4(mix(mix(a, b, fraction.x), mix(c, d, fraction.x), fraction.y));
}

kernel void InnerDissolveTransition(texture2d<half, access::write> outputTexture [[texture(0)]],
                                    texture2d<half, access::read> fromTexture [[texture(1)]],
                                    texture2d<half, access::read> toTexture [[texture(2)]],
                                    constant float *progressPointer [[buffer(0)]],
                                    uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= outputTexture.get_width() || gid.y >= outputTexture.get_height()) {
        return;
    }
    const half progress = half(clamp(*progressPointer, 0.0f, 1.0f));
    const half4 from = transitionRead(fromTexture, gid, uint2(outputTexture.get_width(), outputTexture.get_height()));
    const half4 to = transitionRead(toTexture, gid, uint2(outputTexture.get_width(), outputTexture.get_height()));
    outputTexture.write(mix(from, to, progress), gid);
}

kernel void InnerDirectionalWipeTransition(texture2d<half, access::write> outputTexture [[texture(0)]],
                                           texture2d<half, access::read> fromTexture [[texture(1)]],
                                           texture2d<half, access::read> toTexture [[texture(2)]],
                                           constant float *progressPointer [[buffer(0)]],
                                           constant float *anglePointer [[buffer(1)]],
                                           constant float *softnessPointer [[buffer(2)]],
                                           uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= outputTexture.get_width() || gid.y >= outputTexture.get_height()) {
        return;
    }
    const float progressValue = clamp(*progressPointer, 0.0f, 1.0f);
    const float2 uv = float2(float(gid.x) / max(float(outputTexture.get_width() - 1), 1.0f),
                           float(gid.y) / max(float(outputTexture.get_height() - 1), 1.0f));
    const float2 direction = normalize(float2(cos(*anglePointer), sin(*anglePointer)));
    const float projection = dot(uv - 0.5h, direction);
    const float softness = max(*softnessPointer, 0.0001f);
    const float progress = progressValue;
    const float halfRange = (abs(direction.x) + abs(direction.y)) * 0.5h;
    const float boundary = mix(halfRange + softness, -halfRange - softness, progress);
    const float mixFactor = smoothstep(boundary - softness, boundary + softness, projection);
    const half4 from = transitionRead(fromTexture, gid, uint2(outputTexture.get_width(), outputTexture.get_height()));
    const half4 to = transitionRead(toTexture, gid, uint2(outputTexture.get_width(), outputTexture.get_height()));
    outputTexture.write(mix(from, to, half(mixFactor)), gid);
}

kernel void InnerLumaWipeTransition(texture2d<half, access::write> outputTexture [[texture(0)]],
                                    texture2d<half, access::read> fromTexture [[texture(1)]],
                                    texture2d<half, access::read> toTexture [[texture(2)]],
                                    texture2d<half, access::read> lumaTexture [[texture(3)]],
                                    constant float *progressPointer [[buffer(0)]],
                                    constant float *softnessPointer [[buffer(1)]],
                                    uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= outputTexture.get_width() || gid.y >= outputTexture.get_height()) {
        return;
    }
    const float progressValue = clamp(*progressPointer, 0.0f, 1.0f);
    const half4 lumaSample = transitionRead(lumaTexture, gid, uint2(outputTexture.get_width(), outputTexture.get_height()));
    const float luma = dot(float3(lumaSample.rgb), float3(0.299f, 0.587f, 0.114f));
    const float softness = max(*softnessPointer, 0.0001f);
    const float progress = progressValue;
    const float boundary = mix(1.0h + softness, -softness, progress);
    const float mixFactor = smoothstep(boundary - softness, boundary + softness, luma);
    const half4 from = transitionRead(fromTexture, gid, uint2(outputTexture.get_width(), outputTexture.get_height()));
    const half4 to = transitionRead(toTexture, gid, uint2(outputTexture.get_width(), outputTexture.get_height()));
    outputTexture.write(mix(from, to, half(mixFactor)), gid);
}

kernel void InnerDisplacementTransition(texture2d<half, access::write> outputTexture [[texture(0)]],
                                        texture2d<half, access::read> fromTexture [[texture(1)]],
                                        texture2d<half, access::read> toTexture [[texture(2)]],
                                        texture2d<half, access::read> displacementTexture [[texture(3)]],
                                        constant float *progressPointer [[buffer(0)]],
                                        constant float *scalePointer [[buffer(1)]],
                                        uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= outputTexture.get_width() || gid.y >= outputTexture.get_height()) {
        return;
    }
    const float progressValue = clamp(*progressPointer, 0.0f, 1.0f);
    if (progressValue <= 0.0f) {
        outputTexture.write(transitionRead(fromTexture, gid, uint2(outputTexture.get_width(), outputTexture.get_height())), gid);
        return;
    }
    if (progressValue >= 1.0f) {
        outputTexture.write(transitionRead(toTexture, gid, uint2(outputTexture.get_width(), outputTexture.get_height())), gid);
        return;
    }
    const half4 displacementSample = transitionRead(displacementTexture, gid, uint2(outputTexture.get_width(), outputTexture.get_height()));
    const half progress = half(progressValue);
    const float2 size = float2(outputTexture.get_width(), outputTexture.get_height());
    const float2 offset = clamp((float2(displacementSample.rg) - 0.5f) * *scalePointer * (1.0f - progressValue) * size, -size, size);
    const int2 displaced = int2(clamp(int(gid.x) + int(offset.x), 0, int(outputTexture.get_width() - 1)),
                                clamp(int(gid.y) + int(offset.y), 0, int(outputTexture.get_height() - 1)));
    const half4 from = transitionRead(fromTexture, uint2(displaced), uint2(outputTexture.get_width(), outputTexture.get_height()));
    const half4 to = transitionRead(toTexture, gid, uint2(outputTexture.get_width(), outputTexture.get_height()));
    outputTexture.write(mix(from, to, progress), gid);
}

static inline half4 innerPageCurlSample(texture2d<half, access::sample> fromTexture,
                                        texture2d<half, access::sample> toTexture,
                                        texture2d<half, access::sample> backsideTexture,
                                        bool hasBackside,
                                        float2 uv,
                                        float progress,
                                        float2 direction,
                                        float radius,
                                        float shadowStrength,
                                        float shadowRadius) {
    constexpr sampler transitionSampler(coord::normalized, address::clamp_to_edge, filter::linear);

    if (progress <= 0.0f) {
        return fromTexture.sample(transitionSampler, uv);
    }
    if (progress >= 1.0f) {
        return toTexture.sample(transitionSampler, uv);
    }

    const float2 perpendicular = float2(-direction.y, direction.x);
    const float projection = dot(uv - 0.5f, direction);
    const float projectionExtent = 0.5f * (abs(direction.x) + abs(direction.y));
    const float safeRadius = clamp(radius, 0.001f, 0.5f);
    const float curlStart = mix(projectionExtent, -projectionExtent - 2.0f * safeRadius, progress);
    const float curlEnd = curlStart + 2.0f * safeRadius;

    if (projection <= curlStart) {
        return fromTexture.sample(transitionSampler, uv);
    }

    half4 target = toTexture.sample(transitionSampler, uv);
    if (projection >= curlEnd) {
        const float distanceFromCurl = projection - curlEnd;
        const float shadow = clamp(shadowStrength, 0.0f, 1.0f)
            * exp(-distanceFromCurl / max(shadowRadius, 0.001f));
        target.rgb *= half(1.0f - 0.55f * shadow);
        return target;
    }

    const float curlProgress = clamp((projection - curlStart) / (2.0f * safeRadius), 0.0f, 1.0f);
    const float curvature = sin(curlProgress * M_PI_F);
    const float sourceProjection = curlStart - 2.0f * safeRadius * curlProgress;
    const float2 backsideUV = uv
        + direction * (sourceProjection - projection)
        + perpendicular * (curvature * safeRadius * 0.08f);
    half4 folded = hasBackside
        ? backsideTexture.sample(transitionSampler, backsideUV)
        : fromTexture.sample(transitionSampler, backsideUV);

    const half curveLight = half(0.72f + 0.28f * curvature);
    folded.rgb *= half3(1.0h, 0.97h, 0.92h) * curveLight;

    const half underFoldShadow = half(1.0f - clamp(shadowStrength, 0.0f, 1.0f)
        * (0.12f + 0.20f * (1.0f - curvature)));
    target.rgb *= underFoldShadow;
    return half4(folded.rgb + target.rgb * (1.0h - folded.a),
                 folded.a + target.a * (1.0h - folded.a));
}

kernel void InnerPageCurlTransition(texture2d<half, access::write> outputTexture [[texture(0)]],
                                    texture2d<half, access::sample> fromTexture [[texture(1)]],
                                    texture2d<half, access::sample> toTexture [[texture(2)]],
                                    constant float *progressPointer [[buffer(0)]],
                                    constant float *directionXPointer [[buffer(1)]],
                                    constant float *directionYPointer [[buffer(2)]],
                                    constant float *radiusPointer [[buffer(3)]],
                                    constant float *shadowStrengthPointer [[buffer(4)]],
                                    constant float *shadowRadiusPointer [[buffer(5)]],
                                    uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= outputTexture.get_width() || gid.y >= outputTexture.get_height()) {
        return;
    }
    const float2 size = float2(outputTexture.get_width(), outputTexture.get_height());
    const float2 uv = (float2(gid) + 0.5f) / size;
    outputTexture.write(
        innerPageCurlSample(fromTexture,
                            toTexture,
                            fromTexture,
                            false,
                            uv,
                            clamp(*progressPointer, 0.0f, 1.0f),
                            float2(*directionXPointer, *directionYPointer),
                            *radiusPointer,
                            *shadowStrengthPointer,
                            *shadowRadiusPointer),
        gid
    );
}

kernel void InnerPageCurlBacksideTransition(texture2d<half, access::write> outputTexture [[texture(0)]],
                                            texture2d<half, access::sample> fromTexture [[texture(1)]],
                                            texture2d<half, access::sample> toTexture [[texture(2)]],
                                            texture2d<half, access::sample> backsideTexture [[texture(3)]],
                                            constant float *progressPointer [[buffer(0)]],
                                            constant float *directionXPointer [[buffer(1)]],
                                            constant float *directionYPointer [[buffer(2)]],
                                            constant float *radiusPointer [[buffer(3)]],
                                            constant float *shadowStrengthPointer [[buffer(4)]],
                                            constant float *shadowRadiusPointer [[buffer(5)]],
                                            uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= outputTexture.get_width() || gid.y >= outputTexture.get_height()) {
        return;
    }
    const float2 size = float2(outputTexture.get_width(), outputTexture.get_height());
    const float2 uv = (float2(gid) + 0.5f) / size;
    outputTexture.write(
        innerPageCurlSample(fromTexture,
                            toTexture,
                            backsideTexture,
                            true,
                            uv,
                            clamp(*progressPointer, 0.0f, 1.0f),
                            float2(*directionXPointer, *directionYPointer),
                            *radiusPointer,
                            *shadowStrengthPointer,
                            *shadowRadiusPointer),
        gid
    );
}



kernel void MaskDistanceBinary(texture2d<half, access::write> insideTexture [[texture(0)]],
                               texture2d<half, access::write> outsideTexture [[texture(1)]],
                               texture2d<half, access::read> inputTexture [[texture(2)]],
                               device atomic_uint *flags [[buffer(1)]],
                               constant float &threshold [[buffer(0)]], uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= inputTexture.get_width() || gid.y >= inputTexture.get_height()) return;
    const half value = inputTexture.read(gid).r >= half(threshold) ? 1.0h : 0.0h;
    atomic_fetch_or_explicit(&flags[value > 0.5h ? 0 : 1], 1u, memory_order_relaxed);
    insideTexture.write(half4(value), gid); outsideTexture.write(half4(1.0h - value), gid);
}

kernel void MaskDistanceUnsignedCombine(texture2d<half, access::write> outputTexture [[texture(0)]],
                                        texture2d<half, access::read> insideDistance [[texture(1)]],
                                        texture2d<half, access::read> outsideDistance [[texture(2)]],
                                        texture2d<half, access::read> insideTexture [[texture(3)]],
                                        constant float &maxDistance [[buffer(0)]], device atomic_uint *flags [[buffer(1)]], uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= outputTexture.get_width() || gid.y >= outputTexture.get_height()) return;
    const float limit = max(maxDistance, 1.0f);
    const bool hasInside = atomic_load_explicit(&flags[0], memory_order_relaxed) != 0u;
    const bool hasOutside = atomic_load_explicit(&flags[1], memory_order_relaxed) != 0u;
    if (!hasInside || !hasOutside) {
        outputTexture.write(half4(1.0h, 1.0h, 1.0h, 1.0h), gid);
        return;
    }
    // MPS 返回到最近非零像素的距离：inside 像素应读取 outside 的距离场。
    const float distance = insideTexture.read(gid).r >= 0.5h ? float(outsideDistance.read(gid).r) : float(insideDistance.read(gid).r);
    const float value = clamp(distance / limit, 0.0f, 1.0f);
    outputTexture.write(half4(half(value), half(value), half(value), 1.0h), gid);
}

kernel void MaskDistanceSignedCombineMPS(texture2d<half, access::write> outputTexture [[texture(0)]],
                                         texture2d<half, access::read> insideDistance [[texture(1)]],
                                         texture2d<half, access::read> outsideDistance [[texture(2)]],
                                         constant float &maxDistance [[buffer(0)]], device atomic_uint *flags [[buffer(1)]], uint2 gid [[thread_position_in_grid]]) {
    if (gid.x >= outputTexture.get_width() || gid.y >= outputTexture.get_height()) return;
    const float limit = max(maxDistance, 1.0f);
    const bool hasInside = atomic_load_explicit(&flags[0], memory_order_relaxed) != 0u;
    const bool hasOutside = atomic_load_explicit(&flags[1], memory_order_relaxed) != 0u;
    if (!hasInside) { outputTexture.write(half4(1.0h), gid); return; }
    if (!hasOutside) { outputTexture.write(half4(0.0h), gid); return; }
    const float insideDistanceValue = float(insideDistance.read(gid).r);
    const float outsideDistanceValue = float(outsideDistance.read(gid).r);
    // 空/满 mask 会出现无穷距离，避免 inf - inf 产生 NaN。
    const float signedDistance = isfinite(insideDistanceValue) && isfinite(outsideDistanceValue)
        ? insideDistanceValue - outsideDistanceValue
        : (isfinite(insideDistanceValue) ? -limit : (isfinite(outsideDistanceValue) ? limit : 0.0f));
    const float value = clamp(signedDistance / (2.0f * limit) + 0.5f, 0.0f, 1.0f);
    outputTexture.write(half4(half(value)), gid);
}

// 缩小输入时直接在输出网格解码；四个源像素分别夹紧并量化为half后再插值，保持原有顺序。
static inline half4 InnerYCbCrGeometryPixel(int2 position,
    texture2d<half, access::read> y, texture2d<half, access::read> uv,
    texture2d<half, access::read> v, bool biPlanar, float3x3 matrix, float3 offset) {
    const uint2 p = uint2(clamp(position, int2(0), int2(y.get_width() - 1, y.get_height() - 1)));
    const uint2 uPoint = uint2(p.x * uv.get_width() / y.get_width(), p.y * uv.get_height() / y.get_height());
    const half2 u = uv.read(uPoint).rg;
    const uint2 vPoint = uint2(p.x * v.get_width() / y.get_width(), p.y * v.get_height() / y.get_height());
    return InnerYCbCrConvertToRGBA(matrix, offset, y.read(p).r, u.x, biPlanar ? u.y : v.read(vPoint).r);
}

static inline half4 InnerYCbCrGeometrySample(float2 uvPoint,
    texture2d<half, access::read> y, texture2d<half, access::read> uv,
    texture2d<half, access::read> v, bool biPlanar, float3x3 matrix, float3 offset) {
    const float2 point = uvPoint * float2(y.get_width(), y.get_height()) - 0.5f;
    const int2 base = int2(floor(point));
    const float2 weight = fract(point);
    const half4 a = InnerYCbCrGeometryPixel(base, y, uv, v, biPlanar, matrix, offset);
    const half4 b = InnerYCbCrGeometryPixel(base + int2(1, 0), y, uv, v, biPlanar, matrix, offset);
    const half4 c = InnerYCbCrGeometryPixel(base + int2(0, 1), y, uv, v, biPlanar, matrix, offset);
    const half4 d = InnerYCbCrGeometryPixel(base + int2(1, 1), y, uv, v, biPlanar, matrix, offset);
    return half4(mix(mix(float4(a), float4(b), weight.x), mix(float4(c), float4(d), weight.x), weight.y));
}

static inline bool InnerYCbCrGeometryUV(uint2 p, uint2 size, float4 source, float4 destination,
    float2 flips, float4 rowX, float4 rowY, thread float2 &point) {
    const float2 uv = (float2(p) + 0.5f) / float2(size);
    float2 local = (uv - destination.xy) / destination.zw;
    if (any(local < 0) || any(local > 1)) return false;
    local = select(local, 1 - local, flips > 0.5f);
    const float3 sampled = float3(source.xy + local * source.zw, 1);
    point = float2(dot(rowX.xyz, sampled), dot(rowY.xyz, sampled));
    return all(point >= 0) && all(point <= 1);
}

kernel void InnerYCbCrBiPlanarToRGBAGeometry(texture2d<half, access::write> output [[texture(0)]],
    texture2d<half, access::read> y [[texture(1)]], texture2d<half, access::read> uv [[texture(2)]],
    constant float3x3 &matrix [[buffer(0)]], constant float3 &offset [[buffer(1)]],
    constant float4 &source [[buffer(2)]], constant float4 &destination [[buffer(3)]],
    constant float2 &flips [[buffer(4)]], constant float4 &background [[buffer(5)]],
    constant float4 &rowX [[buffer(6)]], constant float4 &rowY [[buffer(7)]], uint2 p [[thread_position_in_grid]]) {
    if (p.x >= output.get_width() || p.y >= output.get_height()) return;
    float2 point;
    const bool valid = InnerYCbCrGeometryUV(p, uint2(output.get_width(), output.get_height()), source, destination, flips, rowX, rowY, point);
    output.write(valid ? InnerYCbCrGeometrySample(point, y, uv, uv, true, matrix, offset) : half4(background), p);
}

kernel void InnerYCbCrTriPlanarToRGBAGeometry(texture2d<half, access::write> output [[texture(0)]],
    texture2d<half, access::read> y [[texture(1)]], texture2d<half, access::read> u [[texture(2)]], texture2d<half, access::read> v [[texture(3)]],
    constant float3x3 &matrix [[buffer(0)]], constant float3 &offset [[buffer(1)]],
    constant float4 &source [[buffer(2)]], constant float4 &destination [[buffer(3)]],
    constant float2 &flips [[buffer(4)]], constant float4 &background [[buffer(5)]],
    constant float4 &rowX [[buffer(6)]], constant float4 &rowY [[buffer(7)]], uint2 p [[thread_position_in_grid]]) {
    if (p.x >= output.get_width() || p.y >= output.get_height()) return;
    float2 point;
    const bool valid = InnerYCbCrGeometryUV(p, uint2(output.get_width(), output.get_height()), source, destination, flips, rowX, rowY, point);
    output.write(valid ? InnerYCbCrGeometrySample(point, y, u, v, false, matrix, offset) : half4(background), p);
}
