#include "fakecore.h"

#include "privatebus.h"

#include <QDBusMetaType>
#include <QDBusPendingCall>
#include <QDBusVariant>
#include <QDateTime>
#include <QFile>
#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>
#include <QXmlStreamReader>

namespace
{
    const QString serviceName = QStringLiteral("io.github.the_beper.KuickShare");
    const QString objectPath = QStringLiteral("/io/github/the_beper/KuickShare");
    const QString interfaceName = QStringLiteral("io.github.the_beper.KuickShare1");
    const QString propertiesInterface = QStringLiteral("org.freedesktop.DBus.Properties");
    const QString introspectableInterface = QStringLiteral("org.freedesktop.DBus.Introspectable");

    const QString unknownMethod = QStringLiteral("org.freedesktop.DBus.Error.UnknownMethod");
    const QString unknownInterface = QStringLiteral("org.freedesktop.DBus.Error.UnknownInterface");
    const QString unknownProperty = QStringLiteral("org.freedesktop.DBus.Error.UnknownProperty");
    const QString invalidArgs = QStringLiteral("org.freedesktop.DBus.Error.InvalidArgs");

    QString signatureOf(const QVariant &value)
    {
        return QString::fromLatin1(QDBusMetaType::typeToSignature(value.metaType()));
    }

    QString signatureOf(const QVariantList &values)
    {
        QString signature;
        for (const QVariant &value : values) {
            signature += signatureOf(value);
        }
        return signature;
    }

    QVariant zeroValue(const QString &signature)
    {
        if (signature == QLatin1String("b")) {
            return false;
        }
        if (signature == QLatin1String("s")) {
            return QString();
        }
        if (signature == QLatin1String("as")) {
            return QStringList();
        }
        if (signature == QLatin1String("a{sv}")) {
            return QVariantMap();
        }
        if (signature == QLatin1String("a{ss}")) {
            return QVariant::fromValue(QMap<QString, QString>());
        }
        if (signature == QLatin1String("u")) {
            return QVariant::fromValue(quint32(0));
        }
        if (signature == QLatin1String("t")) {
            return QVariant::fromValue(quint64(0));
        }
        if (signature == QLatin1String("x")) {
            return QVariant::fromValue(qint64(0));
        }
        return {};
    }

    QVariant zeroOrDie(const QString &signature)
    {
        const QVariant zero = zeroValue(signature);
        if (!zero.isValid()) {
            qFatal("the fake core has no zero value for the signature %s", qPrintable(signature));
        }
        return zero;
    }
}

FakeCore::FakeCore(const QString &busAddress)
    : m_mainThread(QThread::currentThread())
{
    // Qt's D-Bus has no a{ss} of its own (LanReceive): without this a value of that type has no signature and cannot be sent.
    qDBusRegisterMetaType<QMap<QString, QString>>();
    loadInterface();
    for (auto it = m_methods.cbegin(); it != m_methods.cend(); ++it) {
        if (!it->out.isEmpty()) {
            m_replies.insert(it.key(), zeroOrDie(it->out));
        }
    }
    for (auto it = m_properties.cbegin(); it != m_properties.cend(); ++it) {
        m_values.insert(it.key(), zeroOrDie(it->type));
    }
    m_values.insert(QStringLiteral("Version"), QStringLiteral(KUICKSHARE_VERSION));
    for (const QString &method : {QStringLiteral("History"), QStringLiteral("TrustedDevices"), QStringLiteral("AllowedDevices")}) {
        m_replies.insert(method, QStringLiteral("[]"));
    }
    m_replies.insert(QStringLiteral("WifiRequirements"), requirementsReport());

    static int counter = 0;
    m_connectionName = QStringLiteral("fakecore-%1").arg(++counter);
    const QDBusConnection connection = PrivateBus::connectWhenReady(busAddress, m_connectionName);
    if (!connection.isConnected()) {
        qFatal("the fake core cannot connect to the test bus");
    }
    m_connection = connection;

    moveToThread(&m_thread);
    m_thread.start();
    onWorker([this] {
        if (!m_connection->registerVirtualObject(objectPath, this)) {
            qFatal("the fake core cannot register its object");
        }
    });
}

FakeCore::~FakeCore()
{
    // The name goes on the calling thread: a call that waits for the bus must not run on the worker, which Qt may be holding while it waits for `handleMessage`.
    m_connection->unregisterService(serviceName);
    onWorker([this] {
        m_connection->unregisterObject(objectPath);
        moveToThread(m_mainThread);
    });
    m_thread.quit();
    m_thread.wait();
    m_connection.reset();
    QDBusConnection::disconnectFromBus(m_connectionName);
}

