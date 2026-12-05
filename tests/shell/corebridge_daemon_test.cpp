#include <QDBusConnection>
#include <QDBusConnectionInterface>
#include <QDBusMessage>
#include <QDBusReply>
#include <QDBusServiceWatcher>
#include <QFile>
#include <QGuiApplication>
#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>
#include <QSignalSpy>
#include <QStandardPaths>
#include <QTemporaryDir>
#include <QtTest>

#include <KLocalizedString>

#include <functional>
#include <memory>

#include <arpa/inet.h>
#include <netinet/in.h>
#include <sys/socket.h>
#include <unistd.h>

#include "corebridge.h"
#include "privatebus.h"

// CoreBridge against the real kuickshared on a private bus, for what the fake core of corebridge_contract_test cannot check: the JSON the core really writes going through the parsers of the shell, the error names it really sends, and its own PropertiesChanged and TrustedChanged.
// Every test function starts a daemon of its own on files it seeded in a temporary home, and no system bus. The a{sv} of TransferUpdated and DeviceFound need a phone or a peer on the network: no case here covers them.

namespace
{
    const QString coreService = QStringLiteral("io.github.the_beper.KuickShare");
    const QString corePath = QStringLiteral("/io/github/the_beper/KuickShare");
    const QString interfaceName = QStringLiteral("io.github.the_beper.KuickShare1");
    const QString propertiesInterface = QStringLiteral("org.freedesktop.DBus.Properties");
    const QString errorPrefix = QStringLiteral("io.github.the_beper.KuickShare1.Error.");

    const QString phoneName = QStringLiteral("Pixel <7>");
    // The same name as the shell shows it: "<" and ">" are replaced by look-alikes (CoreBridge::plain).
    const QString phoneShown = QStringLiteral("Pixel ‹7›");
    const QString phoneMac = QStringLiteral("aa:bb:cc:dd:ee:01");
    const QString laptopName = QStringLiteral("Laptop <A>");
    const QString laptopFingerprint = QStringLiteral("ab").repeated(32);
    const QString laptopKey = QStringLiteral("00ff").repeated(16);
    const qint64 laptopPairedAt = 1700000000;
    const QString deskName = QStringLiteral("Desk");
    const QString deskFingerprint = QStringLiteral("23").repeated(32);
    const quint64 firstUid = 1700000000001ULL;
    const quint64 secondUid = 1700000000002ULL;
    const QString askedId = QStringLiteral("10.0.0.9:4000");

    QString busAddress;
    QString rootPath;
    QString stubLogPath;

    // A TCP port nobody listens on now, for the settings that make the daemon bind one: a port that is taken stops its sharing engine.
    quint32 freePort()
    {
        const int fd = ::socket(AF_INET, SOCK_STREAM, 0);
        if (fd < 0) {
            return 0;
        }
        sockaddr_in address{};
        address.sin_family = AF_INET;
        address.sin_addr.s_addr = htonl(INADDR_ANY);
        socklen_t length = sizeof(address);
        quint32 port = 0;
        if (::bind(fd, reinterpret_cast<sockaddr *>(&address), length) == 0 && ::getsockname(fd, reinterpret_cast<sockaddr *>(&address), &length) == 0) {
            port = ntohs(address.sin_port);
        }
        ::close(fd);
        return port;
    }

    bool writeJson(const QString &path, const QJsonDocument &document)
    {
        QDir().mkpath(QFileInfo(path).path());
        QFile file(path);
        if (!file.open(QIODevice::WriteOnly)) {
            qWarning("cannot write %s: %s", qPrintable(path), qPrintable(file.errorString()));
            return false;
        }
        const QByteArray bytes = document.toJson(QJsonDocument::Compact);
        return file.write(bytes) == bytes.size();
    }

    QDBusMessage callCore(const QString &interface, const QString &method, const QVariantList &arguments = {})
    {
        QDBusMessage message = QDBusMessage::createMethodCall(coreService, corePath, interface, method);
        message.setArguments(arguments);
        return QDBusConnection::sessionBus().call(message, QDBus::Block, 10000);
    }

