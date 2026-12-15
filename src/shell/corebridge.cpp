#include "corebridge.h"

#include <QCoreApplication>
#include <QDBusConnection>
#include <QDBusConnectionInterface>
#include <QDBusArgument>
#include <QDBusError>
#include <QDBusPendingCall>
#include <QDBusPendingCallWatcher>
#include <QDBusPendingReply>
#include <QDBusServiceWatcher>
#include <QDBusUnixFileDescriptor>
#include <QDBusVariant>
#include <QDebug>
#include <QElapsedTimer>
#include <QClipboard>
#include <QDesktopServices>
#include <QFileInfo>
#include <QDir>
#include <QDateTime>
#include <QMimeData>
#include <QImage>
#include <QGuiApplication>
#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>
#include <QStandardPaths>
#include <QLocale>
#include <QMimeDatabase>
#include <QProcess>
#include <QRegularExpression>
#include <QThread>

#include <KLocalizedString>

#include "autostart.h"
#include "coreerror.h"
#include "folderexpand.h"
#include "openablefile.h"
#include <kcoreaddons.h>
#include "dolphinmenu.h"
#include "integration.h"
#include "launcher.h"
#include "portalautostart.h"
#include "portalspawn.h"
#include "stalecore.h"

namespace
{
    const QString service = QStringLiteral("io.github.the_beper.KuickShare");
    const QString path = QStringLiteral("/io/github/the_beper/KuickShare");
    const QString iface = QStringLiteral("io.github.the_beper.KuickShare1");
    const QString propsIface = QStringLiteral("org.freedesktop.DBus.Properties");

    // The tests in src/core/app.rs read these values and check the core's own bounds against them.
    // How long a stuck core gets to exit after a SIGTERM: its exit (engine stop, then Wi-Fi cleanup) must end within this.
    constexpr int stuckCoreExitWaitMs = 3000;
    constexpr int pendingSendTimeoutMs = 60'000;
    // `TrustNetwork` may wait for two polkit prompts; the core gives up first (`TRUST_DEADLINE`), so its answer always arrives.
    constexpr int trustNetworkTimeoutMs = 120'000;

    QDBusMessage methodCall(const QString &interface, const QString &method)
    {
        return QDBusMessage::createMethodCall(service, path, interface, method);
    }

    /// Asks the core whether a transfer is busy (`TransferBusy`), for a shell that started
    /// after the transfer did and so has nothing in its model. The call blocks the GUI thread
    /// up to 2 s: it is made rarely (a quit question, the 30 s idle timer of an update).
    /// `modelSays` is the answer when the core is not there or does not reply.
    bool coreTransferBusy(bool modelSays)
    {
        auto bus = QDBusConnection::sessionBus();
        const QDBusReply<bool> registered = bus.interface()->isServiceRegistered(service);
        if (!registered.isValid() || !registered.value()) {
            return modelSays;
        }
        QDBusMessage get = methodCall(propsIface, QStringLiteral("Get"));
        get << iface << QStringLiteral("TransferBusy");
        const QDBusMessage reply = bus.call(get, QDBus::Block, 2000);
        if (reply.type() != QDBusMessage::ReplyMessage || reply.arguments().isEmpty()) {
            return modelSays;
        }
        return reply.arguments().constFirst().value<QDBusVariant>().variant().toBool();
    }
}

namespace
{
    using CoreError::unreachable;

    /// What the user reads when a call to the core failed: a sentence of ours when nobody answered or the engine is
    /// stopped, otherwise the core's own message (its outermost layer, see `failed()` in dbus.rs).
    QString reportedError(const QDBusError &error)
    {
        qWarning() << "a call to the core failed:" << error.name() << error.message();
        switch (CoreError::kindOf(error)) {
        case CoreError::Kind::Unreachable:
            return i18n("The sharing service is not responding. Restart KuickShare and try again");
        case CoreError::Kind::NotRunning:
            return i18n("The sharing service is not running. Restart KuickShare and try again");
        case CoreError::Kind::Other:
            break;
        }
        return error.message().isEmpty() ? i18n("Something went wrong. Try again, and look in the log if it keeps happening") : error.message();
    }

    /// What the user reads when `TrustNetwork` failed (the names of `TrustNetworkError` in dbus.rs); `network` is the name of the network asked about, empty when it is no longer the one shown.
    QString trustNetworkError(const QDBusError &error, const QString &network)
    {
        const QString name = error.name();
        const auto is = [&name](const char *suffix) { return name == QString(iface + QStringLiteral(".Error.") + QLatin1String(suffix)); };
        if (is("FirewallDenied")) {
            return i18n("The firewall did not allow the change");
        }
        if (is("ProfileDenied") && !network.isEmpty()) {
            return i18n("NetworkManager did not allow changing “%1”", network);
        }
        if (is("NoPassword")) {
            return i18n("A network without a password can’t be trusted");
        }
        if (is("NetworkChanged")) {
            return i18n("The network changed. Try again");
        }
        if (is("Busy")) {
            return i18n("Wait for the transfer to end");
        }
        // InvalidArgs (a profile NetworkManager does not keep, Home as the firewall's default zone) and the rest.
        return reportedError(error);
    }

    /// `LanReceive` (a{ss}, which Qt hands over unconverted) the way QML reads it; nothing, from a core without the property, is an empty map.
    QVariantMap lanReceiveMap(const QVariant &value)
    {
        const auto raw = qdbus_cast<QMap<QString, QString>>(value);
        if (raw.isEmpty()) {
            return {};
        }
        return {{QStringLiteral("state"), raw.value(QStringLiteral("state"))},
                {QStringLiteral("network"), CoreBridge::plain(raw.value(QStringLiteral("network")))},
                {QStringLiteral("uuid"), raw.value(QStringLiteral("uuid"))},
                {QStringLiteral("zone"), raw.value(QStringLiteral("zone"))},
                {QStringLiteral("port"), raw.value(QStringLiteral("port")).toInt()},
                {QStringLiteral("wired"), raw.value(QStringLiteral("wired")) == QLatin1String("true")}};
    }
}

namespace
{
    QString autostartReason()
    {
        return i18nc("@info reason the desktop's Background portal shows when it asks to allow the start at login", "Starts KuickShare hidden at login, so it can receive files");
    }

    // Images pasted from the clipboard are saved here to be sent; they are of no use after that.
    void removeOldClipboardImages()
    {
        const QDir dir(QStandardPaths::writableLocation(QStandardPaths::CacheLocation) + QStringLiteral("/clipboard"));
        const QDateTime limit = QDateTime::currentDateTime().addSecs(-3600);
        for (const QFileInfo &file : dir.entryInfoList(QDir::Files)) {
            if (file.lastModified() < limit) {
                QFile::remove(file.absoluteFilePath());
            }
        }
    }
}

CoreBridge::CoreBridge(QObject *parent)
    : QObject(parent), m_autostart(Launcher::inFlatpak() ? PortalAutostart::isEnabled() : Autostart::isEnabled())
{
    if (Launcher::inFlatpak()) {
        m_portalAutostart = new PortalAutostart(this);
        connect(m_portalAutostart, &PortalAutostart::finished, this, [this](bool enabled, PortalAutostart::Failure failure) {
            m_autostart = enabled;
            emit autostartChanged();
            // A reset on a desktop without the portal has nothing to undo: no message for it.
            const bool quiet = m_autostartReset && failure == PortalAutostart::Failure::Unavailable;
            m_autostartReset = false;
            if (quiet) {
                return;
            }
            switch (failure) {
            case PortalAutostart::Failure::None:
                break;
            case PortalAutostart::Failure::Unavailable:
                emit errorOccurred(i18n("Start at login needs the desktop’s Background portal (xdg-desktop-portal), which did not answer. Install or start it, then try again"));
                break;
            case PortalAutostart::Failure::Denied:
                emit errorOccurred(i18n("Start at login is off: the desktop does not allow KuickShare to run in the background. Allow it with: flatpak permission-set background background %1 yes", Launcher::flatpakId()));
                break;
            case PortalAutostart::Failure::Failed:
                emit errorOccurred(i18n("Could not change Start at login. Try again"));
                break;
            }
        });
    }
    connect(&m_transfers, &TransferModel::busyChanged, this, &CoreBridge::transferBusyChanged);
    connect(&m_transfers, &TransferModel::transferEnded, this, &CoreBridge::transferEnded);
    auto bus = QDBusConnection::sessionBus();
    bus.connect(service, path, iface, QStringLiteral("TransferUpdated"), this, SLOT(onTransferUpdated(QString, QVariantMap)));
    bus.connect(service, path, iface, QStringLiteral("DeviceFound"), this, SLOT(onDeviceFound(QString, QVariantMap)));
    bus.connect(service, path, iface, QStringLiteral("DeviceLost"), this, SLOT(onDeviceLost(QString)));
    bus.connect(service, path, iface, QStringLiteral("PairingCode"), this, SLOT(onPairingCode(QString, QString)));
    bus.connect(service, path, iface, QStringLiteral("PairingFinished"), this, SLOT(onPairingFinished(bool, QString, QString)));
    bus.connect(service, path, iface, QStringLiteral("WifiUpgradeBlocked"), this, SLOT(onWifiUpgradeBlocked(QString)));
    bus.connect(service, path, iface, QStringLiteral("WifiRequirementsChanged"), this, SLOT(onWifiRequirementsSignal(QString)));
    bus.connect(service, path, QStringLiteral("org.freedesktop.DBus.Properties"), QStringLiteral("PropertiesChanged"), this, SLOT(onPropertiesChanged(QString, QVariantMap, QStringList)));
    bus.connect(service, path, iface, QStringLiteral("TrustedChanged"), this, SLOT(loadTrustedDevices()));

    // Hidden filters must not keep narrowing the list, and the page that shows them may not exist when this changes. The search text stays: its field is still shown.
    connect(this, &CoreBridge::hideHistoryFiltersChanged, this, [this] {
        if (m_hideHistoryFilters) {
            m_filteredTransfers.setDirection(QStringLiteral("all"));
            m_filteredTransfers.setStatus(QStringLiteral("all"));
        }
    });

    auto *watcher = new QDBusServiceWatcher(service, bus, QDBusServiceWatcher::WatchForOwnerChange, this);
    connect(watcher, &QDBusServiceWatcher::serviceRegistered, this, &CoreBridge::onServiceRegistered);
    connect(watcher, &QDBusServiceWatcher::serviceUnregistered, this, &CoreBridge::onServiceUnregistered);

    // A restart of the discovery registers the Bluetooth advertisement again and stops a scan
    // window in progress: keep it running for a while after the user leaves the Send page.
    m_discoveryStopTimer.setSingleShot(true);
    m_discoveryStopTimer.setInterval(30000);
    connect(&m_discoveryStopTimer, &QTimer::timeout, this, &CoreBridge::stopDiscoveryNow);

    // The core shows up on the bus a few seconds after being started detached; when it never
    // does, the "service not running" offer comes back.
    m_serviceStartTimer.setSingleShot(true);
    connect(&m_serviceStartTimer, &QTimer::timeout, this, [this] {
        if (m_serviceStarting && !m_connected)
        {
            m_serviceStarting = false;
            emit serviceStartingChanged();
        } });

    // A report goes stale when its time to live is over (see `adoptRequirements`).
    m_requirementsStaleTimer.setSingleShot(true);
    connect(&m_requirementsStaleTimer, &QTimer::timeout, this, [this] {
        if (m_requirementsHasReport && !m_requirementsStale) {
            markRequirementsStale(m_requirementsError);
        } });
    rebuildRequirementsMap();

    removeOldClipboardImages();

    // What the Paste buttons can do depends on what is on the clipboard.
    connect(QGuiApplication::clipboard(), &QClipboard::dataChanged, this, &CoreBridge::updateClipboard);
    updateClipboard();

    if (bus.interface()->isServiceRegistered(service)) {
        onServiceRegistered();
    } else {
        startCore();
    }
}

