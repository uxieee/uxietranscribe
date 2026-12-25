import AppKit

/// The logo in the menu bar, in colour: blue, and red while something records. Its u is drawn larger in the
/// tile than on the app's icon, and where a point is one pixel only the middle bar stays.
enum MenuBarIcon {
    static func image(isRecording: Bool) -> NSImage {
        let image = NSImage(size: CGSize(width: 18, height: 18), flipped: true) { rect in
            guard let context = NSGraphicsContext.current?.cgContext else { return false }
            let pixels = abs(context.ctm.a)
            // The drawing of `docs/logo/u-voice.svg`: on 1024 by 1024, its square from 100 to 924.
            context.scaleBy(x: rect.width / 824, y: rect.height / 824)
            context.translateBy(x: -100, y: -100)

            context.saveGState()
            context.addPath(
                CGPath(
                    roundedRect: CGRect(x: 100, y: 100, width: 824, height: 824), cornerWidth: 190, cornerHeight: 190,
                    transform: nil))
            context.clip()
            let colours = (isRecording ? [(0xFF7A62), (0xD92F1C)] : [(0x6AA8FB), (0x2766DC)]).map { colour($0) }
            if let gradient = CGGradient(colorsSpace: nil, colors: colours as CFArray, locations: nil) {
                context.drawLinearGradient(gradient, start: CGPoint(x: 512, y: 100), end: CGPoint(x: 512, y: 924), options: [])
            }
            context.restoreGState()

            // The u and its bars, a quarter larger about their own middle.
            context.translateBy(x: 512, y: 512)
            context.scaleBy(x: 1.25, y: 1.25)
            context.translateBy(x: -512, y: -509)
            context.setStrokeColor(colour(0xFFFFFF))
            context.setLineWidth(76)
            context.setLineCap(.round)
            context.setLineJoin(.round)
            context.move(to: CGPoint(x: 322, y: 322))
            context.addLine(to: CGPoint(x: 322, y: 506))
            context.addArc(center: CGPoint(x: 512, y: 506), radius: 190, startAngle: .pi, endAngle: 0, clockwise: true)
            context.addLine(to: CGPoint(x: 702, y: 322))
            context.strokePath()

            context.setFillColor(colour(isRecording ? 0xFFDAD3 : 0xCFE2FF))
            let sides = [CGRect(x: 403, y: 388, width: 50, height: 104), CGRect(x: 571, y: 365, width: 50, height: 150)]
            for bar in [CGRect(x: 487, y: 322, width: 50, height: 236)] + (pixels > 1 ? sides : []) {
                context.addPath(CGPath(roundedRect: bar, cornerWidth: 25, cornerHeight: 25, transform: nil))
            }
            context.fillPath()
            return true
        }
        image.isTemplate = false
        return image
    }

    private static func colour(_ hex: Int) -> CGColor {
        CGColor(
            srgbRed: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255,
            alpha: 1)
    }
}