    // GetAll as the core answers it: the values come back with the types of the wire.
    QVariantMap coreProperties()
    {
        const QDBusReply<QVariantMap> reply = callCore(propertiesInterface, QStringLiteral("GetAll"), {interfaceName});
        return reply.isValid() ? reply.value() : QVariantMap();
    }

    bool coreHas(const QString &property, const QVariant &expected)
    {
        const QVariant value = coreProperties().value(property);
        return value.typeId() == expected.typeId() && value == expected;
    }

    QString coreHasText(const QString &property, const QVariant &expected)
    {
        const QVariant value = coreProperties().value(property);
        return QStringLiteral("%1: wanted %2 (%3), the core has %4 (%5)").arg(property, expected.toString(), QString::fromLatin1(expected.typeName()), value.toString(), QString::fromLatin1(value.typeName()));
    }
}

class CoreBridgeDaemonTest : public QObject
{
    Q_OBJECT

private:
    QString homePath(const QString &relative) const
    {
        return m_home->filePath(relative);
    }

    // The formats are those the core saves: settings.rs, history.rs and trust.rs. A settings file without "allowed_reset_v1" is one of an older version: the core empties its allowed list.
    bool seedSettings(const QJsonObject &settings) const
    {
        return writeJson(homePath(QStringLiteral("config/kuickshare/settings.json")), QJsonDocument(settings));
    }

    bool seedHistory() const
    {
        const qint64 now = QDateTime::currentSecsSinceEpoch();
        const QJsonObject first{{QStringLiteral("uid"), qint64(firstUid)},
                                {QStringLiteral("time"), now - 60},
                                {QStringLiteral("kind"), QStringLiteral("inbound")},
                                {QStringLiteral("state"), QStringLiteral("Finished")},
                                {QStringLiteral("device"), phoneName},
                                {QStringLiteral("payload_kind"), QStringLiteral("Files")},
                                {QStringLiteral("files"), QJsonArray{QStringLiteral("a.txt"), QStringLiteral("b.txt")}},
                                {QStringLiteral("text"), QString()},
                                {QStringLiteral("total_bytes"), 1234},
                                {QStringLiteral("trusted"), true}};
        const QJsonObject second{{QStringLiteral("uid"), qint64(secondUid)},
                                 {QStringLiteral("time"), now - 120},
                                 {QStringLiteral("kind"), QStringLiteral("outbound")},
                                 {QStringLiteral("state"), QStringLiteral("Cancelled")},
                                 {QStringLiteral("device"), QStringLiteral("Laptop")},
                                 {QStringLiteral("payload_kind"), QStringLiteral("Text")},
                                 {QStringLiteral("files"), QJsonArray()},
                                 {QStringLiteral("text"), QStringLiteral("hello")},
                                 {QStringLiteral("total_bytes"), 0},
                                 {QStringLiteral("trusted"), false}};
        return writeJson(homePath(QStringLiteral("data/kuickshare/history.json")), QJsonDocument(QJsonArray{first, second}));
    }

    bool seedPeers() const
    {
        const qint64 now = QDateTime::currentSecsSinceEpoch();
        const QJsonObject laptop{{QStringLiteral("name"), laptopName}, {QStringLiteral("fingerprint"), laptopFingerprint}, {QStringLiteral("public_key"), laptopKey}, {QStringLiteral("paired_at"), laptopPairedAt}};
        const QJsonObject desk{{QStringLiteral("name"), deskName}, {QStringLiteral("fingerprint"), deskFingerprint}, {QStringLiteral("public_key"), QStringLiteral("ff00").repeated(16)}, {QStringLiteral("paired_at"), now - 7200}};
        return writeJson(homePath(QStringLiteral("data/kuickshare/peers.json")), QJsonDocument(QJsonArray{laptop, desk}));
    }

