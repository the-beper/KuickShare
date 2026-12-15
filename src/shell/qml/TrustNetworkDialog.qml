pragma ComponentBehavior: Bound

import QtQuick
import QtQuick.Layouts
import org.kde.kirigami as Kirigami
import org.kde.ki18n

// Asks before the core trusts the current network for receiving. The network is the one shown when the dialog opened: if another one is current by the time the user answers, the core refuses and says so.
Kirigami.PromptDialog {
    id: dialog

    required property var core
    // The fixed port could not be bound when sharing started, so the core listens on another one: it refuses Trust until the port is changed.
    readonly property bool portTaken: core.staticPort > 0 && core.lanReceive.port > 0 && core.lanReceive.port !== core.staticPort

    property string uuid: ""
    property string network: ""
    property bool wired: false
    // The port Trust opens; 0 while the port is random, which Trust replaces with a fixed one that only the core can choose.
    property int port: 0

    function ask(): void {
        const lan = core.lanReceive;
        uuid = lan.uuid;
        network = lan.network;
        wired = lan.wired === true;
        port = core.staticPort;
        open();
    }

    title: KI18n.i18nc("@title:window", "Trust “%1”?", network)
    // A port number, not a quantity: passed as text so that it gets no digit grouping.
    subtitle: port > 0 ? KI18n.i18n("Devices on this network will be able to send files to this system. KuickShare moves the network to the firewall’s Home zone and opens TCP ports %1 and 47891 (used by paired systems) there. Trust only a network you control, not one in a café, hotel or office. “Stop Trusting This Network” in Preferences moves it to the Public zone. A password prompt may follow", String(port)) : KI18n.i18n("Devices on this network will be able to send files to this system. KuickShare moves the network to the firewall’s Home zone, sets a fixed transfer port and opens that port and TCP port 47891 (used by paired systems) there. Trust only a network you control, not one in a café, hotel or office. “Stop Trusting This Network” in Preferences moves it to the Public zone. A password prompt may follow")
    // The accepting button is named after what it does, so the footer is made of actions.
    standardButtons: Kirigami.Dialog.NoButton

    customFooterActions: [
        Kirigami.Action {
            text: KI18n.i18nc("@action:button", "Trust")
            icon.name: "security-high-symbolic"
            onTriggered: {
                dialog.core.trustNetwork(dialog.uuid, true);
                dialog.close();
            }
        },
        Kirigami.Action {
            text: KI18n.i18nc("@action:button", "Cancel")
            icon.name: "dialog-cancel"
            onTriggered: dialog.close()
        }
    ]

    MessageBox {
        visible: dialog.wired
        type: Kirigami.MessageType.Warning
        text: KI18n.i18n("Every wired connection uses the profile “%1”, so trusting it trusts every wired network", dialog.network)
        Layout.fillWidth: true
        Layout.topMargin: Kirigami.Units.largeSpacing
    }
}
