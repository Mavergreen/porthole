# Porthole -- native Cocoa Xpra viewer. A component of the top-level
# mavericks-1password project (which owns project(), the mavericks-shipyard
# setup, and enable_testing()). Configure/build from the repo root.

find_library(COCOA_LIBRARY Cocoa REQUIRED)
find_library(QUARTZ_LIBRARY Quartz REQUIRED)
find_library(CORETEXT_LIBRARY CoreText REQUIRED)
find_library(CORESERVICES_LIBRARY CoreServices REQUIRED)
find_library(FOUNDATION_LIBRARY Foundation REQUIRED)
find_library(IOKIT_LIBRARY IOKit REQUIRED)
find_library(APPLICATIONSERVICES_LIBRARY ApplicationServices REQUIRED)
# Carbon: RegisterEventHotKey for the global Quick Access hotkey (Cmd-Shift-Space).
find_library(CARBON_LIBRARY Carbon REQUIRED)
# AudioToolbox: decode + play forwarded app audio (AudioFileStream + AudioQueue).
find_library(AUDIOTOOLBOX_LIBRARY AudioToolbox REQUIRED)
find_library(COREAUDIO_LIBRARY CoreAudio REQUIRED)
find_library(AVFOUNDATION_LIBRARY AVFoundation REQUIRED)
find_library(COREMEDIA_LIBRARY CoreMedia REQUIRED)
find_library(COREVIDEO_LIBRARY CoreVideo REQUIRED)
# QuartzCore + IOSurface: the GPU-composited pixel path (CALayer + IOSurface backing).
find_library(QUARTZCORE_LIBRARY QuartzCore REQUIRED)
find_library(IOSURFACE_LIBRARY IOSurface REQUIRED)

# Recaulk (components/recaulk/version), installed separately: its RecaulkAccessibilityElement is the
# stand-in for 10.10's NSAccessibilityElement that the viewer's accessibility elements subclass. The
# stand-in dylib ships in Porthole.app's Contents/Frameworks (copied below) and in every materialized
# app's (bin/porthole). No +load in its subclasses: nothing may realize the shim before its constructor.
set(RECAULK_ROOT "/usr/local/mavergreen/recaulk" CACHE PATH "Installed Recaulk (components/recaulk/version)")
set(RECAULK_APPKIT_STANDIN "${RECAULK_ROOT}/lib/stand-in/libRecaulkAppKit.dylib")
# A target that compiles the accessibility elements: Recaulk's header, and its stand-in dylib.
function(porthole_use_recaulk_standin target)
  # After every other include directory: clang22's driver config already puts its own Recaulk's
  # headers (wrappers of the SDK's) first, and mixing in a second set breaks the SDK's. Only what
  # that one lacks, <recaulk/accessibility-element.h>, comes from here.
  target_compile_options(${target} PRIVATE "SHELL:-idirafter \"${RECAULK_ROOT}/include/recaulk\"")
  target_link_libraries(${target} PRIVATE "${RECAULK_APPKIT_STANDIN}")
  # A test finds the stand-in where Recaulk installed it, through CMake's build-tree rpath; an app
  # finds the copy beside its executable, and only there.
  get_target_property(_bundle ${target} MACOSX_BUNDLE)
  if(_bundle)
    # 10.9's dyld expands @executable_path in an rpath only when a slash follows it.
    set_target_properties(${target} PROPERTIES
      BUILD_WITH_INSTALL_RPATH ON INSTALL_RPATH "@executable_path/../Frameworks")
    add_custom_command(TARGET ${target} POST_BUILD
      COMMAND ${CMAKE_COMMAND} -E make_directory "$<TARGET_BUNDLE_CONTENT_DIR:${target}>/Frameworks"
      COMMAND ${CMAKE_COMMAND} -E copy "${RECAULK_APPKIT_STANDIN}" "$<TARGET_BUNDLE_CONTENT_DIR:${target}>/Frameworks/"
      VERBATIM)
  endif()
endfunction()

# Xpra backend + protocol core, shared by the app, the headless probe, and any
# tool that speaks the remote_display interface.
set(RDS_XPRA_SOURCES
  src/PortholeFileDialogRequest.m
  src/PortholeProtocol.m
  src/PortholeTransport.m
  src/PortholeClient.m
  src/PortholeWindowTitles.m
  src/PortholeURLQueue.m
  src/PortholeMenubarArt.m
  src/PortholeUpdateItem.m)

# --- app identity ---
# This repo is a Mac-like app-specific-viewer GENERATOR: the Porthole engine is
# app-agnostic and the name/icon are per-app parameters, defaulting to 1Password
# (this repo's reference instance).
set(PORTHOLE_APP_NAME "1Password" CACHE STRING "Display name for the generated viewer app")
set(PORTHOLE_APP_SLUG "1password" CACHE STRING "App identity slug: bundle-id suffix + per-app behavior key (never the display name)")

