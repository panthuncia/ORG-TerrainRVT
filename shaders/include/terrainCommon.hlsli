#ifndef TERRAIN_COMMON_HLSLI
#define TERRAIN_COMMON_HLSLI

// The layered terrain material: region weights, stochastic tiling, height blending, parallax and glint, evaluated directly
// (the RVT's bake and its page-miss fallback) or read from the RVT (README.md). Consumers include TerrainShaders/include/terrain.hlsli.

#include "TerrainShaders/include/terrainRvtCommon.hlsli"
#include "TerrainShaders/include/terrainParallax.hlsli"

static const float TERRAIN_CELL_SIZE = 4096.0f;
static const float TERRAIN_QUADRANT_SIZE = 2048.0f;
static const float TERRAIN_DEFAULT_STOCHASTIC_SCALE = 3.4641016f;
static const float TERRAIN_PARALLAX_MIN_LAYER_WEIGHT = 0.02f;
static const float TERRAIN_PARALLAX_MIN_FADE = 0.01f;

// What a terrain evaluation produces: material parameters (never lit colour; the host shades them) and debug state.
struct TerrainSurface
{
    float3 albedo;
    float3 normalWS;
    float3 emissive;
    float metallic;
    float dielectricF0;           // F0 = lerp(dielectricF0, albedo, metallic); TERRAIN_DEFAULT_DIELECTRIC_F0 where nothing sets it
    float roughness;
    float opacity;
    float ambientOcclusion;
    uint parallaxApplied;
    // The dominant glint layer's glint (TerrainLayerInfo's glint fields) and the UV its
    // lattice lies in: that layer's UV, terrain XY times its uvScale, with its screen-space gradients.
    uint glintEnabled;
    float glintDensity;
    float glintMicroRoughness;
    float glintFilterWidth;
    float2 glintUv;
    float2 glintDUVdx;
    float2 glintDUVdy;
    float geometricHeightDebug;   // the blended layer height (with TerrainFrameConstants::debugGeometricHeight on an RVT hit)
    // The RVT lookup's debug state (BasicRenderer's OUTPUT_TERRAIN_RVT_* views).
    uint rvtDebugFlags;           // 0x1: the RVT missed; 0x3: it hit
    uint rvtRequestedMip;
    uint rvtResidentMip;
    uint rvtPageTableIndex;
    uint rvtPhysicalPageIndex;
    uint rvtAtlasPoolIndex;
    uint rvtOwnerPageTableIndex;
    uint rvtFallbackReason;       // TERRAIN_RVT_FALLBACK_*
    uint2 rvtPageCoord;
    float2 rvtPageUv;
    float3 rvtAtlasUv;
    float2 rvtPhysicalTileUv;
    float3 rvtSampleAlbedo;
    float3 rvtSampleAlbedoPoint;
    float3 rvtSampleNormal;
    float3 rvtSampleMaterial;
    float rvtHeightScale;
    float2 rvtLocal;
    uint rvtTerrainClipCount;
    TerrainHostFeedback hostFeedback; // what the host's texture sampling accumulates (terrain.textures)
};

float TerrainDynamicSwizzle(float4 value, uint channel)
{
    if (channel == 0u) return value.x;
    if (channel == 1u) return value.y;
    if (channel == 2u) return value.z;
    if (channel == 3u) return value.w;
    if (channel == 4u) return sqrt(saturate(1.0f - value.x * value.x - value.y * value.y));
    return 1.0f;
}

float3 TerrainDecodeNormal(float4 encoded, uint3 channels)
{
    float3 n;
    n.x = TerrainDynamicSwizzle(encoded, channels.x) * 2.0f - 1.0f;
    n.y = TerrainDynamicSwizzle(encoded, channels.y) * 2.0f - 1.0f;
    n.z = channels.z == 4u
        ? sqrt(saturate(1.0f - n.x * n.x - n.y * n.y))
        : TerrainDynamicSwizzle(encoded, channels.z) * 2.0f - 1.0f;
    return normalize(n);
}

uint TerrainHash(uint2 v)
{
    v = v * 1664525u + 1013904223u;
    v.x += v.y * 1664525u;
    v.y += v.x * 1013904223u;
    v ^= (v >> 16u);
    v *= 2246822519u;
    v ^= (v >> 13u);
    return v.x ^ v.y;
}

float2 TerrainHash2(int2 p)
{
    uint h0 = TerrainHash(asuint(p));
    uint h1 = TerrainHash(asuint(p + int2(37, 119)));
    return float2(h0 & 0x00ffffffu, h1 & 0x00ffffffu) * (1.0f / 16777216.0f);
}

float TerrainBias(float value, float bias)
{
    value = saturate(value);
    bias = clamp(bias, 0.001f, 0.999f);
    return value / (((1.0f / bias) - 2.0f) * (1.0f - value) + 1.0f);
}

float TerrainGain(float value, float gain)
{
    value = saturate(value);
    gain = saturate(gain);
    if (abs(gain - 0.5f) < 1.0e-4f)
    {
        return value;
    }
    return value < 0.5f
        ? 0.5f * TerrainBias(value * 2.0f, 1.0f - gain)
        : 1.0f - 0.5f * TerrainBias(2.0f - value * 2.0f, 1.0f - gain);
}

float3 TerrainNormalizeWeights(float3 weights)
{
    weights = max(weights, 0.0f.xxx);
    float sumWeights = weights.x + weights.y + weights.z;
    return sumWeights > 1.0e-5f ? weights / sumWeights : float3(1.0f, 0.0f, 0.0f);
}

float TerrainParallaxDistanceFade(float viewDistance, float fadeStart, float fadeEnd)
{
    fadeStart = max(fadeStart, 0.0f);
    fadeEnd = max(fadeEnd, 0.0f);
    if (fadeEnd <= fadeStart)
    {
        return 1.0f;
    }
    return 1.0f - smoothstep(fadeStart, fadeEnd, viewDistance);
}

float3 TerrainShapeStochasticWeights(float3 weights, float blendCurve)
{
    blendCurve = saturate(blendCurve);
    float sharpAmount = saturate((blendCurve - 0.5f) * 2.0f);
    float softAmount = saturate((0.5f - blendCurve) * 2.0f);
    float gamma = lerp(1.0f, 7.0f, sharpAmount);
    gamma = lerp(gamma, 0.5f, softAmount);

    float3 shaped = pow(max(weights, 1.0e-5f.xxx), gamma);
    shaped = TerrainNormalizeWeights(shaped);
    shaped = float3(
        TerrainGain(shaped.x, blendCurve),
        TerrainGain(shaped.y, blendCurve),
        TerrainGain(shaped.z, blendCurve));
    return TerrainNormalizeWeights(shaped);
}

struct TerrainStochasticContext
{
    float3 weights;
    float2 offsets0;
    float2 offsets1;
    float2 offsets2;
    float2 uv;
    float2 duDx;
    float2 duDy;
    float lod;
};

TerrainStochasticContext TerrainBuildStochasticContext(
    float2 uv,
    float2 duDx,
    float2 duDy,
    float stochasticScale,
    float blendCurve,
    float lod)
{
    TerrainStochasticContext ctx;
    ctx.uv = uv;
    ctx.duDx = duDx;
    ctx.duDy = duDy;
    ctx.lod = max(lod, 0.0f);

    float scale = max(stochasticScale, 0.001f);
    float2 grid = uv * scale;
    float2 skewed = float2(grid.x - 0.57735027f * grid.y, 1.15470054f * grid.y);
    int2 baseCell = int2(floor(skewed));
    float2 f = skewed - (float2)baseCell;
    float z = 1.0f - f.x - f.y;

    int2 v0;
    int2 v1;
    int2 v2;
    float3 w;
    if (z > 0.0f)
    {
        v0 = baseCell;
        v1 = baseCell + int2(0, 1);
        v2 = baseCell + int2(1, 0);
        w = float3(z, f.y, f.x);
    }
    else
    {
        v0 = baseCell + int2(1, 1);
        v1 = baseCell + int2(1, 0);
        v2 = baseCell + int2(0, 1);
        w = float3(-z, 1.0f - f.y, 1.0f - f.x);
    }

    ctx.weights = TerrainShapeStochasticWeights(w, blendCurve);
    ctx.offsets0 = TerrainHash2(v0);
    ctx.offsets1 = TerrainHash2(v1);
    ctx.offsets2 = TerrainHash2(v2);
    return ctx;
}

// The LOD against the texture's full mip 0: a streamed image holds only its resident mips, and its size would move the
// estimate (and the stochastic blend that depends on it) whenever residency changes.
float TerrainEstimateTextureLod(Texture2D<float4> lodTexture, uint streamingTextureID, float2 duDx, float2 duDy)
{
    uint textureWidth = 1u;
    uint textureHeight = 1u;
    lodTexture.GetDimensions(textureWidth, textureHeight);
    if (streamingTextureID != 0u)
    {
        const float2 fullSize = TerrainHostTextureFullSize(streamingTextureID, textureWidth, textureHeight);
        textureWidth = (uint)fullSize.x;
        textureHeight = (uint)fullSize.y;
    }
    float2 textureSize = float2(max(textureWidth, 1u), max(textureHeight, 1u));
    float2 dxTexels = duDx * textureSize;
    float2 dyTexels = duDy * textureSize;
    float maxFootprintSq = max(dot(dxTexels, dxTexels), dot(dyTexels, dyTexels));
    return max(0.0f, 0.5f * log2(max(maxFootprintSq, 1.0e-8f)));
}

TerrainStochasticContext TerrainBuildStochasticContext(
    Texture2D<float4> lodTexture,
    SamplerState lodSampler,
    uint lodStreamingTextureID,
    float2 uv,
    float2 duDx,
    float2 duDy,
    float stochasticScale,
    float blendCurve)
{
    return TerrainBuildStochasticContext(
        uv,
        duDx,
        duDy,
        stochasticScale,
        blendCurve,
        TerrainEstimateTextureLod(lodTexture, lodStreamingTextureID, duDx, duDy));
}

float3 TerrainVariancePreservingBlend(float3 a, float3 b, float3 c, float3 weights)
{
    float varianceScale = rsqrt(max(dot(weights, weights), 1.0e-4f));
    return saturate(((a - 0.5f.xxx) * weights.x + (b - 0.5f.xxx) * weights.y + (c - 0.5f.xxx) * weights.z) * varianceScale + 0.5f.xxx);
}

float2 TerrainVariancePreservingBlend2(float2 a, float2 b, float2 c, float3 weights)
{
    float varianceScale = rsqrt(max(dot(weights, weights), 1.0e-4f));
    return saturate(((a - 0.5f.xx) * weights.x + (b - 0.5f.xx) * weights.y + (c - 0.5f.xx) * weights.z) * varianceScale + 0.5f.xx);
}

float TerrainVariancePreservingBlend1(float a, float b, float c, float3 weights)
{
    float varianceScale = rsqrt(max(dot(weights, weights), 1.0e-4f));
    return saturate(((a - 0.5f) * weights.x + (b - 0.5f) * weights.y + (c - 0.5f) * weights.z) * varianceScale + 0.5f);
}

float3 TerrainHeightBlendWeights(float3 stochasticWeights, float3 heights, float blendCurve)
{
    stochasticWeights = TerrainNormalizeWeights(stochasticWeights);
    heights = saturate(heights);

    float contrast = lerp(0.35f, 0.08f, saturate(blendCurve));
    float3 ranked = heights + stochasticWeights;
    float peak = max(ranked.x, max(ranked.y, ranked.z));
    float3 heightMask = saturate((ranked - (peak - contrast)) / max(contrast, 1.0e-4f));

    return TerrainNormalizeWeights(stochasticWeights * max(heightMask, 1.0e-4f.xxx));
}

float TerrainLutY(float lod, float lutHeight)
{
    return saturate((max(lod, 0.0f) + 0.5f) / max(lutHeight, 1.0f));
}

float3 TerrainInverseLut3(Texture2D<float4> lut, SamplerState samplerState, float3 gaussian, float lod, float lutHeight)
{
    float y = TerrainLutY(lod, lutHeight);
    return float3(
        lut.SampleLevel(samplerState, float2(gaussian.r, y), 0.0f).r,
        lut.SampleLevel(samplerState, float2(gaussian.g, y), 0.0f).g,
        lut.SampleLevel(samplerState, float2(gaussian.b, y), 0.0f).b);
}

float2 TerrainInverseLut2(Texture2D<float4> lut, SamplerState samplerState, float2 gaussian, float lod, float lutHeight)
{
    float y = TerrainLutY(lod, lutHeight);
    return float2(
        lut.SampleLevel(samplerState, float2(gaussian.x, y), 0.0f).r,
        lut.SampleLevel(samplerState, float2(gaussian.y, y), 0.0f).g);
}

float TerrainInverseLut1(Texture2D<float4> lut, SamplerState samplerState, float gaussian, float lod, float lutHeight)
{
    float y = TerrainLutY(lod, lutHeight);
    return lut.SampleLevel(samplerState, float2(gaussian, y), 0.0f).r;
}

float3 TerrainSampleStochasticDiffuse(TerrainStochasticLayerInfo stochastic, TerrainStochasticContext ctx, SamplerState textureSampler)
{
    Texture2D<float4> gaussianTex = ResourceDescriptorHeap[NonUniformResourceIndex(stochastic.diffuseGaussianTextureIndex)];
    Texture2D<float4> inverseLut = ResourceDescriptorHeap[NonUniformResourceIndex(stochastic.diffuseInverseLutTextureIndex)];
    SamplerState lutSampler = SamplerDescriptorHeap[NonUniformResourceIndex(stochastic.diffuseInverseLutSamplerIndex)];
    float3 g0 = gaussianTex.SampleGrad(textureSampler, ctx.uv + ctx.offsets0, ctx.duDx, ctx.duDy).rgb;
    float3 g1 = gaussianTex.SampleGrad(textureSampler, ctx.uv + ctx.offsets1, ctx.duDx, ctx.duDy).rgb;
    float3 g2 = gaussianTex.SampleGrad(textureSampler, ctx.uv + ctx.offsets2, ctx.duDx, ctx.duDy).rgb;
    float3 gaussian = TerrainVariancePreservingBlend(g0, g1, g2, ctx.weights);
    float3 color = TerrainInverseLut3(inverseLut, lutSampler, gaussian, ctx.lod, stochastic.diffuseLutHeight);
    if ((stochastic.diffuseFlags & TERRAIN_STOCHASTIC_FLAG_DIFFUSE_COLOR_SPACE) != 0u)
    {
        color = stochastic.diffuseColorSpaceOrigin.rgb +
            stochastic.diffuseColorSpaceVector0.rgb * color.r +
            stochastic.diffuseColorSpaceVector1.rgb * color.g +
            stochastic.diffuseColorSpaceVector2.rgb * color.b;
    }
    return saturate(color);
}

float3 TerrainSampleMikkelsenDiffuse(Texture2D<float4> diffuseTex, SamplerState diffuseSampler, uint streamingTextureID, TerrainStochasticContext ctx)
{
    float3 c0 = TerrainHostSampleGrad(diffuseTex, diffuseSampler, streamingTextureID, ctx.uv + ctx.offsets0, ctx.duDx, ctx.duDy).rgb;
    float3 c1 = TerrainHostSampleGrad(diffuseTex, diffuseSampler, streamingTextureID, ctx.uv + ctx.offsets1, ctx.duDx, ctx.duDy).rgb;
    float3 c2 = TerrainHostSampleGrad(diffuseTex, diffuseSampler, streamingTextureID, ctx.uv + ctx.offsets2, ctx.duDx, ctx.duDy).rgb;
    return saturate(c0 * ctx.weights.x + c1 * ctx.weights.y + c2 * ctx.weights.z);
}

float3 TerrainSampleStochasticNormal(TerrainStochasticLayerInfo stochastic, TerrainStochasticContext ctx, SamplerState textureSampler)
{
    Texture2D<float4> gaussianTex = ResourceDescriptorHeap[NonUniformResourceIndex(stochastic.normalGaussianTextureIndex)];
    Texture2D<float4> inverseLut = ResourceDescriptorHeap[NonUniformResourceIndex(stochastic.normalInverseLutTextureIndex)];
    SamplerState lutSampler = SamplerDescriptorHeap[NonUniformResourceIndex(stochastic.normalInverseLutSamplerIndex)];
    float2 g0 = gaussianTex.SampleGrad(textureSampler, ctx.uv + ctx.offsets0, ctx.duDx, ctx.duDy).rg;
    float2 g1 = gaussianTex.SampleGrad(textureSampler, ctx.uv + ctx.offsets1, ctx.duDx, ctx.duDy).rg;
    float2 g2 = gaussianTex.SampleGrad(textureSampler, ctx.uv + ctx.offsets2, ctx.duDx, ctx.duDy).rg;
    float2 encoded = TerrainInverseLut2(
        inverseLut,
        lutSampler,
        TerrainVariancePreservingBlend2(g0, g1, g2, ctx.weights),
        ctx.lod,
        stochastic.normalLutHeight);
    float2 xy = encoded * 2.0f - 1.0f;
    return normalize(float3(xy, sqrt(saturate(1.0f - dot(xy, xy)))));
}

