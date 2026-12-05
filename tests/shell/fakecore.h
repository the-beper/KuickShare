#pragma once

#include <QDBusConnection>
#include <QDBusMessage>
#include <QDBusVirtualObject>
#include <QHash>
#include <QList>
#include <QMutex>
#include <QString>
#include <QStringList>
#include <QThread>
#include <QVariant>
#include <QVariantMap>

#include <functional>
#include <optional>

/// The core as the shell sees it on the bus: the methods, properties and signals of the committed introspection XML (src/core/io.github.the_beper.KuickShare1.xml, embedded as a resource), on a connection and a thread of its own, so a call that blocks the GUI thread is still answered.
/// Whatever does not match the XML is a violation: the fake answers it with a standard D-Bus error name and records it (tests/core/dbus_api.rs shows zbus answering UnknownMethod, InvalidArgs and, for a read-only Set, UnknownProperty; UnknownInterface and the UnknownProperty of a Get are not checked against it), and the test fails on `violations()`. That covers an unknown interface, method or property, a call or a Set with other types than the XML names, a Set of a read-only property, and a reply or signal of the test that does not match the XML.
class FakeCore : public QDBusVirtualObject
{
public:
    /// Answers a call in place of the default reply: a reply or an error reply made from the call, or an invalid message to leave it unanswered (see `reply` and `fail`). It runs on the fake's thread.
    using Handler = std::function<QDBusMessage(const QDBusMessage &)>;

    /// Connects to the bus at `busAddress`; the name is taken by `takeName`.
    explicit FakeCore(const QString &busAddress);
    ~FakeCore() override;

    void takeName();
    void releaseName();
    /// The bus name of the fake's own connection: it stays when the service name is released.
    QString uniqueName() const;

    /// The value the property has from now on (what GetAll and Get return); the type must be the XML's.
    void setValue(const QString &property, const QVariant &value);
    /// The default reply of a method, instead of the zero value of its out signature.
    void setReply(const QString &method, const QVariant &value);
    /// `member` is a method of the interface, or Get, GetAll or Set of org.freedesktop.DBus.Properties.
    void onCall(const QString &member, Handler handler);
    /// Answers a call that a handler left open.
    void reply(const QDBusMessage &call, const QVariantList &arguments);
    void fail(const QDBusMessage &call, const QString &errorName, const QString &text);
    void emitSignal(const QString &member, const QVariantList &arguments);
    /// Also changes the values the fake holds.
    void emitPropertiesChanged(const QVariantMap &changed);

    /// The method calls received, in order: all of them, or those of one member (Get, GetAll and Set included).
    QList<QDBusMessage> calls(const QString &member = {}) const;
    QStringList violations() const;

    /// A report the shell accepts: schema 1, generated now, every capability available and no requirement entries.
    static QString requirementsReport(const QString &packaging = QStringLiteral("native"));

    QString introspect(const QString &path) const override;
    bool handleMessage(const QDBusMessage &message, const QDBusConnection &connection) override;

private:
    struct Method
    {
        QString in;
        QString out;
    };
    struct Property
    {
        QString type;
        bool writable = false;
    };

    void loadInterface();
    void onWorker(const std::function<void()> &function);
    QDBusMessage answer(const QDBusMessage &call);
    // The next four need the mutex held.
    QDBusMessage check(const QDBusMessage &call);
    QDBusMessage defaultAnswer(const QDBusMessage &call);
    QDBusMessage reject(const QDBusMessage &call, const QString &errorName, const QString &text);
    QString expectedReply(const QDBusMessage &call) const;

    QThread *m_mainThread;
    QThread m_thread;
    QString m_connectionName;
    std::optional<QDBusConnection> m_connection;
    QByteArray m_xml;
    QHash<QString, Method> m_methods;
    QHash<QString, QString> m_signals;
    QHash<QString, Property> m_properties;

    mutable QMutex m_mutex;
    QHash<QString, QVariant> m_values;
    QHash<QString, QVariant> m_replies;
    QHash<QString, Handler> m_handlers;
    QList<QDBusMessage> m_calls;
    QStringList m_violations;
};
