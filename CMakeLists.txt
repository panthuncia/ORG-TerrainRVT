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
    # Standalone, OpenRenderGraph and ORGModuleServices come from source trees.
    set(ORGTERRAIN_OPENRENDERGRAPH_DIR "${CMAKE_CURRENT_LIST_DIR}/external/OpenRenderGraph" CACHE PATH "OpenRenderGraph source tree")
    set(ORGTERRAIN_MODULE_SERVICES_DIR "${CMAKE_CURRENT_LIST_DIR}/external/ORGModuleServices" CACHE PATH "ORGModuleServices source tree")
    if(NOT TARGET OpenRenderGraph::OpenRenderGraph)
        add_subdirectory("${ORGTERRAIN_OPENRENDERGRAPH_DIR}" "${CMAKE_CURRENT_BINARY_DIR}/_deps/OpenRenderGraph")
    endif()
    if(NOT TARGET ORGModuleServices::ORGModuleServices)
        add_subdirectory("${ORGTERRAIN_MODULE_SERVICES_DIR}" "${CMAKE_CURRENT_BINARY_DIR}/_deps/ORGModuleServices")
    endif()
endif()

add_library(ORGTerrain STATIC
    include/ORGTerrainRVT/Terrain.h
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
#   <dir>/include/   terrain.hlsli (what a host's shaders include), the material and RVT includes, TerrainGpuTypes.h (shared
#                    with the C++)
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
    "${CMAKE_CURRENT_LIST_DIR}/include/ORGTerrainRVT/TerrainGpuTypes.h")
target_sources(ORGTerrain PRIVATE ${TERRAIN_SHADER_FILES} ${TERRAIN_SHADER_INCLUDE_FILES})
set_source_files_properties(${TERRAIN_SHADER_FILES} ${TERRAIN_SHADER_INCLUDE_FILES} PROPERTIES HEADER_FILE_ONLY ON)
# Global properties, because hosts call terrain_stage_module_shaders from their own directories.
set_property(GLOBAL PROPERTY TERRAIN_SHADER_FILES ${TERRAIN_SHADER_FILES})
set_property(GLOBAL PROPERTY TERRAIN_SHADER_INCLUDE_FILES ${TERRAIN_SHADER_INCLUDE_FILES})

# terrain_stage_module_shaders(<target> <stage dir>): stages the shaders into <stage dir> before <target> builds.
function(terrain_stage_module_shaders target stage_dir)
    get_property(TERRAIN_SHADER_FILES GLOBAL PROPERTY TERRAIN_SHADER_FILES)
    get_property(TERRAIN_SHADER_INCLUDE_FILES GLOBAL PROPERTY TERRAIN_SHADER_INCLUDE_FILES)
    string(MAKE_C_IDENTIFIER "${target}" _id)
    set(_stamp "${CMAKE_CURRENT_BINARY_DIR}/${_id}_TerrainShaders.stamp")
    add_custom_command(
        OUTPUT "${_stamp}"
        COMMAND "${CMAKE_COMMAND}" -E make_directory "${stage_dir}/include"
        COMMAND "${CMAKE_COMMAND}" -E copy_if_different ${TERRAIN_SHADER_FILES} "${stage_dir}"
        COMMAND "${CMAKE_COMMAND}" -E copy_if_different ${TERRAIN_SHADER_INCLUDE_FILES} "${stage_dir}/include"
        COMMAND "${CMAKE_COMMAND}" -E touch "${_stamp}"
        DEPENDS ${TERRAIN_SHADER_FILES} ${TERRAIN_SHADER_INCLUDE_FILES}
        COMMENT "Staging the terrain module's shaders for ${target}"
        VERBATIM)
    add_custom_target(${_id}_TerrainShaders DEPENDS "${_stamp}")
    add_dependencies(${target} ${_id}_TerrainShaders)
endfunction()

# The boundary: nothing here includes a host's headers or names a host resource.
add_test(NAME TerrainModuleBoundaryAudit
    COMMAND "${CMAKE_COMMAND}" "-DTERRAIN_MODULE_ROOT=${CMAKE_CURRENT_SOURCE_DIR}" -P "${CMAKE_CURRENT_LIST_DIR}/cmake/TerrainModuleBoundaryAudit.cmake")
