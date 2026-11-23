//
//  C7Canny.metal
//  Harbeth
//
//  Created by Condy on 2026/2/7.
//

#include <metal_stdlib>
using namespace metal;

// 将边缘结果统一为灰度 RGB 和不透明 alpha。
kernel void C7CannyFinal(texture2d<half, access::write> outputTexture [[texture(0)]],
                         texture2d<half, access::read> inputTexture [[texture(1)]],
                         texture2d<half, access::read> edges [[texture(2)]],
                         uint2 grid [[thread_position_in_grid]]) {
    if (grid.x >= inputTexture.get_width() || grid.y >= inputTexture.get_height()) return;
    half value = edges.read(grid).r;
    outputTexture.write(half4(value, value, value, 1.0h), grid);
}

// 各阶段用独立 encoder，避免依赖 Apple2 缺失的间接派发与 compute memory barrier。
constexpr sampler cannySampler(coord::pixel, address::clamp_to_edge, filter::nearest);

kernel void CannyHorizontalBlur(texture2d<float, access::sample> source [[texture(0)]],
                                texture2d<float, access::write> output [[texture(1)]],
                                constant float *weights [[buffer(0)]],
                                constant uint &tapCount [[buffer(1)]],
                                constant float4 &transform [[buffer(2)]],
                                uint2 grid [[thread_position_in_grid]]) {
    if (grid.x >= output.get_width() || grid.y >= output.get_height()) return;
    float2 center = float2(grid) + 0.5f;
    float value = weights[0] * dot(source.sample(cannySampler, center).rgb, transform.xyz);
    for (uint tap = 1; tap < tapCount; ++tap) {
        float2 offset = float2(tap, 0);
        float3 pair = source.sample(cannySampler, center - offset).rgb
                    + source.sample(cannySampler, center + offset).rgb;
        value += weights[tap] * dot(pair, transform.xyz);
    }
    output.write(float4(value), grid);
}

kernel void CannyVerticalBlur(texture2d<float, access::read> source [[texture(0)]],
                              texture2d<float, access::write> output [[texture(1)]],
                              constant float *weights [[buffer(0)]],
                              constant uint &tapCount [[buffer(1)]],
                              uint2 grid [[thread_position_in_grid]]) {
    uint width = output.get_width();
    uint height = output.get_height();
    if (grid.x >= width || grid.y >= height) return;
    float value = weights[0] * source.read(grid).r;
    for (uint tap = 1; tap < tapCount; ++tap) {
        uint up = grid.y - min(grid.y, tap);
        uint down = grid.y + min(height - 1 - grid.y, tap);
        value += weights[tap] * (source.read(uint2(grid.x, up)).r + source.read(uint2(grid.x, down)).r);
    }
    output.write(float4(value), grid);
}

static float2 cannySobel(texture2d<float, access::read> image, int2 point, int2 limit) {
    int2 low = max(point - 1, int2(0));
    int2 high = min(point + 1, limit);
    float tl = image.read(uint2(low.x, low.y)).r;
    float tr = image.read(uint2(high.x, low.y)).r;
    float bl = image.read(uint2(low.x, high.y)).r;
    float br = image.read(uint2(high.x, high.y)).r;
    float dx = (tr - tl) + (br - bl)
             + 2.0f * (image.read(uint2(high.x, point.y)).r - image.read(uint2(low.x, point.y)).r);
    float dy = (bl - tl) + (br - tr)
             + 2.0f * (image.read(uint2(point.x, high.y)).r - image.read(uint2(point.x, low.y)).r);
    return float2(dx, dy) * 0.25f;
}

// 低 30 位是父节点索引。高位分别保存像素的强边标记和分量内的强边标记。
constant uint cannyParentMask = 0x3fffffffu;
constant uint cannyPixelStrong = 0x80000000u;
constant uint cannyComponentStrong = 0x40000000u;

