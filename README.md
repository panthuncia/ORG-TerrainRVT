# ORGTerrain

Terrain texturing for OpenRenderGraph hosts. It provides a data-driven layered splat material, with per-region layer weights,
stochastic tiling, height blending, parallax and glint. It also provides that material's runtime virtual texture (RVT): clipmapped
page tables, residency driven by sampler feedback, page baking, BC7/BC5 compression and a height cache. All of it runs on the GPU.

The module owns the material's evaluation and the RVT. The host owns what the terrain is, which textures exist and how they
stream, and how a surface is lit. A sample returns material parameters, never lit colour.

- `ORGTerrain::Terrain` (`include/ORGTerrainRVT/Terrain.h`):
  - `terrain::MakeExtension(Options)` builds a graph extension. It uploads the frame and, with the RVT, runs the RVT's passes.
  - `terrain::Persistent` and `terrain::EnsurePersistent` hold what outlives a graph: the frame buffer and the RVT's pages.
  - `terrain::RegisterResources` registers them in every graph whose passes sample the terrain.
  - `terrain::DeclareSampling` declares, on a host pass that samples, what the sample reads and writes.
  - `terrain::EstimateRvtMemory` gives the GPU memory a set of RVT settings takes, by resource group (see "Memory" below).
  - `terrain::res::*` are the resource names the module's shaders read by.
