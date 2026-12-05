#pragma once

#include <QDBusConnection>
#include <QDir>
#include <QFile>
#include <QProcess>
#include <QString>
#include <QTemporaryDir>
#include <QtTest>

#include <csignal>

#include <sys/prctl.h>

// What a test needs to never reach the session bus or the home of whoever runs it.
namespace PrivateBus
{
    // A dbus-daemon of its own, with no service activation, on a socket in a temporary directory. It goes with the test, also when the test is killed.
    // Not an abstract name: those belong to the network namespace, which the build container shares with the host, and pids repeat across containers (see tests/core/dbus_api.rs).
    class Daemon
    {
    public:
        Daemon() = default;
        Daemon(const Daemon &) = delete;
        Daemon &operator=(const Daemon &) = delete;

        ~Daemon() { stop(); }

        void stop()
        {
            if (m_process.state() != QProcess::NotRunning) {
                m_process.terminate();
                if (!m_process.waitForFinished(3000)) {
                    m_process.kill();
                    m_process.waitForFinished(3000);
                }
            }
        }

        bool start()
        {
            if (!m_dir.isValid()) {
                qWarning("no temporary directory for the private bus");
                return false;
            }
            m_address = QStringLiteral("unix:path=") + m_dir.filePath(QStringLiteral("bus"));
            QFile config(m_dir.filePath(QStringLiteral("bus.conf")));
            if (!config.open(QIODevice::WriteOnly)) {
                qWarning("cannot write the config of the private bus: %s", qPrintable(config.errorString()));
                return false;
            }
            config.write(QStringLiteral("<busconfig><type>session</type><listen>%1</listen><auth>EXTERNAL</auth>"
                                        "<policy context=\"default\"><allow send_destination=\"*\" eavesdrop=\"true\"/>"
                                        "<allow eavesdrop=\"true\"/><allow own=\"*\"/></policy></busconfig>")
                             .arg(m_address)
                             .toUtf8());
            config.close();
            m_process.setChildProcessModifier([] { ::prctl(PR_SET_PDEATHSIG, SIGTERM); });
            m_process.start(QStringLiteral("dbus-daemon"), {QStringLiteral("--config-file=") + config.fileName(), QStringLiteral("--nofork")});
            if (!m_process.waitForStarted()) {
                qWarning("cannot start dbus-daemon (is it installed?): %s", qPrintable(m_process.errorString()));
                return false;
            }
            return true;
        }

        QString address() const { return m_address; }

    private:
        QTemporaryDir m_dir;
        QProcess m_process;
        QString m_address;
    };

    // HOME and the XDG directories go to folders under `root`, and what makes the app behave as a packaged or desktop one is unset.
    // Call it before the application object exists: Qt reads these variables when it first needs them.
    inline void isolateHome(const QString &root)
    {
        struct Variable
        {
            const char *name;
            const char *folder;
        };
        for (const Variable &variable : {Variable{"HOME", "home"}, Variable{"XDG_CONFIG_HOME", "config"}, Variable{"XDG_DATA_HOME", "data"}, Variable{"XDG_CACHE_HOME", "cache"}, Variable{"XDG_DATA_DIRS", "share"}}) {
            const QString path = QDir(root).filePath(QString::fromLatin1(variable.folder));
            QDir().mkpath(path);
            qputenv(variable.name, path.toLocal8Bit());
        }
        for (const char *name : {"APPIMAGE", "APPDIR", "XDG_CURRENT_DESKTOP", "QT_QPA_PLATFORMTHEME"}) {
            qunsetenv(name);
        }
    }

    // The daemon takes a moment to listen: connect again until it does. Needs an application object (it waits through the event loop).
    inline QDBusConnection connectWhenReady(const QString &address, const QString &name)
    {
        for (int attempt = 0; attempt < 100; ++attempt) {
            {
                const QDBusConnection connection = QDBusConnection::connectToBus(address, name);
                if (connection.isConnected()) {
                    return connection;
                }
            }
            QDBusConnection::disconnectFromBus(name);
            QTest::qWait(50);
        }
        return QDBusConnection(name);
    }
}
