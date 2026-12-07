add_library(dapple_core STATIC
  src/adjustments/tone/auto_adjust.cpp
  src/catalog/camera.cpp
  src/pipeline/developer.cpp
  src/params/edit_params.cpp
  src/params/edit_params_schema.cpp
  src/params/edit_params_json.cpp
  src/adjustments/local/local_adjust.cpp
  src/adjustments/local/local_eval.cpp
  src/adjustments/local/local_retouch.cpp
  src/adjustments/warp/reshape.cpp
  src/adjustments/warp/warp_field.cpp
  src/adjustments/warp/warp_structure.cpp
  src/masks/ai_masks.cpp
  src/masks/ai_masks_build.cpp
  src/masks/ai_masks_sky.cpp
  src/masks/ai_masks_service.cpp
  src/io/encode.cpp
  src/pipeline/export_stream.cpp
  src/io/exif_writer.cpp
  src/image/image.cpp
  src/merge/hdr.cpp
  src/merge/focus.cpp
  src/merge/merge_source.cpp
  src/pipeline/frame_prefetch.cpp
  src/catalog/ingest.cpp
  src/color/look.cpp
  src/color/modern.cpp
  src/color/lut.cpp
  src/merge/merge_io.cpp
  src/io/motion_photo.cpp
  src/merge/pano.cpp
  src/catalog/sequence.cpp
  src/image/spatial.cpp
  src/adjustments/tone/hdr_field.cpp
  src/adjustments/tone/tone.cpp
  src/io/ultrahdr.cpp
  src/io/xmp_preset.cpp
  src/decoders/jpeg_decoder.cpp
  src/decoders/jpeg_dc.cpp
  src/decoders/deband.cpp
  src/color/colour_space.cpp
  src/decoders/libraw_decoder.cpp
  src/decoders/dng_opcodes.cpp
  src/io/dng_thumbnail.cpp
  src/decoders/dng_jxl.cpp
  src/catalog/exposure_anchor.cpp
  src/film/film.cpp
  src/film/film_color.cpp
  src/film/film_display_ref.cpp
  src/film/film_skin.cpp
  src/film/film_model.cpp
  src/film/film_params.cpp
  src/film/film_match.cpp
  src/film/film_match_cache.cpp
  src/film/film_profile.cpp
  src/film/film_upsample.cpp
  src/film/film_kernels_base.cpp
  src/film/film_spatial.cpp
  src/film/film_spatial_render.cpp
  src/film/film_registry.cpp
  engine/graph/params.cpp
  engine/graph/graph.cpp
  engine/graph/registry.cpp
  engine/graph/builder.cpp
  engine/exec/engine_session.cpp
  engine/exec/source_store.cpp
  engine/exec/host_tables.cpp
  engine/exec/gpu_dispatch.cpp
  engine/exec/result_cache.cpp
  engine/nodes/film/film_tables.cpp
  engine/nodes/film/film_cpu.cpp
  engine/nodes/film/film_frame.cpp
  engine/exec/cpu_executor.cpp
  engine/plan/planner.cpp
  engine/nodes/frame_blocks.cpp
  engine/nodes/point/resolve.cpp
  engine/nodes/point/bake.cpp
  engine/nodes/point/cpu.cpp
  engine/nodes/point/nodes.cpp
  engine/nodes/film/film_glue.cpp
  engine/nodes/vignette/vignette.cpp
  engine/nodes/nr/nr.cpp
  engine/nodes/grain/grain.cpp
  engine/nodes/dehaze/dehaze.cpp
  engine/nodes/detail/detail.cpp
  engine/nodes/local/local.cpp
  engine/nodes/resize/resize.cpp
  engine/nodes/demosaic/demosaic_cpu.cpp
  engine/nodes/demosaic/demosaic_session.cpp
  engine/video/video_frame_session.cpp
)
add_library(Dapple::core ALIAS dapple_core)

# Film run kernels: a second build of the same source with AVX2 + FMA, selected at runtime.
if(CMAKE_SYSTEM_PROCESSOR MATCHES "[Aa][Mm][Dd]64|x86_64|x64|X86" AND NOT MSVC)
  target_sources(dapple_core PRIVATE src/film/film_kernels_avx2.cpp)
  set_source_files_properties(src/film/film_kernels_avx2.cpp PROPERTIES COMPILE_OPTIONS "-mavx2;-mfma")
  target_compile_definitions(dapple_core PRIVATE DAPPLE_FILM_HAVE_AVX2=1)
  set(DAPPLE_FILM_AVX2 ON CACHE INTERNAL "")
endif()

