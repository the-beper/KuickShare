cmake_minimum_required(VERSION 3.24)
project(kuickshare VERSION 2.0.0 LANGUAGES CXX)
# Defines BUILD_TESTING (ON by default): the payload and AppImage builds pass -DBUILD_TESTING=OFF, build/check.sh -DBUILD_TESTING=ON.
include(CTest)
add_compile_definitions(KUICKSHARE_VERSION="${PROJECT_VERSION}")

find_package(ECM REQUIRED NO_MODULE)
set(CMAKE_MODULE_PATH ${ECM_MODULE_PATH})

# Qt 6 must be decided before KDEInstallDirs: with it unset until the find_package(Qt6) below, the module includes its KF5 variant and installs the notifyrc into knotifications5, a name no KF6 runtime reads (Fedora 45 and Ubuntu 26.04 ship knotifications6, both libraries carry the name).
set(QT_MAJOR_VERSION 6)
include(KDEInstallDirs)
include(KDECMakeSettings)
include(KDECompilerSettings NO_POLICY_SCOPE)

set(CMAKE_CXX_STANDARD 20)
set(CMAKE_CXX_STANDARD_REQUIRED ON)

# Path to the kuickshared cargo produced; build/build-host-payload.sh passes it (absolute or relative to the source root), dev builds leave it empty and keep the target/debug link below.
set(KUICKSHARED_PATH "" CACHE FILEPATH "Built kuickshared, installed next to the shell (the tarball payload)")

find_package(Qt6 6.11 REQUIRED COMPONENTS Core Gui Qml Quick QuickControls2 DBus Widgets)
find_package(KF6 REQUIRED COMPONENTS Kirigami I18n CoreAddons Crash DBusAddons)
include(ECMFindQmlModule)
ecm_find_qmlmodule(org.kde.kirigami REQUIRED)
ecm_find_qmlmodule(org.kde.ki18n REQUIRED)
ecm_find_qmlmodule(org.kde.kirigamiaddons.formcard REQUIRED)

qt_add_executable(kuickshare
    main.cpp
    corebridge.cpp
    transfermodel.cpp
    transferfiltermodel.cpp
    devicemodel.cpp
    autostart.cpp
    portalautostart.cpp
    dolphinmenu.cpp
    integration.cpp
    instance.cpp
    updatewatcher.cpp
)

# The Dolphin entry the installer also uses, so the app can add it back when asked.
qt_add_resources(kuickshare servicemenu
    PREFIX /data
    BASE ${CMAKE_CURRENT_SOURCE_DIR}/../../data
    FILES ${CMAKE_CURRENT_SOURCE_DIR}/../../data/kuickshare-send.desktop)

# The application menu entry and its icons, written when the AppImage is integrated.
set(INTEGRATION_FILES
    ${CMAKE_CURRENT_SOURCE_DIR}/../../data/io.github.the_beper.KuickShare.desktop
    ${CMAKE_CURRENT_SOURCE_DIR}/../../data/icons/hicolor/scalable/apps/io.github.the_beper.KuickShare.svg
    ${CMAKE_CURRENT_SOURCE_DIR}/../../data/icons/hicolor/symbolic/apps/io.github.the_beper.KuickShare-symbolic.svg)
qt_add_resources(kuickshare integration
    PREFIX /data
    BASE ${CMAKE_CURRENT_SOURCE_DIR}/../../data
    FILES ${INTEGRATION_FILES})

# QML files in subdirectories need a qmldir each: not the case here, so use the new behavior (silences QTP0004).
qt_policy(SET QTP0004 NEW)

qt_add_qml_module(kuickshare
    URI io.github.the_beper.KuickShare
    RESOURCE_PREFIX /qt/qml
    NO_CACHEGEN
    # The shell is not linked statically: its QML modules are found at run time, so nothing needs the plugin scan.
    NO_IMPORT_SCAN
    QML_FILES
        qml/Main.qml
        qml/TransfersPage.qml
        qml/SendPage.qml
        qml/SettingsPage.qml
        qml/HelpPage.qml
        qml/AboutDialog.qml
        qml/ShortcutsDialog.qml
        qml/SectionTitle.qml
        qml/PageHeader.qml
        qml/MessageBox.qml
        qml/ToastStack.qml
        qml/PairDialog.qml
        qml/WifiRequirementsDialog.qml
)

