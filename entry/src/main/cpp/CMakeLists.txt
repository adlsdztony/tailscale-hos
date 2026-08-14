cmake_minimum_required(VERSION 3.5.0)
project(hos_tailscale)

add_library(hos_tailscale SHARED napi_init.cpp)
target_link_libraries(hos_tailscale PUBLIC
    libace_napi.z.so
    libhilog_ndk.z.so
    libnet_connection.so
    libdl.so
)
