cmake_minimum_required(VERSION 3.16)
project(swaiprobe)
add_library(swaiprobe SHARED probe.cpp)
target_link_libraries(swaiprobe PUBLIC libace_napi.z.so)

# Use the original Swai Node host with the milestone 1 browser adapter.
add_library(swaidsh SHARED dsh_browser.cpp dsh_host.cpp)
target_compile_definitions(swaidsh PRIVATE SWAI_DUAL_HOST=1)
target_link_libraries(swaidsh PUBLIC libace_napi.z.so libhilog_ndk.z.so)
set(SWAI_UI_ONLY ON)
add_subdirectory(swai-hdc)
