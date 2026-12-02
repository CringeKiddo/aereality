cmake_minimum_required(VERSION 3.10)
project(vulkan_processor)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)

# Optimization flags for high-throughput 60 FPS mobile grading
set(CMAKE_CXX_FLAGS "${CMAKE_CXX_FLAGS} -O3 -ffast-math -flto")

# Enable OpenMP for parallel CPU fallback grading
find_package(OpenMP REQUIRED)
set(CMAKE_C_FLAGS "${CMAKE_C_FLAGS} ${OpenMP_C_FLAGS}")
set(CMAKE_CXX_FLAGS "${CMAKE_CXX_FLAGS} ${OpenMP_CXX_FLAGS}")

# Find Android Vulkan Native Library
find_package(Vulkan REQUIRED)

include_directories(${CMAKE_CURRENT_SOURCE_DIR})
include_directories(${Vulkan_INCLUDE_DIRS})

set(SOURCES
    vulkan_processor.cpp
)

add_library(vulkan_processor SHARED
    ${SOURCES}
)

target_link_libraries(vulkan_processor
    ${Vulkan_LIBRARIES}
    ${CMAKE_DL_LIBS}
    OpenMP::OpenMP_CXX
    android
    log
    m
)

# =============================================================================
# NeuFlow runner: libneuflow_runner.so (ONNX Runtime wrapper for the Motion S optical flow)
#
# A SEPARATE library on purpose: libvulkan_processor.so (boot-critical) never links onnxruntime. Dart opens this one lazily, the first time Motion S needs a flow field.
# Headers + libonnxruntime.so come from the official onnxruntime-android AAR, unpacked into native/third_party/onnxruntime/ (CI does it, see build-apk.yml;
# to build locally: download onnxruntime-android-<ver>.aar from Maven Central, unzip it there, so that headers/ and jni/<abi>/libonnxruntime.so exist).
# Gradle (android/app/build.gradle) packages the SAME libonnxruntime.so into the APK through the AAR dependency.
# Without the unpacked AAR this target is skipped with a warning: the app still builds, Motion S then reports that the flow engine is missing.
# =============================================================================
set(ORT_ROOT ${CMAKE_CURRENT_SOURCE_DIR}/third_party/onnxruntime)
set(ORT_INC "")
set(ORT_LIB "")
foreach(cand ${ORT_ROOT}/headers ${ORT_ROOT}/prefab/modules/onnxruntime/include)
    if(EXISTS ${cand}/onnxruntime_cxx_api.h AND ORT_INC STREQUAL "")
        set(ORT_INC ${cand})
    endif()
endforeach()
foreach(cand ${ORT_ROOT}/jni/${ANDROID_ABI}/libonnxruntime.so ${ORT_ROOT}/prefab/modules/onnxruntime/libs/android.${ANDROID_ABI}/libonnxruntime.so)
    if(EXISTS ${cand} AND ORT_LIB STREQUAL "")
        set(ORT_LIB ${cand})
    endif()
endforeach()

if(NOT ORT_INC STREQUAL "" AND NOT ORT_LIB STREQUAL "")
    add_library(onnxruntime SHARED IMPORTED)
    set_target_properties(onnxruntime PROPERTIES IMPORTED_LOCATION ${ORT_LIB})
    add_library(neuflow_runner SHARED neuflow_runner.cpp)
    target_include_directories(neuflow_runner PRIVATE ${ORT_INC})
    # -ffast-math (set above for the whole project) lets the compiler assume no NaN / Inf; the flow code checks NaN by bit pattern, but keep the rest of this
    # library on strict float rules anyway: it is not a hot loop.
    target_compile_options(neuflow_runner PRIVATE -fno-fast-math)
    target_link_libraries(neuflow_runner onnxruntime log m)
else()
    message(WARNING "NeuFlow: onnxruntime-android AAR not unpacked in ${ORT_ROOT} - libneuflow_runner.so is NOT built (Motion S will have no optical flow).")
endif()