- `include/ORGTerrainRVT/TerrainGpuTypes.h` holds the row and constant layouts. C++ and HLSL share it.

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
library with `TerrainHost/` as the root its files resolve under. Its serialized form, `terrain_providers.mtlx.bin` (staged
beside it), is what a host without MaterialX reads; the materials module's `MaterialsProviderLibraries` writes it from the
document, so rerun that tool after editing the document (its check test fails until then). The host implements the functions it names in
`TerrainHost/terrain_material_nodes.hlsli`, and declares `SamplingInterfaceResources(true)` on the passes that run them (the
document's resource set `terrain.sampling`, `kSamplingResources`).

The same document declares the per-layer nodes a graph builds the material from: `ND_terrain_layer` (one layer of a region's
list at the position: its paint weight, base colour, tangent-space-blended normal, roughness, metallic, height, height scale
and dielectric F0),
`ND_terrain_layer_occlusion`, `ND_terrain_rvt` (the resident RVT page at the position, with `valid` 0 on a miss) and
`ND_terrain_glint` (the dominant layer's glint fields). It also declares the record list `terrain.layers` (`kLayerList`): one
record per layer of a region (`slot`, `layer`, `flags`, `uv_scale`), addressed world-planar over the regions' grid. The host
publishes it under the exports `kLayerListRecordsExport` and `kLayerListStateExport` from the rows it already publishes.

**Reflectance.** A layer's F0 is `lerp(level, albedo, metallic)`, where `level` is `TerrainLayerInfo::specularLevel` times the
alpha of its RMAOS texture (Community Shaders' rule); a layer without that texture has 0.04. `level` is clamped to 0.2, the
largest a page stores. A blend carries one `TerrainSurface::dielectricF0`: the layers' levels weighed by their paint weight
times `1 - metallic`, so the blend's dielectric term is exactly the layers'. A host turns the surface into its closure with
`F0 = lerp(dielectricF0, albedo, metallic)`. The formulas are in `ORGTerrainRVT/TerrainDielectric.h`, shared by the shaders and
C++.

## Terrain as a graph

`shaders/terrain_material.mtlx` (`kMaterialDocument`) is the terrain's material as a document, in two forms:

- `M_terrain` (`kCustomNodeMaterial`): the surface, height and occlusion nodes above. The module's own evaluation, unchanged.
- `M_terrain_land` (`kLandMaterial`): the layers folded over `terrain.layers` by `shaders/terrain_land.mtlx` (`kLandLibrary`).
  `ND_terrain_land_layer` is a parameter fold's body: it reads a layer through `ND_terrain_layer`, weighs it by its paint weight
  times `exp(height * land_sharpness)`, and makes one slab of it. The fold's default is the RVT's surface, which fills the
  weight the layers leave; where the RVT page is resident the layers are skipped and weigh 0. A second fold sums the layers'
  occlusion. `land_sharpness` (default 0) sharpens the transitions by height.

Both forms take the same constants (`kMaterialConstants`: `terrain_set`, `sample_flags`, `displacement_min`, `displacement_max`,
`land_sharpness`) and give the same displacement and blend height. Both multiply the displacement by the host value
`terrain.displacement_scale` (1 where the host provides none), so the program returns the final offset. They
differ where the folded form cannot do what the custom node does:
- Normals: the fold merges the layers' slabs, so their normals are merged by the material fit (pairwise, in world space) rather
  than blended in the layers' derivative space. Where layers cross, the normals differ by a few degrees, and the RVT baked from
  the folded form carries the same.
- Per-pixel adjustments a host makes to the surface (a normal spread, a displacement's normal blend) apply to each layer and to
  the RVT's surface before the merge, not to the blend, so the result is close, not equal.
- Debug views are the custom node's only, and the folded form's glint footprint comes from the world position's gradients.
- Cost: the folded form reads the region's layers once per layer node (no shared context between nodes), and its fold runs
  even where the RVT page is resident (the layers weigh 0 there).

The module ships the documents and loads neither: it links no MaterialX and no materials library. A host that compiles
MaterialX documents loads `kMaterialDocument` over its libraries and the module's (`kProviderLibrary`, `kLandLibrary`), sets
the constants, and picks a form.

BasicRenderer loads the document through `ORGMaterialsMtlx` and uses the custom-node form by default; `BR_TERRAIN_FORM=land`
picks the folded form, and its preprocess compiles both forms' programs. Measured at SaveLab's terrain pose, the folded form
costs about 47% more in `EvaluateMaterialGroupsPass` (1.23 against 1.81 ms), and 2.1 times as much on the demo terrain, which
has no RVT; both forms are kept, custom the default (LS6). BasicRenderer's
`Scripting/Scenarios/Materials/terrain_examples.mtlx` shows rules written on each form (`M_terrain_land_rules`,
`M_terrain_custom_rules`: height sharpness, a noise detail weight, slope and altitude snow, vertex colour), bound to the demo
terrain by its `terrain-examples` scenario.

**Host bake.** With `Options::rvtBake` enabled, the RVT bake (`TerrainRvtGenerateMaterialPagesPass`) compiles with
`TERRAIN_RVT_HOST_BAKE` and the bake's defines, and fills each texel by calling the host's
`TerrainHostBakeSurface(set, position, dpdx, dpdy, inout TerrainSurface)` from `TerrainHost/terrain_rvt_bake.hlsli` instead of
evaluating the layers itself. It returns false where the host has nothing, and the texel is left empty. `rvtBake.declare` adds
what the host's bake reads to the pass. A host uses it to bake the RVT from the same graph its materials evaluate.

## The RVT

The passes run in this order at the insert point:

| Pass | What it does |
|---|---|
| `TerrainFramePass` | Uploads `terrain::res::Frame`. It always runs, with or without the RVT. |
| `TerrainRvtFrameResetPass` | Lays out the clip levels around the camera. It frees every page when uninitialized or when the content revision changed: every thread decides that from the last frame's info, and a second dispatch then publishes this frame's. |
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

**Dielectric F0.** The albedo page's alpha holds `dielectricF0 / 0.2`, a step of 0.0008. The default 0.04 is byte 51: it comes
back as exactly 0.04, and the colours of default terrain compress as with a constant alpha. Where layers of different levels
meet inside a 4 x 4 block, the colours share the block's one axis with the level and fit a little worse.

**Content changes.** The module folds the host's `Frame::contentRevision` with the settings the bake reads: source texels per
world unit and stochastic tiling. A change frees every page on the GPU, with no graph build. A change of shape is different:
page size, atlas, clip table, set and level counts, or compression. It needs a graph build. `EnsurePersistent` makes the
resources again, empty. A budget change keeps the pages and resizes only the per-build compression scratch.

**Compression.** It needs a device that writes BC blocks through a UINT view of the atlas (relaxed format casting on D3D12), and
a tile side that is a multiple of 4. The host says whether its device can (`RvtConfig::Clamped`).

**Memory.** `terrain::EstimateRvtMemory(config)` returns what a set of settings allocates, in bytes by resource group, without
making anything. It sums the descriptions the module makes its resources from, so the two cannot differ. It clamps the config as
`RvtConfig::Clamped(true)` does; for a device without BC writes, give it a config clamped for that device or with `compression`
off. A heap's alignment and a texture's padding come on top.

`RvtConfig`'s defaults suit a first host: one landscape around one camera.

| Group | Defaults | Without compression | Grows with |
|---|---|---|---|
| `atlas` | 203.2 MiB | 569.0 MiB | `atlasPagesWide` x `atlasPagesHigh` x `atlasPoolCount`, and the tile side squared |
| `pageTable` | 52.0 MiB | 52.0 MiB | `maxTerrainSets` x `maxClipLevels` x `clipPageTableResolution` squared (104 bytes an entry) |
| `physicalPages` | 0.2 MiB | 0.2 MiB | the atlas's pages |
| `fixed` | under 0.1 MiB | under 0.1 MiB | hardly at all |
| `scratch` | 13.5 MiB | 0 | `maxGeneratedPagesPerFrame`; transient, so it can share memory with a graph's other resources |
| `Total()` | 268.9 MiB | 621.2 MiB | |

- The atlas is 48 x 48 pages of 128 texels, one slice. Enlarge it if pages are still being baked with the camera at rest
  (`generatedPages` and `allocationFailures` in `Terrain::RvtStats`, with `telemetry`). `atlasPagesWide = 0` takes as many pages
  as fit a 16384-texel side; with both sides so, the atlas is 1.24 GiB compressed and 3.5 GiB not.
- `maxTerrainSets` is 2: the sets that can have pages at once. Samples of a set past it evaluate the material directly. A host
  with one terrain can use 1 and save 26 MiB.
- `maxClipLevels` is 16, two more than the 14 in use (`mipCount`), so a host can raise `mipCount` a little each frame without
  making the resources again. Every level costs 1.6 MiB a set.
- `maxGeneratedPagesPerFrame` is 64. A larger budget fills the view sooner after a cut and costs 0.21 MiB of scratch a page:
  1024 pages take 217 MiB.

**Displacement.** The geometric-height samplers read RVT height pages but never request them. Material evaluation of the same
surface requests them. A displaced surface that is never shaded falls back to direct height.

## Shaders

The host compiles the shaders at run time. `terrain_stage_module_shaders(<target> <dir>)` stages them into `<dir>`, which the
module registers as its shader root, the `TerrainShaders/` include prefix (`terrain::kShaderPrefix`), when the host passes
`<dir>` as `Options::shaderDirectory`. The host registers `TerrainHost/` (`terrain::kHostShaderPrefix`) for its implementation
of the texture interface. The staged layout:

- `<dir>/` holds the kernels: `TerrainRvt.hlsl` (reset, resolve, refresh, dispatch arguments, bake, finalize, height cache,
  clear) and `TerrainRvtEncode.hlsl`, and the documents: `terrain_providers.mtlx` (the nodes' and the record list's
  declarations), `terrain_land.mtlx` (the fold's bodies) and `terrain_material.mtlx` (the material in both forms).
- `<dir>/include/` holds `terrain.hlsli` (what a host includes) and the material, parallax, RVT, encoder and texture-interface
  includes. It also holds `TerrainGpuTypes.h` and `TerrainDielectric.h`.

Pipeline state names are `TerrainRvt.<Kernel>.PSO`. `terrain::ShaderDefines` gives the defines the kernels compile with
(`TERRAIN_RVT_COMPRESSED`, `TERRAIN_RVT_TELEMETRY`). A host forwards them into its own kernels that sample the terrain.

`TerrainModuleBoundaryAudit` (ctest) fails if any file here includes a header other than the module's own, the module ABI
(`ORGModuleServices/`) and the host's interfaces (`TerrainHost/terrain_*`: textures, and the bake), or names a host resource.

## Building

It builds as a subdirectory of a host that already has `OpenRenderGraph::OpenRenderGraph` and
`ORGModuleServices::ORGModuleServices`, or on its own:

```powershell
cmake -S . -B build -DORG_MODULE_SERVICES_DIR=<ORGModuleServices> -DCMAKE_TOOLCHAIN_FILE=<vcpkg>/scripts/buildsystems/vcpkg.cmake
```

OpenRenderGraph, BasicRHI, BasicTelemetry and tree-sitter-hlsl are looked for beside ORGModuleServices. When they are elsewhere, name them with
`ORG_OPENRENDERGRAPH_DIR`, `ORG_BASICRHI_DIR`, `ORG_BASIC_TELEMETRY_DIR` and `ORG_MODULE_SERVICES_TREE_SITTER_HLSL_DIR`. These variables are the same
for every ORG module, and work in a host's build too. All of them are at `https://github.com/panthuncia/<name>`. Their packages, as vcpkg names them: spdlog,
flecs, boost-container-hash, directxmath, directx-headers, vulkan-headers (also with the Vulkan backend off), tracy, tbb and tree-sitter.

`ORGTERRAIN_BUILD_TESTS` builds the tests: on by default on its own, off in a host.