CoreBridge::~CoreBridge() = default;

void CoreBridge::startService()
{
    // A core that runs but never took its bus name cannot be reached or stopped by D-Bus: the
    // pid file says which process it is.
    killStaleCore();
    startCore();
}

// Runs from Start Service, and blocks the GUI thread while a stuck core exits (at most
// `stuckCoreExitWaitMs`): the fresh core must not start while the old one still releases the
// Wi-Fi and the firewall port. One still running then is left, and the fresh core starts anyway
// (its start sweeps leftover Wi-Fi profiles).
void CoreBridge::killStaleCore()
{
    QFile pidFile(StaleCore::pidFile());
    if (!pidFile.open(QIODevice::ReadOnly | QIODevice::Text)) {
        return;
    }
    bool ok = false;
    const qint64 pid = pidFile.readAll().trimmed().toLongLong(&ok);
    pidFile.close();
    if (!ok || pid <= 0) {
        return;
    }
    const QDBusReply<bool> registered = QDBusConnection::sessionBus().interface()->isServiceRegistered(service);
    if (registered.isValid() && registered.value()) {
        // It serves: there is nothing stuck to kill.
        return;
    }
    // `Quit` cannot reach a core off the bus: SIGTERM takes the same way out. Only a process named
    // `kuickshared` gets it (the pid file may name a process of another sandbox, then nothing is
    // killed), and its exit (engine stop, then Wi-Fi cleanup) fits in `stuckCoreExitWaitMs`.
    if (!StaleCore::terminate(pid, stuckCoreExitWaitMs)) {
        qWarning() << "the stuck core" << pid << "is still running after SIGTERM";
    }
}

// Blocks the GUI thread up to 5 s for the call and 8 s for the stop; it runs only at exit,
// when the window is gone.
bool CoreBridge::stopService()
{
    if (!m_connected) {
        return true;
    }
    const QDBusReply<void> reply = QDBusConnection::sessionBus().call(methodCall(iface, QStringLiteral("Quit")), QDBus::Block, 5000);
    if (!reply.isValid()) {
        qWarning() << "the core did not take Quit:" << reply.error().message();
        return false;
    }
    // The graceful stop takes a few seconds (the engine first, then the Wi-Fi cleanup).
    QElapsedTimer wait;
    wait.start();
    while (wait.elapsed() < 8000) {
        QThread::msleep(100);
        const QDBusReply<bool> running = QDBusConnection::sessionBus().interface()->isServiceRegistered(service);
        if (!running.isValid() || !running.value()) {
            return true;
        }
    }
    qWarning() << "the core still serves after Quit";
    return false;
}

void CoreBridge::startCore()
{
    // The core is detached: it owns the background (tray, notifications) and outlives this
    // window. It starts either through the Flatpak portal (the install runs inside the same
    // sandbox) or as a detached sibling of this binary.
    m_serviceStarting = true;
    emit serviceStartingChanged();
    // Starting ends when the service shows up on the bus (see onServiceRegistered). When it
    // never does, the user gets the "Start Service" offer when this timer clears the state.
    m_serviceStartTimer.stop();
    m_serviceStartTimer.start(10000);
    const QString corePath = QCoreApplication::applicationDirPath() + QStringLiteral("/kuickshared");
    if (Launcher::inFlatpak()) {
        // The portal reads argv as NUL-terminated byte strings (`aay`), and spawns the app of
        // this one inside its own sandbox.
        const QVariant argv = PortalSpawn::byteArgv({corePath});
        auto spawn = QDBusMessage::createMethodCall(QStringLiteral("org.freedesktop.portal.Flatpak"), QStringLiteral("/org/freedesktop/portal/Flatpak"), QStringLiteral("org.freedesktop.portal.Flatpak"), QStringLiteral("Spawn"));
        spawn << QByteArray("/\0", 2) << argv << PortalSpawn::emptyMap(QMetaType::fromType<uint>(), QMetaType::fromType<QDBusUnixFileDescriptor>()) << PortalSpawn::emptyMap(QMetaType::fromType<QString>(), QMetaType::fromType<QString>()) << 2u << QVariantMap();
        const QDBusMessage reply = QDBusConnection::sessionBus().call(spawn, QDBus::Block, 5000);
        if (reply.type() == QDBusMessage::ReplyMessage) {
            return;
        }
        qWarning() << "Flatpak portal Spawn of the core failed:" << reply.errorName() << reply.errorMessage();
        // Without a portal (a test container holds a session bus and no desktop): the core is
        // inside this sandbox too, and a detached start of it outlives this window the same
        // way. The direct starts below do that.
    }
    QProcess process;
    if (Launcher::inAppImage()) {
        // The core runs through its sharun link in $APPDIR/bin, which loads it with the bundled
        // libc. applicationDirPath() is not reliable here: builds of the same code have given
        // $APPDIR/shared/bin (the bare ELF files, which need the host's ld.so) and $APPDIR/bin.
        const QString bundledCore = Launcher::appDir() + QStringLiteral("/bin/kuickshared");
        // The variables of the running image point at its own mount (see updatewatcher); the
        // started one sets them again for itself.
        auto environment = QProcessEnvironment::systemEnvironment();
        environment.remove(QStringLiteral("ARGV0"));
        environment.remove(QStringLiteral("APPDIR"));
        process.setProgram(bundledCore);
        process.setProcessEnvironment(environment);
        if (!process.startDetached()) {
            qWarning() << "cannot start detached KuickShare core" << bundledCore;
        }
        return;
    }
    if (!QProcess::startDetached(corePath, {})) {
        qWarning() << "cannot start detached KuickShare core" << corePath;
    }
}

void CoreBridge::setUpdateInstalled(bool installed)
{
    if (m_updateInstalled != installed) {
        m_updateInstalled = installed;
        emit updateInstalledChanged();
    }
}

// The model only knows the transfers that ran while this shell was up; the core knows all.
bool CoreBridge::transferActive() const
{
    return m_transfers.hasActive() || coreTransferBusy(false);
}

bool CoreBridge::transferLive() const
{
    return m_transfers.hasLive() || coreTransferBusy(false);
}

void CoreBridge::resetSettings()
{
    callAsync(methodCall(iface, QStringLiteral("ResetSettings")), [this] {
        m_devices.clear(); // sharing restarted: the old cards are gone
        // What the app keeps itself: no autostart, and the Dolphin entry on, as in a fresh install.
        if (m_portalAutostart) {
            // Also with no state file yet, so an entry written by an older version is removed too.
            m_autostartReset = true;
            m_portalAutostart->request(false, autostartReason());
        } else {
            Autostart::setEnabled(false);
            m_autostart = Autostart::isEnabled();
            emit autostartChanged();
        }
        DolphinMenu::setEnabled(true);
        refreshProperties();
    });
}

void CoreBridge::updateClipboard()
{
    const QMimeData *data = QGuiApplication::clipboard()->mimeData();
    bool hasText = false;
    bool hasFiles = false;
    if (data) {
        hasText = data->hasText() && !data->text().isEmpty();
        if (data->hasUrls()) {
            for (const QUrl &url : data->urls()) {
                const QFileInfo info(url.toLocalFile());
                if (url.isLocalFile() && (info.isFile() || info.isDir())) {
                    hasFiles = true;
                    break;
                }
            }
        }
        // An image that comes without text (a screenshot, a picture copied from a viewer)
        hasFiles = hasFiles || (data->hasImage() && !hasText);
    }
    if (hasText != m_clipboardHasText || hasFiles != m_clipboardHasFiles) {
        m_clipboardHasText = hasText;
        m_clipboardHasFiles = hasFiles;
        emit clipboardChanged();
    }
}

QString CoreBridge::plain(const QString &text)
{
    QString out = text;
    out.replace(QLatin1Char('<'), QChar(0x2039)).replace(QLatin1Char('>'), QChar(0x203A));
    return out;
}

QString CoreBridge::qtVersion() const
{
    return QString::fromLatin1(qVersion());
}

QString CoreBridge::frameworksVersion() const
{
    return KCoreAddons::versionString();
}

QStringList CoreBridge::clipboardFiles() const
{
    const QMimeData *data = QGuiApplication::clipboard()->mimeData();
    QStringList files;
    if (!data) {
        return files;
    }
    if (data->hasUrls()) {
        for (const QUrl &url : data->urls()) {
            const QString path = url.toLocalFile();
            const QFileInfo info(path);
            if (url.isLocalFile() && (info.isFile() || info.isDir())) {
                files << path;
            }
        }
        if (!files.isEmpty()) {
            return files;
        }
    }
    if (data->hasImage() && !data->hasText()) {
        const QImage image = qvariant_cast<QImage>(data->imageData());
        const QString dir = QStandardPaths::writableLocation(QStandardPaths::CacheLocation) + QStringLiteral("/clipboard");
        if (!image.isNull() && QDir().mkpath(dir)) {
            const QString path = dir + QStringLiteral("/clipboard-") + QDateTime::currentDateTime().toString(QStringLiteral("yyyyMMdd-HHmmss-zzz")) + QStringLiteral(".png");
            if (image.save(path, "PNG")) {
                files << path;
            }
        }
    }
    return files;
}

