#include <QDBusConnection>
#include <QDBusConnectionInterface>
#include <QDBusMessage>
#include <QDBusObjectPath>
#include <QDir>
#include <QFile>
#include <QProcess>
#include <QRandomGenerator>
#include <QSignalSpy>
#include <QTemporaryDir>
#include <QTimer>
#include <QtTest>

#include <csignal>
#include <functional>
#include <optional>

#include <sys/prctl.h>

#include "portalautostart.h"

namespace
{
    const QString portalName = QStringLiteral("org.freedesktop.portal.Desktop");
    const QString portalPath = QStringLiteral("/org/freedesktop/portal/desktop");
    const QString requestInterface = QStringLiteral("org.freedesktop.portal.Request");

    struct Call
    {
        QDBusMessage message;
        QVariantMap options;
        // The path the real portal returns, and answers on.
        QString handle;
    };

    QVariantMap granted(bool autostart)
    {
        return {{QStringLiteral("background"), true}, {QStringLiteral("autostart"), autostart}};
    }

    // The part of org.freedesktop.portal.Background the app uses. What it does with a call is up to the test.
    class FakeBackground : public QObject
    {
        Q_OBJECT
        Q_CLASSINFO("D-Bus Interface", "org.freedesktop.portal.Background")

    public:
        explicit FakeBackground(const QDBusConnection &bus, QObject *parent = nullptr)
            : QObject(parent), m_bus(bus)
        {
        }

        QList<Call> calls;
        std::function<void(const Call &)> behaviour;

        void reply(const Call &call, const QString &handle)
        {
            m_bus.send(call.message.createReply(QVariant::fromValue(QDBusObjectPath(handle))));
        }

        void respond(const QString &handle, uint code, const QVariantMap &results, const QDBusConnection &from)
        {
            QDBusMessage signal = QDBusMessage::createSignal(handle, requestInterface, QStringLiteral("Response"));
            signal << code << results;
            from.send(signal);
        }

        void respond(const QString &handle, uint code, const QVariantMap &results)
        {
            respond(handle, code, results, m_bus);
        }

        void fail(const Call &call, QDBusError::ErrorType error)
        {
            m_bus.send(call.message.createErrorReply(error, QStringLiteral("refused by the test")));
        }

    public Q_SLOTS:
        void RequestBackground(const QString &, const QVariantMap &options, const QDBusMessage &message)
        {
            message.setDelayedReply(true);
            Call call{message, options, QString()};
            call.handle = QStringLiteral("/org/freedesktop/portal/desktop/request/%1/%2")
                              .arg(message.service().mid(1).replace(QLatin1Char('.'), QLatin1Char('_')), options.value(QStringLiteral("handle_token")).toString());
            calls.append(call);
            if (behaviour) {
                behaviour(call);
            }
        }

    private:
        QDBusConnection m_bus;
    };

    // A portal that has the name and the path but not the Background interface.
    class OtherInterface : public QObject
    {
        Q_OBJECT
        Q_CLASSINFO("D-Bus Interface", "org.freedesktop.portal.Settings")

    public Q_SLOTS:
        // cppcheck-suppress functionStatic ; exported on the bus as a method, so it stays a member
        void Ping()
        {
        }
    };