target_link_libraries(kuickshare PRIVATE
    Qt6::Core Qt6::Gui Qt6::Qml Qt6::Quick Qt6::QuickControls2 Qt6::DBus Qt6::Widgets
    KF6::Kirigami KF6::I18n KF6::I18nQml KF6::CoreAddons KF6::Crash KF6::DBusAddons
)

# Qt 6.12+ (Arch) refuses executables that copy-relocate its data symbols. GCC accepts the option on x86 only.
if(CMAKE_SYSTEM_PROCESSOR MATCHES "^(x86_64|AMD64)$")
    target_compile_options(kuickshare PRIVATE -mno-direct-extern-access)
endif()

# The following install rules are what the tarball payload gets: build/build-host-payload.sh stages it from the same set with one `cmake --install` into a DESTDIR (every file the payload needs must be listed here), a relative KUICKSHARED_PATH is resolved against the source root.
install(TARGETS kuickshare ${KDE_INSTALL_TARGETS_DEFAULT_ARGS})
if(KUICKSHARED_PATH)
    # The daemon cargo builds, installed next to the shell: corebridge.cpp starts it from applicationDirPath().
    install(PROGRAMS "${KUICKSHARED_PATH}" DESTINATION ${KDE_INSTALL_BINDIR})
endif()
install(FILES ${CMAKE_CURRENT_SOURCE_DIR}/../../data/kuickshare.notifyrc DESTINATION ${KDE_INSTALL_KNOTIFYRCDIR})
install(FILES ${CMAKE_CURRENT_SOURCE_DIR}/../../data/io.github.the_beper.KuickShare.desktop DESTINATION ${KDE_INSTALL_APPDIR})
install(FILES ${CMAKE_CURRENT_SOURCE_DIR}/../../data/io.github.the_beper.KuickShare.metainfo.xml DESTINATION ${KDE_INSTALL_METAINFODIR})
install(FILES ${CMAKE_CURRENT_SOURCE_DIR}/../../data/kuickshare-send.desktop DESTINATION ${KDE_INSTALL_DATADIR}/kio/servicemenus)
install(FILES ${CMAKE_CURRENT_SOURCE_DIR}/../../data/icons/hicolor/scalable/apps/io.github.the_beper.KuickShare.svg DESTINATION ${KDE_INSTALL_ICONDIR}/hicolor/scalable/apps)
install(FILES ${CMAKE_CURRENT_SOURCE_DIR}/../../data/icons/hicolor/symbolic/apps/io.github.the_beper.KuickShare-symbolic.svg DESTINATION ${KDE_INSTALL_ICONDIR}/hicolor/symbolic/apps)
file(STRINGS ${CMAKE_CURRENT_SOURCE_DIR}/../../build/license-files.txt license_files REGEX "^[^#]")
set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS ${CMAKE_CURRENT_SOURCE_DIR}/../../build/license-files.txt)
list(TRANSFORM license_files PREPEND ${CMAKE_CURRENT_SOURCE_DIR}/../../)
install(FILES ${license_files} DESTINATION ${KDE_INSTALL_DATAROOTDIR}/licenses/io.github.the_beper.KuickShare)

# Translations: one catalog per language in po/LINGUAS, next to the KDE ones (/usr/share/locale).
find_program(GETTEXT_MSGFMT_EXECUTABLE msgfmt)
if(GETTEXT_MSGFMT_EXECUTABLE)
    file(READ ${CMAKE_CURRENT_SOURCE_DIR}/../../po/LINGUAS linguas)
    string(REPLACE "\n" ";" langs "${linguas}")
    set(mo_files "")
    foreach(lang ${langs})
        if(lang STREQUAL "")
            continue()
        endif()
        set(mo ${CMAKE_CURRENT_BINARY_DIR}/locale/${lang}/LC_MESSAGES/kuickshare.mo)
        add_custom_command(OUTPUT ${mo}
            COMMAND ${GETTEXT_MSGFMT_EXECUTABLE} --check-format -o ${mo} ${CMAKE_CURRENT_SOURCE_DIR}/../../po/${lang}.po
            DEPENDS ${CMAKE_CURRENT_SOURCE_DIR}/../../po/${lang}.po)
        list(APPEND mo_files ${mo})
        install(FILES ${mo} DESTINATION ${KDE_INSTALL_LOCALEDIR}/${lang}/LC_MESSAGES)
    endforeach()
    add_custom_target(kuickshare-mo ALL DEPENDS ${mo_files})
    if(NOT langs)
        message(FATAL_ERROR "po/LINGUAS is empty")
    endif()
