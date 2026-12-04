# Injected at project(LIBWEBM) by build-hip.ps1 through CMAKE_PROJECT_LIBWEBM_INCLUDE.
# sd.cpp with GGML_BACKEND_DL leaves BUILD_SHARED_LIBS on, so libwebm becomes webm.dll. libwebm exports its
# symbols only for MSVC (CMAKE_WINDOWS_EXPORT_ALL_SYMBOLS): built with the ROCm clang++ the DLL exports nothing
# and stable-diffusion.dll fails to link. A static libwebm needs no exports.
set(BUILD_SHARED_LIBS OFF)