    QDBusConnection connectWhenReady(const QString &address, const QString &name)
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

class PortalAutostartTest : public QObject
{
    Q_OBJECT

private Q_SLOTS:
    void initTestCase()
    {
        QVERIFY(m_dir.isValid());
        // Own bus, with no service directories: nothing is started on a name lookup, and the session bus of the machine is never reached.
        // Both variables are set before anything asks for the session bus, which reads them once.
        const QString address = QStringLiteral("unix:abstract=kuickshare-portal-test-%1-%2").arg(QCoreApplication::applicationPid()).arg(QRandomGenerator::system()->generate(), 0, 16);
        QFile config(m_dir.filePath(QStringLiteral("bus.conf")));
        QVERIFY(config.open(QIODevice::WriteOnly));
        config.write(QStringLiteral("<busconfig><type>session</type><listen>%1</listen><auth>EXTERNAL</auth>"
                                    "<policy context=\"default\"><allow send_destination=\"*\" eavesdrop=\"true\"/>"
                                    "<allow eavesdrop=\"true\"/><allow own=\"*\"/></policy></busconfig>")
                         .arg(address)
                         .toUtf8());
        config.close();
        // The daemon goes with the test, also when the test is killed.
        m_daemon.setChildProcessModifier([] { ::prctl(PR_SET_PDEATHSIG, SIGTERM); });
        m_daemon.start(QStringLiteral("dbus-daemon"), {QStringLiteral("--config-file=") + config.fileName(), QStringLiteral("--nofork")});
        QVERIFY2(m_daemon.waitForStarted(), "dbus-daemon is needed to run this test");

        qputenv("DBUS_SESSION_BUS_ADDRESS", address.toUtf8());
        qputenv("XDG_CONFIG_HOME", configHome().toUtf8());
        m_portalBus = connectWhenReady(address, QStringLiteral("fake-portal"));
        QVERIFY(m_portalBus.isConnected());
        m_otherBus = connectWhenReady(address, QStringLiteral("other-sender"));
        QVERIFY(m_otherBus.isConnected());
    }

    void cleanupTestCase()
    {
        m_daemon.terminate();
        m_daemon.waitForFinished(3000);
    }

    void init()
    {
        QDir(configHome()).removeRecursively();
        m_fake = new FakeBackground(m_portalBus);
        m_fake->behaviour = [this](const Call &call) { grant(call); };
        QVERIFY(m_portalBus.registerService(portalName));
        QVERIFY(m_portalBus.registerObject(portalPath, m_fake, QDBusConnection::ExportAllSlots));
        // The client must be on the same bus as the fake, not on the machine's.
        QCOMPARE(QDBusConnection::sessionBus().interface()->serviceOwner(portalName).value(), m_portalBus.baseService());
    }

    void cleanup()
    {
        m_portalBus.unregisterObject(portalPath);
        m_portalBus.unregisterService(portalName);
        delete m_fake;
        m_fake = nullptr;
        delete m_other;
        m_other = nullptr;
    }

    void unknownShowsOff()
    {
        QVERIFY(!PortalAutostart::isEnabled());
        writeState("garbage\n");
        QVERIFY(!PortalAutostart::isEnabled());
    }

    void adoptTurnsUnknownOnWithoutAPortalCall()
    {
        PortalAutostart::adoptLoginStart();
        QVERIFY(PortalAutostart::isEnabled());
        QCOMPARE(state(), QByteArrayLiteral("on"));
        QVERIFY(m_fake->calls.isEmpty());
    }

    void adoptLeavesAnExplicitOffAlone()
    {
        writeState("off\n");
        PortalAutostart::adoptLoginStart();
        QVERIFY(!PortalAutostart::isEnabled());
        QCOMPARE(state(), QByteArrayLiteral("off"));
    }

    void onPassesTheFullOptions()
    {
        PortalAutostart autostart;
        QSignalSpy finished(&autostart, &PortalAutostart::finished);
        autostart.request(true, QStringLiteral("because"));
        QVERIFY(finished.wait(5000));

        QCOMPARE(m_fake->calls.size(), 1);
        const QVariantMap options = m_fake->calls.at(0).options;
        QVERIFY(options.value(QStringLiteral("handle_token")).toString().startsWith(QLatin1String("kuickshare")));
        QCOMPARE(options.value(QStringLiteral("reason")).toString(), QStringLiteral("because"));
        QVERIFY(options.value(QStringLiteral("autostart")).typeId() == QMetaType::Bool);
        QCOMPARE(options.value(QStringLiteral("autostart")).toBool(), true);
        QCOMPARE(options.value(QStringLiteral("commandline")).toStringList(), (QStringList{QStringLiteral("kuickshare"), QStringLiteral("--background")}));
        QCOMPARE(m_fake->calls.at(0).message.arguments().value(0).toString(), QString());
        expectFinished(finished, true, PortalAutostart::Failure::None);
        QCOMPARE(state(), QByteArrayLiteral("on"));
    }