    // Every setting differs from its default, except the Wi-Fi upgrade (it makes the core look for NetworkManager) and the static port (a port taken stops the core).
    bool seedAll() const
    {
        const QJsonObject settings{{QStringLiteral("device_name"), QStringLiteral("Kitchen PC")},
                                   {QStringLiteral("download_dir"), homePath(QStringLiteral("in"))},
                                   {QStringLiteral("visible"), false},
                                   {QStringLiteral("hide_when_dnd"), false},
                                   {QStringLiteral("allowed_devices"), QJsonArray{QJsonObject{{QStringLiteral("name"), phoneName}, {QStringLiteral("mac"), phoneMac}}}},
                                   {QStringLiteral("history_enabled"), false},
                                   {QStringLiteral("history_keep_days"), 30},
                                   {QStringLiteral("hide_history_filters"), true},
                                   {QStringLiteral("tray_icon"), false},
                                   {QStringLiteral("dolphin_integration"), false},
                                   {QStringLiteral("trusted_devices"), false},
                                   {QStringLiteral("wifi_auto_join"), true},
                                   {QStringLiteral("allowed_reset_v1"), true},
                                   {QStringLiteral("trusted_devices_reset_notice"), false}};
        return seedSettings(settings) && seedHistory() && seedPeers();
    }

    QString daemonLog() const
    {
        QFile log(homePath(QStringLiteral("daemon.log")));
        return log.open(QIODevice::ReadOnly) ? QString::fromUtf8(log.readAll().right(2000)) : QString();
    }

    // Takes the name on the private bus only once it serves; the bridge is built after that, so it never starts a core of its own.
    bool startDaemon()
    {
        QDBusServiceWatcher watcher(coreService, QDBusConnection::sessionBus(), QDBusServiceWatcher::WatchForRegistration);
        QSignalSpy registered(&watcher, &QDBusServiceWatcher::serviceRegistered);
        QProcessEnvironment environment = QProcessEnvironment::systemEnvironment();
        environment.insert(QStringLiteral("DBUS_SESSION_BUS_ADDRESS"), busAddress);
        // The system bus of the machine must not leak in (firewalld, NetworkManager, BlueZ), as in tests/core/dbus_api.rs.
        environment.insert(QStringLiteral("DBUS_SYSTEM_BUS_ADDRESS"), QStringLiteral("unix:path=/nonexistent/kuickshare-test"));
        environment.insert(QStringLiteral("HOME"), m_home->path());
        environment.insert(QStringLiteral("XDG_CONFIG_HOME"), homePath(QStringLiteral("config")));
        environment.insert(QStringLiteral("XDG_DATA_HOME"), homePath(QStringLiteral("data")));
        environment.insert(QStringLiteral("XDG_CACHE_HOME"), homePath(QStringLiteral("cache")));
        m_daemon = std::make_unique<QProcess>();
        m_daemon->setProcessEnvironment(environment);
        m_daemon->setProcessChannelMode(QProcess::MergedChannels);
        m_daemon->setStandardOutputFile(homePath(QStringLiteral("daemon.log")));
        // The daemon ignores the loss of its bus: if the test dies, it must not outlive it.
        m_daemon->setChildProcessModifier([] { ::prctl(PR_SET_PDEATHSIG, SIGKILL); });
        m_daemon->start(qEnvironmentVariable("KUICKSHARE_TEST_DAEMON"), {});
        if (!m_daemon->waitForStarted()) {
            qWarning("cannot start kuickshared: %s", qPrintable(m_daemon->errorString()));
            return false;
        }
        const auto serving = [] { return QDBusConnection::sessionBus().interface()->isServiceRegistered(coreService).value(); };
        QElapsedTimer waited;
        waited.start();
        while (registered.isEmpty() && !serving() && m_daemon->state() == QProcess::Running && waited.elapsed() < 10000) {
            registered.wait(100);
        }
        if (registered.isEmpty() && !serving()) {
            qWarning("kuickshared did not take %s; its output:\n%s", qPrintable(coreService), qPrintable(daemonLog()));
            return false;
        }
        return true;
    }

    bool startBridge()
    {
        m_bridge = std::make_unique<CoreBridge>();
        QSignalSpy ready(m_bridge.get(), &CoreBridge::firstPropertiesReady);
        return ready.wait(10000) && m_bridge->connected();
    }

    bool start()
    {
        return startDaemon() && startBridge();
    }

