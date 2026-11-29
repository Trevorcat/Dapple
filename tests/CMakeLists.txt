add_executable(dapple_tests core_tests.cpp)
target_link_libraries(dapple_tests PRIVATE dapple_core dapple)
target_include_directories(dapple_tests PRIVATE ${PROJECT_SOURCE_DIR}/cli)
if(MSVC)
  target_compile_options(dapple_tests PRIVATE /W4 /utf-8)
else()
  target_compile_options(dapple_tests PRIVATE -Wall -Wextra -Wno-unused-parameter)
endif()

if(TARGET dapple_gpu)
  if(TARGET dapple_opencv)
    add_executable(dapple_focus_gpu_tests engine/gpu/focus_gpu_tests.cpp ${DAPPLE_CAPI_SOURCES} ${PROJECT_SOURCE_DIR}/core/src/film/film_swatch.cpp)
    target_link_libraries(dapple_focus_gpu_tests PRIVATE dapple_gpu dapple_core dapple_opencv dapple_stb)
    target_include_directories(dapple_focus_gpu_tests PRIVATE ${PROJECT_SOURCE_DIR}/core/gpu/src ${PROJECT_SOURCE_DIR}/cli)
    add_test(NAME focus.gpu_pipeline COMMAND dapple_focus_gpu_tests ${CMAKE_CURRENT_BINARY_DIR}/focus_gpu_artifacts)
    set_tests_properties(focus.gpu_pipeline PROPERTIES TIMEOUT 600 SKIP_RETURN_CODE 77 RUN_SERIAL TRUE)
    add_executable(dapple_merge_consumer_tests engine/gpu/merge_consumer_tests.cpp ${DAPPLE_CAPI_SOURCES} ${PROJECT_SOURCE_DIR}/core/src/film/film_swatch.cpp)
    target_link_libraries(dapple_merge_consumer_tests PRIVATE dapple_gpu dapple_core dapple_opencv dapple_stb)
    target_include_directories(dapple_merge_consumer_tests PRIVATE ${PROJECT_SOURCE_DIR}/core/gpu/src ${PROJECT_SOURCE_DIR}/cli)
    add_test(NAME merge.gpu_consumers COMMAND dapple_merge_consumer_tests ${CMAKE_CURRENT_BINARY_DIR}/merge_gpu_artifacts)
    set_tests_properties(merge.gpu_consumers PROPERTIES TIMEOUT 1200 SKIP_RETURN_CODE 77 RUN_SERIAL TRUE)
    add_executable(dapple_merge_ops_tests engine/gpu/merge_ops_tests.cpp)
    target_link_libraries(dapple_merge_ops_tests PRIVATE dapple_gpu dapple_core dapple_opencv)
    target_include_directories(dapple_merge_ops_tests PRIVATE)
    add_test(NAME merge.gpu_operators COMMAND dapple_merge_ops_tests)
    set_tests_properties(merge.gpu_operators PROPERTIES TIMEOUT 600 SKIP_RETURN_CODE 77 RUN_SERIAL TRUE)
  endif()
  add_executable(dapple_device_source_tests engine/gpu/device_source_tests.cpp ${DAPPLE_CAPI_SOURCES}
                 ${PROJECT_SOURCE_DIR}/core/src/film/film_swatch.cpp)
  target_link_libraries(dapple_device_source_tests PRIVATE dapple_gpu dapple_core dapple_stb)
  target_include_directories(dapple_device_source_tests PRIVATE ${PROJECT_SOURCE_DIR}/core/include
                             ${PROJECT_SOURCE_DIR}/core/gpu/src ${PROJECT_SOURCE_DIR}/cli)
  target_compile_definitions(dapple_device_source_tests PRIVATE DAPPLE_SOURCE_DIR="${PROJECT_SOURCE_DIR}")
  add_test(NAME source.device_lease COMMAND dapple_device_source_tests)
  set_tests_properties(source.device_lease PROPERTIES TIMEOUT 600 SKIP_RETURN_CODE 77 RUN_SERIAL TRUE)
endif()
add_test(NAME core_tests COMMAND dapple_tests)
set_tests_properties(core_tests PROPERTIES TIMEOUT 300)

# Merge (HDR / panorama / Motion Photo) tests. Set DAPPLE_PERF=1 for the 26 MP timing runs.
add_executable(dapple_merge_tests merge_tests.cpp)
target_link_libraries(dapple_merge_tests PRIVATE dapple_core dapple dapple_stb)
if(TARGET dapple_opencv)
  target_link_libraries(dapple_merge_tests PRIVATE dapple_opencv)
endif()
target_include_directories(dapple_merge_tests PRIVATE)
if(MSVC)
  target_compile_options(dapple_merge_tests PRIVATE /W4 /utf-8)
else()
  target_compile_options(dapple_merge_tests PRIVATE -Wall -Wextra -Wno-unused-parameter)
endif()
add_test(NAME merge_tests COMMAND dapple_merge_tests WORKING_DIRECTORY ${PROJECT_SOURCE_DIR})
set_tests_properties(merge_tests PROPERTIES TIMEOUT 900)

# Public C ABI only: the same synthetic focus checker also runs against Android's shared library.
add_executable(dapple_focus_tests focus_capi_tests.cpp)
target_link_libraries(dapple_focus_tests PRIVATE dapple dapple_stb)
target_include_directories(dapple_focus_tests PRIVATE ${PROJECT_SOURCE_DIR}/core/include)
add_test(NAME focus_capi COMMAND dapple_focus_tests "${CMAKE_CURRENT_BINARY_DIR}/focus_capi")
set_tests_properties(focus_capi PROPERTIES TIMEOUT 300 SKIP_RETURN_CODE 77)

add_executable(dapple_sony_ycc_tests sony_ycc_tests.cpp)
target_link_libraries(dapple_sony_ycc_tests PRIVATE dapple_libraw)
add_test(NAME sony_ycc COMMAND dapple_sony_ycc_tests)
set_tests_properties(sony_ycc PROPERTIES TIMEOUT 120 SKIP_RETURN_CODE 77)

# DNG opcode lists (GainMap / FixVignetteRadial / WarpRectilinear), default crop and orientation, on synthetic DNG fixtures.
add_executable(dapple_dng_tests dng_opcode_tests.cpp)
target_link_libraries(dapple_dng_tests PRIVATE dapple_core)
target_include_directories(dapple_dng_tests PRIVATE)
if(MSVC)
  target_compile_options(dapple_dng_tests PRIVATE /W4 /utf-8)
else()
  target_compile_options(dapple_dng_tests PRIVATE -Wall -Wextra -Wno-unused-parameter)
endif()
foreach(id parse gainmap vignette warp e2e illuminant anchor jxl badpixels)
  add_test(NAME dng.${id} COMMAND dapple_dng_tests ${id} WORKING_DIRECTORY ${PROJECT_SOURCE_DIR})
  set_tests_properties(dng.${id} PROPERTIES TIMEOUT 300 SKIP_RETURN_CODE 77)
endforeach()

# Spectral film engine tests (profiles, film pack, grey neutrality, baked-vs-direct dE2000, hooks).
# The C API under test is compiled into the executable (not the dapple DLL): the registry and the thread pool are
# process singletons, so linking both libdapple_core.a and the DLL would test two separate copies.
add_executable(dapple_film_tests film_tests.cpp ${DAPPLE_CAPI_SOURCES} ${PROJECT_SOURCE_DIR}/core/src/film/film_swatch.cpp)
target_link_libraries(dapple_film_tests PRIVATE dapple_core)
target_include_directories(dapple_film_tests PRIVATE ${PROJECT_SOURCE_DIR}/core/include)
target_include_directories(dapple_film_tests PRIVATE ${PROJECT_SOURCE_DIR}/cli)
target_compile_definitions(dapple_film_tests PRIVATE DAPPLE_SOURCE_DIR="${PROJECT_SOURCE_DIR}"
                           $<$<BOOL:${DAPPLE_FILM_AVX2}>:DAPPLE_FILM_HAVE_AVX2=1>)
if(MSVC)
  target_compile_options(dapple_film_tests PRIVATE /W4 /utf-8)
else()
  target_compile_options(dapple_film_tests PRIVATE -Wall -Wextra -Wno-unused-parameter)
endif()
# One ctest entry per test (`dapple_film_tests --list` prints the ids; an unknown id fails with exit code 2, so this
# list cannot silently drift from the executable).
set(DAPPLE_FILM_TEST_IDS profiles colorimetry upsample grey spec_vectors baked_vs_direct dir_params render_paths
    smoke_all gauss_mixture spatial_plans grain_stats spatial_render glare_enlarger spatial_extras editparams_json
    develop_film film_match c_api validation strong_guarantee robust_render render_rows pack_format cache_keys concurrency
    pool_exceptions kernel_exp library_errors print_const)
foreach(id IN LISTS DAPPLE_FILM_TEST_IDS)
  add_test(NAME film.${id} COMMAND dapple_film_tests ${id} WORKING_DIRECTORY ${PROJECT_SOURCE_DIR})
  set_tests_properties(film.${id} PROPERTIES TIMEOUT 300)
