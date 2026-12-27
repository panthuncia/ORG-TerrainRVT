// The terrain's dielectric F0 (TerrainDielectric.h, the code the shaders run): a layer's against Community Shaders' formula, the
// blend against the layers' own F0, and what a page's 8-bit alpha gives back. CPU only.

#include <cmath>
#include <cstdint>
#include <cstdio>
#include <stdexcept>
#include <string>
#include <vector>

#include <ORGTerrainRVT/TerrainDielectric.h>

using namespace org::terrain::gpu;

namespace {

void Require(bool condition, const std::string& message) {
    if (!condition) throw std::runtime_error(message);
}

void RequireNear(float actual, float expected, float tolerance, const std::string& what) {
    Require(std::abs(actual - expected) <= tolerance, what + ": " + std::to_string(actual) + ", expected " + std::to_string(expected));
}

float FromByte(int byte) { return static_cast<float>(byte) / 255.0f; }
int ToByte(float value) { return static_cast<int>(std::lround(std::fmin(std::fmax(value, 0.0f), 1.0f) * 255.0f)); }

void TestLayer() {
    Require(TerrainLayerDielectricF0(1.0f, 0.04f) == TERRAIN_DEFAULT_DIELECTRIC_F0, "level 0.04 under an opaque alpha is the default");
    Require(TerrainLayerDielectricF0(FromByte(254), 0.04f) == TERRAIN_DEFAULT_DIELECTRIC_F0, "an opaque alpha stored as 254 is opaque");
    RequireNear(TerrainLayerDielectricF0(0.5f, 0.08f), 0.04f, 1.0e-7f, "level 0.08, alpha 0.5");
    RequireNear(TerrainLayerDielectricF0(0.5f, 0.16f), 0.08f, 1.0e-7f, "level 0.16, alpha 0.5");
    RequireNear(TerrainLayerDielectricF0(FromByte(253), 0.08f), 0.08f * 253.0f / 255.0f, 1.0e-7f, "alpha 253 scales");
    Require(TerrainLayerDielectricF0(0.0f, 0.08f) == 0.0f && TerrainLayerDielectricF0(1.0f, -1.0f) == 0.0f, "no reflectance below 0");
    Require(TerrainLayerDielectricF0(1.0f, 1.0f) == TERRAIN_MAX_DIELECTRIC_F0, "clamped to what a page holds");
}

struct Layer {
    float weight, level, metallic, albedo;
};

// As the shaders accumulate the layers; the reference is each layer's own F0, blended.
void TestBlend(const std::vector<Layer>& layers, bool exactDefault, const std::string& what) {
    float weights = 0.0f, offset = 0.0f, metallic = 0.0f, dielectricTerm = 0.0f;
    for (const Layer& l : layers) {
        weights += l.weight;
        offset += (l.level - TERRAIN_DEFAULT_DIELECTRIC_F0) * (1.0f - l.metallic) * l.weight;
        metallic += l.metallic * l.weight;
        dielectricTerm += l.level * (1.0f - l.metallic) * l.weight;
    }
    metallic /= weights;
    const float blended = TerrainBlendDielectricF0(offset / weights, metallic);
    RequireNear(blended * (1.0f - metallic), dielectricTerm / weights, 1.0e-6f, what + ": the layers' dielectric term");
    if (exactDefault) Require(blended == TERRAIN_DEFAULT_DIELECTRIC_F0, what + ": exactly the default");
}

void TestPage() {
    Require(ToByte(TerrainRvtEncodeDielectricF0(TERRAIN_DEFAULT_DIELECTRIC_F0)) == 51, "the default is byte 51");
    Require(ToByte(TerrainRvtEncodeDielectricF0(TERRAIN_MAX_DIELECTRIC_F0)) == 255, "the largest is byte 255");
    // The default survives the block's shared low bit and a filter between the two bytes.
    for (int i = 0; i <= 16; ++i) {
        const float alpha = (51.0f + static_cast<float>(i) / 16.0f) / 255.0f;
        Require(TerrainRvtDecodeDielectricF0(alpha) == TERRAIN_DEFAULT_DIELECTRIC_F0, "bytes 51 to 52 are exactly the default");
    }
    // Any other value within half a step, and at most a step and a half more where it is taken for the default.
    const float step = TERRAIN_MAX_DIELECTRIC_F0 / 255.0f;
    float previous = -1.0f;
    for (int i = 0; i <= 2000; ++i) {
        const float f0 = TERRAIN_MAX_DIELECTRIC_F0 * static_cast<float>(i) / 2000.0f;
        const float decoded = TerrainRvtDecodeDielectricF0(FromByte(ToByte(TerrainRvtEncodeDielectricF0(f0))));
        const bool nearDefault = std::abs(f0 - TERRAIN_DEFAULT_DIELECTRIC_F0) <= 1.6f * step;
        RequireNear(decoded, f0, (nearDefault ? 1.6f : 0.501f) * step, "a page's F0");
        Require(decoded >= previous, "the page's F0 rises with the layer's");
        previous = decoded;
    }
}

} // namespace

int main() {
    try {
        TestLayer();
        TestBlend({ { 1.0f, 0.04f, 0.0f, 0.5f } }, true, "one default layer");
        TestBlend({ { 0.3f, 0.04f, 0.0f, 0.5f }, { 0.55f, 0.04f, 0.7f, 0.2f }, { 0.2f, 0.04f, 0.1f, 0.9f } }, true, "default layers, some metal");
        TestBlend({ { 1.0f, 0.12f, 1.0f, 0.5f } }, true, "a metal alone");
        TestBlend({ { 0.5f, 0.04f, 0.0f, 0.5f }, { 0.5f, 0.08f, 0.0f, 0.5f } }, false, "two levels");
        TestBlend({ { 0.4f, 0.1f, 0.0f, 0.5f }, { 0.6f, 0.02f, 1.0f, 0.5f } }, false, "a dielectric and a metal");
        TestBlend({ { 0.4f, 0.0f, 0.25f, 0.5f }, { 0.7f, 0.2f, 0.5f, 0.5f } }, false, "partial metals");
        TestPage();
    } catch (const std::exception& e) {
        std::fprintf(stderr, "FAILED: %s\n", e.what());
        return 1;
    }
    std::puts("OK");
    return 0;
}
