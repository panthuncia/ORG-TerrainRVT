#include <ORGTerrainRVT/Terrain.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstring>
#include <stdexcept>
#include <string>
#include <utility>
#include <vector>

#include <spdlog/spdlog.h>

#include <ORGModuleServices/Modules/ModuleHost.h>
#include <ORGModuleServices/Modules/ModulePipelineService.h>
#include <ORGModuleServices/Modules/PassRevision.h>
#include <ORGModuleServices/Modules/RecordHelpers.h>
#include <ORGModuleServices/Modules/ShaderInterfaceDeclare.h>

#include "Render/MemoryIntrospectionAPI.h"
#include "Render/PassBuilders.h"
#include "Render/RenderGraph/RenderGraph.h"
#include "Render/Runtime/UploadTypes.h"
#include "RenderPasses/Base/TypedRenderGraphPass.h"
#include "Resources/Buffers/Buffer.h"
#include "Resources/PixelBuffer.h"
#include "Resources/TextureDescription.h"

namespace org::terrain {

namespace {

using MiscConstants = org::modules::record::MiscConstants;

constexpr uint32_t kMaxDispatchGroupsX = 65535u;
constexpr uint32_t kMaxAtlasTextureSide = 16384u;
constexpr const char* kUsageHint = "Terrain RVT";

constexpr uint32_t kFrameBufferBytes = (sizeof(gpu::TerrainFrameConstants) + 255u) & ~255u;

struct DispatchArguments { uint32_t x, y, z; };

uint32_t FloatBits(float value) {
    uint32_t bits = 0u;
    std::memcpy(&bits, &value, sizeof(bits));
    return bits;
}

// ---- Resources. What each one is comes from these descriptions, which both the resources and EstimateRvtMemory are made from.

struct BufferDesc {
    std::string_view name;
    const char* debugName;
    uint32_t elements;
    size_t stride;
    uint64_t RvtMemoryEstimate::* group;
    bool indirectArguments = false;

    uint64_t Bytes() const { return uint64_t(elements) * stride; }
};

// The RVT's persistent buffers.
std::array<BufferDesc, 13> RvtBufferDescs(const RvtConfig& config) {
    using Group = RvtMemoryEstimate;
    const uint32_t entries = config.MaxPageTableEntries();
    const uint32_t physicalPages = config.MaxPhysicalPages();
    return { {
        { res::RvtInfo, "TerrainRvt::Info", 1, sizeof(gpu::TerrainRvtInfo), &Group::fixed },
        { res::RvtClipInfos, "TerrainRvt::ClipInfos", config.MaxClipInfoCount(), sizeof(gpu::TerrainRvtClipInfo), &Group::fixed },
        { res::RvtPageTable, "TerrainRvt::PageTable", entries, sizeof(uint32_t), &Group::pageTable },
        { res::RvtPageKeys, "TerrainRvt::PageKeys", entries, sizeof(gpu::TerrainRvtPageTag), &Group::pageTable },
        { res::RvtPhysicalPageOwner, "TerrainRvt::PhysicalPageOwner", physicalPages, sizeof(uint32_t) * 4u, &Group::physicalPages },
        { res::RvtPhysicalPageAtlas, "TerrainRvt::PhysicalPageAtlas", physicalPages, sizeof(gpu::TerrainRvtPhysicalPageAtlasInfo), &Group::physicalPages },
        { res::RvtHeightResidentCache, "TerrainRvt::HeightResidentCache", entries, sizeof(gpu::TerrainRvtHeightResidentCacheEntry), &Group::pageTable },
        { res::RvtRequestMasks, "TerrainRvt::RequestMasks", entries, sizeof(uint32_t), &Group::pageTable },
        { res::RvtRequestList, "TerrainRvt::RequestList", entries, sizeof(gpu::TerrainRvtPageRequest), &Group::pageTable },
        { res::RvtCounters, "TerrainRvt::Counters", gpu::TERRAIN_RVT_COUNTER_COUNT, sizeof(uint32_t), &Group::fixed },
        { res::RvtGenerationList, "TerrainRvt::GenerationList", physicalPages, sizeof(gpu::TerrainRvtGenerationRequest), &Group::physicalPages },
        { res::RvtStats, "TerrainRvt::Stats", 1, sizeof(gpu::TerrainRvtStats), &Group::fixed },
        { res::RvtGenerateDispatchArgs, "TerrainRvt::GenerateDispatchArgs", 1, sizeof(DispatchArguments), &Group::fixed, true },
    } };
}

constexpr BufferDesc kEncodeDispatchArgs{ res::RvtEncodeDispatchArgs, "TerrainRvt::EncodeDispatchArgs", 1, sizeof(DispatchArguments),
    &RvtMemoryEstimate::scratch, true };

// Compression scratch: a tile per page of the per-frame budget, written by the bake and read by the encoder in the same
// frame. A uint per texel: albedo and material as RGBA8, the normal's xy as two 16-bit values (for BC5's endpoint fit).
std::array<BufferDesc, 3> ScratchBufferDescs(const RvtConfig& config) {
    const uint32_t texels = config.TileSide() * config.TileSide() * config.maxGeneratedPagesPerFrame;
    constexpr auto group = &RvtMemoryEstimate::scratch;
    return { {
        { res::RvtScratchAlbedo, "TerrainRvt::ScratchAlbedo", texels, sizeof(uint32_t), group },
        { res::RvtScratchNormal, "TerrainRvt::ScratchNormal", texels, sizeof(uint32_t), group },
        { res::RvtScratchMaterial, "TerrainRvt::ScratchMaterial", texels, sizeof(uint32_t), group },
    } };
}

// compressedFormat: the block-compressed format, used with compression. Its UAV is one R32G32B32A32_UINT texel per block,
// which TerrainRvtEncodePagesCS writes; readers sample the compressed format.
struct AtlasDesc {
    std::string_view name;
    const char* debugName;
    rhi::Format format;
    uint32_t channels;
    rhi::Format compressedFormat = rhi::Format::Unknown;

