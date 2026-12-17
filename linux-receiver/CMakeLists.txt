cmake_minimum_required(VERSION 3.18)
project(lancam-receiver VERSION 1.0.0 LANGUAGES CXX)

set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
set(CMAKE_CXX_EXTENSIONS OFF)

find_package(PkgConfig REQUIRED)
find_package(Threads REQUIRED)

pkg_check_modules(AVCODEC REQUIRED IMPORTED_TARGET libavcodec)
pkg_check_modules(AVUTIL REQUIRED IMPORTED_TARGET libavutil)
pkg_check_modules(SWSCALE REQUIRED IMPORTED_TARGET libswscale)
pkg_check_modules(SWRESAMPLE REQUIRED IMPORTED_TARGET libswresample)
pkg_check_modules(PULSE_SIMPLE REQUIRED IMPORTED_TARGET libpulse-simple)

add_executable(lancam-receiver
    src/main.cpp
    src/v4l2_output.cpp
    src/video_decoder.cpp
    src/audio_output.cpp
)

target_include_directories(lancam-receiver PRIVATE src)

target_compile_options(lancam-receiver PRIVATE
    -O3
    -Wall
    -Wextra
    -Wno-unused-parameter
)

target_link_libraries(lancam-receiver PRIVATE
    PkgConfig::AVCODEC
    PkgConfig::AVUTIL
    PkgConfig::SWSCALE
    PkgConfig::SWRESAMPLE
    PkgConfig::PULSE_SIMPLE
    Threads::Threads
)

install(TARGETS lancam-receiver RUNTIME DESTINATION bin)
