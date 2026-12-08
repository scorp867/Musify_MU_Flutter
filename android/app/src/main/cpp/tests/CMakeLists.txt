cmake_minimum_required(VERSION 3.22.1)
project(musify_audio_host_tests LANGUAGES C CXX)

include(FetchContent)

set(INSTALL_DOCS OFF CACHE BOOL "" FORCE)
set(INSTALL_PKG_CONFIG_MODULE OFF CACHE BOOL "" FORCE)
set(INSTALL_CMAKE_PACKAGE_MODULE OFF CACHE BOOL "" FORCE)
set(BUILD_TESTING OFF CACHE BOOL "" FORCE)

FetchContent_Declare(
    ogg
    URL https://github.com/xiph/ogg/releases/download/v1.3.5/libogg-1.3.5.tar.xz
)
FetchContent_MakeAvailable(ogg)

set(OGG_INCLUDE_DIR "${ogg_SOURCE_DIR}/include" CACHE PATH "" FORCE)
set(OGG_LIBRARY ogg CACHE STRING "" FORCE)
set(OGG_FOUND TRUE CACHE BOOL "" FORCE)

FetchContent_Declare(
    vorbis
    URL https://github.com/xiph/vorbis/releases/download/v1.3.7/libvorbis-1.3.7.tar.xz
)
FetchContent_MakeAvailable(vorbis)

foreach(_tp IN ITEMS ogg vorbis vorbisenc vorbisfile)
    if(TARGET ${_tp})
        get_target_property(_aliased ${_tp} ALIASED_TARGET)
        get_target_property(_type ${_tp} TYPE)
        if(NOT _aliased AND NOT "${_type}" STREQUAL "INTERFACE_LIBRARY")
            target_compile_options(${_tp} PRIVATE -Wno-error)
        endif()
    endif()
endforeach()

set(CPP_ROOT "${CMAKE_CURRENT_SOURCE_DIR}/..")
set(REPO_ROOT "${CMAKE_CURRENT_SOURCE_DIR}/../../../../../..")

add_executable(audio_engine_host_tests
    audio_engine_host_tests.cpp
    ${CPP_ROOT}/DataSource.cpp
    ${CPP_ROOT}/OggVorbisDecoder.cpp
    ${CPP_ROOT}/AudioResampler.cpp
    ${CPP_ROOT}/SonicTimeStretcher.cpp
    ${CPP_ROOT}/NativeDecoder.cpp
)

target_include_directories(audio_engine_host_tests PRIVATE
    ${CPP_ROOT}
)

target_compile_definitions(audio_engine_host_tests PRIVATE
    MUSIFY_AUDIO_HOST_TEST=1
    MUSIFY_REPO_ROOT="${REPO_ROOT}"
)

set_target_properties(audio_engine_host_tests PROPERTIES
    CXX_STANDARD 20
    CXX_STANDARD_REQUIRED ON
    CXX_EXTENSIONS OFF
)

target_compile_options(audio_engine_host_tests PRIVATE
    $<$<COMPILE_LANGUAGE:CXX>:-O2;-g;-Wall;-Wextra;-Werror;-fno-exceptions;-fvisibility=hidden>
)

target_link_libraries(audio_engine_host_tests PRIVATE
    vorbis
    ogg
    pthread
)
