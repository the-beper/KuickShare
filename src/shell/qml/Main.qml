pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Window
import QtQuick.Controls as QQC2
import QtQuick.Templates as T
import QtQuick.Layouts
import org.kde.kirigami as Kirigami
import org.kde.ki18n

Kirigami.ApplicationWindow {
    id: root

    required property var core
    property string startPage: "send"
    // The AppImage asks once whether to add itself to the menus (decided in C++).
    property bool askIntegration: false

    property string currentPage: ""
    // The tab under Preferences and Help, which open as a layer over it.
    property string currentTab: ""
    // While show() closes a layer itself, the layers' depth says nothing about the page.
    property bool switching: false
    // Files queued for sending and the text of the Send page's box; both live here because the page is rebuilt whenever the tab changes.
    // The files are filled from the Send page or by dropping onto the window.
    property var outgoingFiles: []
    property string outgoingText: ""
    // The send in progress: when it finishes the Send page is left clean (files and text), ready for the next one.
    // A failed send keeps the files and the text so that it can be tried again.
    property string pendingSendId: ""
    // Why the transfer stayed on Bluetooth last (a code of the core).
    property string wifiBlockedReason: ""

    // The app name alone, without the page (a deliberate exception to the HIG): Qt adds nothing to a title that already ends with it.
    title: KI18n.i18n("KuickShare")
    // Compact, fixed size (so it cannot be maximized or resized): the pages scroll when needed.
    readonly property real fixedWidth: Kirigami.Units.gridUnit * 26
    readonly property real fixedHeight: Math.min(Kirigami.Units.gridUnit * 40, Screen.desktopAvailableHeight * 0.95)
    width: fixedWidth
    height: fixedHeight
    minimumWidth: fixedWidth
    maximumWidth: fixedWidth
    minimumHeight: fixedHeight
    maximumHeight: fixedHeight
    flags: Qt.Window | Qt.WindowTitleHint | Qt.WindowSystemMenuHint | Qt.WindowMinimizeButtonHint | Qt.WindowCloseButtonHint
    // The window is shown from C++ unless the app was started with --background.
    visible: false

    Connections {
        target: root.core

        function onTransferChanged(id) {
            if (id !== root.pendingSendId) {
                return;
            }
            const state = root.core.transfers.info(id).state;
            if (state !== "Finished") {
                // A failed send keeps its files and text for another try; no state means the row is gone.
                if (state === undefined || ["Cancelled", "Rejected", "Disconnected"].includes(state)) {
                    root.pendingSendId = "";
                }
                return;
            }
            root.pendingSendId = "";
            root.outgoingFiles = [];
            root.outgoingText = "";
        }
    }

    function show(name) {
        if (name === currentPage) {
            return;
        }
        // Preferences and Help are a layer over the tab: Back (their button, or Alt+Left through Kirigami's goBack) closes the layer, and the tab under it is as it was, its scroll position included.
        const layer = name === "help" ? helpPage : name === "settings" ? settingsPage : null;
        switching = true;
        // The page row is the layers' first item and stays.
        while (pageStack.layers.depth > 1) {
            pageStack.layers.pop();
        }
        switching = false;
        if (layer) {
            if (currentTab === "") {
                showTab("send");
            }
            currentPage = name;
            pageStack.layers.push(layer);
        } else {
            currentPage = name;
            showTab(name);
        }
    }

    function showTab(name) {
        if (name === currentTab) {
            return;
        }
        currentTab = name;
        pageStack.clear();
        const page = pageStack.push(name === "transfers" ? transfersPage : sendPage);
        if (page) {
            pageFade.target = page;
            pageFade.restart();
        }
    }

    // A layer that Kirigami closed by itself (Alt+Left) leaves currentPage naming it while the tab is on screen: point it back at the tab.
    Connections {
        target: root.pageStack.layers
        function onDepthChanged() {
            if (!root.switching && root.pageStack.layers.depth === 1 && root.currentPage !== root.currentTab) {
                root.currentPage = root.currentTab;
            }
        }
    }

    // The new page fades in with the easing the rest of the app uses; the stack's own slide is off, as it fought the fade.
    NumberAnimation {
        id: pageFade
        property: "opacity"
        from: 0
        to: 1
        duration: Kirigami.Units.longDuration
        easing.type: Easing.OutCubic
    }

    function openFiles() {
        show("send");
        Qt.callLater(() => (root.pageStack.currentItem as SendPage)?.openFileDialog());
    }
    function pasteClipboard() {
        show("send");
        Qt.callLater(() => (root.pageStack.currentItem as SendPage)?.pasteFromClipboard());
    }
    // Shows the details of a transfer (the "View" action of a notification).
    function showTransfer(id) {
        startPage = "transfers";
        show("transfers");
        Qt.callLater(() => (root.pageStack.currentItem as TransfersPage)?.showDetailsFor(id));
    }
    // The `--device` option: the same send as a click on the device card of the Send page.
    // `files` is what the request asked for; it replaces the queue so that nothing else joins the send.
    function sendQueuedTo(deviceId, files) {
        outgoingFiles = files;
        show("send");
        (root.pageStack.currentItem as SendPage)?.sendTo(deviceId);
    }
    function showError(text) {
        show("send");
        toastStack.show(Kirigami.MessageType.Error, text, 0);
    }
    function showSettings() {
        show("settings");
    }

    // Quitting stops the sharing service: ask first if something is being sent or received.
    function requestQuit() {
        if (core.transferActive()) {
            quitDialog.open();
        } else {
            Qt.quit();
        }
    }

    Kirigami.PromptDialog {
        id: quitDialog
        title: KI18n.i18n("Quit KuickShare?")
        subtitle: KI18n.i18n("A transfer is in progress. Quitting stops it")
        // The accepting button is named after what it does, so the footer is made of actions.
        standardButtons: Kirigami.Dialog.NoButton
        customFooterActions: [
            Kirigami.Action {
                text: KI18n.i18nc("@action:button", "Quit")
                icon.name: "application-exit"
                onTriggered: Qt.quit()
            },
            Kirigami.Action {
                text: KI18n.i18nc("@action:button", "Cancel")
                icon.name: "dialog-cancel"
                onTriggered: quitDialog.close()
            }
        ]
    }

    function queueFiles(paths) {
        const files = outgoingFiles.slice();
        for (const path of paths) {
            if (files.indexOf(path) < 0) {
                files.push(path);
            }
        }
        outgoingFiles = files;
        show("send");
    }

    function addFiles(urls) {
        const added = core.filesFromUrls(urls);
        const files = outgoingFiles.slice();
        for (const path of added) {
            if (files.indexOf(path) < 0) {
                files.push(path);
            }
        }
        outgoingFiles = files;
    }

    // Closing the window keeps the app running in the tray.
    // Without the tray icon there is no way back to a hidden window, so closing it quits the app.
    onClosing: close => {
        close.accepted = false;
        if (core.trayIcon) {
            root.hide();
        } else {
            root.requestQuit();
        }
    }

    Connections {
        target: root.core
        function onErrorOccurred(message) {
            toastStack.show(Kirigami.MessageType.Error, message, 0);
        }
        // The transfer stays on Bluetooth: the firewall did not allow the computer's hotspot, or the Wi-Fi is on a trusted network.
        function onWifiUpgradeBlocked(reason) {
            root.wifiBlockedReason = reason;
            wifiBlockedBox.visible = true;
        }
        function onNetworkJoined(ssid) {
            toastStack.show(Kirigami.MessageType.Positive, KI18n.i18n("Connected to %1", ssid), 6000);
        }
        // How a transfer ended, as a toast on whatever page is open: green for success, red for a
        // failure, blue otherwise. Success is not announced on the Transfers page: the row there already shows it. Elsewhere it
        // offers the details, where a received text or link has its actions.
        function onTransferEnded(id, state) {
            switch (state) {
            case "Finished":
                if (root.currentPage !== "transfers") {
                    toastStack.show(Kirigami.MessageType.Positive, KI18n.i18n("Transfer completed"), 8000, id);
                }
                break;
            case "Disconnected": {
                // The library reports a refusal by the other device as Disconnected. The same rule as stateText() of TransfersPage: an outgoing transfer that never got a byte acknowledged was not accepted.
                const info = root.core.transfers.info(id);
                if (info.kind === "outbound" && !info.ack_bytes) {
                    toastStack.show(Kirigami.MessageType.Information, KI18n.i18n("The other device declined the transfer or could not receive it. Check its free space, then try again"), 6000);
                } else {
                    toastStack.show(Kirigami.MessageType.Error, KI18n.i18n("The transfer failed. Keep both devices close and awake, then send again"), 0, id);
                }
                break;
            }
            case "Rejected":
                toastStack.show(Kirigami.MessageType.Information, KI18n.i18n("The transfer was declined"), 6000);
                break;
            default:
                toastStack.show(Kirigami.MessageType.Information, KI18n.i18n("The transfer was cancelled"), 6000);
            }
        }
    }

    pageStack.globalToolBar.style: Kirigami.ApplicationHeaderStyle.None
    pageStack.columnView.scrollDuration: 0

    header: ColumnLayout {
        spacing: 0

        Item {
            Layout.fillWidth: true
            implicitHeight: tabs.implicitHeight

            // The bar spans the whole header, so its own line runs under "More" as well; the room for
            // the button is taken from its padding.
            Kirigami.NavigationTabBar {
                id: tabs

                anchors.fill: parent
                // The stock bar centres its tabs with extra side padding; here they start at the edge, and the
                // room at the right is the button plus a small gap.
                leftPadding: 0
                rightPadding: more.width + Kirigami.Units.largeSpacing

                delegate: Kirigami.NavigationTabButton {
                    id: tab

                    required property T.Action modelData

                    parent: tabs.contentItem
                    action: modelData
                    // The same workaround as the stock delegate: without it the tabs are not checkable.
                    onActionChanged: action.checkable = true
                    display: T.AbstractButton.TextBesideIcon

                    Layout.minimumWidth: tabs.buttonWidth
                    Layout.maximumWidth: tabs.buttonWidth
                    Layout.fillHeight: true

                    contentItem: RowLayout {
                        spacing: Kirigami.Units.largeSpacing

                        Item {
                            Layout.fillWidth: true
                        }
                        Kirigami.Icon {
                            source: tab.icon.name
                            color: tab.icon.color
                            Layout.preferredWidth: Kirigami.Units.iconSizes.smallMedium
                            Layout.preferredHeight: Kirigami.Units.iconSizes.smallMedium
                        }
                        QQC2.Label {
                            text: tab.text
                            color: Kirigami.Theme.textColor
                        }
                        Item {
                            Layout.fillWidth: true
                        }
                    }
                }

                actions: [
                    Kirigami.Action {
                        text: KI18n.i18nc("@title:tab", "Send")
                        icon.name: "document-send"
                        checked: root.currentTab === "send"
                        onTriggered: root.show("send")
                    },
                    Kirigami.Action {
                        text: KI18n.i18nc("@title:tab", "Transfers")
                        icon.name: "folder-sync"
                        checked: root.currentTab === "transfers"
                        onTriggered: root.show("transfers")
                    }
                ]
            }
            // A short vertical line midway between the visible edge of the last tab and the button; it stays
            // clear of the line under the header.
            Kirigami.Separator {
                x: Math.round(((tabs.width - tabs.rightPadding - Kirigami.Units.smallSpacing) + more.x) / 2)
                height: Math.round(parent.height * 0.55)
                anchors.verticalCenter: parent.verticalCenter
            }
            QQC2.ToolButton {
                id: more

                text: KI18n.i18nc("@action:button", "More")
                icon.name: "open-menu-symbolic"
                // Only the icon; the text is for screen readers and the tooltip.
                display: QQC2.AbstractButton.IconOnly
                QQC2.ToolTip.text: text
                QQC2.ToolTip.visible: hovered || visualFocus
                QQC2.ToolTip.delay: Kirigami.Units.toolTipDelay
                down: root.currentPage === "settings" || root.currentPage === "help"
                anchors {
                    right: parent.right
                    rightMargin: Kirigami.Units.smallSpacing + tabs.leftPadding
                    verticalCenter: parent.verticalCenter
                }
                onClicked: moreMenu.open()
            }
        }

        // The messages of the whole app, one under the other so that several can show at once. They sit in the
        // header, so they push the page down instead of covering it.
        Item {
            Layout.fillWidth: true
            implicitHeight: messages.implicitHeight > 0 ? messages.implicitHeight + Kirigami.Units.largeSpacing * 2 : 0

            ColumnLayout {
                id: messages

                anchors {
                    top: parent.top
                    left: parent.left
                    right: parent.right
                    margins: Kirigami.Units.largeSpacing
                }
                spacing: Kirigami.Units.smallSpacing

                // The sharing service is not running (it stopped, or never started): offer to start it.
                MessageBox {
                    Layout.fillWidth: true
                    visible: !root.core.connected && !root.core.serviceStarting
                    type: Kirigami.MessageType.Error
                    text: KI18n.i18n("The sharing service is not running. Nothing can be sent or received until it is started")
                    actions: [
                        Kirigami.Action {
                            text: KI18n.i18nc("@action:button", "Start Service")
                            icon.name: "media-playback-start"
                            onTriggered: root.core.startService()
                        }
                    ]
                }

                // A newer version was installed while this one runs (Flatpak, AppImage).
                MessageBox {
                    Layout.fillWidth: true
                    visible: root.core.updateInstalled && root.core.connected
                    type: Kirigami.MessageType.Information
                    text: KI18n.i18n("A new version of KuickShare is installed")
                    actions: [
                        Kirigami.Action {
                            text: KI18n.i18nc("@action:button", "Restart")
                            icon.name: "view-refresh"
                            enabled: !root.core.transferBusy
                            onTriggered: root.core.restartForUpdate()
                        }
                    ]
                }

                // Once, after an update: the trusted devices of the older version were removed (the core keeps the
                // notice until it is acknowledged, so a restart before the user saw it does not lose it).
                MessageBox {
                    Layout.fillWidth: true
                    visible: root.core.trustedDevicesReset && root.core.connected
                    type: Kirigami.MessageType.Information
                    text: KI18n.i18n("Trusted devices were removed, because another device on the same network could pose as one. Trust a device again from its next transfer")
                    actions: [
                        Kirigami.Action {
                            text: KI18n.i18nc("@action:button", "Dismiss")
                            icon.name: "dialog-close"
                            onTriggered: root.core.acknowledgeTrustedDevicesReset()
                        }
                    ]
                }

                // The AppImage asks once whether to add itself to the menus; shown by `askIntegration` once the
                // service is up. Only the two actions hide it, so the question is not dismissed by accident.
                MessageBox {
                    id: integrationBox
                    Layout.fillWidth: true
                    visible: false
                    type: Kirigami.MessageType.Information
                    text: KI18n.i18n("Add KuickShare to the menus? It will appear in the application menu and in Dolphin’s context menu")
                    actions: [
                        Kirigami.Action {
                            text: KI18n.i18nc("@action:button", "Add to Menus")
                            icon.name: "list-add"
                            onTriggered: {
                                integrationBox.visible = false;
                                root.core.integrateAppImage();
                            }
                        },
                        Kirigami.Action {
                            text: KI18n.i18nc("@action:button", "Not Now")
                            icon.name: "dialog-cancel"
                            onTriggered: {
                                integrationBox.visible = false;
                                root.core.declineIntegration();
                            }
                        }
                    ]
                }

                // The firewall keeps the devices of this network from sending here. "Don’t Trust" writes the answer into the network's profile, so the box does not come back for it; a zone that is not refused but lacks the port (port_closed) is the user's own choice, which only Trust changes. Both can be refused for good (Home as the firewall's default zone, a profile NetworkManager does not keep), so "Not Now" hides the box of that network for the session: not the close button, which would break the binding of `visible`.
                MessageBox {
                    id: lanBox

                    readonly property var lan: root.core.lanReceive
                    readonly property bool undecided: lan.state === "undecided"
                    readonly property bool portClosed: lan.state === "port_closed"
                    property string dismissedUuid: ""

                    Layout.fillWidth: true
                    visible: (undecided || portClosed) && lan.uuid !== dismissedUuid
                    type: Kirigami.MessageType.Warning
                    // Port numbers, not quantities: passed as text so that they get no digit grouping.
                    text: {
                        const problem = undecided ? KI18n.i18n("Devices on “%1” can’t send files to this system: the firewall treats it as a public network", lan.network) : portClosed ? KI18n.i18n("Devices on “%1” can’t send files to this system: the firewall blocks port %2", lan.network, String(lan.port)) : "";
                        // Trust is disabled then, and a disabled button shows no tooltip: the text says why.
                        return trustDialog.portTaken && problem !== "" ? KI18n.i18nc("%1 is the sentence above, %2 a port number", "%1. Port %2 is used by another program: choose another fixed port in Preferences", problem, String(root.core.staticPort)) : problem;
                    }
                    actions: [
                        // In place of Trust and Don’t Trust while the core works on the answer, which may wait for a password prompt.
                        Kirigami.Action {
                            visible: root.core.trustNetworkBusy
                            // Shown when the toolbar moves the action into its overflow menu, which ignores displayComponent.
                            text: KI18n.i18nc("@info:status", "Waiting for authorization…")
                            enabled: false
                            displayComponent: RowLayout {
                                spacing: Kirigami.Units.smallSpacing

                                QQC2.BusyIndicator {
                                    running: root.core.trustNetworkBusy
                                    Layout.preferredWidth: Kirigami.Units.iconSizes.smallMedium
                                    Layout.preferredHeight: Kirigami.Units.iconSizes.smallMedium
                                    // The label next to it says what is going on.
                                    Accessible.ignored: true
                                }
                                QQC2.Label {
                                    text: KI18n.i18nc("@info:status", "Waiting for authorization…")
                                }
                            }
                        },
                        Kirigami.Action {
                            visible: !root.core.trustNetworkBusy
                            // A context of its own: the three actions share one row of the fixed-width window, so translations may need a shorter text than in Preferences.
                            text: KI18n.i18nc("@action:button in a message box with two other buttons", "Trust This Network…")
                            icon.name: "security-high-symbolic"
                            enabled: root.core.connected && !trustDialog.portTaken
                            onTriggered: trustDialog.ask()
                        },
                        Kirigami.Action {
                            visible: lanBox.undecided && !root.core.trustNetworkBusy
                            text: KI18n.i18nc("@action:button", "Don’t Trust")
                            tooltip: KI18n.i18nc("@info:tooltip", "Remember the choice for this network: its devices can’t send files to this system")
                            icon.name: "object-locked-symbolic"
                            enabled: root.core.connected
                            onTriggered: root.core.trustNetwork(lanBox.lan.uuid, false)
                        },
                        Kirigami.Action {
                            text: KI18n.i18nc("@action:button", "Not Now")
                            tooltip: KI18n.i18nc("@info:tooltip", "Ask again the next time KuickShare starts")
                            icon.name: "dialog-cancel"
                            onTriggered: lanBox.dismissedUuid = lanBox.lan.uuid
                        }
                    ]
                }

                // The transfer stays on Bluetooth. When the firewall refused the hotspot, the box offers the consent for this session (it is the core that decides and remembers it); when the Wi-Fi is on a trusted network, there is nothing to allow. Shown by `onWifiUpgradeBlocked`; the close button hides it.
                MessageBox {
                    id: wifiBlockedBox
                    Layout.fillWidth: true
                    visible: false
                    showCloseButton: true
                    type: Kirigami.MessageType.Warning
                    text: {
                        switch (root.wifiBlockedReason) {
                        case "firewall_missing":
                            return KI18n.i18n("No firewall service that KuickShare can open a port in was found. The transfer continues over Bluetooth, which is very slow");
                        case "wifi_in_use":
                            return KI18n.i18n("To keep this system on its trusted Wi-Fi network, the transfer continues over Bluetooth, which is very slow. Connect the other device to the same network to send faster");
                        }
                        // An unknown code is taken as a refusal.
                        return KI18n.i18n("The firewall did not allow the Wi-Fi link. The transfer continues over Bluetooth, which is very slow");
                    }
                    actions: [
                        Kirigami.Action {
                            visible: root.wifiBlockedReason !== "wifi_in_use"
                            text: KI18n.i18nc("@action:button", "Allow for This Session…")
                            icon.name: "security-medium"
                            enabled: root.core.connected
                            onTriggered: wifiConsentDialog.open()
                        }
                    ]
                }
            }
        }
    }

    Kirigami.Action {
        id: settingsAction
        text: KI18n.i18nc("@action:inmenu", "Preferences")
        icon.name: "configure"
        shortcut: "Ctrl+,"
        onTriggered: root.show("settings")
    }
    Kirigami.Action {
        id: shortcutsAction
        text: KI18n.i18nc("@action:inmenu", "Shortcuts")
        icon.name: "input-keyboard-symbolic"
        shortcut: "Ctrl+?"
        onTriggered: shortcutsDialog.open()
    }
    Kirigami.Action {
        id: helpAction
        text: KI18n.i18nc("@action:inmenu", "Help")
        icon.name: "help-contents"
        shortcut: "Ctrl+H"
        onTriggered: root.show("help")
    }
    Kirigami.Action {
        id: aboutAction
        text: KI18n.i18nc("@action:inmenu", "About")
        icon.name: "help-about-symbolic"
        onTriggered: aboutDialog.open()
    }
    QQC2.Menu {
        id: moreMenu

        parent: root.contentItem
        x: parent.width - width - Kirigami.Units.largeSpacing
        y: Kirigami.Units.smallSpacing

        QQC2.MenuItem {
            action: settingsAction
        }
        QQC2.MenuItem {
            action: shortcutsAction
        }
        QQC2.MenuItem {
            action: helpAction
        }
        QQC2.MenuItem {
            action: aboutAction
        }
    }

    Component {
        id: sendPage
        SendPage {
            core: root.core
            files: root.outgoingFiles
            dragging: dropArea.containsDrag
            onFilesAdded: urls => root.addFiles(urls)
            onFileRemoved: path => root.outgoingFiles = root.outgoingFiles.filter(p => p !== path)
            onFilesCleared: root.outgoingFiles = []
            draft: root.outgoingText
            onDraftEdited: text => root.outgoingText = text
            onShowHelpRequested: root.show("help")
            onSent: deviceId => {
                root.pendingSendId = deviceId;
                root.show("transfers");
            }
        }
    }
    Component {
        id: transfersPage
        TransfersPage {
            core: root.core
            toasts: toastStack
        }
    }
    Component {
        id: settingsPage
        SettingsPage {
            core: root.core
            onBackToTabRequested: root.show(root.currentTab)
        }
    }
    ShortcutsDialog {
        id: shortcutsDialog
    }
    TrustNetworkDialog {
        id: trustDialog
        core: root.core
    }
    AboutDialog {
        id: aboutDialog
        core: root.core
    }

    Component {
        id: helpPage
        HelpPage {
            core: root.core
            onBackToTabRequested: root.show(root.currentTab)
        }
    }

    // Keyboard shortcuts (the tabs have theirs on the actions above). They are listed in Help.
    Shortcut {
        sequence: "Ctrl+Shift+/"
        onActivated: shortcutsDialog.open()
    }
    Shortcut {
        sequence: "F1"
        onActivated: root.show("help")
    }
    // Not on the tabs' actions: a checkable action's shortcut toggles it, and an open layer would leave its tab unchecked.
    Shortcut {
        sequence: "Ctrl+1"
        onActivated: root.show("send")
    }
    Shortcut {
        sequence: "Ctrl+2"
        onActivated: root.show("transfers")
    }
    Shortcut {
        sequence: StandardKey.Open
        onActivated: {
            root.show("send");
            // The page may have just been created: ask it once it exists.
            Qt.callLater(() => (root.pageStack.currentItem as SendPage)?.openFileDialog());
        }
    }
    // On the Send page, pasting anywhere (outside the text box, which has its own) adds what is on the clipboard.
    Shortcut {
        sequences: [StandardKey.Paste]
        enabled: root.currentPage === "send"
        onActivated: root.pasteClipboard()
    }
    Shortcut {
        sequence: "Ctrl+L"
        onActivated: {
            root.outgoingFiles = [];
            root.outgoingText = "";
        }
    }
    Shortcut {
        sequences: [StandardKey.Close]
        onActivated: root.close()
    }
    // Not in the menu (the HIG keeps Quit out of the hamburger menu); the tray menu has its own.
    Shortcut {
        sequences: [StandardKey.Quit]
        onActivated: root.requestQuit()
    }

    ToastStack {
        id: toastStack
        core: root.core
        onDetailsRequested: id => root.showTransfer(id)
    }

    Kirigami.PromptDialog {
        id: wifiConsentDialog
        title: KI18n.i18n("Allow the hotspot without a firewall rule?")
        subtitle: KI18n.i18n("Until KuickShare is closed, the device that joins the hotspot can reach every service on this system. This applies to the next transfer, not to the one in progress")
        // The accepting button is named after what it does, so the footer is made of actions.
        standardButtons: Kirigami.Dialog.NoButton
        customFooterActions: [
            // The explicit consent, valid for this session only.
            Kirigami.Action {
                text: KI18n.i18nc("@action:button", "Allow")
                icon.name: "security-medium"
                onTriggered: {
                    // Turned off meanwhile: the consent must not turn it on again.
                    if (root.core.wifiUpgrade) {
                        root.core.requestWifiUpgrade(true, true);
                    }
                    wifiBlockedBox.visible = false;
                    wifiConsentDialog.close();
                }
            },
            Kirigami.Action {
                text: KI18n.i18nc("@action:button", "Cancel")
                icon.name: "dialog-cancel"
                onTriggered: wifiConsentDialog.close()
            }
        ]
    }

    DropArea {
        id: dropArea
        anchors.fill: parent
        onDropped: drop => {
            if (!drop.hasUrls) {
                return;
            }
            const urls = drop.urls.map(url => url.toString());
            if (urls.length > 0 && urls.every(url => /^https?:\/\//i.test(url)) && root.outgoingFiles.length === 0) {
                // Web links, not files: they go to the text box, after what is already there. QUrl would hand back the decoded form, so the raw list of the drag is preferred.
                const raw = drop.getDataAsString("text/uri-list").split(/\r?\n/).map(line => line.trim()).filter(line => /^https?:\/\/\S+$/i.test(line));
                const links = (raw.length === urls.length ? raw : urls).join("\n");
                root.outgoingText = root.outgoingText.length > 0 ? root.outgoingText + "\n" + links : links;
            } else {
                root.addFiles(drop.urls);
            }
            root.show("send");
        }
    }

    // Asked once the service is up, because "Not Now" changes one of its settings.
    Connections {
        target: root.core
        enabled: root.askIntegration
        function onConnectedChanged() {
            if (root.core.connected) {
                root.askIntegration = false;
                integrationBox.visible = true;
            }
        }
    }

    Component.onCompleted: {
        // A page shown right after creation (tray actions) wins over the start page.
        Qt.callLater(() => {
            if (currentPage === "") {
                show(startPage);
            }
        });
        if (askIntegration && core.connected) {
            askIntegration = false;
            integrationBox.visible = true;
        }
    }
}
