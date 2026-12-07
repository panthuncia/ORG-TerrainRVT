#ifndef TERRAIN_HLSLI
#define TERRAIN_HLSLI

// terrain.sample.v1: what a host's shaders call to read the terrain (README.md).
//
//   void TerrainEvaluateSurface(uint sampleFlags, uint terrainSet, float3 positionWS, float3 dpdxWS, float3 dpdyWS,
//       float3 normalWSBase, float3 vertexColor, inout TerrainSurface surface)
//                                          material parameters at a point: the RVT's pages where resident (requesting the
//                                          footprint's pages), the layered material evaluated directly where not
//   float TerrainSampleGeometricHeightRvtOnlyOrDirectFallback(uint terrainSet, float3 positionWS, float3 dpdxWS, float3 dpdyWS)
//   void TerrainSampleGeometricHeightRvtOnlyOrDirectFallback3(...)   three points sharing one clip level
//   float TerrainSampleGeometricHeightDirect(uint terrainSet, float3 positionWS)   displacement heights: RVT height pages
//                                          (never requested by these; material evaluation requests them) or direct
//   bool TerrainRvtTrySampleNormalBiasedFromMaterialSample(...)   a resident material page read at a coarser mip
//
// World positions are Y up: terrain x is world x and terrain y is -world z. The terrain sets, layers and weights are what the
// host published (terrain::res::Sets ...); the frame is terrain::res::Frame. A pass that calls these declares them through
// terrain::DeclareSampling.
//
// What a host defines before including this:
//   TERRAIN_SECONDARY_HITS, TERRAIN_HIT_IS_PRIMARY()   the caller evaluates ray hits; at a secondary hit (the expression is
//                                          false) there is no parallax, no glint and no stochastic tiling
//   TERRAIN_REGION_KNOWN_REGION            the set and region come from IndirectCommandSignatureRootConstant0/1 (region-binned
//                                          dispatches); TERRAIN_REGION_GROUPSHARED_WEIGHTS: the group stages the region's weights
//   TERRAIN_RVT_TELEMETRY                  the samplers count into terrain::res::RvtStats while TerrainFrameConstants::rvtTelemetry
// and it implements terrain.textures.v1 (TerrainHost/terrain_textures.hlsli; TerrainShaders/include/terrainTextures.hlsli).

#if defined(TERRAIN_SECONDARY_HITS) && !defined(TERRAIN_HIT_IS_PRIMARY)
#error "TERRAIN_SECONDARY_HITS needs TERRAIN_HIT_IS_PRIMARY()"
#endif

// TerrainEvaluateSurface's sampleFlags.
// The surface is displaced geometrically (no parallax: the geometry already carries the height).
#define TERRAIN_SAMPLE_GEOMETRIC_DISPLACEMENT (1u << 0)

#include "TerrainShaders/include/terrainCommon.hlsli"

#endif // TERRAIN_HLSLI
