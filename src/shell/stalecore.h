#pragma once

#include <QElapsedTimer>
#include <QFile>
#include <QThread>

#include <signal.h>

namespace StaleCore
{
    /// True while `pid` is a live process named `kuickshared`. `/proc/<pid>/stat` reads "pid (comm) state ...": a zombie
    /// (`Z`) or dead (`X`) one has exited already, and a pid from another sandbox (Flatpak) has no entry here or names another process.
    inline bool isRunningCore(qint64 pid)
    {
        QFile statFile(QStringLiteral("/proc/%1/stat").arg(pid));
        if (pid <= 0 || !statFile.open(QIODevice::ReadOnly)) {
            return false;
        }
        const QByteArray text = statFile.readAll();
        const qsizetype openParen = text.indexOf('(');
        const qsizetype closeParen = text.lastIndexOf(')');
        if (openParen < 0 || closeParen < openParen || closeParen + 2 >= text.size()) {
            return false;
        }
        const char state = text.at(closeParen + 2);
        return text.mid(openParen + 1, closeParen - openParen - 1) == "kuickshared" && state != 'Z' && state != 'X';
    }

    /// Sends SIGTERM to `pid` when it is a running core, and waits up to `timeoutMs` for it to exit. False when a core is
    /// still running at the end.
    inline bool terminate(qint64 pid, int timeoutMs)
    {
        if (!isRunningCore(pid) || ::kill(static_cast<pid_t>(pid), SIGTERM) != 0) {
            return !isRunningCore(pid);
        }
        QElapsedTimer wait;
        wait.start();
        while (isRunningCore(pid) && wait.elapsed() < timeoutMs) {
            QThread::msleep(50);
        }
        return !isRunningCore(pid);
    }
}
