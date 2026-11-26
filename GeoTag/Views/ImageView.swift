import ImageData
import SwiftUI
import UDF

struct ImageView: View {
    @Environment(GeoTagStore.self) var store
    @Environment(\.displayScale) var displayScale
    @State private var thumbnail: Image?

    var body: some View {
        Group {
            if let image = thumbnail {
                image.resizable().scaledToFit()
            } else {
                Image(systemName: "photo")
                    .font(.system(size: 96))
                    .opacity(0.18)
            }
        }
        .padding()
        .task(id: store.mostSelected) {
            guard let id = store.mostSelected else {
                thumbnail = nil
                return
            }
            if let cached = store[id].thumbnail {
                thumbnail = cached
                return
            }
            let loaded = await store[id].makeThumbnail(scale: displayScale)
            // The selection may have moved on while the thumbnail was
            // being made; only display and cache it if this image is
            // still the most selected.
            guard store.mostSelected == id else { return }
            thumbnail = loaded
            store.send(.newThumbnail(id, loaded), undoable: false)
        }
    }
}

#Preview(traits: .store) {
    ImageView()
        .frame(width: 400, height: 300)
}

#Preview("image", traits: .select(11)    ) {
    ImageView()
        .frame(width: 400, height: 300)
}