float TerrainSampleStochasticHeight(TerrainStochasticLayerInfo stochastic, TerrainStochasticContext ctx, SamplerState textureSampler)
{
    Texture2D<float4> gaussianTex = ResourceDescriptorHeap[NonUniformResourceIndex(stochastic.heightGaussianTextureIndex)];
    Texture2D<float4> inverseLut = ResourceDescriptorHeap[NonUniformResourceIndex(stochastic.heightInverseLutTextureIndex)];
    SamplerState lutSampler = SamplerDescriptorHeap[NonUniformResourceIndex(stochastic.heightInverseLutSamplerIndex)];
    float g0 = gaussianTex.SampleGrad(textureSampler, ctx.uv + ctx.offsets0, ctx.duDx, ctx.duDy).r;
    float g1 = gaussianTex.SampleGrad(textureSampler, ctx.uv + ctx.offsets1, ctx.duDx, ctx.duDy).r;
    float g2 = gaussianTex.SampleGrad(textureSampler, ctx.uv + ctx.offsets2, ctx.duDx, ctx.duDy).r;
    float gaussian = TerrainVariancePreservingBlend1(g0, g1, g2, ctx.weights);
    return saturate(TerrainInverseLut1(inverseLut, lutSampler, gaussian, ctx.lod, stochastic.heightLutHeight));
}

float TerrainSampleStochasticDiffuseAlpha(Texture2D<float4> diffuseTex, SamplerState diffuseSampler, uint streamingTextureID, TerrainStochasticContext ctx)
{
    float a0 = TerrainHostSampleGrad(diffuseTex, diffuseSampler, streamingTextureID, ctx.uv + ctx.offsets0, ctx.duDx, ctx.duDy).a;
    float a1 = TerrainHostSampleGrad(diffuseTex, diffuseSampler, streamingTextureID, ctx.uv + ctx.offsets1, ctx.duDx, ctx.duDy).a;
    float a2 = TerrainHostSampleGrad(diffuseTex, diffuseSampler, streamingTextureID, ctx.uv + ctx.offsets2, ctx.duDx, ctx.duDy).a;
    return saturate(a0 * ctx.weights.x + a1 * ctx.weights.y + a2 * ctx.weights.z);
}

float TerrainSampleMikkelsenHeight(Texture2D<float4> heightTex, SamplerState heightSampler, uint streamingTextureID, TerrainStochasticContext ctx)
{
    float h0 = TerrainHostSampleGrad(heightTex, heightSampler, streamingTextureID, ctx.uv + ctx.offsets0, ctx.duDx, ctx.duDy).r;
    float h1 = TerrainHostSampleGrad(heightTex, heightSampler, streamingTextureID, ctx.uv + ctx.offsets1, ctx.duDx, ctx.duDy).r;
    float h2 = TerrainHostSampleGrad(heightTex, heightSampler, streamingTextureID, ctx.uv + ctx.offsets2, ctx.duDx, ctx.duDy).r;
    return saturate(h0 * ctx.weights.x + h1 * ctx.weights.y + h2 * ctx.weights.z);
}

float TerrainSampleMikkelsenHeightRaw(Texture2D<float4> heightTex, SamplerState heightSampler, TerrainStochasticContext ctx)
{
    float h0 = heightTex.SampleGrad(heightSampler, ctx.uv + ctx.offsets0, ctx.duDx, ctx.duDy).r;
    float h1 = heightTex.SampleGrad(heightSampler, ctx.uv + ctx.offsets1, ctx.duDx, ctx.duDy).r;
    float h2 = heightTex.SampleGrad(heightSampler, ctx.uv + ctx.offsets2, ctx.duDx, ctx.duDy).r;
    return saturate(h0 * ctx.weights.x + h1 * ctx.weights.y + h2 * ctx.weights.z);
}

float2 TerrainNormalToDerivative(float3 normalTS)
{
    normalTS = normalize(normalTS);
    float nz = max(normalTS.z, 0.05f);
    return -normalTS.xy / nz;
}

float3 TerrainDerivativeToNormal(float2 derivative)
{
    return normalize(float3(-derivative.x, -derivative.y, 1.0f));
}

bool TerrainLayerUsesDiffuseAlphaHeight(TerrainLayerInfo layer)
{
    return (layer.flags & TERRAIN_LAYER_FLAG_HEIGHT_FROM_DIFFUSE_ALPHA) != 0u &&
        layer.diffuseTextureIndex != TERRAIN_INVALID_DESCRIPTOR &&
        layer.diffuseSamplerIndex != TERRAIN_INVALID_DESCRIPTOR;
}

bool TerrainLayerUsesExplicitHeight(TerrainLayerInfo layer)
{
    return layer.heightTextureIndex != TERRAIN_INVALID_DESCRIPTOR &&
        layer.heightSamplerIndex != TERRAIN_INVALID_DESCRIPTOR;
}

bool TerrainCanSampleHeight(TerrainLayerInfo layer)
{
    return TerrainLayerUsesDiffuseAlphaHeight(layer) || TerrainLayerUsesExplicitHeight(layer);
}

float3 TerrainSampleLayerHeightTriplet(TerrainLayerInfo layer, TerrainStochasticContext ctx)
{
    if (TerrainLayerUsesDiffuseAlphaHeight(layer))
    {
        Texture2D<float4> diffuseTex = ResourceDescriptorHeap[NonUniformResourceIndex(layer.diffuseTextureIndex)];
        SamplerState diffuseSampler = SamplerDescriptorHeap[NonUniformResourceIndex(layer.diffuseSamplerIndex)];
        return float3(
            TerrainHostSampleGrad(diffuseTex, diffuseSampler, layer.diffuseStreamingTextureID, ctx.uv + ctx.offsets0, ctx.duDx, ctx.duDy).a,
            TerrainHostSampleGrad(diffuseTex, diffuseSampler, layer.diffuseStreamingTextureID, ctx.uv + ctx.offsets1, ctx.duDx, ctx.duDy).a,
            TerrainHostSampleGrad(diffuseTex, diffuseSampler, layer.diffuseStreamingTextureID, ctx.uv + ctx.offsets2, ctx.duDx, ctx.duDy).a);
    }

    if (TerrainLayerUsesExplicitHeight(layer))
    {
        Texture2D<float4> heightTex = ResourceDescriptorHeap[NonUniformResourceIndex(layer.heightTextureIndex)];
        SamplerState heightSampler = SamplerDescriptorHeap[NonUniformResourceIndex(layer.heightSamplerIndex)];
        return float3(
            TerrainHostSampleGrad(heightTex, heightSampler, layer.heightStreamingTextureID, ctx.uv + ctx.offsets0, ctx.duDx, ctx.duDy).r,
            TerrainHostSampleGrad(heightTex, heightSampler, layer.heightStreamingTextureID, ctx.uv + ctx.offsets1, ctx.duDx, ctx.duDy).r,
            TerrainHostSampleGrad(heightTex, heightSampler, layer.heightStreamingTextureID, ctx.uv + ctx.offsets2, ctx.duDx, ctx.duDy).r);
    }

    return 0.5f.xxx;
}

bool TerrainTryBuildLayerStochasticContext(
    TerrainLayerInfo layer,
    float2 uv,
    float2 duDx,
    float2 duDy,
    float stochasticScale,
    float blendCurve,
    out TerrainStochasticContext ctx)
{
    ctx = (TerrainStochasticContext)0;
    if (layer.diffuseTextureIndex != TERRAIN_INVALID_DESCRIPTOR && layer.diffuseSamplerIndex != TERRAIN_INVALID_DESCRIPTOR)
    {
        Texture2D<float4> lodTex = ResourceDescriptorHeap[NonUniformResourceIndex(layer.diffuseTextureIndex)];
        SamplerState lodSampler = SamplerDescriptorHeap[NonUniformResourceIndex(layer.diffuseSamplerIndex)];
        ctx = TerrainBuildStochasticContext(lodTex, lodSampler, layer.diffuseStreamingTextureID, uv, duDx, duDy, stochasticScale, blendCurve);
        return true;
    }

    if (layer.normalTextureIndex != TERRAIN_INVALID_DESCRIPTOR && layer.normalSamplerIndex != TERRAIN_INVALID_DESCRIPTOR)
    {
        Texture2D<float4> lodTex = ResourceDescriptorHeap[NonUniformResourceIndex(layer.normalTextureIndex)];
        SamplerState lodSampler = SamplerDescriptorHeap[NonUniformResourceIndex(layer.normalSamplerIndex)];
        ctx = TerrainBuildStochasticContext(lodTex, lodSampler, layer.normalStreamingTextureID, uv, duDx, duDy, stochasticScale, blendCurve);
        return true;
    }

    if (layer.heightTextureIndex != TERRAIN_INVALID_DESCRIPTOR && layer.heightSamplerIndex != TERRAIN_INVALID_DESCRIPTOR)
    {
        Texture2D<float4> lodTex = ResourceDescriptorHeap[NonUniformResourceIndex(layer.heightTextureIndex)];
        SamplerState lodSampler = SamplerDescriptorHeap[NonUniformResourceIndex(layer.heightSamplerIndex)];
        ctx = TerrainBuildStochasticContext(lodTex, lodSampler, layer.heightStreamingTextureID, uv, duDx, duDy, stochasticScale, blendCurve);
        return true;
    }

    return false;
}

float TerrainSampleLayerHeight(
    TerrainLayerInfo layer,
    TerrainStochasticLayerInfo stochasticLayer,
    bool hasStochasticLayer,
    bool terrainStochasticHeightEnabled,
    bool terrainGaussianStochasticEnabled,
    bool useStochasticContext,
    float stochasticScale,
    float blendCurve,
    float2 uv,
    float2 duDx,
    float2 duDy)
{
    if (TerrainLayerUsesDiffuseAlphaHeight(layer))
    {
        Texture2D<float4> diffuseTex = ResourceDescriptorHeap[NonUniformResourceIndex(layer.diffuseTextureIndex)];
        SamplerState diffuseSampler = SamplerDescriptorHeap[NonUniformResourceIndex(layer.diffuseSamplerIndex)];
        if (terrainStochasticHeightEnabled && useStochasticContext)
        {
            TerrainStochasticContext ctx = TerrainBuildStochasticContext(
                diffuseTex,
                diffuseSampler,
                layer.diffuseStreamingTextureID,
                uv,
                duDx,
                duDy,
                stochasticScale,
                blendCurve);
            ctx.weights = TerrainHeightBlendWeights(ctx.weights, TerrainSampleLayerHeightTriplet(layer, ctx), blendCurve);
            return TerrainSampleStochasticDiffuseAlpha(diffuseTex, diffuseSampler, layer.diffuseStreamingTextureID, ctx);
        }
        return TerrainHostSampleGrad(diffuseTex, diffuseSampler, layer.diffuseStreamingTextureID, uv, duDx, duDy).a;
    }

    if (TerrainLayerUsesExplicitHeight(layer))
    {
        Texture2D<float4> heightTex = ResourceDescriptorHeap[NonUniformResourceIndex(layer.heightTextureIndex)];
        SamplerState heightSampler = SamplerDescriptorHeap[NonUniformResourceIndex(layer.heightSamplerIndex)];
        if (terrainStochasticHeightEnabled &&
            useStochasticContext &&
            !terrainGaussianStochasticEnabled)
        {
            TerrainStochasticContext ctx = TerrainBuildStochasticContext(
                heightTex,
                heightSampler,
                layer.heightStreamingTextureID,
                uv,
                duDx,
                duDy,
                stochasticScale,
                blendCurve);
            ctx.weights = TerrainHeightBlendWeights(ctx.weights, TerrainSampleLayerHeightTriplet(layer, ctx), blendCurve);
            return TerrainSampleMikkelsenHeight(heightTex, heightSampler, layer.heightStreamingTextureID, ctx);
        }
        if (terrainStochasticHeightEnabled &&
            terrainGaussianStochasticEnabled &&
            useStochasticContext &&
            hasStochasticLayer &&
            (stochasticLayer.heightFlags & TERRAIN_STOCHASTIC_FLAG_HEIGHT) != 0u &&
            stochasticLayer.heightGaussianTextureIndex != TERRAIN_INVALID_DESCRIPTOR &&
            stochasticLayer.heightInverseLutTextureIndex != TERRAIN_INVALID_DESCRIPTOR &&
            stochasticLayer.heightInverseLutSamplerIndex != TERRAIN_INVALID_DESCRIPTOR)
        {
            TerrainStochasticContext ctx = TerrainBuildStochasticContext(
                heightTex,
                heightSampler,
                layer.heightStreamingTextureID,
                uv,
                duDx,
                duDy,
                stochasticScale,
                blendCurve);
            ctx.weights = TerrainHeightBlendWeights(ctx.weights, TerrainSampleLayerHeightTriplet(layer, ctx), blendCurve);
            return TerrainSampleStochasticHeight(stochasticLayer, ctx, heightSampler);
        }
        return TerrainHostSampleGrad(heightTex, heightSampler, layer.heightStreamingTextureID, uv, duDx, duDy).r;
    }

    return 1.0f;
}

bool TerrainCanSampleGaussianStochasticHeight(TerrainStochasticLayerInfo stochasticLayer, bool hasStochasticLayer);

bool TerrainTrySampleLayerHeightFromMaterialContext(
    TerrainLayerInfo layer,
    TerrainStochasticLayerInfo stochasticLayer,
    bool hasStochasticLayer,
    bool terrainStochasticHeightEnabled,
    bool terrainGaussianStochasticEnabled,
    bool useStochasticContext,
    float stochasticScale,
    float blendCurve,
    float2 uv,
    float2 duDx,
    float2 duDy,
    inout bool hasStochasticContext,
    inout TerrainStochasticContext stochasticContext,
    out float layerHeight)
{
    layerHeight = 1.0f;
    if (!TerrainCanSampleHeight(layer))
    {
        return false;
    }

    if (terrainStochasticHeightEnabled && useStochasticContext)
    {
        if (!hasStochasticContext)
        {
            hasStochasticContext = TerrainTryBuildLayerStochasticContext(
                layer,
                uv,
                duDx,
                duDy,
                stochasticScale,
                blendCurve,
                stochasticContext);
        }

        if (hasStochasticContext)
        {
            const float3 heightSamples = TerrainSampleLayerHeightTriplet(layer, stochasticContext);
            stochasticContext.weights = TerrainHeightBlendWeights(stochasticContext.weights, heightSamples, blendCurve);

            if (TerrainLayerUsesDiffuseAlphaHeight(layer) ||
                !terrainGaussianStochasticEnabled ||
                !TerrainCanSampleGaussianStochasticHeight(stochasticLayer, hasStochasticLayer))
            {
                layerHeight = saturate(dot(heightSamples, stochasticContext.weights));
                return true;
            }

            Texture2D<float4> heightTex = ResourceDescriptorHeap[NonUniformResourceIndex(layer.heightTextureIndex)];
            SamplerState heightSampler = SamplerDescriptorHeap[NonUniformResourceIndex(layer.heightSamplerIndex)];
            layerHeight = TerrainSampleStochasticHeight(stochasticLayer, stochasticContext, heightSampler);
            return true;
        }
    }

    if (TerrainLayerUsesDiffuseAlphaHeight(layer))
    {
        Texture2D<float4> diffuseTex = ResourceDescriptorHeap[NonUniformResourceIndex(layer.diffuseTextureIndex)];
        SamplerState diffuseSampler = SamplerDescriptorHeap[NonUniformResourceIndex(layer.diffuseSamplerIndex)];
        layerHeight = TerrainHostSampleGrad(diffuseTex, diffuseSampler, layer.diffuseStreamingTextureID, uv, duDx, duDy).a;
        return true;
    }

    Texture2D<float4> heightTex = ResourceDescriptorHeap[NonUniformResourceIndex(layer.heightTextureIndex)];
    SamplerState heightSampler = SamplerDescriptorHeap[NonUniformResourceIndex(layer.heightSamplerIndex)];
    layerHeight = TerrainHostSampleGrad(heightTex, heightSampler, layer.heightStreamingTextureID, uv, duDx, duDy).r;
    return true;
}

bool TerrainCanSampleGaussianStochasticHeight(
    TerrainStochasticLayerInfo stochasticLayer,
    bool hasStochasticLayer)
{
    return hasStochasticLayer &&
        (stochasticLayer.heightFlags & TERRAIN_STOCHASTIC_FLAG_HEIGHT) != 0u &&
        stochasticLayer.heightGaussianTextureIndex != TERRAIN_INVALID_DESCRIPTOR &&
        stochasticLayer.heightInverseLutTextureIndex != TERRAIN_INVALID_DESCRIPTOR &&
        stochasticLayer.heightInverseLutSamplerIndex != TERRAIN_INVALID_DESCRIPTOR;
}

