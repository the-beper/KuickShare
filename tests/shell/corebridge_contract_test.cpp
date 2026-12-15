#include <QDBusConnection>
#include <QDBusConnectionInterface>
#include <QDBusMessage>
#include <QDBusMetaType>
#include <QDBusPendingCallWatcher>
#include <QDBusReply>
#include <QDBusVariant>
#include <QFile>
#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>
#include <QSignalSpy>
#include <QtTest>

#include <memory>

#include "bridgetest.h"
#include "corebridge.h"
#include "fakecore.h"

// CoreBridge against FakeCore, which answers as the XML of the core's interface says and records every call. What a call carries (names, types) is checked by the fake: a violation fails the test in `cleanup`.
// The bridge always talks to the session bus, so `BridgeTest::run()` points DBUS_SESSION_BUS_ADDRESS at a bus of the test. No fixed delays: `settle` waits for the bus to carry what is in flight.

using namespace BridgeTest;

namespace
{
    const QString failed = QStringLiteral("org.freedesktop.DBus.Error.Failed");

    const QString phoneName = QStringLiteral("Pixel <7>");
    // The same name as the shell shows it: "<" and ">" are replaced by look-alikes (CoreBridge::plain).
    const QString phoneShown = QStringLiteral("Pixel ‹7›");
    const QString lanId = QStringLiteral("ip:192.168.1.5:40000");
    const quint64 firstUid = 1700000000001ULL;
    const quint64 secondUid = 1700000000002ULL;

    QVariant u32(quint32 value)
    {
        return QVariant::fromValue(value);
    }

    QVariant u64(quint64 value)
    {
        return QVariant::fromValue(value);
    }

    QVariant i64(qint64 value)
    {
        return QVariant::fromValue(value);
    }

    QString jsonOf(const QJsonArray &array)
    {
        return QString::fromUtf8(QJsonDocument(array).toJson(QJsonDocument::Compact));
    }

    // One entry of History() as the core writes it (history.rs).
    QJsonObject historyEntry(quint64 uid, const QString &state)
    {
        return {{QStringLiteral("uid"), qint64(uid)},
                {QStringLiteral("time"), qint64(1700000000)},
                {QStringLiteral("kind"), QStringLiteral("inbound")},
                {QStringLiteral("state"), state},
                {QStringLiteral("device"), QStringLiteral("Laptop")},
                {QStringLiteral("payload_kind"), QStringLiteral("Files")},
                {QStringLiteral("files"), QJsonArray{QStringLiteral("a.txt")}},
                {QStringLiteral("text"), QString()},
                {QStringLiteral("total_bytes"), 10},
                {QStringLiteral("trusted"), false}};
    }

    // The a{sv} of a TransferUpdated signal, with the keys and types the core sends (dbus.rs).
    QVariantMap transferInfo(const QString &state, quint64 consent = 0, const QString &kind = QStringLiteral("inbound"))
    {
        return {{QStringLiteral("kind"), kind},
                {QStringLiteral("state"), state},
                {QStringLiteral("device"), QStringLiteral("Pixel")},
                {QStringLiteral("pin"), QString()},
                {QStringLiteral("preview"), QString()},
                {QStringLiteral("total_bytes"), u64(100)},
                {QStringLiteral("ack_bytes"), u64(0)},
                {QStringLiteral("payload_kind"), QStringLiteral("Files")},
                {QStringLiteral("files"), QStringLiteral("a.txt")},
                {QStringLiteral("saved_paths"), QString()},
                {QStringLiteral("text"), QString()},
                {QStringLiteral("trusted"), QString()},
                {QStringLiteral("history_uid"), u64(0)},
                {QStringLiteral("consent"), u64(consent)},
                {QStringLiteral("reason"), QString()},
                {QStringLiteral("always_accepted"), QString()}};
    }

    // The a{sv} of a DeviceFound signal (device_info in dbus.rs); a Bluetooth device has no address.
    QVariantMap deviceInfo(const QString &name, const QString &medium, const QString &trust = QString(), bool pairing = false)
    {
        const bool lan = medium == QLatin1String("lan");
        return {{QStringLiteral("name"), name},
                {QStringLiteral("ip"), lan ? QStringLiteral("192.168.1.5") : QString()},
                {QStringLiteral("port"), lan ? QStringLiteral("40000") : QString()},
                {QStringLiteral("device_type"), QStringLiteral("Phone")},
                {QStringLiteral("trust"), trust},
                {QStringLiteral("pairing"), pairing},
                {QStringLiteral("medium"), medium}};
    }

    const QString networkName = QStringLiteral("Home <5G>");
    const QString networkShown = QStringLiteral("Home ‹5G›");

    // The a{ss} of the LanReceive property (lan_receive_info in dbus.rs), for a wired network.
    QVariant lanState(const QString &state)
    {
        const QMap<QString, QString> lan{{QStringLiteral("state"), state}, {QStringLiteral("network"), networkName}, {QStringLiteral("uuid"), QStringLiteral("uuid-1")}, {QStringLiteral("zone"), QStringLiteral("public")}, {QStringLiteral("port"), QStringLiteral("29400")}, {QStringLiteral("wired"), QStringLiteral("true")}};
        return QVariant::fromValue(lan);
    }

    FakeCore::Handler refuse(const QString &errorName, const QString &text = QStringLiteral("refused"))
    {
        return [errorName, text](const QDBusMessage &call) { return call.createErrorReply(errorName, text); };
    }

    // The call stays open until the test answers it with FakeCore::reply.
    FakeCore::Handler leaveOpen()
    {
        return [](const QDBusMessage &) { return QDBusMessage(); };
    }

    QVariant valueOfSet(const QDBusMessage &call)
    {
        return call.arguments().value(2).value<QDBusVariant>().variant();
    }

    QByteArray stubRuns()
    {
        QFile log(stubLogPath);
        return log.open(QIODevice::ReadOnly) ? log.readAll() : QByteArray();
    }
}

class CoreBridgeContractTest : public QObject
{
    Q_OBJECT

private:
    bool startBridge()
    {
        m_bridge = std::make_unique<CoreBridge>();
        QSignalSpy ready(m_bridge.get(), &CoreBridge::firstPropertiesReady);
        return ready.wait(5000) && settle() && m_bridge->connected();
    }

    // A round trip to the fake on the connection of the bridge: what the bridge sent before has been handled by the fake (calls on one connection arrive in order), and what the fake answered or signalled before has reached the bridge (the replies come back in order too).
    bool barrier() const
    {
        QDBusMessage get = QDBusMessage::createMethodCall(m_core->uniqueName(), corePath, propertiesInterface, QStringLiteral("Get"));
        get << interfaceName << QStringLiteral("Version");
        QDBusPendingCallWatcher watcher(QDBusConnection::sessionBus().asyncCall(get));
        QSignalSpy finished(&watcher, &QDBusPendingCallWatcher::finished);
        return (!finished.isEmpty() || finished.wait(5000)) && !watcher.isError();
    }

    // Round trips until one of them brings no new call from the bridge, twice in a row: every reply was handled and what it started has been sent.
    bool settle() const
    {
        int quiet = 0;
        for (int round = 0; round < 100 && quiet < 2; ++round) {
            const qsizetype before = m_core->calls().size();
            if (!barrier()) {
                return false;
            }
            QCoreApplication::processEvents();
            quiet = m_core->calls().size() == before + 1 ? quiet + 1 : 0;
        }
        return quiet == 2;
    }

    bool emitAndSettle(const QString &member, const QVariantList &arguments) const
    {
        m_core->emitSignal(member, arguments);
        return settle();
    }

    int count(const QString &member) const
    {
        return int(m_core->calls(member).size());
    }

    // The Get or Set calls that name `property`.
    QList<QDBusMessage> propertyCalls(const QString &member, const QString &property) const
    {
        QList<QDBusMessage> selected;
        for (const QDBusMessage &call : m_core->calls(member)) {
            if (call.arguments().value(1).toString() == property) {
                selected << call;
            }
        }
        return selected;
    }

    QVariant transferData(int row, TransferModel::Role role) const
    {
        return m_bridge->transfers()->data(m_bridge->transfers()->index(row), role);
    }

    QVariant deviceData(int row, DeviceModel::Role role) const
    {
        return m_bridge->devices()->data(m_bridge->devices()->index(row), role);
    }

    // Puts a live transfer in the model: the core reports it as a signal.
    bool report(const QString &id, const QString &state, quint64 consent = 0, const QString &kind = QStringLiteral("inbound")) const
    {
        return emitAndSettle(QStringLiteral("TransferUpdated"), {id, QVariant(transferInfo(state, consent, kind))});
    }

private Q_SLOTS:
    // The bridge talks to whatever owns the name on the session bus: it must be the bus of this test, or a core of the desktop could answer.
    void initTestCase()
    {
        QVERIFY(homeIsIsolated());
        QVERIFY(QDBusConnection::sessionBus().isConnected());
        FakeCore guard(busAddress);
        guard.takeName();
        const QDBusReply<QString> owner = QDBusConnection::sessionBus().interface()->serviceOwner(coreService);
        QVERIFY2(owner.isValid() && owner.value() == guard.uniqueName(), "the session bus is not the bus of the test");
    }

