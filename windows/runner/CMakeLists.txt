cmake_minimum_required(VERSION 3.14)
project(runner LANGUAGES CXX)

# Define the application target. To change its name, change BINARY_NAME in the
# top-level CMakeLists.txt, not the value here, or `flutter run` will no longer
# work.
#
# Any new source files that you add to the application should be added here.
add_executable(${BINARY_NAME} WIN32
  "flutter_window.cpp"
  "input_controller.cpp"
  "vdd_installer.cpp"
  "screen_capture.cpp"
  "proxy_window.cpp"
  "video_codec.cpp"
  "hw_encoder.cpp"
  "video_bench.cpp"
  "wgc_capture.cpp"
  "main.cpp"
  "utils.cpp"
  "win32_window.cpp"
  "${FLUTTER_MANAGED_DIR}/generated_plugin_registrant.cc"
  "Runner.rc"
  "runner.exe.manifest"
)

# Apply the standard set of build settings. This can be removed for applications
# that need different build settings.
apply_standard_settings(${BINARY_NAME})
# C++/WinRT (Windows.Graphics.Capture) needs C++20 coroutines.
target_compile_features(${BINARY_NAME} PRIVATE cxx_std_20)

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
target_link_libraries(${BINARY_NAME} PRIVATE "dwmapi.lib" "Shcore.lib" "setupapi.lib" "newdev.lib" "windowscodecs.lib" "mfplat.lib" "mfuuid.lib" "wmcodecdspuuid.lib" "d3d11.lib" "dxgi.lib" "windowsapp.lib" "winmm.lib" "strmiids.lib")
target_include_directories(${BINARY_NAME} PRIVATE "${CMAKE_SOURCE_DIR}")

# Run the Flutter tool portions of the build. This must not be removed.
add_dependencies(${BINARY_NAME} flutter_assemble)

# OmniDrop's elevated input helper (input_helper.cpp): a small program of
# its own, without Flutter, copied by its installer to an admin-only folder.
add_executable(omnidrop_input WIN32 "input_helper.cpp")
apply_standard_settings(omnidrop_input)
target_compile_definitions(omnidrop_input PRIVATE "NOMINMAX" "UNICODE" "_UNICODE")
target_link_libraries(omnidrop_input PRIVATE "advapi32.lib" "user32.lib")

# "Lås upp med telefonen": a Windows sign-in tile (credential provider),
# copied to an admin-only folder and registered by its installer.
add_library(omnidrop_unlock SHARED "unlock_provider.cpp" "unlock_crypto.cpp"
  "unlock_provider.def")
apply_standard_settings(omnidrop_unlock)
target_compile_definitions(omnidrop_unlock PRIVATE "NOMINMAX" "UNICODE" "_UNICODE")
target_link_libraries(omnidrop_unlock PRIVATE "ws2_32.lib" "secur32.lib"
  "bcrypt.lib" "crypt32.lib" "shlwapi.lib" "ole32.lib")