endforeach()

# GPU compute backend (core/gpu): per-stage parity with the CPU reference, tiled export seams. Only with -DDAPPLE_GPU=ON.
# Exit code 77 = no Vulkan device (skipped). The SwiftShader run (the emulator's software Vulkan) needs its ICD json.
if(TARGET dapple_gpu)
  add_executable(dapple_gpu_tests ${PROJECT_SOURCE_DIR}/core/gpu/tests/gpu_tests.cpp)
  target_link_libraries(dapple_gpu_tests PRIVATE dapple_gpu dapple_core dapple)
  target_include_directories(dapple_gpu_tests PRIVATE ${PROJECT_SOURCE_DIR}/core/gpu/src ${PROJECT_SOURCE_DIR}/cli)
  target_compile_definitions(dapple_gpu_tests PRIVATE DAPPLE_SOURCE_DIR="${PROJECT_SOURCE_DIR}")
  if(NOT MSVC)
    target_compile_options(dapple_gpu_tests PRIVATE -Wall -Wextra -Wno-unused-parameter)
  endif()
  # The descriptor binding strings of the Vulkan shader table against the SPIR-V (the layout is built from the string; Adreno rejects a mismatch,
  # SwiftShader does not). Not on Apple (Metal has its own table).
  if(NOT APPLE)
    add_executable(dapple_shader_binding_tests ${PROJECT_SOURCE_DIR}/core/gpu/tests/shader_bindings_test.cpp)
    target_include_directories(dapple_shader_binding_tests PRIVATE "${CMAKE_BINARY_DIR}/core/gpu/gen")
    add_dependencies(dapple_shader_binding_tests dapple_gpu)
    add_test(NAME gpu_shader_bindings COMMAND dapple_shader_binding_tests)
  endif()
  add_test(NAME gpu_parity COMMAND dapple_gpu_tests)
  set_tests_properties(gpu_parity PROPERTIES TIMEOUT 900 SKIP_RETURN_CODE 77)
  # The emulator's software Vulkan: its ICD manifest names the library relative to itself, which the Windows loader
  # refuses, so a manifest with the absolute path is generated here.
  set(DAPPLE_SWIFTSHADER_LIB "${PROJECT_SOURCE_DIR}/tools/android-sdk/emulator/lib64/vulkan/vk_swiftshader.dll"
      CACHE FILEPATH "SwiftShader (software Vulkan) library for the gpu_parity_swiftshader test")
  if(EXISTS "${DAPPLE_SWIFTSHADER_LIB}")
    set(_ss_icd "${CMAKE_BINARY_DIR}/swiftshader_icd.json")
    file(WRITE "${_ss_icd}" "{\"file_format_version\":\"1.0.0\",\"ICD\":{\"library_path\":\"${DAPPLE_SWIFTSHADER_LIB}\",\"api_version\":\"1.0.5\"}}")
    add_test(NAME gpu_parity_swiftshader COMMAND dapple_gpu_tests)
    set_tests_properties(gpu_parity_swiftshader PROPERTIES TIMEOUT 1800 SKIP_RETURN_CODE 77
      ENVIRONMENT "VK_DRIVER_FILES=${_ss_icd};VK_ICD_FILENAMES=${_ss_icd};DAPPLE_GPU_SOFTWARE=1")
  endif()

  # GPU engine tests (core/engine/hal, exec/gpu_*, nodes/*/gpu.cpp): HAL, scheduler, O(1) box, splitting, selection.
  add_executable(dapple_gpu_engine_tests ${PROJECT_SOURCE_DIR}/tests/engine/gpu/gpu_engine_tests.cpp ${DAPPLE_CAPI_SOURCES}
                 ${PROJECT_SOURCE_DIR}/core/src/film/film_swatch.cpp)
  target_link_libraries(dapple_gpu_engine_tests PRIVATE dapple_gpu dapple_core)
  target_include_directories(dapple_gpu_engine_tests PRIVATE ${PROJECT_SOURCE_DIR}/core/gpu/src ${PROJECT_SOURCE_DIR}/cli)
  if(NOT MSVC)
    target_compile_options(dapple_gpu_engine_tests PRIVATE -Wall -Wextra -Wno-unused-parameter)
  endif()
  foreach(_t hal box sched select external probe concurrency)
    add_test(NAME engine.gpu_${_t} COMMAND dapple_gpu_engine_tests ${_t})
    set_tests_properties(engine.gpu_${_t} PROPERTIES TIMEOUT 600 SKIP_RETURN_CODE 77)
  endforeach()
  # Keep-warm pump of the touch hint (exec/gpu_context.cpp): pictures unchanged, nothing submitted ahead of a pending frame, bounded window.
  add_executable(dapple_keep_warm_tests ${PROJECT_SOURCE_DIR}/tests/engine/gpu/keep_warm_tests.cpp)
  target_link_libraries(dapple_keep_warm_tests PRIVATE dapple_gpu dapple_core dapple dapple_stb)
  target_include_directories(dapple_keep_warm_tests PRIVATE ${PROJECT_SOURCE_DIR}/core/gpu/src ${PROJECT_SOURCE_DIR}/core/include)
  add_test(NAME engine.gpu_keepwarm COMMAND dapple_keep_warm_tests)
  set_tests_properties(engine.gpu_keepwarm PROPERTIES TIMEOUT 300 SKIP_RETURN_CODE 77)
  if(EXISTS "${DAPPLE_SWIFTSHADER_LIB}")
    add_test(NAME engine.gpu_keepwarm_swiftshader COMMAND dapple_keep_warm_tests)
    set_tests_properties(engine.gpu_keepwarm_swiftshader PROPERTIES TIMEOUT 600 SKIP_RETURN_CODE 77
      ENVIRONMENT "VK_DRIVER_FILES=${_ss_icd};VK_ICD_FILENAMES=${_ss_icd};DAPPLE_GPU_SOFTWARE=1")
  endif()
  if(EXISTS "${DAPPLE_SWIFTSHADER_LIB}")
    foreach(_t hal box sched select external probe concurrency)
      add_test(NAME engine.gpu_${_t}_swiftshader COMMAND dapple_gpu_engine_tests ${_t})
      set_tests_properties(engine.gpu_${_t}_swiftshader PROPERTIES TIMEOUT 1800 SKIP_RETURN_CODE 77
        ENVIRONMENT "VK_DRIVER_FILES=${_ss_icd};VK_ICD_FILENAMES=${_ss_icd};DAPPLE_GPU_SOFTWARE=1")
    endforeach()
  endif()
endif()

# ---- engine migration (docs/engine/pipeline-architecture.md section 10, stage a) ---------------------------------------
# Golden corpus + hash harness (step a0): hashes recorded from the unchanged renderer; every engine mode must reproduce
# them byte for byte (gate B). The C API is compiled into the executable (process singletons, see dapple_film_tests).
add_executable(dapple_golden engine/golden/golden_tests.cpp ${DAPPLE_CAPI_SOURCES})
target_link_libraries(dapple_golden PRIVATE dapple_core)
target_include_directories(dapple_golden PRIVATE ${PROJECT_SOURCE_DIR}/core/include)
target_compile_definitions(dapple_golden PRIVATE DAPPLE_SOURCE_DIR="${PROJECT_SOURCE_DIR}")
if(MSVC)
  target_compile_options(dapple_golden PRIVATE /W4 /utf-8)
else()
  target_compile_options(dapple_golden PRIVATE -Wall -Wextra -Wno-unused-parameter)
endif()
add_test(NAME engine.golden_full
         COMMAND dapple_golden verify ${PROJECT_SOURCE_DIR}/tests/engine/golden/corpus.txt full
         WORKING_DIRECTORY ${PROJECT_SOURCE_DIR})
set_tests_properties(engine.golden_full PROPERTIES TIMEOUT 600 SKIP_RETURN_CODE 77)
# engine-internal consistency on this machine, any architecture (whole vs tiled, 8-bit vs float, exact vs baked, merged DNG); also built for Android (arm64 NEON / x86_64 emulator)
add_test(NAME engine.selfcheck COMMAND dapple_golden selfcheck WORKING_DIRECTORY ${PROJECT_SOURCE_DIR})
# cached film exposure match against the uncached one: every settled frame bit identical (pipeline-architecture.md 26.2)
add_test(NAME engine.match_cache_seq COMMAND dapple_golden seqcheck WORKING_DIRECTORY ${PROJECT_SOURCE_DIR})
set_tests_properties(engine.match_cache_seq PROPERTIES TIMEOUT 600 SKIP_RETURN_CODE 77)
set_tests_properties(engine.selfcheck PROPERTIES TIMEOUT 600)

# Engine graph / table nodes / cache / overhead tests (steps a1-a3). One ctest entry per id (`--list` prints them).
add_executable(dapple_engine_tests engine/engine_tests.cpp ${DAPPLE_CAPI_SOURCES})
target_link_libraries(dapple_engine_tests PRIVATE dapple_core)
target_include_directories(dapple_engine_tests PRIVATE ${PROJECT_SOURCE_DIR}/core/include)
target_compile_definitions(dapple_engine_tests PRIVATE DAPPLE_SOURCE_DIR="${PROJECT_SOURCE_DIR}")
if(MSVC)
  target_compile_options(dapple_engine_tests PRIVATE /W4 /utf-8)