    // The payloads the cases send have the keys and types of src/core/dbus-payloads.txt, which a test in src/core/dbus.rs keeps equal to what the core builds; without this a case could pass on a key the core never sends.
    void thePayloadsAreTheCores()
    {
        QFile file(QStringLiteral(":/core/dbus-payloads.txt"));
        QVERIFY(file.open(QIODevice::ReadOnly | QIODevice::Text));
        QMap<QString, QStringList> core;
        for (const QString &line : QString::fromUtf8(file.readAll()).split(QLatin1Char('\n'), Qt::SkipEmptyParts)) {
            const QStringList fields = line.split(QLatin1Char(' '));
            QCOMPARE(fields.size(), 3);
            core[fields.at(0)] << fields.at(1) + QLatin1Char(' ') + fields.at(2);
        }
        const auto namesAndTypes = [](const QVariantMap &payload) {
            QStringList lines;
            for (auto entry = payload.cbegin(); entry != payload.cend(); ++entry) {
                lines << entry.key() + QLatin1Char(' ') + QString::fromLatin1(QDBusMetaType::typeToSignature(entry.value().metaType()));
            }
            return lines;
        };
        QCOMPARE(namesAndTypes(transferInfo(QStringLiteral("Finished"))), core.value(QStringLiteral("TransferUpdated")));
        QCOMPARE(namesAndTypes(deviceInfo(QStringLiteral("Pixel"), QStringLiteral("lan"))), core.value(QStringLiteral("DeviceFound")));
        QCOMPARE(namesAndTypes(deviceInfo(QStringLiteral("Pixel"), QStringLiteral("ble"))), core.value(QStringLiteral("DeviceFound")));
    }

    // The fake is what the other cases rely on to notice a wrong call: each mistake must come back as the error name and be recorded. The calls go to its unique name, so it needs no service name.
    void theFakeRejectsWhatTheXmlDoesNotAllow()
    {
        FakeCore fake(busAddress);
        const auto call = [&fake](const QString &interface, const QString &method, const QVariantList &arguments) {
            QDBusMessage message = QDBusMessage::createMethodCall(fake.uniqueName(), corePath, interface, method);
            message.setArguments(arguments);
            return QDBusConnection::sessionBus().call(message, QDBus::Block, 5000);
        };
        const auto variant = [](const QVariant &value) { return QVariant::fromValue(QDBusVariant(value)); };
        const QString invalidArgs = QStringLiteral("org.freedesktop.DBus.Error.InvalidArgs");
        const QString unknownProperty = QStringLiteral("org.freedesktop.DBus.Error.UnknownProperty");

        QDBusMessage reply = call(propertiesInterface, QStringLiteral("Get"), {interfaceName, QStringLiteral("TransferBusy")});
        QCOMPARE(reply.type(), QDBusMessage::ReplyMessage);
        QVERIFY(fake.violations().isEmpty());

        reply = call(interfaceName, QStringLiteral("NoSuchMethod"), {});
        QCOMPARE(reply.errorName(), QStringLiteral("org.freedesktop.DBus.Error.UnknownMethod"));
        QCOMPARE(fake.violations().size(), 1);

        reply = call(interfaceName, QStringLiteral("Cancel"), {42});
        QCOMPARE(reply.errorName(), invalidArgs);
        QCOMPARE(fake.violations().size(), 2);

        reply = call(propertiesInterface, QStringLiteral("Set"), {interfaceName, QStringLiteral("Version"), variant(QStringLiteral("9.9"))});
        QCOMPARE(reply.errorName(), unknownProperty);
        QCOMPARE(fake.violations().size(), 3);

        reply = call(propertiesInterface, QStringLiteral("Set"), {interfaceName, QStringLiteral("TrayIcon"), variant(QStringLiteral("yes"))});
        QCOMPARE(reply.errorName(), invalidArgs);
        QCOMPARE(fake.violations().size(), 4);

        reply = call(propertiesInterface, QStringLiteral("Get"), {interfaceName, QStringLiteral("NoSuchProperty")});
        QCOMPARE(reply.errorName(), unknownProperty);
        QCOMPARE(fake.violations().size(), 5);

        reply = call(QStringLiteral("org.example.Other"), QStringLiteral("Cancel"), {QStringLiteral("x")});
        QCOMPARE(reply.errorName(), QStringLiteral("org.freedesktop.DBus.Error.UnknownInterface"));
        QCOMPARE(fake.violations().size(), 6);
    }

    void init()
    {
        removeDesktopFiles();
        m_core = std::make_unique<FakeCore>(busAddress);
        m_core->takeName();
    }

    void cleanup()
    {
        m_bridge.reset();
        const QStringList violations = m_core ? m_core->violations() : QStringList();
        m_core.reset();
        QVERIFY2(violations.isEmpty(), qPrintable(violations.join(QLatin1Char('\n'))));
    }

    void connectsToARunningCore()
    {
        QVERIFY(startBridge());
        QVERIFY(m_bridge->connected());
        QVERIFY(!m_bridge->serviceStarting());
        QCOMPARE(count(QStringLiteral("GetAll")), 1);
        QCOMPARE(m_core->calls(QStringLiteral("GetAll")).value(0).arguments().value(0).toString(), interfaceName);
        // A fresh core is told whether the window shows.
        const QList<QDBusMessage> window = propertyCalls(QStringLiteral("Set"), QStringLiteral("WindowOpen"));
        QCOMPARE(window.size(), 1);
        QCOMPARE(valueOfSet(window.constFirst()), QVariant(false));
        for (const QString &method : {QStringLiteral("History"), QStringLiteral("HistorySize"), QStringLiteral("TrustedDevices"), QStringLiteral("AllowedDevices")}) {
            QCOMPARE(count(method), 1);
        }
        QCOMPARE(count(QStringLiteral("StartDiscovery")), 0);
    }

    void readsEveryPropertyFromGetAll_data()
    {
        QTest::addColumn<QString>("property");
        QTest::addColumn<QVariant>("value");
        QTest::addColumn<QString>("qmlName");
        QTest::addColumn<QString>("shown");
        // Each value differs from the bridge's initial one: true or non-zero where it starts at zero, false where it starts at true.
        QTest::newRow("Visible") << QStringLiteral("Visible") << QVariant(false) << QStringLiteral("visible") << QStringLiteral("false");
        QTest::newRow("VisibleUntil") << QStringLiteral("VisibleUntil") << i64(1900000000) << QStringLiteral("visibleUntil") << QStringLiteral("1900000000");
        QTest::newRow("DeviceName") << QStringLiteral("DeviceName") << QVariant(QStringLiteral("Kitchen PC")) << QStringLiteral("deviceName") << QStringLiteral("Kitchen PC");
        QTest::newRow("DownloadDir") << QStringLiteral("DownloadDir") << QVariant(QStringLiteral("/srv/in")) << QStringLiteral("downloadDir") << QStringLiteral("/srv/in");
        QTest::newRow("StaticPort") << QStringLiteral("StaticPort") << u32(4040) << QStringLiteral("staticPort") << QStringLiteral("4040");
        QTest::newRow("Suspended") << QStringLiteral("Suspended") << QVariant(true) << QStringLiteral("suspended") << QStringLiteral("true");
        QTest::newRow("HideWhenDnd") << QStringLiteral("HideWhenDnd") << QVariant(false) << QStringLiteral("hideWhenDnd") << QStringLiteral("false");
        QTest::newRow("HistoryEnabled") << QStringLiteral("HistoryEnabled") << QVariant(false) << QStringLiteral("historyEnabled") << QStringLiteral("false");
        QTest::newRow("HistoryKeepDays") << QStringLiteral("HistoryKeepDays") << u32(30) << QStringLiteral("historyKeepDays") << QStringLiteral("30");
        QTest::newRow("HideHistoryFilters") << QStringLiteral("HideHistoryFilters") << QVariant(true) << QStringLiteral("hideHistoryFilters") << QStringLiteral("true");
        QTest::newRow("TrayIcon") << QStringLiteral("TrayIcon") << QVariant(true) << QStringLiteral("trayIcon") << QStringLiteral("true");
        QTest::newRow("DolphinIntegration") << QStringLiteral("DolphinIntegration") << QVariant(false) << QStringLiteral("dolphinIntegration") << QStringLiteral("false");
        QTest::newRow("TrustedDevicesEnabled") << QStringLiteral("TrustedDevicesEnabled") << QVariant(false) << QStringLiteral("trustedDevicesEnabled") << QStringLiteral("false");
        QTest::newRow("TrustedDevicesReset") << QStringLiteral("TrustedDevicesReset") << QVariant(true) << QStringLiteral("trustedDevicesReset") << QStringLiteral("true");
        QTest::newRow("WifiUpgrade") << QStringLiteral("WifiUpgrade") << QVariant(true) << QStringLiteral("wifiUpgrade") << QStringLiteral("true");
        QTest::newRow("WifiAutoJoin") << QStringLiteral("WifiAutoJoin") << QVariant(true) << QStringLiteral("wifiAutoJoin") << QStringLiteral("true");
        QTest::newRow("InsecureHotspotAllowed") << QStringLiteral("InsecureHotspotAllowed") << QVariant(true) << QStringLiteral("insecureHotspotAllowed") << QStringLiteral("true");
    }

    void readsEveryPropertyFromGetAll()
    {
        QFETCH(QString, property);
        QFETCH(QVariant, value);
        QFETCH(QString, qmlName);
        QFETCH(QString, shown);
        m_core->setValue(property, value);
        QVERIFY(startBridge());
        QCOMPARE(m_bridge->property(qUtf8Printable(qmlName)).toString(), shown);
    }