    bool stopDaemon()
    {
        if (!m_daemon) {
            return true;
        }
        if (m_daemon->state() != QProcess::NotRunning) {
            m_daemon->kill();
        }
        const bool stopped = m_daemon->waitForFinished(5000) || m_daemon->state() == QProcess::NotRunning;
        m_daemon.reset();
        // The bus drops the name a moment after the process is gone: the next test must not see it.
        QElapsedTimer gone;
        gone.start();
        while (QDBusConnection::sessionBus().interface()->isServiceRegistered(coreService).value() && gone.elapsed() < 5000) {
            QTest::qWait(20);
        }
        return stopped && !QDBusConnection::sessionBus().interface()->isServiceRegistered(coreService).value();
    }

    QVariant transferData(int row, TransferModel::Role role) const
    {
        return m_bridge->transfers()->data(m_bridge->transfers()->index(row), role);
    }

private Q_SLOTS:
    // The bridge and the daemon talk on the session bus of this test: a core of the desktop must not be there.
    void initTestCase()
    {
        const QString daemon = qEnvironmentVariable("KUICKSHARE_TEST_DAEMON");
        QVERIFY2(QFileInfo(daemon).isExecutable(), qPrintable(QStringLiteral("kuickshared is not built: run build/build-env.sh cargo build (KUICKSHARE_TEST_DAEMON is \"%1\")").arg(daemon)));
        for (const QStandardPaths::StandardLocation location : {QStandardPaths::GenericDataLocation, QStandardPaths::GenericConfigLocation, QStandardPaths::CacheLocation}) {
            const QString folder = QStandardPaths::writableLocation(location);
            QVERIFY2(folder.startsWith(rootPath + QLatin1Char('/')), qPrintable(folder));
        }
        QVERIFY(QDBusConnection::sessionBus().isConnected());
        QVERIFY2(qEnvironmentVariable("DBUS_SESSION_BUS_ADDRESS") == busAddress, "the session bus is not the bus of the test");
        QVERIFY2(!QDBusConnection::sessionBus().interface()->isServiceRegistered(coreService).value(), "a core already runs on the bus of the test");
    }

    void init()
    {
        QFile::remove(stubLogPath);
        QFile::remove(QStandardPaths::writableLocation(QStandardPaths::GenericDataLocation) + QStringLiteral("/kio/servicemenus/kuickshare-send.desktop"));
        QFile::remove(QStandardPaths::writableLocation(QStandardPaths::GenericConfigLocation) + QStringLiteral("/autostart/io.github.the_beper.KuickShare.desktop"));
        m_home = std::make_unique<QTemporaryDir>(rootPath + QStringLiteral("/daemon-XXXXXX"));
        QVERIFY2(m_home->isValid(), "no temporary home for the daemon");
        for (const char *folder : {"config/kuickshare", "data/kuickshare", "cache", "in"}) {
            QVERIFY(QDir().mkpath(homePath(QString::fromLatin1(folder))));
        }
    }

    // The bridge must never have started a kuickshared of its own: the one next to this test is a stub that logs.
    void cleanup()
    {
        m_bridge.reset();
        const bool stopped = stopDaemon();
        const bool stubRan = QFileInfo::exists(stubLogPath);
        if (QTest::currentTestFailed()) {
            qWarning("kuickshared output:\n%s", qPrintable(daemonLog()));
        }
        m_home.reset();
        QVERIFY2(stopped, "the daemon did not exit after SIGKILL, or its name stayed on the bus");
        QVERIFY2(!stubRan, "CoreBridge started a kuickshared of its own");
    }