    bool Compressed(const RvtConfig& config) const { return config.compression && compressedFormat != rhi::Format::Unknown; }
    uint64_t Bytes(const RvtConfig& config) const {
        const rhi::BlockInfo block = rhi::GetBlockInfo(Compressed(config) ? compressedFormat : format);
        return uint64_t(config.atlasPagesWide * config.TileSide() / block.blockWidth) * (config.atlasPagesHigh * config.TileSide() / block.blockHeight)
            * config.atlasPoolCount * block.bytesPerBlock;
    }
};

constexpr std::array<AtlasDesc, 4> kAtlasDescs{ {
    { res::RvtHeightAtlas, "TerrainRvt::HeightAtlas", rhi::Format::R16_Float, 1 },
    { res::RvtAlbedoAtlas, "TerrainRvt::AlbedoAtlas", rhi::Format::R8G8B8A8_UNorm, 4, rhi::Format::BC7_UNorm },
    // A [0,1]-packed tangent normal (w unused): 10 bits per channel match FP16 over that range at half the size. Compressed,
    // only its xy (BC5): readers rebuild z (TerrainRvtDecodeNormal).
    { res::RvtNormalAtlas, "TerrainRvt::NormalAtlas", rhi::Format::R10G10B10A2_UNorm, 4, rhi::Format::BC5_UNorm },
    { res::RvtMaterialAtlas, "TerrainRvt::MaterialAtlas", rhi::Format::R8G8B8A8_UNorm, 4, rhi::Format::BC7_UNorm },
} };

std::shared_ptr<org::Buffer> MakeBuffer(const BufferDesc& desc) {
    auto buffer = org::Buffer::CreateUnmaterializedStructuredBuffer(rhi::ContentLifetime::Persistent, desc.elements, static_cast<uint32_t>(desc.stride), true,
        desc.indirectArguments, false, rhi::HeapType::DeviceLocal);
    buffer->SetAllowAlias(false);
    buffer->SetName(desc.debugName);
    org::memory::SetResourceUsageHint(*buffer, kUsageHint);
    return buffer;
}

std::shared_ptr<org::Buffer> MakeFrameBuffer() {
    auto buffer = org::Buffer::CreateShared(rhi::ContentLifetime::Persistent, rhi::HeapType::DeviceLocal, kFrameBufferBytes, false);
    buffer->SetName("Terrain::Frame");
    org::BufferBase::DescriptorRequirements views{};
    views.createCBV = true;
    views.cbvDesc = { .byteOffset = 0, .byteSize = kFrameBufferBytes };
    buffer->SetDescriptorRequirements(views);
    buffer->RefreshDescriptorContents();
    org::memory::SetResourceUsageHint(*buffer, "Terrain");
    return buffer;
}

std::shared_ptr<org::Resource> MakeAtlas(const RvtConfig& config, const AtlasDesc& atlas) {
    org::TextureDescription desc;
    desc.contentLifetime = rhi::ContentLifetime::Persistent; // pages stay resident
    desc.arraySize = config.atlasPoolCount;
    desc.channels = atlas.channels;
    desc.isCubemap = false;
    desc.isArray = true;
    desc.hasSRV = true;
    desc.hasUAV = true;
    desc.hasNonShaderVisibleUAV = true;
    desc.format = atlas.format;
    desc.srvFormat = atlas.format;
    desc.uavFormat = atlas.format;
    desc.allowAlias = false;
    if (atlas.Compressed(config)) {
        desc.format = atlas.compressedFormat;
        desc.srvFormat = atlas.compressedFormat;
        desc.uavFormat = rhi::Format::R32G32B32A32_UInt;
        desc.castableFormats = { rhi::Format::R32G32B32A32_UInt };
        desc.hasNonShaderVisibleUAV = false;
    }
    desc.imageDimensions.push_back({ config.atlasPagesWide * config.TileSide(), config.atlasPagesHigh * config.TileSide(), 0, 0 });
    auto texture = org::PixelBuffer::CreateSharedUnmaterialized(desc);
    texture->SetName(atlas.debugName);
    org::memory::SetResourceUsageHint(*texture, kUsageHint);
    return texture;
}

std::vector<std::pair<std::string, std::shared_ptr<org::Resource>>> MakeRvtResources(const RvtConfig& config) {
    std::vector<std::pair<std::string, std::shared_ptr<org::Resource>>> out;
    for (const BufferDesc& desc : RvtBufferDescs(config)) out.emplace_back(std::string(desc.name), MakeBuffer(desc));

    const RvtMemoryEstimate memory = EstimateRvtMemory(config);
    const auto mib = [](uint64_t bytes) { return static_cast<double>(bytes) / (1024.0 * 1024.0); };
    spdlog::info("Terrain RVT atlas allocation: compressed={} pageSize={} border={} tileSide={} pages={}x{} pools={} texture={}x{} "
        "totalAtlasBytes={} ({:.2f} MiB) persistent={:.2f} MiB scratch={:.2f} MiB", config.compression, config.pageSize, config.borderTexels,
        config.TileSide(), config.atlasPagesWide, config.atlasPagesHigh, config.atlasPoolCount, config.atlasPagesWide * config.TileSide(),
        config.atlasPagesHigh * config.TileSide(), memory.atlas, mib(memory.atlas), mib(memory.Persistent()), mib(memory.scratch));
    for (const AtlasDesc& atlas : kAtlasDescs) out.emplace_back(std::string(atlas.name), MakeAtlas(config, atlas));
    return out;
}

// ---- Passes.

struct Shared {
    Options options;
    org::modules::IModulePipelineService* pipelines = nullptr;
    std::vector<org::modules::PipelineShaderDefine> defines;

