pragma ComponentBehavior: Bound
import ".."
import "."
import Quickshell.Services.Notifications
import Quickshell.Widgets
import QtQuick
import QtQuick.Layouts

// A delegate for Notifications.history and .toasts: the properties are the
// rows' roles (see Notifications.row()).
Rectangle {
	id: root

	required property int nid
	required property string appName
	required property string summary
	required property string body
	required property string image
	required property string appIcon
	required property string desktopEntry
	required property var actions
	required property double time
	required property int urgency

	readonly property bool critical: urgency === NotificationUrgency.Critical
	property bool isSelected: false
	property bool isToast: false
	property bool expanded: false
	property int toastTimeout: 0
	property double toastShownAt: 0
	property bool toastHeld: false
	property bool leaving: false
	property real expiry: 1
	readonly property bool timed: isToast && toastTimeout > 0 && !critical
	readonly property bool expandable: !isToast && (bodyText.truncated || expanded)
	readonly property bool hovered: hover.hovered
	readonly property color accentTone: critical ? Theme.critical : Theme.accentBlue
	readonly property string appIconPath: Notifications.appIconFor(desktopEntry, appName, appIcon)

	// The image hint, else a file passed as the app icon (e.g. `notify-send -i screenshot.png`);
	// theme icons and SVGs are skipped.
	function pictureUrl(raw: string): string {
		var pic = (raw || "").trim();
		if (pic.startsWith("data:") || pic.startsWith("http:") || pic.startsWith("https:") || pic.startsWith("image://qsimage/"))
			return pic;
		if (pic.startsWith("image://icon//") || pic.startsWith("image://icon/file://"))
			pic = pic.slice("image://icon/".length);
		if ((!pic.startsWith("/") && !pic.startsWith("file:")) || pic.includes("/icons/") || pic.includes("/pixmaps/") || pic.endsWith(".svg"))
			return "";
		return pic.startsWith("/") ? "file://" + pic : pic;
	}

	readonly property string picSource: pictureUrl(image) || pictureUrl(appIcon)
	readonly property bool hasPicture: picSource !== "" && picImg.status !== Image.Error
	readonly property bool pictureLoading: picSource !== "" && picImg.status === Image.Loading
	// Synced imperatively from picImg.sourceSize so switching fillMode never loops bigPicture.
	property size picNatural: Qt.size(0, 0)
	readonly property real picAspect: picNatural.height > 0 ? picNatural.width / picNatural.height : 1
	// A screenshot, wide or tall, shows whole below the text; avatars stay a 52px square beside it.
	readonly property bool bigPicture: hasPicture && picNatural.width > 0 && (picAspect >= 1.2 || Math.max(picNatural.width, picNatural.height) > 256)
	readonly property int sidePicSize: hasPicture && picNatural.width > 0 && !bigPicture ? 52 : 0

	readonly property bool hasHeader: isToast
	readonly property bool hasTitle: summary !== "" || !isToast
	readonly property string cleanBody: body.trim().replace(/\n\s*\n+/g, "\n")
	readonly property bool hasBody: cleanBody !== ""
	// Center passes a plain JS array (copyActions); toasts pass a ListModel role.
	readonly property int actionCount: root.actions?.count ?? root.actions?.length ?? 0
	readonly property var actionList: {
		if (!root.actions || actionCount <= 0)
			return [];
		if (Array.isArray(root.actions))
			return root.actions;
		var out = [];
		for (var i = 0; i < actionCount; i++) {
			var a = root.actions.get(i);
			if (a)
				out.push({ identifier: a.identifier, text: a.text });
		}
		return out;
	}

	signal activated()
	signal dismissed()

	function syncExpiry(): void {
		expiryAnim.stop();
		if (!timed || leaving) return;
		if (hovered || toastHeld) {
			if (expiry < 1) { expiryAnim.easing.type = Easing.OutCubic; expiryAnim.duration = Theme.animFast; expiryAnim.to = 1; expiryAnim.start(); }
			return;
		}
		var left = Math.max(0, toastTimeout - (toastShownAt > 0 ? Math.max(0, Date.now() - toastShownAt) : 0));
		expiry = Math.min(1, left / toastTimeout);
		if (left > 0) { expiryAnim.easing.type = Easing.Linear; expiryAnim.duration = left; expiryAnim.to = 0; expiryAnim.start(); }
	}
	onTimedChanged: syncExpiry(); onToastShownAtChanged: syncExpiry(); onHoveredChanged: syncExpiry(); onToastHeldChanged: syncExpiry(); onLeavingChanged: syncExpiry()
	Component.onCompleted: syncExpiry()
	NumberAnimation { id: expiryAnim; target: root; property: "expiry" }

	implicitHeight: cardCol.implicitHeight + Theme.notifPadV * 2 + (timed ? 5 : 0)
	readonly property color toastBase: hovered ? Theme.surfaceHover : Theme.surface
	readonly property color face: isToast ? (critical ? Qt.tint(toastBase, Theme.tint(Theme.critical)) : toastBase) : critical ? Theme.tint(Theme.critical) : Theme.raised
	readonly property color edge: critical ? Theme.alpha(Theme.critical, isToast ? (hovered ? 0.85 : 0.65) : 0.5)
		: isToast ? (hovered ? Theme.tintBorder(Theme.accentBlue) : Theme.tileBorderHover) : Theme.tileBorder
	color: isToast ? "transparent" : face
	border.color: isToast ? "transparent" : edge
	border.width: isToast ? 0 : Theme.hairline
	radius: Theme.roundingElement
	clip: !isToast

	Behavior on color { ColorAnimation { duration: Theme.animFast } }
	Behavior on border.color { ColorAnimation { duration: Theme.animFast } }

	Squircle {
		visible: root.isToast; anchors.fill: parent; z: -1
		radius: Theme.roundingWindow; shadow: true; shadowOffsetY: 8; shadowBlur: 24; shadowOpacity: 0.48
		color: root.face; borderColor: root.edge; borderWidth: Math.max(Theme.hairline, Theme.borderSize)
		Behavior on color { ColorAnimation { duration: Theme.animFast } }
		Behavior on borderColor { ColorAnimation { duration: Theme.animFast } }
	}

	Rectangle {
		visible: root.critical; width: 3; radius: 1.5; color: Theme.critical
		anchors { left: parent.left; top: parent.top; bottom: parent.bottom; leftMargin: root.isToast ? 6 : 5; topMargin: 12; bottomMargin: 12 }
	}

	ListHighlight { selected: root.isSelected && !root.isToast }
	HoverHandler { id: hover }

	MouseArea {
		id: hoverArea
		anchors.fill: parent; hoverEnabled: true; cursorShape: Qt.PointingHandCursor
		acceptedButtons: root.isToast ? (Qt.LeftButton | Qt.RightButton | Qt.MiddleButton) : Qt.LeftButton
		onClicked: mouse => (root.isToast && mouse.button !== Qt.LeftButton) ? root.dismissed() : root.activated()
	}

	ColumnLayout {
		id: cardCol
		anchors { left: parent.left; right: parent.right; top: parent.top; leftMargin: Theme.notifPadH + (root.critical ? 5 : 0); rightMargin: Theme.notifPadH; topMargin: Theme.notifPadV }
		spacing: 8

		RowLayout {
			Layout.fillWidth: true; Layout.rightMargin: closeBtn.width + 8; spacing: 8; visible: root.hasHeader

			Rectangle {
				Layout.preferredWidth: 24; Layout.preferredHeight: 24; Layout.alignment: Qt.AlignVCenter
				radius: Theme.roundingSubtle; border.width: Theme.hairline
				color: root.critical ? Theme.tint(Theme.critical) : Theme.raisedBg
				border.color: root.critical ? Theme.tintBorder(Theme.critical) : Theme.tileBorder
				AppIcon { anchors.centerIn: parent; source: root.appIconPath; lineIcon: root.critical ? "triangle-alert" : "bell"; iconSize: 15; lineSize: 13; color: root.accentTone }
			}

			StyledText {
				Layout.fillWidth: true; elide: Text.ElideRight; textFormat: Text.PlainText
				text: (root.appName || (root.critical ? "Alert" : "Notification")).toUpperCase()
				font { pixelSize: Theme.fontSizeTiny; bold: true; letterSpacing: 0.9 }
				color: root.critical ? Theme.critical : Theme.textDim
			}

			Rectangle {
				visible: root.critical || (root.timed && root.hovered); Layout.alignment: Qt.AlignVCenter
				implicitWidth: statusRow.implicitWidth + 10; implicitHeight: 18; radius: Theme.roundingSubtle
				color: Theme.tint(root.accentTone); border.width: Theme.hairline; border.color: Theme.tintBorder(root.accentTone)
				Row {
					id: statusRow; anchors.centerIn: parent; spacing: 4
					LineIcon { visible: !root.critical; anchors.verticalCenter: parent.verticalCenter; name: "pause"; size: 10; color: Theme.accentBlue }
					StyledText { anchors.verticalCenter: parent.verticalCenter; text: root.critical ? "URGENT" : "Paused"; font.pixelSize: Theme.fontSizeTiny; font.bold: true; color: root.accentTone }
				}
			}

			StyledText { visible: root.time > 0; Layout.alignment: Qt.AlignVCenter; text: Modes.clockText(root.time); tabular: true; font.pixelSize: Theme.fontSizeTiny; color: Theme.textDim }
		}

		RowLayout {
			id: contentRow
			Layout.fillWidth: true
			spacing: 12
			visible: root.sidePicSize > 0 || root.hasTitle || root.hasBody

			Item {
				id: sideSlot
				visible: root.sidePicSize > 0
				Layout.preferredWidth: root.sidePicSize
				Layout.preferredHeight: root.sidePicSize
				Layout.alignment: Qt.AlignTop
				Layout.topMargin: 2
			}

			ColumnLayout {
				Layout.fillWidth: true
				Layout.alignment: Qt.AlignVCenter
				spacing: 3

				RowLayout {
					Layout.fillWidth: true
					Layout.rightMargin: !root.hasHeader ? closeBtn.width : 0
					spacing: 8
					visible: root.hasTitle

					StyledText {
						Layout.fillWidth: true
						text: root.summary
						textFormat: Text.PlainText
						font.bold: true
						lineHeight: 1.2
						color: Theme.textStrong
						wrapMode: Text.Wrap
						maximumLineCount: 2
						elide: Text.ElideRight
					}

					StyledText {
						visible: !root.isToast && root.time > 0
						Layout.alignment: Qt.AlignTop
						Layout.topMargin: 2
						text: Modes.clockText(root.time)
						tabular: true
						font.pixelSize: Theme.fontSizeSmall
						color: Theme.textDim
					}
				}

				StyledText {
					id: bodyText
					Layout.fillWidth: true
					Layout.rightMargin: !root.hasHeader && !root.hasTitle ? closeBtn.width : 0
					text: root.cleanBody
					textFormat: Text.PlainText
					font.pixelSize: Theme.fontSizeSmall
					lineHeight: 1.32
					color: root.isToast ? Theme.alpha(Theme.textMain, 0.88) : Theme.textDim
					wrapMode: Text.Wrap
					maximumLineCount: root.expanded ? 24 : (root.isToast ? 4 : 3)
					elide: Text.ElideRight
					visible: root.hasBody
				}

				StyledText {
					visible: root.expandable
					Layout.topMargin: 2
					text: root.expanded ? "Show less" : "Show more"
					font.pixelSize: Theme.fontSizeTiny
					font.bold: true
					color: expandArea.containsMouse ? Theme.textMain : Theme.accentBlue

					MouseArea {
						id: expandArea
						anchors.fill: parent
						anchors.margins: -8
						hoverEnabled: true
						cursorShape: Qt.PointingHandCursor
						onClicked: root.expanded = !root.expanded
					}
				}
			}
		}

		// Reserves layout space below the text when the single picture switches to large mode.
		Item {
			id: bigSlot
			readonly property real shownHeight: Math.min(root.isToast ? 220 : 360, cardCol.width / root.picAspect)
			visible: root.bigPicture
			Layout.alignment: Qt.AlignHCenter
			Layout.preferredWidth: Math.min(cardCol.width, shownHeight * root.picAspect)
			Layout.preferredHeight: shownHeight
		}

		RowLayout {
			Layout.fillWidth: true
			Layout.topMargin: 2
			spacing: 8
			visible: root.actionList.length > 0

			Repeater {
				model: root.actionList

				delegate: TextButton {
					required property var modelData
					required property int index

					Layout.fillWidth: true
					Layout.preferredWidth: 1
					text: modelData.text ?? ""
					key: !root.isToast && root.isSelected && index < 9 ? String(index + 1) : ""
					accent: index === 0 && !root.critical
					danger: index === 0 && root.critical
					subtle: index > 0
					hitPadding: 4
					radius: Theme.roundingSubtle
					onClicked: Notifications.invoke(root.nid, modelData.identifier ?? "")
				}
			}
		}
	}

	// Single decoded Image: sits beside the text as a 52px avatar, or fills bigSlot for screenshots.
	ClippingRectangle {
		id: picFrame
		visible: root.hasPicture && root.picNatural.width > 0
		x: root.bigPicture ? cardCol.x + bigSlot.x : cardCol.x + contentRow.x + sideSlot.x
		y: root.bigPicture ? cardCol.y + bigSlot.y : cardCol.y + contentRow.y + sideSlot.y
		width: root.bigPicture ? bigSlot.width : root.sidePicSize
		height: root.bigPicture ? bigSlot.height : root.sidePicSize
		radius: root.bigPicture ? Theme.roundingSubtle : Math.abs(root.picAspect - 1) < 0.15 ? width / 2 : Theme.roundingSubtle
		color: root.bigPicture ? Theme.bgMain : "transparent"

		Image {
			id: picImg
			anchors.fill: parent
			source: root.picSource
			// bigSlot matches picAspect exactly, so Crop fits screenshots whole too without switching fillMode.
			fillMode: Image.PreserveAspectCrop
			asynchronous: true
			// Never cache by URL: satty overwrites the screenshot file in place, and qsimage URLs are transient.
			cache: false
			mipmap: true
			function syncNatural(): void { root.picNatural = status === Image.Ready ? sourceSize : Qt.size(0, 0); }
			onStatusChanged: syncNatural()
			onSourceChanged: syncNatural()
			Component.onCompleted: syncNatural()
		}

		Rectangle {
			anchors.fill: parent; radius: picFrame.radius; color: "transparent"; border.width: Theme.hairline
			border.color: root.critical ? Theme.tintBorder(Theme.critical) : Theme.tileBorderHover
		}
	}

	Rectangle {
		visible: root.timed; height: 2; radius: 1; color: Theme.alpha(Theme.textMain, 0.08)
		anchors { left: parent.left; right: parent.right; bottom: parent.bottom; leftMargin: Theme.notifPadH; rightMargin: Theme.notifPadH; bottomMargin: 5 }
		Rectangle {
			width: parent.width * root.expiry; height: parent.height; radius: parent.radius
			color: root.hovered ? Theme.accentBlue : Theme.alpha(Theme.accentBlue, 0.6)
			Behavior on color { ColorAnimation { duration: Theme.animFast } }
		}
	}

	IconButton {
		id: closeBtn
		anchors { top: parent.top; right: parent.right; topMargin: root.hasHeader ? Theme.notifPadV : Theme.notifPadV - 2; rightMargin: root.isToast ? Theme.notifPadH : Theme.notifPadH - 5 }
		compact: true; outlined: root.isToast && root.hovered; danger: true; hitPadding: 6; icon: "x"
		onClicked: root.dismissed()
	}
}