    void offPassesAutostartFalseExplicitly()
    {
        writeState("on\n");
        PortalAutostart autostart;
        QSignalSpy finished(&autostart, &PortalAutostart::finished);
        autostart.request(false, QStringLiteral("because"));
        QVERIFY(finished.wait(5000));

        QCOMPARE(m_fake->calls.size(), 1);
        QVERIFY(m_fake->calls.at(0).options.contains(QStringLiteral("autostart")));
        QVERIFY(m_fake->calls.at(0).options.value(QStringLiteral("autostart")).typeId() == QMetaType::Bool);
        QCOMPARE(m_fake->calls.at(0).options.value(QStringLiteral("autostart")).toBool(), false);
        expectFinished(finished, false, PortalAutostart::Failure::None);
        QCOMPARE(state(), QByteArrayLiteral("off"));
    }

    void denialStoresOffAndReportsDenied()
    {
        writeState("on\n");
        m_fake->behaviour = [this](const Call &call) {
            m_fake->reply(call, call.handle);
            m_fake->respond(call.handle, 1, {{QStringLiteral("background"), false}, {QStringLiteral("autostart"), false}});
        };
        PortalAutostart autostart;
        QSignalSpy finished(&autostart, &PortalAutostart::finished);
        autostart.request(true, QStringLiteral("because"));
        QVERIFY(finished.wait(5000));
        expectFinished(finished, false, PortalAutostart::Failure::Denied);
        QCOMPARE(state(), QByteArrayLiteral("off"));
    }

    void responseTwoKeepsTheState()
    {
        writeState("on\n");
        m_fake->behaviour = [this](const Call &call) {
            m_fake->reply(call, call.handle);
            m_fake->respond(call.handle, 2, {});
        };
        PortalAutostart autostart;
        QSignalSpy finished(&autostart, &PortalAutostart::finished);
        autostart.request(false, QStringLiteral("because"));
        QVERIFY(finished.wait(5000));
        expectFinished(finished, true, PortalAutostart::Failure::Failed);
        QCOMPARE(state(), QByteArrayLiteral("on"));
    }

    void okWithoutTheResultIsFailed_data()
    {
        QTest::addColumn<QVariantMap>("results");
        QTest::newRow("no autostart key") << QVariantMap{{QStringLiteral("background"), true}};
        QTest::newRow("a string instead of a bool") << QVariantMap{{QStringLiteral("background"), true}, {QStringLiteral("autostart"), QStringLiteral("true")}};
    }

    void okWithoutTheResultIsFailed()
    {
        QFETCH(QVariantMap, results);
        writeState("off\n");
        m_fake->behaviour = [this, results](const Call &call) {
            m_fake->reply(call, call.handle);
            m_fake->respond(call.handle, 0, results);
        };
        PortalAutostart autostart;
        QSignalSpy finished(&autostart, &PortalAutostart::finished);
        autostart.request(true, QStringLiteral("because"));
        QVERIFY(finished.wait(5000));
        expectFinished(finished, false, PortalAutostart::Failure::Failed);
        QCOMPARE(state(), QByteArrayLiteral("off"));
    }

    void anOnRequestAnsweredOffIsDenied()
    {
        m_fake->behaviour = [this](const Call &call) {
            m_fake->reply(call, call.handle);
            m_fake->respond(call.handle, 0, granted(false));
        };
        writeState("off\n");
        PortalAutostart autostart;
        QSignalSpy finished(&autostart, &PortalAutostart::finished);
        autostart.request(true, QStringLiteral("because"));
        QVERIFY(finished.wait(5000));
        expectFinished(finished, false, PortalAutostart::Failure::Denied);
        QCOMPARE(state(), QByteArrayLiteral("off"));
        // The result is what counts, not the request: no second call.
        QCOMPARE(m_fake->calls.size(), 1);
    }

