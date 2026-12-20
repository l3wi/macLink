#include <metal_stdlib>
using namespace metal;

struct TileCoord { uint tx, ty; };
struct QuantParams { float reciprocals[20]; };
struct TileResult { short coeff[3][64]; uchar trailingZeros[3]; };
static_assert(sizeof(TileResult) == 388, "TileResult layout");
constant uchar bandOf[64] = {
    0, 1, 2, 3,
    4, 4, 4, 4, 5, 5, 5, 5, 6, 6, 6, 6,
    7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7,
    8, 8, 8, 8, 8, 8, 8, 8, 8, 8, 8, 8, 8, 8, 8, 8,
    9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9
};

inline short3 rct(texture2d<float, access::read> input, uint2 position) {
    // A BGRA8Unorm texture returns logical RGBA components, not byte order.
    int3 rgb = int3(round(input.read(position).rgb * 255.0f));
    return short3((rgb.r + 2 * rgb.g + rgb.b) >> 2, rgb.b - rgb.g, rgb.r - rgb.g);
}

// Subband layout: band 1 = HL (horizontal: left - right), band 2 = LH (vertical: top - bottom), band 3 = HH.
struct Wavelet { short3 ll, hl, lh, hh; };

inline Wavelet haar(short3 a, short3 b, short3 c, short3 d) {
    short3 leftLow = a + c, rightLow = b + d;
    short3 leftHigh = a - c, rightHigh = b - d;
    return { leftLow + rightLow, leftLow - rightLow, leftHigh + rightHigh, leftHigh - rightHigh };
}

inline void writeCoeff(device TileResult& result, constant QuantParams& params,
                       thread uint3& last, uint index, short3 values) {
    uint band = bandOf[index];
    for (uint plane = 0; plane < 3; ++plane) {
        float invQ = params.reciprocals[band + (plane == 0 ? 0 : 10)];
        // Bias the reciprocal up by one ULP so exact halves never round down.
        // For 16-bit magnitudes the error is < 0.02/Q, while a non-tie is
        // at least 0.5/Q from a rounding boundary.
        invQ = as_type<float>(as_type<uint>(invQ) + 1u);
        int c = values[plane];
        int magnitude = int(float(abs(c)) * invQ + 0.5f);
        result.coeff[plane][index] = short(c < 0 ? -magnitude : magnitude);
        if (magnitude != 0) last[plane] = max(last[plane], index);
    }
}

inline void writeDetail(device TileResult& result, constant QuantParams& params,
                        thread uint3& last, uint bandSize, uint i, Wavelet w) {
    writeCoeff(result, params, last, bandSize + i, w.hl);
    writeCoeff(result, params, last, 2 * bandSize + i, w.lh);
    writeCoeff(result, params, last, 3 * bandSize + i, w.hh);
}

kernel void codec4_haar_quantize(texture2d<float, access::read> input [[texture(0)]],
                                 device const TileCoord* coords [[buffer(0)]],
                                 constant QuantParams& params [[buffer(1)]],
                                 device TileResult* results [[buffer(2)]],
                                 constant uint2& edge [[buffer(3)]],
                                 uint tile [[thread_position_in_grid]]) {
    uint2 origin = uint2(coords[tile].tx, coords[tile].ty) * 8;
    device TileResult& result = results[tile];
    uint3 last = uint3(0);
    short3 ll1[16];
    for (uint y = 0; y < 4; ++y) {
        for (uint x = 0; x < 4; ++x) {
            uint2 p = origin + 2 * uint2(x, y);
            // Repeat edge pixels in a partial tile without staging a padded image.
            Wavelet w = haar(rct(input, min(p, edge)),
                             rct(input, min(p + uint2(1, 0), edge)),
                             rct(input, min(p + uint2(0, 1), edge)),
                             rct(input, min(p + uint2(1, 1), edge)));
            uint i = y * 4 + x;
            ll1[i] = w.ll;
            uint l1Idx = ((x >> 1) & 1u) | ((y >> 1) << 1) | ((x & 1u) << 2) | ((y & 1u) << 3);
            writeDetail(result, params, last, 16, l1Idx, w);
        }
    }

    short3 ll2[4];
    for (uint y = 0; y < 2; ++y) {
        for (uint x = 0; x < 2; ++x) {
            uint p = y * 8 + x * 2;
            Wavelet w = haar(ll1[p], ll1[p + 1], ll1[p + 4], ll1[p + 5]);
            uint i = y * 2 + x;
            ll2[i] = w.ll;
            writeDetail(result, params, last, 4, i, w);
        }
    }

    Wavelet w = haar(ll2[0], ll2[1], ll2[2], ll2[3]);
    writeDetail(result, params, last, 1, 0, w);
    writeCoeff(result, params, last, 0, w.ll);
    for (uint p = 0; p < 3; ++p) result.trailingZeros[p] = uchar(63 - last[p]);
}
