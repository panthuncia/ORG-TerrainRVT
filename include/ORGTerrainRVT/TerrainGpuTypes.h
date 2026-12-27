#ifndef TERRAIN_GPU_TYPES_H
#define TERRAIN_GPU_TYPES_H

// The terrain module's GPU layouts, one definition read by its C++ and its shaders (staged as
// TerrainShaders/include/TerrainGpuTypes.h). Structured-buffer rows use HLSL's structured layout (4-byte packing, which the C++
// structs below match); TerrainFrameConstants is a constant buffer, laid out in 16-byte rows.
//
// The material rows (TerrainSetInfo ... TerrainLayerRefInfo, and the weight blocks: uint words, four 8-bit weights each) are
// what a host publishes under org::terrain::res::Sets ... WeightBlocks (ORGTerrainRVT/Terrain.h). The RVT rows are the module's own.

#ifdef __cplusplus
#include <cstdint>
namespace org::terrain::gpu {
using uint = uint32_t;
struct uint2 { uint32_t x, y; };
struct uint3 { uint32_t x, y, z; };
struct int2 { int32_t x, y; };
struct float2 { float x, y; };
struct float3 { float x, y, z; };
struct float4 { float x, y, z, w; };
#define TERRAIN_GPU_CBUFFER_ROW alignas(16)
#else
#define TERRAIN_GPU_CBUFFER_ROW
#endif

// ---- The material rows.

static const uint TERRAIN_INVALID_DESCRIPTOR = 0xffffffffu;
static const uint TERRAIN_LAYER_FLAG_SNOW = 1u << 0;
static const uint TERRAIN_LAYER_FLAG_HEIGHT_FROM_DIFFUSE_ALPHA = 1u << 1;
static const uint TERRAIN_LAYER_FLAG_PBR = 1u << 2;
static const uint TERRAIN_LAYER_FLAG_GLINT = 1u << 3;
// The base surface lattice's side word (TerrainRegionInfo.surfaceHeightWord): the side in the low 16 bits; with this flag the
// N * N heights are followed by N * N colours (RGBA8 unorm, linear; the surface's vertex colour, TerrainSampleSurface).
static const uint TERRAIN_SURFACE_SIDE_MASK = 0xffffu;
static const uint TERRAIN_SURFACE_FLAG_COLORS = 1u << 16;
static const uint TERRAIN_STOCHASTIC_FLAG_DIFFUSE = 1u << 0;
static const uint TERRAIN_STOCHASTIC_FLAG_NORMAL = 1u << 1;
static const uint TERRAIN_STOCHASTIC_FLAG_DIFFUSE_COLOR_SPACE = 1u << 2;
static const uint TERRAIN_STOCHASTIC_FLAG_HEIGHT = 1u << 3;

// One texture layer. Texture and sampler indices are descriptor heap indices (TERRAIN_INVALID_DESCRIPTOR: none); the streaming
// ids are the host's (terrain.textures; 0: not streamed).
struct TerrainLayerInfo
{
    uint diffuseTextureIndex;
    uint diffuseSamplerIndex;
    uint normalTextureIndex;
    uint normalSamplerIndex;
    uint heightTextureIndex;
    uint heightSamplerIndex;
    uint rmaosTextureIndex;
    uint rmaosSamplerIndex;
    uint diffuseStreamingTextureID;
    uint normalStreamingTextureID;
    uint heightStreamingTextureID;
    uint rmaosStreamingTextureID;
    uint3 normalChannels;
    uint flags;
    float4 fallbackColor;
    float uvScale;
    uint stochasticLayerIndex;
    float heightScale;
    float roughnessScale;
    float specularLevel;        // times the RMAOS texture's alpha: the layer's dielectric F0 (TerrainDielectric.h)
    // The layer's glint (with TERRAIN_LAYER_FLAG_GLINT): candidate facets per unit UV area, one facet's lobe width (alpha*)
    // and the pixel filter's width in pixels. The lattice lies in the layer's UV (terrain XY times uvScale).
    float glintDensity;
    float glintMicroRoughness;
    float glintFilterWidth;
    float glintPad;
};

struct TerrainStochasticLayerInfo
{
    uint diffuseGaussianTextureIndex;
    uint diffuseInverseLutTextureIndex;
    uint diffuseInverseLutSamplerIndex;
    uint diffuseFlags;
    uint normalGaussianTextureIndex;
    uint normalInverseLutTextureIndex;
    uint normalInverseLutSamplerIndex;
    uint normalFlags;
    float stochasticScale;
    float diffuseLutHeight;
    float normalLutHeight;
    float heightLutHeight;
    float4 diffuseColorSpaceOrigin;
    float4 diffuseColorSpaceVector0;
    float4 diffuseColorSpaceVector1;
    float4 diffuseColorSpaceVector2;
    uint heightGaussianTextureIndex;
    uint heightInverseLutTextureIndex;
    uint heightInverseLutSamplerIndex;
    uint heightFlags;
};

struct TerrainLayerRefInfo
{
    uint layerIndex;
    uint pad0;
    uint pad1;
    uint pad2;
};

struct TerrainRegionInfo
{
    int regionX;
    int regionY;
    uint layerRefStart;
    uint layerRefCount;
    uint weightBlockStart;
    uint weightSampleSide;
    uint weightSamplesPerLayer;
    uint surfaceHeightWord; // 1 + its base surface lattice's first word after the set's weight blocks' base word (0: none; TerrainSampleSurface)
};

struct TerrainSetInfo
{
    int minRegionX;
    int minRegionY;
    uint regionCountX;
    uint regionCountY;
    uint regionBase;
    uint regionCount;
    uint layerBase;
    uint layerCount;
    uint layerRefBase;
    uint layerRefCount;
    uint weightBlockBase;
    uint weightBlockCount;
    float regionSizeWorld;
    float parallaxUvScale; // turns a layer height into world units for RVT parallax: the largest uvScale of the set's layers
    float pad0;
    float pad1;
};

// ---- The frame (org::terrain::res::Frame): what the material and the RVT read of the host each frame (org::terrain::Frame).

struct TERRAIN_GPU_CBUFFER_ROW TerrainFrameConstants
{
    float3 cameraPositionWS;    // the clipmap centre and the parallax view origin (the primary camera)
    uint frameIndex;
    uint rvtEnabled;            // the RVT passes run and samplers read pages (0: direct evaluation only)
    uint rvtForceDirect;        // samplers skip the pages (debugging)
    uint rvtDebugView;          // 4: resolve records page debug state
    uint rvtTelemetry;          // with TERRAIN_RVT_TELEMETRY: the samplers count into org::terrain::res::RvtStats
    uint stochasticSampling;
    uint stochasticDiffuse;
    uint stochasticNormal;
    uint stochasticDerivativeNormals;
    uint gaussianStochastic;
    float stochasticBlendCurve;
    uint parallax;              // parallax occlusion mapping of the layers
    float parallaxHeightScale;
    uint parallaxMaxSteps;
    float parallaxFadeStart;
    float parallaxFadeEnd;
    uint debugGeometricHeight;  // sampled surfaces carry their geometric height (TerrainSurface::geometricHeightDebug)
    uint contentRevision;       // what the RVT's pages were baked from; a change drops every page (the module folds the host's
                                // Frame::contentRevision with the settings the bake reads)
    uint framePad0;
    uint framePad1;
    uint framePad2;
};

// ---- The RVT.

static const uint TERRAIN_RVT_CONTENT_HEIGHT = 1u << 0;
static const uint TERRAIN_RVT_CONTENT_MATERIAL = 1u << 1;
static const uint TERRAIN_RVT_PAGE_VALID = 1u << 31;
static const uint TERRAIN_RVT_PAGE_VISITED = 1u << 30;
static const uint TERRAIN_RVT_PAGE_CONTENT_SHIFT = 28u;
static const uint TERRAIN_RVT_PAGE_CONTENT_MASK = 0x3u << TERRAIN_RVT_PAGE_CONTENT_SHIFT;
static const uint TERRAIN_RVT_PAGE_PHYSICAL_MASK = 0x00FFFFFFu;
static const uint TERRAIN_RVT_INFO_INITIALIZED = 1u << 0;
static const uint TERRAIN_RVT_PHYSICAL_PAGE_RESIDENT = 1u << 0;

static const uint TERRAIN_RVT_COUNTER_REQUEST_COUNT = 0u;
static const uint TERRAIN_RVT_COUNTER_GENERATION_COUNT = 1u;
static const uint TERRAIN_RVT_COUNTER_ALLOCATED_PHYSICAL_PAGE_COUNT = 2u;
static const uint TERRAIN_RVT_COUNTER_OVERFLOW_COUNT = 3u;
static const uint TERRAIN_RVT_COUNTER_REUSE_CURSOR = 4u;
// Since startup: pages re-rendered because a source texture they were short of improved (5), and pages generated short
// of one (7). This frame: sampled pages still waiting for one (6).
static const uint TERRAIN_RVT_COUNTER_REFRESHED_PAGES = 5u;
static const uint TERRAIN_RVT_COUNTER_WAITING_PAGES = 6u;
static const uint TERRAIN_RVT_COUNTER_SHORT_PAGES = 7u;
static const uint TERRAIN_RVT_COUNTER_COUNT = 8u;
static const uint TERRAIN_RVT_TELEMETRY_MIP_BINS = 16u;

struct TerrainRvtInfo
{
    uint pageSize;
    uint borderTexels;
    uint physicalTileTexelSide;
    uint physicalAtlasPagesWide;
    uint physicalAtlasPagesHigh;
    uint maxPhysicalPages;
    uint maxVirtualPageTableEntries;
    uint maxRequests;
    uint maxGenerationEntries;
    uint mipCount;
    uint pageTableResolution;
    uint flags;
    float basePageWorldSize;
    uint physicalAtlasPoolCount;
    uint maxTerrainSets;
    uint maxClipLevels;
    uint maxGeneratedPagesPerFrame;
    float mipOffset;
    uint contentRevision;       // TerrainFrameConstants::contentRevision the resident pages were baked for
};

struct TerrainRvtClipInfo
{
    uint terrainSetIndex;
    uint clipLevel;
    uint tableBaseSlot;
    uint tableResolution;
    uint2 originPage;
    uint2 terrainPageCount;
    float pageWorldSize;
    float invPageWorldSize;
    uint valid;
    uint terrainClipCount;
    int2 clearDelta;
};

struct TerrainRvtPageTag
{
    uint terrainSetIndex;
    uint clipLevel;
    uint pageX;
    uint pageY;
};

struct TerrainRvtPageRequest
{
    uint pageTableIndex;
    uint terrainSetIndex;
    uint clipLevel;
    uint contentMask;
    uint pageX;
    uint pageY;
    uint pad0;
    uint pad1;
};

struct TerrainRvtGenerationRequest
{
    uint pageTableIndex;
    uint physicalPageIndex;
    uint contentMask;
    uint terrainSetIndex;
    uint clipLevel;
    uint pageX;
    uint pageY;
    uint pad0; // the source texture the generation was most short of (TerrainRvtPackTextureDeficit), zero if none
};

struct TerrainRvtPhysicalPageAtlasInfo
{
    float2 atlasBaseUv;
    float2 pageUvScale;
    float poolIndex;
    float3 pad0;
};

struct TerrainRvtHeightResidentCacheEntry
{
    uint status;
    uint requestedTerrainSetIndex;
    uint requestedClipLevel;
    uint requestedPageX;
    uint requestedPageY;
    uint residentClipLevel;
    uint residentPageTableIndex;
    uint physicalPageIndex;
    uint residentPageX;
    uint residentPageY;
    uint pad0;
    uint pad1;
};

struct TerrainRvtStats
{
    uint heightRequests;
    uint materialRequests;
    uint requestOverflows;
    uint generatedPages;
    uint allocationFailures;
    uint heightFallbacks;
    uint materialFallbacks;
    uint residentHits;
    uint heightSampleAttempts;
    uint materialSampleAttempts;
    uint heightSampleHits;
    uint materialSampleHits;
    uint heightPageTableMisses;
    uint materialPageTableMisses;
    uint heightComputePageFailures;
    uint materialComputePageFailures;
    uint heightDisabledFallbacks;
    uint materialDisabledFallbacks;
    uint heightForcedFallbacks;
    uint materialForcedFallbacks;
    uint markComputePageFailures;   // unused since the page marking passes went (kept for the readback's layout)
    uint markWorldRectCalls;        // unused
    uint markWorldRectPages;        // unused
    uint resolveResidentPages;
    uint generationHeightPages;
    uint generationMaterialPages;
    uint generationCombinedPages;
    uint generationTexels;
    uint materialSampleRequestedPageXor;
    uint materialSampleResidentPageXor;
    uint materialSamplePhysicalPageXor;
    uint materialSampleRequestedPageMin;
    uint materialSampleRequestedPageMax;
    uint materialSampleResidentPageMin;
    uint materialSampleResidentPageMax;
    uint materialSamplePhysicalPageMin;
    uint materialSamplePhysicalPageMax;
    uint materialSampleCoarserResidentHits;
    uint materialSampleAtlasPoolMask;
    uint heightOwnerMismatches;
    uint materialOwnerMismatches;
    uint requestPageTableXor;
    uint requestPageTableMin;
    uint requestPageTableMax;
    uint generationPageTableMin;
    uint generationPageTableMax;
    uint materialSampleAttemptedPageXor;
    uint materialSampleAttemptedPageMin;
    uint materialSampleAttemptedPageMax;
    uint materialSamplePageMissRequestedPageXor;
    uint materialSamplePageMissRequestedPageMin;
    uint materialSamplePageMissRequestedPageMax;
    uint heightSampleAttemptedPageXor;
    uint heightSampleAttemptedPageMin;
    uint heightSampleAttemptedPageMax;
    uint heightSamplePageMissRequestedPageXor;
    uint heightSamplePageMissRequestedPageMin;
    uint heightSamplePageMissRequestedPageMax;
    uint heightFastSampleAttempts;
    uint heightFastSampleHits;
    uint heightFastPageMissRequests;
    uint heightFullSampleAttempts;
    uint heightFullSampleHits;
    uint generationPageTableXor;
    uint generationPhysicalPageXor;
    uint physicalPageOwnerCollisions;
    uint heightRequestMipHistogram[16];
    uint materialRequestMipHistogram[16];
    uint heightSampleMipHistogram[16];
    uint materialSampleMipHistogram[16];
    uint generationMipHistogram[16];
};

#ifdef __cplusplus
static_assert(sizeof(TerrainLayerInfo) == 116);
static_assert(sizeof(TerrainStochasticLayerInfo) == 128);
static_assert(sizeof(TerrainSetInfo) == 64);
static_assert(sizeof(TerrainRegionInfo) == 32);
static_assert(sizeof(TerrainFrameConstants) == 96);
static_assert(sizeof(TerrainRvtInfo) == 76);
static_assert(sizeof(TerrainRvtClipInfo) == 56);
static_assert(sizeof(TerrainRvtPhysicalPageAtlasInfo) == 32);
static_assert(sizeof(TerrainRvtHeightResidentCacheEntry) == 48);
} // namespace org::terrain::gpu
#endif

#undef TERRAIN_GPU_CBUFFER_ROW

#endif // TERRAIN_GPU_TYPES_H