else()
  target_compile_options(dapple_engine_tests PRIVATE -Wall -Wextra -Wno-unused-parameter)
endif()
set(DAPPLE_ENGINE_TEST_IDS hash registry validate snapshots keys conformance conformance_small cache reuse reuse_small tables overhead long_session touch_heat film_ease film_print_ease)
foreach(id IN LISTS DAPPLE_ENGINE_TEST_IDS)
  add_test(NAME engine.${id} COMMAND dapple_engine_tests ${id} WORKING_DIRECTORY ${PROJECT_SOURCE_DIR})
  set_tests_properties(engine.${id} PROPERTIES TIMEOUT 900)
endforeach()

# Film nodes (step b4): byte-identity with FilmSimulator::render, table re-bake granularity, declaration conformance of the
# film nodes, scale-aware grain statistics, frame-index grain, timings. One ctest entry per id (`--list` prints them).
add_executable(dapple_film_nodes_tests engine/film_nodes_tests.cpp)
target_link_libraries(dapple_film_nodes_tests PRIVATE dapple_core)
target_include_directories(dapple_film_nodes_tests PRIVATE ${PROJECT_SOURCE_DIR}/core/include)
target_compile_definitions(dapple_film_nodes_tests PRIVATE DAPPLE_SOURCE_DIR="${PROJECT_SOURCE_DIR}")
if(MSVC)
  target_compile_options(dapple_film_nodes_tests PRIVATE /W4 /utf-8)
else()
  target_compile_options(dapple_film_nodes_tests PRIVATE -Wall -Wextra -Wno-unused-parameter)
endif()
foreach(id equiv rebake keys keys_small graph concurrent grain_scale grain_scale_small grain_frame fx fx_small)
  add_test(NAME film_nodes.${id} COMMAND dapple_film_nodes_tests ${id} WORKING_DIRECTORY ${PROJECT_SOURCE_DIR})
  set_tests_properties(film_nodes.${id} PROPERTIES TIMEOUT 900)
endforeach()

# What the film reads of a picture that is not RAW (8-bit debanding, the inverse camera rendering of a display-referred source) and skin protection
# (film_skin): docs/engine/pipeline-architecture.md, film section. One ctest entry per id (`--list` prints them).
add_executable(dapple_film_source_tests engine/film_source_tests.cpp)
target_link_libraries(dapple_film_source_tests PRIVATE dapple_core dapple_stb)
target_include_directories(dapple_film_source_tests PRIVATE ${PROJECT_SOURCE_DIR}/core/include ${PROJECT_SOURCE_DIR}/tests)
target_compile_definitions(dapple_film_source_tests PRIVATE DAPPLE_SOURCE_DIR="${PROJECT_SOURCE_DIR}")
if(MSVC)
  target_compile_options(dapple_film_source_tests PRIVATE /W4 /utf-8)
else()
  target_compile_options(dapple_film_source_tests PRIVATE -Wall -Wextra -Wno-unused-parameter)
endif()
foreach(id deband_ramp deband_edges deband_decoder display_table display_nodes display_scope skin_math skin_no_mask skin_mask)
  add_test(NAME film_source.${id} COMMAND dapple_film_source_tests ${id} WORKING_DIRECTORY ${PROJECT_SOURCE_DIR})
  set_tests_properties(film_source.${id} PROPERTIES TIMEOUT 300)
endforeach()

# Film tables on disk ("warm from disk"): round trip, corruption, version (salt) mismatch, size cap, concurrent processes (it runs itself as child processes).
add_executable(dapple_film_disk_tests engine/film_disk_tests.cpp)
target_link_libraries(dapple_film_disk_tests PRIVATE dapple_core)
target_include_directories(dapple_film_disk_tests PRIVATE ${PROJECT_SOURCE_DIR}/core/include)
target_compile_definitions(dapple_film_disk_tests PRIVATE DAPPLE_SOURCE_DIR="${PROJECT_SOURCE_DIR}")
if(MSVC)
  target_compile_options(dapple_film_disk_tests PRIVATE /W4 /utf-8)
else()
  target_compile_options(dapple_film_disk_tests PRIVATE -Wall -Wextra -Wno-unused-parameter)
endif()
add_test(NAME film_disk.tables COMMAND dapple_film_disk_tests WORKING_DIRECTORY ${PROJECT_SOURCE_DIR})
set_tests_properties(film_disk.tables PROPERTIES TIMEOUT 900 SKIP_RETURN_CODE 77)

# CPU planner / executor tests (steps a5 - a10): byte identity of the Whole plan, tile invariance of TiledExport, plan structure,
# cancellation, the tonal-analysis key fix. One ctest entry per id.
add_executable(dapple_exec_tests engine/exec_tests.cpp)
target_link_libraries(dapple_exec_tests PRIVATE dapple_core)
target_include_directories(dapple_exec_tests PRIVATE ${PROJECT_SOURCE_DIR}/core/include ${PROJECT_SOURCE_DIR}/cli)
if(MSVC)
  target_compile_options(dapple_exec_tests PRIVATE /W4 /utf-8)
else()
  target_compile_options(dapple_exec_tests PRIVATE -Wall -Wextra -Wno-unused-parameter)
endif()
foreach(id whole tiles tiles_small plan cancel analysis resolved sourceprep)
  add_test(NAME engine.exec_${id} COMMAND dapple_exec_tests ${id} WORKING_DIRECTORY ${PROJECT_SOURCE_DIR})
  set_tests_properties(engine.exec_${id} PROPERTIES TIMEOUT 900)
endforeach()

# Single-image HDR (EditParams::hdr): identity, tile invariance, monotonic effect, halo, noise gain; with the GPU executor parity and cost.
add_executable(dapple_hdr_tests engine/hdr_tests.cpp)
target_link_libraries(dapple_hdr_tests PRIVATE dapple_core)
target_include_directories(dapple_hdr_tests PRIVATE ${PROJECT_SOURCE_DIR}/core/include ${PROJECT_SOURCE_DIR}/cli)
if(MSVC)
  target_compile_options(dapple_hdr_tests PRIVATE /W4 /utf-8)
else()
  target_compile_options(dapple_hdr_tests PRIVATE -Wall -Wextra -Wno-unused-parameter)
endif()
set(_hdr_ids identity lowrange anchors midband tiles monotonic halo noise)
if(TARGET dapple_gpu)
  target_link_libraries(dapple_hdr_tests PRIVATE dapple_gpu)
  target_include_directories(dapple_hdr_tests PRIVATE ${PROJECT_SOURCE_DIR}/core/gpu/src)
  target_compile_definitions(dapple_hdr_tests PRIVATE DAPPLE_HDR_GPU=1)
  set(_hdr_ids ${_hdr_ids} parity parity_small)
endif()
foreach(id ${_hdr_ids})
  add_test(NAME engine.hdr_${id} COMMAND dapple_hdr_tests ${id} WORKING_DIRECTORY ${PROJECT_SOURCE_DIR})
  set_tests_properties(engine.hdr_${id} PROPERTIES TIMEOUT 600 SKIP_RETURN_CODE 77)
endforeach()

# Local adjustments through masks (docs/engine/pipeline-architecture.md section 40): components, JSON, raster refinement, tiles, caches, GPU parity.
add_executable(dapple_local_tests engine/local_tests.cpp)
target_link_libraries(dapple_local_tests PRIVATE dapple_core)
target_include_directories(dapple_local_tests PRIVATE ${PROJECT_SOURCE_DIR}/core/include ${PROJECT_SOURCE_DIR}/cli)
if(MSVC)
  target_compile_options(dapple_local_tests PRIVATE /W4 /utf-8)
else()
  target_compile_options(dapple_local_tests PRIVATE -Wall -Wextra -Wno-unused-parameter)
endif()
set(_local_ids json components identity raster tiles cache coords coords_small interactive film region)
if(TARGET dapple_gpu)
  target_link_libraries(dapple_local_tests PRIVATE dapple_gpu)
  target_include_directories(dapple_local_tests PRIVATE ${PROJECT_SOURCE_DIR}/core/gpu/src)
  target_compile_definitions(dapple_local_tests PRIVATE DAPPLE_LOCAL_GPU=1)
  set(_local_ids ${_local_ids} parity regiongpu parity_small regiongpu_small)
endif()
foreach(id ${_local_ids})
  add_test(NAME engine.local_${id} COMMAND dapple_local_tests ${id} WORKING_DIRECTORY ${PROJECT_SOURCE_DIR})
  set_tests_properties(engine.local_${id} PROPERTIES TIMEOUT 600 SKIP_RETURN_CODE 77)
endforeach()