void CoreBridge::onServiceRegistered()
{
    m_connected = true;
    if (m_serviceStarting) {
        m_serviceStarting = false;
        m_serviceStartTimer.stop();
        emit serviceStartingChanged();
    }
    m_suspended = false; // a fresh core is not suspended
    emit suspendedChanged();
    // A fresh core does not know whether the window shows: tell it again.
    QDBusMessage window = methodCall(propsIface, QStringLiteral("Set"));
    window << iface << QStringLiteral("WindowOpen") << QVariant::fromValue(QDBusVariant(m_windowOpen));
    callAsync(window);
    emit connectedChanged();
    // A report of an earlier core says nothing about this one, and its late replies are ignored.
    m_requirementsTracker.invalidate();
    setRequirementsBusy(false);
    markRequirementsStale(QString());
    refreshProperties();
    m_transfers.clearAll();
    emit transfersReset();
    loadHistory();
    loadHistorySize();
    loadTrustedDevices();
    loadAllowedDevices();
    if (m_discoveryResume) {
        m_discoveryResume = false;
        startDiscovery();
    }
}

void CoreBridge::onServiceUnregistered()
{
    m_connected = false;
    if (m_visibleUntil != 0) {
        m_visibleUntil = 0; // temporary visibility does not outlive a core
        emit visibleUntilChanged();
    }
    m_discoveryResume = m_discoveryRunning;
    m_discoveryRunning = false;
    m_devices.clear();
    m_requirementsTracker.invalidate();
    setRequirementsBusy(false);
    markRequirementsStale(QStringLiteral("unavailable"));
    setLanReceive({});
    // The core will not report these any more.
    for (const QString &id : m_transfers.disconnectLive()) {
        emit transferChanged(id);
    }
    emit connectedChanged();
}

void CoreBridge::callAsync(const QDBusMessage &message, const std::function<void()> &onSuccess, const std::function<void()> &onError)
{
    auto *watcher = new QDBusPendingCallWatcher(QDBusConnection::sessionBus().asyncCall(message), this);
    connect(watcher, &QDBusPendingCallWatcher::finished, this, [this, onSuccess, onError](QDBusPendingCallWatcher *w) {
        w->deleteLater();
        const QDBusPendingReply<> reply = *w;
        if (reply.isError()) {
            emit errorOccurred(reportedError(reply.error()));
            refreshProperties(); // drop any optimistic value the UI is showing
            if (onError) {
                onError();
            }
        } else if (onSuccess) {
            onSuccess();
        } });
}

void CoreBridge::call(const QString &method, const QVariantList &args)
{
    auto msg = methodCall(iface, method);
    msg.setArguments(args);
    callAsync(msg);
}

void CoreBridge::refreshProperties()
{
    auto msg = methodCall(propsIface, QStringLiteral("GetAll"));
    msg << iface;
    auto *watcher = new QDBusPendingCallWatcher(QDBusConnection::sessionBus().asyncCall(msg), this);
    connect(watcher, &QDBusPendingCallWatcher::finished, this, [this](QDBusPendingCallWatcher *w) {
        w->deleteLater();
        const QDBusPendingReply<QVariantMap> reply = *w;
        if (reply.isError()) {
            qWarning() << "GetAll failed:" << reply.error().message();
            return;
        }
        const QVariantMap props = reply.value();
        m_visible = props.value(QStringLiteral("Visible"), m_visible).toBool();
        const qint64 visibleUntil = props.value(QStringLiteral("VisibleUntil"), 0).toLongLong();
        const bool visibleUntilDiffers = visibleUntil != m_visibleUntil;
        m_visibleUntil = visibleUntil;
        m_deviceName = props.value(QStringLiteral("DeviceName")).toString();
        m_downloadDir = props.value(QStringLiteral("DownloadDir")).toString();
        m_staticPort = props.value(QStringLiteral("StaticPort")).toInt();
        const bool suspended = props.value(QStringLiteral("Suspended"), m_suspended).toBool();
        const bool suspendedDiffers = suspended != m_suspended;
        m_suspended = suspended;
        const bool hide = props.value(QStringLiteral("HideWhenDnd"), m_hideWhenDnd).toBool();
        const bool hideChanged = hide != m_hideWhenDnd;
        m_hideWhenDnd = hide;
        const bool historyEnabled = props.value(QStringLiteral("HistoryEnabled"), m_historyEnabled).toBool();
        const int keepDays = props.value(QStringLiteral("HistoryKeepDays"), m_historyKeepDays).toInt();
        const bool historyChanged = historyEnabled != m_historyEnabled;
        const bool keepChanged = keepDays != m_historyKeepDays;
        m_historyEnabled = historyEnabled;
        m_historyKeepDays = keepDays;
        const bool hideFilters = props.value(QStringLiteral("HideHistoryFilters"), m_hideHistoryFilters).toBool();
        const bool hideFiltersChanged = hideFilters != m_hideHistoryFilters;
        m_hideHistoryFilters = hideFilters;
        const bool tray = props.value(QStringLiteral("TrayIcon"), m_trayIcon).toBool();
        const bool dolphin = props.value(QStringLiteral("DolphinIntegration"), m_dolphinIntegration).toBool();
        const bool trusted = props.value(QStringLiteral("TrustedDevicesEnabled"), m_trustedDevicesEnabled).toBool();
        const bool trustedChanged = trusted != m_trustedDevicesEnabled;
        m_trustedDevicesEnabled = trusted;
        const bool reset = props.value(QStringLiteral("TrustedDevicesReset"), m_trustedDevicesReset).toBool();
        const bool resetChanged = reset != m_trustedDevicesReset;
        m_trustedDevicesReset = reset;
        const bool wifiUpgrade = props.value(QStringLiteral("WifiUpgrade"), m_wifiUpgrade).toBool();
        const bool wifiChanged = wifiUpgrade != m_wifiUpgrade;
        m_wifiUpgrade = wifiUpgrade;
        const bool wifiAutoJoin = props.value(QStringLiteral("WifiAutoJoin"), m_wifiAutoJoin).toBool();
        const bool autoJoinDiffers = wifiAutoJoin != m_wifiAutoJoin;
        m_wifiAutoJoin = wifiAutoJoin;
        const bool insecure = props.value(QStringLiteral("InsecureHotspotAllowed"), m_insecureHotspotAllowed).toBool();
        const bool insecureChanged = insecure != m_insecureHotspotAllowed;
        m_insecureHotspotAllowed = insecure;
        const bool trayChanged = tray != m_trayIcon;
        const bool dolphinChanged = dolphin != m_dolphinIntegration;
        m_trayIcon = tray;
        m_dolphinIntegration = dolphin;
        // The setting is the truth: an update can put the entry back, and a package may not ship it (Flatpak, distro packages).
        // The AppImage only adds it when the user says so (first-start question, Preferences).
        if (!dolphin || !Launcher::inAppImage())
        {
            const bool synced = DolphinMenu::sync(dolphin);
            if (!synced && !m_dolphinSyncFailed)
            {
                qWarning() << "Could not update the Dolphin entry";
            }
            m_dolphinSyncFailed = !synced;
        }
        emit firstPropertiesReady();
        emit visibleChanged();
        if (visibleUntilDiffers) {
            emit visibleUntilChanged();
        }
        emit deviceNameChanged();
        emit downloadDirChanged();
        emit staticPortChanged();
        if (suspendedDiffers) {
            emit suspendedChanged();
        }
        if (hideChanged) {
            emit hideWhenDndChanged();
        }
        if (historyChanged) {
            emit historyEnabledChanged();
        }
        if (hideFiltersChanged) {
            emit hideHistoryFiltersChanged();
        }
        if (trayChanged) {
            emit trayIconChanged();
        }
        if (trustedChanged) {
            emit trustedDevicesEnabledChanged();
        }
        if (resetChanged) {
            emit trustedDevicesResetChanged();
        }
        if (dolphinChanged) {
            emit dolphinIntegrationChanged();
        }
        if (wifiChanged) {
            emit wifiUpgradeChanged();
        }
        if (autoJoinDiffers) {
            emit wifiAutoJoinChanged();
        }
        if (insecureChanged) {
            emit insecureHotspotAllowedChanged();
        }
        if (keepChanged) {
            emit historyKeepDaysChanged();
        }
        setLanReceive(lanReceiveMap(props.value(QStringLiteral("LanReceive")))); });
}

void CoreBridge::setLanReceive(const QVariantMap &lan)
{
    if (lan != m_lanReceive) {
        m_lanReceive = lan;
        emit lanReceiveChanged();
    }
}

void CoreBridge::setRemoteProperty(const QString &name, const QVariant &value)
{
    auto msg = methodCall(propsIface, QStringLiteral("Set"));
    msg << iface << name << QVariant::fromValue(QDBusVariant(value));
    // Name and port restart sharing, which forgets the devices found so far.
    const bool restarts = name == QLatin1String("DeviceName") || name == QLatin1String("StaticPort");
    callAsync(msg, [this, restarts] {
        if (restarts) {
            m_devices.clear();
        }
        refreshProperties();
    });
}

