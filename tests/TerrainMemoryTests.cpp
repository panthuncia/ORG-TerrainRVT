// The RVT's memory estimate (EstimateRvtMemory): the defaults' budget against sizes worked by hand, and how each group scales.
// CPU only. It does not compare against EnsurePersistent's resources, which need a device's descriptor heaps even before they
// are placed; the module makes them from the descriptions the estimate sums.

#include <cstdint>
#include <cstdio>
#include <stdexcept>
#include <string>

#include <ORGTerrainRVT/Terrain.h>

using org::terrain::EstimateRvtMemory;
using org::terrain::RvtConfig;
using org::terrain::RvtMemoryEstimate;

namespace {

constexpr uint64_t kMiB = 1024ull * 1024ull;

void Require(bool condition, const std::string& message) {
    if (!condition) throw std::runtime_error(message);
}

void RequireEqual(uint64_t actual, uint64_t expected, const std::string& what) {
    Require(actual == expected, what + ": " + std::to_string(actual) + ", expected " + std::to_string(expected));
}

void Print(const char* name, const RvtMemoryEstimate& m) {
    const auto mib = [](uint64_t bytes) { return static_cast<double>(bytes) / static_cast<double>(kMiB); };
    std::printf("%-28s atlas %8.2f  page table %7.2f  physical pages %5.2f  fixed %5.2f  scratch %7.2f  persistent %8.2f  total %8.2f MiB\n",
        name, mib(m.atlas), mib(m.pageTable), mib(m.physicalPages), mib(m.fixed), mib(m.scratch), mib(m.Persistent()), mib(m.Total()));
}

// Every page the atlas side allows, eight sets and every clip level: the largest a host is likely to ask for.
RvtConfig Large() {
    RvtConfig config;
    config.atlasPagesWide = 0;
    config.atlasPagesHigh = 0;
    config.maxTerrainSets = 8;
    config.maxClipLevels = 24;
    return config;
}

void TestDefaults() {
    const RvtConfig config;
    const RvtMemoryEstimate compressed = EstimateRvtMemory(config);
    RvtConfig plain = config;
    plain.compression = false;
    const RvtMemoryEstimate uncompressed = EstimateRvtMemory(plain);
    Print("defaults", compressed);
    Print("defaults, uncompressed", uncompressed);
    Print("large", EstimateRvtMemory(Large()));

    // Worked by hand: 48 x 136 texels a side, two bytes of height and three of BC7, BC5 and BC7 a texel; 104 bytes an entry.
    const uint64_t texels = 6528ull * 6528ull;
    RequireEqual(compressed.atlas, texels * 5ull, "the compressed atlas");
    RequireEqual(uncompressed.atlas, texels * 14ull, "the uncompressed atlas");
    RequireEqual(compressed.pageTable, 128ull * 128ull * 2ull * 16ull * 104ull, "the page table");
    RequireEqual(compressed.physicalPages, 48ull * 48ull * (16ull + sizeof(org::terrain::gpu::TerrainRvtPhysicalPageAtlasInfo)
        + sizeof(org::terrain::gpu::TerrainRvtGenerationRequest)), "the physical pages");
    Require(compressed.fixed > 0ull && compressed.fixed < 64ull * 1024ull, "the fixed buffers are small");
    RequireEqual(compressed.scratch, 136ull * 136ull * 64ull * 12ull + 12ull, "the scratch");
    RequireEqual(uncompressed.scratch, 0ull, "the scratch without compression");
    Require(compressed.Total() < 288ull * kMiB, "the defaults have outgrown a first host's budget");
    Require(config.mipCount <= config.maxClipLevels, "the default clip levels in use do not fit the default page table");

    // The defaults are within their ranges, so a host that forgets Clamped gets the same shape.
    Require(config.SameShape(config.Clamped(true)), "Clamped changes the default shape");
}

void TestScaling() {
    const RvtMemoryEstimate base = EstimateRvtMemory({});
    RvtConfig config;
    config.maxTerrainSets *= 2;
    RequireEqual(EstimateRvtMemory(config).pageTable, base.pageTable * 2ull, "the page table of twice the sets");
    RequireEqual(EstimateRvtMemory(config).atlas, base.atlas, "the atlas of twice the sets");
    config = {};
    config.atlasPoolCount = 2;
    RequireEqual(EstimateRvtMemory(config).atlas, base.atlas * 2ull, "the atlas of two pools");
    RequireEqual(EstimateRvtMemory(config).physicalPages, base.physicalPages * 2ull, "the physical pages of two pools");
    config = {};
    config.maxGeneratedPagesPerFrame = 1;
    RequireEqual(EstimateRvtMemory(config).Persistent(), base.Persistent(), "the bake's budget changes only the scratch");
    Require(EstimateRvtMemory(config).scratch < base.scratch, "a smaller bake budget needs less scratch");

    // Automatic and out-of-range settings are estimated as the module clamps them, and a clamped config as it is.
    config = Large();
    config.maxTerrainSets = 1000;
    RequireEqual(EstimateRvtMemory(config).Total(), EstimateRvtMemory(config.Clamped(true)).Total(), "a config and the same clamped");
    Require(EstimateRvtMemory(config).atlas > 0, "an automatic atlas has a size");
}

} // namespace

int main() {
    try {
        TestDefaults();
        TestScaling();
    } catch (const std::exception& error) {
        std::fprintf(stderr, "TerrainMemoryTests: %s\n", error.what());
        return 1;
    }
    std::printf("TerrainMemoryTests: passed\n");
    return 0;
}