# Portrait retouch as local operations (docs/engine/pipeline-architecture.md section 43): bands, scale, blobs, heal, whiten, tiles, GPU parity.
add_executable(dapple_retouch_tests engine/retouch_tests.cpp)
target_link_libraries(dapple_retouch_tests PRIVATE dapple_core)
target_include_directories(dapple_retouch_tests PRIVATE ${PROJECT_SOURCE_DIR}/core/include ${PROJECT_SOURCE_DIR}/cli)
if(MSVC)
  target_compile_options(dapple_retouch_tests PRIVATE /W4 /utf-8)
else()
  target_compile_options(dapple_retouch_tests PRIVATE -Wall -Wextra -Wno-unused-parameter)
endif()
set(_retouch_ids json bands scale blobs heal whiten identity tiles tiles_small interactive undereye rasters complexion twoscales rangesmooth region)
if(TARGET dapple_gpu)
  target_link_libraries(dapple_retouch_tests PRIVATE dapple_gpu)
  target_include_directories(dapple_retouch_tests PRIVATE ${PROJECT_SOURCE_DIR}/core/gpu/src)
  target_compile_definitions(dapple_retouch_tests PRIVATE DAPPLE_RETOUCH_GPU=1)
  set(_retouch_ids ${_retouch_ids} parity regiongpu parity_small regiongpu_small)
endif()
foreach(id ${_retouch_ids})
  add_test(NAME engine.retouch_${id} COMMAND dapple_retouch_tests ${id} WORKING_DIRECTORY ${PROJECT_SOURCE_DIR})
  set_tests_properties(engine.retouch_${id} PROPERTIES TIMEOUT 600 SKIP_RETURN_CODE 77)
endforeach()

# Portrait reshaping: the warp stage and its operators (docs/engine/pipeline-architecture.md section 45).
add_executable(dapple_reshape_tests engine/reshape_tests.cpp)
target_link_libraries(dapple_reshape_tests PRIVATE dapple_core)
target_include_directories(dapple_reshape_tests PRIVATE ${PROJECT_SOURCE_DIR}/core/include ${PROJECT_SOURCE_DIR}/cli)
set(_reshape_ids json identity bounded protect push tiles region interactive mappoint sharpness body layered legs structure structure_tiles moderace)
if(TARGET dapple_gpu)
  target_link_libraries(dapple_reshape_tests PRIVATE dapple_gpu)
  target_include_directories(dapple_reshape_tests PRIVATE ${PROJECT_SOURCE_DIR}/core/gpu/src)
  target_compile_definitions(dapple_reshape_tests PRIVATE DAPPLE_RESHAPE_GPU=1)
  set(_reshape_ids ${_reshape_ids} parity)
endif()
foreach(id ${_reshape_ids})
  add_test(NAME engine.reshape_${id} COMMAND dapple_reshape_tests ${id} WORKING_DIRECTORY ${PROJECT_SOURCE_DIR})
  set_tests_properties(engine.reshape_${id} PROPERTIES TIMEOUT 600 SKIP_RETURN_CODE 77)
endforeach()

# Local adjustments through the C API (render / export / UI helpers / video cover path) and the evidence sheets. Compile the C API in, like uhdr_tests.
set(_local_capi_srcs ${DAPPLE_CAPI_SOURCES} ${PROJECT_SOURCE_DIR}/core/src/film/film_swatch.cpp ${PROJECT_SOURCE_DIR}/core/engine/video/video_c_api.cpp)
foreach(_t dapple_local_capi_tests dapple_local_sheets)
  if(_t STREQUAL "dapple_local_capi_tests")
    add_executable(${_t} engine/local_capi_tests.cpp ${_local_capi_srcs})
  else()
    add_executable(${_t} engine/local_sheets.cpp ${_local_capi_srcs})
  endif()
  target_link_libraries(${_t} PRIVATE dapple_core dapple_stb)
  target_include_directories(${_t} PRIVATE ${PROJECT_SOURCE_DIR}/core/include ${PROJECT_SOURCE_DIR}/cli)
  target_compile_definitions(${_t} PRIVATE DAPPLE_SOURCE_DIR="${PROJECT_SOURCE_DIR}"
                             $<$<BOOL:${DAPPLE_FILM_AVX2}>:DAPPLE_FILM_HAVE_AVX2=1>)
  if(MSVC)
    target_compile_options(${_t} PRIVATE /W4 /utf-8)
  else()
    target_compile_options(${_t} PRIVATE -Wall -Wextra -Wno-unused-parameter)
  endif()
endforeach()
foreach(id render exports ui region video)
  add_test(NAME local_capi.${id} COMMAND dapple_local_capi_tests ${id} WORKING_DIRECTORY ${PROJECT_SOURCE_DIR})
  set_tests_properties(local_capi.${id} PROPERTIES TIMEOUT 600 SKIP_RETURN_CODE 77)
endforeach()
# AI masks service, the parts that need no model (plane builders, cache, re-creation of missing planes, export rule). C API compiled in.
add_executable(dapple_ai_masks_tests engine/ai_masks_tests.cpp ${_local_capi_srcs})
target_link_libraries(dapple_ai_masks_tests PRIVATE dapple_core dapple_stb)
target_include_directories(dapple_ai_masks_tests PRIVATE ${PROJECT_SOURCE_DIR}/core/include ${PROJECT_SOURCE_DIR}/cli)
target_compile_definitions(dapple_ai_masks_tests PRIVATE DAPPLE_SOURCE_DIR="${PROJECT_SOURCE_DIR}" $<$<BOOL:${DAPPLE_FILM_AVX2}>:DAPPLE_FILM_HAVE_AVX2=1>)
if(MSVC)
  target_compile_options(dapple_ai_masks_tests PRIVATE /W4 /utf-8)
else()
  target_compile_options(dapple_ai_masks_tests PRIVATE -Wall -Wextra -Wno-unused-parameter)
endif()
# End-to-end driver of the AI masks service through the C API (timings, planes, overlay sheets); desktop (ORT: depth, tap) and Android (the phone run).
add_executable(dapple_ai_e2e engine/ai_masks_e2e.cpp ${_local_capi_srcs})
target_link_libraries(dapple_ai_e2e PRIVATE dapple_core dapple_stb)
target_include_directories(dapple_ai_e2e PRIVATE ${PROJECT_SOURCE_DIR}/core/include)
target_compile_definitions(dapple_ai_e2e PRIVATE $<$<BOOL:${DAPPLE_FILM_AVX2}>:DAPPLE_FILM_HAVE_AVX2=1>)
foreach(id polygon faces parts taps depth cache ensure export sky status mouth facesjson facescache store recreate)
  add_test(NAME ai_masks.${id} COMMAND dapple_ai_masks_tests ${id} WORKING_DIRECTORY ${PROJECT_SOURCE_DIR})
  set_tests_properties(ai_masks.${id} PROPERTIES TIMEOUT 300)
endforeach()
# evidence sheets: exit 77 unless DAPPLE_LOCAL_SHEETS=1:  DAPPLE_LOCAL_SHEETS=1 ctest -R local_sheets -V
add_test(NAME local_sheets.trees COMMAND dapple_local_sheets build/rawsamples/Fujifilm/X-T50/DSCF0118.RAF build/ai-eval/raw/mobilesam__trees_t0.png build/masks trees
         WORKING_DIRECTORY ${PROJECT_SOURCE_DIR})
add_test(NAME local_sheets.baretree COMMAND dapple_local_sheets build/rawsamples/Pentax/K-1-Mark-II/_K1I9785.PEF build/ai-eval/raw/mobilesam__baretree_t0.png build/masks baretree
         WORKING_DIRECTORY ${PROJECT_SOURCE_DIR})
set_tests_properties(local_sheets.trees local_sheets.baretree PROPERTIES TIMEOUT 900 SKIP_RETURN_CODE 77)

# Portrait-retouch evidence sheets (no ctest entry): from the repo root, dapple_retouch_sheets build/retouch [portrait names]
add_executable(dapple_retouch_sheets engine/retouch_sheets.cpp ${_local_capi_srcs})
target_link_libraries(dapple_retouch_sheets PRIVATE dapple_core dapple_stb)
if(TARGET dapple_gpu)  # --settle runs its frames on the GPU executor with DAPPLE_GPU=1 (as the app does)
  target_link_libraries(dapple_retouch_sheets PRIVATE dapple_gpu)
  target_compile_definitions(dapple_retouch_sheets PRIVATE DAPPLE_RETOUCH_GPU=1)
endif()
target_include_directories(dapple_retouch_sheets PRIVATE ${PROJECT_SOURCE_DIR}/core/include ${PROJECT_SOURCE_DIR}/cli)
target_compile_definitions(dapple_retouch_sheets PRIVATE DAPPLE_SOURCE_DIR="${PROJECT_SOURCE_DIR}"
                           $<$<BOOL:${DAPPLE_FILM_AVX2}>:DAPPLE_FILM_HAVE_AVX2=1>)
