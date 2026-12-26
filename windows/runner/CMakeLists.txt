cmake_minimum_required(VERSION 3.14)
project(runner LANGUAGES CXX)

# Define the application target. To change its name, change BINARY_NAME in the
# top-level CMakeLists.txt, not the value here, or `flutter run` will no longer
# work.
#
# Any new source files that you add to the application should be added here.
add_executable(${BINARY_NAME} WIN32
  "flutter_window.cpp"
  "h264_encoder.cpp"
  "main.cpp"
  "ppt_viewer_plugin.cpp"
  "rtmp_publisher.cpp"
  "screen_capture_plugin.cpp"
  "utils.cpp"
  "win32_window.cpp"
  "${FLUTTER_MANAGED_DIR}/generated_plugin_registrant.cc"
  "Runner.rc"
  "runner.exe.manifest"
)

# Apply the standard set of build settings. This can be removed for applications
# that need different build settings.
apply_standard_settings(${BINARY_NAME})

# Add preprocessor definitions for the build version.
target_compile_definitions(${BINARY_NAME} PRIVATE "FLUTTER_VERSION=\"${FLUTTER_VERSION}\"")
target_compile_definitions(${BINARY_NAME} PRIVATE "FLUTTER_VERSION_MAJOR=${FLUTTER_VERSION_MAJOR}")
target_compile_definitions(${BINARY_NAME} PRIVATE "FLUTTER_VERSION_MINOR=${FLUTTER_VERSION_MINOR}")
target_compile_definitions(${BINARY_NAME} PRIVATE "FLUTTER_VERSION_PATCH=${FLUTTER_VERSION_PATCH}")
target_compile_definitions(${BINARY_NAME} PRIVATE "FLUTTER_VERSION_BUILD=${FLUTTER_VERSION_BUILD}")

# Disable Windows macros that collide with C++ standard library functions.
target_compile_definitions(${BINARY_NAME} PRIVATE "NOMINMAX")

# Add dependency libraries and include directories. Add any application-specific
# dependencies here.
target_link_libraries(${BINARY_NAME} PRIVATE flutter flutter_wrapper_app)
target_link_libraries(${BINARY_NAME} PRIVATE flutter_wrapper_plugin)
target_link_libraries(${BINARY_NAME} PRIVATE "dwmapi.lib")
# 桌面采集：GDI 抓屏 + GDI+ JPEG 预览 + Media Foundation H.264 + RTMP(Winsock)。
target_link_libraries(${BINARY_NAME} PRIVATE
  "gdiplus.lib"
  "mf.lib"
  "mfplat.lib"
  "mfuuid.lib"
  "ole32.lib"
  "oleaut32.lib"
  "strmiids.lib"
  "wmcodecdspuuid.lib"
  "ws2_32.lib"
)
target_include_directories(${BINARY_NAME} PRIVATE "${CMAKE_SOURCE_DIR}")

# Run the Flutter tool portions of the build. This must not be removed.
add_dependencies(${BINARY_NAME} flutter_assemble)

# Bundle the Microsoft Visual C++ runtime with the Windows application.
# Some release DLLs (for example libmpv/libwebrtc/native plugins) depend on
# the VC runtime and cannot be started on machines that do not install it.
set(_vc_runtime_names
  concrt140.dll
  msvcp140.dll
  msvcp140_1.dll
  msvcp140_2.dll
  msvcp140_atomic_wait.dll
  msvcp140_codecvt_ids.dll
  vcruntime140.dll
  vcruntime140_1.dll
  vcruntime140_threads.dll
)

file(GLOB_RECURSE _vc_runtime_matches
  "C:/Program Files/Microsoft Visual Studio/*/*/VC/Redist/MSVC/*/x64/Microsoft.VC*.CRT/*.dll"
)
foreach(_runtime_name IN LISTS _vc_runtime_names)
  unset(_runtime_match)
  foreach(_candidate IN LISTS _vc_runtime_matches)
    get_filename_component(_candidate_name "${_candidate}" NAME)
    if(_candidate_name STREQUAL _runtime_name)
      set(_runtime_match "${_candidate}")
    endif()
  endforeach()
  if(_runtime_match)
    add_custom_command(TARGET ${BINARY_NAME} POST_BUILD
      COMMAND "${CMAKE_COMMAND}" -E copy_if_different
      "${_runtime_match}"
      "$<TARGET_FILE_DIR:${BINARY_NAME}>/${_runtime_name}"
    )
  endif()
endforeach()

file(GLOB_RECURSE _vc_redist_installers
  "C:/Program Files/Microsoft Visual Studio/*/*/VC/Redist/MSVC/*/vc_redist.x64.exe"
)
if(_vc_redist_installers)
  list(GET _vc_redist_installers 0 _vc_redist_installer)
  add_custom_command(TARGET ${BINARY_NAME} POST_BUILD
    COMMAND "${CMAKE_COMMAND}" -E copy_if_different
    "${_vc_redist_installer}"
    "$<TARGET_FILE_DIR:${BINARY_NAME}>/VC_redist.x64.exe"
  )
endif()