# App icon: a FORCED explicit decision, wired below via shipyard's
# mavericks_require_icon (after the target exists). There is NO engine default -- a
# product DECLARES its icon source (container + glob; the PNG is pulled from the running
# container at configure time and never committed), or opts into a generic icon
# (-DMAVERICKS_ALLOW_GENERIC_ICON=ON). No silent 1Password / iconless fallback: an
# undeclared or unresolved icon is a hard FATAL_ERROR.
set(_porthole_icns "${CMAKE_CURRENT_BINARY_DIR}/AppIcon.icns")
set(PORTHOLE_ICON_CONTAINER "" CACHE STRING "Container to extract the app icon from (per-app; required unless generic)")
set(PORTHOLE_ICON_GLOB "" CACHE STRING "Glob (in the container) for the app icon PNG (per-app)")
if(PORTHOLE_ICON_CONTAINER AND PORTHOLE_ICON_GLOB)
  execute_process(
    COMMAND sh "${CMAKE_CURRENT_SOURCE_DIR}/cmake/extract-app-icns.sh"
            "${PORTHOLE_ICON_CONTAINER}" "${PORTHOLE_ICON_GLOB}" "${_porthole_icns}"
    RESULT_VARIABLE _porthole_icon_rc OUTPUT_QUIET ERROR_QUIET)
endif()

# The words a check's snapshots may hold (base/porthole_a11y_vocabulary.json, the one list the
# service and the check read too), compiled into the viewer: its own snapshot says "other" for any
# name outside it. Configured again whenever the list changes.
set(PORTHOLE_A11Y_VOCABULARY "${CMAKE_CURRENT_SOURCE_DIR}/../base/porthole_a11y_vocabulary.json")
set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS "${PORTHOLE_A11Y_VOCABULARY}")
file(READ "${PORTHOLE_A11Y_VOCABULARY}" _porthole_vocabulary_hex HEX)
string(REGEX REPLACE "([0-9a-f][0-9a-f])" "0x\\1," _porthole_vocabulary_bytes "${_porthole_vocabulary_hex}")
file(WRITE "${CMAKE_CURRENT_BINARY_DIR}/generated/PortholeAccessibilityVocabulary.h.new"
  "// Generated from base/porthole_a11y_vocabulary.json by viewer/CMakeLists.txt.\n"
  "static const unsigned char PortholeAccessibilityVocabularyJSON[] = {${_porthole_vocabulary_bytes}};\n")
configure_file("${CMAKE_CURRENT_BINARY_DIR}/generated/PortholeAccessibilityVocabulary.h.new"
  "${CMAKE_CURRENT_BINARY_DIR}/generated/PortholeAccessibilityVocabulary.h" COPYONLY)
include_directories("${CMAKE_CURRENT_BINARY_DIR}/generated")

# --- app bundle (the native Cocoa shell) ---
set(PORTHOLE_SCREEN_STATE_SOURCES src/PortholeHostScreenState.m src/PortholeScreenStateDelivery.m src/PortholeScreenSleepGate.m)
set(PORTHOLE_ACCESSIBILITY_SOURCES
  src/PortholeAccessibilityClient.m
  src/PortholeAccessibilityElement.m
  src/PortholeAccessibilityGeometry.m
  src/PortholeAccessibilityMirror.m
  src/PortholeAccessibilityReduction.m
  src/PortholeAccessibilitySnapshot.m)
set(PORTHOLE_VIEWER_SOURCES
  ${PORTHOLE_ACCESSIBILITY_SOURCES}
  src/PortholeFileDialogs.m
  src/PortholeFileDialogPanel.m
  src/PortholeNativeUIRequest.m
  src/PortholeNativeUIPresenter.m
  src/PortholePrintSetup.m
  src/PortholeFontDirectory.m
  src/PortholeReplyRecovery.m
  src/PortholeNotificationNavigation.m
  src/PortholeNotifications.m
  src/PortholeWindow.m
  src/PortholeKeyboard.m
  src/PortholeGlobalHotkeys.m
  src/PortholeHotkeyRun.m
  src/PortholeTrayMenuSpec.m
  src/PortholeBadgeMonitor.m
  src/PortholeAudioPlayer.m
  src/PortholeDeviceInventory.m
  src/PortholeDeviceSession.m
  src/PortholeCameraCapture.m
  src/PortholePCMStream.m
  src/PortholeBlit.m
  src/PortholeLayerPresenter.m
  src/PortholeBgSample.m
  src/PortholeMenuModel.m
  src/PortholeStaticMenuProducer.m
  src/PortholeRemoteMenuProducer.m
  src/PortholeMenuController.m
  src/PortholeTrayArt.m
  src/PortholeLaunchSession.m
  src/PortholeLaunchArgs.m
  src/PortholeLaunchWindow.m
  src/PortholeLaunchFeedback.m
  ${RDS_XPRA_SOURCES}
  ${PORTHOLE_SCREEN_STATE_SOURCES})
add_executable(Porthole MACOSX_BUNDLE src/main.m ${PORTHOLE_VIEWER_SOURCES})
target_include_directories(Porthole PRIVATE src)
porthole_use_recaulk_standin(Porthole)
target_link_libraries(Porthole PRIVATE ${COCOA_LIBRARY} ${QUARTZ_LIBRARY} ${CORETEXT_LIBRARY} ${CORESERVICES_LIBRARY} ${CARBON_LIBRARY} ${AUDIOTOOLBOX_LIBRARY}
  ${QUARTZCORE_LIBRARY} ${IOSURFACE_LIBRARY} ${IOKIT_LIBRARY} ${APPLICATIONSERVICES_LIBRARY} ${COREAUDIO_LIBRARY} ${AVFOUNDATION_LIBRARY} ${COREMEDIA_LIBRARY} ${COREVIDEO_LIBRARY})