bool TerrainTryBuildLayerParallaxHeightContext(
    TerrainLayerInfo layer,
    TerrainStochasticLayerInfo stochasticLayer,
    bool hasStochasticLayer,
    bool terrainStochasticHeightEnabled,
    bool terrainGaussianStochasticEnabled,
    bool useStochasticContext,
    float stochasticScale,
    float blendCurve,
    float2 uv,
    float2 duDx,
    float2 duDy,
    out TerrainStochasticContext ctx)
{
    ctx = (TerrainStochasticContext)0;
    if (!terrainStochasticHeightEnabled || !useStochasticContext)
    {
        return false;
    }

    if (TerrainLayerUsesDiffuseAlphaHeight(layer))
    {
        Texture2D<float4> diffuseTex = ResourceDescriptorHeap[NonUniformResourceIndex(layer.diffuseTextureIndex)];
        SamplerState diffuseSampler = SamplerDescriptorHeap[NonUniformResourceIndex(layer.diffuseSamplerIndex)];
        ctx = TerrainBuildStochasticContext(diffuseTex, diffuseSampler, layer.diffuseStreamingTextureID, uv, duDx, duDy, stochasticScale, blendCurve);
        ctx.weights = TerrainHeightBlendWeights(ctx.weights, TerrainSampleLayerHeightTriplet(layer, ctx), blendCurve);
        return true;
    }

    if (TerrainLayerUsesExplicitHeight(layer))
    {
        if (terrainGaussianStochasticEnabled &&
            !TerrainCanSampleGaussianStochasticHeight(stochasticLayer, hasStochasticLayer))
        {
            return false;
        }

        Texture2D<float4> heightTex = ResourceDescriptorHeap[NonUniformResourceIndex(layer.heightTextureIndex)];
        SamplerState heightSampler = SamplerDescriptorHeap[NonUniformResourceIndex(layer.heightSamplerIndex)];
        ctx = TerrainBuildStochasticContext(heightTex, heightSampler, layer.heightStreamingTextureID, uv, duDx, duDy, stochasticScale, blendCurve);
        ctx.weights = TerrainHeightBlendWeights(ctx.weights, TerrainSampleLayerHeightTriplet(layer, ctx), blendCurve);
        return true;
    }

    return false;
}

float TerrainSampleLayerHeightWithParallaxContext(
    TerrainLayerInfo layer,
    TerrainStochasticLayerInfo stochasticLayer,
    bool hasStochasticLayer,
    bool terrainStochasticHeightEnabled,
    bool terrainGaussianStochasticEnabled,
    bool useStochasticContext,
    bool hasParallaxHeightContext,
    TerrainStochasticContext parallaxHeightContext,
    float2 uv,
    float2 duDx,
    float2 duDy)
{
    if (TerrainLayerUsesDiffuseAlphaHeight(layer))
    {
        Texture2D<float4> diffuseTex = ResourceDescriptorHeap[NonUniformResourceIndex(layer.diffuseTextureIndex)];
        SamplerState diffuseSampler = SamplerDescriptorHeap[NonUniformResourceIndex(layer.diffuseSamplerIndex)];
        if (terrainStochasticHeightEnabled && useStochasticContext && hasParallaxHeightContext)
        {
            TerrainStochasticContext ctx = parallaxHeightContext;
            ctx.uv = uv;
            return TerrainSampleStochasticDiffuseAlpha(diffuseTex, diffuseSampler, layer.diffuseStreamingTextureID, ctx);
        }
        return TerrainHostSampleGrad(diffuseTex, diffuseSampler, layer.diffuseStreamingTextureID, uv, duDx, duDy).a;
    }

    if (TerrainLayerUsesExplicitHeight(layer))
    {
        Texture2D<float4> heightTex = ResourceDescriptorHeap[NonUniformResourceIndex(layer.heightTextureIndex)];
        SamplerState heightSampler = SamplerDescriptorHeap[NonUniformResourceIndex(layer.heightSamplerIndex)];
        if (terrainStochasticHeightEnabled && useStochasticContext && hasParallaxHeightContext)
        {
            TerrainStochasticContext ctx = parallaxHeightContext;
            ctx.uv = uv;
            if (terrainGaussianStochasticEnabled &&
                TerrainCanSampleGaussianStochasticHeight(stochasticLayer, hasStochasticLayer))
            {
                return TerrainSampleStochasticHeight(stochasticLayer, ctx, heightSampler);
            }
            if (!terrainGaussianStochasticEnabled)
            {
                return TerrainSampleMikkelsenHeightRaw(heightTex, heightSampler, ctx);
            }
        }
        return TerrainHostSampleGrad(heightTex, heightSampler, layer.heightStreamingTextureID, uv, duDx, duDy).r;
    }

    return 1.0f;
}

float2 TerrainParallaxCoords(
    TerrainLayerInfo layer,
    TerrainStochasticLayerInfo stochasticLayer,
    bool hasStochasticLayer,
    bool terrainStochasticHeightEnabled,
    bool terrainGaussianStochasticEnabled,
    bool useStochasticContext,
    float stochasticScale,
    float blendCurve,
    float3x3 TBN,
    float2 uv,
    float3 viewDir,
    float heightmapScale,
    uint maxSteps,
    float2 dUVdx,
    float2 dUVdy)
{
    const float maxHeight = max(heightmapScale, 0.0f);
    if (maxHeight <= 1.0e-5f)
    {
        return uv;
    }

    const float2 rayPerBound = TerrainParallaxViewDirectionTS(TBN, viewDir).xy * maxHeight;
    TerrainStochasticContext parallaxHeightContext = (TerrainStochasticContext)0;
    const bool hasParallaxHeightContext = TerrainTryBuildLayerParallaxHeightContext(
        layer,
        stochasticLayer,
        hasStochasticLayer,
        terrainStochasticHeightEnabled,
        terrainGaussianStochasticEnabled,
        useStochasticContext,
        stochasticScale,
        blendCurve,
        uv,
        dUVdx,
        dUVdy,
        parallaxHeightContext);

    TerrainParallaxMarch march = TerrainParallaxMarchBegin(1.0f, TerrainParallaxRayLengthPixels(rayPerBound, dUVdx, dUVdy), maxSteps);
    [loop]
    while (!march.finished)
    {
        const float height = TerrainSampleLayerHeightWithParallaxContext(
            layer,
            stochasticLayer,
            hasStochasticLayer,
            terrainStochasticHeightEnabled,
            terrainGaussianStochasticEnabled,
            useStochasticContext,
            hasParallaxHeightContext,
            parallaxHeightContext,
            uv + rayPerBound * (march.bound - 0.5f),
            dUVdx,
            dUVdy);
        TerrainParallaxMarchAdvance(march, height);
    }
    return uv + rayPerBound * (TerrainParallaxMarchResult(march) - 0.5f);
}

float3 TerrainSampleStochasticNormalDerivative(
    Texture2D<float4> normalTex,
    SamplerState normalSampler,
    uint streamingTextureID,
    TerrainStochasticContext ctx,
    uint3 normalChannels)
{
    float3 n0 = TerrainDecodeNormal(
        TerrainHostSampleGrad(normalTex, normalSampler, streamingTextureID, ctx.uv + ctx.offsets0, ctx.duDx, ctx.duDy),
        normalChannels);
    float3 n1 = TerrainDecodeNormal(
        TerrainHostSampleGrad(normalTex, normalSampler, streamingTextureID, ctx.uv + ctx.offsets1, ctx.duDx, ctx.duDy),
        normalChannels);
    float3 n2 = TerrainDecodeNormal(
        TerrainHostSampleGrad(normalTex, normalSampler, streamingTextureID, ctx.uv + ctx.offsets2, ctx.duDx, ctx.duDy),
        normalChannels);

    float2 d0 = TerrainNormalToDerivative(n0);
    float2 d1 = TerrainNormalToDerivative(n1);
    float2 d2 = TerrainNormalToDerivative(n2);
    float2 derivative = d0 * ctx.weights.x + d1 * ctx.weights.y + d2 * ctx.weights.z;
    return TerrainDerivativeToNormal(derivative);
}

float2 TerrainXYFromWorldPosition(float3 positionWS)
{
    return float2(positionWS.x, -positionWS.z);
}

float2 TerrainXYDerivativeFromWorldDerivative(float3 positionDerivativeWS)
{
    return float2(positionDerivativeWS.x, -positionDerivativeWS.z);
}

float TerrainCubicBSpline(float p0, float p1, float p2, float p3, float t)
{
    float t2 = t * t;
    float t3 = t2 * t;

    float w0 = (1.0f - 3.0f * t + 3.0f * t2 - t3) * (1.0f / 6.0f);
    float w1 = (4.0f - 6.0f * t2 + 3.0f * t3) * (1.0f / 6.0f);
    float w2 = (1.0f + 3.0f * t + 3.0f * t2 - 3.0f * t3) * (1.0f / 6.0f);
    float w3 = t3 * (1.0f / 6.0f);

    return p0 * w0 + p1 * w1 + p2 * w2 + p3 * w3;
}

float TerrainLoadWeightSampleIndex(
    StructuredBuffer<uint> weightBlocks,
    TerrainSetInfo terrain,
    TerrainRegionInfo region,
    uint weightIndex)
{
    if (weightIndex >= terrain.weightBlockBase + terrain.weightBlockCount)
    {
        return 0.0f;
    }
    uint packedWeights = weightBlocks[weightIndex >> 2u];
    return float((packedWeights >> ((weightIndex & 3u) * 8u)) & 0xFFu) * (1.0f / 255.0f);
}

float TerrainLoadWeightSample(
    StructuredBuffer<uint> weightBlocks,
    TerrainSetInfo terrain,
    TerrainRegionInfo region,
    uint localLayer,
    int2 sample)
{
    int maxSample = (int)region.weightSampleSide - 2;
    int2 clampedSample = clamp(sample, -1, maxSample);
    uint2 packedSample = (uint2)(clampedSample + 1);
    uint sampleIndex = packedSample.y * region.weightSampleSide + packedSample.x;
    uint weightIndex = terrain.weightBlockBase + region.weightBlockStart + localLayer * region.weightSamplesPerLayer + sampleIndex;
    return TerrainLoadWeightSampleIndex(weightBlocks, terrain, region, weightIndex);
}

float TerrainLoadWeightRowCubic(
    StructuredBuffer<uint> weightBlocks,
    TerrainSetInfo terrain,
    TerrainRegionInfo region,
    uint localLayer,
    int2 baseSample,
    float t)
{
    float p0 = TerrainLoadWeightSample(weightBlocks, terrain, region, localLayer, baseSample + int2(-1, 0));
    float p1 = TerrainLoadWeightSample(weightBlocks, terrain, region, localLayer, baseSample + int2(0, 0));
    float p2 = TerrainLoadWeightSample(weightBlocks, terrain, region, localLayer, baseSample + int2(1, 0));
    float p3 = TerrainLoadWeightSample(weightBlocks, terrain, region, localLayer, baseSample + int2(2, 0));
    return TerrainCubicBSpline(p0, p1, p2, p3, t);
}

float TerrainInterpolateLayerWeight(
    StructuredBuffer<uint> weightBlocks,
    TerrainSetInfo terrain,
    TerrainRegionInfo region,
    uint localLayer,
    float2 regionLocal)
{
    // Skyrim stores close landscape weights on a 17x17 quadrant lattice and feeds
    // them as vertex attributes. Reconstruct the painted material field from that
    // lattice rather than from the CLod render triangles, which may not match the
    // original terrain topology after virtualized-geometry clustering. A cubic
    // B-spline acts as a small, non-overshooting low-pass filter over abrupt
    // 128-unit paint transitions, which better suits full-quality terrain seen
    // at arbitrary CLod distances than exact interpolation of the coarse lattice.
    float2 grid = saturate(regionLocal / terrain.regionSizeWorld) * 16.0f;
    int2 baseSample = (int2)floor(grid);
    float2 f = grid - (float2)baseSample;

    int maxSample = (int)region.weightSampleSide - 2;
    uint4 sampleX = (uint4)(clamp(
        int4(baseSample.x - 1, baseSample.x, baseSample.x + 1, baseSample.x + 2),
        -1,
        maxSample) + 1);
    uint4 sampleY = (uint4)(clamp(
        int4(baseSample.y - 1, baseSample.y, baseSample.y + 1, baseSample.y + 2),
        -1,
        maxSample) + 1);

    const uint sampleSide = region.weightSampleSide;
    const uint layerWeightBase =
        terrain.weightBlockBase + region.weightBlockStart + localLayer * region.weightSamplesPerLayer;
    const uint row0 = layerWeightBase + sampleY.x * sampleSide;
    const uint row1 = layerWeightBase + sampleY.y * sampleSide;
    const uint row2 = layerWeightBase + sampleY.z * sampleSide;
    const uint row3 = layerWeightBase + sampleY.w * sampleSide;

    float r0 = TerrainCubicBSpline(
        TerrainLoadWeightSampleIndex(weightBlocks, terrain, region, row0 + sampleX.x),
        TerrainLoadWeightSampleIndex(weightBlocks, terrain, region, row0 + sampleX.y),
        TerrainLoadWeightSampleIndex(weightBlocks, terrain, region, row0 + sampleX.z),
        TerrainLoadWeightSampleIndex(weightBlocks, terrain, region, row0 + sampleX.w),
        f.x);
    float r1 = TerrainCubicBSpline(
        TerrainLoadWeightSampleIndex(weightBlocks, terrain, region, row1 + sampleX.x),
        TerrainLoadWeightSampleIndex(weightBlocks, terrain, region, row1 + sampleX.y),
        TerrainLoadWeightSampleIndex(weightBlocks, terrain, region, row1 + sampleX.z),
        TerrainLoadWeightSampleIndex(weightBlocks, terrain, region, row1 + sampleX.w),
        f.x);
    float r2 = TerrainCubicBSpline(
        TerrainLoadWeightSampleIndex(weightBlocks, terrain, region, row2 + sampleX.x),
        TerrainLoadWeightSampleIndex(weightBlocks, terrain, region, row2 + sampleX.y),
        TerrainLoadWeightSampleIndex(weightBlocks, terrain, region, row2 + sampleX.z),
        TerrainLoadWeightSampleIndex(weightBlocks, terrain, region, row2 + sampleX.w),
        f.x);
    float r3 = TerrainCubicBSpline(
        TerrainLoadWeightSampleIndex(weightBlocks, terrain, region, row3 + sampleX.x),
        TerrainLoadWeightSampleIndex(weightBlocks, terrain, region, row3 + sampleX.y),
        TerrainLoadWeightSampleIndex(weightBlocks, terrain, region, row3 + sampleX.z),
        TerrainLoadWeightSampleIndex(weightBlocks, terrain, region, row3 + sampleX.w),
        f.x);

    return saturate(TerrainCubicBSpline(r0, r1, r2, r3, f.y));
}

float TerrainSampleBlendedHeightScale(uint terrainSetIndex, float3 positionWS)
{
    StructuredBuffer<TerrainSetInfo> terrainSets = ResourceDescriptorHeap[ResourceDescriptorIndex(Terrain::Sets)];
    StructuredBuffer<TerrainLayerInfo> terrainLayers = ResourceDescriptorHeap[ResourceDescriptorIndex(Terrain::Layers)];
    StructuredBuffer<TerrainLayerRefInfo> terrainLayerRefs = ResourceDescriptorHeap[ResourceDescriptorIndex(Terrain::LayerRefs)];
    StructuredBuffer<TerrainRegionInfo> terrainRegions = ResourceDescriptorHeap[ResourceDescriptorIndex(Terrain::Regions)];
    StructuredBuffer<uint> terrainWeightBlocks = ResourceDescriptorHeap[ResourceDescriptorIndex(Terrain::WeightBlocks)];

    TerrainSetInfo terrain = terrainSets[terrainSetIndex];
    if (terrain.regionSizeWorld <= 0.0f ||
        terrain.regionCountX == 0u || terrain.regionCountY == 0u || terrain.layerCount == 0u)
    {
        return 0.0f;
    }

    float2 terrainXY = TerrainXYFromWorldPosition(positionWS);
    int2 regionCoord = int2(floor(terrainXY / terrain.regionSizeWorld));
    uint2 localRegion;
    localRegion.x = (uint)(regionCoord.x - terrain.minRegionX);
    localRegion.y = (uint)(regionCoord.y - terrain.minRegionY);
    if (regionCoord.x < terrain.minRegionX || regionCoord.y < terrain.minRegionY ||
        localRegion.x >= terrain.regionCountX || localRegion.y >= terrain.regionCountY)
    {
        return 0.0f;
    }

    uint regionIndex = terrain.regionBase + localRegion.y * terrain.regionCountX + localRegion.x;
    if (regionIndex >= terrain.regionBase + terrain.regionCount)
    {
        return 0.0f;
    }

    TerrainRegionInfo region = terrainRegions[regionIndex];
    if (region.layerRefCount == 0u || region.weightSampleSide < 2u)
    {
        return 0.0f;
    }

    float2 regionOrigin = float2(regionCoord) * terrain.regionSizeWorld;
    float2 regionLocal = terrainXY - regionOrigin;
    float heightScaleSum = 0.0f;
    float weightSum = 0.0f;
    [loop]
    for (uint localLayer = 0u; localLayer < region.layerRefCount; ++localLayer)
    {
        const float weight = TerrainInterpolateLayerWeight(terrainWeightBlocks, terrain, region, localLayer, regionLocal);
        if (weight <= 0.0001f)
        {
            continue;
        }

        const uint layerRefIndex = terrain.layerRefBase + region.layerRefStart + localLayer;
        if (layerRefIndex >= terrain.layerRefBase + terrain.layerRefCount)
        {
            continue;
        }

        const uint layerIndex = min(terrain.layerBase + terrainLayerRefs[layerRefIndex].layerIndex, terrain.layerBase + terrain.layerCount - 1u);
        TerrainLayerInfo layer = terrainLayers[layerIndex];
        TerrainRvtNoteUnboundLayer(layer);
        if (!TerrainCanSampleHeight(layer))
        {
            continue;
        }

        heightScaleSum += weight * max(layer.heightScale, 0.0f);
        weightSum += weight;
    }

    return weightSum > 1.0e-4f ? heightScaleSum / weightSum : 0.0f;
}

