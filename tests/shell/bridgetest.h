#pragma once

#include <QDBusConnection>
#include <QFile>
#include <QGuiApplication>
#include <QStandardPaths>
#include <QTemporaryDir>
#include <QTest>

#include <KLocalizedString>

#include "privatebus.h"

// What the tests that build a CoreBridge share: the process is set up as the shell's, on a private bus and a temporary home.
namespace BridgeTest
{
    inline const QString coreService = QStringLiteral("io.github.the_beper.KuickShare");
    inline const QString corePath = QStringLiteral("/io/github/the_beper/KuickShare");
    inline const QString interfaceName = QStringLiteral("io.github.the_beper.KuickShare1");
    inline const QString propertiesInterface = QStringLiteral("org.freedesktop.DBus.Properties");
    inline const QString errorPrefix = QStringLiteral("io.github.the_beper.KuickShare1.Error.");

    // Set by run() before the test starts.
    inline QString rootPath;
    inline QString busAddress;
    inline QString stubLogPath;

    // True when the folders a CoreBridge writes under are in the temporary root: the tests delete files there (`removeDesktopFiles`, the pid file) and must never reach the user's files.
    inline bool homeIsIsolated()
    {
        for (const QStandardPaths::StandardLocation location : {QStandardPaths::GenericDataLocation, QStandardPaths::GenericConfigLocation, QStandardPaths::CacheLocation}) {
            if (!QStandardPaths::writableLocation(location).startsWith(rootPath + QLatin1Char('/'))) {
                qWarning("%s is outside the temporary root", qPrintable(QStandardPaths::writableLocation(location)));
                return false;
            }
        }
        return true;
    }

    // What a previous CoreBridge left: the stub's log, the Dolphin entry and the autostart entry.
    inline void removeDesktopFiles()
    {
        QFile::remove(stubLogPath);
        QFile::remove(QStandardPaths::writableLocation(QStandardPaths::GenericDataLocation) + QStringLiteral("/kio/servicemenus/kuickshare-send.desktop"));
        QFile::remove(QStandardPaths::writableLocation(QStandardPaths::GenericConfigLocation) + QStringLiteral("/autostart/io.github.the_beper.KuickShare.desktop"));
    }

    // The main() of a CoreBridge test. The environment is set before the application object, because Qt reads it when it first needs it: nothing of the user's is read or written, and no core of the desktop is reached. The application gets the name main.cpp gives the shell (KAboutData's component name, set by hand in both places), so QStandardPaths gives the paths the shell uses.
    template <typename Test>
    int run(int argc, char **argv)
    {
        QTemporaryDir root;
        PrivateBus::Daemon bus;
        if (!root.isValid() || !bus.start()) {
            qCritical("the private bus did not start");
            return 1;
        }
        PrivateBus::isolateHome(root.path());
        rootPath = root.path();
        busAddress = bus.address();
        stubLogPath = root.filePath(QStringLiteral("stub.log"));
        qputenv("DBUS_SESSION_BUS_ADDRESS", busAddress.toUtf8());
        qputenv("KUICKSHARE_STUB_LOG", stubLogPath.toLocal8Bit());
        if (qEnvironmentVariableIsEmpty("QT_QPA_PLATFORM")) {
            qputenv("QT_QPA_PLATFORM", "offscreen");
        }

        QGuiApplication app(argc, argv);
        QGuiApplication::setApplicationName(QStringLiteral("kuickshare"));
        KLocalizedString::setApplicationDomain("kuickshare");
        // The bus is running but may not listen yet, and the first use of the session bus does not retry.
        if (!PrivateBus::connectWhenReady(busAddress, QStringLiteral("probe")).isConnected()) {
            qCritical("the private bus does not accept connections");
            return 1;
        }
        QDBusConnection::disconnectFromBus(QStringLiteral("probe"));
        Test test;
        const int result = QTest::qExec(&test, argc, argv);
        // Stopped before the application object goes: the bus is a QProcess, which is stopped through the event machinery.
        bus.stop();
        return result;
    }
}
