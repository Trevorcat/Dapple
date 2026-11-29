include(FetchContent)

# ---------------------------------------------------------------------------
# LibRaw (dual-licensed LGPL-2.1 / CDDL-1.0; Dapple uses it under CDDL-1.0 so
# it can be statically linked into mobile apps).
# LibRaw ships no CMakeLists, so we only populate the sources (SOURCE_SUBDIR
# points at a directory that does not exist) and build the library ourselves.
# Offline builds: pass -DFETCHCONTENT_SOURCE_DIR_LIBRAW=<path to the unpacked snapshot below>
# Version: the upstream master snapshot 202611 (LibRaw 0.23.0 Snapshot202611, commit a9a14b19, 2026-11-04), not the 0.22.2 release: the release
# cannot open the Sony ILCE-7M5 (A7 V) and cannot decode Nikon HE / HE* (TicoRAW) NEF of the Z6 III / Z8 / Z9 / Z f; the snapshot does both
# (docs/engine/raw-compat.md). No local patches to LibRaw. Switch back to a tagged release as soon as upstream publishes one with these bodies.
# ---------------------------------------------------------------------------
if(NOT DEFINED FETCHCONTENT_SOURCE_DIR_LIBRAW AND
   EXISTS "${PROJECT_SOURCE_DIR}/tools/_dl/libraw/LibRaw-a9a14b1970d188c25dade81f8326ff00a6e33649/libraw/libraw.h")
  set(FETCHCONTENT_SOURCE_DIR_LIBRAW "${PROJECT_SOURCE_DIR}/tools/_dl/libraw/LibRaw-a9a14b1970d188c25dade81f8326ff00a6e33649")
endif()

FetchContent_Declare(libraw
  URL https://github.com/LibRaw/LibRaw/archive/a9a14b1970d188c25dade81f8326ff00a6e33649.tar.gz
  URL_HASH SHA256=453b1311b4825cc1946f114b5a0bcf0d4ad62a52c667dd5cc8b2b70e28342020
  DOWNLOAD_EXTRACT_TIMESTAMP TRUE
  SOURCE_SUBDIR _no_cmake_)
FetchContent_MakeAvailable(libraw)

# Local patch (docs/legal/libomp.md, "LibRaw patch"): every `#pragma omp critical[(name)]` of LibRaw becomes a scoped std::mutex.
# All of LibRaw's critical sections are process-global (one lock per name, shared by every LibRaw instance and every thread) and libomp implements them as spin
# locks. That breaks as soon as two sessions decode at once (editor + prefetch + export, which is what the app does):
#  * libraw_memmgr::mem_ptr / forget_ptr (every LibRaw allocation) take the unnamed critical from threads that are not OpenMP team members (the embedded-preview read
#    on a std::async thread): libomp registers each as a root; on iOS this lock crashed in __kmp_acquire_ticket_lock (EXC_BAD_ACCESS) on both phones.
#  * raw2image.cpp `critical(dataupdate)` (once per row), fuji_fill_buffer / crx.cpp (shared input stream): with several teams (64 threads on 8 cores in the stress
#    test) the waiters starve the holder and the unpacks stop making progress (livelock for minutes, 700 % CPU in __kmp_acquire_queuing_lock).
# A sleeping mutex gives the same mutual exclusion without the convoy; the OpenMP parallel regions themselves (Fuji strips, demosaics) are untouched. Idempotent.
option(DAPPLE_LIBRAW_LOCKPATCH "Replace LibRaw's OpenMP critical sections by scoped mutexes (see above); OFF only to reproduce the livelock / crash" ON)
if(DAPPLE_LIBRAW_LOCKPATCH)
  set(_lr_alloc "${libraw_SOURCE_DIR}/libraw/libraw_alloc.h")
  file(READ "${_lr_alloc}" _lr_txt)
  if(NOT _lr_txt MATCHES "dapple_lr_mutex")
    string(REPLACE "#include \"libraw_const.h\"\n" "#include \"libraw_const.h\"\n#ifdef __cplusplus\n#include <mutex>\ninline std::mutex& dapple_lr_mutex() { static std::mutex m; return m; }  // dapple LibRaw patch\n#endif\n" _lr_txt "${_lr_txt}")
    file(WRITE "${_lr_alloc}" "${_lr_txt}")
  endif()
  file(GLOB_RECURSE _lr_files "${libraw_SOURCE_DIR}/src/*.cpp" "${libraw_SOURCE_DIR}/libraw/*.h" "${libraw_SOURCE_DIR}/internal/*.h")
  foreach(_lr_path IN LISTS _lr_files)
    file(READ "${_lr_path}" _lr_txt)
    if(_lr_txt MATCHES "#pragma omp critical")
      string(REGEX REPLACE "#pragma omp critical(\\([A-Za-z_0-9]*\\))?(\r?\n)" "if (std::lock_guard<std::mutex> dapple_lr_guard(dapple_lr_mutex()); true)\\2" _lr_txt "${_lr_txt}")
      file(WRITE "${_lr_path}" "${_lr_txt}")
    endif()
  endforeach()