void CoreBridge::loadHistory()
{
    auto *watcher = new QDBusPendingCallWatcher(QDBusConnection::sessionBus().asyncCall(methodCall(iface, QStringLiteral("History"))), this);
    connect(watcher, &QDBusPendingCallWatcher::finished, this, [this](QDBusPendingCallWatcher *w) {
        w->deleteLater();
        const QDBusPendingReply<QString> reply = *w;
        if (reply.isError()) {
            qWarning() << "History failed:" << reply.error().message();
            return;
        }
        const QJsonArray entries = QJsonDocument::fromJson(reply.value().toUtf8()).array();
        for (const QJsonValue &value : entries) {
            const QJsonObject object = value.toObject();
            QStringList files;
            for (const QJsonValue &file : object.value(QStringLiteral("files")).toArray()) {
                files << file.toString();
            }
            const qlonglong bytes = object.value(QStringLiteral("total_bytes")).toVariant().toLongLong();
            const QString state = object.value(QStringLiteral("state")).toString();
            m_transfers.addHistory({
                {QStringLiteral("history_uid"), object.value(QStringLiteral("uid")).toVariant().toULongLong()},
                {QStringLiteral("trusted"), object.value(QStringLiteral("trusted")).toBool() ? plain(object.value(QStringLiteral("device")).toString()) : QString()},
                {QStringLiteral("kind"), object.value(QStringLiteral("kind")).toString()},
                {QStringLiteral("state"), state},
                {QStringLiteral("device"), plain(object.value(QStringLiteral("device")).toString())},
                {QStringLiteral("payload_kind"), object.value(QStringLiteral("payload_kind")).toString()},
                {QStringLiteral("files"), plain(files.join(QLatin1Char('\n')))},
                {QStringLiteral("text"), object.value(QStringLiteral("text")).toString()},
                {QStringLiteral("total_bytes"), bytes},
                {QStringLiteral("ack_bytes"), state == QLatin1String("Finished") ? bytes : 0},
                {QStringLiteral("time"), object.value(QStringLiteral("time")).toVariant().toLongLong()},
            });
        } });
}

void CoreBridge::loadTrustedDevices()
{
    auto *watcher = new QDBusPendingCallWatcher(QDBusConnection::sessionBus().asyncCall(methodCall(iface, QStringLiteral("TrustedDevices"))), this);
    connect(watcher, &QDBusPendingCallWatcher::finished, this, [this](QDBusPendingCallWatcher *w) {
        w->deleteLater();
        const QDBusPendingReply<QString> reply = *w;
        if (reply.isError()) {
            return;
        }
        m_trustedDevices.clear();
        for (const QJsonValue &value : QJsonDocument::fromJson(reply.value().toUtf8()).array()) {
            QVariantMap device = value.toObject().toVariantMap();
            device[QStringLiteral("name")] = plain(device.value(QStringLiteral("name")).toString());
            m_trustedDevices << device;
        }
        emit trustedDevicesChanged(); });
}

void CoreBridge::loadAllowedDevices()
{
    auto *watcher = new QDBusPendingCallWatcher(QDBusConnection::sessionBus().asyncCall(methodCall(iface, QStringLiteral("AllowedDevices"))), this);
    connect(watcher, &QDBusPendingCallWatcher::finished, this, [this](QDBusPendingCallWatcher *w) {
        w->deleteLater();
        const QDBusPendingReply<QString> reply = *w;
        if (reply.isError()) {
            return;
        }
        m_allowedDevices.clear();
        for (const QJsonValue &value : QJsonDocument::fromJson(reply.value().toUtf8()).array()) {
            // "name" is what the core matches on (to forget it); "title" is what is shown.
            QVariantMap device = value.toObject().toVariantMap();
            device[QStringLiteral("title")] = plain(device.value(QStringLiteral("name")).toString());
            m_allowedDevices << device;
        }
        emit allowedDevicesChanged(); });
}

void CoreBridge::answerTransfer(const QString &id, const QString &answer)
{
    answerWithToken(id, m_transfers.info(id).value(QStringLiteral("consent")).toULongLong(), answer);
}

void CoreBridge::answerWithToken(const QString &id, quint64 token, const QString &answer)
{
    if (token == 0) {
        // The core reported no consent for this transfer: nothing waits for an answer.
        emit answerRefused(id);
        return;
    }
    auto msg = methodCall(iface, QStringLiteral("AnswerTransfer"));
    msg << id << token << answer;
    auto *watcher = new QDBusPendingCallWatcher(QDBusConnection::sessionBus().asyncCall(msg), this);
    connect(watcher, &QDBusPendingCallWatcher::finished, this, [this, id](QDBusPendingCallWatcher *w) {
        w->deleteLater();
        const QDBusPendingReply<> reply = *w;
        if (!reply.isError()) {
            return;
        }
        // The core names why it refused (`<interface>.Error.<Name>`).
        const QString name = reply.error().name();
        const auto is = [&name](const char *suffix) { return name.endsWith(QLatin1String(suffix)); };
        if (is(".Error.NotWaiting") || is(".Error.Expired") || is(".Error.StaleToken")) {
            // Nothing waits for this answer any more: the prompt is stale.
            emit errorOccurred(i18n("This transfer is no longer waiting for an answer"));
            emit answerRefused(id);
            return;
        }
        // The transfer still waits (the sender cannot be trusted, or something else went wrong):
        // the prompt stays, so the user can accept it without trusting.
        if (is(".Error.NoMac")) {
            emit errorOccurred(i18n("This device cannot be trusted: its network address is not known"));
        } else if (is(".Error.NoName")) {
            emit errorOccurred(i18n("This device cannot be trusted: it sent no name"));
        } else if (is(".Error.DeviceChanged")) {
            emit errorOccurred(i18n("This device cannot be trusted: its network address now belongs to another device"));
        } else {
            emit errorOccurred(reportedError(reply.error()));
        }
        emit answerNotApplied(id); });
}

QString CoreBridge::refusalText(const QString &reason)
{
    if (reason == QLatin1String("too_many_files")) {
        return i18n("The offer has too many files. Ask the sender to send fewer files at once");
    }
    if (reason == QLatin1String("not_enough_space")) {
        return i18n("There is not enough free space in the download folder. Free some space or choose another download folder in Preferences");
    }
    if (reason == QLatin1String("destination")) {
        return i18n("The download folder cannot be used. Choose another download folder in Preferences");
    }
    if (reason == QLatin1String("bad_name")) {
        return i18n("A file name in the offer cannot be saved. Ask the sender to rename the file and send it again");
    }
    if (reason == QLatin1String("bad_size") || reason == QLatin1String("duplicate_id")) {
        return i18n("The offer is malformed. Ask the sender to try again");
    }
    if (reason == QLatin1String("unsupported")) {
        return i18n("This kind of offer is not supported. Ask the sender to send files, a text, a link or a Wi-Fi network separately");
    }
    // A code this version does not know.
    return reason.isEmpty() ? QString() : i18n("The offer was refused for an unknown reason. Ask the sender to try again");
}

namespace
{
    namespace RR = RequirementsReport;

    struct RequirementText
    {
        QString text;
        QString hint;
        QString command;
    };

    QString overrideCommand(const QString &option)
    {
        return QStringLiteral("flatpak override --user %1 %2").arg(option, Launcher::flatpakId());
    }

    QString talkCommand(const QString &busName)
    {
        return overrideCommand(QStringLiteral("--system-talk-name=") + busName);
    }

    /// An interface name that is safe to put in a command (the core sends only such names).
    bool isInterfaceName(const QString &name)
    {
        static const QRegularExpression pattern(QStringLiteral("^[A-Za-z0-9_.:-]{1,32}$"));
        return pattern.match(name).hasMatch();
    }

    /// The name of a component (`RequirementsReport::componentOf`).
    QString componentTitle(const QString &key)
    {
        if (key == QLatin1String("bluetooth")) {
            return i18n("Bluetooth (BlueZ)");
        }
        if (key == QLatin1String("networkmanager")) {
            return i18n("NetworkManager");
        }
        if (key == QLatin1String("wifi")) {
            return i18n("Wi-Fi adapter");
        }
        if (key == QLatin1String("dnsmasq")) {
            return i18n("Hotspot addresses (dnsmasq)");
        }
        if (key == QLatin1String("firewall")) {
            return i18n("Firewall (firewalld)");
        }
        if (key == QLatin1String("flatpak")) {
            return i18n("Flatpak permissions");
        }
        // A requirement this version does not know: its id is all there is to show.
        return key;
    }

