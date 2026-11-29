cmake_minimum_required(VERSION 3.20)
project(DappleParamsSchema LANGUAGES CXX)

# A host-only build of the actual schema implementation, without decoder/GPU dependencies.
# This is the same compilation unit used by dapple_core, without a copied field table.
get_filename_component(DAPPLE_ROOT "${CMAKE_CURRENT_SOURCE_DIR}/../.." ABSOLUTE)
add_executable(dapple_params_schema_dump
  "${DAPPLE_ROOT}/tests/params_schema_dump.cpp"
  "${DAPPLE_ROOT}/core/src/params/edit_params_schema.cpp")
target_include_directories(dapple_params_schema_dump PRIVATE "${DAPPLE_ROOT}/core/include")
target_compile_features(dapple_params_schema_dump PRIVATE cxx_std_23)
if(MSVC)
  target_compile_options(dapple_params_schema_dump PRIVATE /utf-8)
endif()

set(DAPPLE_PARAMS_SCHEMA_OUTPUT "${DAPPLE_ROOT}/app/.dart_tool/dapple/params-schema.json"
    CACHE FILEPATH "Generated native schema consumed by ordinary flutter test")
# Always execute after building, so a successful invocation means current native output.
add_custom_target(params_schema ALL
  COMMAND "${CMAKE_COMMAND}" "-DDUMPER=$<TARGET_FILE:dapple_params_schema_dump>"
    "-DOUTPUT=${DAPPLE_PARAMS_SCHEMA_OUTPUT}" -P "${CMAKE_CURRENT_SOURCE_DIR}/dump.cmake"
  DEPENDS dapple_params_schema_dump
  BYPRODUCTS "${DAPPLE_PARAMS_SCHEMA_OUTPUT}"
  VERBATIM)