    std::shared_ptr<const Frame> ReadFrame(const org::IHostExecutionData* hostData) const {
        return org::terrain::ReadFrame(hostData);
    }
    org::modules::ModulePipeline Declare(const wchar_t* file, const wchar_t* entry, std::string name) const {
        return pipelines->DeclarePipeline(org::modules::ComputePipeline(std::wstring(L"TerrainShaders/") + file, entry, std::move(name), defines));
    }
    // The bake's pipeline: with a host bake, its define and the host's.
    org::modules::ModulePipeline DeclareBake(const wchar_t* file, const wchar_t* entry, std::string name) const {
        if (!options.rvtBake.enabled) return Declare(file, entry, std::move(name));
        std::vector<org::modules::PipelineShaderDefine> bakeDefines = defines;
        bakeDefines.push_back({ L"TERRAIN_RVT_HOST_BAKE", L"1" });
        bakeDefines.insert(bakeDefines.end(), options.rvtBake.defines.begin(), options.rvtBake.defines.end());
        return pipelines->DeclarePipeline(
            org::modules::ComputePipeline(std::wstring(L"TerrainShaders/") + file, entry, std::move(name), std::move(bakeDefines)));
    }
    void DeclareTextures(org::PassBuilder& builder) const {
        if (options.declareTextures) options.declareTextures(builder);
    }
    // The build's shape (it sized the resources and the scratch) with the frame's per-frame settings, or the build's when the
    // host posts none.
    RvtConfig Config(const org::IHostExecutionData* hostData) const {
        RvtConfig config = options.rvtConfig;
        if (const auto frame = ReadFrame(hostData)) {
            config.mipCount = std::clamp(frame->rvt.mipCount, 1u, config.maxClipLevels);
            config.mipOffset = frame->rvt.mipOffset;
            config.sourceTexelsPerWorld = frame->rvt.sourceTexelsPerWorld;
            config.refreshStalePages = frame->rvt.refreshStalePages;
        }
        return config;
    }
};

struct DispatchFrame {
    uint32_t groupsX = 0;
    uint32_t groupsY = 1;
    bool operator==(const DispatchFrame&) const = default;
};

DispatchFrame DispatchForItems(uint32_t itemCount, uint32_t threadsPerGroup) {
    const uint32_t groupCount = std::max(1u, (itemCount + threadsPerGroup - 1u) / threadsPerGroup);
    const uint32_t x = std::min(groupCount, kMaxDispatchGroupsX);
    return { x, std::max(1u, (groupCount + x - 1u) / x) };
}

void AppendRevision(std::vector<uint64_t>& out, const DispatchFrame& dispatch) {
    out.push_back(dispatch.groupsX | (uint64_t{ dispatch.groupsY } << 32));
}

void FillInfoRootConstants(const RvtConfig& config, MiscConstants& constants) {
    const uint32_t maxEntries = config.MaxPageTableEntries();
    constants[0] = config.pageSize;
    constants[1] = config.borderTexels;
    constants[2] = config.atlasPagesWide;
    constants[3] = config.atlasPagesHigh;
    constants[4] = maxEntries;
    constants[5] = maxEntries;
    constants[6] = config.MaxPhysicalPages();
    constants[7] = config.mipCount;
    constants[8] = config.clipPageTableResolution;
    constants[9] = FloatBits(config.BasePageWorldSize());
    constants[10] = config.maxTerrainSets;
    constants[11] = config.atlasPoolCount;
    constants[12] = config.maxClipLevels;
    constants[13] = config.MaxClipInfoCount();
    constants[14] = config.maxGeneratedPagesPerFrame;
    constants[15] = FloatBits(config.mipOffset);
}

void DeclareRows(org::PassBuilder& b) {
    b.ShaderResource(res::Sets, res::Layers, res::StochasticLayers, res::LayerRefs, res::Regions, res::WeightBlocks);
}

struct PipelineBindings {
    org::modules::ModulePipeline pipeline;
};

// The frame constants every terrain sampler reads (res::Frame), uploaded each frame. First of the extension's passes; it records
// nothing.
// What the RVT's pages were baked from: the host's content revision and the frame's settings the bake reads (a page's world size
// and the layered material's stochastic tiling). The frame reset drops every page when it changes.
uint32_t ContentRevision(const Frame& frame) {
    const auto& c = frame.constants;
    const uint64_t words[] = { frame.contentRevision, FloatBits(frame.rvt.sourceTexelsPerWorld), c.stochasticSampling, c.stochasticDiffuse,
        c.stochasticNormal, c.stochasticDerivativeNormals, c.gaussianStochastic, FloatBits(c.stochasticBlendCurve) };
    uint64_t hash = 1469598103934665603ull;
    for (const uint64_t word : words) hash = (hash ^ word) * 1099511628211ull;
    return static_cast<uint32_t>(hash ^ (hash >> 32));
}

class FramePass final : public org::TypedRenderGraphPass<FramePass> {
public:
    explicit FramePass(std::shared_ptr<const Shared> shared) : m_shared(std::move(shared)) {}