# Per-app menu manifest (apps/<slug>.menu.json) -> Resources/menu.json; Porthole reads it at
# launch and inserts the app's menus. Absent = the default App/Edit/Window only.
set(PORTHOLE_MENU_JSON "" CACHE FILEPATH "Per-app menu manifest bundled as Resources/menu.json")
if(PORTHOLE_MENU_JSON AND EXISTS "${PORTHOLE_MENU_JSON}")
  configure_file("${PORTHOLE_MENU_JSON}" "${CMAKE_CURRENT_BINARY_DIR}/menu.json" COPYONLY)
  target_sources(Porthole PRIVATE "${CMAKE_CURRENT_BINARY_DIR}/menu.json")
  set_source_files_properties("${CMAKE_CURRENT_BINARY_DIR}/menu.json"
    PROPERTIES MACOSX_PACKAGE_LOCATION Resources)
  message(STATUS "Porthole: bundling menu manifest ${PORTHOLE_MENU_JSON}")
endif()
# Per-app bundle id so two viewers (1Password, Signal, ...) are DISTINCT apps to
# LaunchServices -- otherwise single-instance would treat them as one and reactivate
# the wrong viewer.
set_target_properties(Porthole PROPERTIES
  OUTPUT_NAME Porthole
  MACOSX_BUNDLE_BUNDLE_NAME "${PORTHOLE_APP_NAME}"
  MACOSX_BUNDLE_GUI_IDENTIFIER "dev.mavergreen.porthole.${PORTHOLE_APP_SLUG}"
  MACOSX_BUNDLE_INFO_PLIST ${CMAKE_CURRENT_SOURCE_DIR}/cmake/Info.plist.in)

# Forced icon decision (shipyard mavericks_require_icon). It wires the extracted
# icns into the bundle (MACOSX_BUNDLE_ICON_FILE), or FATAL_ERRORs when the decision is
# missing/unresolved -- never a silent default. A declared-but-unresolved icon (the
# container was down at configure) is fatal too, unless generic is opted into.
if(PORTHOLE_ICON_CONTAINER AND PORTHOLE_ICON_GLOB)
  if(EXISTS "${_porthole_icns}")
    mavericks_require_icon(TARGET Porthole ICNS "${_porthole_icns}")
  elseif(MAVERICKS_ALLOW_GENERIC_ICON)
    mavericks_require_icon(TARGET Porthole ALLOW_GENERIC)
  else()
    message(FATAL_ERROR "Porthole: an icon source is declared (${PORTHOLE_ICON_CONTAINER}:${PORTHOLE_ICON_GLOB}) but extraction produced no icon -- is the container running? Start it and re-configure, or set -DMAVERICKS_ALLOW_GENERIC_ICON=ON to ship a generic icon on purpose.")
  endif()
else()
  mavericks_require_icon(TARGET Porthole)   # no icon source declared -> generic-or-FATAL
endif()

# Prove the shipped binary stays 10.9-safe (x86_64, min-10.9, no post-10.9 imports).
mavericks_assert_binary_compatible(Porthole)

# --- the outside reader: a running viewer's accessibility through the AX API, as VoiceOver reads
# it, for `porthole check-a11y`. Ships beside the viewer in Porthole.app/Contents/MacOS (copied in
# after each build), and bin/porthole materialize copies it into each app beside its engine binary.
set(PORTHOLE_READER_SOURCES src/PortholeAccessibilityReader.m src/PortholeAccessibilityWalk.m src/PortholeAccessibilityReduction.m)
add_executable(porthole-a11y-reader tools/a11y-reader.m ${PORTHOLE_READER_SOURCES})
target_include_directories(porthole-a11y-reader PRIVATE src)
target_link_libraries(porthole-a11y-reader PRIVATE ${COCOA_LIBRARY} ${APPLICATIONSERVICES_LIBRARY})
mavericks_assert_binary_compatible(porthole-a11y-reader)
add_dependencies(Porthole porthole-a11y-reader)
add_custom_command(TARGET Porthole POST_BUILD
  COMMAND ${CMAKE_COMMAND} -E copy "$<TARGET_FILE:porthole-a11y-reader>" "$<TARGET_BUNDLE_CONTENT_DIR:Porthole>/MacOS/"
  VERBATIM)

# --- headless protocol probe (drives the remote_display C API, no window server) ---
add_executable(porthole-probe tools/probe.m ${RDS_XPRA_SOURCES})
target_include_directories(porthole-probe PRIVATE src)
target_link_libraries(porthole-probe PRIVATE ${COCOA_LIBRARY})

# --- IOSurface render-confirm tool (manual; needs the screen awake) ---
add_executable(iosurface-probe tools/iosurface-probe.m)
target_link_libraries(iosurface-probe PRIVATE ${COCOA_LIBRARY} ${QUARTZCORE_LIBRARY} ${IOSURFACE_LIBRARY})

