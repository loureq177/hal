import ".."
import QtQuick
import QtQuick.Effects
import QtQuick.Shapes

// A card's face with Hyprland's corners: rounding.power shapes them as it does the
// windows' (2 is a circle's arc). Each corner is one cubic through the curve's middle.
// Set `shadow: true` to paint a matched RectangularShadow behind the shape.
Item {
	id: root

	property color color: Theme.surface
	property color borderColor: Theme.border
	property real borderWidth: Theme.borderSize
	property real radius: Theme.roundingShown
	property real power: Theme.ui.rounding.power ?? 2
	property bool shadow: false
	property real shadowBlur: 32
	property real shadowOffsetY: 8
	property real shadowOpacity: 0.45
	property bool shadowClipBottom: false

	RectangularShadow {
		visible: root.shadow
		x: 0
		y: 0
		width: root.width
		height: root.shadowClipBottom && root.parent && root.parent.parent
			? Math.max(0, root.height - Math.max(0, root.parent.y + root.height + offset.y + blur - root.parent.parent.height))
			: root.height
		radius: root.radius
		offset.y: root.shadowOffsetY
		blur: root.shadowBlur
		color: Theme.alpha(Theme.shadow, root.shadowOpacity)
	}

	Shape {
		anchors.fill: parent
		z: 1
		preferredRendererType: Shape.CurveRenderer

		ShapePath {
			fillColor: root.color
			strokeColor: root.borderWidth > 0 ? root.borderColor : "transparent"
			strokeWidth: root.borderWidth
			joinStyle: ShapePath.RoundJoin

			PathSvg {
				path: Theme.squirclePath(root.width, root.height, root.radius, root.power, root.borderWidth / 2)
			}
		}
	}
}