    void settersWriteTheRightPropertyAndType_data()
    {
        QTest::addColumn<QString>("property");
        QTest::addColumn<QString>("qmlName");
        QTest::addColumn<QVariant>("set");
        QTest::addColumn<int>("wireType");
        QTest::addColumn<QString>("wireValue");
        // After the first read the bridge holds the zero values of the fake, so each of these changes something.
        QTest::newRow("Visible") << QStringLiteral("Visible") << QStringLiteral("visible") << QVariant(true) << int(QMetaType::Bool) << QStringLiteral("true");
        QTest::newRow("DeviceName") << QStringLiteral("DeviceName") << QStringLiteral("deviceName") << QVariant(QStringLiteral("Den")) << int(QMetaType::QString) << QStringLiteral("Den");
        QTest::newRow("DownloadDir") << QStringLiteral("DownloadDir") << QStringLiteral("downloadDir") << QVariant(QStringLiteral("/srv/in")) << int(QMetaType::QString) << QStringLiteral("/srv/in");
        QTest::newRow("StaticPort") << QStringLiteral("StaticPort") << QStringLiteral("staticPort") << QVariant(4242) << int(QMetaType::UInt) << QStringLiteral("4242");
        QTest::newRow("HideWhenDnd") << QStringLiteral("HideWhenDnd") << QStringLiteral("hideWhenDnd") << QVariant(true) << int(QMetaType::Bool) << QStringLiteral("true");
        QTest::newRow("HistoryEnabled") << QStringLiteral("HistoryEnabled") << QStringLiteral("historyEnabled") << QVariant(true) << int(QMetaType::Bool) << QStringLiteral("true");
        QTest::newRow("HistoryKeepDays") << QStringLiteral("HistoryKeepDays") << QStringLiteral("historyKeepDays") << QVariant(30) << int(QMetaType::UInt) << QStringLiteral("30");
        QTest::newRow("HideHistoryFilters") << QStringLiteral("HideHistoryFilters") << QStringLiteral("hideHistoryFilters") << QVariant(true) << int(QMetaType::Bool) << QStringLiteral("true");
        QTest::newRow("TrayIcon") << QStringLiteral("TrayIcon") << QStringLiteral("trayIcon") << QVariant(true) << int(QMetaType::Bool) << QStringLiteral("true");
        QTest::newRow("TrustedDevicesEnabled") << QStringLiteral("TrustedDevicesEnabled") << QStringLiteral("trustedDevicesEnabled") << QVariant(true) << int(QMetaType::Bool) << QStringLiteral("true");
        QTest::newRow("DolphinIntegration") << QStringLiteral("DolphinIntegration") << QStringLiteral("dolphinIntegration") << QVariant(true) << int(QMetaType::Bool) << QStringLiteral("true");
        QTest::newRow("WifiAutoJoin") << QStringLiteral("WifiAutoJoin") << QStringLiteral("wifiAutoJoin") << QVariant(true) << int(QMetaType::Bool) << QStringLiteral("true");
    }

    void settersWriteTheRightPropertyAndType()
    {
        QFETCH(QString, property);
        QFETCH(QString, qmlName);
        QFETCH(QVariant, set);
        QFETCH(int, wireType);
        QFETCH(QString, wireValue);
        QVERIFY(startBridge());
        QVERIFY(m_bridge->setProperty(qUtf8Printable(qmlName), set));
        QTRY_COMPARE(propertyCalls(QStringLiteral("Set"), property).size(), 1);
        const QVariant sent = valueOfSet(propertyCalls(QStringLiteral("Set"), property).constFirst());
        QCOMPARE(sent.typeId(), wireType);
        QCOMPARE(sent.toString(), wireValue);
        // The fake keeps what it was given, so the read that follows a write shows it.
        QVERIFY(settle());
        QCOMPARE(m_bridge->property(qUtf8Printable(qmlName)).toString(), wireValue);
    }

    void windowOpenIsWrittenAsyncAndSync_data()
    {
        QTest::addColumn<bool>("sync");
        QTest::addColumn<int>("writesAfterARepeat");
        QTest::newRow("async") << false << 2;
        // A sync write is sent even when the value is unchanged, because the async write of it may not have left before the process ends.
        QTest::newRow("sync") << true << 3;
    }

    void windowOpenIsWrittenAsyncAndSync()
    {
        QFETCH(bool, sync);
        QFETCH(int, writesAfterARepeat);
        QVERIFY(startBridge());
        m_bridge->setWindowOpen(true, sync);
        QTRY_COMPARE(propertyCalls(QStringLiteral("Set"), QStringLiteral("WindowOpen")).size(), 2);
        QCOMPARE(valueOfSet(propertyCalls(QStringLiteral("Set"), QStringLiteral("WindowOpen")).constLast()), QVariant(true));
        m_bridge->setWindowOpen(true, sync);
        QVERIFY(settle());
        QCOMPARE(propertyCalls(QStringLiteral("Set"), QStringLiteral("WindowOpen")).size(), writesAfterARepeat);
    }

    void aRefusedSetShowsTheCoresValue()
    {
        QVERIFY(startBridge());
        m_core->onCall(QStringLiteral("Set"), refuse(failed));
        QSignalSpy errors(m_bridge.get(), &CoreBridge::errorOccurred);
        m_bridge->setTrayIcon(true);
        // Shown at once...
        QVERIFY(m_bridge->trayIcon());
        // ...and taken back when the core says no.
        QTRY_VERIFY(!m_bridge->trayIcon());
        QCOMPARE(errors.size(), 1);
        QCOMPARE(errors.at(0).at(0).toString(), QStringLiteral("refused"));
    }

    void transferBusyIsReadFromTheCore()
    {
        m_core->setValue(QStringLiteral("TransferBusy"), QVariant(true));
        QVERIFY(startBridge());
        QCOMPARE(m_bridge->transfers()->rowCount(), 0);
        // The calls block the GUI thread; the fake answers from its own.
        QVERIFY(m_bridge->transferActive());
        QVERIFY(m_bridge->transferLive());
        m_core->setValue(QStringLiteral("TransferBusy"), QVariant(false));
        QVERIFY(!m_bridge->transferActive());
        QCOMPARE(propertyCalls(QStringLiteral("Get"), QStringLiteral("TransferBusy")).size(), 3);
        QCOMPARE(propertyCalls(QStringLiteral("Get"), QStringLiteral("TransferBusy")).value(0).arguments().value(0).toString(), interfaceName);
        // Nobody to ask: the model decides, and nothing is sent.
        m_core->setValue(QStringLiteral("TransferBusy"), QVariant(true));
        m_core->releaseName();
        QVERIFY(!m_bridge->transferActive());
        QCOMPARE(propertyCalls(QStringLiteral("Get"), QStringLiteral("TransferBusy")).size(), 3);
    }

    void historyIsParsed()
    {
        const QJsonObject first{{QStringLiteral("uid"), qint64(firstUid)},
                                {QStringLiteral("time"), qint64(1700000000)},
                                {QStringLiteral("kind"), QStringLiteral("inbound")},
                                {QStringLiteral("state"), QStringLiteral("Finished")},
                                {QStringLiteral("device"), phoneName},
                                {QStringLiteral("payload_kind"), QStringLiteral("Files")},
                                {QStringLiteral("files"), QJsonArray{QStringLiteral("a.txt"), QStringLiteral("b.txt")}},
                                {QStringLiteral("text"), QString()},
                                {QStringLiteral("total_bytes"), 1234},
                                {QStringLiteral("trusted"), true}};
        const QJsonObject second{{QStringLiteral("uid"), qint64(secondUid)},
                                 {QStringLiteral("time"), qint64(1700000100)},
                                 {QStringLiteral("kind"), QStringLiteral("outbound")},
                                 {QStringLiteral("state"), QStringLiteral("Cancelled")},
                                 {QStringLiteral("device"), QStringLiteral("Laptop")},
                                 {QStringLiteral("payload_kind"), QStringLiteral("Text")},
                                 {QStringLiteral("files"), QJsonArray()},
                                 {QStringLiteral("text"), QStringLiteral("hello")},
                                 {QStringLiteral("total_bytes"), 0},
                                 {QStringLiteral("trusted"), false}};
        m_core->setReply(QStringLiteral("History"), jsonOf({first, second}));
        QVERIFY(startBridge());
        QCOMPARE(m_bridge->transfers()->rowCount(), 2);

        QCOMPARE(transferData(0, TransferModel::HistoryUidRole).toULongLong(), firstUid);
        QCOMPARE(transferData(0, TransferModel::KindRole).toString(), QStringLiteral("inbound"));
        QCOMPARE(transferData(0, TransferModel::StateRole).toString(), QStringLiteral("Finished"));
        QCOMPARE(transferData(0, TransferModel::DeviceRole).toString(), phoneShown);
        QCOMPARE(transferData(0, TransferModel::TrustedRole).toString(), phoneShown);
        QCOMPARE(transferData(0, TransferModel::PayloadKindRole).toString(), QStringLiteral("Files"));
        QCOMPARE(transferData(0, TransferModel::FilesRole).toStringList(), (QStringList{QStringLiteral("a.txt"), QStringLiteral("b.txt")}));
        QCOMPARE(transferData(0, TransferModel::TotalBytesRole).toLongLong(), 1234LL);
        QCOMPARE(transferData(0, TransferModel::AckBytesRole).toLongLong(), 1234LL);
        QCOMPARE(transferData(0, TransferModel::TimeRole).toLongLong(), 1700000000LL);

        QCOMPARE(transferData(1, TransferModel::HistoryUidRole).toULongLong(), secondUid);
        QCOMPARE(transferData(1, TransferModel::KindRole).toString(), QStringLiteral("outbound"));
        QCOMPARE(transferData(1, TransferModel::StateRole).toString(), QStringLiteral("Cancelled"));
        QCOMPARE(transferData(1, TransferModel::TrustedRole).toString(), QString());
        QCOMPARE(transferData(1, TransferModel::PayloadKindRole).toString(), QStringLiteral("Text"));
        QCOMPARE(transferData(1, TransferModel::TextRole).toString(), QStringLiteral("hello"));
        QCOMPARE(transferData(1, TransferModel::AckBytesRole).toLongLong(), 0LL);
    }

