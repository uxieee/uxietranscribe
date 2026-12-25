import SwiftUI

/// One quiet line about a newer version, with Download. It only says so: nothing opens or takes the keyboard.
struct UpdateLine: View {
    let version: String
    let download: @MainActor () -> Void

    var body: some View {
        HStack(spacing: 11) {
            Image(systemName: "arrow.down.circle").font(.system(size: 15)).foregroundStyle(Color.sub)
                .accessibilityHidden(true)
            Text("Version \(version) is available").fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
            Button("Download") { download() }.buttonStyle(.app).fixedSize()
        }
        .font(.system(size: 14))
        .frame(minHeight: 48)
    }
}