# Portrait-reshaping evidence sheets (no ctest entry): from the repo root, dapple_reshape_sheets build/reshape [names]
add_executable(dapple_reshape_sheets engine/reshape_sheets.cpp ${_local_capi_srcs})
target_link_libraries(dapple_reshape_sheets PRIVATE dapple_core dapple_stb)
target_include_directories(dapple_reshape_sheets PRIVATE ${PROJECT_SOURCE_DIR}/core/include ${PROJECT_SOURCE_DIR}/cli)
target_compile_definitions(dapple_reshape_sheets PRIVATE $<$<BOOL:${DAPPLE_FILM_AVX2}>:DAPPLE_FILM_HAVE_AVX2=1>)

# Modern rendering family (filmStock = modern_*): end points, mid-grey, hue, skin window, monotone strength, tiles, GPU parity and cost.
add_executable(dapple_modern_tests engine/modern_tests.cpp)
target_link_libraries(dapple_modern_tests PRIVATE dapple_core)
target_include_directories(dapple_modern_tests PRIVATE ${PROJECT_SOURCE_DIR}/core/include ${PROJECT_SOURCE_DIR}/cli)
if(MSVC)
  target_compile_options(dapple_modern_tests PRIVATE /W4 /utf-8)
else()
  target_compile_options(dapple_modern_tests PRIVATE -Wall -Wextra -Wno-unused-parameter)
endif()
set(_modern_ids identity json ends fog highkey lowkey gap midgrey hue skin monotonic tiles)
if(TARGET dapple_gpu)
  target_link_libraries(dapple_modern_tests PRIVATE dapple_gpu)
  target_include_directories(dapple_modern_tests PRIVATE ${PROJECT_SOURCE_DIR}/core/gpu/src)
  target_compile_definitions(dapple_modern_tests PRIVATE DAPPLE_MODERN_GPU=1)
  set(_modern_ids ${_modern_ids} parity parity_small)
endif()
foreach(id ${_modern_ids})
  add_test(NAME engine.modern_${id} COMMAND dapple_modern_tests ${id} WORKING_DIRECTORY ${PROJECT_SOURCE_DIR})
  set_tests_properties(engine.modern_${id} PROPERTIES TIMEOUT 600 SKIP_RETURN_CODE 77)
endforeach()

# Film nodes on the GPU executor (step b4 (2)): per-node parity with the CPU nodes. Only with -DDAPPLE_GPU=ON; exit 77 = no Vulkan.
if(TARGET dapple_gpu)
  add_executable(dapple_film_gpu_tests engine/film_gpu_tests.cpp)
  target_link_libraries(dapple_film_gpu_tests PRIVATE dapple_gpu dapple_core)
  target_include_directories(dapple_film_gpu_tests PRIVATE ${PROJECT_SOURCE_DIR}/core/gpu/src ${PROJECT_SOURCE_DIR}/core/include
                             ${PROJECT_SOURCE_DIR}/cli)
  target_compile_definitions(dapple_film_gpu_tests PRIVATE DAPPLE_SOURCE_DIR="${PROJECT_SOURCE_DIR}")
  if(NOT MSVC)
    target_compile_options(dapple_film_gpu_tests PRIVATE -Wall -Wextra -Wno-unused-parameter)
  endif()
  add_test(NAME film_gpu.parity COMMAND dapple_film_gpu_tests WORKING_DIRECTORY ${PROJECT_SOURCE_DIR})
  set_tests_properties(film_gpu.parity PROPERTIES TIMEOUT 900 SKIP_RETURN_CODE 77)
  # whole film frames through EngineSession + GpuExecutor against the CPU engine (section 20)
  add_test(NAME film_gpu.parity_small COMMAND dapple_film_gpu_tests small WORKING_DIRECTORY ${PROJECT_SOURCE_DIR})
  set_tests_properties(film_gpu.parity_small PROPERTIES TIMEOUT 300 SKIP_RETURN_CODE 77)
  add_test(NAME film_gpu.frames COMMAND dapple_film_gpu_tests frames WORKING_DIRECTORY ${PROJECT_SOURCE_DIR})
  set_tests_properties(film_gpu.frames PROPERTIES TIMEOUT 900 SKIP_RETURN_CODE 77)
endif()

# Slider-drag timing through the C API (docs/engine/pipeline-architecture.md section 26)
add_executable(dapple_drag_bench engine/drag_bench.cpp)
target_link_libraries(dapple_drag_bench PRIVATE dapple)
target_include_directories(dapple_drag_bench PRIVATE ${PROJECT_SOURCE_DIR}/core/include)

# Interactive colour-lattice size: dE2000 of drag frames baked at 33..57 against the 57 frame and the settled frame (docs/engine/pipeline-architecture.md 57)
add_executable(dapple_lattice_size_bench engine/lattice_size_bench.cpp)
target_link_libraries(dapple_lattice_size_bench PRIVATE dapple)
target_include_directories(dapple_lattice_size_bench PRIVATE ${PROJECT_SOURCE_DIR}/core/include)

# Strip-parallel baseline JPEG encoder: same decoded pixels as the single-threaded encode, two decoders
add_executable(dapple_jpeg_mt_tests jpeg_mt_tests.cpp)
target_link_libraries(dapple_jpeg_mt_tests PRIVATE dapple_core dapple_stb)
target_include_directories(dapple_jpeg_mt_tests PRIVATE)
add_test(NAME jpeg_mt COMMAND dapple_jpeg_mt_tests)

# The editor decode stages through the C API (open, 2x detail, 1:1 regions, export), for device timing without the app
add_executable(dapple_stage_bench engine/stage_bench.cpp)
target_link_libraries(dapple_stage_bench PRIVATE dapple)
target_include_directories(dapple_stage_bench PRIVATE ${PROJECT_SOURCE_DIR}/core/include)
# Tap to first frame and the full-size export through the C API (the app's order), with peak RSS: before / after device timing
add_executable(dapple_open_bench engine/open_bench.cpp)
target_link_libraries(dapple_open_bench PRIVATE dapple)
target_include_directories(dapple_open_bench PRIVATE ${PROJECT_SOURCE_DIR}/core/include)

# RAW decode concurrency stress (LibRaw + OpenMP memory manager critical sections, std::async embedded-preview reads, open / close churn)
add_executable(dapple_omp_stress_tests engine/omp_stress_tests.cpp)
target_link_libraries(dapple_omp_stress_tests PRIVATE dapple)
target_include_directories(dapple_omp_stress_tests PRIVATE ${PROJECT_SOURCE_DIR}/core/include)

# Cached film exposure match: exact equals the uncached solve, interpolation during a print drag, lean key (section 26.2)
add_executable(dapple_match_cache_tests engine/match_cache_tests.cpp)
target_link_libraries(dapple_match_cache_tests PRIVATE dapple_core)
target_include_directories(dapple_match_cache_tests PRIVATE ${PROJECT_SOURCE_DIR}/core/include)
target_compile_definitions(dapple_match_cache_tests PRIVATE DAPPLE_SOURCE_DIR="${PROJECT_SOURCE_DIR}")
add_test(NAME engine.match_cache COMMAND dapple_match_cache_tests WORKING_DIRECTORY ${PROJECT_SOURCE_DIR})
set_tests_properties(engine.match_cache PROPERTIES TIMEOUT 300 SKIP_RETURN_CODE 77)
# the background median seeding never takes the frame pool (a drag frame after a pause waited for it; pipeline-architecture.md section 54)
add_test(NAME engine.match_cache_seedpool COMMAND dapple_match_cache_tests seedpool WORKING_DIRECTORY ${PROJECT_SOURCE_DIR})
set_tests_properties(engine.match_cache_seedpool PROPERTIES TIMEOUT 120 SKIP_RETURN_CODE 77)

# VideoFrameSession (wave 8, motion-photo): a Motion Photo clip through the node graph, docs/engine/pipeline-architecture.md section 27.
# depth10 / e2e / verify need the desktop FFmpeg (tools/ffmpeg/build-host.sh); the others run on synthetic frames.
add_executable(dapple_video_session_tests video/video_session_tests.cpp)
target_link_libraries(dapple_video_session_tests PRIVATE dapple_core)
target_include_directories(dapple_video_session_tests PRIVATE ${PROJECT_SOURCE_DIR}/core/include)
target_compile_definitions(dapple_video_session_tests PRIVATE DAPPLE_SOURCE_DIR="${PROJECT_SOURCE_DIR}")
if(DAPPLE_HAVE_VIDEO_HOST)
  target_link_libraries(dapple_video_session_tests PRIVATE dapple_video_host)
  target_include_directories(dapple_video_session_tests PRIVATE "${DAPPLE_FFMPEG_HOST_DIR}/include")
  target_compile_definitions(dapple_video_session_tests PRIVATE DAPPLE_HAVE_VIDEO_HOST=1)
  if(DAPPLE_FFMPEG_HOST_DLLS)
    add_custom_command(TARGET dapple_video_session_tests POST_BUILD
      COMMAND ${CMAKE_COMMAND} -E copy_if_different ${DAPPLE_FFMPEG_HOST_DLLS} $<TARGET_FILE_DIR:dapple_video_session_tests>)
  endif()
endif()
if(NOT MSVC)
  target_compile_options(dapple_video_session_tests PRIVATE -Wall -Wextra -Wno-unused-parameter)