    /// What a reason code means and what to do about it. Hints name the one thing to fix (a switched-off adapter is
    /// not a missing package); commands are only shown to be copied, never run.
    RequirementText requirementText(const QString &id, const QString &reason, const QString &device, const QString &details)
    {
        const auto isId = [&id](const char *want) { return id == QLatin1String(want); };
        const auto isReason = [&reason](const char *want) { return reason == QLatin1String(want); };

        // Reasons any requirement can have.
        if (isReason("timeout")) {
            return {i18n("The check took too long"), i18n("Refresh to check again; if it keeps happening, the service it asks may be busy or stuck"), {}};
        }
        if (isReason("bus_unreachable")) {
            return {i18n("The system message bus could not be reached"), i18n("The check needs the system D-Bus; refresh to try again"), {}};
        }
        if (isReason("malformed_reply")) {
            return {i18n("The service gave an answer that could not be understood"), i18n("Refresh to try again; if it persists, update the service"), {}};
        }
        if (isReason("query_failed")) {
            return {i18n("The check failed"), i18n("Refresh to try again"), {}};
        }
        if (isReason("skipped")) {
            return {i18n("Not checked, because something it depends on is not ready"), i18n("Fix the items that are blocked or unknown first"), {}};
        }

        if (isId("bluez.service")) {
            if (isReason("not_running")) {
                return {i18n("The Bluetooth service is not running"), i18n("Start the Bluetooth service; if BlueZ is not installed, install it first"), QStringLiteral("sudo systemctl enable --now bluetooth.service")};
            }
            if (isReason("not_running_activatable")) {
                return {i18n("The Bluetooth service is installed but not running"), i18n("It starts when something needs it; to start it now, use the command"), QStringLiteral("sudo systemctl start bluetooth.service")};
            }
            if (isReason("sandbox_denied")) {
                return {i18n("The sandbox hides the Bluetooth service"), i18n("Allow the sandbox to talk to BlueZ, then restart KuickShare"), talkCommand(QStringLiteral("org.bluez"))};
            }
        } else if (isId("bluez.adapter")) {
            if (isReason("no_adapter")) {
                return {i18n("No Bluetooth adapter was found"), i18n("Plug in or enable a Bluetooth adapter; if one is installed, check that its driver is loaded"), {}};
            }
        } else if (isId("bluez.powered")) {
            if (isReason("powered_off")) {
                return {i18n("The Bluetooth adapter is turned off"), i18n("KuickShare turns it on when it needs it; you can also turn Bluetooth on in the system settings"), {}};
            }
            if (isReason("rfkill_blocked")) {
                return {i18n("Blocked by a radio switch"), i18n("Turn Bluetooth on in the system settings"), {}};
            }
        } else if (isId("bluez.le")) {
            if (isReason("no_le_roles")) {
                return {i18n("The Bluetooth adapter does not support Bluetooth Low Energy"), i18n("Use an adapter that supports Bluetooth 4.0 or newer"), {}};
            }
            if (isReason("roles_unreported")) {
                return {i18n("BlueZ does not report what the adapter can do"), i18n("This may still work; a newer BlueZ reports it"), {}};
            }
        } else if (isId("bluez.advertising")) {
            if (isReason("unsupported")) {
                return {i18n("The Bluetooth adapter cannot advertise"), i18n("Receiving by Bluetooth needs an adapter that can advertise; sending is not affected"), {}};
            }
            if (isReason("no_free_slot")) {
                return {i18n("The adapter has no free advertising slot now"), i18n("Another program uses them; close it and refresh"), {}};
            }
        } else if (isId("bluez.scanning")) {
            if (isReason("no_central_role")) {
                return {i18n("The Bluetooth adapter cannot scan for devices"), i18n("Sending needs an adapter that can scan; use another one"), {}};
            }
            if (isReason("filters_unreported")) {
                return {i18n("BlueZ does not report how the adapter can scan"), i18n("This may still work; a newer BlueZ reports it"), {}};
            }
        } else if (isId("bluez.transport")) {
            if (isReason("no_gatt_manager")) {
                return {i18n("BlueZ offers no GATT services"), i18n("Update BlueZ to a version with GATT support"), {}};
            }
        } else if (isId("bluez.l2cap")) {
            if (isReason("sandbox_denied")) {
                return {i18n("The sandbox does not allow Bluetooth sockets"), i18n("Transfers still work over a slower path; allow Bluetooth for the Flatpak to use the faster one"), overrideCommand(QStringLiteral("--allow=bluetooth"))};
            }
            if (isReason("kernel_unreported")) {
                return {i18n("The kernel does not report Bluetooth socket support"), i18n("Transfers still work over a slower path if it is missing"), {}};
            }
        } else if (isId("nm.service")) {
            if (isReason("not_running")) {
                return {i18n("NetworkManager is not running"), i18n("Wi-Fi Direct needs NetworkManager; start it, or install it if this system uses another network tool"), QStringLiteral("sudo systemctl enable --now NetworkManager.service")};
            }
            if (isReason("not_running_activatable")) {
                return {i18n("NetworkManager is installed but not running"), i18n("It starts when something needs it; to start it now, use the command"), QStringLiteral("sudo systemctl start NetworkManager.service")};
            }
            if (isReason("sandbox_denied")) {
                return {i18n("The sandbox hides NetworkManager"), i18n("Allow the sandbox to talk to NetworkManager, then restart KuickShare"), talkCommand(QStringLiteral("org.freedesktop.NetworkManager"))};
            }
        } else if (isId("nm.networking")) {
            if (isReason("disabled")) {
                return {i18n("Networking is turned off in NetworkManager"), i18n("Turn networking on in the network settings"), QStringLiteral("nmcli networking on")};
            }
        } else if (isId("nm.wifi_enabled")) {
            if (isReason("disabled")) {
                return {i18n("Wi-Fi is turned off"), i18n("Turn Wi-Fi on in the system settings"), QStringLiteral("nmcli radio wifi on")};
            }
        } else if (isId("nm.hardware_enabled")) {
            if (isReason("switch_off")) {
                return {i18n("A hardware switch has turned the Wi-Fi radio off"), i18n("Use the Wi-Fi switch or key of this system"), {}};
            }
        } else if (isId("nm.device")) {
            if (isReason("ok_first_of_many")) {
                return {i18n("There are several Wi-Fi adapters; the first one is used"), i18n("If transfers fail, turn off the adapters you do not need"), {}};
            }
            if (isReason("no_wifi_device")) {
                return {i18n("No Wi-Fi adapter was found"), i18n("Plug in a Wi-Fi adapter, or check that the driver of the built-in one is loaded"), {}};
            }
        } else if (isId("nm.managed")) {
            if (isReason("unmanaged")) {
                return {i18n("NetworkManager does not manage the Wi-Fi adapter"), i18n("Let NetworkManager manage it: another network tool or an unmanaged-devices setting may be holding it"), isInterfaceName(device) ? QStringLiteral("nmcli device set %1 managed yes").arg(device) : QString()};
            }
        } else if (isId("nm.firmware")) {
            if (isReason("firmware_missing")) {
                return {i18n("The Wi-Fi adapter needs firmware that is not installed"), i18n("Install the firmware package for the adapter (often linux-firmware), then restart this system"), {}};
            }
        } else if (isId("nm.driver")) {
            if (isReason("plugin_missing")) {
                return {i18n("The NetworkManager plugin for the Wi-Fi adapter is missing"), i18n("Install the NetworkManager Wi-Fi plugin package of your distribution, then restart NetworkManager"), {}};
            }
            if (isReason("unavailable")) {
                return {i18n("NetworkManager reports the Wi-Fi adapter as unavailable"), i18n("Check that its driver loaded and its radio is on"), {}};
            }
        } else if (isId("nm.permissions")) {
            if (isReason("auth_required")) {
                return {i18n("NetworkManager asks for authentication to control the network"), i18n("The hotspot may prompt for a password or be refused; allow network control for your user in the PolicyKit settings"), {}};
            }
            if (isReason("denied")) {
                return {i18n("NetworkManager does not allow this user to control the network"), i18n("Ask the administrator to allow network control and changes to system connections for your user"), {}};
            }
        } else if (isId("wifi.client")) {
            if (isReason("prerequisite_blocked")) {
                return {i18n("Joining Wi-Fi cannot work: something it needs is blocked"), i18n("Fix the blocked items of NetworkManager and the Wi-Fi adapter"), {}};
            }
            if (isReason("prerequisite_uncertain")) {
                return {i18n("It is not known whether joining Wi-Fi works: something it needs could not be checked"), i18n("Refresh when the items above are sorted out"), {}};
            }
            if (isReason("sandbox_no_network")) {
                return {i18n("The sandbox has no network access"), i18n("Allow the network for the Flatpak"), overrideCommand(QStringLiteral("--share=network"))};
            }
        } else if (isId("wifi.ap")) {
            if (isReason("no_ap_mode")) {
                return {i18n("The Wi-Fi adapter cannot create a hotspot"), i18n("Receiving by Wi-Fi needs an adapter with access point mode; Bluetooth still works"), {}};
            }
            if (isReason("no_wpa2")) {
                return {i18n("The Wi-Fi adapter cannot protect a hotspot with WPA2"), i18n("Receiving by Wi-Fi needs WPA2 on the adapter; Bluetooth still works"), {}};
            }
            if (isReason("no_band")) {
                return {i18n("The Wi-Fi adapter reports no 2.4 GHz or 5 GHz band for a hotspot"), i18n("Receiving by Wi-Fi needs one of them; Bluetooth still works"), {}};
            }
            if (isReason("caps_unreported")) {
                return {i18n("The Wi-Fi driver does not report what the adapter can do"), i18n("The hotspot may still work; it could not be checked"), {}};
            }
            if (isReason("share_auth_required")) {
                return {i18n("NetworkManager asks for authentication to share a connection"), i18n("The hotspot may prompt for a password or be refused; allow it in the PolicyKit settings"), {}};
            }
            if (isReason("share_denied")) {
                return {i18n("This user may not share a connection"), i18n("Ask the administrator to allow sharing connections in NetworkManager"), {}};
            }
            if (isReason("sandbox_no_network")) {
                return {i18n("The sandbox has no network access"), i18n("Allow the network for the Flatpak"), overrideCommand(QStringLiteral("--share=network"))};
            }
        } else if (isId("wifi.dhcp")) {
            if (isReason("binary_present")) {
                return {i18n("dnsmasq is installed"), {}, {}};
            }
            if (isReason("worked_this_session")) {
                return {i18n("The hotspot already handed out addresses in this session"), {}, {}};
            }
            if (isReason("not_found")) {
                return {i18n("dnsmasq was not found"), i18n("The hotspot hands out addresses with dnsmasq; install the dnsmasq or dnsmasq-base package"), {}};
            }
            if (isReason("sandbox_unobservable")) {
                return {i18n("Checked when the first hotspot starts"), i18n("The sandbox cannot look for dnsmasq on this system"), {}};
            }
            if (isReason("shared_start_failed")) {
                return {i18n("The hotspot could not start its address service"), i18n("Install the dnsmasq or dnsmasq-base package"), {}};
            }
        } else if (isId("firewall.integration")) {
            if (isReason("not_running")) {
                return {i18n("The firewall service (firewalld) is not running"), i18n("KuickShare cannot open the hotspot port by itself; it asks you before the hotspot uses an open zone"), {}};
            }
            if (isReason("sandbox_denied")) {
                return {i18n("The sandbox hides the firewall service"), i18n("Allow the sandbox to talk to firewalld, then restart KuickShare"), talkCommand(QStringLiteral("org.fedoraproject.FirewallD1"))};
            }
            if (isReason("zone_missing")) {
                return {i18n("The firewall has no zone for the hotspot (nm-shared)"), i18n("The hotspot may be blocked or open; add the zone or check its rules"), {}};
            }
            if (isReason("permission_auth")) {
                return {i18n("Changing the firewall asks for authentication"), i18n("Opening the hotspot port may prompt for a password or be refused"), {}};
            }
            if (isReason("permission_denied")) {
                return {i18n("This user may not change the firewall"), i18n("The hotspot port cannot be opened; ask the administrator to allow it"), {}};
            }
            if (isReason("permission_unverifiable")) {
                return {i18n("It cannot be checked whether this user may change the firewall"), i18n("polkit could not be asked without a prompt; the hotspot is tried anyway"), {}};
            }
            if (isReason("denied_this_session")) {
                return {i18n("The firewall refused the hotspot in this session"), i18n("Allow the hotspot in the firewall, or let it use an open zone when asked"), {}};
            }
            if (isReason("consent_given")) {
                return {i18n("You allowed the hotspot to use an open firewall zone in this session"), i18n("Turning the setting off takes this back"), {}};
            }
        } else if (isId("sandbox.permissions")) {
            if (isReason("missing")) {
                const QStringList options = RR::overrideOptions(details);
                return {i18n("The Flatpak lacks permissions it needs"), i18n("Allow them, then restart KuickShare"), options.isEmpty() ? QString() : overrideCommand(options.join(QLatin1Char(' ')))};
            }
            if (isReason("filesystem_host")) {
                return {i18n("The Flatpak can see the whole file system"), i18n("It does not need to; take that permission away"), overrideCommand(QStringLiteral("--nofilesystem=host"))};
            }
        }
        // A code this version does not know.
        return {i18n("No more information is available"), {}, {}};
    }