// An RGBA8 unorm word (r in the low byte).
float4 TerrainUnpackRGBA8(uint word)
{
    return float4(word & 0xffu, (word >> 8u) & 0xffu, (word >> 16u) & 0xffu, word >> 24u) * (1.0f / 255.0f);
}

// The terrain's base surface at a world position: the height (world Y) of its region's height lattice, bilinear, the normal of
// that bilinear patch (world, +Y up) and its vertex colour (bilinear; white where the lattice has none). The host gives a region
// its lattice in the set's weight blocks (TerrainRegionInfo.surfaceHeightWord: the side word, the lattice side N with
// TERRAIN_SURFACE_FLAG_COLORS when colours follow, then N * N heights, rows along terrain Y, at ((i - 1) / (N - 3)) of the
// region, then the colours, RGBA8 unorm, in the same order). False outside the set's regions or where a region has none.
bool TerrainSampleSurface(uint terrainSetIndex, float3 positionWS, out float height, out float3 normalWS, out float3 color)
{
    height = 0.0f;
    normalWS = float3(0.0f, 1.0f, 0.0f);
    color = 1.0f.xxx;
    StructuredBuffer<TerrainSetInfo> terrainSets = ResourceDescriptorHeap[ResourceDescriptorIndex(Terrain::Sets)];
    StructuredBuffer<TerrainRegionInfo> terrainRegions = ResourceDescriptorHeap[ResourceDescriptorIndex(Terrain::Regions)];
    StructuredBuffer<uint> terrainWeightBlocks = ResourceDescriptorHeap[ResourceDescriptorIndex(Terrain::WeightBlocks)];
    uint setCount = 0u;
    uint setStride = 0u;
    terrainSets.GetDimensions(setCount, setStride);
    if (terrainSetIndex >= setCount)
    {
        return false;
    }
    const TerrainSetInfo terrain = terrainSets[terrainSetIndex];
    if (terrain.regionSizeWorld <= 0.0f || terrain.regionCountX == 0u || terrain.regionCountY == 0u)
    {
        return false;
    }
    const float2 terrainXY = TerrainXYFromWorldPosition(positionWS);
    const int2 regionCoord = int2(floor(terrainXY / terrain.regionSizeWorld));
    if (regionCoord.x < terrain.minRegionX || regionCoord.y < terrain.minRegionY)
    {
        return false;
    }
    const uint2 localRegion = uint2(regionCoord - int2(terrain.minRegionX, terrain.minRegionY));
    if (localRegion.x >= terrain.regionCountX || localRegion.y >= terrain.regionCountY)
    {
        return false;
    }
    const uint regionIndex = terrain.regionBase + localRegion.y * terrain.regionCountX + localRegion.x;
    if (regionIndex >= terrain.regionBase + terrain.regionCount)
    {
        return false;
    }
    const TerrainRegionInfo region = terrainRegions[regionIndex];
    if (region.surfaceHeightWord == 0u)
    {
        return false;
    }
    const uint first = (terrain.weightBlockBase >> 2u) + region.surfaceHeightWord - 1u;
    const uint end = (terrain.weightBlockBase + terrain.weightBlockCount + 3u) >> 2u;
    const uint sideWord = terrainWeightBlocks[first];
    const uint side = sideWord & TERRAIN_SURFACE_SIDE_MASK;
    const bool colors = (sideWord & TERRAIN_SURFACE_FLAG_COLORS) != 0u;
    if (side < 3u || first + 1u + side * side * (colors ? 2u : 1u) > end)
    {
        return false;
    }
    const float cells = float(side - 3u);
    const float2 lattice = (terrainXY - float2(regionCoord) * terrain.regionSizeWorld) / terrain.regionSizeWorld * cells + 1.0f;
    const int2 i0 = clamp(int2(floor(lattice)), 0, int(side) - 2);
    const float2 f = saturate(lattice - float2(i0));
    const uint row0 = first + 1u + uint(i0.y) * side + uint(i0.x);
    const uint row1 = row0 + side;
    const float h00 = asfloat(terrainWeightBlocks[row0]);
    const float h10 = asfloat(terrainWeightBlocks[row0 + 1u]);
    const float h01 = asfloat(terrainWeightBlocks[row1]);
    const float h11 = asfloat(terrainWeightBlocks[row1 + 1u]);
    height = lerp(lerp(h00, h10, f.x), lerp(h01, h11, f.x), f.y);
    const float spacing = terrain.regionSizeWorld / cells;
    const float dhdx = (lerp(h10, h11, f.y) - lerp(h00, h01, f.y)) / spacing;  // along terrain X: world +x
    const float dhdty = (lerp(h01, h11, f.x) - lerp(h00, h10, f.x)) / spacing; // along terrain Y: world -z
    normalWS = normalize(float3(-dhdx, 1.0f, dhdty));
    if (colors)
    {
        const uint colorRow0 = row0 + side * side;
        const uint colorRow1 = colorRow0 + side;
        const float3 c00 = TerrainUnpackRGBA8(terrainWeightBlocks[colorRow0]).rgb;
        const float3 c10 = TerrainUnpackRGBA8(terrainWeightBlocks[colorRow0 + 1u]).rgb;
        const float3 c01 = TerrainUnpackRGBA8(terrainWeightBlocks[colorRow1]).rgb;
        const float3 c11 = TerrainUnpackRGBA8(terrainWeightBlocks[colorRow1 + 1u]).rgb;
        color = lerp(lerp(c00, c10, f.x), lerp(c01, c11, f.x), f.y);
    }
    return true;
}

// The base surface's height and normal alone (TerrainSampleSurface).
bool TerrainSampleSurfaceHeight(uint terrainSetIndex, float3 positionWS, out float height, out float3 normalWS)
{
    float3 color;
    return TerrainSampleSurface(terrainSetIndex, positionWS, height, normalWS, color);
}

struct TerrainGlintSample
{
    uint enabled;
    float density;
    float microRoughness;
    float filterWidth;
    float uvScale;
};

void TerrainSetSurfaceGlint(inout TerrainSurface surface, TerrainGlintSample glint, float3 positionWS, float3 dpdxWS, float3 dpdyWS)
{
    surface.glintEnabled = glint.enabled;
    surface.glintDensity = glint.density;
    surface.glintMicroRoughness = glint.microRoughness;
    surface.glintFilterWidth = glint.filterWidth;
    surface.glintUv = TerrainXYFromWorldPosition(positionWS) * glint.uvScale;
    surface.glintDUVdx = TerrainXYDerivativeFromWorldDerivative(dpdxWS) * glint.uvScale;
    surface.glintDUVdy = TerrainXYDerivativeFromWorldDerivative(dpdyWS) * glint.uvScale;
}

TerrainGlintSample TerrainSampleDominantGlint(uint terrainSetIndex, float3 positionWS)
{
    TerrainGlintSample result;
    result.enabled = 0u;
    result.density = 1.0e6f;
    result.microRoughness = 0.02f;
    result.filterWidth = 1.0f;
    result.uvScale = 1.0f;

    StructuredBuffer<TerrainSetInfo> terrainSets = ResourceDescriptorHeap[ResourceDescriptorIndex(Terrain::Sets)];
    StructuredBuffer<TerrainLayerInfo> terrainLayers = ResourceDescriptorHeap[ResourceDescriptorIndex(Terrain::Layers)];
    StructuredBuffer<TerrainLayerRefInfo> terrainLayerRefs = ResourceDescriptorHeap[ResourceDescriptorIndex(Terrain::LayerRefs)];
    StructuredBuffer<TerrainRegionInfo> terrainRegions = ResourceDescriptorHeap[ResourceDescriptorIndex(Terrain::Regions)];
    StructuredBuffer<uint> terrainWeightBlocks = ResourceDescriptorHeap[ResourceDescriptorIndex(Terrain::WeightBlocks)];

    TerrainSetInfo terrain = terrainSets[terrainSetIndex];
    if (terrain.regionSizeWorld <= 0.0f ||
        terrain.regionCountX == 0u || terrain.regionCountY == 0u || terrain.layerCount == 0u)
    {
        return result;
    }

    float2 terrainXY = TerrainXYFromWorldPosition(positionWS);
    int2 regionCoord = int2(floor(terrainXY / terrain.regionSizeWorld));
    uint2 localRegion;
    localRegion.x = (uint)(regionCoord.x - terrain.minRegionX);
    localRegion.y = (uint)(regionCoord.y - terrain.minRegionY);
    if (regionCoord.x < terrain.minRegionX || regionCoord.y < terrain.minRegionY ||
        localRegion.x >= terrain.regionCountX || localRegion.y >= terrain.regionCountY)
    {
        return result;
    }

    uint regionIndex = terrain.regionBase + localRegion.y * terrain.regionCountX + localRegion.x;
    if (regionIndex >= terrain.regionBase + terrain.regionCount)
    {
        return result;
    }

    TerrainRegionInfo region = terrainRegions[regionIndex];
    if (region.layerRefCount == 0u || region.weightSampleSide < 2u)
    {
        return result;
    }

    float2 regionOrigin = float2(regionCoord) * terrain.regionSizeWorld;
    float2 regionLocal = terrainXY - regionOrigin;
    float bestWeight = 0.0f;
    [loop]
    for (uint localLayer = 0u; localLayer < region.layerRefCount; ++localLayer)
    {
        const uint layerRefIndex = terrain.layerRefBase + region.layerRefStart + localLayer;
        if (layerRefIndex >= terrain.layerRefBase + terrain.layerRefCount)
        {
            continue;
        }
        const uint layerIndex = min(terrain.layerBase + terrainLayerRefs[layerRefIndex].layerIndex, terrain.layerBase + terrain.layerCount - 1u);
        TerrainLayerInfo layer = terrainLayers[layerIndex];
        if ((layer.flags & TERRAIN_LAYER_FLAG_GLINT) == 0u)
        {
            continue;
        }
        // Only glint layers compete, and interpolating a weight is much the most expensive step.
        const float weight = TerrainInterpolateLayerWeight(terrainWeightBlocks, terrain, region, localLayer, regionLocal);
        if (weight <= bestWeight)
        {
            continue;
        }
        bestWeight = weight;
        result.enabled = 1u;
        result.density = layer.glintDensity;
        result.microRoughness = layer.glintMicroRoughness;
        result.filterWidth = layer.glintFilterWidth;
        result.uvScale = layer.uvScale;
    }
    return result;
}

float3x3 TerrainBasis(float3 normalWS);

float3 TerrainRvtParallaxPosition(
    uint sampleFlags,
    uint terrainSetIndex,
    float3 positionWS,
    float3 dpdxWS,
    float3 dpdyWS,
    float3 normalWSBase,
    out bool applied)
{
    applied = false;
#if defined(TERRAIN_SECONDARY_HITS)
    if (!TERRAIN_HIT_IS_PRIMARY()) // The view below is the main camera's, which isn't where this ray came from.
    {
        return positionWS;
    }
#endif
    ConstantBuffer<TerrainFrameConstants> terrainFrame = ResourceDescriptorHeap[ResourceDescriptorIndex(Terrain::Frame)];
    const bool terrainGeometricDisplacementEnabled = (sampleFlags & TERRAIN_SAMPLE_GEOMETRIC_DISPLACEMENT) != 0u;
    if (terrainGeometricDisplacementEnabled ||
        terrainFrame.rvtEnabled == 0u ||
        terrainFrame.rvtForceDirect != 0u ||
        terrainFrame.parallax == 0u ||
        terrainFrame.parallaxHeightScale <= 0.0f)
    {
        return positionWS;
    }

    const float3 cameraDelta = terrainFrame.cameraPositionWS - positionWS;
    const float terrainViewDistance = length(cameraDelta);
    const float terrainParallaxFade = TerrainParallaxDistanceFade(
        terrainViewDistance,
        terrainFrame.parallaxFadeStart,
        terrainFrame.parallaxFadeEnd);
    if (terrainParallaxFade <= TERRAIN_PARALLAX_MIN_FADE)
    {
        return positionWS;
    }

    const float3 viewDir = cameraDelta * rcp(max(terrainViewDistance, 1.0e-5f));
    const float3x3 terrainBasis = TerrainBasis(normalWSBase);
    const float3 viewDirTS = TerrainParallaxViewDirectionTS(terrainBasis, viewDir);
    const float3 parallaxDirectionWS = terrainBasis[0] * viewDirTS.x + terrainBasis[1] * viewDirTS.y;
    const float2 parallaxDirection = TerrainXYDerivativeFromWorldDerivative(parallaxDirectionWS);

    const float2 baseTerrainXY = TerrainXYFromWorldPosition(positionWS);
    float localHeightScale = 0.0f;
    if (!TerrainRvtTrySampleHeightScaleFast(terrainSetIndex, positionWS, dpdxWS, dpdyWS, localHeightScale))
    {
        return positionWS;
    }

    const TerrainRvtSampleContext heightSampleContext = TerrainRvtLoadSampleContext(terrainSetIndex);
    const float heightToWorldScale =
        terrainFrame.parallaxHeightScale *
        terrainParallaxFade *
        rcp(max(heightSampleContext.terrain.parallaxUvScale, 1.0e-6f));
    if (heightToWorldScale <= 1.0e-5f)
    {
        return positionWS;
    }

    const bool terrainRvtTelemetryEnabled = TERRAIN_RVT_TELEMETRY_ENABLED(terrainFrame);
    const float2 heightTerrainXYDdx = TerrainRvtXYDerivativeFromWorldDerivative(dpdxWS);
    const float2 heightTerrainXYDdy = TerrainRvtXYDerivativeFromWorldDerivative(dpdyWS);
    const float centeredHeight = localHeightScale * 0.5f;
    const float2 rayPerBound = parallaxDirection * heightToWorldScale;

    TerrainRvtHeightPageCursor heightPageCursor;
    if (!TerrainRvtTryInitHeightPageCursor(
        heightSampleContext,
        heightTerrainXYDdx,
        heightTerrainXYDdy,
        terrainRvtTelemetryEnabled,
        heightPageCursor))
    {
        return positionWS;
    }

    const float rayLengthPixels = TerrainParallaxRayLengthPixels(rayPerBound * localHeightScale, heightTerrainXYDdx, heightTerrainXYDdy);
    TerrainParallaxMarch march = TerrainParallaxMarchBegin(localHeightScale, rayLengthPixels, clamp(terrainFrame.parallaxMaxSteps, 4u, 64u));
    [loop]
    while (!march.finished)
    {
        float height = 0.0f;
        TerrainRvtTrySampleHeightCursor(
            heightSampleContext,
            heightPageCursor,
            baseTerrainXY + rayPerBound * (march.bound - centeredHeight),
            terrainRvtTelemetryEnabled,
            height);
        TerrainParallaxMarchAdvance(march, height);
    }
    const float2 parallaxTerrainXY = baseTerrainXY + rayPerBound * (TerrainParallaxMarchResult(march) - centeredHeight);

    applied = true;
    return float3(parallaxTerrainXY.x, positionWS.y, -parallaxTerrainXY.y);
}

