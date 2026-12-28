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

	// The stroke is centred on the path: half of it in from the edge.
	readonly property real i: borderWidth / 2
	readonly property real r: Math.max(0, Math.min(radius, width / 2, height / 2) - i)
	// The handle that puts the cubic's midpoint on |x|^p + |y|^p = 1.
	readonly property real k: Theme.squircleHandle(r, power)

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

			startX: root.i + root.r
			startY: root.i

			PathLine { x: root.width - root.i - root.r; y: root.i }
			PathCubic {
				x: root.width - root.i; y: root.i + root.r
				control1X: root.width - root.i - root.k; control1Y: root.i
				control2X: root.width - root.i; control2Y: root.i + root.k
			}
			PathLine { x: root.width - root.i; y: root.height - root.i - root.r }
			PathCubic {
				x: root.width - root.i - root.r; y: root.height - root.i
				control1X: root.width - root.i; control1Y: root.height - root.i - root.k
				control2X: root.width - root.i - root.k; control2Y: root.height - root.i
			}
			PathLine { x: root.i + root.r; y: root.height - root.i }
			PathCubic {
				x: root.i; y: root.height - root.i - root.r
				control1X: root.i + root.k; control1Y: root.height - root.i
				control2X: root.i; control2Y: root.height - root.i - root.k
			}
			PathLine { x: root.i; y: root.i + root.r }
			PathCubic {
				x: root.i + root.r; y: root.i
				control1X: root.i; control1Y: root.i + root.k
				control2X: root.i + root.k; control2Y: root.i
			}
		}
	}
}