    void realPropertiesAndListsReachTheShell()
    {
        QVERIFY(seedAll());
        QVERIFY(start());
        QCOMPARE(m_bridge->visible(), false);
        QCOMPARE(m_bridge->visibleUntil(), qint64(0));
        QCOMPARE(m_bridge->deviceName(), QStringLiteral("Kitchen PC"));
        QCOMPARE(m_bridge->downloadDir(), homePath(QStringLiteral("in")));
        QCOMPARE(m_bridge->staticPort(), 0);
        QCOMPARE(m_bridge->suspended(), false);
        QCOMPARE(m_bridge->hideWhenDnd(), false);
        QCOMPARE(m_bridge->historyEnabled(), false);
        QCOMPARE(m_bridge->historyKeepDays(), 30);
        QCOMPARE(m_bridge->hideHistoryFilters(), true);
        QCOMPARE(m_bridge->trayIcon(), false);
        QCOMPARE(m_bridge->dolphinIntegration(), false);
        QCOMPARE(m_bridge->trustedDevicesEnabled(), false);
        QCOMPARE(m_bridge->trustedDevicesReset(), false);
        QCOMPARE(m_bridge->wifiUpgrade(), false);
        QCOMPARE(m_bridge->wifiAutoJoin(), true);
        QCOMPARE(m_bridge->insecureHotspotAllowed(), false);
        QCOMPARE(m_bridge->transferBusy(), false);

        QTRY_COMPARE_WITH_TIMEOUT(m_bridge->transfers()->rowCount(), 2, 5000);
        QCOMPARE(transferData(0, TransferModel::HistoryUidRole).toULongLong(), firstUid);
        QCOMPARE(transferData(0, TransferModel::KindRole).toString(), QStringLiteral("inbound"));
        QCOMPARE(transferData(0, TransferModel::StateRole).toString(), QStringLiteral("Finished"));
        QCOMPARE(transferData(0, TransferModel::DeviceRole).toString(), phoneShown);
        QCOMPARE(transferData(0, TransferModel::TrustedRole).toString(), phoneShown);
        QCOMPARE(transferData(0, TransferModel::PayloadKindRole).toString(), QStringLiteral("Files"));
        QCOMPARE(transferData(0, TransferModel::FilesRole).toStringList(), (QStringList{QStringLiteral("a.txt"), QStringLiteral("b.txt")}));
        QCOMPARE(transferData(0, TransferModel::TotalBytesRole).toLongLong(), 1234LL);
        QCOMPARE(transferData(0, TransferModel::AckBytesRole).toLongLong(), 1234LL);
        QCOMPARE(transferData(1, TransferModel::HistoryUidRole).toULongLong(), secondUid);
        QCOMPARE(transferData(1, TransferModel::KindRole).toString(), QStringLiteral("outbound"));
        QCOMPARE(transferData(1, TransferModel::StateRole).toString(), QStringLiteral("Cancelled"));
        QCOMPARE(transferData(1, TransferModel::TrustedRole).toString(), QString());
        QCOMPARE(transferData(1, TransferModel::PayloadKindRole).toString(), QStringLiteral("Text"));
        QCOMPARE(transferData(1, TransferModel::TextRole).toString(), QStringLiteral("hello"));
        QCOMPARE(transferData(1, TransferModel::AckBytesRole).toLongLong(), 0LL);
        QTRY_VERIFY_WITH_TIMEOUT(m_bridge->historyBytes() > 0, 5000);

        QTRY_COMPARE_WITH_TIMEOUT(m_bridge->trustedDevices().size(), 2, 5000);
        const QVariantMap laptop = m_bridge->trustedDevices().at(0).toMap();
        QCOMPARE(laptop.value(QStringLiteral("name")).toString(), QStringLiteral("Laptop ‹A›"));
        QCOMPARE(laptop.value(QStringLiteral("fingerprint")).toString(), laptopFingerprint);
        QCOMPARE(laptop.value(QStringLiteral("public_key")).toString(), laptopKey);
        QCOMPARE(laptop.value(QStringLiteral("paired_at")).toLongLong(), laptopPairedAt);
        QCOMPARE(m_bridge->trustedDevices().at(1).toMap().value(QStringLiteral("name")).toString(), deskName);

        QTRY_COMPARE_WITH_TIMEOUT(m_bridge->allowedDevices().size(), 1, 5000);
        const QVariantMap allowed = m_bridge->allowedDevices().at(0).toMap();
        // The core matches on the name as it stored it; the title is what is shown.
        QCOMPARE(allowed.value(QStringLiteral("name")).toString(), phoneName);
        QCOMPARE(allowed.value(QStringLiteral("title")).toString(), phoneShown);
        QCOMPARE(allowed.value(QStringLiteral("mac")).toString(), phoneMac);
    }

