#pragma once

// Terrain texturing for OpenRenderGraph hosts: a data-driven layered splat material (per-region layer weights, stochastic
// tiling, height blending, parallax, glint) and its runtime virtual texture (clipmapped page tables, feedback-driven
// residency, page baking, BC7/BC5 compression and a height cache), all on the GPU.
//
// The module owns the material's evaluation and the RVT. The host owns what the terrain is and how a surface is lit:
//   - it publishes the material rows (gpu::TerrainSetInfo ... and the weight blocks, ORGTerrainRVT/TerrainGpuTypes.h) under res::Sets
//     ... res::WeightBlocks, with its own texture and sampler descriptors in the layers;
//   - it implements terrain.textures (TerrainHost/terrain_textures.hlsli: its streamed textures, TerrainShaders/include/terrainTextures.hlsli);
//   - it posts a Frame each frame (the camera, the switches the material reads, the RVT's settings);
//   - its shaders call terrain.sample (TerrainShaders/include/terrain.hlsli), which returns material parameters (never lit
//     colour), from passes that declare what it reads (DeclareSampling).
// README.md describes the passes, the page life cycle and the frame's timing.

#include <cstdint>
#include <filesystem>
#include <functional>
#include <memory>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

#include <ORGModuleServices/Modules/HostFrame.h>
#include <ORGModuleServices/Modules/ModulePipelineService.h>
#include <ORGModuleServices/Modules/ShaderInterfaceService.h>

#include "Render/RenderGraph/RenderGraphExtension.h"

#include <ORGTerrainRVT/TerrainGpuTypes.h>

namespace org { class RenderGraph; class RenderPassBuilder; using PassBuilder = RenderPassBuilder; class Buffer; class Resource; struct IHostExecutionData; }
namespace org::modules { class IModuleHost; }

