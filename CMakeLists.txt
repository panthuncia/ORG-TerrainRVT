# ORGTerrain: terrain texturing for OpenRenderGraph hosts (a data-driven layered splat material and its runtime virtual
# texture). It builds as a subdirectory of a host (BasicRenderer adds it) or on its own.
#
# Target ORGTerrain::Terrain: terrain::MakeExtension (ORGTerrainRVT/Terrain.h) adds the frame's upload and the RVT's passes. Its C++
# includes OpenRenderGraph, ORGModuleServices and its own headers; its shaders include each other, the module ABI
# (ORGModuleServices/) and the host's texture interface implementation (TerrainHost/terrain_textures.hlsli, on the host's include path).
cmake_minimum_required(VERSION 3.21)

if(CMAKE_SOURCE_DIR STREQUAL CMAKE_CURRENT_SOURCE_DIR)
    project(ORGTerrain LANGUAGES C CXX)
    enable_testing()
endif()

# OpenRenderGraph and ORGModuleServices: the host's targets, or the source trees ORG_OPENRENDERGRAPH_DIR and ORG_MODULE_SERVICES_DIR
# name (the same two variables for every ORG module).
if(NOT TARGET ORGModuleServices::ORGModuleServices)
    set(ORG_MODULE_SERVICES_DIR "" CACHE PATH "ORGModuleServices source tree")
    if(NOT EXISTS "${ORG_MODULE_SERVICES_DIR}/cmake/OrgModule.cmake")
        message(FATAL_ERROR "ORGTerrain needs ORGModuleServices, and there is no target ORGModuleServices::ORGModuleServices. Either add "
            "OpenRenderGraph and ORGModuleServices to the build before ORGTerrain, or set ORG_MODULE_SERVICES_DIR to its source tree "
            "(https://github.com/panthuncia/ORGModuleServices); it is \"${ORG_MODULE_SERVICES_DIR}\".")
    endif()
    set(ORG_MODULE_SERVICES_CMAKE_DIR "${ORG_MODULE_SERVICES_DIR}/cmake")
endif()
include("${ORG_MODULE_SERVICES_CMAKE_DIR}/OrgModule.cmake")
org_module_dependencies(ORGTerrain)

add_library(ORGTerrain STATIC
    include/ORGTerrainRVT/Terrain.h
    include/ORGTerrainRVT/TerrainDielectric.h
    include/ORGTerrainRVT/TerrainGpuTypes.h
    src/Terrain.cpp)
add_library(ORGTerrain::Terrain ALIAS ORGTerrain)
set_target_properties(ORGTerrain PROPERTIES CXX_STANDARD 23 CXX_STANDARD_REQUIRED ON)
target_include_directories(ORGTerrain PUBLIC "${CMAKE_CURRENT_SOURCE_DIR}/include")
target_link_libraries(ORGTerrain PUBLIC OpenRenderGraph::OpenRenderGraph ORGModuleServices::ORGModuleServices)
if(MSVC)
    target_compile_options(ORGTerrain PRIVATE /Zc:preprocessor /EHsc)
endif()

# The shaders. A host compiles them at run time from the folder terrain_stage_module_shaders stages them into, registered as
# the "TerrainShaders/" include prefix:
#   <dir>/           the kernels (pipelines name them TerrainShaders/TerrainRvt.hlsl, TerrainShaders/TerrainRvtEncode.hlsl)
#   <dir>/include/   terrain.hlsli (what a host's shaders include), the material and RVT includes, TerrainGpuTypes.h and
#                    TerrainDielectric.h (shared with the C++)
set(TERRAIN_SHADER_FILES
    "${CMAKE_CURRENT_LIST_DIR}/shaders/TerrainRvt.hlsl"
    "${CMAKE_CURRENT_LIST_DIR}/shaders/TerrainRvtEncode.hlsl"
    # The surface nodes' declarations (README.md, "Surface nodes"; kProviderLibrary): data a host loads, staged beside the kernels.
    "${CMAKE_CURRENT_LIST_DIR}/shaders/terrain_providers.mtlx"
    # Its serialized form, which a host without MaterialX reads (the materials module's MaterialsProviderLibraries writes it).
    "${CMAKE_CURRENT_LIST_DIR}/shaders/terrain_providers.mtlx.bin"
    # The terrain as a graph (README.md, "Terrain as a graph"; kLandLibrary, kMaterialDocument): data too.
    "${CMAKE_CURRENT_LIST_DIR}/shaders/terrain_land.mtlx"
    "${CMAKE_CURRENT_LIST_DIR}/shaders/terrain_material.mtlx")