float TerrainSampleGeometricHeightInternal(uint terrainSetIndex, float3 positionWS, float3 dpdxWS, float3 dpdyWS, bool useRvt)
{
#if !defined(TERRAIN_RVT_GENERATION)
    if (useRvt)
    {
        ConstantBuffer<TerrainFrameConstants> terrainFrame = ResourceDescriptorHeap[ResourceDescriptorIndex(Terrain::Frame)];
        const bool telemetryEnabled = TERRAIN_RVT_TELEMETRY_ENABLED(terrainFrame);
        if (telemetryEnabled)
        {
            RWStructuredBuffer<TerrainRvtStats> stats = ResourceDescriptorHeap[OptionalResourceDescriptorIndex(Terrain::RvtStats)];
            InterlockedAdd(stats[0].heightFullSampleAttempts, 1u);
        }
        if (terrainFrame.rvtEnabled != 0u && terrainFrame.rvtForceDirect == 0u)
        {
            float rvtHeight = 0.0f;
            const TerrainRvtSampleContext ctx = TerrainRvtLoadSampleContext(terrainSetIndex);
            if (TerrainRvtTrySampleHeightContext(
                ctx,
                positionWS,
                TerrainRvtXYDerivativeFromWorldDerivative(dpdxWS),
                TerrainRvtXYDerivativeFromWorldDerivative(dpdyWS),
                telemetryEnabled,
                rvtHeight))
            {
                if (telemetryEnabled)
                {
                    RWStructuredBuffer<TerrainRvtStats> stats = ResourceDescriptorHeap[OptionalResourceDescriptorIndex(Terrain::RvtStats)];
                    InterlockedAdd(stats[0].heightFullSampleHits, 1u);
                }
                return rvtHeight;
            }
        }
        else if (telemetryEnabled)
        {
            RWStructuredBuffer<TerrainRvtStats> stats = ResourceDescriptorHeap[OptionalResourceDescriptorIndex(Terrain::RvtStats)];
            InterlockedAdd(stats[0].heightFallbacks, 1u);
            if (terrainFrame.rvtEnabled == 0u)
            {
                InterlockedAdd(stats[0].heightDisabledFallbacks, 1u);
            }
            else
            {
                InterlockedAdd(stats[0].heightForcedFallbacks, 1u);
            }
        }
    }
#endif

    StructuredBuffer<TerrainSetInfo> terrainSets = ResourceDescriptorHeap[ResourceDescriptorIndex(Terrain::Sets)];
    StructuredBuffer<TerrainLayerInfo> terrainLayers = ResourceDescriptorHeap[ResourceDescriptorIndex(Terrain::Layers)];
    StructuredBuffer<TerrainStochasticLayerInfo> terrainStochasticLayers = ResourceDescriptorHeap[ResourceDescriptorIndex(Terrain::StochasticLayers)];
    StructuredBuffer<TerrainLayerRefInfo> terrainLayerRefs = ResourceDescriptorHeap[ResourceDescriptorIndex(Terrain::LayerRefs)];
    StructuredBuffer<TerrainRegionInfo> terrainRegions = ResourceDescriptorHeap[ResourceDescriptorIndex(Terrain::Regions)];
    StructuredBuffer<uint> terrainWeightBlocks = ResourceDescriptorHeap[ResourceDescriptorIndex(Terrain::WeightBlocks)];
    ConstantBuffer<TerrainFrameConstants> terrainFrame = ResourceDescriptorHeap[ResourceDescriptorIndex(Terrain::Frame)];

    TerrainSetInfo terrain = terrainSets[terrainSetIndex];
    if (terrain.regionSizeWorld <= 0.0f ||
        terrain.regionCountX == 0u || terrain.regionCountY == 0u || terrain.layerCount == 0u)
    {
        return 0.0f;
    }

    float2 terrainXY = TerrainXYFromWorldPosition(positionWS);
    int2 regionCoord = int2(floor(terrainXY / terrain.regionSizeWorld));
    uint2 localRegion;
    localRegion.x = (uint)(regionCoord.x - terrain.minRegionX);
    localRegion.y = (uint)(regionCoord.y - terrain.minRegionY);
    if (regionCoord.x < terrain.minRegionX || regionCoord.y < terrain.minRegionY ||
        localRegion.x >= terrain.regionCountX || localRegion.y >= terrain.regionCountY)
    {
        return 0.0f;
    }

    uint regionIndex = terrain.regionBase + localRegion.y * terrain.regionCountX + localRegion.x;
    if (regionIndex >= terrain.regionBase + terrain.regionCount)
    {
        return 0.0f;
    }

    TerrainRegionInfo region = terrainRegions[regionIndex];
    if (region.layerRefCount == 0u || region.weightSampleSide < 2u)
    {
        return 0.0f;
    }

    float2 regionOrigin = float2(regionCoord) * terrain.regionSizeWorld;
    float2 regionLocal = terrainXY - regionOrigin;
    bool terrainStochasticSamplingEnabled = terrainFrame.stochasticSampling != 0u;
    bool terrainStochasticHeightEnabled =
        terrainStochasticSamplingEnabled &&
        terrainFrame.stochasticDiffuse != 0u;
    bool terrainGaussianStochasticEnabled = terrainStochasticHeightEnabled &&
        terrainFrame.gaussianStochastic != 0u;
    const float2 terrainXYDdx = TerrainXYDerivativeFromWorldDerivative(dpdxWS);
    const float2 terrainXYDdy = TerrainXYDerivativeFromWorldDerivative(dpdyWS);

    float heightSum = 0.0f;
    float weightSum = 0.0f;
    [loop]
    for (uint localLayer = 0u; localLayer < region.layerRefCount; ++localLayer)
    {
        float weight = TerrainInterpolateLayerWeight(terrainWeightBlocks, terrain, region, localLayer, regionLocal);
        if (weight <= 0.0001f)
        {
            continue;
        }

        uint layerRefIndex = terrain.layerRefBase + region.layerRefStart + localLayer;
        if (layerRefIndex >= terrain.layerRefBase + terrain.layerRefCount)
        {
            continue;
        }

        uint layerIndex = min(terrain.layerBase + terrainLayerRefs[layerRefIndex].layerIndex, terrain.layerBase + terrain.layerCount - 1u);
        TerrainLayerInfo layer = terrainLayers[layerIndex];
        TerrainRvtNoteUnboundLayer(layer);
        if (!TerrainCanSampleHeight(layer))
        {
            continue;
        }

        float2 layerUv = terrainXY * layer.uvScale;
        float2 layerUvDdx = terrainXYDdx * layer.uvScale;
        float2 layerUvDdy = terrainXYDdy * layer.uvScale;
        bool hasStochasticLayer = layer.stochasticLayerIndex != TERRAIN_INVALID_DESCRIPTOR;
        TerrainStochasticLayerInfo stochasticLayer = (TerrainStochasticLayerInfo)0;
        float contextScale = TERRAIN_DEFAULT_STOCHASTIC_SCALE;
        if (hasStochasticLayer)
        {
            stochasticLayer = terrainStochasticLayers[layer.stochasticLayerIndex];
            contextScale = max(stochasticLayer.stochasticScale, 0.001f);
        }

        bool hasStochasticContext = false;
        TerrainStochasticContext stochasticContext = (TerrainStochasticContext)0;
        float layerHeight = 1.0f;
        TerrainTrySampleLayerHeightFromMaterialContext(
            layer,
            stochasticLayer,
            hasStochasticLayer,
            terrainStochasticHeightEnabled,
            terrainGaussianStochasticEnabled,
            terrainStochasticHeightEnabled,
            contextScale,
            terrainFrame.stochasticBlendCurve,
            layerUv,
            layerUvDdx,
            layerUvDdy,
            hasStochasticContext,
            stochasticContext,
            layerHeight);
        heightSum += layerHeight * weight * max(layer.heightScale, 0.0f);
        weightSum += weight;
    }

    return weightSum > 1.0e-4f ? heightSum / weightSum : 0.0f;
}

float TerrainSampleGeometricHeight(uint terrainSetIndex, float3 positionWS)
{
    return TerrainSampleGeometricHeightInternal(terrainSetIndex, positionWS, 0.0f.xxx, 0.0f.xxx, true);
}

float TerrainSampleGeometricHeightGrad(uint terrainSetIndex, float3 positionWS, float3 dpdxWS, float3 dpdyWS)
{
    return TerrainSampleGeometricHeightInternal(terrainSetIndex, positionWS, dpdxWS, dpdyWS, true);
}

float TerrainSampleGeometricHeightDirect(uint terrainSetIndex, float3 positionWS)
{
    return TerrainSampleGeometricHeightInternal(terrainSetIndex, positionWS, 0.0f.xxx, 0.0f.xxx, false);
}

float TerrainSampleGeometricHeightDirectGrad(uint terrainSetIndex, float3 positionWS, float3 dpdxWS, float3 dpdyWS)
{
    return TerrainSampleGeometricHeightInternal(terrainSetIndex, positionWS, dpdxWS, dpdyWS, false);
}

float TerrainSampleGeometricHeightRvtOnlyOrDirectFallback(uint terrainSetIndex, float3 positionWS, float3 dpdxWS, float3 dpdyWS)
{
#if !defined(TERRAIN_RVT_GENERATION)
    ConstantBuffer<TerrainFrameConstants> terrainFrame = ResourceDescriptorHeap[ResourceDescriptorIndex(Terrain::Frame)];
    if (terrainFrame.rvtEnabled != 0u && terrainFrame.rvtForceDirect == 0u)
    {
        float rvtHeight = 0.0f;
        const TerrainRvtSampleContext ctx = TerrainRvtLoadSampleContext(terrainSetIndex);
        if (TerrainRvtTrySampleHeightContext(
            ctx,
            positionWS,
            TerrainRvtXYDerivativeFromWorldDerivative(dpdxWS),
            TerrainRvtXYDerivativeFromWorldDerivative(dpdyWS),
            TERRAIN_RVT_TELEMETRY_ENABLED(terrainFrame),
            rvtHeight))
        {
            return rvtHeight;
        }
    }
#endif

#if !TERRAIN_RVT_ENABLE_DIRECT_FALLBACK
    return 0.0f;
#else
    return TerrainSampleGeometricHeightDirectGrad(terrainSetIndex, positionWS, dpdxWS, dpdyWS);
#endif
}

void TerrainSampleGeometricHeightRvtOnlyOrDirectFallback3(
    uint terrainSetIndex,
    float3 position0WS,
    float3 position1WS,
    float3 position2WS,
    float3 dpdx0WS,
    float3 dpdy0WS,
    float3 dpdx1WS,
    float3 dpdy1WS,
    float3 dpdx2WS,
    float3 dpdy2WS,
    out float height0,
    out float height1,
    out float height2)
{
    height0 = 0.0f;
    height1 = 0.0f;
    height2 = 0.0f;

#if !defined(TERRAIN_RVT_GENERATION)
    ConstantBuffer<TerrainFrameConstants> terrainFrame = ResourceDescriptorHeap[ResourceDescriptorIndex(Terrain::Frame)];
    const bool rvtEnabled = terrainFrame.rvtEnabled != 0u && terrainFrame.rvtForceDirect == 0u;
    const bool telemetryEnabled = TERRAIN_RVT_TELEMETRY_ENABLED(terrainFrame);
    bool rvtHit0 = false;
    bool rvtHit1 = false;
    bool rvtHit2 = false;
    if (rvtEnabled)
    {
        const TerrainRvtSampleContext ctx = TerrainRvtLoadSampleContext(terrainSetIndex);
        const float2 terrainDdx0 = TerrainRvtXYDerivativeFromWorldDerivative(dpdx0WS);
        const float2 terrainDdy0 = TerrainRvtXYDerivativeFromWorldDerivative(dpdy0WS);
        const float2 terrainDdx1 = TerrainRvtXYDerivativeFromWorldDerivative(dpdx1WS);
        const float2 terrainDdy1 = TerrainRvtXYDerivativeFromWorldDerivative(dpdy1WS);
        const float2 terrainDdx2 = TerrainRvtXYDerivativeFromWorldDerivative(dpdx2WS);
        const float2 terrainDdy2 = TerrainRvtXYDerivativeFromWorldDerivative(dpdy2WS);
        const float footprintWorldSq0 = max(dot(terrainDdx0, terrainDdx0), dot(terrainDdy0, terrainDdy0));
        const float footprintWorldSq1 = max(dot(terrainDdx1, terrainDdx1), dot(terrainDdy1, terrainDdy1));
        const float footprintWorldSq2 = max(dot(terrainDdx2, terrainDdx2), dot(terrainDdy2, terrainDdy2));
        const float maxFootprintWorldSq = max(footprintWorldSq0, max(footprintWorldSq1, footprintWorldSq2));
        if (ctx.valid != 0u && ctx.terrainClipCount > 0u)
        {
            const uint sharedMip = TerrainRvtSelectClipForFootprintWorld(
                ctx.info,
                ctx.terrain,
                ctx.terrainClipCount,
                sqrt(max(maxFootprintWorldSq, 1.0e-8f)));
            StructuredBuffer<TerrainRvtClipInfo> clipInfos = ResourceDescriptorHeap[OptionalResourceDescriptorIndex(Terrain::RvtClipInfos)];
            const TerrainRvtClipInfo sharedClipInfo = clipInfos[TerrainRvtClipInfoIndex(ctx.info, terrainSetIndex, sharedMip)];
            TerrainRvtTrySampleHeightContextAtClipInfo3(
                ctx,
                sharedClipInfo,
                position0WS,
                position1WS,
                position2WS,
                telemetryEnabled,
                rvtHit0,
                rvtHit1,
                rvtHit2,
                height0,
                height1,
                height2);
        }
    }
#else
    const bool rvtHit0 = false;
    const bool rvtHit1 = false;
    const bool rvtHit2 = false;
#endif

#if TERRAIN_RVT_ENABLE_DIRECT_FALLBACK
    if (!rvtHit0)
    {
        height0 = TerrainSampleGeometricHeightDirectGrad(terrainSetIndex, position0WS, dpdx0WS, dpdy0WS);
    }
    if (!rvtHit1)
    {
        height1 = TerrainSampleGeometricHeightDirectGrad(terrainSetIndex, position1WS, dpdx1WS, dpdy1WS);
    }
    if (!rvtHit2)
    {
        height2 = TerrainSampleGeometricHeightDirectGrad(terrainSetIndex, position2WS, dpdx2WS, dpdy2WS);
    }
#endif
}

float3x3 TerrainBasis(float3 normalWS)
{
    float3 tangentWS = cross(float3(0.0f, 0.0f, -1.0f), normalWS);
    if (dot(tangentWS, tangentWS) < 1.0e-5f)
    {
        tangentWS = cross(float3(1.0f, 0.0f, 0.0f), normalWS);
    }
    tangentWS = normalize(tangentWS);
    float3 bitangentWS = normalize(cross(normalWS, tangentWS));
    return float3x3(tangentWS, bitangentWS, normalWS);
}

