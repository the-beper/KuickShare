import QtQuick
import QtQuick.Controls as QQC2
import QtQuick.Layouts
import org.kde.kirigami as Kirigami
import org.kde.ki18n

// The title bar of a page the menu opens (Preferences, Help): it stays above the content that scrolls, since nothing else names the page (it has no tab, and the window title is the app name alone), and its button goes back to the tab the page was opened from.
QQC2.ToolBar {
    id: bar

    required property string title

    signal backRequested

    position: QQC2.ToolBar.Header
    // As tall as the tab bar above it; the button sets the height.
    topPadding: 0
    bottomPadding: 0

    contentItem: RowLayout {
        spacing: Kirigami.Units.smallSpacing

        QQC2.ToolButton {
            id: back

            text: KI18n.i18nc("@action:button", "Back")
            // The icon Kirigami's own page header uses, mirrored for right-to-left layouts.
            icon.name: LayoutMirroring.enabled ? "go-previous-symbolic-rtl" : "go-previous-symbolic"
            // Only the icon; the text is for screen readers and the tooltip.
            display: QQC2.AbstractButton.IconOnly
            QQC2.ToolTip.text: text
            QQC2.ToolTip.visible: hovered || visualFocus
            QQC2.ToolTip.delay: Kirigami.Units.toolTipDelay
            onClicked: bar.backRequested()
        }
        Kirigami.Heading {
            level: 1
            type: Kirigami.Heading.Primary
            text: bar.title
            elide: Text.ElideRight
            Layout.fillWidth: true
        }
    }
}
