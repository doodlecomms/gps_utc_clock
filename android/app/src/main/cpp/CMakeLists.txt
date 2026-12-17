cmake_minimum_required(VERSION 3.22.1)
project(gps_utc_clock_rig C)

# Hamlib rig control for WWV sync. libhamlib.so (LGPL-2.1-or-later) is built
# by https://github.com/doodlecomms/hamlib-android and kept in jniLibs; an ABI
# without it simply has no rig control.
set(HAMLIB_SO ${CMAKE_CURRENT_SOURCE_DIR}/../jniLibs/${ANDROID_ABI}/libhamlib.so)
if (EXISTS ${HAMLIB_SO})
    find_library(log-lib log)
    add_library(hamlib SHARED IMPORTED)
    set_target_properties(hamlib PROPERTIES IMPORTED_LOCATION ${HAMLIB_SO})
    add_library(rig-hamlib SHARED rig-hamlib.c)
    target_include_directories(rig-hamlib PRIVATE hamlib/include)
    target_link_libraries(rig-hamlib hamlib ${log-lib})
endif ()
