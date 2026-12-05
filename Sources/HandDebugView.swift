import SwiftUI

struct HandDebugView: View {
    @ObservedObject var handTracker: HandTracker
    let onClose: () -> Void

    private let connections: [(Int, Int)] = [
        (0,1),(1,2),(2,3),(3,4),
        (0,5),(5,6),(6,7),(7,8),
        (0,9),(9,10),(10,11),(11,12),
        (0,13),(13,14),(14,15),(15,16),
        (0,17),(17,18),(18,19),(19,20),
        (5,9),(9,13),(13,17)
    ]

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if let img = handTracker.debugPreviewImage {
                GeometryReader { geo in
                    ZStack {
                        Image(uiImage: img)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(width: geo.size.width, height: geo.size.height)

                        Canvas { ctx, size in
                            let imgSize = img.size
                            let scale = min(size.width / imgSize.width, size.height / imgSize.height)
                            let drawW = imgSize.width * scale
                            let drawH = imgSize.height * scale
                            let ox = (size.width - drawW) * 0.5
                            let oy = (size.height - drawH) * 0.5

                            for hand in handTracker.debugHands {
                                let color: Color = hand.isLeft ? .cyan : .green
                                for (a, b) in connections {
                                    guard a < hand.points.count, b < hand.points.count else { continue }
                                    let pa = hand.points[a]
                                    let pb = hand.points[b]
                                    if pa.x >= 0 && pb.x >= 0 {
                                        var path = Path()
                                        path.move(to: CGPoint(x: ox + pa.x * drawW, y: oy + pa.y * drawH))
                                        path.addLine(to: CGPoint(x: ox + pb.x * drawW, y: oy + pb.y * drawH))
                                        ctx.stroke(path, with: .color(color), lineWidth: 2.5)
                                    }
                                }
                                for pt in hand.points where pt.x >= 0 {
                                    let r = CGRect(x: ox + pt.x * drawW - 4, y: oy + pt.y * drawH - 4, width: 8, height: 8)
                                    ctx.fill(Path(ellipseIn: r), with: .color(.white))
                                }
                            }
                        }
                    }
                    .frame(width: geo.size.width, height: geo.size.height)
                }
                .ignoresSafeArea()
            } else {
                Text("Waiting for landscape camera feed...")
                    .foregroundColor(.white)
            }

            VStack {
                HStack(spacing: 12) {
                    Button("Close Debug") {
                        onClose()
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(Color.red.opacity(0.85))
                    .foregroundColor(.white)
                    .cornerRadius(8)

                    Spacer()

                    HStack(spacing: 12) {
                        Text("L:\(handTracker.leftDetected ? "ON" : "-") R:\(handTracker.rightDetected ? "ON" : "-")")
                            .font(.caption.monospaced().bold())
                        ForEach(handTracker.debugHands) { h in
                            let c = h.curls.map { String(format: "%.2f", $0) }.joined(separator: " ")
                            Text("\(h.isLeft ? "L" : "R") Z:\(String(format: "%.2fm", h.depthZ)) [\(c)]")
                                .font(.caption2.monospaced())
                                .foregroundColor(h.isLeft ? .cyan : .green)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Color.black.opacity(0.65))
                    .foregroundColor(.white)
                    .cornerRadius(8)
                }
                .padding(.horizontal, 16)
                .padding(.top, 10)
                Spacer()
            }
        }
        .statusBar(hidden: true)
    }
}