# --- off-device codec test (registers with the top-level ctest) ---
add_executable(test_badge_monitor tests/test_badge_monitor.m src/PortholeBadgeMonitor.m)
target_include_directories(test_badge_monitor PRIVATE src)
target_link_libraries(test_badge_monitor PRIVATE ${FOUNDATION_LIBRARY})
add_test(NAME badge_monitor COMMAND test_badge_monitor)

add_executable(test_device_inventory tests/test_device_inventory.m src/PortholeDeviceInventory.m)
target_include_directories(test_device_inventory PRIVATE src)
target_link_libraries(test_device_inventory PRIVATE ${FOUNDATION_LIBRARY} ${COREAUDIO_LIBRARY} ${AVFOUNDATION_LIBRARY})
add_test(NAME device_inventory COMMAND test_device_inventory)

add_executable(test_audio_player tests/test_audio_player.m src/PortholeAudioPlayer.m)
target_include_directories(test_audio_player PRIVATE src)
target_link_libraries(test_audio_player PRIVATE ${FOUNDATION_LIBRARY} ${AUDIOTOOLBOX_LIBRARY})
add_test(NAME audio_player COMMAND test_audio_player "${CMAKE_CURRENT_SOURCE_DIR}/tests/fixtures/short-tone.mp3")

add_executable(test_pcm_stream tests/test_pcm_stream.m src/PortholePCMStream.m)
target_include_directories(test_pcm_stream PRIVATE src)
target_link_libraries(test_pcm_stream PRIVATE ${FOUNDATION_LIBRARY} ${AUDIOTOOLBOX_LIBRARY})
add_test(NAME pcm_stream COMMAND test_pcm_stream)

add_executable(test_camera_frame tests/test_camera_frame.m src/PortholeCameraCapture.m)
target_include_directories(test_camera_frame PRIVATE src)
target_link_libraries(test_camera_frame PRIVATE ${FOUNDATION_LIBRARY} ${AVFOUNDATION_LIBRARY} ${COREMEDIA_LIBRARY} ${COREVIDEO_LIBRARY})
add_test(NAME camera_frame COMMAND test_camera_frame)

add_executable(test_device_session tests/test_device_session.m src/PortholeDeviceSession.m)
target_include_directories(test_device_session PRIVATE src)
target_link_libraries(test_device_session PRIVATE ${FOUNDATION_LIBRARY})
add_test(NAME device_session COMMAND test_device_session)

add_executable(test_notification_navigation tests/test_notification_navigation.m src/PortholeNotificationNavigation.m)
target_include_directories(test_notification_navigation PRIVATE src)
target_link_libraries(test_notification_navigation PRIVATE ${FOUNDATION_LIBRARY})
add_test(NAME notification_navigation COMMAND test_notification_navigation)

add_executable(test_notifications tests/test_notifications.m ${PORTHOLE_VIEWER_SOURCES})
target_include_directories(test_notifications PRIVATE src)
porthole_use_recaulk_standin(test_notifications)
target_link_libraries(test_notifications PRIVATE ${COCOA_LIBRARY} ${QUARTZ_LIBRARY} ${CORETEXT_LIBRARY} ${CORESERVICES_LIBRARY} ${CARBON_LIBRARY} ${AUDIOTOOLBOX_LIBRARY}
  ${QUARTZCORE_LIBRARY} ${IOSURFACE_LIBRARY} ${IOKIT_LIBRARY} ${APPLICATIONSERVICES_LIBRARY} ${COREAUDIO_LIBRARY} ${AVFOUNDATION_LIBRARY} ${COREMEDIA_LIBRARY} ${COREVIDEO_LIBRARY})
add_test(NAME notifications COMMAND test_notifications)

add_executable(test_host_screen_state tests/test_host_screen_state.m ${PORTHOLE_SCREEN_STATE_SOURCES})
target_include_directories(test_host_screen_state PRIVATE src)
target_link_libraries(test_host_screen_state PRIVATE ${COCOA_LIBRARY} ${IOKIT_LIBRARY} ${APPLICATIONSERVICES_LIBRARY})
add_test(NAME host_screen_state COMMAND test_host_screen_state)
add_executable(test_host_screen_integration tests/test_host_screen_integration.m ${PORTHOLE_VIEWER_SOURCES})
target_include_directories(test_host_screen_integration PRIVATE src)
porthole_use_recaulk_standin(test_host_screen_integration)
target_link_libraries(test_host_screen_integration PRIVATE ${COCOA_LIBRARY} ${QUARTZ_LIBRARY} ${CORETEXT_LIBRARY} ${CORESERVICES_LIBRARY} ${CARBON_LIBRARY} ${AUDIOTOOLBOX_LIBRARY}
  ${QUARTZCORE_LIBRARY} ${IOSURFACE_LIBRARY} ${IOKIT_LIBRARY} ${APPLICATIONSERVICES_LIBRARY} ${COREAUDIO_LIBRARY} ${AVFOUNDATION_LIBRARY} ${COREMEDIA_LIBRARY} ${COREVIDEO_LIBRARY})
