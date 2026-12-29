import AVFoundation
import SwiftUI

/// Drag inside the box to move it, or drag a corner to resize it.
struct CropEditor: View {
    @ObservedObject var model: PhoneModel
    @State private var dragStart: CGRect?

    var body: some View {
        GeometryReader { geo in
            let picture = AVMakeRect(aspectRatio: CGSize(width: model.pictureAspect, height: 1),
                                     insideRect: AVMakeRect(aspectRatio: CGSize(width: 16, height: 9),
                                                            insideRect: CGRect(origin: .zero, size: geo.size)))
            if let draft = model.cropDraft {
                let box = CGRect(x: picture.minX + draft.minX * picture.width, y: picture.minY + draft.minY * picture.height,
                                 width: draft.width * picture.width, height: draft.height * picture.height)
                Path { $0.addRect(picture); $0.addRect(box) }
                    .fill(.black.opacity(0.55), style: FillStyle(eoFill: true))
                    .allowsHitTesting(false)
                Rectangle().strokeBorder(.white, lineWidth: 1.5)
                    .contentShape(Rectangle())
                    .frame(width: box.width, height: box.height)
                    .position(x: box.midX, y: box.midY)
                    .gesture(drag(picture) { Crop.moved($0, dx: $1, dy: $2) })
                ForEach(0..<4, id: \.self) { corner in
                    let right = corner % 2 == 1, bottom = corner >= 2
                    Circle().fill(.white).frame(width: 14, height: 14)
                        .frame(width: 32, height: 32)
                        .contentShape(Rectangle())
                        .position(x: right ? box.maxX : box.minX, y: bottom ? box.maxY : box.minY)
                        .gesture(drag(picture) {
                            Crop.resized($0, right: right, bottom: bottom, dx: $1, dy: $2,
                                         shape: model.cropShape, pictureAspect: model.pictureAspect)
                        })
                }
            }
        }
    }

    private func drag(_ picture: CGRect, _ change: @escaping (CGRect, Double, Double) -> CGRect) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .global)
            .onChanged { value in
                guard let start = dragStart ?? model.cropDraft else { return }
                dragStart = start
                model.cropDraft = change(start, value.translation.width / picture.width,
                                         value.translation.height / picture.height)
            }
            .onEnded { _ in dragStart = nil }
    }
}