    void realTrustedDevicesNoticeRoundTrip()
    {
        // The settings of an older version: a trusted device known by name and address only.
        const QJsonObject legacy{{QStringLiteral("allowed_devices"), QJsonArray{QJsonObject{{QStringLiteral("name"), QStringLiteral("old phone")}, {QStringLiteral("mac"), phoneMac}}}}};
        QVERIFY(seedSettings(legacy));
        QVERIFY(start());
        QVERIFY(m_bridge->trustedDevicesReset());
        QCOMPARE(callCore(interfaceName, QStringLiteral("AllowedDevices")).arguments().value(0).toString(), QStringLiteral("[]"));

        m_bridge->acknowledgeTrustedDevicesReset();
        QVERIFY(!m_bridge->trustedDevicesReset());
        QTRY_VERIFY_WITH_TIMEOUT(coreHas(QStringLiteral("TrustedDevicesReset"), QVariant(false)), 5000);
        QFile saved(homePath(QStringLiteral("config/kuickshare/settings.json")));
        QVERIFY(saved.open(QIODevice::ReadOnly));
        const QJsonObject settings = QJsonDocument::fromJson(saved.readAll()).object();
        QCOMPARE(settings.value(QStringLiteral("trusted_devices_reset_notice")).toBool(true), false);
        QCOMPARE(settings.value(QStringLiteral("allowed_reset_v1")).toBool(), true);
    }

    void realRequirementsReportParses()
    {
        QVERIFY(start());
        QSignalSpy errors(m_bridge.get(), &CoreBridge::errorOccurred);
        QVERIFY(!m_bridge->wifiRequirements().value(QStringLiteral("valid")).toBool());
        // No system bus: what could not be checked is unknown in the report, not an error.
        m_bridge->refreshWifiRequirements();
        QTRY_VERIFY_WITH_TIMEOUT(m_bridge->wifiRequirements().value(QStringLiteral("valid")).toBool(), 10000);
        QVERIFY(!m_bridge->wifiRequirementsBusy());
        const QVariantMap report = m_bridge->wifiRequirements();
        QCOMPARE(report.value(QStringLiteral("error")).toString(), QString());
        QCOMPARE(report.value(QStringLiteral("coreVersion")).toString(), coreProperties().value(QStringLiteral("Version")).toString());
        // The parser falls back to a default for a missing field, so compare with the core's own reply: the generation time and the time to live have no default that could match it, and the capabilities (all unknown without a system bus) catch a key renamed by the core.
        const QDBusMessage raw = callCore(interfaceName, QStringLiteral("WifiRequirements"), {false});
        const QJsonObject wire = QJsonDocument::fromJson(raw.arguments().value(0).toString().toUtf8()).object();
        QCOMPARE(report.value(QStringLiteral("generatedAtMs")).toLongLong(), wire.value(QStringLiteral("generated_at_ms")).toInteger());
        QCOMPARE(report.value(QStringLiteral("ttlMs")).toLongLong(), wire.value(QStringLiteral("ttl_ms")).toInteger());
        QCOMPARE(report.value(QStringLiteral("packaging")).toString(), wire.value(QStringLiteral("packaging")).toString());
        const QJsonObject core = wire.value(QStringLiteral("capabilities")).toObject();
        QCOMPARE(core.size(), 3);
        const QVariantMap capabilities = report.value(QStringLiteral("capabilities")).toMap();
        const QList<std::pair<QString, QString>> names = {{QStringLiteral("sending"), QStringLiteral("sending")},
                                                          {QStringLiteral("receiving"), QStringLiteral("receiving")},
                                                          {QStringLiteral("joinNetwork"), QStringLiteral("join_network")}};
        for (const auto &[shown, key] : names) {
            QCOMPARE(capabilities.value(shown).toMap().value(QStringLiteral("status")).toString(), core.value(key).toString());
        }
        QVERIFY(errors.isEmpty());
    }