add_test(NAME host_screen_integration COMMAND test_host_screen_integration)
add_executable(test_host_screen_regressions tests/test_host_screen_regressions.m
  src/PortholeScreenStateDelivery.m src/PortholeScreenSleepGate.m)
target_include_directories(test_host_screen_regressions PRIVATE src)
target_link_libraries(test_host_screen_regressions PRIVATE ${FOUNDATION_LIBRARY})
foreach(_case unknown blocked wake clock)
  add_test(NAME host_screen_${_case} COMMAND test_host_screen_regressions ${_case})
  set_tests_properties(host_screen_${_case} PROPERTIES TIMEOUT 10)
endforeach()
add_executable(test_screen_output_budget tests/test_screen_output_budget.m src/PortholeScreenSleepGate.m)
target_include_directories(test_screen_output_budget PRIVATE src)
target_link_libraries(test_screen_output_budget PRIVATE ${FOUNDATION_LIBRARY})
add_test(NAME host_screen_output_budget COMMAND test_screen_output_budget)
set_tests_properties(host_screen_output_budget PROPERTIES TIMEOUT 5)

add_executable(test_protocol tests/test_protocol.m src/PortholeProtocol.m)
target_include_directories(test_protocol PRIVATE src)
target_link_libraries(test_protocol PRIVATE ${FOUNDATION_LIBRARY})
add_test(NAME protocol COMMAND test_protocol)

# --- menu model unit test ---
add_executable(test_menu_model tests/test_menu_model.m
  src/PortholeMenuModel.m src/PortholeStaticMenuProducer.m)
target_include_directories(test_menu_model PRIVATE src)
target_link_libraries(test_menu_model PRIVATE ${FOUNDATION_LIBRARY})
add_test(NAME menu_model COMMAND test_menu_model)

# --- menu controller unit test (Cocoa: builds NSMenus, no run loop) ---
add_executable(test_menu_controller tests/test_menu_controller.m
  src/PortholeMenuController.m src/PortholeKeyboard.m src/PortholeMenuModel.m)
target_include_directories(test_menu_controller PRIVATE src)
target_link_libraries(test_menu_controller PRIVATE ${COCOA_LIBRARY})
add_test(NAME menu_controller COMMAND test_menu_controller)

# --- menu wire unit test (socketpair; no container) ---
add_executable(test_menu_wire tests/test_menu_wire.m
  src/PortholeRemoteMenuProducer.m src/PortholeMenuModel.m)
target_include_directories(test_menu_wire PRIVATE src)
target_link_libraries(test_menu_wire PRIVATE ${COCOA_LIBRARY})
add_test(NAME menu_wire COMMAND test_menu_wire)

# --- accessibility client unit test (socketpair fake service; no container) ---
add_executable(test_accessibility_client tests/test_accessibility_client.m src/PortholeAccessibilityClient.m)
target_include_directories(test_accessibility_client PRIVATE src)
target_link_libraries(test_accessibility_client PRIVATE ${FOUNDATION_LIBRARY})
add_test(NAME accessibility_client COMMAND test_accessibility_client)

# --- the viewer's copy of a Linux app's accessibility tree, against a fake client ---
add_executable(test_accessibility_mirror tests/test_accessibility_mirror.m src/PortholeAccessibilityMirror.m)
target_include_directories(test_accessibility_mirror PRIVATE src)
target_link_libraries(test_accessibility_mirror PRIVATE ${FOUNDATION_LIBRARY})
add_test(NAME accessibility_mirror COMMAND test_accessibility_mirror)

# --- accessibility elements: a Porthole window's contents read through a fake asker ---
add_executable(test_accessibility_element tests/test_accessibility_element.m src/PortholeWindow.m src/PortholeKeyboard.m
  src/PortholeBlit.m src/PortholeLayerPresenter.m src/PortholeBgSample.m ${PORTHOLE_ACCESSIBILITY_SOURCES} ${RDS_XPRA_SOURCES})
target_include_directories(test_accessibility_element PRIVATE src)
porthole_use_recaulk_standin(test_accessibility_element)
target_link_libraries(test_accessibility_element PRIVATE ${COCOA_LIBRARY} ${QUARTZCORE_LIBRARY} ${IOSURFACE_LIBRARY})
add_test(NAME accessibility_element COMMAND test_accessibility_element)

# --- what a check reads from a Porthole window, and how a looking check is kept from acting ---
add_executable(test_accessibility_snapshot tests/test_accessibility_snapshot.m src/PortholeWindow.m src/PortholeKeyboard.m
  src/PortholeBlit.m src/PortholeLayerPresenter.m src/PortholeBgSample.m ${PORTHOLE_ACCESSIBILITY_SOURCES} ${RDS_XPRA_SOURCES})
target_include_directories(test_accessibility_snapshot PRIVATE src)
target_compile_definitions(test_accessibility_snapshot PRIVATE PORTHOLE_A11Y_VOCABULARY="${PORTHOLE_A11Y_VOCABULARY}")
porthole_use_recaulk_standin(test_accessibility_snapshot)
target_link_libraries(test_accessibility_snapshot PRIVATE ${COCOA_LIBRARY} ${QUARTZCORE_LIBRARY} ${IOSURFACE_LIBRARY})
add_test(NAME accessibility_snapshot COMMAND test_accessibility_snapshot)

