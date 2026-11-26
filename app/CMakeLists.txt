# SPDX-License-Identifier: Apache-2.0

cmake_minimum_required(VERSION 3.20.0)

# Capture Git commit hash before find_package
execute_process(
  COMMAND git rev-parse --short HEAD
  WORKING_DIRECTORY ${CMAKE_CURRENT_SOURCE_DIR}
  OUTPUT_VARIABLE GIT_COMMIT_HASH
  OUTPUT_STRIP_TRAILING_WHITESPACE
  ERROR_QUIET
)
if(NOT GIT_COMMIT_HASH)
  set(GIT_COMMIT_HASH "unknown")
else()
  execute_process(
    COMMAND git diff --quiet --ignore-submodules HEAD
    RESULT_VARIABLE GIT_DIRTY
  )
  if(GIT_DIRTY EQUAL 1)
    set(GIT_COMMIT_HASH "${GIT_COMMIT_HASH}-dirty")
  endif()
endif()

find_package(Zephyr REQUIRED HINTS $ENV{ZEPHYR_BASE})
project(hello_c6)

add_compile_definitions(BUILD_COMMIT="${GIT_COMMIT_HASH}")

target_sources(app PRIVATE src/main.c)