endif()
foreach(id convert oracle hold depth10 flicker grain perf e2e hdr hdr_geometry anchor)
  add_test(NAME video_session.${id} COMMAND dapple_video_session_tests ${id} WORKING_DIRECTORY ${PROJECT_SOURCE_DIR})
  set_tests_properties(video_session.${id} PROPERTIES TIMEOUT 900 SKIP_RETURN_CODE 77)
endforeach()
if(DAPPLE_HAVE_VIDEO_HOST)
  # the CLI end to end: decode a 10-bit HEVC clip, film through the graph, FFV1 10-bit out; then decode the output again and count the code values
  add_test(NAME video_session.cli_motion_render
           COMMAND ${CMAKE_COMMAND} -DCLI=$<TARGET_FILE:dapple_cli> -DTESTER=$<TARGET_FILE:dapple_video_session_tests> -DSRC=${PROJECT_SOURCE_DIR}
                   -DOUT=${CMAKE_CURRENT_BINARY_DIR}/motion_render_test.mkv -P ${CMAKE_CURRENT_SOURCE_DIR}/video/cli_motion_render.cmake
           WORKING_DIRECTORY ${PROJECT_SOURCE_DIR})
  set_tests_properties(video_session.cli_motion_render PROPERTIES TIMEOUT 600)
endif()

# Demosaic node (core/engine/nodes/demosaic): tests and evaluation tool
include(${PROJECT_SOURCE_DIR}/tests/engine/demosaic/demosaic.cmake)

# Ultra HDR (gain-map JPEG) export: container, gain-map maths, session export (docs/engine/pipeline-architecture.md section 34). Compiles the C API in,
# like the film tests; the session test skips (exit 77) without build/rawsamples.
add_executable(dapple_uhdr_tests uhdr_tests.cpp ${DAPPLE_CAPI_SOURCES} ${PROJECT_SOURCE_DIR}/core/src/film/film_swatch.cpp)
target_link_libraries(dapple_uhdr_tests PRIVATE dapple_core dapple_stb)
target_include_directories(dapple_uhdr_tests PRIVATE ${PROJECT_SOURCE_DIR}/core/include ${PROJECT_SOURCE_DIR}/cli)
target_compile_definitions(dapple_uhdr_tests PRIVATE DAPPLE_SOURCE_DIR="${PROJECT_SOURCE_DIR}"
                           $<$<BOOL:${DAPPLE_FILM_AVX2}>:DAPPLE_FILM_HAVE_AVX2=1>)
if(MSVC)
  target_compile_options(dapple_uhdr_tests PRIVATE /W4 /utf-8)
else()
  target_compile_options(dapple_uhdr_tests PRIVATE -Wall -Wextra -Wno-unused-parameter)
endif()
foreach(id container reconstruct rule jpeg_source session)
  add_test(NAME uhdr.${id} COMMAND dapple_uhdr_tests ${id} WORKING_DIRECTORY ${PROJECT_SOURCE_DIR})
  set_tests_properties(uhdr.${id} PROPERTIES TIMEOUT 600 SKIP_RETURN_CODE 77)
endforeach()

# Ultra HDR cover of an HDR Motion Photo (section 30.14): cover_uhdr C API, container, both readers' rules, validate_json. Compiles the C API in.
add_executable(dapple_motion_cover_uhdr_tests video/motion_cover_uhdr_tests.cpp ${DAPPLE_CAPI_SOURCES} ${PROJECT_SOURCE_DIR}/core/src/film/film_swatch.cpp
               ${PROJECT_SOURCE_DIR}/core/engine/video/video_c_api.cpp)
target_link_libraries(dapple_motion_cover_uhdr_tests PRIVATE dapple_core dapple_stb)
target_include_directories(dapple_motion_cover_uhdr_tests PRIVATE ${PROJECT_SOURCE_DIR}/core/include ${PROJECT_SOURCE_DIR}/cli)
target_compile_definitions(dapple_motion_cover_uhdr_tests PRIVATE DAPPLE_SOURCE_DIR="${PROJECT_SOURCE_DIR}"
                           $<$<BOOL:${DAPPLE_FILM_AVX2}>:DAPPLE_FILM_HAVE_AVX2=1>)
if(MSVC)
  target_compile_options(dapple_motion_cover_uhdr_tests PRIVATE /W4 /utf-8)
else()
  target_compile_options(dapple_motion_cover_uhdr_tests PRIVATE -Wall -Wextra -Wno-unused-parameter)
endif()
add_test(NAME motion.cover_uhdr COMMAND dapple_motion_cover_uhdr_tests WORKING_DIRECTORY ${PROJECT_SOURCE_DIR})
set_tests_properties(motion.cover_uhdr PROPERTIES TIMEOUT 300)

# Export metadata: Exif / ICC segments, location stripping (JPEG, Ultra HDR, Motion Photo), strip encoder, source reader, C API export.
add_executable(dapple_export_meta_tests export_meta_tests.cpp ${DAPPLE_CAPI_SOURCES} ${PROJECT_SOURCE_DIR}/core/src/film/film_swatch.cpp)
target_link_libraries(dapple_export_meta_tests PRIVATE dapple_core dapple_stb)
target_include_directories(dapple_export_meta_tests PRIVATE ${PROJECT_SOURCE_DIR}/core/include ${PROJECT_SOURCE_DIR}/cli)
target_compile_definitions(dapple_export_meta_tests PRIVATE DAPPLE_SOURCE_DIR="${PROJECT_SOURCE_DIR}"
                           $<$<BOOL:${DAPPLE_FILM_AVX2}>:DAPPLE_FILM_HAVE_AVX2=1>)
if(MSVC)
  target_compile_options(dapple_export_meta_tests PRIVATE /W4 /utf-8)
else()
  target_compile_options(dapple_export_meta_tests PRIVATE -Wall -Wextra -Wno-unused-parameter)
endif()
foreach(id icc exif jpeg strip uhdr motion reader session)
  add_test(NAME export_meta.${id} COMMAND dapple_export_meta_tests ${id} WORKING_DIRECTORY ${PROJECT_SOURCE_DIR})
  set_tests_properties(export_meta.${id} PROPERTIES TIMEOUT 600 SKIP_RETURN_CODE 77)
endforeach()

# Display P3 export (colorSpace "p3"): identity of the sRGB default, tags, chroma kept, equality inside sRGB, hue, CPU / GPU parity, Ultra HDR, evidence.
add_executable(dapple_p3_tests p3_export_tests.cpp ${DAPPLE_CAPI_SOURCES} ${PROJECT_SOURCE_DIR}/core/src/film/film_swatch.cpp)
target_link_libraries(dapple_p3_tests PRIVATE dapple_core dapple_stb)
target_include_directories(dapple_p3_tests PRIVATE ${PROJECT_SOURCE_DIR}/core/include ${PROJECT_SOURCE_DIR}/cli)
target_compile_definitions(dapple_p3_tests PRIVATE DAPPLE_SOURCE_DIR="${PROJECT_SOURCE_DIR}"
                           $<$<BOOL:${DAPPLE_FILM_AVX2}>:DAPPLE_FILM_HAVE_AVX2=1>)
if(MSVC)
  target_compile_options(dapple_p3_tests PRIVATE /W4 /utf-8)
else()
  target_compile_options(dapple_p3_tests PRIVATE -Wall -Wextra -Wno-unused-parameter)
endif()
if(TARGET dapple_gpu)  # the parity id needs the GPU export path (the C API sources are compiled in here, so DAPPLE_HAVE_GPU comes from this link)
  target_link_libraries(dapple_p3_tests PRIVATE dapple_gpu)
  target_include_directories(dapple_p3_tests PRIVATE ${PROJECT_SOURCE_DIR}/core/gpu/src)
endif()
foreach(id identity tags chroma direct direct_small inside inside_small hue parity hdr fraction)
  add_test(NAME p3.${id} COMMAND dapple_p3_tests ${id} WORKING_DIRECTORY ${PROJECT_SOURCE_DIR})
  set_tests_properties(p3.${id} PROPERTIES TIMEOUT 900 SKIP_RETURN_CODE 77)
endforeach()

# Batch base swatches (dapple_session_base_previews): per-base frame equality, final-render tolerance, modern / unknown ids, cancellation, interaction yield.
add_executable(dapple_base_previews_tests base_previews_tests.cpp ${DAPPLE_CAPI_SOURCES} ${PROJECT_SOURCE_DIR}/core/src/film/film_swatch.cpp)
target_link_libraries(dapple_base_previews_tests PRIVATE dapple_core dapple_stb)
target_include_directories(dapple_base_previews_tests PRIVATE ${PROJECT_SOURCE_DIR}/core/include ${PROJECT_SOURCE_DIR}/cli)
target_compile_definitions(dapple_base_previews_tests PRIVATE DAPPLE_SOURCE_DIR="${PROJECT_SOURCE_DIR}"
                           $<$<BOOL:${DAPPLE_FILM_AVX2}>:DAPPLE_FILM_HAVE_AVX2=1>)
if(MSVC)
  target_compile_options(dapple_base_previews_tests PRIVATE /W4 /utf-8)