endif()

# Local patch 2 (docs/legal/libraw.md, "Patch 2: parallel decompression"): (a) sony_arw2_load_raw (Sony ARW 2.3, the 8-bit-per-pixel compressed ARW,
# e.g. the A7R IV) decodes its rows on all cores: every row is one independent run of 16-byte blocks, so the rows are read in chunks of 256 into a
# buffer (one zero pad byte per row, as the original row buffer has) and decoded with an OpenMP loop; same bytes in, same samples out (serial without
# OpenMP). (b) fuji_decode_loop schedules its strips dynamically: a phone has fast and slow cores, and a static split could give two strips to a slow
# core. Idempotent (marker "dapple patch 2"); a LibRaw update that changes these lines fails the configure here instead of building unpatched.
set(_lr_arw "${libraw_SOURCE_DIR}/src/decoders/decoders_dcraw.cpp")
file(READ "${_lr_arw}" _lr_txt)
if(NOT _lr_txt MATCHES "dapple patch 2")
  set(_lr_a_old [=[  data = (uchar *)calloc(raw_width + 1,1);
  try
  {
    for (row = 0; row < height; row++)
    {
      checkCancel();
      fread(data, 1, raw_width, ifp);
      for (dp = data, col = 0; col < raw_width - 30; dp += 16)
      {]=])
  set(_lr_a_new [=[  const int dapple_chunk = 256;  // dapple patch 2: rows read in chunks, decoded in parallel (each row is independent)
  const size_t dapple_stride = size_t(raw_width) + 1;
  data = (uchar *)calloc(dapple_stride * dapple_chunk, 1);
  try
  {
    for (int dapple_row0 = 0; dapple_row0 < height; dapple_row0 += dapple_chunk)
    {
      checkCancel();
      const int dapple_rows = MIN(dapple_chunk, height - dapple_row0);
      for (int k = 0; k < dapple_rows; k++)
        fread(data + size_t(k) * dapple_stride, 1, raw_width, ifp);
#ifdef LIBRAW_USE_OPENMP
#pragma omp parallel for schedule(dynamic, 8)
#endif
    for (row = dapple_row0; row < dapple_row0 + dapple_rows; row++)
    {
      uchar *dp;
      ushort pix[16];
      int col, val, max, min, imax, imin, sh, bit, i;
      for (dp = data + size_t(row - dapple_row0) * dapple_stride, col = 0; col < raw_width - 30; dp += 16)
      {]=])
  set(_lr_b_old [=[        col -= col & 1 ? 1 : 31;
      }
    }
  }
  catch (...)
  {
    free(data);
    throw;
  }
  if (imgdata.rawparams.specials & LIBRAW_RAWSPECIAL_SONYARW2_DELTATOVALUE)
    maximum = 10000;]=])
  set(_lr_b_new [=[        col -= col & 1 ? 1 : 31;
      }
    }
    }
  }
  catch (...)
  {
    free(data);
    throw;
  }
  if (imgdata.rawparams.specials & LIBRAW_RAWSPECIAL_SONYARW2_DELTATOVALUE)
    maximum = 10000;]=])
  string(FIND "${_lr_txt}" "${_lr_a_old}" _lr_a_at)
  string(FIND "${_lr_txt}" "${_lr_b_old}" _lr_b_at)
  if(_lr_a_at LESS 0 OR _lr_b_at LESS 0)
    message(FATAL_ERROR "LibRaw patch 2 (sony_arw2_load_raw) does not apply to ${_lr_arw}: update the patch or the LibRaw version (docs/legal/libraw.md)")
  endif()
  string(REPLACE "${_lr_a_old}" "${_lr_a_new}" _lr_txt "${_lr_txt}")
  string(REPLACE "${_lr_b_old}" "${_lr_b_new}" _lr_txt "${_lr_txt}")
  file(WRITE "${_lr_arw}" "${_lr_txt}")
