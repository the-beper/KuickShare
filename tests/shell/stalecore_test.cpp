#include <QtTest>

#include "stalecore.h"

// Two cases run a shell script named `kuickshared`: the kernel names the process after the script. It prints a line
// once its trap is set, which the test waits for: a SIGTERM before that would kill it at once.
class StaleCoreTest : public QObject
{
    Q_OBJECT

private:
    static QString writeCore(const QTemporaryDir &dir, const QByteArray &body)
    {
        const QString path = dir.filePath(QStringLiteral("kuickshared"));
        QFile script(path);
        if (script.open(QIODevice::WriteOnly)) {
            script.write("#!/bin/sh\n" + body);
            script.close();
        }
        QFile::setPermissions(path, QFileDevice::ReadOwner | QFileDevice::WriteOwner | QFileDevice::ExeOwner);
        return path;
    }

private Q_SLOTS:
    void waitsUntilTheCoreHasExited()
    {
        QTemporaryDir dir;
        QProcess core;
        core.start(writeCore(dir, "trap 'sleep 0.4; exit 0' TERM\necho ready\nwhile :; do sleep 0.05; done\n"), {});
        QVERIFY2(core.waitForStarted(), qPrintable(core.errorString()));
        QVERIFY(core.waitForReadyRead(5000));
        const qint64 pid = core.processId();
        QVERIFY(StaleCore::isRunningCore(pid));

        QElapsedTimer elapsed;
        elapsed.start();
        QVERIFY(StaleCore::terminate(pid, 3000));
        // The script exits 0.4 s after the signal: returning sooner would start the fresh core beside it.
        QVERIFY2(elapsed.elapsed() >= 350, qPrintable(QString::number(elapsed.elapsed())));
        QVERIFY(!StaleCore::isRunningCore(pid));
        QVERIFY(core.waitForFinished(1000));
    }

    void givesUpOnACoreThatIgnoresTheSignal()
    {
        QTemporaryDir dir;
        QProcess core;
        core.start(writeCore(dir, "trap '' TERM\necho ready\nwhile :; do sleep 0.05; done\n"), {});
        QVERIFY2(core.waitForStarted(), qPrintable(core.errorString()));
        QVERIFY(core.waitForReadyRead(5000));
        const qint64 pid = core.processId();
        QVERIFY(StaleCore::isRunningCore(pid));

        QElapsedTimer elapsed;
        elapsed.start();
        QVERIFY(!StaleCore::terminate(pid, 300));
        QVERIFY(elapsed.elapsed() >= 300);
        QVERIFY(StaleCore::isRunningCore(pid));
        core.kill();
        QVERIFY(core.waitForFinished(1000));
    }

    void leavesAnotherProcessAlone()
    {
        QProcess other;
        other.start(QStringLiteral("sleep"), {QStringLiteral("5")});
        QVERIFY(other.waitForStarted());
        QVERIFY(StaleCore::terminate(other.processId(), 300));
        QVERIFY(!other.waitForFinished(200));
        other.kill();
        QVERIFY(other.waitForFinished(1000));
    }

    void ignoresAMissingPid()
    {
        QVERIFY(!StaleCore::isRunningCore(0));
        QVERIFY(StaleCore::terminate(0, 100));
    }
};

QTEST_GUILESS_MAIN(StaleCoreTest)
#include "stalecore_test.moc"