void FakeCore::loadInterface()
{
    QFile file(QStringLiteral(":/core/io.github.the_beper.KuickShare1.xml"));
    if (!file.open(QIODevice::ReadOnly)) {
        qFatal("the introspection XML is not among the resources of the test");
    }
    m_xml = file.readAll();

    enum class Kind
    {
        None,
        Method,
        Signal
    };
    Kind kind = Kind::None;
    QString member;
    QXmlStreamReader xml(m_xml);
    while (!xml.atEnd()) {
        xml.readNext();
        if (xml.isEndElement() && (xml.name() == u"method" || xml.name() == u"signal")) {
            kind = Kind::None;
        }
        if (!xml.isStartElement()) {
            continue;
        }
        const QXmlStreamAttributes attributes = xml.attributes();
        if (xml.name() == u"method" || xml.name() == u"signal") {
            kind = xml.name() == u"method" ? Kind::Method : Kind::Signal;
            member = attributes.value(u"name").toString();
            if (kind == Kind::Method) {
                m_methods.insert(member, {});
            } else {
                m_signals.insert(member, QString());
            }
        } else if (xml.name() == u"arg") {
            const QString type = attributes.value(u"type").toString();
            if (kind == Kind::Signal) {
                m_signals[member] += type;
            } else if (attributes.value(u"direction") == u"in") {
                m_methods[member].in += type;
            } else {
                m_methods[member].out += type;
            }
        } else if (xml.name() == u"property") {
            m_properties.insert(attributes.value(u"name").toString(), {attributes.value(u"type").toString(), attributes.value(u"access") == u"readwrite"});
        }
    }
    if (xml.hasError() || m_methods.isEmpty() || m_properties.isEmpty() || m_signals.isEmpty()) {
        qFatal("the introspection XML cannot be read: %s", qPrintable(xml.errorString()));
    }
}

void FakeCore::onWorker(const std::function<void()> &function)
{
    if (QThread::currentThread() == &m_thread) {
        function();
    } else {
        QMetaObject::invokeMethod(this, function, Qt::BlockingQueuedConnection);
    }
}

void FakeCore::takeName()
{
    // Not on the worker, see the destructor.
    if (!m_connection->registerService(serviceName)) {
        qFatal("the fake core cannot take its bus name");
    }
}

void FakeCore::releaseName()
{
    m_connection->unregisterService(serviceName);
}

QString FakeCore::uniqueName() const
{
    return m_connection->baseService();
}

void FakeCore::setValue(const QString &property, const QVariant &value)
{
    QMutexLocker lock(&m_mutex);
    const auto known = m_properties.constFind(property);
    if (known == m_properties.cend()) {
        m_violations << QStringLiteral("setValue: %1 is not a property of the XML").arg(property);
    } else if (signatureOf(value) != known->type) {
        m_violations << QStringLiteral("setValue %1: got %2, the XML has %3").arg(property, signatureOf(value), known->type);
    } else {
        m_values.insert(property, value);
    }
}

void FakeCore::setReply(const QString &method, const QVariant &value)
{
    QMutexLocker lock(&m_mutex);
    const auto known = m_methods.constFind(method);
    if (known == m_methods.cend() || known->out.isEmpty()) {
        m_violations << QStringLiteral("setReply: %1 is not a method of the XML that returns something").arg(method);
    } else if (signatureOf(value) != known->out) {
        m_violations << QStringLiteral("setReply %1: got %2, the XML has %3").arg(method, signatureOf(value), known->out);
    } else {
        m_replies.insert(method, value);
    }
}

void FakeCore::onCall(const QString &member, Handler handler)
{
    QMutexLocker lock(&m_mutex);
    if (!m_methods.contains(member) && member != QLatin1String("Get") && member != QLatin1String("GetAll") && member != QLatin1String("Set")) {
        m_violations << QStringLiteral("onCall: %1 is not a method of the XML").arg(member);
        return;
    }
    m_handlers.insert(member, std::move(handler));
}

void FakeCore::reply(const QDBusMessage &call, const QVariantList &arguments)
{
    {
        QMutexLocker lock(&m_mutex);
        if (signatureOf(arguments) != expectedReply(call)) {
            m_violations << QStringLiteral("reply to %1: got %2, the XML has %3").arg(call.member(), signatureOf(arguments), expectedReply(call));
        }
    }
    const QDBusMessage response = call.createReply(arguments);
    onWorker([this, response] { m_connection->send(response); });
}

void FakeCore::fail(const QDBusMessage &call, const QString &errorName, const QString &text)
{
    const QDBusMessage response = call.createErrorReply(errorName, text);
    onWorker([this, response] { m_connection->send(response); });
}

