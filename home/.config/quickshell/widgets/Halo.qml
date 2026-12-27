import ".."
import QtQuick
import QtQuick.Effects

// Soft glow of Theme.bgMain painted behind `source` so text and icons stay readable on any
// wallpaper without routing them through MultiEffect's padded proxy FBO (which resamples
// and smudges foreground content at fractional display scales).
MultiEffect {
	property bool active: true

	z: -1
	visible: active && source !== null && source.visible && source.opacity > 0.01 && width > 0 && height > 0
	opacity: source ? source.opacity : 0
	colorization: 1.0
	colorizationColor: Theme.bgMain
	shadowEnabled: true
	shadowColor: Theme.bgMain
	shadowOpacity: 1.0
	shadowBlur: 0.6
	blurMax: 8
	shadowHorizontalOffset: 0
	shadowVerticalOffset: 0
}