    void Declare(org::PassBuilder& b) {
        b.ConstantBuffer(m_shared->options.persistent->frame);
    }
    void Update(const org::UpdateExecutionContext& execution) override {
        const auto frame = m_shared->ReadFrame(execution.hostData);
        if (!frame) return;
        gpu::TerrainFrameConstants constants = frame->constants;
        // Samplers read pages only while the RVT's passes run.
        if (!m_shared->options.rvt) constants.rvtEnabled = 0u;
        constants.contentRevision = ContentRevision(*frame);
        UploadBufferData(&constants, sizeof(constants), org::runtime::UploadTarget::FromShared(m_shared->options.persistent->frame), 0);
    }
    void Revision(std::vector<uint64_t>&) const {}
    static void Record(org::PassRecordContext&) {}

private:
    std::shared_ptr<const Shared> m_shared;
};

struct FrameResetFrame {
    MiscConstants constants{};
    DispatchFrame dispatch;
    bool operator==(const FrameResetFrame&) const = default;
};

struct FrameResetBindings {
    org::modules::ModulePipeline reset, publishInfo;
};

// Drops what no longer holds, then publishes the frame's RvtInfo: the reset compares it with the previous frame's in every
// thread, so it cannot replace it itself.
class FrameResetPass final : public org::TypedRenderGraphPass<FrameResetPass, FrameResetFrame, FrameResetBindings> {
public:
    explicit FrameResetPass(std::shared_ptr<const Shared> shared) : m_shared(std::move(shared)) {}

    FrameResetBindings Declare(org::PassBuilder& b) {
        b.PreferQueue(org::QueueKind::Compute).AutomaticQueueAssignment();
        b.UnorderedAccess(res::RvtInfo, res::RvtClipInfos, res::RvtPageTable, res::RvtPageKeys, res::RvtPhysicalPageOwner,
            res::RvtPhysicalPageAtlas, res::RvtRequestMasks, res::RvtCounters, res::RvtStats);
        b.ShaderResource(res::Sets);
        b.ConstantBuffer(res::Frame);
        m_bindings = { m_shared->Declare(L"TerrainRvt.hlsl", L"TerrainRvtFrameResetCS", "TerrainRvt.FrameReset.PSO"),
                       m_shared->Declare(L"TerrainRvt.hlsl", L"TerrainRvtPublishInfoCS", "TerrainRvt.PublishInfo.PSO") };
        return m_bindings;
    }
    void TakeFrameValues(const org::UpdateExecutionContext& execution) override {
        const RvtConfig config = m_shared->Config(execution.hostData);
        m_taken = {};
        FillInfoRootConstants(config, m_taken.constants);
        // The kernel sets up the page table's entries and the physical pages, by the same thread index.
        m_taken.dispatch = DispatchForItems(std::max(config.MaxPageTableEntries(), config.MaxPhysicalPages()), 64u);
    }
    void Revision(std::vector<uint64_t>& out) const {
        org::modules::AppendPipelineRevision(out, m_bindings.reset);
        org::modules::AppendPipelineRevision(out, m_bindings.publishInfo);
        org::modules::AppendRevisionRows(out, m_taken.constants.data(), m_taken.constants.size());
        AppendRevision(out, m_taken.dispatch);
    }
    FrameResetFrame Prepare(const FrameResetBindings&, const org::PassPrepareContext&) const { return m_taken; }
    static void Record(const FrameResetBindings& bindings, const FrameResetFrame& frame, org::PassRecordContext& context) {
        org::modules::record::DispatchCompute(context, bindings.reset, frame.constants, frame.dispatch.groupsX, frame.dispatch.groupsY);
        context.UavBarrier();
        org::modules::record::DispatchCompute(context, bindings.publishInfo, frame.constants, 1u, 1u);
    }

private:
    std::shared_ptr<const Shared> m_shared;
    FrameResetBindings m_bindings;
    FrameResetFrame m_taken{};
};

struct ResolveRequestsBindings {
    org::modules::ModulePipeline clear, resolve, refresh;
};

struct ResolveRequestsFrame {
    DispatchFrame resolve;
    DispatchFrame refresh;
    MiscConstants refreshConstants{};
    bool operator==(const ResolveRequestsFrame&) const = default;
};

// Resolve allocates and queues missing pages; the refresh dispatch after it scans resident pages that were short of a source
// texture (TerrainRvtRefreshStalePagesCS), keeps asking for it, and queues a re-render into the leftover budget.
class ResolveRequestsPass final : public org::TypedRenderGraphPass<ResolveRequestsPass, ResolveRequestsFrame, ResolveRequestsBindings> {
public:
    explicit ResolveRequestsPass(std::shared_ptr<const Shared> shared) : m_shared(std::move(shared)) {}