    QString statusText(RR::Status status)
    {
        switch (status) {
        case RR::Status::Ready:
            return i18nc("@info:status requirement check", "Ready");
        case RR::Status::Warning:
            return i18nc("@info:status requirement check", "Warning");
        case RR::Status::Blocked:
            return i18nc("@info:status requirement check", "Blocked");
        case RR::Status::Checking:
            return i18nc("@info:status requirement check", "Checking");
        case RR::Status::Unknown:
            break;
        }
        return i18nc("@info:status requirement check", "Unknown");
    }

    QString statusIcon(RR::Status status)
    {
        switch (status) {
        case RR::Status::Ready:
            return QStringLiteral("dialog-ok");
        case RR::Status::Warning:
            return QStringLiteral("dialog-warning");
        case RR::Status::Blocked:
            return QStringLiteral("dialog-error");
        case RR::Status::Checking:
            return QStringLiteral("view-refresh");
        case RR::Status::Unknown:
            break;
        }
        return QStringLiteral("dialog-question");
    }

    QString capabilityLabel(RR::Capability capability)
    {
        switch (capability) {
        case RR::Capability::Available:
            return i18nc("@info:status capability", "Available");
        case RR::Capability::Degraded:
            return i18nc("@info:status capability", "Limited");
        case RR::Capability::Unavailable:
            return i18nc("@info:status capability", "Unavailable");
        case RR::Capability::Unknown:
            break;
        }
        return i18nc("@info:status capability", "Unknown");
    }

    QString capabilityIcon(RR::Capability capability)
    {
        switch (capability) {
        case RR::Capability::Available:
            return QStringLiteral("dialog-ok");
        case RR::Capability::Degraded:
            return QStringLiteral("dialog-warning");
        case RR::Capability::Unavailable:
            return QStringLiteral("dialog-error");
        case RR::Capability::Unknown:
            break;
        }
        return QStringLiteral("dialog-question");
    }

    QVariantMap capabilityMap(RR::Capability capability)
    {
        return {{QStringLiteral("status"), RR::capabilityCode(capability)},
                {QStringLiteral("label"), capabilityLabel(capability)},
                {QStringLiteral("iconName"), capabilityIcon(capability)}};
    }

    /// One component with what needs attention in it, each text once: rows that fail the same way say it once.
    QVariantMap componentMap(const RR::Component &component)
    {
        QVariantList problems;
        QStringList seen;
        for (const RR::Row &row : component.rows) {
            const RequirementText text = requirementText(row.id, row.reasonCode, row.device, row.details);
            if (seen.contains(text.text)) {
                continue;
            }
            seen << text.text;
            problems << QVariantMap{{QStringLiteral("text"), text.text}, {QStringLiteral("hint"), text.hint}, {QStringLiteral("command"), text.command}};
        }
        return {{QStringLiteral("key"), component.key},
                {QStringLiteral("title"), componentTitle(component.key)},
                {QStringLiteral("status"), RR::statusCode(component.status)},
                // Only what was not looked at, which no capability depends on: not shown as a doubt, its note says it.
                {QStringLiteral("statusText"), component.informational ? QString() : statusText(component.status)},
                {QStringLiteral("iconName"), component.informational ? QStringLiteral("dialog-information") : statusIcon(component.status)},
                {QStringLiteral("problems"), problems}};
    }
}

void CoreBridge::requestWifiRequirements(bool force)
{
    if (!m_connected) {
        markRequirementsStale(QStringLiteral("unavailable"));
        return;
    }
    if (m_wifiRequirementsBusy && !force) {
        return; // the check on its way answers this one too
    }
    // Only the reply of the newest request, from the core that was there when it was sent, is used.
    const RR::RequestTracker::Ticket ticket = m_requirementsTracker.begin();
    setRequirementsBusy(true);
    auto msg = methodCall(iface, QStringLiteral("WifiRequirements"));
    msg << force;
    auto *watcher = new QDBusPendingCallWatcher(QDBusConnection::sessionBus().asyncCall(msg), this);
    connect(watcher, &QDBusPendingCallWatcher::finished, this, [this, ticket](QDBusPendingCallWatcher *w) {
        w->deleteLater();
        if (!m_requirementsTracker.sameEpoch(ticket)) {
            return; // the core restarted since: this reply is from before
        }
        const bool latest = m_requirementsTracker.isCurrent(ticket);
        if (latest) {
            setRequirementsBusy(false);
        }
        const QDBusPendingReply<QString> reply = *w;
        if (reply.isError()) {
            qWarning() << "WifiRequirements failed:" << reply.error().name();
            if (latest) {
                markRequirementsStale(unreachable(reply.error()) ? QStringLiteral("unavailable") : QStringLiteral("schema"));
            }
            return;
        }
        const RR::Parsed report = RR::parse(reply.value().toUtf8());
        if (!report.ok()) {
            qWarning() << "WifiRequirements: the reply could not be read";
            if (latest) {
                markRequirementsStale(QStringLiteral("schema"));
            }
            return;
        }
        if (m_requirementsTracker.accept(ticket)) {
            adoptRequirements(report);
        } });
}

void CoreBridge::onWifiRequirementsSignal(const QString &json)
{
    const RequirementsReport::Parsed report = RequirementsReport::parse(json.toUtf8());
    if (!report.ok()) {
        qWarning() << "WifiRequirementsChanged: the report could not be read";
        markRequirementsStale(QStringLiteral("schema"));
        return;
    }
    // cppcheck-suppress knownConditionTrueFalse ; acceptSignal() always returns true today; the call site does not depend on that
    if (m_requirementsTracker.acceptSignal()) {
        adoptRequirements(report);
    }
}

void CoreBridge::adoptRequirements(const RequirementsReport::Parsed &report)
{
    m_requirementsReport = report;
    m_requirementsHasReport = true;
    m_requirementsError.clear();
    const qint64 left = RR::staleInMs(report.generatedAtMs, report.ttlMs, QDateTime::currentMSecsSinceEpoch());
    m_requirementsStale = left <= 0;
    if (m_requirementsStale) {
        m_requirementsStaleTimer.stop();
    } else {
        m_requirementsStaleTimer.start(static_cast<int>(left));
    }
    rebuildRequirementsMap();
}

void CoreBridge::markRequirementsStale(const QString &error)
{
    m_requirementsStaleTimer.stop();
    m_requirementsStale = true;
    m_requirementsError = error;
    rebuildRequirementsMap();
}

void CoreBridge::setRequirementsBusy(bool busy)
{
    if (busy != m_wifiRequirementsBusy) {
        m_wifiRequirementsBusy = busy;
        emit wifiRequirementsBusyChanged();
    }
}

void CoreBridge::rebuildRequirementsMap()
{
    const RR::Parsed &report = m_requirementsReport;
    const bool valid = m_requirementsHasReport;
    QVariantMap map;
    map.insert(QStringLiteral("valid"), valid);
    map.insert(QStringLiteral("stale"), valid && m_requirementsStale);
    map.insert(QStringLiteral("error"), m_requirementsError);
    map.insert(QStringLiteral("generatedAtMs"), valid ? report.generatedAtMs : qint64(0));
    map.insert(QStringLiteral("ttlMs"), valid ? report.ttlMs : qint64(0));
    map.insert(QStringLiteral("packaging"), valid ? report.packaging : QString());
    map.insert(QStringLiteral("coreVersion"), valid ? report.coreVersion : QString());
    QVariantMap capabilities;
    capabilities.insert(QStringLiteral("sending"), capabilityMap(valid ? report.sending : RR::Capability::Unknown));
    capabilities.insert(QStringLiteral("receiving"), capabilityMap(valid ? report.receiving : RR::Capability::Unknown));
    capabilities.insert(QStringLiteral("joinNetwork"), capabilityMap(valid ? report.joinNetwork : RR::Capability::Unknown));
    map.insert(QStringLiteral("capabilities"), capabilities);
    QVariantList components;
    if (valid) {
        for (const RR::Component &component : RR::components(report.rows)) {
            components << componentMap(component);
        }
    }
    map.insert(QStringLiteral("components"), components);
    if (map != m_wifiRequirements) {
        m_wifiRequirements = map;
        emit wifiRequirementsChanged();
    }
}

void CoreBridge::copyWifiRequirementsReport()
{
    copyToClipboard(RR::formatReport(m_requirementsHasReport ? m_requirementsReport : RR::Parsed(), QStringLiteral(KUICKSHARE_VERSION), m_requirementsStale));
}

void CoreBridge::acknowledgeTrustedDevicesReset()
{
    if (!m_trustedDevicesReset) {
        return;
    }
    m_trustedDevicesReset = false;
    emit trustedDevicesResetChanged();
    // A failure reads the property again, which brings the notice back.
    callAsync(methodCall(iface, QStringLiteral("AcknowledgeTrustedDevicesReset")));
}

void CoreBridge::forgetAllowed(const QString &name, const QString &mac)
{
    auto msg = methodCall(iface, QStringLiteral("ForgetAllowed"));
    msg.setArguments({name, mac});
    callAsync(msg, [this] { loadAllowedDevices(); });
}

void CoreBridge::setHistoryEnabled(bool enabled)
{
    if (enabled == m_historyEnabled) {
        return;
    }
    m_historyEnabled = enabled;
    emit historyEnabledChanged();
    setRemoteProperty(QStringLiteral("HistoryEnabled"), enabled);
}

void CoreBridge::setHideHistoryFilters(bool hide)
{
    if (hide == m_hideHistoryFilters) {
        return;
    }
    m_hideHistoryFilters = hide;
    emit hideHistoryFiltersChanged();
    setRemoteProperty(QStringLiteral("HideHistoryFilters"), hide);
}