kernel void CannyClassifyEdges(texture2d<float, access::read> image [[texture(0)]],
                               device atomic_uint *parents [[buffer(0)]],
                               constant float2 &thresholds [[buffer(1)]],
                               uint2 grid [[thread_position_in_grid]]) {
    uint2 size = uint2(image.get_width(), image.get_height());
    if (any(grid >= size)) return;

    int2 point = int2(grid);
    int2 limit = int2(size) - 1;
    float2 gradient = cannySobel(image, point, limit);
    float strength = length(gradient);
    uint index = grid.y * size.x + grid.x;
    uint value = cannyParentMask;
    if (strength > 0.0f && strength >= thresholds.x) {
        float2 direction = abs(gradient);
        int2 offset = int2(1, gradient.x * gradient.y < 0.0f ? -1 : 1);
        if (direction.y < direction.x * 0.41421356f) {
            offset = int2(1, 0);
        } else if (direction.x < direction.y * 0.41421356f) {
            offset = int2(0, 1);
        }
        float back = length(cannySobel(image, clamp(point - offset, int2(0), limit), limit));
        float front = length(cannySobel(image, clamp(point + offset, int2(0), limit), limit));
        if (strength > back && strength >= front) {
            value = index | (strength >= thresholds.y ? cannyPixelStrong : 0u);
        }
    }
    atomic_store_explicit(parents + index, value, memory_order_relaxed);
}

static uint cannyRoot(device atomic_uint *parents, uint index) {
    uint value = atomic_load_explicit(parents + index, memory_order_relaxed);
    uint next = value & cannyParentMask;
    while (next != index) {
        uint parentValue = atomic_load_explicit(parents + next, memory_order_relaxed);
        uint grandparent = parentValue & cannyParentMask;
        if (grandparent != next) {
            atomic_compare_exchange_weak_explicit(parents + index, &value, (value & ~cannyParentMask) | grandparent,
                                                  memory_order_relaxed, memory_order_relaxed);
        }
        index = next;
        value = parentValue;
        next = grandparent;
    }
    return index;
}

static void cannyJoin(device atomic_uint *parents, uint left, uint right) {
    uint rightValue = atomic_load_explicit(parents + right, memory_order_relaxed);
    if ((rightValue & cannyParentMask) == cannyParentMask) return;

    while (true) {
        uint first = cannyRoot(parents, left);
        uint second = cannyRoot(parents, right);
        if (first == second) return;
        uint higher = max(first, second);
        uint lower = min(first, second);
        uint old = atomic_load_explicit(parents + higher, memory_order_relaxed);
        // 只把仍是根的高索引连到低索引，保证并发合并时不会产生环。
        if ((old & cannyParentMask) == higher &&
            atomic_compare_exchange_weak_explicit(parents + higher, &old, (old & ~cannyParentMask) | lower,
                                                  memory_order_relaxed, memory_order_relaxed)) return;
    }
}

kernel void CannyJoinEdges(device atomic_uint *parents [[buffer(0)]],
                           constant uint2 &size [[buffer(1)]],
                           uint2 grid [[thread_position_in_grid]]) {
    if (any(grid >= size)) return;
    uint index = grid.y * size.x + grid.x;
    uint value = atomic_load_explicit(parents + index, memory_order_relaxed);
    if (value == cannyParentMask) return;
    if (grid.x > 0) cannyJoin(parents, index, index - 1);
    if (grid.y == 0) return;
    uint above = index - size.x;
    cannyJoin(parents, index, above);
    if (grid.x > 0) cannyJoin(parents, index, above - 1);
    if (grid.x + 1 < size.x) cannyJoin(parents, index, above + 1);
}

kernel void CannyMarkStrongComponents(device atomic_uint *parents [[buffer(0)]],
                                      constant uint2 &size [[buffer(1)]],
                                      uint2 grid [[thread_position_in_grid]]) {
    if (any(grid >= size)) return;
    uint index = grid.y * size.x + grid.x;
    uint value = atomic_load_explicit(parents + index, memory_order_relaxed);
    if ((value & cannyPixelStrong) == 0) return;
    uint root = cannyRoot(parents, index);
    atomic_fetch_or_explicit(parents + root, cannyComponentStrong, memory_order_relaxed);
}

kernel void CannyWriteEdges(texture2d<float, access::write> output [[texture(0)]],
                            device atomic_uint *parents [[buffer(0)]],
                            uint2 grid [[thread_position_in_grid]]) {
    uint2 size = uint2(output.get_width(), output.get_height());
    if (any(grid >= size)) return;
    uint index = grid.y * size.x + grid.x;
    uint value = atomic_load_explicit(parents + index, memory_order_relaxed);
    float edge = 0.0f;
    if (value != cannyParentMask) {
        uint root = cannyRoot(parents, index);
        uint rootValue = atomic_load_explicit(parents + root, memory_order_relaxed);
        edge = (rootValue & cannyComponentStrong) != 0 ? 1.0f : 0.0f;
    }
    output.write(float4(edge, edge, edge, 1.0f), grid);
}