void FakeCore::emitSignal(const QString &member, const QVariantList &arguments)
{
    {
        QMutexLocker lock(&m_mutex);
        const auto known = m_signals.constFind(member);
        if (known == m_signals.cend()) {
            m_violations << QStringLiteral("emitSignal: %1 is not a signal of the XML").arg(member);
            return;
        }
        if (signatureOf(arguments) != *known) {
            m_violations << QStringLiteral("emitSignal %1: got %2, the XML has %3").arg(member, signatureOf(arguments), *known);
            return;
        }
    }
    QDBusMessage message = QDBusMessage::createSignal(objectPath, interfaceName, member);
    message.setArguments(arguments);
    onWorker([this, message] { m_connection->send(message); });
}

void FakeCore::emitPropertiesChanged(const QVariantMap &changed)
{
    {
        QMutexLocker lock(&m_mutex);
        for (auto it = changed.cbegin(); it != changed.cend(); ++it) {
            const auto known = m_properties.constFind(it.key());
            if (known == m_properties.cend() || signatureOf(it.value()) != known->type) {
                m_violations << QStringLiteral("emitPropertiesChanged %1: not a property of the XML, or of another type").arg(it.key());
                return;
            }
        }
        for (auto it = changed.cbegin(); it != changed.cend(); ++it) {
            m_values.insert(it.key(), it.value());
        }
    }
    QDBusMessage message = QDBusMessage::createSignal(objectPath, propertiesInterface, QStringLiteral("PropertiesChanged"));
    message << interfaceName << QVariant(changed) << QStringList();
    onWorker([this, message] { m_connection->send(message); });
}

QList<QDBusMessage> FakeCore::calls(const QString &member) const
{
    QMutexLocker lock(&m_mutex);
    if (member.isEmpty()) {
        return m_calls;
    }
    QList<QDBusMessage> selected;
    for (const QDBusMessage &call : m_calls) {
        if (call.member() == member) {
            selected << call;
        }
    }
    return selected;
}

QStringList FakeCore::violations() const
{
    QMutexLocker lock(&m_mutex);
    return m_violations;
}

QString FakeCore::requirementsReport(const QString &packaging)
{
    const QJsonObject capabilities{{QStringLiteral("sending"), QStringLiteral("available")},
                                   {QStringLiteral("receiving"), QStringLiteral("available")},
                                   {QStringLiteral("join_network"), QStringLiteral("available")}};
    const QJsonObject report{{QStringLiteral("schema_version"), 1},
                             {QStringLiteral("generated_at_ms"), QDateTime::currentMSecsSinceEpoch()},
                             {QStringLiteral("ttl_ms"), 30000},
                             {QStringLiteral("packaging"), packaging},
                             {QStringLiteral("core_version"), QStringLiteral(KUICKSHARE_VERSION)},
                             {QStringLiteral("capabilities"), capabilities},
                             {QStringLiteral("requirements"), QJsonArray()}};
    return QString::fromUtf8(QJsonDocument(report).toJson(QJsonDocument::Compact));
}

QString FakeCore::introspect(const QString &) const
{
    const QString xml = QString::fromUtf8(m_xml);
    const QLatin1String closing("</interface>");
    const qsizetype start = xml.indexOf(QLatin1String("<interface"));
    const qsizetype end = xml.lastIndexOf(closing);
    return start < 0 || end < start ? QString() : xml.mid(start, end + closing.size() - start);
}

bool FakeCore::handleMessage(const QDBusMessage &message, const QDBusConnection &connection)
{
    if (message.type() != QDBusMessage::MethodCallMessage) {
        return false;
    }
    const QDBusMessage response = answer(message);
    if (response.type() != QDBusMessage::InvalidMessage) {
        connection.send(response);
    }
    if (response.type() == QDBusMessage::ReplyMessage && message.interface() == interfaceName && message.member() == QLatin1String("Quit")) {
        // The real core leaves the bus when it quits. Asynchronous: a call that waits for the bus must not block the thread that handles messages.
        QDBusMessage release = QDBusMessage::createMethodCall(QStringLiteral("org.freedesktop.DBus"), QStringLiteral("/org/freedesktop/DBus"), QStringLiteral("org.freedesktop.DBus"), QStringLiteral("ReleaseName"));
        release << serviceName;
        connection.asyncCall(release);
    }
    return true;
}