    void deviceListsAreParsed()
    {
        const QString laptop = QStringLiteral("Laptop <A>");
        const QString mac = QStringLiteral("aa:bb:cc:dd:ee:ff");
        const QJsonObject paired{{QStringLiteral("name"), laptop},
                                 {QStringLiteral("fingerprint"), QStringLiteral("ab:cd")},
                                 {QStringLiteral("public_key"), QStringLiteral("AAAA")},
                                 {QStringLiteral("paired_at"), qint64(1700000000)}};
        m_core->setReply(QStringLiteral("TrustedDevices"), jsonOf({paired}));
        m_core->setReply(QStringLiteral("AllowedDevices"), jsonOf({QJsonObject{{QStringLiteral("name"), phoneName}, {QStringLiteral("mac"), mac}}}));
        QVERIFY(startBridge());

        const QVariantList trusted = m_bridge->trustedDevices();
        QCOMPARE(trusted.size(), 1);
        QCOMPARE(trusted.at(0).toMap().value(QStringLiteral("name")).toString(), QStringLiteral("Laptop ‹A›"));
        QCOMPARE(trusted.at(0).toMap().value(QStringLiteral("fingerprint")).toString(), QStringLiteral("ab:cd"));
        QCOMPARE(trusted.at(0).toMap().value(QStringLiteral("public_key")).toString(), QStringLiteral("AAAA"));
        const QVariantList allowed = m_bridge->allowedDevices();
        QCOMPARE(allowed.size(), 1);
        // The core matches on the name as it sent it; the title is what is shown.
        QCOMPARE(allowed.at(0).toMap().value(QStringLiteral("name")).toString(), phoneName);
        QCOMPARE(allowed.at(0).toMap().value(QStringLiteral("title")).toString(), phoneShown);
        QCOMPARE(allowed.at(0).toMap().value(QStringLiteral("mac")).toString(), mac);

        // Forgetting a device sends what the core listed and reads the list again.
        m_core->setReply(QStringLiteral("AllowedDevices"), QStringLiteral("[]"));
        m_bridge->forgetAllowed(phoneName, mac);
        QTRY_VERIFY(m_bridge->allowedDevices().isEmpty());
        const QVariantList forgotten = m_core->calls(QStringLiteral("ForgetAllowed")).value(0).arguments();
        QCOMPARE(forgotten.at(0).toString(), phoneName);
        QCOMPARE(forgotten.at(1).toString(), mac);

        // A change of the paired computers is read again.
        m_core->setReply(QStringLiteral("TrustedDevices"), jsonOf({paired, QJsonObject{{QStringLiteral("name"), QStringLiteral("Desk")}, {QStringLiteral("fingerprint"), QStringLiteral("ef:01")}}}));
        QVERIFY(emitAndSettle(QStringLiteral("TrustedChanged"), {}));
        QCOMPARE(m_bridge->trustedDevices().size(), 2);
    }

    void removeHistoryEntry()
    {
        m_core->setReply(QStringLiteral("History"), jsonOf({historyEntry(firstUid, QStringLiteral("Finished")), historyEntry(secondUid, QStringLiteral("Cancelled"))}));
        QVERIFY(startBridge());
        QCOMPARE(m_bridge->transfers()->rowCount(), 2);
        m_bridge->removeTransfer(0);
        QTRY_COMPARE(m_bridge->transfers()->rowCount(), 1);
        QCOMPARE(count(QStringLiteral("RemoveHistory")), 1);
        QCOMPARE(m_core->calls(QStringLiteral("RemoveHistory")).value(0).arguments().value(0).toULongLong(), firstUid);
        QCOMPARE(transferData(0, TransferModel::HistoryUidRole).toULongLong(), secondUid);
    }

    void aRefusedRemoveKeepsTheRow()
    {
        m_core->setReply(QStringLiteral("History"), jsonOf({historyEntry(firstUid, QStringLiteral("Finished"))}));
        m_core->onCall(QStringLiteral("RemoveHistory"), refuse(failed));
        QVERIFY(startBridge());
        QSignalSpy errors(m_bridge.get(), &CoreBridge::errorOccurred);
        m_bridge->removeSavedTransfer(firstUid);
        QTRY_COMPARE(errors.size(), 1);
        QVERIFY(settle());
        QCOMPARE(m_bridge->transfers()->rowCount(), 1);
    }

    void clearHistory()
    {
        m_core->setReply(QStringLiteral("History"), jsonOf({historyEntry(firstUid, QStringLiteral("Finished")), historyEntry(secondUid, QStringLiteral("Cancelled"))}));
        m_core->setReply(QStringLiteral("HistorySize"), u64(4096));
        QVERIFY(startBridge());
        QCOMPARE(m_bridge->historyBytes(), qulonglong(4096));
        m_core->setReply(QStringLiteral("HistorySize"), u64(0));
        m_bridge->clearHistory();
        QTRY_COMPARE(m_bridge->transfers()->rowCount(), 0);
        // The size is read again, and shown.
        QTRY_COMPARE(m_bridge->historyBytes(), qulonglong(0));
        QCOMPARE(count(QStringLiteral("ClearHistory")), 1);
        QCOMPARE(count(QStringLiteral("HistorySize")), 2);
    }

    void historySizeAfterAFinalEvent()
    {
        m_core->setReply(QStringLiteral("HistorySize"), u64(1000));
        QVERIFY(startBridge());
        QCOMPARE(m_bridge->historyBytes(), qulonglong(1000));
        m_core->setReply(QStringLiteral("HistorySize"), u64(5000));
        QVERIFY(report(lanId, QStringLiteral("SendingFiles"), 0, QStringLiteral("outbound")));
        QCOMPARE(count(QStringLiteral("HistorySize")), 1);
        QVERIFY(report(lanId, QStringLiteral("Finished"), 0, QStringLiteral("outbound")));
        QTRY_COMPARE(m_bridge->historyBytes(), qulonglong(5000));
        QCOMPARE(count(QStringLiteral("HistorySize")), 2);
    }

    void answersCarryTheLatestToken()
    {
        const QString id = QStringLiteral("ble:1");
        QVERIFY(startBridge());
        QVERIFY(report(id, QStringLiteral("WaitingForUserConsent"), 7));
        // The same id again with another consent: a new offer, and only its token counts.
        QVERIFY(report(id, QStringLiteral("WaitingForUserConsent"), 9));
        m_bridge->accept(id);
        m_bridge->decline(id);
        m_bridge->acceptAndTrust(id);
        QTRY_COMPARE(count(QStringLiteral("AnswerTransfer")), 3);
        const QList<QDBusMessage> answers = m_core->calls(QStringLiteral("AnswerTransfer"));
        const QStringList words{QStringLiteral("accept"), QStringLiteral("decline"), QStringLiteral("accept_and_trust")};
        for (int i = 0; i < 3; ++i) {
            QCOMPARE(answers.at(i).arguments().value(0).toString(), id);
            QCOMPARE(answers.at(i).arguments().value(1).toULongLong(), quint64(9));
            QCOMPARE(answers.at(i).arguments().value(2).toString(), words.at(i));
        }

        // No consent reported: refused without asking the core.
        QVERIFY(report(QStringLiteral("ble:2"), QStringLiteral("Initial"), 0));
        QSignalSpy refused(m_bridge.get(), &CoreBridge::answerRefused);
        m_bridge->accept(QStringLiteral("ble:2"));
        QCOMPARE(refused.size(), 1);
        QVERIFY(settle());
        QCOMPARE(count(QStringLiteral("AnswerTransfer")), 3);
    }

    void answerErrorsAreClassified_data()
    {
        QTest::addColumn<QString>("error");
        QTest::addColumn<bool>("stale");
        QTest::addColumn<QString>("message");
        const QString gone = QStringLiteral("This transfer is no longer waiting for an answer");
        QTest::newRow("NotWaiting") << QStringLiteral("NotWaiting") << true << gone;
        QTest::newRow("Expired") << QStringLiteral("Expired") << true << gone;
        QTest::newRow("StaleToken") << QStringLiteral("StaleToken") << true << gone;
        QTest::newRow("NoMac") << QStringLiteral("NoMac") << false << QStringLiteral("This device cannot be trusted: its network address is not known");
        QTest::newRow("NoName") << QStringLiteral("NoName") << false << QStringLiteral("This device cannot be trusted: it sent no name");
        QTest::newRow("DeviceChanged") << QStringLiteral("DeviceChanged") << false << QStringLiteral("This device cannot be trusted: its network address now belongs to another device");
        QTest::newRow("NotRunning") << QStringLiteral("NotRunning") << false << QStringLiteral("The sharing service is not running. Restart KuickShare and try again");
        QTest::newRow("InvalidArgs") << QStringLiteral("InvalidArgs") << false << QStringLiteral("bad answer");
    }