    ResolveRequestsBindings Declare(org::PassBuilder& b) {
        b.PreferQueue(org::QueueKind::Compute).AutomaticQueueAssignment();
        b.ShaderResource(res::RvtInfo, res::RvtRequestList, res::RvtRequestMasks, res::RvtPageKeys);
        b.UnorderedAccess(res::RvtCounters, res::RvtPageTable, res::RvtPhysicalPageOwner, res::RvtGenerationList, res::RvtStats);
        b.ConstantBuffer(res::Frame);
        m_shared->DeclareTextures(b);
        m_bindings = { m_shared->Declare(L"TerrainRvt.hlsl", L"TerrainRvtClearGenerationCounterCS", "TerrainRvt.ClearGenerationCounter.PSO"),
                       m_shared->Declare(L"TerrainRvt.hlsl", L"TerrainRvtResolveRequestsCS", "TerrainRvt.ResolveRequests.PSO"),
                       m_shared->Declare(L"TerrainRvt.hlsl", L"TerrainRvtRefreshStalePagesCS", "TerrainRvt.RefreshStalePages.PSO") };
        return m_bindings;
    }
    void TakeFrameValues(const org::UpdateExecutionContext& execution) override {
        const RvtConfig config = m_shared->Config(execution.hostData);
        m_taken = {};
        m_taken.resolve = DispatchForItems(config.maxGeneratedPagesPerFrame, 64u);
        m_taken.refresh = DispatchForItems(config.MaxPhysicalPages(), 64u);
        m_taken.refreshConstants[0] = config.refreshStalePages ? 1u : 0u;
    }
    void Revision(std::vector<uint64_t>& out) const {
        org::modules::AppendPipelineRevision(out, m_bindings.clear);
        org::modules::AppendPipelineRevision(out, m_bindings.resolve);
        org::modules::AppendPipelineRevision(out, m_bindings.refresh);
        AppendRevision(out, m_taken.resolve);
        AppendRevision(out, m_taken.refresh);
        out.push_back(m_taken.refreshConstants[0]);
    }
    ResolveRequestsFrame Prepare(const ResolveRequestsBindings&, const org::PassPrepareContext&) const { return m_taken; }
    static void Record(const ResolveRequestsBindings& bindings, const ResolveRequestsFrame& frame, org::PassRecordContext& context) {
        org::modules::record::DispatchCompute(context, bindings.clear, {}, 1u, 1u);
        context.UavBarrier();
        org::modules::record::DispatchCompute(context, bindings.resolve, {}, frame.resolve.groupsX, frame.resolve.groupsY);
        // Refreshes take only what new pages left of the generation budget.
        context.UavBarrier();
        org::modules::record::DispatchCompute(context, bindings.refresh, frame.refreshConstants, frame.refresh.groupsX, frame.refresh.groupsY);
    }

private:
    std::shared_ptr<const Shared> m_shared;
    ResolveRequestsBindings m_bindings;
    ResolveRequestsFrame m_taken{};
};

// A pass with one pipeline and one dispatch over a count of items the frame's settings give.
enum class ItemsOf { PageTableEntries, PhysicalPages };

class ItemsPass final : public org::TypedRenderGraphPass<ItemsPass, DispatchFrame, PipelineBindings> {
public:
    using DeclareFn = void (*)(org::PassBuilder&);
    ItemsPass(std::shared_ptr<const Shared> shared, const wchar_t* entry, const char* pso, ItemsOf items, DeclareFn declare)
        : m_shared(std::move(shared)), m_entry(entry), m_pso(pso), m_items(items), m_declare(declare) {}

    PipelineBindings Declare(org::PassBuilder& b) {
        b.PreferQueue(org::QueueKind::Compute).AutomaticQueueAssignment();
        m_declare(b);
        m_pipeline = m_shared->Declare(L"TerrainRvt.hlsl", m_entry, m_pso);
        return { m_pipeline };
    }
    void TakeFrameValues(const org::UpdateExecutionContext& execution) override {
        const RvtConfig config = m_shared->Config(execution.hostData);
        m_taken = DispatchForItems(m_items == ItemsOf::PageTableEntries ? config.MaxPageTableEntries() : config.MaxPhysicalPages(), 64u);
    }
    void Revision(std::vector<uint64_t>& out) const {
        org::modules::AppendPipelineRevision(out, m_pipeline);
        AppendRevision(out, m_taken);
    }
    DispatchFrame Prepare(const PipelineBindings&, const org::PassPrepareContext&) const { return m_taken; }
    static void Record(const PipelineBindings& bindings, const DispatchFrame& frame, org::PassRecordContext& context) {
        org::modules::record::DispatchCompute(context, bindings.pipeline, {}, frame.groupsX, frame.groupsY);
    }

private:
    std::shared_ptr<const Shared> m_shared;
    const wchar_t* m_entry;
    const char* m_pso;
    ItemsOf m_items;
    DeclareFn m_declare;
    org::modules::ModulePipeline m_pipeline;
    DispatchFrame m_taken{};
};

class BuildGenerateDispatchArgsPass final : public org::TypedRenderGraphPass<BuildGenerateDispatchArgsPass, org::EmptyPassFrameData, PipelineBindings> {
public:
    explicit BuildGenerateDispatchArgsPass(std::shared_ptr<const Shared> shared) : m_shared(std::move(shared)) {}

    PipelineBindings Declare(org::PassBuilder& b) {
        b.PreferQueue(org::QueueKind::Compute).AutomaticQueueAssignment();
        b.ShaderResource(res::RvtInfo, res::RvtCounters);
        b.UnorderedAccess(res::RvtGenerateDispatchArgs);
        if (m_shared->options.rvtConfig.compression) b.UnorderedAccess(res::RvtEncodeDispatchArgs);
        m_pipeline = m_shared->Declare(L"TerrainRvt.hlsl", L"TerrainRvtBuildGenerateDispatchArgsCS", "TerrainRvt.BuildGenerateDispatchArgs.PSO");
        return { m_pipeline };
    }
    void Revision(std::vector<uint64_t>& out) const { org::modules::AppendPipelineRevision(out, m_pipeline); }
    static void Record(const PipelineBindings& bindings, org::PassRecordContext& context) {
        org::modules::record::DispatchCompute(context, bindings.pipeline, {}, 1u);
    }

private:
    std::shared_ptr<const Shared> m_shared;
    org::modules::ModulePipeline m_pipeline;
};

struct IndirectBindings {
    org::modules::ModulePipeline pipeline;
    org::ResourceBindingToken arguments;
    org::modules::ModuleCommandSignature signature;
};

// The bake: one thread per texel of each queued page, through the material's direct evaluation or the host's (Options::rvtBake). Compressed, the material
// tiles go to the scratch and EncodePagesPass writes the atlases.
class GeneratePagesPass final : public org::TypedRenderGraphPass<GeneratePagesPass, org::EmptyPassFrameData, IndirectBindings> {
public:
    explicit GeneratePagesPass(std::shared_ptr<const Shared> shared) : m_shared(std::move(shared)) {}

