import SwiftUI

struct MainToolbarLabel: View {
    let title: LocalizedStringKey
    let systemImage: String

    init(_ title: LocalizedStringKey, systemImage: String) {
        self.title = title
        self.systemImage = systemImage
    }

    var body: some View {
        Label {
            Text(title)
        } icon: {
            // Scale the drawn symbol while SwiftUI lays out the native toolbar control.
            Image(systemName: systemImage).scaleEffect(0.8)
        }
    }
}