else()
  target_compile_options(dapple_base_previews_tests PRIVATE -Wall -Wextra -Wno-unused-parameter)
endif()
foreach(id equal ids cancel yield raw)
  add_test(NAME base_previews.${id} COMMAND dapple_base_previews_tests ${id} WORKING_DIRECTORY ${PROJECT_SOURCE_DIR})
  set_tests_properties(base_previews.${id} PROPERTIES TIMEOUT 600 SKIP_RETURN_CODE 77)
endforeach()

# Wide-gamut / 16-bit display-referred sources (colour space tags, ICC matrix profiles, banding).
add_executable(dapple_wide_tests wide_gamut_tests.cpp)
target_link_libraries(dapple_wide_tests PRIVATE dapple_core)
target_include_directories(dapple_wide_tests PRIVATE ${PROJECT_SOURCE_DIR}/core/include)
if(MSVC)
  target_compile_options(dapple_wide_tests PRIVATE /W4 /utf-8)
else()
  target_compile_options(dapple_wide_tests PRIVATE -Wall -Wextra -Wno-unused-parameter)
endif()
add_test(NAME wide_gamut COMMAND dapple_wide_tests)
set_tests_properties(wide_gamut PROPERTIES TIMEOUT 300)

# Choosing a never-seen film stock: time to its exact frame, cold install vs after the first-launch prebake (print-exposure constants included)
add_executable(dapple_stock_switch_bench engine/stock_switch_bench.cpp)
target_link_libraries(dapple_stock_switch_bench PRIVATE dapple)
target_include_directories(dapple_stock_switch_bench PRIVATE ${PROJECT_SOURCE_DIR}/core/include)

# Streaming (band) export: band-vs-whole equality over the edit matrix (CPU, GPU executor), the bounded peak on a synthetic 60 MP mosaic, the
# per-stage memory probe (`mem` subcommand). Compiles the C API in. docs/engine/pipeline-architecture.md section 42.
add_executable(dapple_export_stream_tests export_stream_tests.cpp ${DAPPLE_CAPI_SOURCES} ${PROJECT_SOURCE_DIR}/core/src/film/film_swatch.cpp)
target_link_libraries(dapple_export_stream_tests PRIVATE dapple_core dapple_stb)
target_include_directories(dapple_export_stream_tests PRIVATE ${PROJECT_SOURCE_DIR}/core/include ${PROJECT_SOURCE_DIR}/cli)
target_compile_definitions(dapple_export_stream_tests PRIVATE DAPPLE_SOURCE_DIR="${PROJECT_SOURCE_DIR}" $<$<BOOL:${DAPPLE_FILM_AVX2}>:DAPPLE_FILM_HAVE_AVX2=1>)
if(MSVC)
  target_compile_options(dapple_export_stream_tests PRIVATE /W4 /utf-8)
else()
  target_compile_options(dapple_export_stream_tests PRIVATE -Wall -Wextra -Wno-unused-parameter)
endif()
if(WIN32)
  target_link_libraries(dapple_export_stream_tests PRIVATE psapi)
endif()
if(TARGET dapple_gpu)  # the GPU executor ids need the GPU export path (DAPPLE_HAVE_GPU comes from this link)
  target_link_libraries(dapple_export_stream_tests PRIVATE dapple_gpu)
endif()
foreach(id region rowwalk reductions encoder mixbands mixbands_small filmbands filmbands_small synthetic synthetic_small synthetic_xt_small peak capi filmgpu filmstream cancel policy budget memtrim)
  add_test(NAME export_stream.${id} COMMAND dapple_export_stream_tests ${id} WORKING_DIRECTORY ${PROJECT_SOURCE_DIR})
  set_tests_properties(export_stream.${id} PROPERTIES TIMEOUT 1800 SKIP_RETURN_CODE 77)
endforeach()
if(TARGET dapple_gpu AND _ss_icd)  # the same matrix on the GPU executor (SwiftShader)
  add_test(NAME export_stream.capi_gpu_swiftshader COMMAND dapple_export_stream_tests capi WORKING_DIRECTORY ${PROJECT_SOURCE_DIR})
  set_tests_properties(export_stream.capi_gpu_swiftshader PROPERTIES TIMEOUT 3600 SKIP_RETURN_CODE 77
    ENVIRONMENT "VK_DRIVER_FILES=${_ss_icd};VK_ICD_FILENAMES=${_ss_icd};DAPPLE_GPU_SOFTWARE=1;DAPPLE_STREAM_TEST_GPU=1")
  add_test(NAME export_stream.filmstream_swiftshader COMMAND dapple_export_stream_tests filmstream WORKING_DIRECTORY ${PROJECT_SOURCE_DIR})
  set_tests_properties(export_stream.filmstream_swiftshader PROPERTIES TIMEOUT 3600 SKIP_RETURN_CODE 77
    ENVIRONMENT "VK_DRIVER_FILES=${_ss_icd};VK_ICD_FILENAMES=${_ss_icd};DAPPLE_GPU_SOFTWARE=1;DAPPLE_FILMSTREAM_QUICK=1")
  add_test(NAME export_stream.gpuoom_swiftshader COMMAND dapple_export_stream_tests gpuoom WORKING_DIRECTORY ${PROJECT_SOURCE_DIR})
  set_tests_properties(export_stream.gpuoom_swiftshader PROPERTIES TIMEOUT 1800 SKIP_RETURN_CODE 77
    ENVIRONMENT "VK_DRIVER_FILES=${_ss_icd};VK_ICD_FILENAMES=${_ss_icd};DAPPLE_GPU_SOFTWARE=1")
endif()

# Default-run budget: `ctest -LE heavy` (what tools/check-all.sh runs) finishes in about 25 s on the development machine. A test that needs more than
# about 2.5 s on its own (full-size exports, software-GPU runs, full-frame demosaic comparisons) is labelled heavy and runs only with
# `tools/check-all.sh --heavy` or `ctest -L heavy`. New slow tests go on this list; prefer making a test small instead.
set(_dapple_heavy
  demosaic.gpu_real_swiftshader
  demosaic.half_real
  demosaic.wire_anchor
  demosaic.wire_anchor_fast
  demosaic.wire_gpu
  demosaic.wire_preview
  demosaic.wire_region
  dng.jxl
  engine.conformance
  engine.exec_tiles
  engine.golden_full
  engine.gpu_concurrency
  engine.gpu_concurrency_swiftshader
  engine.gpu_box
  engine.gpu_box_swiftshader
  engine.gpu_external
  engine.gpu_external_swiftshader
  engine.gpu_hal
  engine.gpu_hal_swiftshader
  engine.gpu_keepwarm
  engine.gpu_keepwarm_swiftshader
  engine.gpu_probe
  engine.gpu_probe_swiftshader
  engine.gpu_select_swiftshader
  engine.hdr_parity
  engine.local_coords
  engine.local_parity
  engine.local_regiongpu
  engine.match_cache_seq
  engine.modern_parity
  engine.overhead
  engine.retouch_parity
  engine.retouch_tiles
  engine.reshape_structure
  engine.reuse
  engine.selfcheck
  export_stream.cancel
  export_stream.capi
  export_stream.capi_gpu_swiftshader
  export_stream.filmbands
  export_stream.filmgpu
  export_stream.filmstream
  export_stream.filmstream_swiftshader
  export_stream.gpuoom_swiftshader
  export_stream.peak
  export_stream.policy
  export_stream.synthetic
  film.film_match
  film.pack_format
  film.print_const
  film.validation
  film_disk.tables
  film_gpu.frames
  film_gpu.parity
  film_nodes.fx
  film_nodes.grain_scale
  film_nodes.keys
  gpu_parity
  gpu_parity_swiftshader
  local_capi.region
  p3.direct
  p3.inside
  present.loop_view
)
foreach(_t ${_dapple_heavy})
  if(TEST ${_t})
    set_property(TEST ${_t} APPEND PROPERTY LABELS heavy)
  endif()
endforeach()

# Timing-sensitive (present.loop_view measures a frame loop, demosaic.wire_cancel a cancel latency) or not yet safe next to other test processes (film.c_api crashes only when run in parallel:
# shared state still to be found): run them alone so the default run does not report load as failures.
foreach(_t present.loop_view film.c_api demosaic.wire_cancel engine.gpu_concurrency engine.gpu_concurrency_swiftshader base_previews.cancel engine.overhead engine.long_session demosaic.gpu_verdict engine.touch_heat)
  if(TEST ${_t})
    set_tests_properties(${_t} PROPERTIES RUN_SERIAL TRUE)
  endif()
endforeach()