# --- every committed accessibility fixture, fed headless to a mirror and window, against its golden
# inside snapshot (PORTHOLE_REGEN_GOLDEN=1 writes them; tests/fixtures/a11y/README.md) ---
add_executable(test_a11y_fixtures tests/test_a11y_fixtures.m src/PortholeWindow.m src/PortholeKeyboard.m
  src/PortholeBlit.m src/PortholeLayerPresenter.m src/PortholeBgSample.m ${PORTHOLE_ACCESSIBILITY_SOURCES} ${RDS_XPRA_SOURCES})
target_include_directories(test_a11y_fixtures PRIVATE src)
target_compile_definitions(test_a11y_fixtures PRIVATE PORTHOLE_A11Y_VOCABULARY="${PORTHOLE_A11Y_VOCABULARY}"
  PORTHOLE_A11Y_FIXTURES="${CMAKE_CURRENT_SOURCE_DIR}/../tests/fixtures/a11y")
porthole_use_recaulk_standin(test_a11y_fixtures)
target_link_libraries(test_a11y_fixtures PRIVATE ${COCOA_LIBRARY} ${QUARTZCORE_LIBRARY} ${IOSURFACE_LIBRARY})
add_test(NAME a11y_fixtures COMMAND test_a11y_fixtures)

# --- the outside reader, over an in-process window; "live": through the real AX API (77: skipped
# when this process may not use accessibility, as on a runner nobody allowed) ---
add_executable(test_a11y_reader tests/test_a11y_reader.m src/PortholeAccessibilityReader.m src/PortholeAccessibilityWalk.m src/PortholeWindow.m src/PortholeKeyboard.m
  src/PortholeBlit.m src/PortholeLayerPresenter.m src/PortholeBgSample.m ${PORTHOLE_ACCESSIBILITY_SOURCES} ${RDS_XPRA_SOURCES})
target_include_directories(test_a11y_reader PRIVATE src)
target_compile_definitions(test_a11y_reader PRIVATE PORTHOLE_A11Y_VOCABULARY="${PORTHOLE_A11Y_VOCABULARY}"
  PORTHOLE_A11Y_FIXTURES="${CMAKE_CURRENT_SOURCE_DIR}/../tests/fixtures/a11y")
porthole_use_recaulk_standin(test_a11y_reader)
target_link_libraries(test_a11y_reader PRIVATE ${COCOA_LIBRARY} ${QUARTZCORE_LIBRARY} ${IOSURFACE_LIBRARY} ${APPLICATIONSERVICES_LIBRARY})
add_test(NAME a11y_reader COMMAND test_a11y_reader)
add_test(NAME a11y_reader_live COMMAND test_a11y_reader live)
set_tests_properties(a11y_reader_live PROPERTIES SKIP_RETURN_CODE 77 TIMEOUT 90)

# --- launch wire unit test (pipes; no launcher, no container) ---
add_executable(test_launch_wire tests/test_launch_wire.m src/PortholeLaunchSession.m)
target_include_directories(test_launch_wire PRIVATE src)
target_link_libraries(test_launch_wire PRIVATE ${COCOA_LIBRARY})
add_test(NAME launch_wire COMMAND test_launch_wire)

add_executable(test_launch_args tests/test_launch_args.m src/PortholeLaunchArgs.m)
target_include_directories(test_launch_args PRIVATE src)
target_link_libraries(test_launch_args PRIVATE ${FOUNDATION_LIBRARY})
add_test(NAME launch_args COMMAND test_launch_args)

add_executable(test_launch_window tests/test_launch_window.m src/PortholeLaunchWindow.m)
target_include_directories(test_launch_window PRIVATE src)
target_link_libraries(test_launch_window PRIVATE ${COCOA_LIBRARY})
add_test(NAME launch_window COMMAND test_launch_window)

add_executable(test_launch_feedback tests/test_launch_feedback.m src/PortholeLaunchFeedback.m)
target_include_directories(test_launch_feedback PRIVATE src)
target_link_libraries(test_launch_feedback PRIVATE ${FOUNDATION_LIBRARY})
add_test(NAME launch_feedback COMMAND test_launch_feedback)

# --- transport disconnect unit test (AF_UNIX listener; no container) ---
add_executable(test_transport_disconnect tests/test_transport_disconnect.m
  src/PortholeTransport.m src/PortholeProtocol.m)
target_include_directories(test_transport_disconnect PRIVATE src)
target_link_libraries(test_transport_disconnect PRIVATE ${COCOA_LIBRARY})
add_test(NAME transport_disconnect COMMAND test_transport_disconnect)

# --- IOSurface patch-writer unit test (plain C, compiled as ObjC; no WindowServer) ---
add_executable(test_iosurface_blit tests/test_iosurface_blit.m src/PortholeBlit.m)
target_include_directories(test_iosurface_blit PRIVATE src)
add_test(NAME iosurface_blit COMMAND test_iosurface_blit)

# --- tray input contract (real packet handler; capture outgoing packets) ---
add_executable(test_tray_input tests/test_tray_input.m ${RDS_XPRA_SOURCES})
target_include_directories(test_tray_input PRIVATE src)
target_link_libraries(test_tray_input PRIVATE ${COCOA_LIBRARY})
add_test(NAME tray_input COMMAND test_tray_input)