    // The error names are those of AnswerError in dbus.rs; nothing waits here, so every answer is refused.
    void realAnswerRefusalIsRecognised()
    {
        QVERIFY(start());
        const QVariantList accept{askedId, QVariant::fromValue(quint64(7)), QStringLiteral("accept")};
        const QDBusMessage notWaiting = callCore(interfaceName, QStringLiteral("AnswerTransfer"), accept);
        QCOMPARE(notWaiting.type(), QDBusMessage::ErrorMessage);
        QCOMPARE(notWaiting.errorName(), errorPrefix + QStringLiteral("NotWaiting"));

        QSignalSpy errors(m_bridge.get(), &CoreBridge::errorOccurred);
        QSignalSpy refused(m_bridge.get(), &CoreBridge::answerRefused);
        QSignalSpy notApplied(m_bridge.get(), &CoreBridge::answerNotApplied);
        m_bridge->answerWithToken(askedId, 7, QStringLiteral("accept"));
        QTRY_COMPARE_WITH_TIMEOUT(refused.size(), 1, 5000);
        QCOMPARE(refused.at(0).at(0).toString(), askedId);
        QCOMPARE(errors.size(), 1);
        QCOMPARE(errors.at(0).at(0).toString(), QStringLiteral("This transfer is no longer waiting for an answer"));
        QCOMPARE(notApplied.size(), 0);

        // An answer the API does not know is not a stale prompt: it stays.
        const QDBusMessage invalid = callCore(interfaceName, QStringLiteral("AnswerTransfer"), {askedId, QVariant::fromValue(quint64(7)), QStringLiteral("maybe")});
        QVERIFY2(invalid.errorName().endsWith(QStringLiteral("InvalidArgs")), qPrintable(invalid.errorName()));
        m_bridge->answerWithToken(askedId, 7, QStringLiteral("maybe"));
        QTRY_COMPARE_WITH_TIMEOUT(notApplied.size(), 1, 5000);
        QCOMPARE(refused.size(), 1);
    }

    // The core takes each write with the type the bridge sends, and then reports it back. The bridge writes the names, so a wire type wrong for zbus shows as a value that never arrives.
    void realCoreAcceptsTheSetters()
    {
        QVERIFY(seedAll());
        QVERIFY(start());
        struct Setter
        {
            QString property;
            std::function<void()> apply;
            QVariant expected;
        };
        const QList<Setter> setters{
            {QStringLiteral("Visible"), [this] { m_bridge->setVisible(true); }, QVariant(true)},
            {QStringLiteral("HideWhenDnd"), [this] { m_bridge->setHideWhenDnd(true); }, QVariant(true)},
            {QStringLiteral("HistoryEnabled"), [this] { m_bridge->setHistoryEnabled(true); }, QVariant(true)},
            {QStringLiteral("HistoryKeepDays"), [this] { m_bridge->setHistoryKeepDays(7); }, QVariant::fromValue(quint32(7))},
            {QStringLiteral("HideHistoryFilters"), [this] { m_bridge->setHideHistoryFilters(false); }, QVariant(false)},
            {QStringLiteral("TrayIcon"), [this] { m_bridge->setTrayIcon(true); }, QVariant(true)},
            {QStringLiteral("DolphinIntegration"), [this] { m_bridge->setDolphinIntegration(true); }, QVariant(true)},
            {QStringLiteral("TrustedDevicesEnabled"), [this] { m_bridge->setTrustedDevicesEnabled(true); }, QVariant(true)},
            {QStringLiteral("WifiAutoJoin"), [this] { m_bridge->setWifiAutoJoin(false); }, QVariant(false)},
            {QStringLiteral("WindowOpen"), [this] { m_bridge->setWindowOpen(true); }, QVariant(true)},
            {QStringLiteral("DownloadDir"), [this] { m_bridge->setDownloadDir(homePath(QStringLiteral("elsewhere"))); }, QVariant(homePath(QStringLiteral("elsewhere")))},
            // It restarts the sharing engine of the core, as StaticPort below does.
            {QStringLiteral("DeviceName"), [this] { m_bridge->setDeviceName(QStringLiteral("Den")); }, QVariant(QStringLiteral("Den"))},
        };
        for (const Setter &setter : setters) {
            QVERIFY2(!coreHas(setter.property, setter.expected), qPrintable(setter.property + QStringLiteral(" already has the value the setter writes")));
            setter.apply();
            QTRY_VERIFY2_WITH_TIMEOUT(coreHas(setter.property, setter.expected), qPrintable(coreHasText(setter.property, setter.expected)), 10000);
        }
        // Probed just before the write, so that no other process takes the port in between.
        const quint32 port = freePort();
        QVERIFY(port != 0);
        const QVariant expectedPort = QVariant::fromValue(port);
        QVERIFY(!coreHas(QStringLiteral("StaticPort"), expectedPort));
        m_bridge->setStaticPort(int(port));
        QTRY_VERIFY2_WITH_TIMEOUT(coreHas(QStringLiteral("StaticPort"), expectedPort), qPrintable(coreHasText(QStringLiteral("StaticPort"), expectedPort)), 10000);
        // What the bridge shows after the reads that follow the writes is what the core holds.
        QTRY_COMPARE_WITH_TIMEOUT(m_bridge->staticPort(), int(port), 5000);
        QCOMPARE(m_bridge->deviceName(), QStringLiteral("Den"));
        QCOMPARE(m_bridge->historyKeepDays(), 7);
    }

