#include "portalautostart.h"

#include <QDBusConnection>
#include <QDBusError>
#include <QDBusMessage>
#include <QDBusObjectPath>
#include <QDBusPendingCall>
#include <QDBusPendingCallWatcher>
#include <QDBusPendingReply>
#include <QDBusServiceWatcher>
#include <QDir>
#include <QFile>
#include <QFileInfo>
#include <QRandomGenerator>
#include <QSaveFile>
#include <QStandardPaths>
#include <QtLogging>

#include <optional>

namespace
{
    const QString portalService = QStringLiteral("org.freedesktop.portal.Desktop");
    const QString requestInterface = QStringLiteral("org.freedesktop.portal.Request");

    QString statePath()
    {
        return QStandardPaths::writableLocation(QStandardPaths::GenericConfigLocation) + QStringLiteral("/kuickshare/autostart");
    }

    enum class State
    {
        Unknown,
        On,
        Off
    };

    State readState()
    {
        QFile file(statePath());
        if (!file.open(QIODevice::ReadOnly | QIODevice::Text)) {
            return State::Unknown;
        }
        const QByteArray value = file.readAll().trimmed();
        return value == "on" ? State::On : value == "off" ? State::Off
                                                          : State::Unknown;
    }

    bool writeState(bool on)
    {
        const QString path = statePath();
        if (!QDir().mkpath(QFileInfo(path).absolutePath())) {
            return false;
        }
        QSaveFile file(path);
        if (!file.open(QIODevice::WriteOnly | QIODevice::Text)) {
            return false;
        }
        file.write(on ? "on\n" : "off\n");
        return file.commit();
    }

    // The answers that mean no Background portal is there to ask. Any other error is the portal's own refusal.
    bool portalAbsent(const QDBusError &error)
    {
        switch (error.type()) {
        case QDBusError::ServiceUnknown:
        case QDBusError::UnknownObject:
        case QDBusError::UnknownInterface:
        case QDBusError::UnknownMethod:
        case QDBusError::NoReply:
        case QDBusError::Timeout:
        case QDBusError::TimedOut:
        case QDBusError::NoServer:
        case QDBusError::Disconnected:
            return true;
        default:
            return false;
        }
    }
}

PortalAutostart::~PortalAutostart()
{
    unsubscribe();
}

bool PortalAutostart::isEnabled()
{
    return readState() == State::On;
}

void PortalAutostart::adoptLoginStart()
{
    if (readState() == State::Unknown) {
        writeState(true);
    }
}

void PortalAutostart::request(bool enabled, const QString &reason)
{
    m_wanted = enabled;
    m_reason = reason;
    if (!m_busy) {
        send();
    }
}

void PortalAutostart::send()
{
    m_busy = true;
    m_sent = m_wanted;
    auto bus = QDBusConnection::sessionBus();
    if (!m_watcher) {
        m_watcher = new QDBusServiceWatcher(portalService, bus, QDBusServiceWatcher::WatchForUnregistration, this);
        connect(m_watcher, &QDBusServiceWatcher::serviceUnregistered, this, [this] {
            if (m_busy) {
                finish(Failure::Unavailable);
            }
        });
    }

    const QString token = QStringLiteral("kuickshare") + QString::number(QRandomGenerator::system()->generate64(), 16);
    // The Response can arrive before the reply that names its path, so the subscription is made on the path the portal derives from the caller's unique name.
    const QString sender = bus.baseService().mid(1).replace(QLatin1Char('.'), QLatin1Char('_'));
    m_handle = QStringLiteral("/org/freedesktop/portal/desktop/request/%1/%2").arg(sender, token);
    if (!subscribe()) {
        finish(Failure::Failed);
        return;
    }

    const QVariantMap options{
        {QStringLiteral("handle_token"), token},
        {QStringLiteral("reason"), m_reason},
        {QStringLiteral("autostart"), m_sent},
        // The first word must equal the `command:` of the Flatpak manifest.
        {QStringLiteral("commandline"), QStringList{QStringLiteral("kuickshare"), QStringLiteral("--background")}},
    };
    QDBusMessage message = QDBusMessage::createMethodCall(portalService, QStringLiteral("/org/freedesktop/portal/desktop"),
                                                          QStringLiteral("org.freedesktop.portal.Background"), QStringLiteral("RequestBackground"));
    message << QString() << options;
    m_call = new QDBusPendingCallWatcher(bus.asyncCall(message), this);
    connect(m_call, &QDBusPendingCallWatcher::finished, this, [this](QDBusPendingCallWatcher *watcher) {
        if (watcher != m_call) {
            return; // the request ended on an early Response
        }
        const QDBusPendingReply<QDBusObjectPath> reply = *watcher;
        watcher->deleteLater();
        m_call = nullptr;
        if (reply.isError()) {
            if (!portalAbsent(reply.error())) {
                qWarning() << "the Background portal refused the request:" << reply.error().name() << reply.error().message();
            }
            finish(portalAbsent(reply.error()) ? Failure::Unavailable : Failure::Failed);
            return;
        }
        const QString handle = reply.value().path();
        if (handle != m_handle) {
            unsubscribe();
            m_handle = handle;
            if (!subscribe()) {
                finish(Failure::Failed);
            }
        }
    });
}

void PortalAutostart::onResponse(uint code, const QVariantMap &results)
{
    if (!m_busy) {
        return;
    }
    const QVariant value = results.value(QStringLiteral("autostart"));
    Failure failure = Failure::None;
    std::optional<bool> result;
    if (code == 1 && m_sent) {
        result = false;
        failure = Failure::Denied;
    } else if (code <= 1 && value.typeId() == QMetaType::Bool) {
        result = value.toBool();
        if (*result != m_sent) {
            // Asking for on and getting off is a refusal, like code 1.
            failure = m_sent ? Failure::Denied : Failure::Failed;
        }
    } else {
        failure = Failure::Failed;
    }
    if (result && !writeState(*result) && failure == Failure::None) {
        failure = Failure::Failed;
    }
    if (failure == Failure::None && result && m_wanted != *result) {
        endRequest();
        send();
        return;
    }
    finish(failure);
}

void PortalAutostart::finish(Failure failure)
{
    endRequest();
    emit finished(isEnabled(), failure);
}

void PortalAutostart::endRequest()
{
    unsubscribe();
    m_busy = false;
    if (m_call) {
        m_call->deleteLater();
        m_call = nullptr;
    }
}

bool PortalAutostart::subscribe()
{
    return QDBusConnection::sessionBus().connect(portalService, m_handle, requestInterface, QStringLiteral("Response"), this, SLOT(onResponse(uint, QVariantMap)));
}

void PortalAutostart::unsubscribe()
{
    if (!m_handle.isEmpty()) {
        QDBusConnection::sessionBus().disconnect(portalService, m_handle, requestInterface, QStringLiteral("Response"), this, SLOT(onResponse(uint, QVariantMap)));
        m_handle.clear();
    }
}