namespace org::terrain {

// The prefix the module's shaders are named and included under: its shader root.
inline constexpr std::string_view kShaderPrefix = "TerrainShaders/";
// The prefix of the host's implementations of the module's HLSL interfaces (terrain_textures.hlsli): the module's shaders include them
// under it, and the host registers it for the folder its implementations are in.
inline constexpr std::string_view kHostShaderPrefix = "TerrainHost/";
// The surface nodes' declarations (README.md, "Surface nodes"), staged at the shader root: a MaterialX document of the nodes a host
// implements in kHostShaderPrefix + "terrain_material_nodes.hlsli" over terrain.sample, for a host whose materials call them.
inline constexpr std::string_view kProviderLibrary = "terrain_providers.mtlx";
// The name the document gives what those nodes read: SamplingInterfaceResources(true), which a host declares on the passes that
// run them.
inline constexpr std::string_view kSamplingResources = "terrain.sampling";
// The terrain as a graph (README.md, "Terrain as a graph"), staged at the shader root beside kProviderLibrary: the layer blend's
// library (fold bodies over the record list kLayerList, which the provider library declares) and the material document with the
// terrain's two forms, kCustomNodeMaterial and kLandMaterial, whose constant nodes kMaterialConstants a host sets per row.
inline constexpr std::string_view kLandLibrary = "terrain_land.mtlx";
inline constexpr std::string_view kMaterialDocument = "terrain_material.mtlx";
inline constexpr std::string_view kCustomNodeMaterial = "M_terrain";
inline constexpr std::string_view kLandMaterial = "M_terrain_land";
inline constexpr std::string_view kMaterialConstants[] = { "terrain_set", "sample_flags", "displacement_min", "displacement_max", "land_sharpness" };
// The record list the land library folds over: a cell per region of the active set, a record per layer of the region in slot
// order. Its fields (slot, layer, flags, uv_scale) and its exports, which the host produces, are the provider library's.
inline constexpr std::string_view kLayerList = "terrain.layers";
inline constexpr std::string_view kLayerListResources = "terrain.layers";
inline constexpr std::string_view kLayerListRecordsExport = "TerrainLayers::Records";
inline constexpr std::string_view kLayerListStateExport = "TerrainLayers::State";

// The names the module's shaders read by (ResourceDescriptorIndex(Terrain::Sets)). A host registers its scan prefix
// ("Terrain::") with its descriptor-index patching.
namespace res {
    // The host's, published by it: the material rows.
    inline constexpr std::string_view Sets = "Terrain::Sets";                         // gpu::TerrainSetInfo
    inline constexpr std::string_view Layers = "Terrain::Layers";                     // gpu::TerrainLayerInfo
    inline constexpr std::string_view StochasticLayers = "Terrain::StochasticLayers"; // gpu::TerrainStochasticLayerInfo
    inline constexpr std::string_view LayerRefs = "Terrain::LayerRefs";               // gpu::TerrainLayerRefInfo
    inline constexpr std::string_view Regions = "Terrain::Regions";                   // gpu::TerrainRegionInfo
    inline constexpr std::string_view WeightBlocks = "Terrain::WeightBlocks";         // uint: four 8-bit layer weights a word
    // The module's (Persistent, RegisterResources).
    inline constexpr std::string_view Frame = "Terrain::Frame";                       // CBV, gpu::TerrainFrameConstants
    inline constexpr std::string_view RvtInfo = "Terrain::RvtInfo";
    inline constexpr std::string_view RvtClipInfos = "Terrain::RvtClipInfos";
    inline constexpr std::string_view RvtPageTable = "Terrain::RvtPageTable";
    inline constexpr std::string_view RvtPageKeys = "Terrain::RvtPageKeys";
    inline constexpr std::string_view RvtPhysicalPageOwner = "Terrain::RvtPhysicalPageOwner";
    inline constexpr std::string_view RvtPhysicalPageAtlas = "Terrain::RvtPhysicalPageAtlas";
    inline constexpr std::string_view RvtHeightResidentCache = "Terrain::RvtHeightResidentCache";
    inline constexpr std::string_view RvtRequestMasks = "Terrain::RvtRequestMasks";
    inline constexpr std::string_view RvtRequestList = "Terrain::RvtRequestList";
    inline constexpr std::string_view RvtCounters = "Terrain::RvtCounters";           // TERRAIN_RVT_COUNTER_COUNT uints
    inline constexpr std::string_view RvtGenerationList = "Terrain::RvtGenerationList";
    inline constexpr std::string_view RvtStats = "Terrain::RvtStats";                 // gpu::TerrainRvtStats
    inline constexpr std::string_view RvtGenerateDispatchArgs = "Terrain::RvtGenerateDispatchArgs";
    inline constexpr std::string_view RvtHeightAtlas = "Terrain::RvtHeightAtlas";
    inline constexpr std::string_view RvtAlbedoAtlas = "Terrain::RvtAlbedoAtlas";
    inline constexpr std::string_view RvtNormalAtlas = "Terrain::RvtNormalAtlas";
    inline constexpr std::string_view RvtMaterialAtlas = "Terrain::RvtMaterialAtlas";
    // With compression, per graph build (the extension's): the generation's uncompressed tiles and the encoder's arguments.
    inline constexpr std::string_view RvtScratchAlbedo = "Terrain::RvtScratchAlbedo";
    inline constexpr std::string_view RvtScratchNormal = "Terrain::RvtScratchNormal";
    inline constexpr std::string_view RvtScratchMaterial = "Terrain::RvtScratchMaterial";
    inline constexpr std::string_view RvtEncodeDispatchArgs = "Terrain::RvtEncodeDispatchArgs";
} // namespace res

// Every RVT name starts with this: a pass whose shaders name the RVT but runs without it binds them as absent.
inline constexpr std::string_view kRvtResourcePrefix = "Terrain::Rvt";

// The RVT's settings. The shape fields size its resources (all but the bake's budget, which sizes each build's scratch): a change of
// them makes the resources again (EnsurePersistent) and needs a graph build. The passes take the shape from Options::rvtConfig;
// the per-frame fields come from each Frame.
//
// The defaults are a first host's: one landscape around one camera, about 256 MiB with compression and about 620 MiB without
// (EstimateRvtMemory gives any settings' cost). The atlas is most of it, and the page table grows with the sets and the clip
// levels whether or not they are used. Too small an atlas or too few sets costs time, not correctness: a sampler that finds no
// page, and a set past maxTerrainSets, evaluate the material directly.
struct RvtConfig {
    // Shape.
    uint32_t pageSize = 128;                  // texels a page side (16 to 512)
    uint32_t borderTexels = 4;                // filtering border each side (at most 16)
    uint32_t atlasPagesWide = 48;             // physical pages an atlas side; 0: as many as fit 16384 texels (1.2 GiB, compressed)
    uint32_t atlasPagesHigh = 48;
    uint32_t atlasPoolCount = 1;              // atlas array slices (1 to 8)
    uint32_t clipPageTableResolution = 128;   // page table side per clip level (16 to 512)
    uint32_t maxTerrainSets = 2;              // 1 to 16
    uint32_t maxClipLevels = 16;              // 1 to 24, and at least mipCount
    uint32_t maxGeneratedPagesPerFrame = 64;  // the bake's budget a frame (at most 2048, at most the physical pages)
    bool compression = true;                  // BC7 albedo and material, BC5 normal (where the host's device writes BC blocks through a UINT view, and a tile side multiple of 4)
    // Per frame.
    uint32_t mipCount = 14;                   // clip levels in use (at most maxClipLevels)
    float mipOffset = 0.0f;                   // added to the footprint's level (-8 to 8)
    float sourceTexelsPerWorld = 24.0f;       // page texels per world unit at level 0
    bool refreshStalePages = true;            // re-bake a page once a source texture it was short of improves