add_executable(test_global_hotkeys tests/test_global_hotkeys.m src/PortholeGlobalHotkeys.m)
target_include_directories(test_global_hotkeys PRIVATE src)
target_link_libraries(test_global_hotkeys PRIVATE ${COCOA_LIBRARY} ${CARBON_LIBRARY})
add_test(NAME global_hotkeys COMMAND test_global_hotkeys)

add_executable(test_hotkey_run tests/test_hotkey_run.m src/PortholeHotkeyRun.m)
target_include_directories(test_hotkey_run PRIVATE src)
target_link_libraries(test_hotkey_run PRIVATE ${COCOA_LIBRARY})
add_test(NAME hotkey_run COMMAND test_hotkey_run)

add_executable(test_tray_menu_spec tests/test_tray_menu_spec.m src/PortholeTrayMenuSpec.m)
target_include_directories(test_tray_menu_spec PRIVATE src)
target_link_libraries(test_tray_menu_spec PRIVATE ${COCOA_LIBRARY})
add_test(NAME tray_menu_spec COMMAND test_tray_menu_spec)

add_executable(test_keyboard tests/test_keyboard.m src/PortholeKeyboard.m)
target_include_directories(test_keyboard PRIVATE src)
target_link_libraries(test_keyboard PRIVATE ${COCOA_LIBRARY})
add_test(NAME keyboard COMMAND test_keyboard)

add_executable(test_keyboard_view tests/test_keyboard_view.m src/PortholeWindow.m
  src/PortholeKeyboard.m src/PortholeBlit.m src/PortholeLayerPresenter.m src/PortholeBgSample.m ${PORTHOLE_ACCESSIBILITY_SOURCES} ${RDS_XPRA_SOURCES})
target_include_directories(test_keyboard_view PRIVATE src)
porthole_use_recaulk_standin(test_keyboard_view)
target_link_libraries(test_keyboard_view PRIVATE ${COCOA_LIBRARY} ${QUARTZCORE_LIBRARY} ${IOSURFACE_LIBRARY})
add_test(NAME keyboard_view COMMAND test_keyboard_view)

# --- a removed window leaves the screen at once, not when it is freed ---
add_executable(test_window_teardown tests/test_window_teardown.m src/PortholeWindow.m src/PortholeKeyboard.m src/PortholeBlit.m
  src/PortholeLayerPresenter.m src/PortholeBgSample.m ${PORTHOLE_ACCESSIBILITY_SOURCES} ${RDS_XPRA_SOURCES})
target_include_directories(test_window_teardown PRIVATE src)
porthole_use_recaulk_standin(test_window_teardown)
target_link_libraries(test_window_teardown PRIVATE ${COCOA_LIBRARY} ${QUARTZCORE_LIBRARY} ${IOSURFACE_LIBRARY})
add_test(NAME window_teardown COMMAND test_window_teardown)

# --- tray art unit test (pure C over pixel buffers) ---
add_executable(test_tray_art tests/test_tray_art.m src/PortholeTrayArt.m)
target_include_directories(test_tray_art PRIVATE src)
target_link_libraries(test_tray_art PRIVATE ${FOUNDATION_LIBRARY})
add_test(NAME tray_art COMMAND test_tray_art)

add_executable(test_update_item tests/test_update_item.m src/PortholeUpdateItem.m)
target_include_directories(test_update_item PRIVATE src)
target_link_libraries(test_update_item PRIVATE ${FOUNDATION_LIBRARY})
add_test(NAME update_item COMMAND test_update_item)

add_executable(test_window_titles tests/test_window_titles.m src/PortholeWindowTitles.m)
target_include_directories(test_window_titles PRIVATE src)
target_link_libraries(test_window_titles PRIVATE ${FOUNDATION_LIBRARY})
add_test(NAME window_titles COMMAND test_window_titles)

add_executable(test_window_xid tests/test_window_xid.m src/PortholeWindowTitles.m)
target_include_directories(test_window_xid PRIVATE src)
target_link_libraries(test_window_xid PRIVATE ${FOUNDATION_LIBRARY})
add_test(NAME window_xid COMMAND test_window_xid)
add_executable(test_menubar_art tests/test_menubar_art.m src/PortholeMenubarArt.m)
target_include_directories(test_menubar_art PRIVATE src)
target_link_libraries(test_menubar_art PRIVATE ${COCOA_LIBRARY})
add_test(NAME menubar_art COMMAND test_menubar_art)

add_executable(test_url_queue tests/test_url_queue.m src/PortholeURLQueue.m)
target_include_directories(test_url_queue PRIVATE src)
target_link_libraries(test_url_queue PRIVATE ${FOUNDATION_LIBRARY})
add_test(NAME url_queue COMMAND test_url_queue)

# --- layer presenter math unit test ---
add_executable(test_layer_presenter tests/test_layer_presenter.m src/PortholeLayerPresenter.m)
target_include_directories(test_layer_presenter PRIVATE src)
target_link_libraries(test_layer_presenter PRIVATE ${COCOA_LIBRARY} ${QUARTZCORE_LIBRARY} ${IOSURFACE_LIBRARY})
add_test(NAME layer_presenter COMMAND test_layer_presenter)

