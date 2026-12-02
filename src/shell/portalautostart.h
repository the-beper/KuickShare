#pragma once

#include <QObject>
#include <QString>
#include <QVariantMap>

class QDBusPendingCallWatcher;
class QDBusServiceWatcher;

// "Start at login" in the Flatpak, through the XDG Background portal. The portal has no getter, so the
// state is kept in a file of the app's own settings.
class PortalAutostart : public QObject
{
    Q_OBJECT

public:
    enum class Failure
    {
        None,
        Unavailable,
        Denied,
        Failed
    };
    Q_ENUM(Failure)

    using QObject::QObject;
    ~PortalAutostart() override;

    static bool isEnabled();
    // No state file yet: record "on", for a start at login made by an entry from before the state file. Never calls the portal.
    static void adoptLoginStart();
    // Asks the portal to start (or stop starting) the app at login. A request made while another is pending
    // replaces it: only the newest value is kept, and `finished` is emitted once, for the last one.
    void request(bool enabled, const QString &reason);

Q_SIGNALS:
    // `enabled` is the stored state afterwards, also when the request failed.
    void finished(bool enabled, PortalAutostart::Failure failure);

private Q_SLOTS:
    void onResponse(uint code, const QVariantMap &results);

private:
    void send();
    void finish(Failure failure);
    void endRequest();
    bool subscribe();
    void unsubscribe();

    bool m_busy = false;
    bool m_wanted = false;
    bool m_sent = false;
    QString m_reason;
    QString m_handle;
    QDBusPendingCallWatcher *m_call = nullptr;
    QDBusServiceWatcher *m_watcher = nullptr;
};