    // The names are those of AnswerError in dbus.rs. A stale prompt goes away (`answerRefused`); for the others the prompt stays (`answerNotApplied`).
    void answerErrorsAreClassified()
    {
        QFETCH(QString, error);
        QFETCH(bool, stale);
        QFETCH(QString, message);
        const QString id = QStringLiteral("ble:1");
        m_core->onCall(QStringLiteral("AnswerTransfer"), refuse(errorPrefix + error, QStringLiteral("bad answer")));
        QVERIFY(startBridge());
        QVERIFY(report(id, QStringLiteral("WaitingForUserConsent"), 5));
        QSignalSpy errors(m_bridge.get(), &CoreBridge::errorOccurred);
        QSignalSpy refused(m_bridge.get(), &CoreBridge::answerRefused);
        QSignalSpy notApplied(m_bridge.get(), &CoreBridge::answerNotApplied);
        m_bridge->accept(id);
        QTRY_COMPARE(errors.size(), 1);
        QVERIFY(settle());
        QCOMPARE(errors.at(0).at(0).toString(), message);
        QCOMPARE(refused.size(), stale ? 1 : 0);
        QCOMPARE(notApplied.size(), stale ? 0 : 1);
    }

    void sendShowsAStartingRowAtOnce_data()
    {
        QTest::addColumn<QString>("kind");
        QTest::newRow("files") << QStringLiteral("files");
        QTest::newRow("text") << QStringLiteral("text");
        QTest::newRow("url") << QStringLiteral("url");
    }

    void sendShowsAStartingRowAtOnce()
    {
        QFETCH(QString, kind);
        const QStringList files{QStringLiteral("/tmp/a.txt"), QStringLiteral("/tmp/b.txt")};
        QVERIFY(startBridge());
        QVERIFY(emitAndSettle(QStringLiteral("DeviceFound"), {lanId, QVariant(deviceInfo(phoneName, QStringLiteral("lan")))}));
        QSignalSpy requested(m_bridge.get(), &CoreBridge::sendRequested);
        if (kind == QLatin1String("files")) {
            m_bridge->sendFiles(lanId, files);
        } else {
            m_bridge->sendText(lanId, QStringLiteral("hello"), kind == QLatin1String("url"));
        }

        // Before anything went on the bus.
        QCOMPARE(m_bridge->transfers()->rowCount(), 1);
        QCOMPARE(transferData(0, TransferModel::IdRole).toString(), lanId);
        QCOMPARE(transferData(0, TransferModel::StateRole).toString(), QStringLiteral("Starting"));
        QCOMPARE(transferData(0, TransferModel::KindRole).toString(), QStringLiteral("outbound"));
        QCOMPARE(transferData(0, TransferModel::DeviceRole).toString(), phoneShown);

        if (kind == QLatin1String("files")) {
            QCOMPARE(transferData(0, TransferModel::FilesRole).toStringList(), files);
            QCOMPARE(requested.size(), 1);
            QCOMPARE(requested.at(0).at(0).toString(), lanId);
            QCOMPARE(requested.at(0).at(1).toString(), phoneShown);
            QCOMPARE(requested.at(0).at(2).toInt(), 2);
            QTRY_COMPARE(count(QStringLiteral("SendFiles")), 1);
            const QVariantList arguments = m_core->calls(QStringLiteral("SendFiles")).value(0).arguments();
            QCOMPARE(arguments.at(0).toString(), lanId);
            QCOMPARE(arguments.at(1).toStringList(), files);
        } else {
            QCOMPARE(transferData(0, TransferModel::PayloadKindRole).toString(), kind);
            QCOMPARE(transferData(0, TransferModel::TextRole).toString(), QStringLiteral("hello"));
            QCOMPARE(requested.size(), 0);
            QTRY_COMPARE(count(QStringLiteral("SendText")), 1);
            const QVariantList arguments = m_core->calls(QStringLiteral("SendText")).value(0).arguments();
            QCOMPARE(arguments.at(0).toString(), lanId);
            QCOMPARE(arguments.at(1).toString(), QStringLiteral("hello"));
            QCOMPARE(arguments.at(2).toString(), kind);
        }

        // The first report of the core takes the row over.
        QVERIFY(report(lanId, QStringLiteral("SendingFiles"), 0, QStringLiteral("outbound")));
        QCOMPARE(m_bridge->transfers()->rowCount(), 1);
        QCOMPARE(transferData(0, TransferModel::StateRole).toString(), QStringLiteral("SendingFiles"));
    }

    void aRefusedSendFailsItsRow_data()
    {
        QTest::addColumn<QString>("method");
        QTest::addColumn<int>("refusedSignals");
        // Only a send of files has a Plasma job to end (`hasJob` in `startSend`), so only it emits `sendRefused`.
        QTest::newRow("files") << QStringLiteral("SendFiles") << 1;
        QTest::newRow("text") << QStringLiteral("SendText") << 0;
    }

    void aRefusedSendFailsItsRow()
    {
        QFETCH(QString, method);
        QFETCH(int, refusedSignals);
        m_core->onCall(method, refuse(failed));
        QVERIFY(startBridge());
        QSignalSpy refused(m_bridge.get(), &CoreBridge::sendRefused);
        if (method == QLatin1String("SendFiles")) {
            m_bridge->sendFiles(lanId, {QStringLiteral("/tmp/a.txt")});
        } else {
            m_bridge->sendText(lanId, QStringLiteral("hello"), false);
        }
        QCOMPARE(transferData(0, TransferModel::StateRole).toString(), QStringLiteral("Starting"));
        QTRY_COMPARE(transferData(0, TransferModel::StateRole).toString(), QStringLiteral("Disconnected"));
        QCOMPARE(refused.size(), refusedSignals);
        if (refusedSignals > 0) {
            QCOMPARE(refused.at(0).at(0).toString(), lanId);
        }
    }

    void cancelEndsAPendingSend()
    {
        QVERIFY(startBridge());
        m_bridge->sendFiles(lanId, {QStringLiteral("/tmp/a.txt")});
        QSignalSpy changed(m_bridge.get(), &CoreBridge::transferChanged);
        QSignalSpy ended(m_bridge.get(), &CoreBridge::transferEnded);
        m_bridge->cancel(lanId);
        QCOMPARE(transferData(0, TransferModel::StateRole).toString(), QStringLiteral("Cancelled"));
        QCOMPARE(changed.size(), 1);
        QCOMPARE(changed.at(0).at(0).toString(), lanId);
        QCOMPARE(ended.size(), 1);
        QCOMPARE(ended.at(0).at(1).toString(), QStringLiteral("Cancelled"));
        QTRY_COMPARE(count(QStringLiteral("Cancel")), 1);
        QCOMPARE(m_core->calls(QStringLiteral("Cancel")).value(0).arguments().value(0).toString(), lanId);

        // An id the shell does not know is still passed on, and changes no row.
        m_bridge->cancel(QStringLiteral("ghost"));
        QTRY_COMPARE(count(QStringLiteral("Cancel")), 2);
        QVERIFY(settle());
        QCOMPARE(changed.size(), 1);
    }

    void discoveryCalls()
    {
        QVERIFY(startBridge());
        m_bridge->startDiscovery();
        // Called again while it runs, it makes the core search again.
        m_bridge->startDiscovery();
        m_bridge->scanBluetooth();
        QTRY_COMPARE(count(QStringLiteral("StartDiscovery")), 2);
        QTRY_COMPARE(count(QStringLiteral("ScanBluetooth")), 1);
        QCOMPARE(count(QStringLiteral("StopDiscovery")), 0);
    }

    void pairingRoundTrip()
    {
        QVERIFY(startBridge());
        QSignalSpy codes(m_bridge.get(), &CoreBridge::pairingCode);
        QSignalSpy finished(m_bridge.get(), &CoreBridge::pairingFinished);
        m_bridge->setPairing(true);
        m_bridge->pairWith(QStringLiteral("ble:G483"));
        QVERIFY(emitAndSettle(QStringLiteral("PairingCode"), {QStringLiteral("123456"), phoneName}));
        QCOMPARE(codes.size(), 1);
        QCOMPARE(codes.at(0).at(0).toString(), QStringLiteral("123456"));
        QCOMPARE(codes.at(0).at(1).toString(), phoneShown);
        m_bridge->confirmPairing(true);
        QVERIFY(emitAndSettle(QStringLiteral("PairingFinished"), {true, phoneName, QStringLiteral("Paired <ok>")}));
        QCOMPARE(finished.size(), 1);
        QCOMPARE(finished.at(0).at(0).toBool(), true);
        QCOMPARE(finished.at(0).at(1).toString(), phoneShown);
        QCOMPARE(finished.at(0).at(2).toString(), QStringLiteral("Paired ‹ok›"));
        m_bridge->unpair(QStringLiteral("ab:cd"));
        QTRY_COMPARE(count(QStringLiteral("Unpair")), 1);

        QCOMPARE(m_core->calls(QStringLiteral("SetPairing")).value(0).arguments().value(0).toBool(), true);
        QCOMPARE(m_core->calls(QStringLiteral("PairWith")).value(0).arguments().value(0).toString(), QStringLiteral("ble:G483"));
        QCOMPARE(m_core->calls(QStringLiteral("ConfirmPairing")).value(0).arguments().value(0).toBool(), true);
        QCOMPARE(m_core->calls(QStringLiteral("Unpair")).value(0).arguments().value(0).toString(), QStringLiteral("ab:cd"));
    }

    void aRefusedPairingStepIsReported()
    {
        m_core->onCall(QStringLiteral("PairWith"), refuse(failed));
        m_core->onCall(QStringLiteral("ConfirmPairing"), refuse(failed));
        QVERIFY(startBridge());
        QSignalSpy finished(m_bridge.get(), &CoreBridge::pairingFinished);
        m_bridge->pairWith(QStringLiteral("ble:G483"));
        m_bridge->confirmPairing(true);
        QTRY_COMPARE(finished.size(), 2);
        for (const QList<QVariant> &arguments : finished) {
            QCOMPARE(arguments.at(0).toBool(), false);
            QCOMPARE(arguments.at(1).toString(), QString());
            QCOMPARE(arguments.at(2).toString(), QStringLiteral("The sharing service did not accept the request"));
        }
    }

