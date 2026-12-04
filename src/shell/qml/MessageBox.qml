import QtQuick
import org.kde.kirigami as Kirigami

// An InlineMessage whose icon is vertically centered on its text, except when the actions wrap below it: the box center then falls between text and buttons, so the icon goes next to the first line. Kirigami does this through the "multi-line" state of the icon; here that state is bound to the content item's atBottom and is off otherwise, which leaves the "single-line" fallback (center). Relies on Kirigami internals: the icon is the only child with two states (the label has a "multi-line" state of its own that must stay), and atBottom exists (if Kirigami drops it, the icon stays centered).
// Message texts never end with a period.
Kirigami.InlineMessage {
    visible: true // hidden by default

    Component.onCompleted: {
        const content = contentItem;
        // The icon has a smallSpacing margin of its own at its side and the top; wrapped buttons, at the bottom and the other side (the right, mirrored in right-to-left layouts), get the same.
        const bottom = bottomPadding;
        const left = leftPadding;
        const right = rightPadding;
        const extra = () => content.atBottom === true ? Kirigami.Units.smallSpacing : 0;
        bottomPadding = Qt.binding(() => bottom + extra());
        leftPadding = Qt.binding(() => left + (mirrored ? extra() : 0));
        rightPadding = Qt.binding(() => right + (mirrored ? 0 : extra()));
        for (const item of content.children) {
            if (item.states && item.states.length === 2 && item.states[0].name === "multi-line")
                item.states[0].when = Qt.binding(() => content.atBottom === true);
        }
    }
}