endif()
set(_lr_fuji "${libraw_SOURCE_DIR}/src/decoders/fuji_compressed.cpp")
file(READ "${_lr_fuji}" _lr_txt)
if(NOT _lr_txt MATCHES "dapple patch 2")
  set(_lr_f_old "#pragma omp parallel for private(cur_block) shared(errcnt)\n")
  string(FIND "${_lr_txt}" "${_lr_f_old}" _lr_f_at)
  if(_lr_f_at LESS 0)
    message(FATAL_ERROR "LibRaw patch 2 (fuji_decode_loop) does not apply to ${_lr_fuji}: update the patch or the LibRaw version (docs/legal/libraw.md)")
  endif()
  string(REPLACE "${_lr_f_old}" "#pragma omp parallel for private(cur_block) shared(errcnt) schedule(dynamic, 1) // dapple patch 2: strips to whichever core is free\n" _lr_txt "${_lr_txt}")
  file(WRITE "${_lr_fuji}" "${_lr_txt}")
endif()

# Local patch 3: Sony YCC tile decompression, original snapshot pinned by file
# hash as well as archive hash. Marker makes repeated configurations idempotent.
set(_lr_ycc "${libraw_SOURCE_DIR}/src/decoders/sonycc.cpp")
file(READ "${_lr_ycc}" _lr_txt)
if(NOT _lr_txt MATCHES "dapple patch 3")
  file(SHA256 "${_lr_ycc}" _lr_ycc_sha)
  if(NOT _lr_ycc_sha STREQUAL "5e3c23ac1f04556684dd495dd19257300fdf7a348ff3ccfa6c0f07643547c41b")
    message(FATAL_ERROR "LibRaw patch 3: sonycc.cpp differs from pinned a9a14b19; review the patch (docs/legal/libraw.md)")
  endif()
  string(FIND "${_lr_txt}" "  std::vector<uint8_t> iobuffer(maxcomprlen+4u);" _lr_ycc_start)
  string(FIND "${_lr_txt}" "  for (int i = 0; i < 6; i++)" _lr_ycc_end)
  if(_lr_ycc_start LESS 0 OR _lr_ycc_end LESS _lr_ycc_start)
    message(FATAL_ERROR "LibRaw patch 3: Sony YCC tile-loop boundary changed")
  endif()
  string(SUBSTRING "${_lr_txt}" 0 ${_lr_ycc_start} _lr_ycc_prefix)
  string(SUBSTRING "${_lr_txt}" ${_lr_ycc_end} -1 _lr_ycc_suffix)
  file(READ "${PROJECT_SOURCE_DIR}/cmake/patches/libraw-sony-ycc-tiles.inc" _lr_ycc_tiles)
  set(_lr_txt "${_lr_ycc_prefix}${_lr_ycc_tiles}\n${_lr_ycc_suffix}")
  string(REPLACE "#include <algorithm>" "#include <algorithm>\n#include <atomic>\n#include <mutex>\n#include <exception>\n#include <cstdlib>\n#include <cstring>\n#ifdef LIBRAW_USE_OPENMP\n#include <omp.h>\n#endif" _lr_txt "${_lr_txt}")
  file(WRITE "${_lr_ycc}" "${_lr_txt}")