    IndirectBindings Declare(org::PassBuilder& b) {
        b.PreferQueue(org::QueueKind::Compute).AutomaticQueueAssignment();
        b.ShaderResource(res::RvtInfo, res::RvtClipInfos, res::RvtCounters);
        DeclareRows(b);
        b.UnorderedAccess(res::RvtGenerationList, res::RvtHeightAtlas, res::RvtStats);
        if (m_shared->options.rvtConfig.compression) b.UnorderedAccess(res::RvtScratchAlbedo, res::RvtScratchNormal, res::RvtScratchMaterial);
        else b.UnorderedAccess(res::RvtAlbedoAtlas, res::RvtNormalAtlas, res::RvtMaterialAtlas);
        const auto arguments = b.IndirectArguments(res::RvtGenerateDispatchArgs);
        b.ConstantBuffer(res::Frame);
        m_shared->DeclareTextures(b);
        if (m_shared->options.rvtBake.enabled && m_shared->options.rvtBake.declare) m_shared->options.rvtBake.declare(b);
        m_pipeline = m_shared->DeclareBake(L"TerrainRvt.hlsl", L"TerrainRvtGeneratePagesCS", "TerrainRvt.GeneratePages.PSO");
        return { m_pipeline, arguments, m_shared->pipelines->DeclareCommandSignature(org::modules::RawDispatchCommandSignature()) };
    }
    void Revision(std::vector<uint64_t>& out) const { org::modules::AppendPipelineRevision(out, m_pipeline); }
    static void Record(const IndirectBindings& bindings, org::PassRecordContext& context) {
        org::modules::record::DispatchComputeIndirect(context, bindings.pipeline, {}, bindings.signature, bindings.arguments);
    }

private:
    std::shared_ptr<const Shared> m_shared;
    org::modules::ModulePipeline m_pipeline;
};

// Compressed atlases: encodes the tiles the bake left in the scratch and writes their blocks into the atlases' pages
// (TerrainRvtEncode.hlsl), before finalization publishes the pages.
class EncodePagesPass final : public org::TypedRenderGraphPass<EncodePagesPass, org::EmptyPassFrameData, IndirectBindings> {
public:
    explicit EncodePagesPass(std::shared_ptr<const Shared> shared) : m_shared(std::move(shared)) {}

    IndirectBindings Declare(org::PassBuilder& b) {
        b.PreferQueue(org::QueueKind::Compute).AutomaticQueueAssignment();
        b.ShaderResource(res::RvtInfo, res::RvtClipInfos, res::RvtCounters, res::RvtGenerationList, res::RvtScratchAlbedo,
            res::RvtScratchNormal, res::RvtScratchMaterial);
        b.UnorderedAccess(res::RvtAlbedoAtlas, res::RvtNormalAtlas, res::RvtMaterialAtlas);
        const auto arguments = b.IndirectArguments(res::RvtEncodeDispatchArgs);
        m_pipeline = m_shared->pipelines->DeclarePipeline(org::modules::ComputePipeline(L"TerrainShaders/TerrainRvtEncode.hlsl",
            L"TerrainRvtEncodePagesCS", "TerrainRvt.EncodePages.PSO", m_shared->defines));
        return { m_pipeline, arguments, m_shared->pipelines->DeclareCommandSignature(org::modules::RawDispatchCommandSignature()) };
    }
    void Revision(std::vector<uint64_t>& out) const { org::modules::AppendPipelineRevision(out, m_pipeline); }
    static void Record(const IndirectBindings& bindings, org::PassRecordContext& context) {
        org::modules::record::DispatchComputeIndirect(context, bindings.pipeline, {}, bindings.signature, bindings.arguments);
    }

private:
    std::shared_ptr<const Shared> m_shared;
    org::modules::ModulePipeline m_pipeline;
};

void DeclareFinalize(org::PassBuilder& b) {
    b.ShaderResource(res::RvtInfo, res::RvtGenerationList, res::RvtPageKeys);
    b.UnorderedAccess(res::RvtCounters, res::RvtPageTable, res::RvtPhysicalPageOwner);
    b.ConstantBuffer(res::Frame);
}

void DeclareHeightResidentCache(org::PassBuilder& b) {
    b.ShaderResource(res::RvtInfo, res::RvtClipInfos, res::RvtPageTable, res::RvtPageKeys);
    b.UnorderedAccess(res::RvtHeightResidentCache);
    b.ConstantBuffer(res::Frame);
}

void DeclareClearFeedback(org::PassBuilder& b) {
    b.ShaderResource(res::RvtInfo);
    b.UnorderedAccess(res::RvtRequestMasks, res::RvtCounters);
}

void RegisterScratch(org::RenderGraph& graph, const RvtConfig& config) {
    if (!config.compression) return;
    // Buffers, not textures: the alias planner pools by resource class, and the frame's buffer pool has room here, where a
    // texture would get a pool of its own. Made with every graph, never kept with the persistent resources.
    for (const BufferDesc& desc : ScratchBufferDescs(config)) {
        auto buffer = org::Buffer::CreateUnmaterializedStructuredBuffer(rhi::ContentLifetime::Transient, desc.elements, static_cast<uint32_t>(desc.stride), true,
            false, false, rhi::HeapType::DeviceLocal);
        buffer->SetAllowAlias(true);
        buffer->SetName(desc.debugName);
        org::memory::SetResourceUsageHint(*buffer, "Terrain RVT compression scratch");
        graph.RegisterResource(desc.name, buffer);
    }
    graph.RegisterResource(kEncodeDispatchArgs.name, MakeBuffer(kEncodeDispatchArgs));
}

// ---- The extension.

class Extension final : public org::IRenderGraphExtension {
public:
    explicit Extension(Options options) : m_options(std::move(options)) {
        if (!m_options.host) throw std::invalid_argument("terrain::MakeExtension: no module host");
        m_pipelines = m_options.host->GetService<org::modules::IModulePipelineService>();
        if (!m_pipelines) throw std::invalid_argument("terrain::MakeExtension: the host offers no pipeline service");
        org::modules::RegisterModuleShaderRoot(*m_pipelines, kShaderPrefix, m_options.shaderDirectory, { "Terrain::" });
        if (!m_options.persistent || !m_options.persistent->frame) throw std::invalid_argument("terrain::MakeExtension: no persistent resources");
        if (m_options.rvt && m_options.persistent->rvt.empty()) throw std::invalid_argument("terrain::MakeExtension: the RVT's resources were not made");
    }

