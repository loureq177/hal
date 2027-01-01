import ".."
import QtQuick
import QtQuick.Layouts

// What shows where a list has nothing: an icon and a line, the same in every panel.
ColumnLayout {
	property string icon: ""
	property string text: ""

	spacing: 10

	LineIcon {
		visible: parent.icon !== ""
		Layout.alignment: Qt.AlignHCenter
		name: parent.icon
		size: 44
		color: Theme.textMuted
	}

	StyledText {
		Layout.alignment: Qt.AlignHCenter
		Layout.maximumWidth: parent.parent ? Math.max(120, parent.parent.width - 32) : 320
		text: parent.text
		font.bold: true
		color: Theme.textDim
		wrapMode: Text.Wrap
		horizontalAlignment: Text.AlignHCenter
	}
}
