import SwiftUI

/// The logo of `docs/logo/u-voice.svg`: a white u with a voice in it, on blue. Red while something records.
struct Logo: View {
    var size: CGFloat
    var isRecording = false

    var body: some View {
        Canvas { context, space in
            // The drawing is on 1024 by 1024, its square from 100 to 924.
            let scale = space.width / 824
            context.scaleBy(x: scale, y: scale)
            context.translateBy(x: -100, y: -100)
            let square = Path(roundedRect: CGRect(x: 100, y: 100, width: 824, height: 824), cornerRadius: 190)
            context.fill(
                square,
                with: .linearGradient(
                    Gradient(colors: isRecording ? [Self.redTop, Self.redEnd] : [Self.blueTop, Self.blueEnd]),
                    startPoint: CGPoint(x: 512, y: 100), endPoint: CGPoint(x: 512, y: 924)))
            var u = Path()
            u.move(to: CGPoint(x: 322, y: 322))
            u.addLine(to: CGPoint(x: 322, y: 506))
            u.addArc(
                center: CGPoint(x: 512, y: 506), radius: 190, startAngle: .degrees(180), endAngle: .degrees(0),
                clockwise: true)
            u.addLine(to: CGPoint(x: 702, y: 322))
            context.stroke(u, with: .color(.white), style: StrokeStyle(lineWidth: 76, lineCap: .round, lineJoin: .round))
            for bar in [
                CGRect(x: 403, y: 388, width: 50, height: 104), CGRect(x: 487, y: 322, width: 50, height: 236),
                CGRect(x: 571, y: 365, width: 50, height: 150),
            ] {
                context.fill(
                    Path(roundedRect: bar, cornerRadius: 25), with: .color(isRecording ? Self.redVoice : Self.blueVoice))
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }

    private static let blueTop = Color(red: 0x6A / 255, green: 0xA8 / 255, blue: 0xFB / 255)
    private static let blueEnd = Color(red: 0x27 / 255, green: 0x66 / 255, blue: 0xDC / 255)
    private static let blueVoice = Color(red: 0xCF / 255, green: 0xE2 / 255, blue: 1)
    private static let redTop = Color(red: 1, green: 0x7A / 255, blue: 0x62 / 255)
    private static let redEnd = Color(red: 0xD9 / 255, green: 0x2F / 255, blue: 0x1C / 255)
    private static let redVoice = Color(red: 1, green: 0xDA / 255, blue: 0xD3 / 255)
}

/// The logo with the name beside it, "uxie" in blue.
struct Brand: View {
    var body: some View {
        HStack(spacing: 9) {
            Logo(size: 32)
            Text("\(Text("uxie").foregroundStyle(Self.blue))transcribe")
                .font(.system(size: 20, weight: .semibold)).tracking(-0.6)
                .foregroundStyle(Color.ink)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("uxietranscribe")
    }

    /// Dark enough to read on the sky.
    private static let blue = Color(red: 0x1F / 255, green: 0x55 / 255, blue: 0xC4 / 255)
}
