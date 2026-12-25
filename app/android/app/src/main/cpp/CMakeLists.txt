cmake_minimum_required(VERSION 3.22)
project(lite_llama CXX C)

# Native GGUF engine (PocketPal-style): llama.cpp pinned release,
# built from source with the NDK in CI, statically linked into one
# liblite_llama.so. No Ubuntu/PRoot needed to run a model.
include(FetchContent)
FetchContent_Declare(llama_cpp
    URL https://github.com/ggml-org/llama.cpp/archive/refs/tags/b13710.tar.gz
    URL_HASH SHA256=e2d99214ae8c58cb5ff5f10325a5787d4bb314bc7a29ffa0eaba278af838388e
)
set(BUILD_SHARED_LIBS OFF CACHE BOOL "" FORCE)
set(GGML_NATIVE OFF CACHE BOOL "" FORCE)
set(GGML_OPENMP OFF CACHE BOOL "" FORCE)
set(GGML_BACKEND_DL OFF CACHE BOOL "" FORCE)
set(GGML_CCACHE OFF CACHE BOOL "" FORCE)
set(LLAMA_BUILD_COMMON OFF CACHE BOOL "" FORCE)
set(LLAMA_BUILD_TESTS OFF CACHE BOOL "" FORCE)
set(LLAMA_BUILD_EXAMPLES OFF CACHE BOOL "" FORCE)
set(LLAMA_BUILD_TOOLS OFF CACHE BOOL "" FORCE)
set(LLAMA_BUILD_SERVER OFF CACHE BOOL "" FORCE)
set(LLAMA_CURL OFF CACHE BOOL "" FORCE)
FetchContent_MakeAvailable(llama_cpp)

add_library(lite_llama SHARED lite_llama.cpp)
target_compile_features(lite_llama PRIVATE cxx_std_17)
target_link_libraries(lite_llama PRIVATE llama ggml android log)
# 16 KB page-size devices (Android 15+): align LOAD segments.
target_link_options(lite_llama PRIVATE "-Wl,-z,max-page-size=16384")