# --- background-colour sampler unit test (plain C, compiled as ObjC) ---
add_executable(test_bg_sample tests/test_bg_sample.m src/PortholeBgSample.m)
target_include_directories(test_bg_sample PRIVATE src)
target_link_libraries(test_bg_sample PRIVATE ${FOUNDATION_LIBRARY})
add_test(NAME bg_sample COMMAND test_bg_sample)

# Pure native chooser contract and Mac/Linux path mapping.
add_executable(test_file_dialog_request tests/test_file_dialog_request.m src/PortholeFileDialogRequest.m)
target_include_directories(test_file_dialog_request PRIVATE src)
target_link_libraries(test_file_dialog_request PRIVATE ${FOUNDATION_LIBRARY})
add_test(NAME file_dialog_request COMMAND test_file_dialog_request)

add_executable(test_file_dialogs tests/test_file_dialogs.m src/PortholeFileDialogs.m src/PortholeFileDialogRequest.m)
target_include_directories(test_file_dialogs PRIVATE src)
target_link_libraries(test_file_dialogs PRIVATE ${COCOA_LIBRARY})
add_test(NAME file_dialogs COMMAND test_file_dialogs)
add_executable(test_file_dialog_panel tests/test_file_dialog_panel.m src/PortholeFileDialogPanel.m src/PortholeFileDialogRequest.m)
target_include_directories(test_file_dialog_panel PRIVATE src)
target_link_libraries(test_file_dialog_panel PRIVATE ${COCOA_LIBRARY} ${CORESERVICES_LIBRARY})
add_test(NAME file_dialog_panel COMMAND test_file_dialog_panel)
add_executable(test_native_ui_request tests/test_native_ui_request.m src/PortholeNativeUIRequest.m)
target_include_directories(test_native_ui_request PRIVATE src)
target_link_libraries(test_native_ui_request PRIVATE ${FOUNDATION_LIBRARY})
add_test(NAME native_ui_request COMMAND test_native_ui_request)

add_executable(test_native_ui_presenter tests/test_native_ui_presenter.m src/PortholeNativeUIPresenter.m
  src/PortholeNativeUIRequest.m)
target_include_directories(test_native_ui_presenter PRIVATE src)
target_link_libraries(test_native_ui_presenter PRIVATE ${COCOA_LIBRARY})
add_test(NAME native_ui_presenter COMMAND test_native_ui_presenter)

add_executable(test_file_dialog_wire tests/test_file_dialog_wire.m ${RDS_XPRA_SOURCES})
target_include_directories(test_file_dialog_wire PRIVATE src)
target_link_libraries(test_file_dialog_wire PRIVATE ${COCOA_LIBRARY})
add_test(NAME file_dialog_wire COMMAND test_file_dialog_wire)

add_executable(test_window_raise_wire tests/test_window_raise_wire.m ${RDS_XPRA_SOURCES})
target_include_directories(test_window_raise_wire PRIVATE src)
target_link_libraries(test_window_raise_wire PRIVATE ${COCOA_LIBRARY})
add_test(NAME window_raise_wire COMMAND test_window_raise_wire)

add_executable(test_print_setup tests/test_print_setup.m src/PortholePrintSetup.m)
target_include_directories(test_print_setup PRIVATE src)
target_link_libraries(test_print_setup PRIVATE ${COCOA_LIBRARY} ${QUARTZ_LIBRARY})
add_test(NAME print_setup COMMAND test_print_setup)

add_executable(test_native_ui_font tests/test_native_ui_font.m src/PortholeNativeUIPresenter.m src/PortholeNativeUIRequest.m)
target_include_directories(test_native_ui_font PRIVATE src)
target_link_libraries(test_native_ui_font PRIVATE ${COCOA_LIBRARY})
add_test(NAME native_ui_font COMMAND test_native_ui_font)

add_executable(test_draw_wire tests/test_draw_wire.m ${RDS_XPRA_SOURCES})
target_include_directories(test_draw_wire PRIVATE src)
target_link_libraries(test_draw_wire PRIVATE ${COCOA_LIBRARY})
add_test(NAME draw_wire COMMAND test_draw_wire)

# --- keep the test suite off the user's screen ---
# Every viewer test but the host-screen ones loads this: the windows a test opens stay real but transparent and
# click-through, and no test activates itself over the user's work.
add_library(porthole-test-offscreen SHARED tests/support/offscreen.m)
target_link_libraries(porthole-test-offscreen PRIVATE ${COCOA_LIBRARY})
get_property(_porthole_viewer_tests DIRECTORY PROPERTY TESTS)
# The host-screen tests watch this process's own activation, and open no windows.
list(FILTER _porthole_viewer_tests EXCLUDE REGEX "^host_screen_")
foreach(_test IN LISTS _porthole_viewer_tests)
  set_property(TEST ${_test} APPEND PROPERTY ENVIRONMENT
    "DYLD_INSERT_LIBRARIES=$<TARGET_FILE:porthole-test-offscreen>")
endforeach()
