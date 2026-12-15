#ifndef TERRAIN_TEXTURES_HLSLI
#define TERRAIN_TEXTURES_HLSLI

// The module ABI, the module's layouts and the host's streamed textures (terrain.textures, TerrainHost/terrain_textures.hlsli).
//
// The host implements, for textures it may stream (a streaming id names one; 0: not streamed, sample the descriptor as is):
//   struct TerrainHostFeedback                     what its sampling accumulates for its own material debugging; the module
//                                                  carries it in TerrainSurface and never reads it (zero-initialized is valid)
//   float4 TerrainHostSampleGrad(Texture2D<float4> t, SamplerState s, uint streamingId, float2 uv, float2 ddx, float2 ddy,
//       inout TerrainHostFeedback feedback)        a material sample: the host resolves the resident image and records the
//                                                  mip it would have wanted
//   float4 TerrainHostSampleGrad(t, s, streamingId, uv, ddx, ddy)   the same with no feedback to accumulate
//   float2 TerrainHostTextureFullSize(uint streamingId, uint residentWidth, uint residentHeight)   the texture's full mip 0
//                                                  size (a streamed image holds only its resident mips)
//   uint TerrainHostResidentTopMip(uint streamingId)   its finest resident mip; 31 while it has no image;
//                                                  TERRAIN_HOST_NOT_STREAMED where the host does not stream it
//   void TerrainHostRequestTopMip(uint streamingId, uint mip)   asks the host to stream mip `mip` in (a page short of it)
// and, when the module defines TERRAIN_HOST_TEXTURE_REQUEST_OBSERVER (its page generation does), calls
//   TERRAIN_HOST_TEXTURE_REQUEST_OBSERVER(uint streamingId, uint requestedTopMip, uint residentTopMip)
// from TerrainHostSampleGrad for every streamed texture it asks a mip of (residentTopMip 31: no image yet), and for every
// sample the host answers with a stand-in because the texture has no image to read, streamed or not (requestedTopMip 30,
// residentTopMip 31), so a page baked from a stand-in is noted and generated again once the image lands.
//
// A host without streaming samples the descriptor, returns the resident size, TERRAIN_HOST_NOT_STREAMED and does nothing else.
// The resources its implementation reads are declared by the host: on its own passes, and on the RVT's through
// terrain::Options::declareTextures.

#include "ORGModuleServices/Modules/orgModuleAbi.hlsli"
#include "ORGModuleServices/Modules/orgWaveIntrinsics.hlsli"
#include "TerrainShaders/include/TerrainGpuTypes.h"

#define TERRAIN_HOST_NOT_STREAMED 0xffffffffu

// A page keeps whatever its source textures had resident when it was generated. Generation notes the texture it was most
// short of, so the page can ask for that texture again and be re-rendered once it improves.
// Packed: [31:27] 31 - wanted mip (finer wins under max), [26:22] resident top mip at generation (31: no image yet),
// [21:0] streaming texture id. Zero: the page had everything it asked for.
static const uint kTerrainRvtTextureDeficitIdMask = 0x003FFFFFu;
uint TerrainRvtPackTextureDeficit(uint streamingTextureID, uint wantedTopMip, uint residentTopMipAtGeneration)
{
    return ((31u - min(wantedTopMip, 30u)) << 27) | (min(residentTopMipAtGeneration, 31u) << 22) |
        (streamingTextureID & kTerrainRvtTextureDeficitIdMask);
}
uint TerrainRvtTextureDeficitID(uint deficit) { return deficit & kTerrainRvtTextureDeficitIdMask; }
uint TerrainRvtTextureDeficitWantedMip(uint deficit) { return 31u - (deficit >> 27); }
uint TerrainRvtTextureDeficitResidentMip(uint deficit) { return (deficit >> 22) & 0x1Fu; }

#if defined(TERRAIN_RVT_GENERATION)
static uint g_terrainRvtTextureDeficit = 0u;
void TerrainRvtNoteTextureRequest(uint streamingTextureID, uint requestedTopMip, uint residentTopMip)
{
    if (requestedTopMip < residentTopMip && streamingTextureID <= kTerrainRvtTextureDeficitIdMask)
    {
        g_terrainRvtTextureDeficit = max(g_terrainRvtTextureDeficit,
            TerrainRvtPackTextureDeficit(streamingTextureID, requestedTopMip, residentTopMip));
    }
}
#define TERRAIN_HOST_TEXTURE_REQUEST_OBSERVER TerrainRvtNoteTextureRequest
#endif

// A layer slot the terrain state has not bound yet: its descriptor is still TERRAIN_INVALID_DESCRIPTOR while its streaming id
// names the texture. The state binds a texture only once the texture's binding is published, which can trail the streaming
// table (by seconds when the acceptance domain is busy). Until then the layer renders its fallback colour, a flat normal or
// no height. Generation notes such a slot as a texture with no image (coarsest mip wanted, so it ranks below real deficits),
// and TerrainRvtRefreshStalePagesCS re-renders the page once the texture has an image. A re-render before the binding lands
// notes the slot again. Outside generation nothing is cached, so nothing is noted.
void TerrainRvtNoteUnboundLayerTexture(uint descriptorIndex, uint streamingTextureID)
{
#if defined(TERRAIN_RVT_GENERATION)
    if (descriptorIndex == TERRAIN_INVALID_DESCRIPTOR && streamingTextureID != 0u)
    {
        TerrainRvtNoteTextureRequest(streamingTextureID, 30u, 31u);
    }
#endif
}

void TerrainRvtNoteUnboundLayer(TerrainLayerInfo layer)
{
#if defined(TERRAIN_RVT_GENERATION)
    TerrainRvtNoteUnboundLayerTexture(layer.diffuseTextureIndex, layer.diffuseStreamingTextureID);
    TerrainRvtNoteUnboundLayerTexture(layer.normalTextureIndex, layer.normalStreamingTextureID);
    TerrainRvtNoteUnboundLayerTexture(layer.heightTextureIndex, layer.heightStreamingTextureID);
    if ((layer.flags & TERRAIN_LAYER_FLAG_PBR) != 0u)
    {
        TerrainRvtNoteUnboundLayerTexture(layer.rmaosTextureIndex, layer.rmaosStreamingTextureID);
    }
#endif
}

#include "TerrainHost/terrain_textures.hlsli"

#endif // TERRAIN_TEXTURES_HLSLI