    void wifiUpgradeCallsCarryTheirArguments()
    {
        QVERIFY(startBridge());
        m_bridge->requestWifiUpgrade(true, true);
        m_bridge->setWifiUpgrade(true);
        m_bridge->setWifiUpgrade(false);
        QTRY_COMPARE(count(QStringLiteral("RequestWifiUpgrade")), 3);
        const QList<QDBusMessage> requests = m_core->calls(QStringLiteral("RequestWifiUpgrade"));
        const QList<QList<bool>> expected{{true, true}, {true, false}, {false, false}};
        for (int i = 0; i < 3; ++i) {
            QCOMPARE(requests.at(i).arguments().value(0).toBool(), expected.at(i).at(0));
            QCOMPARE(requests.at(i).arguments().value(1).toBool(), expected.at(i).at(1));
        }
    }

    void enableWifiUpgradeAsksTheFirewall_data()
    {
        QTest::addColumn<QString>("firewall");
        QTest::addColumn<int>("requests");
        QTest::addColumn<int>("warnings");
        QTest::newRow("managed") << QStringLiteral("managed") << 1 << 0;
        // The user must first agree to the hotspot using an open zone.
        QTest::newRow("not managed") << QStringLiteral("not managed") << 0 << 1;
        // A core that cannot answer is no reason to refuse the setting.
        QTest::newRow("no answer") << QStringLiteral("no answer") << 1 << 0;
    }

    void enableWifiUpgradeAsksTheFirewall()
    {
        QFETCH(QString, firewall);
        QFETCH(int, requests);
        QFETCH(int, warnings);
        if (firewall == QLatin1String("managed")) {
            m_core->setReply(QStringLiteral("FirewallManaged"), QVariant(true));
        } else if (firewall == QLatin1String("no answer")) {
            m_core->onCall(QStringLiteral("FirewallManaged"), refuse(failed));
        }
        QVERIFY(startBridge());
        QSignalSpy warned(m_bridge.get(), &CoreBridge::firewallWarning);
        m_bridge->enableWifiUpgrade();
        QTRY_COMPARE(count(QStringLiteral("FirewallManaged")), 1);
        QVERIFY(settle());
        QCOMPARE(count(QStringLiteral("RequestWifiUpgrade")), requests);
        QCOMPARE(warned.size(), warnings);
        if (requests > 0) {
            QCOMPARE(m_core->calls(QStringLiteral("RequestWifiUpgrade")).value(0).arguments().value(0).toBool(), true);
            QCOMPARE(m_core->calls(QStringLiteral("RequestWifiUpgrade")).value(0).arguments().value(1).toBool(), false);
        }
    }

    void aRefusedWifiUpgradeShowsTheCoresValue_data()
    {
        QTest::addColumn<QString>("error");
        QTest::addColumn<bool>("reportsError");
        QTest::addColumn<bool>("readsProperties");
        QTest::addColumn<bool>("loadsRequirements");
        QTest::addColumn<bool>("signalsChange");
        QTest::newRow("accepted") << QString() << false << true << true << false;
        // The requirements say what blocked it: the page shows them, so it says nothing itself.
        QTest::newRow("blocked") << QString(errorPrefix + QStringLiteral("RequirementsBlocked")) << false << true << true << true;
        QTest::newRow("failed") << failed << true << true << false << true;
        QTest::newRow("no answer") << QStringLiteral("org.freedesktop.DBus.Error.NoReply") << false << false << false << true;
    }

    void aRefusedWifiUpgradeShowsTheCoresValue()
    {
        QFETCH(QString, error);
        QFETCH(bool, reportsError);
        QFETCH(bool, readsProperties);
        QFETCH(bool, loadsRequirements);
        QFETCH(bool, signalsChange);
        if (!error.isEmpty()) {
            m_core->onCall(QStringLiteral("RequestWifiUpgrade"), refuse(error));
        }
        QVERIFY(startBridge());
        const int getAll = count(QStringLiteral("GetAll"));
        const int requirements = count(QStringLiteral("WifiRequirements"));
        QSignalSpy errors(m_bridge.get(), &CoreBridge::errorOccurred);
        QSignalSpy changed(m_bridge.get(), &CoreBridge::wifiUpgradeChanged);
        m_bridge->requestWifiUpgrade(true, false);
        QTRY_COMPARE(count(QStringLiteral("RequestWifiUpgrade")), 1);
        QVERIFY(settle());
        QCOMPARE(errors.size(), reportsError ? 1 : 0);
        QCOMPARE(count(QStringLiteral("GetAll")) - getAll, readsProperties ? 1 : 0);
        QCOMPARE(count(QStringLiteral("WifiRequirements")) - requirements, loadsRequirements ? 1 : 0);
        QCOMPARE(changed.size(), signalsChange ? 1 : 0);
    }

    void wifiRequirementsReplyAndSignal()
    {
        QVERIFY(startBridge());
        QVERIFY(!m_bridge->wifiRequirements().value(QStringLiteral("valid")).toBool());
        m_core->setReply(QStringLiteral("WifiRequirements"), FakeCore::requirementsReport());
        m_bridge->loadWifiRequirements();
        QVERIFY(m_bridge->wifiRequirementsBusy());
        // The check on its way answers this one too.
        m_bridge->loadWifiRequirements();
        QTRY_VERIFY(m_bridge->wifiRequirements().value(QStringLiteral("valid")).toBool());
        QVERIFY(settle());
        QVERIFY(!m_bridge->wifiRequirementsBusy());
        QCOMPARE(count(QStringLiteral("WifiRequirements")), 1);
        QCOMPARE(m_core->calls(QStringLiteral("WifiRequirements")).value(0).arguments().value(0).toBool(), false);
        QVariantMap map = m_bridge->wifiRequirements();
        QCOMPARE(map.value(QStringLiteral("stale")).toBool(), false);
        QCOMPARE(map.value(QStringLiteral("packaging")).toString(), QStringLiteral("native"));
        QCOMPARE(map.value(QStringLiteral("coreVersion")).toString(), QStringLiteral(KUICKSHARE_VERSION));
        QCOMPARE(map.value(QStringLiteral("capabilities")).toMap().value(QStringLiteral("sending")).toMap().value(QStringLiteral("status")).toString(), QStringLiteral("available"));

        // A refresh makes the core check again.
        m_bridge->refreshWifiRequirements();
        QTRY_COMPARE(count(QStringLiteral("WifiRequirements")), 2);
        QCOMPARE(m_core->calls(QStringLiteral("WifiRequirements")).value(count(QStringLiteral("WifiRequirements")) - 1).arguments().value(0).toBool(), true);
        QVERIFY(settle());

        // The core announces a new report, and one the shell cannot read is no report.
        QVERIFY(emitAndSettle(QStringLiteral("WifiRequirementsChanged"), {FakeCore::requirementsReport(QStringLiteral("flatpak"))}));
        QCOMPARE(m_bridge->wifiRequirements().value(QStringLiteral("packaging")).toString(), QStringLiteral("flatpak"));
        QVERIFY(emitAndSettle(QStringLiteral("WifiRequirementsChanged"), {QStringLiteral("{")}));
        map = m_bridge->wifiRequirements();
        QCOMPARE(map.value(QStringLiteral("error")).toString(), QStringLiteral("schema"));
        QCOMPARE(map.value(QStringLiteral("stale")).toBool(), true);
    }

    void aReplyFromBeforeACoreRestartIsIgnored()
    {
        m_core->onCall(QStringLiteral("WifiRequirements"), leaveOpen());
        QVERIFY(startBridge());
        m_bridge->loadWifiRequirements();
        QTRY_COMPARE(count(QStringLiteral("WifiRequirements")), 1);
        QVERIFY(m_bridge->wifiRequirementsBusy());
        m_core->releaseName();
        QTRY_VERIFY(!m_bridge->connected());
        QVERIFY(!m_bridge->wifiRequirementsBusy());
        QCOMPARE(m_bridge->wifiRequirements().value(QStringLiteral("error")).toString(), QStringLiteral("unavailable"));

        // The reply of the old core arrives late, on the connection that is still there.
        m_core->reply(m_core->calls(QStringLiteral("WifiRequirements")).constFirst(), {FakeCore::requirementsReport()});
        QVERIFY(settle());
        QVERIFY(!m_bridge->wifiRequirements().value(QStringLiteral("valid")).toBool());
        QCOMPARE(m_bridge->wifiRequirements().value(QStringLiteral("error")).toString(), QStringLiteral("unavailable"));
        QVERIFY(!m_bridge->wifiRequirementsBusy());
    }

    void wifiUpgradeBlockedIsForwarded()
    {
        QVERIFY(startBridge());
        QSignalSpy blocked(m_bridge.get(), &CoreBridge::wifiUpgradeBlocked);
        QVERIFY(emitAndSettle(QStringLiteral("WifiUpgradeBlocked"), {QStringLiteral("firewall_denied")}));
        QCOMPARE(blocked.size(), 1);
        QCOMPARE(blocked.at(0).at(0).toString(), QStringLiteral("firewall_denied"));
    }