#if !defined(TERRAIN_RVT_GENERATION)
// The RVT's part of TerrainEvaluateSurface: on a hit, the surface from the RVT's pages (with the dominant glint layer's glint) and
// true; on a miss, the miss's debug state and false. skipDirect is true where the direct evaluation must not follow (a hit, or a
// miss while the direct fallback is compiled out).
bool TerrainTrySampleRvtSurface(
    uint sampleFlags,
    uint terrainSetIndex,
    in float3 positionWS,
    in float3 dpdxWS,
    in float3 dpdyWS,
    in float3 normalWSBase,
    in float3 vertexColor,
    inout TerrainSurface surface,
    out bool skipDirect)
{
    ConstantBuffer<TerrainFrameConstants> terrainFrame = ResourceDescriptorHeap[ResourceDescriptorIndex(Terrain::Frame)];
    TerrainRvtMaterialSample rvtSample;
    bool rvtParallaxApplied = false;
    const float3 rvtSamplePositionWS = TerrainRvtParallaxPosition(
        sampleFlags,
        terrainSetIndex,
        positionWS,
        dpdxWS,
        dpdyWS,
        normalWSBase,
        rvtParallaxApplied);
    if (TerrainRvtTrySampleMaterial(terrainSetIndex, rvtSamplePositionWS, dpdxWS, dpdyWS, normalWSBase, rvtSample))
    {
        surface.albedo = rvtSample.albedo * vertexColor;
        surface.normalWS = rvtSample.normalWS;
        surface.metallic = rvtSample.metallic;
        surface.dielectricF0 = rvtSample.dielectricF0;
        surface.roughness = rvtSample.roughness;
        surface.ambientOcclusion = rvtSample.ambientOcclusion;
        surface.opacity = 1.0f;
        surface.emissive = 0.0f.xxx;
#if !defined(TERRAIN_SECONDARY_HITS)
        TerrainGlintSample rvtGlint = TerrainSampleDominantGlint(terrainSetIndex, rvtSamplePositionWS);
        TerrainSetSurfaceGlint(surface, rvtGlint, rvtSamplePositionWS, dpdxWS, dpdyWS);
#endif
        surface.rvtDebugFlags = 0x3u;
        surface.rvtRequestedMip = rvtSample.requestedMip;
        surface.rvtResidentMip = rvtSample.residentMip;
        surface.rvtPageTableIndex = rvtSample.residentPageTableIndex;
        surface.rvtPhysicalPageIndex = rvtSample.physicalPageIndex;
        surface.rvtAtlasPoolIndex = rvtSample.atlasPoolIndex;
        surface.rvtOwnerPageTableIndex = rvtSample.ownerPageTableIndex;
        surface.rvtFallbackReason = rvtSample.fallbackReason;
        surface.rvtPageCoord = rvtSample.pageCoord;
        surface.rvtPageUv = rvtSample.pageUv;
        surface.rvtAtlasUv = rvtSample.atlasUv;
        surface.rvtPhysicalTileUv = rvtSample.physicalTileUv;
        surface.rvtSampleAlbedo = rvtSample.albedo;
        surface.rvtSampleAlbedoPoint = rvtSample.albedoPoint;
        surface.rvtSampleNormal = rvtSample.normalTS;
        surface.rvtSampleMaterial = float3(rvtSample.roughness, rvtSample.metallic, rvtSample.ambientOcclusion);
        surface.rvtHeightScale = rvtSample.heightScale;
        surface.rvtLocal = rvtSample.local;
        surface.rvtTerrainClipCount = rvtSample.terrainClipCount;
        if (terrainFrame.debugGeometricHeight != 0u)
        {
            surface.geometricHeightDebug = saturate(
                TerrainSampleGeometricHeightRvtOnlyOrDirectFallback(
                    terrainSetIndex,
                    rvtSamplePositionWS,
                    dpdxWS,
                    dpdyWS));
        }
        surface.parallaxApplied = rvtParallaxApplied ? 1u : surface.parallaxApplied;
        skipDirect = true;
        return true;
    }
    if (terrainFrame.rvtEnabled != 0u)
    {
        surface.rvtDebugFlags = 0x1u;
    }
    surface.rvtFallbackReason = rvtSample.fallbackReason;
    surface.rvtRequestedMip = rvtSample.requestedMip;
    surface.rvtResidentMip = rvtSample.residentMip;
    surface.rvtPageTableIndex = rvtSample.residentPageTableIndex;
    surface.rvtPhysicalPageIndex = rvtSample.physicalPageIndex;
    surface.rvtAtlasPoolIndex = rvtSample.atlasPoolIndex;
    surface.rvtOwnerPageTableIndex = rvtSample.ownerPageTableIndex;
    surface.rvtPageCoord = rvtSample.pageCoord;
    surface.rvtPageUv = rvtSample.pageUv;
    surface.rvtAtlasUv = rvtSample.atlasUv;
    surface.rvtPhysicalTileUv = rvtSample.physicalTileUv;
    surface.rvtSampleAlbedo = rvtSample.albedo;
    surface.rvtSampleAlbedoPoint = rvtSample.albedoPoint;
    surface.rvtSampleNormal = rvtSample.normalTS;
    surface.rvtSampleMaterial = float3(rvtSample.roughness, rvtSample.metallic, rvtSample.ambientOcclusion);
    surface.rvtHeightScale = rvtSample.heightScale;
    surface.rvtLocal = rvtSample.local;
    surface.rvtTerrainClipCount = rvtSample.terrainClipCount;
#if TERRAIN_RVT_ENABLE_DIRECT_FALLBACK
    skipDirect = false;
#else
    skipDirect = true;
#endif
    return false;
}
#endif

// What the direct evaluation of one sample shares between its layers: the set, the region under the sample, the terrain
// coordinate and its gradients, and the frame's switches (TerrainBuildLayerContext).
struct TerrainLayerContext
{
    TerrainSetInfo terrain;
    TerrainRegionInfo region;
    float2 terrainXY;
    float2 regionLocal;
    float2 terrainXYDdx;
    float2 terrainXYDdy;
    float3x3 basis;
    float3 viewDir;
    float parallaxFade;
    bool parallax;
    uint parallaxMaxSteps;
    float parallaxHeightScale;
    bool stochasticDiffuse;
    bool stochasticNormal;
    bool stochasticHeight;
    bool gaussian;
    bool derivativeNormals;
    float blendCurve;
};

// One layer of the region at the sample (TerrainSampleLayer): its interpolated paint weight and its material, unblended. normalTS
// is in the terrain basis (TerrainLayerContext::basis).
struct TerrainLayerSample
{
    float weight;
    uint flags;
    float3 baseColor;
    float3 normalTS;
    float roughness;
    float metallic;
    float dielectricF0;
    float ambientOcclusion;
    bool hasHeight;
    float height;
    float heightScale;
    float glintDensity;
    float glintMicroRoughness;
    float glintFilterWidth;
    float uvScale;
    bool parallaxApplied;
};

// The sample's layer context: false where the set or the region under positionWS has no layers (the evaluation leaves the
// surface as it is). sampleFlags: TERRAIN_SAMPLE_* (terrain.hlsli).
bool TerrainBuildLayerContext(
    uint sampleFlags,
    uint terrainSetIndex,
    in float3 positionWS,
    in float3 dpdxWS,
    in float3 dpdyWS,
    in float3 normalWSBase,
    out TerrainLayerContext ctx)
{
    ctx = (TerrainLayerContext)0;
    ConstantBuffer<TerrainFrameConstants> terrainFrame = ResourceDescriptorHeap[ResourceDescriptorIndex(Terrain::Frame)];
    StructuredBuffer<TerrainSetInfo> terrainSets = ResourceDescriptorHeap[ResourceDescriptorIndex(Terrain::Sets)];
    StructuredBuffer<TerrainRegionInfo> terrainRegions = ResourceDescriptorHeap[ResourceDescriptorIndex(Terrain::Regions)];

    TerrainSetInfo terrain = terrainSets[terrainSetIndex];
    bool terrainStochasticSamplingEnabled = terrainFrame.stochasticSampling != 0u;
    bool terrainStochasticDiffuseEnabled = terrainStochasticSamplingEnabled && terrainFrame.stochasticDiffuse != 0u;
    bool terrainStochasticNormalEnabled = terrainStochasticSamplingEnabled && terrainFrame.stochasticNormal != 0u;
    bool terrainStochasticHeightEnabled = terrainStochasticDiffuseEnabled;
    bool terrainGaussianStochasticEnabled = terrainStochasticSamplingEnabled &&
        terrainFrame.gaussianStochastic != 0u;
    bool terrainStochasticDerivativeNormalsEnabled = terrainStochasticNormalEnabled &&
        terrainFrame.stochasticDerivativeNormals != 0u;
    const bool terrainGeometricDisplacementEnabled = (sampleFlags & TERRAIN_SAMPLE_GEOMETRIC_DISPLACEMENT) != 0u;
    bool terrainParallaxEnabled = !terrainGeometricDisplacementEnabled &&
        terrainFrame.parallax != 0u &&
        terrainFrame.parallaxHeightScale > 0.0f;
#if defined(TERRAIN_SECONDARY_HITS)
    terrainParallaxEnabled = terrainParallaxEnabled && TERRAIN_HIT_IS_PRIMARY();
    // Bounce hits take each layer with one tap: stochastic tiling only hides repetition on screen, and three taps per layer
    // measured 0.23 ms of 14.2 at the saved camera, for direct fallbacks alone.
    if (!TERRAIN_HIT_IS_PRIMARY())
    {
        terrainStochasticSamplingEnabled = false;
        terrainStochasticDiffuseEnabled = false;
        terrainStochasticNormalEnabled = false;
        terrainStochasticHeightEnabled = false;
        terrainGaussianStochasticEnabled = false;
        terrainStochasticDerivativeNormalsEnabled = false;
    }
#endif
    if (terrain.regionSizeWorld <= 0.0f ||
        terrain.regionCountX == 0u || terrain.regionCountY == 0u || terrain.layerCount == 0u)
    {
        return false;
    }

    float2 terrainXY = TerrainXYFromWorldPosition(positionWS);
    int2 regionCoord = int2(floor(terrainXY / terrain.regionSizeWorld));
    uint2 localRegion;
    localRegion.x = (uint)(regionCoord.x - terrain.minRegionX);
    localRegion.y = (uint)(regionCoord.y - terrain.minRegionY);
    if (regionCoord.x < terrain.minRegionX || regionCoord.y < terrain.minRegionY ||
        localRegion.x >= terrain.regionCountX || localRegion.y >= terrain.regionCountY)
    {
        return false;
    }

    uint regionIndex = terrain.regionBase + localRegion.y * terrain.regionCountX + localRegion.x;
    if (regionIndex >= terrain.regionBase + terrain.regionCount)
    {
        return false;
    }
    TerrainRegionInfo region = terrainRegions[regionIndex];
    if (region.layerRefCount == 0u || region.weightSampleSide < 2u)
    {
        return false;
    }

    ctx.terrain = terrain;
    ctx.region = region;
    ctx.terrainXY = terrainXY;
    ctx.regionLocal = terrainXY - float2(regionCoord) * terrain.regionSizeWorld;
    ctx.terrainXYDdx = TerrainXYDerivativeFromWorldDerivative(dpdxWS);
    ctx.terrainXYDdy = TerrainXYDerivativeFromWorldDerivative(dpdyWS);
    ctx.basis = TerrainBasis(normalWSBase);
    ctx.parallaxMaxSteps = clamp(terrainFrame.parallaxMaxSteps, 4u, 64u);
    ctx.parallaxHeightScale = terrainFrame.parallaxHeightScale;
    ctx.stochasticDiffuse = terrainStochasticDiffuseEnabled;
    ctx.stochasticNormal = terrainStochasticNormalEnabled;
    ctx.stochasticHeight = terrainStochasticHeightEnabled;
    ctx.gaussian = terrainGaussianStochasticEnabled;
    ctx.derivativeNormals = terrainStochasticDerivativeNormalsEnabled;
    ctx.blendCurve = terrainFrame.stochasticBlendCurve;
    ctx.parallaxFade = 0.0f;
    ctx.viewDir = 0.0f.xxx;
    if (terrainParallaxEnabled)
    {
        float3 cameraDelta = terrainFrame.cameraPositionWS - positionWS;
        float terrainViewDistance = length(cameraDelta);
        ctx.viewDir = cameraDelta * rcp(max(terrainViewDistance, 1.0e-5f));
        ctx.parallaxFade = TerrainParallaxDistanceFade(
            terrainViewDistance,
            terrainFrame.parallaxFadeStart,
            terrainFrame.parallaxFadeEnd);
        terrainParallaxEnabled = ctx.parallaxFade > TERRAIN_PARALLAX_MIN_FADE;
    }
    ctx.parallax = terrainParallaxEnabled;
    return true;
}

// The region's localLayer'th layer at the sample: false (weight 0) where its paint weight is negligible or its reference is out of
// range. Its textures are sampled through the host (terrain.textures), which accumulates into feedback.
bool TerrainSampleLayer(TerrainLayerContext ctx, uint localLayer, inout TerrainHostFeedback feedback, out TerrainLayerSample o)
{
    o = (TerrainLayerSample)0;
    o.normalTS = float3(0.0f, 0.0f, 1.0f);
    if (localLayer >= ctx.region.layerRefCount)
    {
        return false;
    }
    StructuredBuffer<TerrainLayerInfo> terrainLayers = ResourceDescriptorHeap[ResourceDescriptorIndex(Terrain::Layers)];
    StructuredBuffer<TerrainStochasticLayerInfo> terrainStochasticLayers = ResourceDescriptorHeap[ResourceDescriptorIndex(Terrain::StochasticLayers)];
    StructuredBuffer<TerrainLayerRefInfo> terrainLayerRefs = ResourceDescriptorHeap[ResourceDescriptorIndex(Terrain::LayerRefs)];
    StructuredBuffer<uint> terrainWeightBlocks = ResourceDescriptorHeap[ResourceDescriptorIndex(Terrain::WeightBlocks)];
    const TerrainSetInfo terrain = ctx.terrain;

    float weight = TerrainInterpolateLayerWeight(terrainWeightBlocks, terrain, ctx.region, localLayer, ctx.regionLocal);
    if (weight <= 0.0001f)
    {
        return false;
    }
    uint layerRefIndex = terrain.layerRefBase + ctx.region.layerRefStart + localLayer;
    if (layerRefIndex >= terrain.layerRefBase + terrain.layerRefCount)
    {
        return false;
    }
    uint layerIndex = min(terrain.layerBase + terrainLayerRefs[layerRefIndex].layerIndex, terrain.layerBase + terrain.layerCount - 1u);
    TerrainLayerInfo layer = terrainLayers[layerIndex];
    TerrainRvtNoteUnboundLayer(layer);
    o.weight = weight;
    o.flags = layer.flags;
    o.uvScale = layer.uvScale;
    o.glintDensity = layer.glintDensity;
    o.glintMicroRoughness = layer.glintMicroRoughness;
    o.glintFilterWidth = layer.glintFilterWidth;
    o.heightScale = max(layer.heightScale, 0.0f);
    float2 layerUv = ctx.terrainXY * layer.uvScale;
    float2 layerDUdx = ctx.terrainXYDdx * layer.uvScale;
    float2 layerDUdy = ctx.terrainXYDdy * layer.uvScale;
    bool hasStochasticLayer = layer.stochasticLayerIndex != TERRAIN_INVALID_DESCRIPTOR;
    TerrainStochasticLayerInfo stochasticLayer = (TerrainStochasticLayerInfo)0;
    float contextScale = TERRAIN_DEFAULT_STOCHASTIC_SCALE;
    if (hasStochasticLayer)
    {
        stochasticLayer = terrainStochasticLayers[layer.stochasticLayerIndex];
        contextScale = max(stochasticLayer.stochasticScale, 0.001f);
    }
    if (ctx.parallax && weight >= TERRAIN_PARALLAX_MIN_LAYER_WEIGHT && TerrainCanSampleHeight(layer))
    {
        float layerHeightScale = ctx.parallaxHeightScale * ctx.parallaxFade * max(layer.heightScale, 0.0f);
        layerUv = TerrainParallaxCoords(
            layer,
            stochasticLayer,
            hasStochasticLayer,
            ctx.stochasticHeight,
            ctx.gaussian,
            ctx.stochasticHeight,
            contextScale,
            ctx.blendCurve,
            ctx.basis,
            layerUv,
            ctx.viewDir,
            layerHeightScale,
            ctx.parallaxMaxSteps,
            layerDUdx,
            layerDUdy);
        o.parallaxApplied = true;
    }
    bool wantsDerivativeNormalContext = ctx.derivativeNormals &&
        layer.normalTextureIndex != TERRAIN_INVALID_DESCRIPTOR &&
        layer.normalSamplerIndex != TERRAIN_INVALID_DESCRIPTOR;
    bool wantsDirectDiffuseContext = ctx.stochasticDiffuse &&
        layer.diffuseTextureIndex != TERRAIN_INVALID_DESCRIPTOR &&
        layer.diffuseSamplerIndex != TERRAIN_INVALID_DESCRIPTOR;
    bool wantsGaussianStochasticContext =
        ctx.gaussian &&
        (ctx.stochasticDiffuse || ctx.stochasticNormal) &&
        hasStochasticLayer;
    bool wantsHeightContext = ctx.stochasticHeight && TerrainCanSampleHeight(layer);
    bool wantsStochasticContext =
        wantsDirectDiffuseContext ||
        wantsGaussianStochasticContext ||
        wantsDerivativeNormalContext ||
        wantsHeightContext;
    bool hasStochasticContext = false;
    TerrainStochasticContext stochasticContext = (TerrainStochasticContext)0;
    if (wantsStochasticContext)
    {
        hasStochasticContext = TerrainTryBuildLayerStochasticContext(
            layer,
            layerUv,
            layerDUdx,
            layerDUdy,
            contextScale,
            ctx.blendCurve,
            stochasticContext);
    }

    float layerHeight = 1.0f;
    o.hasHeight = TerrainTrySampleLayerHeightFromMaterialContext(
        layer,
        stochasticLayer,
        hasStochasticLayer,
        ctx.stochasticHeight,
        ctx.gaussian,
        ctx.stochasticHeight,
        contextScale,
        ctx.blendCurve,
        layerUv,
        layerDUdx,
        layerDUdy,
        hasStochasticContext,
        stochasticContext,
        layerHeight);
    o.height = layerHeight;

    float3 layerBaseColor = layer.fallbackColor.rgb;
    if (ctx.stochasticDiffuse &&
        !ctx.gaussian &&
        hasStochasticContext &&
        layer.diffuseTextureIndex != TERRAIN_INVALID_DESCRIPTOR &&
        layer.diffuseSamplerIndex != TERRAIN_INVALID_DESCRIPTOR)
    {
        Texture2D<float4> diffuseTex = ResourceDescriptorHeap[NonUniformResourceIndex(layer.diffuseTextureIndex)];
        SamplerState diffuseSampler = SamplerDescriptorHeap[NonUniformResourceIndex(layer.diffuseSamplerIndex)];
        layerBaseColor = TerrainSampleMikkelsenDiffuse(diffuseTex, diffuseSampler, layer.diffuseStreamingTextureID, stochasticContext);
    }
    else if (ctx.stochasticDiffuse &&
        ctx.gaussian &&
        hasStochasticLayer &&
        hasStochasticContext &&
        (stochasticLayer.diffuseFlags & TERRAIN_STOCHASTIC_FLAG_DIFFUSE) != 0u &&
        layer.diffuseSamplerIndex != TERRAIN_INVALID_DESCRIPTOR &&
        stochasticLayer.diffuseGaussianTextureIndex != TERRAIN_INVALID_DESCRIPTOR &&
        stochasticLayer.diffuseInverseLutTextureIndex != TERRAIN_INVALID_DESCRIPTOR &&
        stochasticLayer.diffuseInverseLutSamplerIndex != TERRAIN_INVALID_DESCRIPTOR)
    {
        SamplerState stochasticTextureSampler = SamplerDescriptorHeap[NonUniformResourceIndex(layer.diffuseSamplerIndex)];
        layerBaseColor = TerrainSampleStochasticDiffuse(stochasticLayer, stochasticContext, stochasticTextureSampler);
    }
    else if (layer.diffuseTextureIndex != TERRAIN_INVALID_DESCRIPTOR && layer.diffuseSamplerIndex != TERRAIN_INVALID_DESCRIPTOR)
    {
        Texture2D<float4> diffuseTex = ResourceDescriptorHeap[NonUniformResourceIndex(layer.diffuseTextureIndex)];
        SamplerState diffuseSampler = SamplerDescriptorHeap[NonUniformResourceIndex(layer.diffuseSamplerIndex)];
        layerBaseColor = TerrainHostSampleGrad(diffuseTex, diffuseSampler, layer.diffuseStreamingTextureID, layerUv, layerDUdx, layerDUdy, feedback).rgb;
    }
    o.baseColor = layerBaseColor;

    o.roughness = 0.9f;
    o.metallic = 0.0f;
    o.dielectricF0 = TERRAIN_DEFAULT_DIELECTRIC_F0;
    o.ambientOcclusion = 1.0f;
    if ((layer.flags & TERRAIN_LAYER_FLAG_PBR) != 0u &&
        layer.rmaosTextureIndex != TERRAIN_INVALID_DESCRIPTOR &&
        layer.rmaosSamplerIndex != TERRAIN_INVALID_DESCRIPTOR)
    {
        Texture2D<float4> rmaosTex = ResourceDescriptorHeap[NonUniformResourceIndex(layer.rmaosTextureIndex)];
        SamplerState rmaosSampler = SamplerDescriptorHeap[NonUniformResourceIndex(layer.rmaosSamplerIndex)];
        float4 rmaos = TerrainHostSampleGrad(rmaosTex, rmaosSampler, layer.rmaosStreamingTextureID, layerUv, layerDUdx, layerDUdy, feedback);
        o.roughness = clamp(rmaos.r * max(layer.roughnessScale, 0.0f), 0.04f, 1.0f);
        o.metallic = saturate(rmaos.g);
        o.dielectricF0 = TerrainLayerDielectricF0(rmaos.a, layer.specularLevel);
        o.ambientOcclusion = saturate(rmaos.b);
    }

    if (ctx.derivativeNormals &&
        hasStochasticContext &&
        layer.normalTextureIndex != TERRAIN_INVALID_DESCRIPTOR &&
        layer.normalSamplerIndex != TERRAIN_INVALID_DESCRIPTOR)
    {
        Texture2D<float4> normalTex = ResourceDescriptorHeap[NonUniformResourceIndex(layer.normalTextureIndex)];
        SamplerState normalSampler = SamplerDescriptorHeap[NonUniformResourceIndex(layer.normalSamplerIndex)];
        o.normalTS = TerrainSampleStochasticNormalDerivative(normalTex, normalSampler, layer.normalStreamingTextureID, stochasticContext, layer.normalChannels);
    }
    else if (ctx.stochasticNormal &&
        ctx.gaussian &&
        hasStochasticLayer &&
        hasStochasticContext &&
        (stochasticLayer.normalFlags & TERRAIN_STOCHASTIC_FLAG_NORMAL) != 0u &&
        (layer.normalSamplerIndex != TERRAIN_INVALID_DESCRIPTOR || layer.diffuseSamplerIndex != TERRAIN_INVALID_DESCRIPTOR) &&
        stochasticLayer.normalGaussianTextureIndex != TERRAIN_INVALID_DESCRIPTOR &&
        stochasticLayer.normalInverseLutTextureIndex != TERRAIN_INVALID_DESCRIPTOR &&
        stochasticLayer.normalInverseLutSamplerIndex != TERRAIN_INVALID_DESCRIPTOR)
    {
        uint normalSampleSamplerIndex = layer.normalSamplerIndex != TERRAIN_INVALID_DESCRIPTOR
            ? layer.normalSamplerIndex
            : layer.diffuseSamplerIndex;
        SamplerState stochasticTextureSampler = SamplerDescriptorHeap[NonUniformResourceIndex(normalSampleSamplerIndex)];
        o.normalTS = TerrainSampleStochasticNormal(stochasticLayer, stochasticContext, stochasticTextureSampler);
    }
    else if (layer.normalTextureIndex != TERRAIN_INVALID_DESCRIPTOR && layer.normalSamplerIndex != TERRAIN_INVALID_DESCRIPTOR)
    {
        Texture2D<float4> normalTex = ResourceDescriptorHeap[NonUniformResourceIndex(layer.normalTextureIndex)];
        SamplerState normalSampler = SamplerDescriptorHeap[NonUniformResourceIndex(layer.normalSamplerIndex)];
        o.normalTS = TerrainDecodeNormal(
            TerrainHostSampleGrad(normalTex, normalSampler, layer.normalStreamingTextureID, layerUv, layerDUdx, layerDUdy, feedback),
            layer.normalChannels);
    }
    return true;
}