# CAPI merge registration shares the same singleton core/backend, without the shared library.
# Runtime is explicitly off in this test; no GPU hardware or driver is required.
if(TARGET dapple_gpu)
  add_executable(dapple_merge_gpu_init_tests merge_gpu_init_tests.cpp ${DAPPLE_CAPI_SOURCES}
                 ${PROJECT_SOURCE_DIR}/core/src/film/film_swatch.cpp)
  target_link_libraries(dapple_merge_gpu_init_tests PRIVATE dapple_gpu dapple_core)
  target_include_directories(dapple_merge_gpu_init_tests PRIVATE ${PROJECT_SOURCE_DIR}/core/include
                             ${PROJECT_SOURCE_DIR}/cli)
  target_compile_definitions(dapple_merge_gpu_init_tests PRIVATE DAPPLE_SOURCE_DIR="${PROJECT_SOURCE_DIR}"
                             $<$<BOOL:${DAPPLE_FILM_AVX2}>:DAPPLE_FILM_HAVE_AVX2=1>)
  if(MSVC)
    target_compile_options(dapple_merge_gpu_init_tests PRIVATE /W4 /utf-8)
  else()
    target_compile_options(dapple_merge_gpu_init_tests PRIVATE -Wall -Wextra -Wno-unused-parameter)
  endif()
  add_test(NAME merge.gpu_init COMMAND dapple_merge_gpu_init_tests WORKING_DIRECTORY ${PROJECT_SOURCE_DIR})
  set_tests_properties(merge.gpu_init PROPERTIES TIMEOUT 60)
endif()

# Focus pyramid regression uses one static core; no CAPI/shared-library duplicate.
if(TARGET dapple_opencv)
  add_executable(dapple_focus_pyramid_tests focus_pyramid_tests.cpp)
  target_link_libraries(dapple_focus_pyramid_tests PRIVATE dapple_core dapple_opencv)
  target_include_directories(dapple_focus_pyramid_tests PRIVATE ${PROJECT_SOURCE_DIR}/core/include)
  if(MSVC)
    target_compile_options(dapple_focus_pyramid_tests PRIVATE /W4 /utf-8)
  else()
    target_compile_options(dapple_focus_pyramid_tests PRIVATE -Wall -Wextra -Wno-unused-parameter)
  endif()
  add_test(NAME focus.base_copy COMMAND dapple_focus_pyramid_tests allocation)
  add_test(NAME focus.pyramid_reference COMMAND dapple_focus_pyramid_tests self)
  set_tests_properties(focus.base_copy focus.pyramid_reference PROPERTIES TIMEOUT 120)
endif()


# Decoder metadata-policy regression; one static core, synthetic source fixtures.
add_executable(dapple_decode_analysis_tests decode_analysis_tests.cpp)
target_link_libraries(dapple_decode_analysis_tests PRIVATE dapple_core dapple_stb)
target_include_directories(dapple_decode_analysis_tests PRIVATE ${PROJECT_SOURCE_DIR}/core/include)
add_test(NAME decode.analysis COMMAND dapple_decode_analysis_tests ${CMAKE_CURRENT_BINARY_DIR}/decode_analysis)
set_tests_properties(decode.analysis PROPERTIES TIMEOUT 300)

# Shared one-frame handoff policy / lifetime tests, no GPU hardware or shared CAPI linkage.
add_executable(dapple_frame_prefetch_tests frame_prefetch_tests.cpp)
target_link_libraries(dapple_frame_prefetch_tests PRIVATE dapple_core)
target_include_directories(dapple_frame_prefetch_tests PRIVATE ${PROJECT_SOURCE_DIR}/core/include)
add_test(NAME frame.prefetch COMMAND dapple_frame_prefetch_tests)
set_tests_properties(frame.prefetch PROPERTIES TIMEOUT 60)

if(TARGET dapple_opencv)
  add_executable(dapple_focus_prefetch_tests focus_prefetch_tests.cpp)
  target_link_libraries(dapple_focus_prefetch_tests PRIVATE dapple_core)
  target_include_directories(dapple_focus_prefetch_tests PRIVATE ${PROJECT_SOURCE_DIR}/core/include)
  add_test(NAME focus.prefetch COMMAND dapple_focus_prefetch_tests ${CMAKE_CURRENT_BINARY_DIR}/focus_prefetch)
  set_tests_properties(focus.prefetch PROPERTIES TIMEOUT 120)
endif()

if(TARGET dapple_opencv)
  add_executable(dapple_pano_cache_tests pano_cache_tests.cpp)
  target_link_libraries(dapple_pano_cache_tests PRIVATE dapple_core dapple_opencv dapple_stb)
  target_include_directories(dapple_pano_cache_tests PRIVATE ${PROJECT_SOURCE_DIR}/core/include)
  if(MSVC)
    target_compile_options(dapple_pano_cache_tests PRIVATE /Gy)
    target_link_options(dapple_pano_cache_tests PRIVATE /OPT:REF)
  elseif(APPLE)
    target_link_options(dapple_pano_cache_tests PRIVATE -Wl,-dead_strip)
  else()
    target_compile_options(dapple_pano_cache_tests PRIVATE -ffunction-sections -fdata-sections)
    target_link_options(dapple_pano_cache_tests PRIVATE -Wl,--gc-sections)
  endif()
  add_test(NAME pano.cache COMMAND dapple_pano_cache_tests ${CMAKE_CURRENT_BINARY_DIR}/pano_cache self ${CMAKE_CURRENT_BINARY_DIR}/pano_cache/reference.bin)
  add_test(NAME pano.cache_edges COMMAND dapple_pano_cache_tests ${CMAKE_CURRENT_BINARY_DIR}/pano_edge_artifacts edge-self -)
  set_tests_properties(pano.cache pano.cache_edges PROPERTIES TIMEOUT 300)
endif()



# One static backend/core instance: actual reconstruction versus runtime render device identity.
if(TARGET dapple_gpu)
  add_executable(dapple_demosaic_shared_context_tests engine/gpu/demosaic_shared_context_tests.cpp)
  target_link_libraries(dapple_demosaic_shared_context_tests PRIVATE dapple_gpu dapple_core)
  target_include_directories(dapple_demosaic_shared_context_tests PRIVATE ${PROJECT_SOURCE_DIR}/core/include)
  if(MSVC)
    target_compile_options(dapple_demosaic_shared_context_tests PRIVATE /W4 /utf-8)
  else()
    target_compile_options(dapple_demosaic_shared_context_tests PRIVATE -Wall -Wextra -Wno-unused-parameter)
  endif()
  add_test(NAME demosaic.shared_context COMMAND dapple_demosaic_shared_context_tests)
  add_test(NAME demosaic.shared_lifecycle COMMAND dapple_demosaic_shared_context_tests --lifecycle)
  set_tests_properties(demosaic.shared_context PROPERTIES TIMEOUT 300 SKIP_RETURN_CODE 77 RUN_SERIAL TRUE)
  set_tests_properties(demosaic.shared_lifecycle PROPERTIES TIMEOUT 300 SKIP_RETURN_CODE 77 RUN_SERIAL TRUE)
endif()

# Engine internals are a PRIVATE dependency of the tests that actually include engine headers.
# Explicit list, not inferred from "links dapple_core": every entry below used core/ or core/src
# include paths before A1. dapple_public_headers is deliberately absent.
set(_dapple_internal_tests
  dapple_tests
  dapple_focus_gpu_tests dapple_merge_consumer_tests dapple_merge_ops_tests dapple_device_source_tests
  dapple_merge_tests dapple_dng_tests dapple_film_tests
  dapple_gpu_engine_tests dapple_gpu_tests dapple_keep_warm_tests dapple_merge_gpu_init_tests
  dapple_golden dapple_engine_tests
  dapple_film_nodes_tests dapple_film_source_tests dapple_film_disk_tests
  dapple_exec_tests dapple_hdr_tests dapple_local_tests dapple_retouch_tests dapple_reshape_tests
  dapple_local_capi_tests dapple_local_sheets
  dapple_ai_masks_tests dapple_ai_e2e dapple_retouch_sheets dapple_reshape_sheets
  dapple_modern_tests dapple_film_gpu_tests dapple_jpeg_mt_tests dapple_match_cache_tests
  dapple_video_session_tests dapple_uhdr_tests dapple_motion_cover_uhdr_tests
  dapple_export_meta_tests dapple_p3_tests dapple_base_previews_tests dapple_wide_tests
  dapple_export_stream_tests dapple_decode_analysis_tests dapple_frame_prefetch_tests
  dapple_focus_prefetch_tests dapple_pano_cache_tests dapple_demosaic_shared_context_tests)
foreach(_t IN LISTS _dapple_internal_tests)
  if(TARGET ${_t})
    target_link_libraries(${_t} PRIVATE dapple_core_internal)
  endif()
endforeach()

# A1 guard: links only Dapple::core (never dapple_core_internal). It includes the public headers
# together; the per-header standalone sweep is recorded in A/evidence.md.
add_executable(dapple_public_headers public_headers_compile.cpp)
target_link_libraries(dapple_public_headers PRIVATE dapple_core)
if(NOT ANDROID)  # compile-only guard in cross builds: the ELF cannot run on the build host
  add_test(NAME public_headers COMMAND dapple_public_headers)
endif()

# Real native schema for the Flutter wire-contract gate in tools/check-all.sh.
add_executable(dapple_params_schema_dump params_schema_dump.cpp)
target_link_libraries(dapple_params_schema_dump PRIVATE dapple_core)