else()
    message(STATUS "msgfmt not found: skipping the .mo catalogs")
endif()

file(CREATE_LINK ${CMAKE_CURRENT_SOURCE_DIR}/../../target/debug/kuickshared ${CMAKE_BINARY_DIR}/kuickshared SYMBOLIC)

if(BUILD_TESTING)
    find_package(Qt6 REQUIRED COMPONENTS Test)

    qt_add_executable(transfermodel_test ../../tests/shell/transfermodel_test.cpp transfermodel.cpp)
    target_include_directories(transfermodel_test PRIVATE .)
    target_link_libraries(transfermodel_test PRIVATE Qt6::Core Qt6::Test)
    add_test(NAME transfermodel COMMAND transfermodel_test)

    qt_add_executable(openablefile_test ../../tests/shell/openablefile_test.cpp)
    target_include_directories(openablefile_test PRIVATE .)
    target_link_libraries(openablefile_test PRIVATE Qt6::Core Qt6::Test)
    add_test(NAME openablefile COMMAND openablefile_test)

    qt_add_executable(stalecore_test ../../tests/shell/stalecore_test.cpp)
    target_include_directories(stalecore_test PRIVATE .)
    target_link_libraries(stalecore_test PRIVATE Qt6::Core Qt6::Test)
    add_test(NAME stalecore COMMAND stalecore_test)

    qt_add_executable(folderexpand_test ../../tests/shell/folderexpand_test.cpp)
    target_include_directories(folderexpand_test PRIVATE .)
    target_link_libraries(folderexpand_test PRIVATE Qt6::Core Qt6::Test)
    add_test(NAME folderexpand COMMAND folderexpand_test)

    qt_add_executable(devicematch_test ../../tests/shell/devicematch_test.cpp)
    target_include_directories(devicematch_test PRIVATE .)
    target_link_libraries(devicematch_test PRIVATE Qt6::Core Qt6::Test)
    add_test(NAME devicematch COMMAND devicematch_test)

    qt_add_executable(transferfiltermodel_test ../../tests/shell/transferfiltermodel_test.cpp transferfiltermodel.cpp transfermodel.cpp)
    target_include_directories(transferfiltermodel_test PRIVATE .)
    target_link_libraries(transferfiltermodel_test PRIVATE Qt6::Core Qt6::Test)
    add_test(NAME transferfiltermodel COMMAND transferfiltermodel_test)

    qt_add_executable(coreerror_test ../../tests/shell/coreerror_test.cpp)
    target_include_directories(coreerror_test PRIVATE .)
    target_link_libraries(coreerror_test PRIVATE Qt6::Core Qt6::DBus Qt6::Test)
    add_test(NAME coreerror COMMAND coreerror_test)

    qt_add_executable(devicemodel_test ../../tests/shell/devicemodel_test.cpp devicemodel.cpp)
    target_include_directories(devicemodel_test PRIVATE .)
    target_link_libraries(devicemodel_test PRIVATE Qt6::Core Qt6::Test)
    add_test(NAME devicemodel COMMAND devicemodel_test)

    qt_add_executable(dolphinmenu_test ../../tests/shell/dolphinmenu_test.cpp dolphinmenu.cpp)
    qt_add_resources(dolphinmenu_test servicemenu
        PREFIX /data
        BASE ${CMAKE_CURRENT_SOURCE_DIR}/../../data
        FILES ${CMAKE_CURRENT_SOURCE_DIR}/../../data/kuickshare-send.desktop)
    target_include_directories(dolphinmenu_test PRIVATE .)
    target_link_libraries(dolphinmenu_test PRIVATE Qt6::Core Qt6::Test)
    add_test(NAME dolphinmenu COMMAND dolphinmenu_test)

    qt_add_executable(execquote_test ../../tests/shell/execquote_test.cpp)
    target_include_directories(execquote_test PRIVATE .)
    target_link_libraries(execquote_test PRIVATE Qt6::Core Qt6::Test)
    add_test(NAME execquote COMMAND execquote_test)

    qt_add_executable(launcher_test ../../tests/shell/launcher_test.cpp)
    target_include_directories(launcher_test PRIVATE .)
    target_link_libraries(launcher_test PRIVATE Qt6::Core Qt6::Test)
    add_test(NAME launcher COMMAND launcher_test)

    qt_add_executable(autostart_test ../../tests/shell/autostart_test.cpp autostart.cpp)
    target_include_directories(autostart_test PRIVATE .)
    target_link_libraries(autostart_test PRIVATE Qt6::Core Qt6::Test)
    add_test(NAME autostart COMMAND autostart_test)

    qt_add_executable(portalautostart_test ../../tests/shell/portalautostart_test.cpp portalautostart.cpp)
    target_include_directories(portalautostart_test PRIVATE .)
    target_link_libraries(portalautostart_test PRIVATE Qt6::Core Qt6::DBus Qt6::Test)
    add_test(NAME portalautostart COMMAND portalautostart_test)

    qt_add_executable(integration_test ../../tests/shell/integration_test.cpp integration.cpp dolphinmenu.cpp)
    qt_add_resources(integration_test servicemenu
        PREFIX /data
        BASE ${CMAKE_CURRENT_SOURCE_DIR}/../../data
        FILES ${CMAKE_CURRENT_SOURCE_DIR}/../../data/kuickshare-send.desktop)
    qt_add_resources(integration_test integration
        PREFIX /data
        BASE ${CMAKE_CURRENT_SOURCE_DIR}/../../data
        FILES ${INTEGRATION_FILES})
    target_include_directories(integration_test PRIVATE .)
    target_link_libraries(integration_test PRIVATE Qt6::Core Qt6::Test)
    add_test(NAME integration COMMAND integration_test)

    qt_add_executable(instance_test ../../tests/shell/instance_test.cpp instance.cpp updatewatcher.cpp)
    target_include_directories(instance_test PRIVATE .)
    target_link_libraries(instance_test PRIVATE Qt6::Core Qt6::DBus Qt6::Test)
    add_test(NAME instance COMMAND instance_test)

    qt_add_executable(requirementsreport_test ../../tests/shell/requirementsreport_test.cpp)
    target_include_directories(requirementsreport_test PRIVATE .)
    target_link_libraries(requirementsreport_test PRIVATE Qt6::Core Qt6::Test)
    add_test(NAME requirementsreport COMMAND requirementsreport_test)

    # CoreBridge against a fake core on a private bus. `CoreBridge` starts `kuickshared` from the folder of its own executable: the one in the build folder is a link to the real daemon, so the tests that build a CoreBridge build into a folder of their own that holds a stub of that name.
    qt_add_executable(corebridge_contract_test
        ../../tests/shell/corebridge_contract_test.cpp
        ../../tests/shell/fakecore.cpp
        corebridge.cpp
        transfermodel.cpp
        transferfiltermodel.cpp
        devicemodel.cpp
        autostart.cpp
        portalautostart.cpp
        dolphinmenu.cpp
        integration.cpp
    )
    qt_add_resources(corebridge_contract_test servicemenu
        PREFIX /data
        BASE ${CMAKE_CURRENT_SOURCE_DIR}/../../data
        FILES ${CMAKE_CURRENT_SOURCE_DIR}/../../data/kuickshare-send.desktop)
    qt_add_resources(corebridge_contract_test coreinterface
        PREFIX /core
        BASE ${CMAKE_CURRENT_SOURCE_DIR}/../../src/core
        FILES ${CMAKE_CURRENT_SOURCE_DIR}/../../src/core/io.github.the_beper.KuickShare1.xml)
    target_include_directories(corebridge_contract_test PRIVATE .)
    target_link_libraries(corebridge_contract_test PRIVATE Qt6::Core Qt6::Gui Qt6::Qml Qt6::DBus Qt6::Test KF6::I18n KF6::CoreAddons)
    # Qt Qml only for the QML macros of CoreBridge: no QML is loaded, so no import scan of the shell's QML files.
    set_target_properties(corebridge_contract_test PROPERTIES RUNTIME_OUTPUT_DIRECTORY ${CMAKE_BINARY_DIR}/contract QT_QML_MODULE_NO_IMPORT_SCAN TRUE)
    configure_file(${CMAKE_CURRENT_SOURCE_DIR}/../../tests/shell/kuickshared-stub.sh ${CMAKE_BINARY_DIR}/contract/kuickshared
        FILE_PERMISSIONS OWNER_READ OWNER_WRITE OWNER_EXECUTE GROUP_READ GROUP_EXECUTE WORLD_READ WORLD_EXECUTE
        COPYONLY)
    add_test(NAME corebridge_contract COMMAND corebridge_contract_test)

    # CoreBridge against the real daemon. It builds next to the stub too: the bridge starts the kuickshared of its own folder, and a daemon started detached would outlive the test. The daemon is the one the link in the build folder names (cargo builds it, see build/check.sh).
    qt_add_executable(corebridge_daemon_test
        ../../tests/shell/corebridge_daemon_test.cpp
        corebridge.cpp
        transfermodel.cpp
        transferfiltermodel.cpp
        devicemodel.cpp
        autostart.cpp
        portalautostart.cpp
        dolphinmenu.cpp
        integration.cpp
    )
    qt_add_resources(corebridge_daemon_test servicemenu
        PREFIX /data
        BASE ${CMAKE_CURRENT_SOURCE_DIR}/../../data
        FILES ${CMAKE_CURRENT_SOURCE_DIR}/../../data/kuickshare-send.desktop)
    target_include_directories(corebridge_daemon_test PRIVATE .)
    target_link_libraries(corebridge_daemon_test PRIVATE Qt6::Core Qt6::Gui Qt6::Qml Qt6::DBus Qt6::Test KF6::I18n KF6::CoreAddons)
    set_target_properties(corebridge_daemon_test PROPERTIES RUNTIME_OUTPUT_DIRECTORY ${CMAKE_BINARY_DIR}/contract QT_QML_MODULE_NO_IMPORT_SCAN TRUE)
    add_test(NAME corebridge_daemon COMMAND corebridge_daemon_test)
    set_tests_properties(corebridge_daemon PROPERTIES ENVIRONMENT "KUICKSHARE_TEST_DAEMON=${CMAKE_BINARY_DIR}/kuickshared")

    # QML files all live at the root of the module, so use the new behavior (silences QTP0004).
    qt_policy(SET QTP0004 NEW)
    qt_add_executable(qmlconsumer_test ../../tests/shell/qmlconsumer_test.cpp)
    target_include_directories(qmlconsumer_test PRIVATE .)
    target_link_libraries(qmlconsumer_test
        PRIVATE Qt6::Core Qt6::Qml Qt6::Quick Qt6::QuickControls2 Qt6::Test KF6::I18n KF6::I18nQml)
    # The files live outside the test target's tree: without an alias of their own, the module keeps the `src/shell/qml/` prefix in the resource, and the qmldir does not find the files there.
    set_source_files_properties(../../src/shell/qml/SectionTitle.qml
        PROPERTIES QT_RESOURCE_ALIAS SectionTitle.qml)
    set_source_files_properties(../../src/shell/qml/MessageBox.qml
        PROPERTIES QT_RESOURCE_ALIAS MessageBox.qml)
    set_source_files_properties(../../src/shell/qml/PageHeader.qml
        PROPERTIES QT_RESOURCE_ALIAS PageHeader.qml)
    set_source_files_properties(../../src/shell/qml/ToastStack.qml
        PROPERTIES QT_RESOURCE_ALIAS ToastStack.qml)
    qt_add_qml_module(qmlconsumer_test
        URI io.github.the_beper.KuickShareTest
        RESOURCE_PREFIX /qt/qml
        NO_CACHEGEN
        NO_IMPORT_SCAN
        QML_FILES
            ../../src/shell/qml/SectionTitle.qml
            ../../src/shell/qml/MessageBox.qml
            ../../src/shell/qml/PageHeader.qml
            ../../src/shell/qml/ToastStack.qml
    )
    add_test(NAME qmlconsumer COMMAND qmlconsumer_test)
endif()

# A dependency that is missing announces itself here, before anything is built.
feature_summary(WHAT ALL FATAL_ON_MISSING_REQUIRED_PACKAGES)