    void anOffRequestAnsweredOnIsStoredAndFailed()
    {
        m_fake->behaviour = [this](const Call &call) {
            m_fake->reply(call, call.handle);
            m_fake->respond(call.handle, 0, granted(true));
        };
        writeState("on\n");
        PortalAutostart autostart;
        QSignalSpy finished(&autostart, &PortalAutostart::finished);
        autostart.request(false, QStringLiteral("because"));
        QVERIFY(finished.wait(5000));
        expectFinished(finished, true, PortalAutostart::Failure::Failed);
        QCOMPARE(state(), QByteArrayLiteral("on"));
        QCOMPARE(m_fake->calls.size(), 1);
    }

    void codeOneForAnOffRequestIsNoFailure()
    {
        writeState("on\n");
        m_fake->behaviour = [this](const Call &call) {
            m_fake->reply(call, call.handle);
            m_fake->respond(call.handle, 1, {{QStringLiteral("background"), false}, {QStringLiteral("autostart"), false}});
        };
        PortalAutostart autostart;
        QSignalSpy finished(&autostart, &PortalAutostart::finished);
        autostart.request(false, QStringLiteral("because"));
        QVERIFY(finished.wait(5000));
        expectFinished(finished, false, PortalAutostart::Failure::None);
        QCOMPARE(state(), QByteArrayLiteral("off"));
    }

    void anErrorFromThePortalIsFailed()
    {
        writeState("on\n");
        m_fake->behaviour = [this](const Call &call) { m_fake->fail(call, QDBusError::AccessDenied); };
        PortalAutostart autostart;
        QSignalSpy finished(&autostart, &PortalAutostart::finished);
        autostart.request(false, QStringLiteral("because"));
        QVERIFY(finished.wait(5000));
        expectFinished(finished, true, PortalAutostart::Failure::Failed);
        QCOMPARE(state(), QByteArrayLiteral("on"));
    }

    void aStateThatCannotBeSavedIsFailed()
    {
        // A file where the settings folder should be: the state cannot be written.
        QVERIFY(QDir().mkpath(configHome()));
        QFile blocker(configHome() + QStringLiteral("/kuickshare"));
        QVERIFY(blocker.open(QIODevice::WriteOnly));
        blocker.close();
        PortalAutostart autostart;
        QSignalSpy finished(&autostart, &PortalAutostart::finished);
        autostart.request(true, QStringLiteral("because"));
        QVERIFY(finished.wait(5000));
        expectFinished(finished, false, PortalAutostart::Failure::Failed);
    }

    void destroyedWithAPendingRequestIsQuiet()
    {
        std::optional<Call> pending;
        m_fake->behaviour = [&pending](const Call &call) { pending = call; };
        auto *autostart = new PortalAutostart;
        autostart->request(true, QStringLiteral("because"));
        QTRY_VERIFY(pending.has_value());
        delete autostart;
        // The answers that come after it go nowhere.
        m_fake->reply(*pending, pending->handle);
        m_fake->respond(pending->handle, 0, granted(true));
        QTest::qWait(200);
        QVERIFY(!PortalAutostart::isEnabled());
    }

    void missingPortalIsUnavailable_data()
    {
        QTest::addColumn<bool>("hasName");
        QTest::newRow("no name on the bus") << false;
        QTest::newRow("the name without the interface") << true;
    }

    void missingPortalIsUnavailable()
    {
        QFETCH(bool, hasName);
        writeState("on\n");
        m_portalBus.unregisterObject(portalPath);
        if (hasName) {
            m_other = new OtherInterface;
            QVERIFY(m_portalBus.registerObject(portalPath, m_other, QDBusConnection::ExportAllSlots));
        } else {
            QVERIFY(m_portalBus.unregisterService(portalName));
        }
        PortalAutostart autostart;
        QSignalSpy finished(&autostart, &PortalAutostart::finished);
        autostart.request(false, QStringLiteral("because"));
        QVERIFY(finished.wait(5000));
        expectFinished(finished, true, PortalAutostart::Failure::Unavailable);
        QCOMPARE(state(), QByteArrayLiteral("on"));
        QVERIFY(m_fake->calls.isEmpty());
    }