    void realVisibleUntilIsSignalled()
    {
        QVERIFY(seedAll());
        QVERIFY(start());
        QSignalSpy changed(m_bridge.get(), &CoreBridge::visibleUntilChanged);
        const qint64 before = QDateTime::currentSecsSinceEpoch();
        m_bridge->makeVisibleFor(120);
        QTRY_COMPARE_WITH_TIMEOUT(changed.size(), 1, 5000);
        QVERIFY(m_bridge->visibleUntil() >= before + 120);
        QVERIFY(m_bridge->visibleUntil() <= QDateTime::currentSecsSinceEpoch() + 120);
        QCOMPARE(coreProperties().value(QStringLiteral("VisibleUntil")).toLongLong(), m_bridge->visibleUntil());

        m_bridge->makeVisibleFor(0);
        QTRY_COMPARE_WITH_TIMEOUT(changed.size(), 2, 5000);
        QCOMPARE(m_bridge->visibleUntil(), qint64(0));
    }

    void realUnpairReloadsTrustedDevices()
    {
        QVERIFY(seedAll());
        QVERIFY(start());
        QTRY_COMPARE_WITH_TIMEOUT(m_bridge->trustedDevices().size(), 2, 5000);
        QSignalSpy changed(m_bridge.get(), &CoreBridge::trustedDevicesChanged);
        m_bridge->unpair(laptopFingerprint);
        QTRY_COMPARE_WITH_TIMEOUT(changed.size(), 1, 5000);
        QCOMPARE(m_bridge->trustedDevices().size(), 1);
        QCOMPARE(m_bridge->trustedDevices().at(0).toMap().value(QStringLiteral("fingerprint")).toString(), deskFingerprint);

        QFile saved(homePath(QStringLiteral("data/kuickshare/peers.json")));
        QVERIFY(saved.open(QIODevice::ReadOnly));
        const QJsonArray peers = QJsonDocument::fromJson(saved.readAll()).array();
        QCOMPARE(peers.size(), 1);
        QCOMPARE(peers.at(0).toObject().value(QStringLiteral("fingerprint")).toString(), deskFingerprint);
    }

    void realQuitStopsTheCore()
    {
        QVERIFY(start());
        // Blocks until the name is gone.
        QVERIFY(m_bridge->stopService());
        QVERIFY(!QDBusConnection::sessionBus().interface()->isServiceRegistered(coreService).value());
        QTRY_VERIFY_WITH_TIMEOUT(m_daemon->state() == QProcess::NotRunning, 10000);
        QCOMPARE(m_daemon->exitStatus(), QProcess::NormalExit);
        QCOMPARE(m_daemon->exitCode(), 0);
        QTRY_VERIFY_WITH_TIMEOUT(!m_bridge->connected(), 5000);
    }

private:
    std::unique_ptr<QTemporaryDir> m_home;
    std::unique_ptr<QProcess> m_daemon;
    std::unique_ptr<CoreBridge> m_bridge;
};

int main(int argc, char **argv)
{
    // Before the application object: Qt reads the variables when it first needs them. Nothing of the user's is read or written, and no core of the desktop is reached.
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
    CoreBridgeDaemonTest test;
    const int result = QTest::qExec(&test, argc, argv);
    // Stopped before the application object goes: the bus is a QProcess, which is stopped through the event machinery.
    bus.stop();
    return result;
}

#include "corebridge_daemon_test.moc"