# The public contract is core/include only. Engine internals (core/, core/src/) are a separate
# interface target that the CLI, the GPU backend and the tests consume PRIVATE, so a public
# consumer of Dapple::core cannot include an engine header by accident.
target_include_directories(dapple_core
  PUBLIC  ${CMAKE_CURRENT_SOURCE_DIR}/include
  PRIVATE ${CMAKE_CURRENT_SOURCE_DIR} ${CMAKE_CURRENT_SOURCE_DIR}/src)
add_library(dapple_core_internal INTERFACE)
add_library(Dapple::internal ALIAS dapple_core_internal)
target_link_libraries(dapple_core_internal INTERFACE dapple_core)
target_include_directories(dapple_core_internal INTERFACE
  ${CMAKE_CURRENT_SOURCE_DIR}
  ${CMAKE_CURRENT_SOURCE_DIR}/src)
target_link_libraries(dapple_core PRIVATE dapple_libraw dapple_stb)
if(APPLE)
  target_sources(dapple_core PRIVATE src/support/omp_apple.cpp)
  if(DAPPLE_LIBRAW_OPENMP AND DAPPLE_LIBOMP_DIR)
    set_source_files_properties(src/support/omp_apple.cpp PROPERTIES COMPILE_OPTIONS "-Xclang;-fopenmp;-I${DAPPLE_LIBOMP_DIR}/include" COMPILE_DEFINITIONS DAPPLE_LIBOMP=1)
  endif()
endif()
if(TARGET dapple_jxl)
  target_link_libraries(dapple_core PRIVATE dapple_jxl)
  target_compile_definitions(dapple_core PRIVATE DAPPLE_HAVE_JXL=1)
endif()
if(TARGET dapple_opencv)
  target_link_libraries(dapple_core PRIVATE dapple_opencv)
endif()

# ---------------------------------------------------------------------------
# AI masks (core/ai, core/src/masks/ai_masks.cpp; docs/engine/pipeline-architecture.md section 41).
#   DAPPLE_AI = ON | OFF | AUTO. AUTO: ON for Android arm64-v8a / x86_64 when the runtime libraries are staged under tools/ai-rt, OFF on desktop and on Apple (iOS / macOS: pass -DDAPPLE_AI=ON, scripts/ios/build-engine.sh does).
#   Desktop ON needs the official onnxruntime-win-x64 package (tools/ai-rt/dl/ort_win_x64): only depth / MobileSAM tap run there (no LiteRT desktop
#   library exists); with DAPPLE_AI OFF the C API functions exist and report "unavailable".
# Runtime libraries per ABI (tools/ai-rt/jniLibs/<abi>/, the same files Gradle packages): arm64-v8a LiteRT 1.4 + the minimal ONNX Runtime build
# (2.8 MB); x86_64 (emulator) LiteRT 1.4 + the official full ONNX Runtime AAR library (45 MB, debug APKs for the emulator only).
# ---------------------------------------------------------------------------
set(DAPPLE_AI "AUTO" CACHE STRING "AI masks: ON, OFF or AUTO (AUTO = Android arm64-v8a / x86_64 when the runtimes are present)")
set(_ai_rt ${CMAKE_CURRENT_SOURCE_DIR}/../tools/ai-rt)
set(_ai_enable OFF)
if(DAPPLE_AI STREQUAL "AUTO")
  if(ANDROID AND ANDROID_ABI MATCHES "^(arm64-v8a|x86_64)$")
    # Reconfigure an existing native build when the staged runtimes appear or disappear.
    file(GLOB _ort_staged CONFIGURE_DEPENDS "${_ai_rt}/jniLibs/${ANDROID_ABI}/libonnxruntime.so")
    file(GLOB _litert_staged CONFIGURE_DEPENDS "${_ai_rt}/jniLibs/${ANDROID_ABI}/libtensorflowlite_jni.so")
    if(_ort_staged AND _litert_staged)
      set(_ai_enable ON)
    endif()
  endif()
elseif(DAPPLE_AI)
  set(_ai_enable ON)