    void visibilityAndJoin()
    {
        QVERIFY(startBridge());
        m_bridge->makeVisibleFor(120);
        // A negative duration is a cancel.
        m_bridge->makeVisibleFor(-5);
        QTRY_COMPARE(count(QStringLiteral("MakeVisibleFor")), 2);
        const QList<QDBusMessage> visible = m_core->calls(QStringLiteral("MakeVisibleFor"));
        QCOMPARE(visible.at(0).arguments().value(0).toUInt(), 120U);
        QCOMPARE(visible.at(1).arguments().value(0).toUInt(), 0U);

        QSignalSpy joined(m_bridge.get(), &CoreBridge::networkJoined);
        m_bridge->joinNetwork(QStringLiteral("ble:1"), QStringLiteral("Home"));
        QTRY_COMPARE(joined.size(), 1);
        QCOMPARE(joined.at(0).at(0).toString(), QStringLiteral("Home"));
        QCOMPARE(m_core->calls(QStringLiteral("JoinNetwork")).value(0).arguments().value(0).toString(), QStringLiteral("ble:1"));

        m_core->onCall(QStringLiteral("JoinNetwork"), refuse(failed));
        QSignalSpy errors(m_bridge.get(), &CoreBridge::errorOccurred);
        m_bridge->joinNetwork(QStringLiteral("ble:2"), QStringLiteral("Office"));
        QTRY_COMPARE(errors.size(), 1);
        QVERIFY(settle());
        QCOMPARE(joined.size(), 1);
    }

    void visibleUntilFollowsPropertiesChanged()
    {
        QVERIFY(startBridge());
        QSignalSpy changed(m_bridge.get(), &CoreBridge::visibleUntilChanged);
        QCOMPARE(m_bridge->visibleUntil(), qint64(0));
        m_core->emitPropertiesChanged({{QStringLiteral("VisibleUntil"), i64(1900000000)}});
        QVERIFY(settle());
        QCOMPARE(m_bridge->visibleUntil(), qint64(1900000000));
        QCOMPARE(changed.size(), 1);
        m_core->emitPropertiesChanged({{QStringLiteral("VisibleUntil"), i64(1900000000)}});
        QVERIFY(settle());
        QCOMPARE(changed.size(), 1);
        m_core->emitPropertiesChanged({{QStringLiteral("VisibleUntil"), i64(0)}});
        QVERIFY(settle());
        QCOMPARE(m_bridge->visibleUntil(), qint64(0));
        QCOMPARE(changed.size(), 2);
    }

    // What QML reads of the a{ss}: the port a number, `wired` a boolean, the name made plain. It follows PropertiesChanged, and goes with the core.
    void lanReceiveIsReadAndFollowed()
    {
        m_core->setValue(QStringLiteral("LanReceive"), lanState(QStringLiteral("undecided")));
        QVERIFY(startBridge());
        const QVariantMap lan = m_bridge->lanReceive();
        QCOMPARE(lan.value(QStringLiteral("state")).toString(), QStringLiteral("undecided"));
        QCOMPARE(lan.value(QStringLiteral("network")).toString(), networkShown);
        QCOMPARE(lan.value(QStringLiteral("uuid")).toString(), QStringLiteral("uuid-1"));
        QCOMPARE(lan.value(QStringLiteral("zone")).toString(), QStringLiteral("public"));
        QCOMPARE(lan.value(QStringLiteral("port")).typeId(), int(QMetaType::Int));
        QCOMPARE(lan.value(QStringLiteral("port")).toInt(), 29400);
        QCOMPARE(lan.value(QStringLiteral("wired")).typeId(), int(QMetaType::Bool));
        QCOMPARE(lan.value(QStringLiteral("wired")).toBool(), true);

        QSignalSpy changed(m_bridge.get(), &CoreBridge::lanReceiveChanged);
        m_core->emitPropertiesChanged({{QStringLiteral("LanReceive"), lanState(QStringLiteral("open"))}});
        QVERIFY(settle());
        QCOMPARE(m_bridge->lanReceive().value(QStringLiteral("state")).toString(), QStringLiteral("open"));
        QCOMPARE(changed.size(), 1);
        m_core->emitPropertiesChanged({{QStringLiteral("LanReceive"), lanState(QStringLiteral("open"))}});
        QVERIFY(settle());
        QCOMPARE(changed.size(), 1);

        m_core->releaseName();
        QTRY_VERIFY(!m_bridge->connected());
        QVERIFY(m_bridge->lanReceive().isEmpty());
        QCOMPARE(changed.size(), 2);
    }

    void trustNetworkErrorsAreExplained_data()
    {
        QTest::addColumn<QString>("error");
        QTest::addColumn<QString>("message");
        QTest::newRow("accepted") << QString() << QString();
        QTest::newRow("FirewallDenied") << QString(errorPrefix + QStringLiteral("FirewallDenied")) << QStringLiteral("The firewall did not allow the change");
        QTest::newRow("ProfileDenied") << QString(errorPrefix + QStringLiteral("ProfileDenied")) << QStringLiteral("NetworkManager did not allow changing “%1”").arg(networkShown);
        QTest::newRow("NoPassword") << QString(errorPrefix + QStringLiteral("NoPassword")) << QStringLiteral("A network without a password can’t be trusted");
        QTest::newRow("NetworkChanged") << QString(errorPrefix + QStringLiteral("NetworkChanged")) << QStringLiteral("The network changed. Try again");
        QTest::newRow("Busy") << QString(errorPrefix + QStringLiteral("Busy")) << QStringLiteral("Wait for the transfer to end");
        // A profile NetworkManager does not keep, or Home as the default zone: the shell has no sentence of its own for these.
        QTest::newRow("InvalidArgs") << QStringLiteral("org.freedesktop.DBus.Error.InvalidArgs") << QStringLiteral("refused");
    }

    // The names are those of TrustNetworkError in dbus.rs. The properties are read again either way: a failure may come after part of the work (a port fixed, a rule added).
    void trustNetworkErrorsAreExplained()
    {
        QFETCH(QString, error);
        QFETCH(QString, message);
        m_core->setValue(QStringLiteral("LanReceive"), lanState(QStringLiteral("undecided")));
        if (!error.isEmpty()) {
            m_core->onCall(QStringLiteral("TrustNetwork"), refuse(error));
        }
        QVERIFY(startBridge());
        const int getAll = count(QStringLiteral("GetAll"));
        QSignalSpy errors(m_bridge.get(), &CoreBridge::errorOccurred);
        m_bridge->trustNetwork(QStringLiteral("uuid-1"), true);
        QTRY_COMPARE(count(QStringLiteral("TrustNetwork")), 1);
        QVERIFY(settle());
        const QDBusMessage call = m_core->calls(QStringLiteral("TrustNetwork")).constFirst();
        QCOMPARE(call.arguments().value(0).toString(), QStringLiteral("uuid-1"));
        QCOMPARE(call.arguments().value(1).toBool(), true);
        QCOMPARE(errors.size(), message.isEmpty() ? 0 : 1);
        if (!message.isEmpty()) {
            QCOMPARE(errors.at(0).at(0).toString(), message);
        }
        QCOMPARE(count(QStringLiteral("GetAll")) - getAll, 1);
        QVERIFY(!m_bridge->trustNetworkBusy());
    }

    // The buttons stay disabled while polkit may be asking the user.
    void trustNetworkIsBusyUntilTheCoreAnswers()
    {
        m_core->onCall(QStringLiteral("TrustNetwork"), leaveOpen());
        QVERIFY(startBridge());
        QSignalSpy busy(m_bridge.get(), &CoreBridge::trustNetworkBusyChanged);
        m_bridge->trustNetwork(QStringLiteral("uuid-1"), false);
        QVERIFY(m_bridge->trustNetworkBusy());
        QTRY_COMPARE(count(QStringLiteral("TrustNetwork")), 1);
        QVERIFY(settle());
        QVERIFY(m_bridge->trustNetworkBusy());
        const QDBusMessage call = m_core->calls(QStringLiteral("TrustNetwork")).constFirst();
        QCOMPARE(call.arguments().value(1).toBool(), false);
        m_core->reply(call, {});
        QTRY_VERIFY(!m_bridge->trustNetworkBusy());
        QCOMPARE(busy.size(), 2);
    }

    void trustedDevicesResetIsAcknowledged()
    {
        m_core->setValue(QStringLiteral("TrustedDevicesReset"), QVariant(true));
        QVERIFY(startBridge());
        QVERIFY(m_bridge->trustedDevicesReset());
        m_bridge->acknowledgeTrustedDevicesReset();
        QVERIFY(!m_bridge->trustedDevicesReset());
        QTRY_COMPARE(count(QStringLiteral("AcknowledgeTrustedDevicesReset")), 1);
        // Nothing to acknowledge any more: no second call.
        m_bridge->acknowledgeTrustedDevicesReset();
        QVERIFY(settle());
        QCOMPARE(count(QStringLiteral("AcknowledgeTrustedDevicesReset")), 1);
    }

    void aRefusedAcknowledgementBringsTheNoticeBack()
    {
        m_core->setValue(QStringLiteral("TrustedDevicesReset"), QVariant(true));
        m_core->onCall(QStringLiteral("AcknowledgeTrustedDevicesReset"), refuse(failed));
        QVERIFY(startBridge());
        m_bridge->acknowledgeTrustedDevicesReset();
        QVERIFY(!m_bridge->trustedDevicesReset());
        QTRY_VERIFY(m_bridge->trustedDevicesReset());
    }