void CoreBridge::setTrayIcon(bool show)
{
    if (show == m_trayIcon) {
        return;
    }
    m_trayIcon = show;
    emit trayIconChanged();
    setRemoteProperty(QStringLiteral("TrayIcon"), show);
}

void CoreBridge::setTrustedDevicesEnabled(bool enabled)
{
    if (enabled == m_trustedDevicesEnabled) {
        return;
    }
    m_trustedDevicesEnabled = enabled;
    emit trustedDevicesEnabledChanged();
    setRemoteProperty(QStringLiteral("TrustedDevicesEnabled"), enabled);
}

void CoreBridge::setWifiUpgrade(bool enabled)
{
    // Not optimistic: `m_wifiUpgrade` only takes what the core reports, so a refusal leaves the setting as it was.
    requestWifiUpgrade(enabled, false);
}

void CoreBridge::setWifiAutoJoin(bool enabled)
{
    if (enabled == m_wifiAutoJoin) {
        return;
    }
    m_wifiAutoJoin = enabled;
    emit wifiAutoJoinChanged();
    setRemoteProperty(QStringLiteral("WifiAutoJoin"), enabled);
}

void CoreBridge::requestWifiUpgrade(bool enabled, bool allowInsecure)
{
    auto msg = methodCall(iface, QStringLiteral("RequestWifiUpgrade"));
    msg << enabled << allowInsecure;
    auto *watcher = new QDBusPendingCallWatcher(QDBusConnection::sessionBus().asyncCall(msg), this);
    connect(watcher, &QDBusPendingCallWatcher::finished, this, [this](QDBusPendingCallWatcher *w) {
        w->deleteLater();
        const QDBusPendingReply<> reply = *w;
        if (!reply.isError()) {
            refreshProperties();
            loadWifiRequirements();
            return;
        }
        const QDBusError error = reply.error();
        QString reason = QStringLiteral("failed");
        if (error.name().endsWith(QLatin1String(".Error.RequirementsBlocked"))) {
            reason = QStringLiteral("requirements_blocked");
        } else if (unreachable(error)) {
            reason = QStringLiteral("service_unavailable");
        }
        if (reason == QLatin1String("failed")) {
            emit errorOccurred(reportedError(error));
        }
        // The switch shows the value of the core again, whatever the user did to it.
        emit wifiUpgradeChanged();
        if (reason != QLatin1String("service_unavailable")) {
            refreshProperties();
        }
        if (reason == QLatin1String("requirements_blocked")) {
            loadWifiRequirements(); // the switch is disabled and the requirements show what blocked it
        } });
}

void CoreBridge::enableWifiUpgrade()
{
    auto *watcher = new QDBusPendingCallWatcher(QDBusConnection::sessionBus().asyncCall(methodCall(iface, QStringLiteral("FirewallManaged"))), this);
    connect(watcher, &QDBusPendingCallWatcher::finished, this, [this](QDBusPendingCallWatcher *w) {
        w->deleteLater();
        const QDBusPendingReply<bool> reply = *w;
        // A core that cannot answer is not a reason to refuse the setting.
        if (reply.isError() || reply.value()) {
            requestWifiUpgrade(true, false);
        } else {
            emit firewallWarning();
        } });
}

void CoreBridge::setDolphinIntegration(bool enabled)
{
    if (enabled == m_dolphinIntegration) {
        return;
    }
    if (!DolphinMenu::setEnabled(enabled)) {
        emit errorOccurred(i18n("Could not update Dolphin’s context menu. Check the permissions of your home folder and try again"));
        return;
    }
    m_dolphinIntegration = enabled;
    emit dolphinIntegrationChanged();
    setRemoteProperty(QStringLiteral("DolphinIntegration"), enabled);
}

bool CoreBridge::appImage()
{
    return Launcher::inAppImage();
}

bool CoreBridge::menuEntry()
{
    return Integration::menuEntryExists();
}

void CoreBridge::setMenuEntry(bool enabled)
{
    if (enabled == menuEntry()) {
        return;
    }
    if (!(enabled ? Integration::installMenuEntry() : Integration::removeMenuEntry())) {
        emit errorOccurred(i18n("Could not update the application menu. Check the permissions of your home folder and try again"));
    } else {
        Integration::markAsked();
    }
    emit menuEntryChanged();
}

void CoreBridge::integrateAppImage()
{
    if (!Integration::installMenuEntry() || !DolphinMenu::setEnabled(true)) {
        // Not remembered: it is asked again at the next start.
        emit errorOccurred(i18n("Could not add KuickShare to the menus. Check the permissions of your home folder and try again"));
        return;
    }
    Integration::markAsked();
    emit menuEntryChanged();
    // The Dolphin entry now exists whatever the setting was, so the setting must say on.
    m_dolphinIntegration = true;
    emit dolphinIntegrationChanged();
    setRemoteProperty(QStringLiteral("DolphinIntegration"), true);
}

void CoreBridge::declineIntegration()
{
    Integration::markAsked();
    setDolphinIntegration(false);
}

void CoreBridge::setHistoryKeepDays(int days)
{
    if (days == m_historyKeepDays) {
        return;
    }
    m_historyKeepDays = days;
    emit historyKeepDaysChanged();
    setRemoteProperty(QStringLiteral("HistoryKeepDays"), QVariant::fromValue(quint32(days)));
}

void CoreBridge::removeTransfer(int row)
{
    if (row < 0 || row >= m_transfers.rowCount()) {
        return;
    }
    const qulonglong uid = m_transfers.data(m_transfers.index(row), TransferModel::HistoryUidRole).toULongLong();
    if (uid == 0) {
        m_transfers.remove(row); // a live row: nothing saved yet
        return;
    }
    removeSavedTransfer(uid);
}

void CoreBridge::removeSavedTransfer(quint64 uid)
{
    auto msg = methodCall(iface, QStringLiteral("RemoveHistory"));
    msg << QVariant::fromValue(uid);
    callAsync(msg, [this, uid] { m_transfers.removeHistory(uid); });
}

void CoreBridge::clearHistory()
{
    callAsync(methodCall(iface, QStringLiteral("ClearHistory")), [this] {
        m_transfers.clearFinished();
        loadHistorySize();
    });
}

void CoreBridge::pairWith(const QString &deviceId)
{
    auto msg = methodCall(iface, QStringLiteral("PairWith"));
    msg << deviceId;
    callAsync(msg, {}, [this] { emit pairingFinished(false, QString(), i18n("The sharing service did not accept the request")); });
}

void CoreBridge::confirmPairing(bool accept)
{
    auto msg = methodCall(iface, QStringLiteral("ConfirmPairing"));
    msg << accept;
    callAsync(msg, {}, [this] { emit pairingFinished(false, QString(), i18n("The sharing service did not accept the request")); });
}

void CoreBridge::loadHistorySize()
{
    auto *watcher = new QDBusPendingCallWatcher(QDBusConnection::sessionBus().asyncCall(methodCall(iface, QStringLiteral("HistorySize"))), this);
    connect(watcher, &QDBusPendingCallWatcher::finished, this, [this](QDBusPendingCallWatcher *w) {
        w->deleteLater();
        const QDBusPendingReply<qulonglong> reply = *w;
        if (!reply.isError() && reply.value() != m_historyBytes) {
            m_historyBytes = reply.value();
            emit historyBytesChanged();
        }
    });
}

void CoreBridge::openDownloadFolder() const
{
    const QString dir = m_downloadDir.isEmpty() ? QStandardPaths::writableLocation(QStandardPaths::DownloadLocation) : m_downloadDir;
    QDesktopServices::openUrl(QUrl::fromLocalFile(dir));
}

void CoreBridge::copyToClipboard(const QString &text) const
{
    QGuiApplication::clipboard()->setText(text);

    // A tray-only app on Wayland never maps a window, so Qt cannot claim the
    // selection: the write above is silently dropped by the compositor (the
    // Copy action of a notification copies nothing when only the tray is open).
    // Klipper sits in every Plasma session and can place the text itself; when
    // it is not there (other desktops) the call fails quietly and the Qt route
    // above stays the only one.
    if (QGuiApplication::platformName() == QLatin1String("wayland")) {
        QDBusMessage call = QDBusMessage::createMethodCall(QStringLiteral("org.kde.klipper"),
                                                           QStringLiteral("/klipper"),
                                                           QStringLiteral("org.kde.klipper.klipper"),
                                                           QStringLiteral("setClipboardContents"));
        call.setArguments({text});
        QDBusConnection::sessionBus().asyncCall(call, 1000);
    }
}

void CoreBridge::openLink(const QString &url) const
{
    QDesktopServices::openUrl(QUrl(url.trimmed()));
}

bool CoreBridge::fileExists(const QString &path) const
{
    const QString dir = m_downloadDir.isEmpty() ? QStandardPaths::writableLocation(QStandardPaths::DownloadLocation) : m_downloadDir;
    return isOpenableReceivedFile(path, dir);
}

void CoreBridge::openFile(const QString &path) const
{
    if (fileExists(path)) {
        QDesktopServices::openUrl(QUrl::fromLocalFile(path));
    }
}

void CoreBridge::joinNetwork(const QString &transferId, const QString &ssid)
{
    auto msg = methodCall(iface, QStringLiteral("JoinNetwork"));
    msg << transferId;
    callAsync(msg, [this, ssid] { emit networkJoined(ssid); });
}

void CoreBridge::trustNetwork(const QString &uuid, bool trusted)
{
    const QString network = m_lanReceive.value(QStringLiteral("uuid")).toString() == uuid ? m_lanReceive.value(QStringLiteral("network")).toString() : QString();
    auto msg = methodCall(iface, QStringLiteral("TrustNetwork"));
    msg << uuid << trusted;
    if (++m_trustNetworkCalls == 1) {
        emit trustNetworkBusyChanged();
    }
    auto *watcher = new QDBusPendingCallWatcher(QDBusConnection::sessionBus().asyncCall(msg, trustNetworkTimeoutMs), this);
    connect(watcher, &QDBusPendingCallWatcher::finished, this, [this, network](QDBusPendingCallWatcher *w) {
        w->deleteLater();
        if (--m_trustNetworkCalls == 0) {
            emit trustNetworkBusyChanged();
        }
        const QDBusPendingReply<> reply = *w;
        if (reply.isError()) {
            emit errorOccurred(trustNetworkError(reply.error(), network));
        }
        // `LanReceive`, and `StaticPort` once a random port was fixed.
        refreshProperties(); });
}