QDBusMessage FakeCore::answer(const QDBusMessage &call)
{
    Handler handler;
    {
        QMutexLocker lock(&m_mutex);
        m_calls.append(call);
        const QDBusMessage rejected = check(call);
        if (rejected.type() != QDBusMessage::InvalidMessage) {
            return rejected;
        }
        handler = m_handlers.value(call.member());
        if (!handler) {
            return defaultAnswer(call);
        }
    }
    const QDBusMessage response = handler(call);
    QMutexLocker lock(&m_mutex);
    if (response.type() == QDBusMessage::ReplyMessage && signatureOf(response.arguments()) != expectedReply(call)) {
        m_violations << QStringLiteral("reply of the test to %1: got %2, the XML has %3").arg(call.member(), signatureOf(response.arguments()), expectedReply(call));
    }
    return response;
}

QDBusMessage FakeCore::reject(const QDBusMessage &call, const QString &errorName, const QString &text)
{
    m_violations << QStringLiteral("%1.%2: %3").arg(call.interface(), call.member(), text);
    return call.createErrorReply(errorName, text);
}

QDBusMessage FakeCore::check(const QDBusMessage &call)
{
    const QString interface = call.interface();
    const QString member = call.member();
    if (interface == introspectableInterface && member == QLatin1String("Introspect")) {
        return {};
    }
    if (interface == propertiesInterface) {
        static const QHash<QString, QString> signatures{{QStringLiteral("Get"), QStringLiteral("ss")}, {QStringLiteral("GetAll"), QStringLiteral("s")}, {QStringLiteral("Set"), QStringLiteral("ssv")}};
        const auto expected = signatures.constFind(member);
        if (expected == signatures.cend()) {
            return reject(call, unknownMethod, QStringLiteral("no such method"));
        }
        if (call.signature() != *expected) {
            return reject(call, invalidArgs, QStringLiteral("arguments: got %1, the XML has %2").arg(call.signature(), *expected));
        }
        const QVariantList arguments = call.arguments();
        if (arguments.at(0).toString() != interfaceName) {
            return reject(call, unknownInterface, QStringLiteral("no such interface: %1").arg(arguments.at(0).toString()));
        }
        if (member == QLatin1String("GetAll")) {
            return {};
        }
        const auto property = m_properties.constFind(arguments.at(1).toString());
        if (property == m_properties.cend()) {
            return reject(call, unknownProperty, QStringLiteral("no such property: %1").arg(arguments.at(1).toString()));
        }
        if (member == QLatin1String("Set")) {
            if (!property->writable) {
                // zbus answers a Set of a property without a setter with UnknownProperty, not PropertyReadOnly (tests/core/dbus_api.rs).
                return reject(call, unknownProperty, QStringLiteral("%1 is read-only").arg(property.key()));
            }
            const QString type = signatureOf(arguments.at(2).value<QDBusVariant>().variant());
            if (type != property->type) {
                return reject(call, invalidArgs, QStringLiteral("value of %1: got %2, the XML has %3").arg(property.key(), type, property->type));
            }
        }
        return {};
    }
    if (interface != interfaceName) {
        return reject(call, unknownInterface, QStringLiteral("no such interface"));
    }
    const auto method = m_methods.constFind(member);
    if (method == m_methods.cend()) {
        return reject(call, unknownMethod, QStringLiteral("no such method"));
    }
    if (call.signature() != method->in) {
        return reject(call, invalidArgs, QStringLiteral("arguments: got %1, the XML has %2").arg(call.signature(), method->in));
    }
    return {};
}

QDBusMessage FakeCore::defaultAnswer(const QDBusMessage &call)
{
    const QString member = call.member();
    if (call.interface() == introspectableInterface) {
        return call.createReply(QString::fromUtf8(m_xml));
    }
    if (call.interface() == propertiesInterface) {
        const QVariantList arguments = call.arguments();
        if (member == QLatin1String("GetAll")) {
            QVariantMap all;
            for (auto it = m_values.cbegin(); it != m_values.cend(); ++it) {
                all.insert(it.key(), it.value());
            }
            return call.createReply(QVariant(all));
        }
        const QString property = arguments.at(1).toString();
        if (member == QLatin1String("Get")) {
            return call.createReply(QVariant::fromValue(QDBusVariant(m_values.value(property))));
        }
        m_values.insert(property, arguments.at(2).value<QDBusVariant>().variant());
        return call.createReply();
    }
    return m_methods.value(member).out.isEmpty() ? call.createReply() : call.createReply(m_replies.value(member));
}

QString FakeCore::expectedReply(const QDBusMessage &call) const
{
    if (call.interface() == propertiesInterface) {
        if (call.member() == QLatin1String("Get")) {
            return QStringLiteral("v");
        }
        return call.member() == QLatin1String("GetAll") ? QStringLiteral("a{sv}") : QString();
    }
    return m_methods.value(call.member()).out;
}
