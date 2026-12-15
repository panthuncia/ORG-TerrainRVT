# ORGTerrain

Terrain texturing for OpenRenderGraph hosts. It provides a data-driven layered splat material, with per-region layer weights,
stochastic tiling, height blending, parallax and glint. It also provides that material's runtime virtual texture (RVT): clipmapped
page tables, residency driven by sampler feedback, page baking, BC7/BC5 compression and a height cache. All of it runs on the GPU.

The module owns the material's evaluation and the RVT. The host owns what the terrain is, which textures exist and how they
stream, and how a surface is lit. A sample returns material parameters, never lit colour.

- `ORGTerrain::Terrain` (`include/Terrain/Terrain.h`):
  - `terrain::MakeExtension(Options)` builds a graph extension. It uploads the frame and, with the RVT, runs the RVT's passes.
  - `terrain::Persistent` and `terrain::EnsurePersistent` hold what outlives a graph: the frame buffer and the RVT's pages.
  - `terrain::RegisterResources` registers them in every graph whose passes sample the terrain.
  - `terrain::DeclareSampling` declares, on a host pass that samples, what the sample reads and writes.
  - `terrain::res::*` are the resource names the module's shaders read by.
- `include/Terrain/TerrainGpuTypes.h` holds the row and constant layouts. C++ and HLSL share it.

## What the host gives

**Material rows.** The host publishes them under `terrain::res::Sets`, `Layers`, `StochasticLayers`, `LayerRefs`, `Regions` and
`WeightBlocks`, laid out as in `TerrainGpuTypes.h`. It registers the `Terrain::` scan prefix with its descriptor-index patching.
The layers carry the host's own texture and sampler descriptors, plus a streaming id per texture.

**A frame each frame.** A `terrain::Frame`, carried in the frame's host data (`ORGModuleServices/Modules/HostFrame.h`: the host
makes it once, when it makes the host data). It holds:
- the camera, which centres the clipmap and is the parallax origin;
- the switches the material reads;
- the RVT's per-frame settings;
- `contentRevision`, a value the host changes whenever it publishes another terrain or other layers.

**Through `terrain::Options`:**

- `host`: a module host. The passes declare their pipelines through its `IModulePipelineService`.
- `persistent`, `rvt`, `rvtConfig`: the resources made current for this build, whether the RVT runs, and its shape.
- `insertPoint`: where the passes go. They must come before the first pass that samples the terrain. Requests are last frame's,
  so nothing this frame needs to come first. BasicRenderer computes the point from its recipe: after material binning, and
  before material evaluation and the descriptor resolve.
- `declareTextures`: what the host's texture implementation reads. It is declared on the RVT passes that sample textures (the
  stale-page refresh and the bake).
- `telemetry`, `techniquePath`.

**Through two HLSL interfaces**, resolved from the host's shader include path:

| File | Interface | What it is |
|---|---|---|
| `TerrainHost/terrain_textures.hlsli` | `terrain.textures`, implemented by the host | Sample a layer texture by gradient through the host's streaming. Return its full size and finest resident mip. Ask for a finer mip. A host without streaming samples the descriptor as is. `include/terrainTextures.hlsli` documents the contract. |
| `TerrainShaders/include/terrain.hlsli` | `terrain.sample`, called by the host | `TerrainEvaluateSurface` fills a `TerrainSurface` at a world position: from resident RVT pages where it can, requesting the footprint's pages, and by evaluating the material directly elsewhere. It also offers geometric-height samplers for displacement, and the base surface: `TerrainSampleSurface` reads a region's height lattice the host gives (`TerrainRegionInfo::surfaceHeightWord`) for its height, normal and, when the lattice carries them (`TERRAIN_SURFACE_FLAG_COLORS`), its vertex colours. |

The world convention is fixed: Y up, terrain x is world x, and terrain y is −world z. A host that evaluates ray hits defines
`TERRAIN_SECONDARY_HITS` and `TERRAIN_HIT_IS_PRIMARY()`. Secondary hits get no parallax, glint or stochastic tiling.

BasicRenderer is a worked example:
- `BasicRenderer/src/Integrations/Terrain/BrTerrain.cpp` covers settings, the frame and the extension.
- `BasicRenderer/shaders/host/terrain/terrain_textures.hlsli` implements texture streaming.
- `BasicRenderer/shaders/Include/materials/terrainMaterial.hlsli` carries `TerrainSurface` as terrain's own surface.
  BasicRenderer's terrain graph calls the surface nodes below, implemented in
  `BasicRenderer/shaders/host/terrain/terrain_material_nodes.hlsli`, which evaluate `TerrainEvaluateSurface` and turn the
  surface into the program's closure. The module names no materials type: a layer's glint is its own fields
  (`TerrainLayerInfo::glintDensity`, `glintMicroRoughness`, `glintFilterWidth`), not the materials module's packing.