endif()
if(_ai_enable)
  if(ANDROID)
    set(DAPPLE_AI_LITERT ON CACHE BOOL "" FORCE)
    set(DAPPLE_AI_ORT ON CACHE BOOL "" FORCE)
    set(DAPPLE_AI_LITERT_ROOT ${_ai_rt}/dl/litert_1_4 CACHE PATH "" FORCE)
    set(DAPPLE_AI_ORT_INCLUDE ${_ai_rt}/dl/ort_android/headers CACHE PATH "" FORCE)
    set(DAPPLE_AI_ORT_LIB ${_ai_rt}/jniLibs/${ANDROID_ABI}/libonnxruntime.so CACHE FILEPATH "" FORCE)
  elseif(APPLE)
    # Apple: official prebuilts linked statically (library paths and slices are chosen in core/ai/CMakeLists.txt, docs/research/ai-runtime.md "iOS and macOS").
    #   CPU / XNNPACK only: no CoreML, Metal or GPU delegate is created anywhere.
    set(DAPPLE_AI_ORT ON CACHE BOOL "" FORCE)
    set(DAPPLE_AI_LITERT ON CACHE BOOL "" FORCE)  # core/ai switches it off with a warning when the TFLite C library of the platform is not staged
  else()
    set(DAPPLE_AI_LITERT OFF CACHE BOOL "" FORCE)  # no LiteRT desktop C library
    set(DAPPLE_AI_ORT ON CACHE BOOL "" FORCE)
    set(_ort_win ${_ai_rt}/dl/ort_win_x64/onnxruntime-win-x64-1.32.0)
    set(DAPPLE_AI_ORT_INCLUDE ${_ort_win}/include CACHE PATH "" FORCE)
    set(DAPPLE_AI_ORT_LIB ${_ort_win}/lib/onnxruntime.lib CACHE FILEPATH "" FORCE)
    if(NOT EXISTS ${DAPPLE_AI_ORT_LIB})
      message(FATAL_ERROR "DAPPLE_AI=ON on desktop needs tools/ai-rt/dl/ort_win_x64 (official onnxruntime-win-x64 1.32.0)")
    endif()
    file(COPY ${_ort_win}/lib/onnxruntime.dll DESTINATION ${CMAKE_RUNTIME_OUTPUT_DIRECTORY})
  endif()
  set(DAPPLE_AI_TESTS OFF CACHE BOOL "" FORCE)
  add_subdirectory(ai)
  target_link_libraries(dapple_core PRIVATE dapple_ai)
  target_compile_definitions(dapple_core PUBLIC DAPPLE_AI=1)
  message(STATUS "DAPPLE_AI: ON (LiteRT=${DAPPLE_AI_LITERT} ORT=${DAPPLE_AI_ORT})")
else()
  message(STATUS "DAPPLE_AI: OFF (C API reports AI masks unavailable)")
endif()

if(MSVC)
  target_compile_options(dapple_core PRIVATE /W4 /utf-8)
else()
  target_compile_options(dapple_core PRIVATE -Wall -Wextra -Wno-unused-parameter -fno-math-errno)
  if(DAPPLE_WERROR)
    target_compile_options(dapple_core PRIVATE -Werror)
  endif()
endif()

# ---------------------------------------------------------------------------
# Shared library for FFI (Flutter / dart:ffi). Exports only the C API from
# dapple_c.h; the C++ core is linked in statically. On Android this is
# libdapple.so.
# ---------------------------------------------------------------------------
# film_swatch.cpp (a C API function of its own) is compiled into the shared library itself: as a member of the static core nothing
# references it, so the linker would drop it from libdapple.
add_library(dapple SHARED ${DAPPLE_CAPI_SOURCES} src/film/film_swatch.cpp engine/video/video_c_api.cpp engine/video/video_jni.cpp)
target_include_directories(dapple PUBLIC ${CMAKE_CURRENT_SOURCE_DIR}/include)
target_link_libraries(dapple PRIVATE dapple_core_internal)
target_compile_definitions(dapple PRIVATE DAPPLE_VERSION_STRING="${PROJECT_VERSION}")
set_target_properties(dapple PROPERTIES
  CXX_VISIBILITY_PRESET hidden
  VISIBILITY_INLINES_HIDDEN ON)
if(NOT WIN32 AND NOT APPLE)
  # Keep statically linked dependencies' symbols out of the dynamic table.
  target_link_options(dapple PRIVATE -Wl,--exclude-libs,ALL -Wl,--gc-sections -Wl,--icf=safe)
endif()
if(MSVC)
  target_compile_options(dapple PRIVATE /W4 /utf-8)
else()
  target_compile_options(dapple PRIVATE -Wall -Wextra -Wno-unused-parameter)
  if(DAPPLE_WERROR)
    # the presenter (core/engine/present, Android) builds Vulkan structs with the idiomatic { sType } initialiser
    target_compile_options(dapple PRIVATE -Werror -Wno-missing-field-initializers)
  endif()
endif()
if(ANDROID)
  target_link_libraries(dapple_core PUBLIC log)  # engine_session.cpp logs via __android_log_print (static consumers: tests, cli)
  target_link_libraries(dapple PRIVATE log)
  # 16 KB page size support for Android 15+ devices
  target_link_options(dapple PRIVATE -Wl,-z,max-page-size=16384)
endif()

# Stage (d): zero-copy display layer (view API, render loop, presenters) compiled into libdapple.
include(engine/present/present.cmake)