    // The settings within their ranges, compression off where compressionSupported is false or the tile side is no multiple of 4.
    RvtConfig Clamped(bool compressionSupported) const;

    uint32_t TileSide() const { return pageSize + borderTexels * 2u; }
    uint32_t MaxPageTableEntries() const { return clipPageTableResolution * clipPageTableResolution * maxTerrainSets * maxClipLevels; }
    uint32_t MaxClipInfoCount() const { return maxTerrainSets * maxClipLevels; }
    uint32_t MaxPhysicalPages() const { return atlasPagesWide * atlasPagesHigh * atlasPoolCount; }
    float BasePageWorldSize() const;
    // Equal fields that size the persistent resources (the shape but the bake's budget).
    bool SameShape(const RvtConfig& other) const;
};

// The GPU memory a set of RVT settings takes, in bytes by resource group. The sizes come from the descriptions the module makes
// its resources from. They are the resources' own: a heap's alignment and a texture's padding add a little.
struct RvtMemoryEstimate {
    uint64_t atlas = 0;         // the page textures: height, albedo, normal and material
    uint64_t pageTable = 0;     // a row per page table entry: the table, keys, height cache, request masks and request list
    uint64_t physicalPages = 0; // a row per atlas page: owners, atlas places and the generation list
    uint64_t fixed = 0;         // the frame constants, clip levels, counters, statistics and dispatch arguments
    uint64_t scratch = 0;       // with compression, a graph's bake tiles: they may share memory with its other transient resources

    uint64_t Persistent() const { return atlas + pageTable + physicalPages + fixed; } // what outlives a graph
    uint64_t Total() const { return Persistent() + scratch; }
};

// What the module will allocate for config, clamped as RvtConfig::Clamped does for a device that supports compression: give it
// a config already clamped for the device, or with compression off, to size a device that does not. It makes no resources.
RvtMemoryEstimate EstimateRvtMemory(const RvtConfig& config);

// What the module reads of the host each frame: the host makes one per frame, when it makes the frame's host data, and carries it there
// (ORGModuleServices/Modules/HostFrame.h: its IHostExecutionData answers Get<std::shared_ptr<const org::terrain::Frame>>()).
struct Frame {
    gpu::TerrainFrameConstants constants{};   // uploaded as res::Frame (rvtEnabled: the host's switch; the module clears it without the RVT;
                                              // contentRevision: the module's, from the field below)
    RvtConfig rvt{};                          // clamped (RvtConfig::Clamped); its shape equals the build's
    // What the terrain is: any change drops the RVT's pages on the GPU, without a graph build. A host advances it when it publishes
    // another terrain or other layers. The module adds the settings its bake reads (source texels per world, stochastic tiling).
    // Texture streaming needs no change of it: a page short of a texture is baked again when the texture improves.
    uint64_t contentRevision = 0;
};

// The frame an update, preparation or execution context's host data carries; null when there is none. Any thread.
inline std::shared_ptr<const Frame> ReadFrame(const org::IHostExecutionData* hostData) {
    return org::modules::ReadHostFrame<Frame>(hostData);
}

// What outlives a graph: the frame buffer and the RVT's pages, so every graph binds the same objects and a rebuilt graph keeps
// the resident pages. A host keeps one and makes it current before each build (EnsurePersistent).
struct Persistent {
    std::shared_ptr<org::Buffer> frame;                                           // res::Frame
    std::vector<std::pair<std::string, std::shared_ptr<org::Resource>>> rvt;     // the RVT's persistent resources by name; empty without
    RvtConfig rvtShape{};                                                         // the shape rvt was made for
    uint64_t generation = 0;                                                      // advances whenever rvt is made again or dropped