set(TERRAIN_SHADER_INCLUDE_FILES
    "${CMAKE_CURRENT_LIST_DIR}/shaders/include/terrain.hlsli"
    "${CMAKE_CURRENT_LIST_DIR}/shaders/include/terrainBc5Encode.hlsli"
    "${CMAKE_CURRENT_LIST_DIR}/shaders/include/terrainBc7Mode6.hlsli"
    "${CMAKE_CURRENT_LIST_DIR}/shaders/include/terrainCommon.hlsli"
    "${CMAKE_CURRENT_LIST_DIR}/shaders/include/terrainParallax.hlsli"
    "${CMAKE_CURRENT_LIST_DIR}/shaders/include/terrainRvtCommon.hlsli"
    "${CMAKE_CURRENT_LIST_DIR}/shaders/include/terrainTextures.hlsli"
    "${CMAKE_CURRENT_LIST_DIR}/include/ORGTerrainRVT/TerrainDielectric.h"
    "${CMAKE_CURRENT_LIST_DIR}/include/ORGTerrainRVT/TerrainGpuTypes.h")
target_sources(ORGTerrain PRIVATE ${TERRAIN_SHADER_FILES} ${TERRAIN_SHADER_INCLUDE_FILES})
set_source_files_properties(${TERRAIN_SHADER_FILES} ${TERRAIN_SHADER_INCLUDE_FILES} PROPERTIES HEADER_FILE_ONLY ON)
org_module_shader_files(Terrain "" ${TERRAIN_SHADER_FILES})
org_module_shader_files(Terrain "include" ${TERRAIN_SHADER_INCLUDE_FILES})

# terrain_stage_module_shaders(<target> <stage dir>): stages the shaders into <stage dir> before <target> builds.
function(terrain_stage_module_shaders target stage_dir)
    org_module_stage_shaders(Terrain "${target}" "${stage_dir}")
endfunction()

# The boundary: nothing here includes a host's or another module's headers, or names a host resource.
org_module_switch(ORGTERRAIN_BUILD_TESTS "Build ORGTerrain's tests")
if(ORGTERRAIN_BUILD_TESTS)
    # The memory estimate against sizes worked by hand. It makes no device, but links the D3D12 backend the module does.
    add_executable(TerrainMemoryTests tests/TerrainMemoryTests.cpp)
    set_target_properties(TerrainMemoryTests PROPERTIES CXX_STANDARD 23 CXX_STANDARD_REQUIRED ON)
    target_compile_definitions(TerrainMemoryTests PRIVATE NOMINMAX WIN32_LEAN_AND_MEAN)
    target_link_libraries(TerrainMemoryTests PRIVATE ORGTerrain::Terrain)
    org_module_device_executable(TerrainMemoryTests)
    add_test(NAME TerrainMemoryTests COMMAND TerrainMemoryTests)
    # The dielectric F0's layer, blend and page forms (TerrainDielectric.h), the shaders' own code on the CPU.
    add_executable(TerrainDielectricTests tests/TerrainDielectricTests.cpp)
    set_target_properties(TerrainDielectricTests PROPERTIES CXX_STANDARD 23 CXX_STANDARD_REQUIRED ON)
    target_include_directories(TerrainDielectricTests PRIVATE include)
    add_test(NAME TerrainDielectricTests COMMAND TerrainDielectricTests)
    org_module_boundary_audit(TerrainModuleBoundaryAudit INCLUDE_PREFIX ORGTerrainRVT/ SHADER_PREFIXES TerrainShaders/ ORGModuleServices/ TerrainHost/terrain_)
endif()