    void thePortalLeavingTheBusWhilePendingIsUnavailable()
    {
        writeState("on\n");
        m_fake->behaviour = [](const Call &) {}; // never answers
        PortalAutostart autostart;
        QSignalSpy finished(&autostart, &PortalAutostart::finished);
        autostart.request(false, QStringLiteral("because"));
        QTRY_COMPARE(m_fake->calls.size(), 1);
        QVERIFY(m_portalBus.unregisterService(portalName));
        QVERIFY(finished.wait(5000));
        expectFinished(finished, true, PortalAutostart::Failure::Unavailable);
        QCOMPARE(state(), QByteArrayLiteral("on"));
    }

    void responseOnAnUnexpectedHandle()
    {
        m_fake->behaviour = [this](const Call &call) {
            const QString other = call.handle + QStringLiteral("_other");
            m_fake->reply(call, other);
            // A portal that ignores handle_token answers on its own path, after the reply that names it: an answer at once
            // could beat the client's match rule for that path, a race the protocol leaves to handle_token. So the answer
            // repeats until the client has subscribed; the later ones find no request.
            auto *again = new QTimer(m_fake);
            connect(again, &QTimer::timeout, m_fake, [this, other] { m_fake->respond(other, 0, granted(true)); });
            again->start(50);
        };
        PortalAutostart autostart;
        QSignalSpy finished(&autostart, &PortalAutostart::finished);
        autostart.request(true, QStringLiteral("because"));
        QVERIFY(finished.wait(5000));
        expectFinished(finished, true, PortalAutostart::Failure::None);
        QCOMPARE(state(), QByteArrayLiteral("on"));
    }

    void responseBeforeTheReply()
    {
        m_fake->behaviour = [this](const Call &call) {
            m_fake->respond(call.handle, 0, granted(true));
            m_fake->reply(call, call.handle);
        };
        PortalAutostart autostart;
        QSignalSpy finished(&autostart, &PortalAutostart::finished);
        autostart.request(true, QStringLiteral("because"));
        QVERIFY(finished.wait(5000));
        expectFinished(finished, true, PortalAutostart::Failure::None);
        QCOMPARE(state(), QByteArrayLiteral("on"));
        // The reply that follows ends nothing twice.
        QTest::qWait(100);
        QCOMPARE(finished.size(), 1);
    }

    void aResponseFromAnotherSenderIsIgnored()
    {
        m_fake->behaviour = [this](const Call &call) {
            m_fake->reply(call, call.handle);
            // Same path, wrong sender: it claims the opposite of what the portal then says.
            m_fake->respond(call.handle, 0, granted(false), m_otherBus);
            QTimer::singleShot(100, m_fake, [this, call] { m_fake->respond(call.handle, 0, granted(true)); });
        };
        PortalAutostart autostart;
        QSignalSpy finished(&autostart, &PortalAutostart::finished);
        autostart.request(true, QStringLiteral("because"));
        QVERIFY(finished.wait(5000));
        expectFinished(finished, true, PortalAutostart::Failure::None);
        QCOMPARE(state(), QByteArrayLiteral("on"));
        QTest::qWait(100);
        QCOMPARE(finished.size(), 1);
    }