**Surface nodes.** `shaders/terrain_providers.mtlx` (`kProviderLibrary`, staged at the shader root) declares three nodes for
a host whose materials compile from MaterialX node graphs: `ND_terrain_surface` (one slab with the dominant layer's glint),
`ND_terrain_height` and `ND_terrain_occlusion`. Each takes the world position, normal, vertex colour 0, the terrain set and the
sample flags. The document is data: the module links no materials library, and the host loads the document as a provider
library with `TerrainHost/` as the root its files resolve under. The host implements the functions it names in
`TerrainHost/terrain_material_nodes.hlsli`, and declares `SamplingInterfaceResources(true)` on the passes that run them (the
document's resource set `terrain.sampling`, `kSamplingResources`).

## The RVT

The passes run in this order at the insert point:

| Pass | What it does |
|---|---|
| `TerrainFramePass` | Uploads `terrain::res::Frame`. It always runs, with or without the RVT. |
| `TerrainRvtFrameResetPass` | Lays out the clip levels around the camera. It frees every page when uninitialized or when the content revision changed. |
| `TerrainRvtResolveMaterialRequestsPass` | Turns last frame's sampler requests into page allocations. Re-requests stale pages (see below). |
| `TerrainRvtBuildMaterialGenerateDispatchArgsPass` | Builds the bake's indirect arguments, capped at `maxGeneratedPagesPerFrame`. |
| `TerrainRvtGenerateMaterialPagesPass` | Bakes each allocated page by evaluating the layered material over it: height, albedo, normal and material. |
| `TerrainRvtEncodeMaterialPagesPass` | With compression only: encodes the baked tiles to BC7 (albedo, material) and BC5 (normal). |
| `TerrainRvtFinalizeGeneratedMaterialPagesPass` | Publishes the baked pages in the page table. |
| `TerrainRvtBuildHeightResidentCachePass` | Caches each entry's finest resident height page, for displacement. |
| `TerrainRvtClearFeedbackRequestsPass` | Clears the request masks for this frame's samplers. |

**Page life cycle.** A sampler that finds its page missing requests it and evaluates directly. Next frame the page is allocated
and baked, within the budget, and from then on samplers read it. Pages are evicted as the clipmap moves away.

**Stale pages.** A page is baked from whatever its textures had resident at that moment. The bake records the texture it was
most short of. With `refreshStalePages`, the page asks that texture for the mip it wanted, and is baked again once the mip
arrives. So texture streaming never needs an invalidation.

**Content changes.** The module folds the host's `Frame::contentRevision` with the settings the bake reads: source texels per
world unit and stochastic tiling. A change frees every page on the GPU, with no graph build. A change of shape is different:
page size, atlas, clip table, set and level counts, or compression. It needs a graph build. `EnsurePersistent` makes the
resources again, empty. A budget change keeps the pages and resizes only the per-build compression scratch.

**Compression.** It needs a device that writes BC blocks through a UINT view of the atlas (relaxed format casting on D3D12), and
a tile side that is a multiple of 4. The host says whether its device can (`RvtConfig::Clamped`).

**Displacement.** The geometric-height samplers read RVT height pages but never request them. Material evaluation of the same
surface requests them. A displaced surface that is never shaded falls back to direct height.

## Shaders

The host compiles the shaders at run time. `terrain_stage_module_shaders(<target> <dir>)` stages them into `<dir>`, which the
module registers as its shader root, the `TerrainShaders/` include prefix (`terrain::kShaderPrefix`), when the host passes
`<dir>` as `Options::shaderDirectory`. The host registers `TerrainHost/` (`terrain::kHostShaderPrefix`) for its implementation
of the texture interface. The staged layout:

- `<dir>/` holds the kernels: `TerrainRvt.hlsl` (reset, resolve, refresh, dispatch arguments, bake, finalize, height cache,
  clear) and `TerrainRvtEncode.hlsl`, and `terrain_providers.mtlx`, the surface nodes' declarations.
- `<dir>/include/` holds `terrain.hlsli` (what a host includes) and the material, parallax, RVT, encoder and texture-interface
  includes. It also holds `TerrainGpuTypes.h`.

Pipeline state names are `TerrainRvt.<Kernel>.PSO`. `terrain::ShaderDefines` gives the defines the kernels compile with
(`TERRAIN_RVT_COMPRESSED`, `TERRAIN_RVT_TELEMETRY`). A host forwards them into its own kernels that sample the terrain.

`TerrainModuleBoundaryAudit` (ctest) fails if any file here includes a header other than the module's own, the module ABI
(`ORGModuleServices/`) and the host texture interface, or names a host resource.

## Building

It builds as a subdirectory of a host that already has `OpenRenderGraph::OpenRenderGraph` and
`ORGModuleServices::ORGModuleServices`, or on its own:

```powershell
cmake -S . -B build -DORGTERRAIN_OPENRENDERGRAPH_DIR=<OpenRenderGraph> -DORGTERRAIN_MODULE_SERVICES_DIR=<ORGModuleServices>
```

The defaults are `external/OpenRenderGraph` and `external/ORGModuleServices`.