// A layer's paint weight and ambient occlusion alone (its rmaos texture's blue at the layer's UV, without parallax or stochastic
// tiling): for a blend that keeps occlusion apart from the surface. False (weight 0, occlusion 1) as TerrainSampleLayer.
bool TerrainSampleLayerOcclusion(TerrainLayerContext ctx, uint localLayer, inout TerrainHostFeedback feedback, out float weight, out float occlusion)
{
    weight = 0.0f;
    occlusion = 1.0f;
    if (localLayer >= ctx.region.layerRefCount)
    {
        return false;
    }
    StructuredBuffer<TerrainLayerInfo> terrainLayers = ResourceDescriptorHeap[ResourceDescriptorIndex(Terrain::Layers)];
    StructuredBuffer<TerrainLayerRefInfo> terrainLayerRefs = ResourceDescriptorHeap[ResourceDescriptorIndex(Terrain::LayerRefs)];
    StructuredBuffer<uint> terrainWeightBlocks = ResourceDescriptorHeap[ResourceDescriptorIndex(Terrain::WeightBlocks)];
    const TerrainSetInfo terrain = ctx.terrain;
    const float w = TerrainInterpolateLayerWeight(terrainWeightBlocks, terrain, ctx.region, localLayer, ctx.regionLocal);
    const uint layerRefIndex = terrain.layerRefBase + ctx.region.layerRefStart + localLayer;
    if (w <= 0.0001f || layerRefIndex >= terrain.layerRefBase + terrain.layerRefCount)
    {
        return false;
    }
    const uint layerIndex = min(terrain.layerBase + terrainLayerRefs[layerRefIndex].layerIndex, terrain.layerBase + terrain.layerCount - 1u);
    const TerrainLayerInfo layer = terrainLayers[layerIndex];
    weight = w;
    if ((layer.flags & TERRAIN_LAYER_FLAG_PBR) != 0u &&
        layer.rmaosTextureIndex != TERRAIN_INVALID_DESCRIPTOR &&
        layer.rmaosSamplerIndex != TERRAIN_INVALID_DESCRIPTOR)
    {
        Texture2D<float4> rmaosTex = ResourceDescriptorHeap[NonUniformResourceIndex(layer.rmaosTextureIndex)];
        SamplerState rmaosSampler = SamplerDescriptorHeap[NonUniformResourceIndex(layer.rmaosSamplerIndex)];
        occlusion = saturate(TerrainHostSampleGrad(rmaosTex, rmaosSampler, layer.rmaosStreamingTextureID, ctx.terrainXY * layer.uvScale,
            ctx.terrainXYDdx * layer.uvScale, ctx.terrainXYDdy * layer.uvScale, feedback).b);
    }
    return true;
}