    void secondToggleWhilePendingWins()
    {
        std::optional<Call> first;
        m_fake->behaviour = [this, &first](const Call &call) {
            if (!first) {
                first = call; // held
                return;
            }
            grant(call);
        };
        PortalAutostart autostart;
        QSignalSpy finished(&autostart, &PortalAutostart::finished);
        autostart.request(true, QStringLiteral("because"));
        QTRY_VERIFY(first.has_value());
        autostart.request(false, QStringLiteral("because"));
        m_fake->reply(*first, first->handle);
        m_fake->respond(first->handle, 0, granted(true));

        QVERIFY(finished.wait(5000));
        QCOMPARE(m_fake->calls.size(), 2);
        QCOMPARE(m_fake->calls.at(0).options.value(QStringLiteral("autostart")).toBool(), true);
        QCOMPARE(m_fake->calls.at(1).options.value(QStringLiteral("autostart")).toBool(), false);
        expectFinished(finished, false, PortalAutostart::Failure::None);
        QCOMPARE(state(), QByteArrayLiteral("off"));
        QTest::qWait(100);
        QCOMPARE(finished.size(), 1);
    }

    void togglingBackWhilePendingSendsNoSecondCall()
    {
        std::optional<Call> first;
        m_fake->behaviour = [&first](const Call &call) { first = call; };
        PortalAutostart autostart;
        QSignalSpy finished(&autostart, &PortalAutostart::finished);
        autostart.request(true, QStringLiteral("because"));
        QTRY_VERIFY(first.has_value());
        autostart.request(false, QStringLiteral("because"));
        autostart.request(true, QStringLiteral("because"));
        m_fake->reply(*first, first->handle);
        m_fake->respond(first->handle, 0, granted(true));

        QVERIFY(finished.wait(5000));
        expectFinished(finished, true, PortalAutostart::Failure::None);
        QTest::qWait(100);
        QCOMPARE(m_fake->calls.size(), 1);
        QCOMPARE(finished.size(), 1);
    }

    void stateSurvivesANewInstance()
    {
        {
            PortalAutostart autostart;
            QSignalSpy finished(&autostart, &PortalAutostart::finished);
            autostart.request(true, QStringLiteral("because"));
            QVERIFY(finished.wait(5000));
        }
        QVERIFY(PortalAutostart::isEnabled());
        PortalAutostart::adoptLoginStart();
        QVERIFY(PortalAutostart::isEnabled());

        // The stored state does not short-circuit a request: the portal decides.
        PortalAutostart second;
        QSignalSpy finished(&second, &PortalAutostart::finished);
        second.request(true, QStringLiteral("because"));
        QVERIFY(finished.wait(5000));
        QCOMPARE(m_fake->calls.size(), 2);
    }

private:
    QString configHome() const
    {
        return m_dir.filePath(QStringLiteral("config"));
    }

    QString statePath() const
    {
        return configHome() + QStringLiteral("/kuickshare/autostart");
    }

    QByteArray state() const
    {
        QFile file(statePath());
        return file.open(QIODevice::ReadOnly) ? file.readAll().trimmed() : QByteArray("missing");
    }

    void writeState(const QByteArray &content) const
    {
        QDir().mkpath(configHome() + QStringLiteral("/kuickshare"));
        QFile file(statePath());
        QVERIFY(file.open(QIODevice::WriteOnly));
        file.write(content);
    }

    // The portal as it behaves for an allowed app: the handle first, then the Response that repeats the request.
    void grant(const Call &call)
    {
        m_fake->reply(call, call.handle);
        m_fake->respond(call.handle, 0, granted(call.options.value(QStringLiteral("autostart")).toBool()));
    }

    static void expectFinished(const QSignalSpy &spy, bool enabled, PortalAutostart::Failure failure)
    {
        QCOMPARE(spy.size(), 1);
        QCOMPARE(spy.at(0).at(0).toBool(), enabled);
        QCOMPARE(spy.at(0).at(1).value<PortalAutostart::Failure>(), failure);
    }

    QTemporaryDir m_dir;
    QProcess m_daemon;
    QDBusConnection m_portalBus{QStringLiteral("fake-portal")};
    QDBusConnection m_otherBus{QStringLiteral("other-sender")};
    FakeBackground *m_fake = nullptr;
    OtherInterface *m_other = nullptr;
};

QTEST_GUILESS_MAIN(PortalAutostartTest)
#include "portalautostart_test.moc"