    // Drops the pages (made again, empty, at the next EnsurePersistent, which needs a graph build). A content change needs none of
    // this (Frame::contentRevision); a host calls it where the resources themselves must go.
    void InvalidateRvt() { rvt.clear(); ++generation; }
};

// Render thread, before a build: makes the frame buffer, and with rvt the RVT's resources for config's shape (again when the
// shape changed). Without rvt it leaves the pages as they are.
void EnsurePersistent(Persistent& persistent, const RvtConfig& config, bool rvt);

// Registers res::Frame and, with rvt, the RVT's persistent resources in a graph whose passes read the terrain. Every graph that
// samples the terrain registers them, the extension's included (it registers its per-build compression scratch itself).
void RegisterResources(org::RenderGraph& graph, const Persistent& persistent, bool rvt);

// Declares, on a host pass that calls terrain.sample, the frame, the material rows and (with rvt) the pages it reads and the
// request buffers it writes. Without rvt the pass's shaders still name the RVT, as optional slots: they bind as absent.
// Declaring the host's own texture reads (terrain.textures) is the host's.
void DeclareSampling(org::PassBuilder& builder, bool rvt);

// What DeclareSampling declares, as shader interface resources: for a host whose terrain sampling runs inside another module's
// passes, which declare a host shader interface's list. The list follows
// this module, so the host appends it rather than restating it. The RVT's entries are optional: a pass declares them only
// when its graph has the RVT.
std::vector<org::modules::ShaderInterfaceResource> SamplingInterfaceResources(bool rvt);

// The defines the module's kernels compile with (TERRAIN_RVT_COMPRESSED, TERRAIN_RVT_TELEMETRY), which a host forwards into
// its own kernels that sample the terrain. telemetry: the samplers count into res::RvtStats.
std::vector<org::modules::PipelineShaderDefine> ShaderDefines(const RvtConfig& config, bool telemetry);

struct Options {
    // Required. The host's module services: the passes declare their pipelines through its IModulePipelineService.
    org::modules::IModuleHost* host = nullptr;
    // The folder the host staged the module's shaders in (terrain_stage_module_shaders), which the module registers as its shader root (kShaderPrefix)
    // with the host's pipeline service. Empty: the host registered the root itself.
    std::filesystem::path shaderDirectory;
    // Required. The persistent resources, current for this build (EnsurePersistent with rvt and rvtConfig).
    std::shared_ptr<const Persistent> persistent;
    // The RVT's passes (on), or only the frame's upload (off: samplers evaluate directly).
    bool rvt = true;
    // Its settings at this build: the shape the resources were made for, and the defines.
    RvtConfig rvtConfig{};
    bool telemetry = false;
    // Where the passes go, in order: after what writes this frame's requests' consumers last read (nothing does here: requests
    // are last frame's) and before the first pass that samples the terrain.
    org::ExternalInsertPoint insertPoint;
    std::string techniquePath = "Terrain";
    // What the host's terrain.textures implementation reads, declared on the RVT's passes that call it (the stale-page
    // refresh and the bake).
    std::function<void(org::PassBuilder&)> declareTextures;
    // A host bake (README.md, "Host bake"): the bake's pipeline compiles with TERRAIN_RVT_HOST_BAKE and these defines, and includes
    // the host's TerrainHost/terrain_rvt_bake.hlsli, whose TerrainHostBakeSurface gives each texel's surface (the host's own
    // material, say). declare declares what that file reads on the bake pass. Off: the module's evaluation.
    struct HostBake {
        bool enabled = false;
        std::vector<org::modules::PipelineShaderDefine> defines;
        std::function<void(org::PassBuilder&)> declare;
    };
    HostBake rvtBake;
};

// The frame's upload and, with Options::rvt, the RVT's passes: frame reset, request resolve and stale-page refresh, the bake's
// arguments, the bake, the encoding (with compression), finalization, the height resident cache and the request clear.
std::unique_ptr<org::IRenderGraphExtension> MakeExtension(Options options);

} // namespace org::terrain
