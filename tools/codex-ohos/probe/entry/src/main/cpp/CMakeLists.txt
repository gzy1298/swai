cmake_minimum_required(VERSION 3.16)
project(swaiprobe)
add_library(swaiprobe SHARED probe.cpp)
target_link_libraries(swaiprobe PUBLIC libace_napi.z.so)