    void resetSettings()
    {
        QVERIFY(startBridge());
        QVERIFY(emitAndSettle(QStringLiteral("DeviceFound"), {lanId, QVariant(deviceInfo(phoneName, QStringLiteral("lan")))}));
        QCOMPARE(m_bridge->devices()->rowCount(), 1);
        m_bridge->setAutostart(true);
        QVERIFY(m_bridge->autostart());
        m_bridge->resetSettings();
        QTRY_COMPARE(count(QStringLiteral("ResetSettings")), 1);
        // Sharing restarted, so the cards are gone; the app's own setting is back at its default; the settings are read again.
        QTRY_COMPARE(m_bridge->devices()->rowCount(), 0);
        QVERIFY(!m_bridge->autostart());
        QTRY_COMPARE(count(QStringLiteral("GetAll")), 2);
    }

    void aRefusedResetKeepsTheDevices()
    {
        m_core->onCall(QStringLiteral("ResetSettings"), refuse(failed));
        QVERIFY(startBridge());
        QVERIFY(emitAndSettle(QStringLiteral("DeviceFound"), {lanId, QVariant(deviceInfo(phoneName, QStringLiteral("lan")))}));
        QSignalSpy errors(m_bridge.get(), &CoreBridge::errorOccurred);
        m_bridge->resetSettings();
        QTRY_COMPARE(errors.size(), 1);
        QVERIFY(settle());
        QCOMPARE(m_bridge->devices()->rowCount(), 1);
    }

    void devicesFollowFoundAndLost()
    {
        const QString bleId = QStringLiteral("ble:G483");
        QVERIFY(startBridge());
        QVERIFY(emitAndSettle(QStringLiteral("DeviceFound"), {lanId, QVariant(deviceInfo(phoneName, QStringLiteral("lan"), QStringLiteral("kuickshare"), true))}));
        QCOMPARE(m_bridge->devices()->rowCount(), 1);
        QCOMPARE(deviceData(0, DeviceModel::IdRole).toString(), lanId);
        QCOMPARE(deviceData(0, DeviceModel::NameRole).toString(), phoneShown);
        QCOMPARE(deviceData(0, DeviceModel::AddressRole).toString(), QStringLiteral("192.168.1.5:40000"));
        QCOMPARE(deviceData(0, DeviceModel::TypeRole).toString(), QStringLiteral("Phone"));
        QCOMPARE(deviceData(0, DeviceModel::TrustRole).toString(), QStringLiteral("kuickshare"));
        QCOMPARE(deviceData(0, DeviceModel::MediumRole).toString(), QStringLiteral("lan"));
        QCOMPARE(deviceData(0, DeviceModel::PairingRole).toBool(), true);

        QVERIFY(emitAndSettle(QStringLiteral("DeviceFound"), {bleId, QVariant(deviceInfo(QStringLiteral("Tablet"), QStringLiteral("ble")))}));
        QCOMPARE(m_bridge->devices()->rowCount(), 2);
        QCOMPARE(deviceData(1, DeviceModel::MediumRole).toString(), QStringLiteral("ble"));
        QCOMPARE(deviceData(1, DeviceModel::AddressRole).toString(), QString());

        QVERIFY(emitAndSettle(QStringLiteral("DeviceLost"), {lanId}));
        QCOMPARE(m_bridge->devices()->rowCount(), 1);
        QCOMPARE(deviceData(0, DeviceModel::IdRole).toString(), bleId);
    }

    void losingTheCoreEndsLiveTransfers()
    {
        m_core->setValue(QStringLiteral("VisibleUntil"), i64(1900000000));
        QVERIFY(startBridge());
        QCOMPARE(m_bridge->visibleUntil(), qint64(1900000000));
        QVERIFY(emitAndSettle(QStringLiteral("DeviceFound"), {lanId, QVariant(deviceInfo(phoneName, QStringLiteral("lan")))}));
        QVERIFY(report(lanId, QStringLiteral("SendingFiles"), 0, QStringLiteral("outbound")));
        QVERIFY(m_bridge->transferBusy());
        m_core->setReply(QStringLiteral("WifiRequirements"), FakeCore::requirementsReport());
        m_bridge->loadWifiRequirements();
        QTRY_VERIFY(m_bridge->wifiRequirements().value(QStringLiteral("valid")).toBool());

        QSignalSpy connection(m_bridge.get(), &CoreBridge::connectedChanged);
        QSignalSpy changed(m_bridge.get(), &CoreBridge::transferChanged);
        QSignalSpy ended(m_bridge.get(), &CoreBridge::transferEnded);
        m_core->releaseName();
        QTRY_VERIFY(!m_bridge->connected());
        QCOMPARE(connection.size(), 1);
        QCOMPARE(transferData(0, TransferModel::StateRole).toString(), QStringLiteral("Disconnected"));
        QCOMPARE(changed.size(), 1);
        QCOMPARE(changed.at(0).at(0).toString(), lanId);
        QCOMPARE(ended.size(), 1);
        QCOMPARE(ended.at(0).at(1).toString(), QStringLiteral("Disconnected"));
        QVERIFY(!m_bridge->transferBusy());
        QCOMPARE(m_bridge->visibleUntil(), qint64(0));
        QCOMPARE(m_bridge->devices()->rowCount(), 0);
        // The report is kept but no longer current.
        QCOMPARE(m_bridge->wifiRequirements().value(QStringLiteral("stale")).toBool(), true);
        QCOMPARE(m_bridge->wifiRequirements().value(QStringLiteral("error")).toString(), QStringLiteral("unavailable"));
    }

    void aReturningCoreIsReloaded_data()
    {
        QTest::addColumn<bool>("discoveryWasOn");
        QTest::newRow("discovery on") << true;
        QTest::newRow("discovery off") << false;
    }

    void aReturningCoreIsReloaded()
    {
        QFETCH(bool, discoveryWasOn);
        m_core->setReply(QStringLiteral("History"), jsonOf({historyEntry(firstUid, QStringLiteral("Finished"))}));
        QVERIFY(startBridge());
        QCOMPARE(m_bridge->transfers()->rowCount(), 1);
        if (discoveryWasOn) {
            m_bridge->startDiscovery();
            QTRY_COMPARE(count(QStringLiteral("StartDiscovery")), 1);
        }

        m_core->releaseName();
        QTRY_VERIFY(!m_bridge->connected());
        m_core->setReply(QStringLiteral("History"), jsonOf({historyEntry(secondUid, QStringLiteral("Finished")), historyEntry(secondUid + 1, QStringLiteral("Cancelled"))}));
        QSignalSpy reset(m_bridge.get(), &CoreBridge::transfersReset);
        m_core->takeName();
        QTRY_VERIFY(m_bridge->connected());
        QVERIFY(settle());

        // The new core is read as the first one was, and told whether the window shows.
        QCOMPARE(reset.size(), 1);
        QCOMPARE(m_bridge->transfers()->rowCount(), 2);
        QCOMPARE(transferData(0, TransferModel::HistoryUidRole).toULongLong(), secondUid);
        QCOMPARE(count(QStringLiteral("GetAll")), 2);
        QCOMPARE(count(QStringLiteral("History")), 2);
        QCOMPARE(propertyCalls(QStringLiteral("Set"), QStringLiteral("WindowOpen")).size(), 2);
        // Discovery picks up again only if it was on.
        QCOMPARE(count(QStringLiteral("StartDiscovery")), discoveryWasOn ? 2 : 0);
    }

    void aFailedDiscoveryIsNotResumed()
    {
        m_core->onCall(QStringLiteral("StartDiscovery"), refuse(failed));
        QVERIFY(startBridge());
        QSignalSpy errors(m_bridge.get(), &CoreBridge::errorOccurred);
        m_bridge->startDiscovery();
        QTRY_COMPARE(errors.size(), 1);
        m_core->releaseName();
        QTRY_VERIFY(!m_bridge->connected());
        m_core->takeName();
        QTRY_VERIFY(m_bridge->connected());
        QVERIFY(settle());
        QCOMPARE(count(QStringLiteral("StartDiscovery")), 1);
    }

    void stopServiceQuitsAndWaits()
    {
        QVERIFY(startBridge());
        // Blocks the GUI thread until the name is gone.
        QVERIFY(m_bridge->stopService());
        QCOMPARE(count(QStringLiteral("Quit")), 1);
        QTRY_VERIFY(!m_bridge->connected());
        // Not connected: nothing to stop, nothing sent.
        QVERIFY(m_bridge->stopService());
        QCOMPARE(count(QStringLiteral("Quit")), 1);
    }

    void aRefusedQuitIsReported()
    {
        m_core->onCall(QStringLiteral("Quit"), refuse(failed));
        QVERIFY(startBridge());
        QVERIFY(!m_bridge->stopService());
        QCOMPARE(count(QStringLiteral("Quit")), 1);
        QVERIFY(m_bridge->connected());
    }

    void startsTheCoreWhenNoneIsOnTheBus()
    {
        m_core->releaseName();
        m_bridge = std::make_unique<CoreBridge>();
        QVERIFY(!m_bridge->connected());
        QVERIFY(m_bridge->serviceStarting());
        // The stub next to the test records how it was started and exits.
        QTRY_COMPARE(stubRuns(), QByteArray("\n"));
        m_bridge->startService();
        QTRY_COMPARE(stubRuns(), QByteArray("\n\n"));
        QCOMPARE(count(QStringLiteral("GetAll")), 0);

        m_core->takeName();
        QTRY_VERIFY(m_bridge->connected());
        QVERIFY(!m_bridge->serviceStarting());
        QVERIFY(settle());
        QCOMPARE(count(QStringLiteral("GetAll")), 1);
    }

private:
    std::unique_ptr<FakeCore> m_core;
    std::unique_ptr<CoreBridge> m_bridge;
};

int main(int argc, char **argv)
{
    return BridgeTest::run<CoreBridgeContractTest>(argc, argv);
}

#include "corebridge_contract_test.moc"