endif()

# Local patch 4: color scaling's independent pixels use LibRaw's existing
# OpenMP team/runtime settings. Preserve all four channels, zero tests,
# black-pattern indexing, float multiply -> int truncation and CLIP order.
set(_lr_scale "${libraw_SOURCE_DIR}/src/postprocessing/postprocessing_utils.cpp")
file(READ "${_lr_scale}" _lr_txt)
if(NOT _lr_txt MATCHES "dapple patch 4")
  file(SHA256 "${_lr_scale}" _lr_scale_sha)
  if(NOT _lr_scale_sha STREQUAL "f4ee00e239ceb008e03b2a79264ea0b9f1bb0083812328c9675ebc8a0905b0d0")
    message(FATAL_ERROR "LibRaw patch 4: postprocessing_utils.cpp differs from pinned a9a14b19; review the color-scaling patch")
  endif()
  string(FIND "${_lr_txt}" "void LibRaw::scale_colors_loop(float scale_mul[4])" _lr_scale_start)
  if(_lr_scale_start LESS 0)
    message(FATAL_ERROR "LibRaw patch 4: scale_colors_loop boundary changed")
  endif()
  # This function is the final body in the hash-pinned upstream file.
  string(SUBSTRING "${_lr_txt}" 0 ${_lr_scale_start} _lr_scale_prefix)
  file(READ "${PROJECT_SOURCE_DIR}/cmake/patches/libraw-scale-colors.inc" _lr_scale_body)
  file(WRITE "${_lr_scale}" "${_lr_scale_prefix}${_lr_scale_body}")
endif()

file(GLOB_RECURSE DAPPLE_LIBRAW_SOURCES CONFIGURE_DEPENDS "${libraw_SOURCE_DIR}/src/*.cpp")
# *_ph.cpp are placeholder units that are #included by other sources.
list(FILTER DAPPLE_LIBRAW_SOURCES EXCLUDE REGEX "_ph\\.cpp$")

add_library(dapple_libraw STATIC ${DAPPLE_LIBRAW_SOURCES})
target_include_directories(dapple_libraw SYSTEM PUBLIC "${libraw_SOURCE_DIR}")
target_compile_definitions(dapple_libraw PUBLIC LIBRAW_NODLL)
if(MSVC)
  target_compile_options(dapple_libraw PRIVATE /w)
else()
  target_compile_options(dapple_libraw PRIVATE -w)
endif()
if(WIN32)
  target_link_libraries(dapple_libraw PUBLIC ws2_32)
endif()