    // The bake's compression scratch, per build: only these passes use it.
    void PrepareForBuild(org::RenderGraph& graph) override {
        if (m_options.rvt) RegisterScratch(graph, m_options.rvtConfig);
    }

    void GatherStructuralPasses(org::RenderGraph&, std::vector<org::ExternalPassDesc>& passes) override {
        auto shared = std::make_shared<Shared>();
        shared->options = m_options;
        shared->pipelines = m_pipelines;
        shared->defines = ShaderDefines(m_options.rvtConfig, m_options.telemetry);
        std::shared_ptr<const Shared> s = shared;

        const auto add = [&](const char* name, std::shared_ptr<org::RenderPass> pass) {
            passes.push_back(org::ExternalPassDesc::Compute(name, std::move(pass)).At(m_options.insertPoint).Technique(m_options.techniquePath));
        };
        add("TerrainFramePass", std::make_shared<FramePass>(s));
        if (!m_options.rvt) return;
        add("TerrainRvtFrameResetPass", std::make_shared<FrameResetPass>(s));
        add("TerrainRvtResolveMaterialRequestsPass", std::make_shared<ResolveRequestsPass>(s));
        add("TerrainRvtBuildMaterialGenerateDispatchArgsPass", std::make_shared<BuildGenerateDispatchArgsPass>(s));
        add("TerrainRvtGenerateMaterialPagesPass", std::make_shared<GeneratePagesPass>(s));
        if (m_options.rvtConfig.compression) add("TerrainRvtEncodeMaterialPagesPass", std::make_shared<EncodePagesPass>(s));
        add("TerrainRvtFinalizeGeneratedMaterialPagesPass", std::make_shared<ItemsPass>(s, L"TerrainRvtFinalizeGeneratedPagesCS",
            "TerrainRvt.FinalizeGeneratedPages.PSO", ItemsOf::PhysicalPages, DeclareFinalize));
        add("TerrainRvtBuildHeightResidentCachePass", std::make_shared<ItemsPass>(s, L"TerrainRvtBuildHeightResidentCacheCS",
            "TerrainRvt.BuildHeightResidentCache.PSO", ItemsOf::PageTableEntries, DeclareHeightResidentCache));
        add("TerrainRvtClearFeedbackRequestsPass", std::make_shared<ItemsPass>(s, L"TerrainRvtClearFeedbackRequestsCS",
            "TerrainRvt.ClearFeedbackRequests.PSO", ItemsOf::PageTableEntries, DeclareClearFeedback));
    }

private:
    Options m_options;
    org::modules::IModulePipelineService* m_pipelines = nullptr;
};

} // namespace

RvtConfig RvtConfig::Clamped(bool compressionSupported) const {
    RvtConfig c = *this;
    c.pageSize = std::clamp(c.pageSize, 16u, 512u);
    c.borderTexels = std::min(c.borderTexels, 16u);
    const uint32_t maxPagesPerAxis = std::max(1u, kMaxAtlasTextureSide / std::max(c.TileSide(), 1u));
    c.atlasPagesWide = std::clamp(c.atlasPagesWide == 0u ? maxPagesPerAxis : c.atlasPagesWide, 1u, maxPagesPerAxis);
    c.atlasPagesHigh = std::clamp(c.atlasPagesHigh == 0u ? maxPagesPerAxis : c.atlasPagesHigh, 1u, maxPagesPerAxis);
    c.atlasPoolCount = std::clamp(c.atlasPoolCount, 1u, 8u);
    c.clipPageTableResolution = std::clamp(c.clipPageTableResolution, 16u, 512u);
    c.maxTerrainSets = std::clamp(c.maxTerrainSets, 1u, 16u);
    c.maxClipLevels = std::clamp(c.maxClipLevels, 1u, 24u);
    c.mipCount = std::clamp(c.mipCount, 1u, c.maxClipLevels);
    c.mipOffset = std::clamp(c.mipOffset, -8.0f, 8.0f);
    c.sourceTexelsPerWorld = std::max(c.sourceTexelsPerWorld, 0.001f);
    // At most 2048: with compression, each page of the budget is a slice of the scratch.
    c.maxGeneratedPagesPerFrame = std::clamp(c.maxGeneratedPagesPerFrame, 1u, std::min(c.MaxPhysicalPages(), 2048u));
    const bool compression = c.compression && compressionSupported && c.TileSide() % 4u == 0u;
    if (c.compression && !compression) {
        static bool reported = false;
        if (!std::exchange(reported, true)) {
            spdlog::warn("Terrain RVT compression is off: {}", !compressionSupported
                ? "the device cannot write block-compressed textures through a UINT view (relaxed format casting)"
                : "the tile side (page size plus both borders) is not a multiple of 4");
        }
    }
    c.compression = compression;
    return c;
}

float RvtConfig::BasePageWorldSize() const {
    return std::max(static_cast<float>(pageSize) / sourceTexelsPerWorld, 0.125f);
}

bool RvtConfig::SameShape(const RvtConfig& o) const {
    return pageSize == o.pageSize && borderTexels == o.borderTexels && atlasPagesWide == o.atlasPagesWide && atlasPagesHigh == o.atlasPagesHigh
        && atlasPoolCount == o.atlasPoolCount && clipPageTableResolution == o.clipPageTableResolution && maxTerrainSets == o.maxTerrainSets
        && maxClipLevels == o.maxClipLevels && compression == o.compression;
}

RvtMemoryEstimate EstimateRvtMemory(const RvtConfig& config) {
    // Clamping a clamped config changes nothing, so this also takes the config a host already runs.
    const RvtConfig c = config.Clamped(true);
    RvtMemoryEstimate memory;
    memory.fixed = kFrameBufferBytes;
    for (const AtlasDesc& atlas : kAtlasDescs) memory.atlas += atlas.Bytes(c);
    for (const BufferDesc& desc : RvtBufferDescs(c)) memory.*desc.group += desc.Bytes();
    if (c.compression) {
        for (const BufferDesc& desc : ScratchBufferDescs(c)) memory.*desc.group += desc.Bytes();
        memory.*kEncodeDispatchArgs.group += kEncodeDispatchArgs.Bytes();
    }
    return memory;
}

void EnsurePersistent(Persistent& persistent, const RvtConfig& config, bool rvt) {
    if (!persistent.frame) persistent.frame = MakeFrameBuffer();
    if (!rvt) return;
    if (!persistent.rvt.empty() && persistent.rvtShape.SameShape(config)) {
        // The bake's budget sizes only each build's scratch (RegisterResources): the pages stay.
        persistent.rvtShape.maxGeneratedPagesPerFrame = config.maxGeneratedPagesPerFrame;
        return;
    }
    persistent.rvt = MakeRvtResources(config);
    persistent.rvtShape = config;
    ++persistent.generation;
}

void RegisterResources(org::RenderGraph& graph, const Persistent& persistent, bool rvt) {
    if (persistent.frame) graph.RegisterResource(res::Frame, persistent.frame);
    if (!rvt) return;
    for (const auto& [name, resource] : persistent.rvt) graph.RegisterResource(name, resource);
}

std::vector<org::modules::ShaderInterfaceResource> SamplingInterfaceResources(bool rvt) {
    using org::modules::ShaderInterfaceAccess;
    std::vector<org::modules::ShaderInterfaceResource> resources;
    const auto add = [&](std::string_view name, ShaderInterfaceAccess access) {
        resources.push_back({ .name = std::string(name), .access = access });
    };
    add(res::Frame, ShaderInterfaceAccess::ConstantBuffer);
    for (const auto name : { res::Sets, res::Layers, res::StochasticLayers, res::LayerRefs, res::Regions, res::WeightBlocks })
        add(name, ShaderInterfaceAccess::ShaderResource);
    if (!rvt) return resources;
    const size_t firstRvt = resources.size();
    for (const auto name : { res::RvtInfo, res::RvtClipInfos, res::RvtPageTable, res::RvtPageKeys, res::RvtPhysicalPageOwner,
             res::RvtPhysicalPageAtlas, res::RvtHeightResidentCache, res::RvtHeightAtlas, res::RvtAlbedoAtlas, res::RvtNormalAtlas,
             res::RvtMaterialAtlas })
        add(name, ShaderInterfaceAccess::ShaderResource);
    // The samplers' page requests, and their statistics with telemetry.
    for (const auto name : { res::RvtRequestMasks, res::RvtRequestList, res::RvtCounters, res::RvtStats })
        add(name, ShaderInterfaceAccess::UnorderedAccess);
    // Optional: a graph without the RVT has none of them, and the samplers name them as optional slots (terrainRvtCommon.hlsli).
    // DeclareSampling declares them all the same.
    for (size_t i = firstRvt; i < resources.size(); ++i) resources[i].optional = true;
    return resources;
}

void DeclareSampling(org::PassBuilder& builder, bool rvt) {
    for (const auto& resource : SamplingInterfaceResources(rvt)) org::modules::DeclareShaderInterfaceResource(builder, resource);
}

std::vector<org::modules::PipelineShaderDefine> ShaderDefines(const RvtConfig& config, bool telemetry) {
    std::vector<org::modules::PipelineShaderDefine> defines;
    if (telemetry) defines.push_back({ L"TERRAIN_RVT_TELEMETRY", L"1" });
    if (config.compression) defines.push_back({ L"TERRAIN_RVT_COMPRESSED", L"1" });
    return defines;
}

std::unique_ptr<org::IRenderGraphExtension> MakeExtension(Options options) {
    return std::make_unique<Extension>(std::move(options));
}

} // namespace org::terrain
