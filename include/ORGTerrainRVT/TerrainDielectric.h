#ifndef TERRAIN_DIELECTRIC_H
#define TERRAIN_DIELECTRIC_H

// The reflectance at normal incidence (F0) of the terrain's dielectric part: one layer's, the blend's, and its form in the RVT's
// pages. One definition read by the shaders (staged as TerrainShaders/include/TerrainDielectric.h) and by C++ tests.

#ifdef __cplusplus
namespace org::terrain::gpu {
#endif

// What a layer without an RMAOS texture has, and every layer whose specular level is 0.04 under an opaque RMAOS alpha.
static const float TERRAIN_DEFAULT_DIELECTRIC_F0 = 0.04f;
// The largest F0 a page holds. Layers are clamped to it when sampled, so the direct evaluation and the pages agree above it.
static const float TERRAIN_MAX_DIELECTRIC_F0 = 0.2f;

// A layer's, from its RMAOS sample's alpha and its specular level, as Community Shaders has it: their product. The BC7 encoder stores
// an opaque alpha as 254 or 255 (its endpoints share a low bit across the channels), so both are 1.
inline float TerrainLayerDielectricF0(float rmaosAlpha, float specularLevel)
{
    const float f0 = rmaosAlpha > 253.5f / 255.0f ? specularLevel : rmaosAlpha * specularLevel;
    return f0 > 0.0f ? (f0 < TERRAIN_MAX_DIELECTRIC_F0 ? f0 : TERRAIN_MAX_DIELECTRIC_F0) : 0.0f;
}

// The blend's, from the layers' weighted means of (F0 - TERRAIN_DEFAULT_DIELECTRIC_F0) * (1 - metallic) and of metallic. A layer
// counts by its dielectric part (a metal's F0 is its albedo), so lerp(this, albedo, metallic) has the layers' own dielectric term.
// Offsets from the default, not values, so that a blend of default layers is exactly the default.
inline float TerrainBlendDielectricF0(float meanOffset, float meanMetallic)
{
    const float dielectric = 1.0f - meanMetallic;
    return TERRAIN_DEFAULT_DIELECTRIC_F0 + meanOffset / (dielectric > 1.0e-4f ? dielectric : 1.0e-4f);
}

// The albedo page's alpha. The default is byte 51: odd, as the constant 255 of a page with nothing to store, so the BC7 encoder
// (terrainBc7Mode6.hlsli) makes the same choices and default terrain's colour blocks do not depend on this channel.
inline float TerrainRvtEncodeDielectricF0(float f0)
{
    return f0 / TERRAIN_MAX_DIELECTRIC_F0;
}

// Byte 51 can come back as 52 (the shared low bit again), so what is within 1.5 bytes of it is the default.
inline float TerrainRvtDecodeDielectricF0(float alpha)
{
    const float offset = alpha * 255.0f - 51.0f;
    return offset > -1.5f && offset < 1.5f ? TERRAIN_DEFAULT_DIELECTRIC_F0 : alpha * TERRAIN_MAX_DIELECTRIC_F0;
}

#ifdef __cplusplus
} // namespace org::terrain::gpu
#endif

#endif // TERRAIN_DIELECTRIC_H