void CoreBridge::setVisible(bool visible)
{
    if (visible == m_visible) {
        return;
    }
    m_visible = visible;
    emit visibleChanged();
    setRemoteProperty(QStringLiteral("Visible"), visible);
}

void CoreBridge::makeVisibleFor(int seconds)
{
    auto msg = methodCall(iface, QStringLiteral("MakeVisibleFor"));
    msg << static_cast<quint32>(qMax(0, seconds));
    callAsync(msg);
}

void CoreBridge::onPropertiesChanged(const QString &interface, const QVariantMap &changed, const QStringList &)
{
    if (interface != iface) {
        return;
    }
    if (changed.contains(QStringLiteral("VisibleUntil"))) {
        const qint64 until = changed.value(QStringLiteral("VisibleUntil")).toLongLong();
        if (until != m_visibleUntil) {
            m_visibleUntil = until;
            emit visibleUntilChanged();
        }
    }
    if (changed.contains(QStringLiteral("LanReceive"))) {
        setLanReceive(lanReceiveMap(changed.value(QStringLiteral("LanReceive"))));
    }
}

void CoreBridge::setDeviceName(const QString &name)
{
    if (name.trimmed() != m_deviceName) {
        setRemoteProperty(QStringLiteral("DeviceName"), name);
    }
}

void CoreBridge::setDownloadDir(const QString &dir)
{
    // In a Flatpak a folder the sandbox does not share would accept the files and lose them.
    if (!dir.isEmpty() && Launcher::inFlatpak() && !Launcher::isSharedWithHost(dir)) {
        emit errorOccurred(i18n("The Flatpak has no access to %1. Allow it with: flatpak override --user --filesystem=\"%1\" %2", dir, Launcher::flatpakId()));
        return;
    }
    if (dir != m_downloadDir) {
        setRemoteProperty(QStringLiteral("DownloadDir"), dir);
    }
}

void CoreBridge::setStaticPort(int port)
{
    if (port != m_staticPort) {
        setRemoteProperty(QStringLiteral("StaticPort"), QVariant::fromValue(static_cast<quint32>(port)));
    }
}

void CoreBridge::setHideWhenDnd(bool hide)
{
    if (hide == m_hideWhenDnd) {
        return;
    }
    m_hideWhenDnd = hide;
    emit hideWhenDndChanged();
    setRemoteProperty(QStringLiteral("HideWhenDnd"), hide);
}

void CoreBridge::setWindowOpen(bool open, bool sync)
{
    // A sync call writes also when the value is unchanged: the async write of the same value
    // (from the window's visibility handler) may not have left before the process ends.
    if (open == m_windowOpen && !sync) {
        return;
    }
    m_windowOpen = open;
    if (!m_connected) {
        // A fresh core gets the current state when it connects (see onServiceRegistered).
        return;
    }
    if (sync) {
        // At the end of main the event loop is over: an async call never reaches the bus.
        QDBusMessage message = methodCall(propsIface, QStringLiteral("Set"));
        message << iface << QStringLiteral("WindowOpen") << QVariant::fromValue(QDBusVariant(m_windowOpen));
        const QDBusReply<void> reply = QDBusConnection::sessionBus().call(message, QDBus::Block, 2000);
        if (!reply.isValid()) {
            qWarning() << "the core did not take WindowOpen:" << reply.error().message();
        }
        return;
    }
    setRemoteProperty(QStringLiteral("WindowOpen"), m_windowOpen);
}

void CoreBridge::setAutostart(bool enabled)
{
    if (m_portalAutostart) {
        m_portalAutostart->request(enabled, autostartReason());
        return;
    }
    if (enabled == m_autostart) {
        return;
    }
    if (!Autostart::setEnabled(enabled)) {
        emit errorOccurred(i18n("Could not update the autostart entry. Check the permissions of your home folder and try again"));
    }
    m_autostart = Autostart::isEnabled();
    emit autostartChanged();
}

void CoreBridge::startDiscovery()
{
    m_discoveryStopTimer.stop();
    if (!m_discoveryRunning) {
        m_devices.clear();
    }
    // Called again while the discovery runs, it makes the core search again (the devices stay
    // listed; the stale ones are dropped as they stop answering).
    m_discoveryRunning = true;
    callAsync(methodCall(iface, QStringLiteral("StartDiscovery")), {}, [this] { m_discoveryRunning = false; });
}

void CoreBridge::scanBluetooth()
{
    call(QStringLiteral("ScanBluetooth"), {});
}

void CoreBridge::stopDiscovery()
{
    m_discoveryStopTimer.start();
}

void CoreBridge::stopDiscoveryNow()
{
    m_discoveryRunning = false;
    m_devices.clear();
    call(QStringLiteral("StopDiscovery"), {});
}

void CoreBridge::sendFiles(const QString &deviceId, const QStringList &paths)
{
    m_outgoingFileCounts.insert(deviceId, paths.size());
    emit sendRequested(deviceId, m_devices.nameOf(deviceId), paths.size());
    startSend(deviceId,
              {{QStringLiteral("files"), paths.join(QLatin1Char('\n'))}},
              QStringLiteral("SendFiles"),
              {deviceId, paths},
              true);
}

void CoreBridge::startSend(const QString &deviceId, QVariantMap row, const QString &method, const QVariantList &args, bool hasJob)
{
    // Show the row now: finding the device and connecting can take several seconds before the
    // core reports anything. The first TransferUpdated for this id takes it over.
    row.insert(QStringLiteral("device"), m_devices.nameOf(deviceId));
    const quint64 number = m_transfers.beginPending(deviceId, row);
    auto msg = methodCall(iface, method);
    msg.setArguments(args);
    callAsync(msg, {}, [this, deviceId, number, hasJob] {
        m_transfers.failPending(deviceId, number);
        if (hasJob) {
            emit sendRefused(deviceId);
        }
    });
    // The core's own watchdog (40 s over the LAN and over Bluetooth) starts only after the route is chosen (a few seconds, see `choose_route` in app.rs), so it still fires first: this only keeps a row from staying at "Connecting…" for good.
    QTimer::singleShot(pendingSendTimeoutMs, this, [this, deviceId, number] {
        if (m_transfers.failPending(deviceId, number)) {
            emit transferChanged(deviceId);
        }
    });
}

void CoreBridge::sendText(const QString &deviceId, const QString &text, bool isUrl)
{
    const QString kind = isUrl ? QStringLiteral("url") : QStringLiteral("text");
    startSend(deviceId,
              {{QStringLiteral("text"), text}, {QStringLiteral("payload_kind"), kind}},
              QStringLiteral("SendText"),
              {deviceId, text, kind},
              false);
}

QVariantMap CoreBridge::fileDetails(const QString &path) const
{
    const QFileInfo info(path);
    return {
        {QStringLiteral("path"), path},
        {QStringLiteral("name"), info.fileName()},
        {QStringLiteral("bytes"), info.size()},
        {QStringLiteral("size"), formatSize(info.size())},
        {QStringLiteral("icon"), QMimeDatabase().mimeTypeForFile(info).iconName()},
    };
}

QString CoreBridge::clipboardText(int maxChars) const
{
    return QGuiApplication::clipboard()->text().left(maxChars);
}

QString CoreBridge::iconForName(const QString &name) const
{
    return QMimeDatabase().mimeTypeForFile(name, QMimeDatabase::MatchExtension).iconName();
}

QString CoreBridge::formatSize(qlonglong bytes) const
{
    return QLocale().formattedDataSize(bytes);
}

QStringList CoreBridge::expandPaths(const QStringList &paths, QStringList *problems)
{
    const SendExpansion expansion = expandForSend(paths);
    QStringList messages;
    for (const QString &folder : expansion.tooMany) {
        messages << i18n("The folder %1 has more than %2 files", QFileInfo(folder).fileName(), maxFolderFiles);
    }
    for (const QString &folder : expansion.empty) {
        messages << i18n("The folder %1 has no files to send", QFileInfo(folder).fileName());
    }
    if (problems) {
        *problems = messages;
    } else {
        for (const QString &message : messages) {
            emit errorOccurred(message);
        }
    }
    return expansion.files;
}

QStringList CoreBridge::filesFromUrls(const QList<QUrl> &urls)
{
    QStringList paths;
    bool skipped = false;
    for (const QUrl &url : urls) {
        const QString path = url.toLocalFile();
        const QFileInfo info(path);
        if (path.isEmpty() || !(info.isFile() || info.isDir())) {
            skipped = true;
        } else {
            paths << path;
        }
    }
    if (skipped) {
        emit errorOccurred(i18n("Only local files and folders can be shared"));
    }
    return expandPaths(paths);
}

void CoreBridge::cancel(const QString &id)
{
    if (m_transfers.cancelPending(id)) {
        emit transferChanged(id);
    }
    call(QStringLiteral("Cancel"), {id});
}

void CoreBridge::onTransferUpdated(const QString &id, const QVariantMap &received)
{
    QVariantMap info = received;
    for (const QString &key : {QStringLiteral("device"), QStringLiteral("files")}) {
        if (info.contains(key)) {
            info[key] = plain(info.value(key).toString());
        }
    }
    m_transfers.update(id, info);
    emit transferChanged(id);
    // A finished transfer was added to the saved history: its size may have crossed the warning level.
    if (TransferModel::isFinal(info.value(QStringLiteral("state")).toString())) {
        loadHistorySize();
    }
}

void CoreBridge::onDeviceFound(const QString &id, const QVariantMap &info)
{
    const QString medium = info.value(QStringLiteral("medium"), QStringLiteral("lan")).toString();
    const QString address = medium == QLatin1String("ble")
                                ? QString()
                                : QStringLiteral("%1:%2").arg(info.value(QStringLiteral("ip")).toString(), info.value(QStringLiteral("port")).toString());
    m_devices.upsert(id,
                     plain(info.value(QStringLiteral("name")).toString()),
                     info.value(QStringLiteral("device_type")).toString(),
                     address,
                     info.value(QStringLiteral("trust")).toString(),
                     medium,
                     info.value(QStringLiteral("pairing")).toBool());
}

void CoreBridge::onDeviceLost(const QString &id)
{
    m_devices.remove(id);
}
