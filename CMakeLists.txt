cmake_minimum_required(VERSION 3.18)
project(thornbots_startup LANGUAGES NONE)
find_program(CARGO cargo REQUIRED)
set(crate ${CMAKE_CURRENT_SOURCE_DIR}/rust)
set(target ${CMAKE_BINARY_DIR}/cargo)
set(cargo_arguments --locked --offline --release
  --manifest-path ${crate}/Cargo.toml --target-dir ${target})
add_custom_target(helpers ALL
  COMMAND ${CARGO} build ${cargo_arguments} --bins
  WORKING_DIRECTORY ${crate} USES_TERMINAL VERBATIM)
include(CTest)
if(BUILD_TESTING)
  find_package(Python3 REQUIRED COMPONENTS Interpreter)
  add_test(NAME workspace_setup COMMAND ${Python3_EXECUTABLE}
    ${CMAKE_CURRENT_SOURCE_DIR}/tests/test_workspace_setup.py ${CMAKE_CURRENT_SOURCE_DIR})
  set_tests_properties(workspace_setup PROPERTIES TIMEOUT 10)
  add_test(NAME log_pruning COMMAND ${Python3_EXECUTABLE}
    ${CMAKE_CURRENT_SOURCE_DIR}/tests/test_log_pruning.py ${CMAKE_CURRENT_SOURCE_DIR})
  set_tests_properties(log_pruning PROPERTIES TIMEOUT 10)
  add_test(NAME eduroam COMMAND ${Python3_EXECUTABLE}
    ${CMAKE_CURRENT_SOURCE_DIR}/tests/test_eduroam.py ${CMAKE_CURRENT_SOURCE_DIR})
  set_tests_properties(eduroam PROPERTIES TIMEOUT 30)
  add_test(NAME mmm_wiring COMMAND ${Python3_EXECUTABLE}
    ${CMAKE_CURRENT_SOURCE_DIR}/tests/test_mmm_wiring.py ${CMAKE_CURRENT_SOURCE_DIR})
  set_tests_properties(mmm_wiring PROPERTIES TIMEOUT 30)
  add_test(NAME dds_foxglove_env COMMAND ${Python3_EXECUTABLE}
    ${CMAKE_CURRENT_SOURCE_DIR}/tests/test_dds_foxglove_env.py)
  set_tests_properties(dds_foxglove_env PROPERTIES TIMEOUT 30)
  add_test(NAME bag_topics COMMAND ${Python3_EXECUTABLE}
    ${CMAKE_CURRENT_SOURCE_DIR}/tests/test_bag_topics.py ${CMAKE_CURRENT_SOURCE_DIR})
  set_tests_properties(bag_topics PROPERTIES TIMEOUT 10)
  add_test(NAME camera_power_cycle COMMAND ${Python3_EXECUTABLE}
    ${CMAKE_CURRENT_SOURCE_DIR}/tests/test_camera_power_cycle.py ${CMAKE_CURRENT_SOURCE_DIR})
  set_tests_properties(camera_power_cycle PROPERTIES TIMEOUT 30)
  add_test(NAME start_script COMMAND ${Python3_EXECUTABLE}
    ${CMAKE_CURRENT_SOURCE_DIR}/tests/test_start_script.py ${CMAKE_CURRENT_SOURCE_DIR}
    ${target}/release/model-size)
  set_tests_properties(start_script PROPERTIES TIMEOUT 60)
  add_test(NAME engine_plan COMMAND ${Python3_EXECUTABLE}
    ${CMAKE_CURRENT_SOURCE_DIR}/tests/test_engine_plan.py ${CMAKE_CURRENT_SOURCE_DIR})
  set_tests_properties(engine_plan PROPERTIES TIMEOUT 120)
  # Also builds the fake CUDA runtime, an example.
  add_custom_target(helper_tests ALL
    COMMAND ${CARGO} test ${cargo_arguments} --no-run
    WORKING_DIRECTORY ${crate} USES_TERMINAL VERBATIM)
  add_dependencies(helper_tests helpers)
  add_test(NAME rust_units COMMAND ${CARGO} test ${cargo_arguments} --lib --bins
    WORKING_DIRECTORY ${crate})
  foreach(name IN ITEMS match_wifi_off mmm_poweroff log_stamp)
    add_test(NAME ${name} COMMAND ${CARGO} test ${cargo_arguments} --test ${name}
      WORKING_DIRECTORY ${crate})
  endforeach()
  # cargo's lock makes parallel runs wait for each other.
  set_tests_properties(rust_units match_wifi_off mmm_poweroff log_stamp PROPERTIES TIMEOUT 60)
  foreach(stage IN ITEMS 0 1 2 3 4)
    add_test(NAME cuda_probe_${stage}
      COMMAND ${CMAKE_COMMAND}
        "-DPROBE=${target}/release/cuda-probe"
        "-DLIBRARY_DIR=${target}/release/examples"
        "-DSTAGE=${stage}"
        -P ${CMAKE_CURRENT_SOURCE_DIR}/tests/check_cuda_probe.cmake)
  endforeach()
  add_test(NAME install_helpers COMMAND ${Python3_EXECUTABLE}
    ${CMAKE_CURRENT_SOURCE_DIR}/tests/test_install_helpers.py ${CMAKE_CURRENT_SOURCE_DIR})
  set_tests_properties(install_helpers PROPERTIES TIMEOUT 30)
endif()
