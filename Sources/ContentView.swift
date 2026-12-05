import SwiftUI

struct ContentView: View {
    @StateObject private var receiver = VideoStreamReceiver()
    @State private var pcHost = "192.168.1.10"
    @State private var showOverlay = true

    var body: some View {
        ZStack(alignment: .top) {
            StereoMetalView(receiver: receiver)
                .ignoresSafeArea()
                .onTapGesture { showOverlay.toggle() }

            if showOverlay {
                HStack(spacing: 12) {
                    TextField("PC IP", text: $pcHost)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 160)
                    Button("Connect") {
                        receiver.connect(host: pcHost, port: 8554)
                        showOverlay = false
                    }
                    .buttonStyle(.borderedProminent)
                    Text(receiver.statusText)
                        .font(.caption)
                        .foregroundColor(.white)
                }
                .padding(10)
                .background(.black.opacity(0.65))
                .cornerRadius(10)
                .padding(.top, 12)
            }
        }
        .onAppear { UIApplication.shared.isIdleTimerDisabled = true }
    }
}