// Evaluates terrain set terrainSetIndex at positionWS (RVT first, then direct evaluation), writing the surface's material
// parameters. Fields it does not reach keep the caller's values: a host copies its own defaults in and the result out.
// sampleFlags: TERRAIN_SAMPLE_* (terrain.hlsli). TerrainTrySampleRvtSurface, TerrainBuildLayerContext and TerrainSampleLayer compute
// the same per layer for a host's own blend; this function keeps its own copy of their code, because built on them it cost SaveLab's
// terrain pose +19% of EvaluateMaterialGroupsPass (1.47 against 1.23 ms; DXC's code for the layer loop over the context struct).
// Change both together.
void TerrainEvaluateSurface(
    uint sampleFlags,
    uint terrainSetIndex,
    in float3 positionWS,
    in float3 dpdxWS,
    in float3 dpdyWS,
    in float3 normalWSBase,
    in float3 vertexColor,
    inout TerrainSurface surface)
{

    ConstantBuffer<TerrainFrameConstants> terrainFrame = ResourceDescriptorHeap[ResourceDescriptorIndex(Terrain::Frame)];

#if !defined(TERRAIN_RVT_GENERATION)
    TerrainRvtMaterialSample rvtSample;
    bool rvtParallaxApplied = false;
    const float3 rvtSamplePositionWS = TerrainRvtParallaxPosition(
        sampleFlags,
        terrainSetIndex,
        positionWS,
        dpdxWS,
        dpdyWS,
        normalWSBase,
        rvtParallaxApplied);
    if (TerrainRvtTrySampleMaterial(terrainSetIndex, rvtSamplePositionWS, dpdxWS, dpdyWS, normalWSBase, rvtSample))
    {
        surface.albedo = rvtSample.albedo * vertexColor;
        surface.normalWS = rvtSample.normalWS;
        surface.metallic = rvtSample.metallic;
        surface.dielectricF0 = rvtSample.dielectricF0;
        surface.roughness = rvtSample.roughness;
        surface.ambientOcclusion = rvtSample.ambientOcclusion;
        surface.opacity = 1.0f;
        surface.emissive = 0.0f.xxx;
#if !defined(TERRAIN_SECONDARY_HITS)
        TerrainGlintSample rvtGlint = TerrainSampleDominantGlint(terrainSetIndex, rvtSamplePositionWS);
        TerrainSetSurfaceGlint(surface, rvtGlint, rvtSamplePositionWS, dpdxWS, dpdyWS);
#endif
        surface.rvtDebugFlags = 0x3u;
        surface.rvtRequestedMip = rvtSample.requestedMip;
        surface.rvtResidentMip = rvtSample.residentMip;
        surface.rvtPageTableIndex = rvtSample.residentPageTableIndex;
        surface.rvtPhysicalPageIndex = rvtSample.physicalPageIndex;
        surface.rvtAtlasPoolIndex = rvtSample.atlasPoolIndex;
        surface.rvtOwnerPageTableIndex = rvtSample.ownerPageTableIndex;
        surface.rvtFallbackReason = rvtSample.fallbackReason;
        surface.rvtPageCoord = rvtSample.pageCoord;
        surface.rvtPageUv = rvtSample.pageUv;
        surface.rvtAtlasUv = rvtSample.atlasUv;
        surface.rvtPhysicalTileUv = rvtSample.physicalTileUv;
        surface.rvtSampleAlbedo = rvtSample.albedo;
        surface.rvtSampleAlbedoPoint = rvtSample.albedoPoint;
        surface.rvtSampleNormal = rvtSample.normalTS;
        surface.rvtSampleMaterial = float3(rvtSample.roughness, rvtSample.metallic, rvtSample.ambientOcclusion);
        surface.rvtHeightScale = rvtSample.heightScale;
        surface.rvtLocal = rvtSample.local;
        surface.rvtTerrainClipCount = rvtSample.terrainClipCount;
        if (terrainFrame.debugGeometricHeight != 0u)
        {
            surface.geometricHeightDebug = saturate(
                TerrainSampleGeometricHeightRvtOnlyOrDirectFallback(
                    terrainSetIndex,
                    rvtSamplePositionWS,
                    dpdxWS,
                    dpdyWS));
        }
        surface.parallaxApplied = rvtParallaxApplied ? 1u : surface.parallaxApplied;
        return;
    }
    else
    {
        if (terrainFrame.rvtEnabled != 0u)
        {
            surface.rvtDebugFlags = 0x1u;
        }
        surface.rvtFallbackReason = rvtSample.fallbackReason;
        surface.rvtRequestedMip = rvtSample.requestedMip;
        surface.rvtResidentMip = rvtSample.residentMip;
        surface.rvtPageTableIndex = rvtSample.residentPageTableIndex;
        surface.rvtPhysicalPageIndex = rvtSample.physicalPageIndex;
        surface.rvtAtlasPoolIndex = rvtSample.atlasPoolIndex;
        surface.rvtOwnerPageTableIndex = rvtSample.ownerPageTableIndex;
        surface.rvtPageCoord = rvtSample.pageCoord;
        surface.rvtPageUv = rvtSample.pageUv;
        surface.rvtAtlasUv = rvtSample.atlasUv;
        surface.rvtPhysicalTileUv = rvtSample.physicalTileUv;
        surface.rvtSampleAlbedo = rvtSample.albedo;
        surface.rvtSampleAlbedoPoint = rvtSample.albedoPoint;
        surface.rvtSampleNormal = rvtSample.normalTS;
        surface.rvtSampleMaterial = float3(rvtSample.roughness, rvtSample.metallic, rvtSample.ambientOcclusion);
        surface.rvtHeightScale = rvtSample.heightScale;
        surface.rvtLocal = rvtSample.local;
        surface.rvtTerrainClipCount = rvtSample.terrainClipCount;
#if !TERRAIN_RVT_ENABLE_DIRECT_FALLBACK
        return;
#endif
    }
#endif

    StructuredBuffer<TerrainSetInfo> terrainSets = ResourceDescriptorHeap[ResourceDescriptorIndex(Terrain::Sets)];
    StructuredBuffer<TerrainLayerInfo> terrainLayers = ResourceDescriptorHeap[ResourceDescriptorIndex(Terrain::Layers)];
    StructuredBuffer<TerrainStochasticLayerInfo> terrainStochasticLayers = ResourceDescriptorHeap[ResourceDescriptorIndex(Terrain::StochasticLayers)];
    StructuredBuffer<TerrainLayerRefInfo> terrainLayerRefs = ResourceDescriptorHeap[ResourceDescriptorIndex(Terrain::LayerRefs)];
    StructuredBuffer<TerrainRegionInfo> terrainRegions = ResourceDescriptorHeap[ResourceDescriptorIndex(Terrain::Regions)];
    StructuredBuffer<uint> terrainWeightBlocks = ResourceDescriptorHeap[ResourceDescriptorIndex(Terrain::WeightBlocks)];

    TerrainSetInfo terrain = terrainSets[terrainSetIndex];
    bool terrainStochasticSamplingEnabled = terrainFrame.stochasticSampling != 0u;
    bool terrainStochasticDiffuseEnabled = terrainStochasticSamplingEnabled && terrainFrame.stochasticDiffuse != 0u;
    bool terrainStochasticNormalEnabled = terrainStochasticSamplingEnabled && terrainFrame.stochasticNormal != 0u;
    bool terrainStochasticHeightEnabled = terrainStochasticDiffuseEnabled;
    bool terrainGaussianStochasticEnabled = terrainStochasticSamplingEnabled &&
        terrainFrame.gaussianStochastic != 0u;
    bool terrainStochasticDerivativeNormalsEnabled = terrainStochasticNormalEnabled &&
        terrainFrame.stochasticDerivativeNormals != 0u;
    const bool terrainGeometricDisplacementEnabled = (sampleFlags & TERRAIN_SAMPLE_GEOMETRIC_DISPLACEMENT) != 0u;
    bool terrainParallaxEnabled = !terrainGeometricDisplacementEnabled &&
        terrainFrame.parallax != 0u &&
        terrainFrame.parallaxHeightScale > 0.0f;
#if defined(TERRAIN_SECONDARY_HITS)
    terrainParallaxEnabled = terrainParallaxEnabled && TERRAIN_HIT_IS_PRIMARY();
    // Bounce hits take each layer with one tap: stochastic tiling only hides repetition on screen, and three taps per layer
    // measured 0.23 ms of 14.2 at the saved camera, for direct fallbacks alone.
    if (!TERRAIN_HIT_IS_PRIMARY())
    {
        terrainStochasticSamplingEnabled = false;
        terrainStochasticDiffuseEnabled = false;
        terrainStochasticNormalEnabled = false;
        terrainStochasticHeightEnabled = false;
        terrainGaussianStochasticEnabled = false;
        terrainStochasticDerivativeNormalsEnabled = false;
    }
#endif
    uint terrainParallaxMaxSteps = clamp(terrainFrame.parallaxMaxSteps, 4u, 64u);
    if (terrain.regionSizeWorld <= 0.0f ||
        terrain.regionCountX == 0u || terrain.regionCountY == 0u || terrain.layerCount == 0u)
    {
        return;
    }

    float2 terrainXY = TerrainXYFromWorldPosition(positionWS);
    int2 regionCoord = int2(floor(terrainXY / terrain.regionSizeWorld));
    uint2 localRegion;
    localRegion.x = (uint)(regionCoord.x - terrain.minRegionX);
    localRegion.y = (uint)(regionCoord.y - terrain.minRegionY);
    if (regionCoord.x < terrain.minRegionX || regionCoord.y < terrain.minRegionY ||
        localRegion.x >= terrain.regionCountX || localRegion.y >= terrain.regionCountY)
    {
        return;
    }

    uint regionIndex = terrain.regionBase + localRegion.y * terrain.regionCountX + localRegion.x;
    if (regionIndex >= terrain.regionBase + terrain.regionCount)
    {
        return;
    }
    TerrainRegionInfo region = terrainRegions[regionIndex];
    if (region.layerRefCount == 0u || region.weightSampleSide < 2u)
    {
        return;
    }

    float2 regionOrigin = float2(regionCoord) * terrain.regionSizeWorld;
    float2 regionLocal = terrainXY - regionOrigin;

    float2 terrainXYDdx = TerrainXYDerivativeFromWorldDerivative(dpdxWS);
    float2 terrainXYDdy = TerrainXYDerivativeFromWorldDerivative(dpdyWS);
    float3x3 terrainBasis = TerrainBasis(normalWSBase);

    float terrainParallaxFade = 0.0f;
    float3 terrainViewDir = 0.0f.xxx;
    if (terrainParallaxEnabled)
    {
        float3 cameraDelta = terrainFrame.cameraPositionWS - positionWS;
        float terrainViewDistance = length(cameraDelta);
        terrainViewDir = cameraDelta * rcp(max(terrainViewDistance, 1.0e-5f));
        terrainParallaxFade = TerrainParallaxDistanceFade(
            terrainViewDistance,
            terrainFrame.parallaxFadeStart,
            terrainFrame.parallaxFadeEnd);
        terrainParallaxEnabled = terrainParallaxFade > TERRAIN_PARALLAX_MIN_FADE;
    }

    float3 blendedBaseColor = 0.0f.xxx;
    float2 blendedNormalDerivative = 0.0f.xx;
    float blendedRoughness = 0.0f;
    float blendedMetallic = 0.0f;
    float blendedDielectricOffset = 0.0f; // TerrainBlendDielectricF0
    float blendedAmbientOcclusion = 0.0f;
    float bestGlintWeight = 0.0f;
    TerrainGlintSample glint;
    glint.enabled = 0u;
    glint.density = 1.0e6f;
    glint.microRoughness = 0.02f;
    glint.filterWidth = 1.0f;
    glint.uvScale = 1.0f;
    float weightSum = 0.0f;
    float heightSum = 0.0f;
    float heightScaleSum = 0.0f;
    float heightWeightSum = 0.0f;
    for (uint localLayer = 0u; localLayer < region.layerRefCount; ++localLayer)
    {
        float weight = TerrainInterpolateLayerWeight(terrainWeightBlocks, terrain, region, localLayer, regionLocal);
        if (weight <= 0.0001f)
        {
            continue;
        }
        uint layerRefIndex = terrain.layerRefBase + region.layerRefStart + localLayer;
        if (layerRefIndex >= terrain.layerRefBase + terrain.layerRefCount)
        {
            continue;
        }
        uint layerIndex = min(terrain.layerBase + terrainLayerRefs[layerRefIndex].layerIndex, terrain.layerBase + terrain.layerCount - 1u);
        TerrainLayerInfo layer = terrainLayers[layerIndex];
        TerrainRvtNoteUnboundLayer(layer);
        weightSum += weight;
        float2 layerUv = terrainXY * layer.uvScale;
        float2 layerDUdx = terrainXYDdx * layer.uvScale;
        float2 layerDUdy = terrainXYDdy * layer.uvScale;
        bool hasStochasticLayer = layer.stochasticLayerIndex != TERRAIN_INVALID_DESCRIPTOR;
        TerrainStochasticLayerInfo stochasticLayer = (TerrainStochasticLayerInfo)0;
        float contextScale = TERRAIN_DEFAULT_STOCHASTIC_SCALE;
        if (hasStochasticLayer)
        {
            stochasticLayer = terrainStochasticLayers[layer.stochasticLayerIndex];
            contextScale = max(stochasticLayer.stochasticScale, 0.001f);
        }
        if (terrainParallaxEnabled && weight >= TERRAIN_PARALLAX_MIN_LAYER_WEIGHT && TerrainCanSampleHeight(layer))
        {
            float layerHeightScale = terrainFrame.parallaxHeightScale * terrainParallaxFade * max(layer.heightScale, 0.0f);
            layerUv = TerrainParallaxCoords(
                layer,
                stochasticLayer,
                hasStochasticLayer,
                terrainStochasticHeightEnabled,
                terrainGaussianStochasticEnabled,
                terrainStochasticHeightEnabled,
                contextScale,
                terrainFrame.stochasticBlendCurve,
                terrainBasis,
                layerUv,
                terrainViewDir,
                layerHeightScale,
                terrainParallaxMaxSteps,
                layerDUdx,
                layerDUdy);
            surface.parallaxApplied = 1u;
        }
        bool wantsDerivativeNormalContext = terrainStochasticDerivativeNormalsEnabled &&
            layer.normalTextureIndex != TERRAIN_INVALID_DESCRIPTOR &&
            layer.normalSamplerIndex != TERRAIN_INVALID_DESCRIPTOR;
        bool wantsDirectDiffuseContext = terrainStochasticDiffuseEnabled &&
            layer.diffuseTextureIndex != TERRAIN_INVALID_DESCRIPTOR &&
            layer.diffuseSamplerIndex != TERRAIN_INVALID_DESCRIPTOR;
        bool wantsGaussianStochasticContext =
            terrainGaussianStochasticEnabled &&
            (terrainStochasticDiffuseEnabled || terrainStochasticNormalEnabled) &&
            hasStochasticLayer;
        bool wantsHeightContext = terrainStochasticHeightEnabled && TerrainCanSampleHeight(layer);
        bool wantsStochasticContext =
            wantsDirectDiffuseContext ||
            wantsGaussianStochasticContext ||
            wantsDerivativeNormalContext ||
            wantsHeightContext;
        bool hasStochasticContext = false;
        TerrainStochasticContext stochasticContext = (TerrainStochasticContext)0;
        if (wantsStochasticContext)
        {
            hasStochasticContext = TerrainTryBuildLayerStochasticContext(
                layer,
                layerUv,
                layerDUdx,
                layerDUdy,
                contextScale,
                terrainFrame.stochasticBlendCurve,
                stochasticContext);
        }

        float layerHeight = 1.0f;
        if (TerrainTrySampleLayerHeightFromMaterialContext(
            layer,
            stochasticLayer,
            hasStochasticLayer,
            terrainStochasticHeightEnabled,
            terrainGaussianStochasticEnabled,
            terrainStochasticHeightEnabled,
            contextScale,
            terrainFrame.stochasticBlendCurve,
            layerUv,
            layerDUdx,
            layerDUdy,
            hasStochasticContext,
            stochasticContext,
            layerHeight))
        {
            heightSum += layerHeight * weight * max(layer.heightScale, 0.0f);
            heightScaleSum += weight * max(layer.heightScale, 0.0f);
            heightWeightSum += weight;
        }

        float3 layerBaseColor = layer.fallbackColor.rgb;
        if (terrainStochasticDiffuseEnabled &&
            !terrainGaussianStochasticEnabled &&
            hasStochasticContext &&
            layer.diffuseTextureIndex != TERRAIN_INVALID_DESCRIPTOR &&
            layer.diffuseSamplerIndex != TERRAIN_INVALID_DESCRIPTOR)
        {
            Texture2D<float4> diffuseTex = ResourceDescriptorHeap[NonUniformResourceIndex(layer.diffuseTextureIndex)];
            SamplerState diffuseSampler = SamplerDescriptorHeap[NonUniformResourceIndex(layer.diffuseSamplerIndex)];
            layerBaseColor = TerrainSampleMikkelsenDiffuse(diffuseTex, diffuseSampler, layer.diffuseStreamingTextureID, stochasticContext);
        }
        else if (terrainStochasticDiffuseEnabled &&
            terrainGaussianStochasticEnabled &&
            hasStochasticLayer &&
            hasStochasticContext &&
            (stochasticLayer.diffuseFlags & TERRAIN_STOCHASTIC_FLAG_DIFFUSE) != 0u &&
            layer.diffuseSamplerIndex != TERRAIN_INVALID_DESCRIPTOR &&
            stochasticLayer.diffuseGaussianTextureIndex != TERRAIN_INVALID_DESCRIPTOR &&
            stochasticLayer.diffuseInverseLutTextureIndex != TERRAIN_INVALID_DESCRIPTOR &&
            stochasticLayer.diffuseInverseLutSamplerIndex != TERRAIN_INVALID_DESCRIPTOR)
        {
            SamplerState stochasticTextureSampler = SamplerDescriptorHeap[NonUniformResourceIndex(layer.diffuseSamplerIndex)];
            layerBaseColor = TerrainSampleStochasticDiffuse(stochasticLayer, stochasticContext, stochasticTextureSampler);
        }
        else if (layer.diffuseTextureIndex != TERRAIN_INVALID_DESCRIPTOR && layer.diffuseSamplerIndex != TERRAIN_INVALID_DESCRIPTOR)
        {
            Texture2D<float4> diffuseTex = ResourceDescriptorHeap[NonUniformResourceIndex(layer.diffuseTextureIndex)];
            SamplerState diffuseSampler = SamplerDescriptorHeap[NonUniformResourceIndex(layer.diffuseSamplerIndex)];
            layerBaseColor = TerrainHostSampleGrad(diffuseTex, diffuseSampler, layer.diffuseStreamingTextureID, layerUv, layerDUdx, layerDUdy, surface.hostFeedback).rgb;
        }
        blendedBaseColor += layerBaseColor * weight;

        float layerRoughness = 0.9f;
        float layerMetallic = 0.0f;
        float layerDielectricF0 = TERRAIN_DEFAULT_DIELECTRIC_F0;
        float layerAmbientOcclusion = 1.0f;
        if ((layer.flags & TERRAIN_LAYER_FLAG_PBR) != 0u &&
            layer.rmaosTextureIndex != TERRAIN_INVALID_DESCRIPTOR &&
            layer.rmaosSamplerIndex != TERRAIN_INVALID_DESCRIPTOR)
        {
            Texture2D<float4> rmaosTex = ResourceDescriptorHeap[NonUniformResourceIndex(layer.rmaosTextureIndex)];
            SamplerState rmaosSampler = SamplerDescriptorHeap[NonUniformResourceIndex(layer.rmaosSamplerIndex)];
            float4 rmaos = TerrainHostSampleGrad(rmaosTex, rmaosSampler, layer.rmaosStreamingTextureID, layerUv, layerDUdx, layerDUdy, surface.hostFeedback);
            layerRoughness = clamp(rmaos.r * max(layer.roughnessScale, 0.0f), 0.04f, 1.0f);
            layerMetallic = saturate(rmaos.g);
            layerDielectricF0 = TerrainLayerDielectricF0(rmaos.a, layer.specularLevel);
            layerAmbientOcclusion = saturate(rmaos.b);
        }
        blendedRoughness += layerRoughness * weight;
        blendedMetallic += layerMetallic * weight;
        blendedDielectricOffset += (layerDielectricF0 - TERRAIN_DEFAULT_DIELECTRIC_F0) * (1.0f - layerMetallic) * weight;
        blendedAmbientOcclusion += layerAmbientOcclusion * weight;
        if ((layer.flags & TERRAIN_LAYER_FLAG_GLINT) != 0u && weight > bestGlintWeight)
        {
            bestGlintWeight = weight;
            glint.enabled = 1u;
            glint.density = layer.glintDensity;
            glint.microRoughness = layer.glintMicroRoughness;
            glint.filterWidth = layer.glintFilterWidth;
            glint.uvScale = layer.uvScale;
        }

        float3 layerNormalTS = float3(0.0f, 0.0f, 1.0f);
        if (terrainStochasticDerivativeNormalsEnabled &&
            hasStochasticContext &&
            layer.normalTextureIndex != TERRAIN_INVALID_DESCRIPTOR &&
            layer.normalSamplerIndex != TERRAIN_INVALID_DESCRIPTOR)
        {
            Texture2D<float4> normalTex = ResourceDescriptorHeap[NonUniformResourceIndex(layer.normalTextureIndex)];
            SamplerState normalSampler = SamplerDescriptorHeap[NonUniformResourceIndex(layer.normalSamplerIndex)];
            layerNormalTS = TerrainSampleStochasticNormalDerivative(normalTex, normalSampler, layer.normalStreamingTextureID, stochasticContext, layer.normalChannels);
        }
        else if (terrainStochasticNormalEnabled &&
            terrainGaussianStochasticEnabled &&
            hasStochasticLayer &&
            hasStochasticContext &&
            (stochasticLayer.normalFlags & TERRAIN_STOCHASTIC_FLAG_NORMAL) != 0u &&
            (layer.normalSamplerIndex != TERRAIN_INVALID_DESCRIPTOR || layer.diffuseSamplerIndex != TERRAIN_INVALID_DESCRIPTOR) &&
            stochasticLayer.normalGaussianTextureIndex != TERRAIN_INVALID_DESCRIPTOR &&
            stochasticLayer.normalInverseLutTextureIndex != TERRAIN_INVALID_DESCRIPTOR &&
            stochasticLayer.normalInverseLutSamplerIndex != TERRAIN_INVALID_DESCRIPTOR)
        {
            uint normalSampleSamplerIndex = layer.normalSamplerIndex != TERRAIN_INVALID_DESCRIPTOR
                ? layer.normalSamplerIndex
                : layer.diffuseSamplerIndex;
            SamplerState stochasticTextureSampler = SamplerDescriptorHeap[NonUniformResourceIndex(normalSampleSamplerIndex)];
            layerNormalTS = TerrainSampleStochasticNormal(stochasticLayer, stochasticContext, stochasticTextureSampler);
        }
        else if (layer.normalTextureIndex != TERRAIN_INVALID_DESCRIPTOR && layer.normalSamplerIndex != TERRAIN_INVALID_DESCRIPTOR)
        {
            Texture2D<float4> normalTex = ResourceDescriptorHeap[NonUniformResourceIndex(layer.normalTextureIndex)];
            SamplerState normalSampler = SamplerDescriptorHeap[NonUniformResourceIndex(layer.normalSamplerIndex)];
            layerNormalTS = TerrainDecodeNormal(
                TerrainHostSampleGrad(normalTex, normalSampler, layer.normalStreamingTextureID, layerUv, layerDUdx, layerDUdy, surface.hostFeedback),
                layer.normalChannels);
        }
        blendedNormalDerivative += TerrainNormalToDerivative(layerNormalTS) * weight;
    }

    if (weightSum <= 1.0e-4f)
    {
        return;
    }
    float invWeightSum = rcp(weightSum);
    blendedBaseColor *= invWeightSum;
    blendedNormalDerivative *= invWeightSum;
    blendedRoughness *= invWeightSum;
    blendedMetallic *= invWeightSum;
    blendedAmbientOcclusion *= invWeightSum;

    surface.albedo = blendedBaseColor * vertexColor;
    surface.normalWS = normalize(mul(TerrainDerivativeToNormal(blendedNormalDerivative), terrainBasis));
    surface.metallic = saturate(blendedMetallic);
    surface.dielectricF0 = TerrainBlendDielectricF0(blendedDielectricOffset * invWeightSum, surface.metallic);
    surface.roughness = clamp(blendedRoughness, 0.04f, 1.0f);
    surface.ambientOcclusion = saturate(blendedAmbientOcclusion);
    surface.opacity = 1.0f;
    surface.emissive = 0.0f.xxx;
    TerrainSetSurfaceGlint(surface, glint, positionWS, dpdxWS, dpdyWS);
    surface.rvtHeightScale = heightWeightSum > 1.0e-4f ? heightScaleSum / heightWeightSum : 0.0f;
    surface.geometricHeightDebug = heightWeightSum > 1.0e-4f ? heightSum / heightWeightSum : 0.0f;
}

#endif // TERRAIN_COMMON_HLSLI
