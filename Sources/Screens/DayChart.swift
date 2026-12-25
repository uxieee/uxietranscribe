import SwiftUI

/// One bar per day, with its number above and weekday below. The last day is today, in ink.
struct DayChart: View {
    let days: [(day: Date, value: Int)]
    /// Of the tallest bar. Nil takes all the room there is.
    var height: CGFloat?
    /// The bars rise when this turns true, one after the other.
    var isUp = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let most = max(days.map(\.value).max() ?? 0, 1)
        HStack(alignment: .bottom, spacing: height == nil ? 18 : 8) {
            ForEach(Array(days.enumerated()), id: \.offset) { offset, item in
                let isToday = offset == days.count - 1
                VStack(spacing: 0) {
                    GeometryReader { space in
                        // The number sits on its bar.
                        let room = max(0, space.size.height - 28)
                        let tall = max(3, (CGFloat(item.value) / CGFloat(most) * room).rounded())
                        VStack(spacing: 6) {
                            Spacer(minLength: 0)
                            Text(item.value.formatted()).lineLimit(1).minimumScaleFactor(0.7)
                                .fixedSize(horizontal: false, vertical: true)
                            UnevenRoundedRectangle(
                                topLeadingRadius: 12, bottomLeadingRadius: 5, bottomTrailingRadius: 5,
                                topTrailingRadius: 12
                            )
                            .fill(
                                LinearGradient(
                                    colors: isToday ? [Self.todayTop, Self.todayEnd] : [Self.top, Self.end],
                                    startPoint: .top, endPoint: .bottom)
                            )
                            .frame(height: tall)
                            .scaleEffect(y: isUp || reduceMotion ? 1 : 0.02, anchor: .bottom)
                            .animation(reduceMotion ? nil : Motion.bar(offset), value: isUp)
                        }
                    }
                    .padding(.bottom, 9)
                    if isToday { Text("Today") } else { Text(item.day, format: .dateTime.weekday(.abbreviated)) }
                }
                .font(.number(height == nil ? 14 : 11, isToday ? .semibold : .medium))
                .foregroundStyle(isToday ? Color.ink : .sub)
                .frame(maxWidth: .infinity)
                .accessibilityElement(children: .combine)
            }
        }
        .frame(height: height.map { $0 + 46 })
    }

    private static let top = Color(red: 0xB5 / 255, green: 0xD5 / 255, blue: 0xFD / 255)
    private static let end = Color(red: 0x86 / 255, green: 0xB8 / 255, blue: 0xF7 / 255)
    private static let todayTop = Color(red: 0x34 / 255, green: 0x50 / 255, blue: 0x86 / 255)
    private static let todayEnd = Color(red: 0x0B / 255, green: 0x18 / 255, blue: 0x30 / 255)
}