# OpenMP in LibRaw: the X-Trans demosaic (3-pass Markesteijn, the Fujifilm path: 17 s for a 40 MP frame single-threaded) and the other demosaics
# have OpenMP loops (LIBRAW_USE_OPENMP). Not available on Apple (the iOS / macOS toolchains ship no OpenMP): there the demosaic stays single
# threaded (the engine runs its own work in parallel elsewhere). Android links the NDK's libomp statically, Windows needs libomp.dll next to
# the executables (copied after the build).
option(DAPPLE_LIBRAW_OPENMP "Build LibRaw with OpenMP (parallel X-Trans / Bayer demosaic)" ON)
set(DAPPLE_LIBOMP_DIR "" CACHE PATH "Apple only: directory with include/omp.h and lib/libomp.a (scripts/ios/build-libomp.sh)")
if(DAPPLE_LIBRAW_OPENMP AND NOT APPLE AND NOT MSVC)
  include(CheckCXXCompilerFlag)
  set(CMAKE_REQUIRED_LINK_OPTIONS "-fopenmp")
  check_cxx_compiler_flag("-fopenmp" DAPPLE_HAVE_FOPENMP)
  unset(CMAKE_REQUIRED_LINK_OPTIONS)
  if(DAPPLE_HAVE_FOPENMP)
    target_compile_options(dapple_libraw PRIVATE -fopenmp)
    target_compile_definitions(dapple_libraw PRIVATE LIBRAW_USE_OPENMP LIBRAW_FORCE_OPENMP)  # libraw_types.h #undefs it on mingw otherwise
    if(ANDROID)
      target_link_libraries(dapple_libraw PUBLIC -fopenmp -static-openmp)
    elseif(WIN32)
      # the toolchains build with -static, which hides the import library libomp.dll.a: link it by path
      get_filename_component(_cc_dir "${CMAKE_CXX_COMPILER}" DIRECTORY)
      file(GLOB _omp_lib "${_cc_dir}/../x86_64-w64-mingw32/lib/libomp.dll.a")
      if(_omp_lib)
        list(GET _omp_lib 0 _omp_lib0)
        target_link_libraries(dapple_libraw PUBLIC "${_omp_lib0}")
      endif()
    else()
      target_link_libraries(dapple_libraw PUBLIC -fopenmp)
    endif()
    if(WIN32)
      file(GLOB _omp_dll "${_cc_dir}/../x86_64-w64-mingw32/bin/libomp.dll" "${_cc_dir}/../aarch64-w64-mingw32/bin/libomp.dll")
      if(_omp_dll AND CMAKE_RUNTIME_OUTPUT_DIRECTORY)
        list(GET _omp_dll 0 _omp_dll0)
        add_custom_command(TARGET dapple_libraw POST_BUILD COMMAND ${CMAKE_COMMAND} -E copy_if_different "${_omp_dll0}" "${CMAKE_RUNTIME_OUTPUT_DIRECTORY}")
      endif()
    endif()
    message(STATUS "LibRaw: OpenMP on")
  endif()
elseif(DAPPLE_LIBRAW_OPENMP AND APPLE AND DAPPLE_LIBOMP_DIR)
  # Apple: the toolchains ship no OpenMP; scripts/ios/build-libomp.sh builds LLVM's libomp.a (static, Apache-2.0 with LLVM exception, docs/legal/libomp.md)
  # per target into DAPPLE_LIBOMP_DIR (include/omp.h, lib/libomp.a). Only LibRaw uses OpenMP (Fuji strips, X-Trans / Bayer demosaic, Nikon HE, CRX).
  target_compile_options(dapple_libraw PRIVATE -Xclang -fopenmp "-I${DAPPLE_LIBOMP_DIR}/include")
  target_compile_definitions(dapple_libraw PRIVATE LIBRAW_USE_OPENMP LIBRAW_FORCE_OPENMP)
  target_link_libraries(dapple_libraw PUBLIC "${DAPPLE_LIBOMP_DIR}/lib/libomp.a")
  message(STATUS "LibRaw: OpenMP on (static libomp from ${DAPPLE_LIBOMP_DIR})")
endif()

# ---------------------------------------------------------------------------
# stb_image / stb_image_write (public domain), vendored at a pinned commit.
# ---------------------------------------------------------------------------
add_library(dapple_stb INTERFACE)
target_include_directories(dapple_stb SYSTEM INTERFACE "${PROJECT_SOURCE_DIR}/third_party/stb")

# LibRaw relies on POSIX/GNU extras (M_PI etc.) that strict -std=c++23 hides.
set_target_properties(dapple_libraw PROPERTIES CXX_EXTENSIONS ON)
target_compile_definitions(dapple_libraw PRIVATE _USE_MATH_DEFINES)

