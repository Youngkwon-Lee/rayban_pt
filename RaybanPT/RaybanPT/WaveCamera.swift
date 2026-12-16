#if DEBUG
import SwiftUI
import CryptoKit
import UIKit
import Vision
import MWDATCore

// Opt-in foreground mode. Only physical DAT callbacks, no audio or capture history.
struct WaveLink {
    let url: URL
    let key: SymmetricKey
    let real: Bool
    let automatic: Bool
    static var environment: Self? {
        let env = ProcessInfo.processInfo.environment
        guard let address = env["BOLD_WAVE_URL"], let url = URL(string: address),
              let value = env["BOLD_WAVE_KEY"], let bytes = Data(base64Encoded: value),
              bytes.count == 32, !DemoConfig.isGlassDemoEnabled, !DemoConfig.isDATMockEnabled else { return nil }
        return Self(url: url, key: SymmetricKey(data: bytes), real: env["BOLD_WAVE_MODE"] == "real",
                    automatic: env["BOLD_WAVE_MODE"] == "test" && env["BOLD_WAVE_AUTO"] == "1")
    }

    func send(_ images: [String], hands: [HandPoints], confirmation: String?, statusOnly: Bool = false) async throws -> String {
        let packet = Packet(id: UUID().uuidString, at: Date().timeIntervalSince1970,
                            frames: images, automatic: automatic, hands: hands,
                            confirmation: confirmation, statusOnly: statusOnly)
        var req = URLRequest(url: url, timeoutInterval: 22)
        req.httpMethod = "POST"
        req.httpBody = try AES.GCM.seal(JSONEncoder().encode(packet), using: key).combined
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        let (data, response) = try await URLSession.shared.data(for: req)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        let reply = try AES.GCM.open(AES.GCM.SealedBox(combined: data), using: key,
                                     authenticating: Data(packet.id.utf8))
        return String(decoding: reply, as: UTF8.self)
    }
    private struct Preview: Encodable {
        let at: Double
        let image: Data
        let points: HandPoints
    }

    func preview(_ image: Data, points: HandPoints) async throws {
        let frame = Preview(at: Date().timeIntervalSince1970, image: image, points: points)
        let endpoint = url.deletingLastPathComponent().appendingPathComponent("preview-frame")
        var req = URLRequest(url: endpoint, timeoutInterval: 1)
        req.httpMethod = "POST"
        req.httpBody = try AES.GCM.seal(JSONEncoder().encode(frame), using: key,
                                      authenticating: Data("preview-v1".utf8)).combined
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        let (_, response) = try await URLSession.shared.data(for: req)
        guard (response as? HTTPURLResponse)?.statusCode == 204 else { throw URLError(.badServerResponse) }
    }

    private struct Packet: Encodable {
        let id: String; let at: Double; let frames: [String]; let automatic: Bool
        let hands: [HandPoints]
        let confirmation: String?
        let statusOnly: Bool
    }
}

// Wrist, then four joints per finger, thumb to little finger. Top-left origin.
typealias HandPoints = [[Double]]

nonisolated private func handPoints(_ image: CGImage) -> HandPoints {
    let request = VNDetectHumanHandPoseRequest()
    request.maximumHandCount = 1
    let handler = VNImageRequestHandler(cgImage: image, orientation: .up)
    guard (try? handler.perform([request])) != nil,
          let hand = request.results?.first,
          let points = try? hand.recognizedPoints(.all) else { return [] }
    let names: [VNHumanHandPoseObservation.JointName] = [
        .wrist, .thumbCMC, .thumbMP, .thumbIP, .thumbTip,
        .indexMCP, .indexPIP, .indexDIP, .indexTip,
        .middleMCP, .middlePIP, .middleDIP, .middleTip,
        .ringMCP, .ringPIP, .ringDIP, .ringTip,
        .littleMCP, .littlePIP, .littleDIP, .littleTip
    ]
    let result: HandPoints = names.map { name in
        guard let p = points[name], p.confidence >= 0.32,
              (0...1).contains(p.location.x), (0...1).contains(p.location.y) else { return [] }
        return [Double(p.location.x), 1 - Double(p.location.y)]
    }
    return result.filter { !$0.isEmpty }.count >= 5 ? result : []
}

private struct HandOverlay: View {
    let points: HandPoints
    var body: some View {
        Canvas { context, size in
            let joints: [CGPoint?] = points.map { p in
                p.count == 2 ? CGPoint(x: p[0] * size.width, y: p[1] * size.height) : nil
            }
            for (i, point) in joints.enumerated() {
                guard let point else { continue }
                let tint: Color = (1...4).contains(i) ? .yellow : .mint
                if i > 0, let start = joints[i % 4 == 1 ? 0 : i-1] {
                    var line = Path()
                    line.move(to: start)
                    line.addLine(to: point)
                    context.stroke(line, with: .color(.black.opacity(0.55)), lineWidth: 4)
                    context.stroke(line, with: .color(tint), lineWidth: 2)
                }
                let dot = Path(ellipseIn: CGRect(x: point.x-3, y: point.y-3, width: 6, height: 6))
                context.fill(dot, with: .color(tint))
                context.stroke(dot, with: .color(.black.opacity(0.65)), lineWidth: 1)
            }
        }.allowsHitTesting(false)
    }
}

// Local motion only. Astra is the sole gesture classifier.
struct WaveMotion {
    private var previous: [UInt8] = []
    private var changes: [Bool] = []
    private var quiet = 0
    private var needsRest = false

    mutating func observe(_ pixels: [UInt8]) -> Bool {
        defer { previous = pixels }
        guard !pixels.isEmpty, pixels.count == previous.count else { return false }
        var changed = 0
        for i in pixels.indices where abs(Int(pixels[i]) - Int(previous[i])) >= 28 {
            changed += 1
        }
        let fraction = Double(changed) / Double(pixels.count)
        let moving = fraction >= 0.035 && fraction < 0.52
        if needsRest {
            quiet = fraction < 0.035 ? quiet + 1 : 0
            if quiet >= 3 { needsRest = false; quiet = 0 }
            return false
        }
        changes.append(moving)
        if changes.count > 8 { changes.removeFirst() }
        guard changes.count == 8, changes.filter({ $0 }).count >= 6,
              changes.suffix(2).contains(true) else { return false }
        needsRest = true
        changes.removeAll()
        return true
    }
}

@MainActor
struct WaveCamera: View {
    let link: WaveLink
    @State private var vm = StreamViewModel()
    @State private var note = "안경을 연결한 뒤 미리보기를 시작하세요."
    @State private var awaitingCallback = false
    @State private var frames: [String] = []
    @State private var hands: [HandPoints] = []
    @State private var overlay: HandPoints = []
    @State private var tracking = false
    @State private var lastPreview = 0.0
    @State private var uploading = 0
    @State private var retryPreview = 0.0
    @State private var needsRelease = false
    @State private var absent = 0
    @State private var last = 0.0
    @State private var watching = false
    @State private var sending = false
    @State private var trial = UUID()
    @State private var pending: String?
    @State private var expiry: Task<Void, Never>?
    @State private var motion = WaveMotion()
    @State private var resumeAt = 0.0
    @State private var requested = false
    @State private var stopped = false
    @Environment(\.scenePhase) private var phase

    private var sessionStage: String {
        let device = DeviceSessionManager.shared
        switch device.registrationState {
        case .unavailable: return "unavailable"
        case .available: return "needs-approval"
        case .registering: return "registering"
        case .registered: return vm.hasActiveDevice ? "display-ready" : "no-display-device"
        @unknown default: return "unknown"
        }
    }

    var body: some View {
        VStack(spacing: 16) {
            Text("reBot · 컵 전달").font(.title2.bold())
            Text(link.real ? "실물 · 감지 시 로봇팔이 움직입니다" : "테스트 · 실물 동작 없음")
                .font(.subheadline.bold()).foregroundStyle(link.real ? Color.orange : Color.secondary)
            Text(DeviceSessionManager.shared.statusMessage).font(.caption)
            if let frame = vm.currentFrame, !stopped {
                Image(uiImage: frame).resizable().scaledToFit()
                    .overlay { HandOverlay(points: overlay) }
                    .frame(maxHeight: 350)
                if link.automatic {
                    Text(overlay.isEmpty ? "손 찾는 중" : "손 감지 · 엄지는 노란색")
                        .font(.caption.bold()).foregroundStyle(overlay.isEmpty ? Color.secondary : .green)
                }
            } else {
                Image(systemName: "eyeglasses").font(.largeTitle).frame(height: 130)
            }
            Text(vm.errorMessage ?? (stopped ? "카메라 꺼짐" : vm.statusMessage)).font(.subheadline)
            Text(note).font(.headline).multilineTextAlignment(.center)
            if pending != nil {
                Text("컵을 가져다 드릴까요? · 엄지척으로 확인").font(.subheadline.bold())
            }
            if !vm.hasActiveDevice {
                if awaitingCallback && sessionStage == "registering" {
                    Text("등록 응답이 오지 않았습니다. Meta AI에서 안경의 개발자 모드를 확인한 뒤 다시 요청하세요.")
                        .font(.footnote).multilineTextAlignment(.center)
                }
                Button(sessionStage == "registering" ? "Meta AI 등록 다시 요청" : "Meta AI 연결") {
                    awaitingCallback = false
                    DeviceSessionManager.shared.retryWaveRegistration()
                }.buttonStyle(.bordered)
            }
            Button(vm.isStreaming ? "미리보기 종료" : (link.automatic ? "카메라 및 자동 감지 시작" : "안경 카메라 시작")) {
                Task {
                    if vm.isStreaming {
                        requested = false
                        stopped = true
                        disarm()
                        await vm.stopStreaming()
                        print("BOLD_STATUS camera-off")
                    } else {
                        stopped = false
                        requested = link.automatic
                        await vm.startStreaming()
                        startIfReady()
                    }
                }
            }.buttonStyle(.bordered).disabled(!vm.hasActiveDevice && !vm.isStreaming)
            if link.automatic {
                Text("영상과 손 관절을 Mac으로 실시간 전송합니다. 판정할 때만 9장을 Astra에 보냅니다. 웹에서 설정한 한도까지 과금될 수 있습니다. 주변 동의를 확인하세요.")
                    .font(.caption).foregroundStyle(.secondary)
            } else {
                Button(watching ? "감지 중단" : "인사 감지 시작") {
                    if watching { disarm() } else { arm() }
                }.buttonStyle(.borderedProminent).disabled(!vm.isStreaming || sending)
                Text("시작하면 안경 영상 9장을 Mac을 통해 Astra에 한 번 전송합니다. 주변 동의를 확인하세요.").font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding()
        .onAppear { vm.setup(); print("BOLD_STATUS screen-open") }
        .onChange(of: sessionStage, initial: true) { _, value in print("BOLD_STATUS " + value) }
        .onChange(of: vm.currentFrame != nil) { _, live in
            if !stopped && !link.automatic { print(live ? "BOLD_STATUS frames-ready" : "BOLD_STATUS no-frames") }
            if live { startIfReady() }
        }
        .task(id: sessionStage + (phase == .active ? "-active" : "-away")) {
            guard phase == .active, sessionStage == "registering" else { return }
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            guard sessionStage == "registering" else { return }
            awaitingCallback = true
            print("BOLD_STATUS registration-wait")
        }
        .onChange(of: phase) { _, state in
            if state == .active { startIfReady() }
            else if watching { disarm(); print("BOLD_STATUS paused") }
        }
        .onChange(of: vm.isStreaming) { _, live in
            if live { startIfReady() }
            else { disarm(); print("BOLD_STATUS camera-off") }
        }
        .onDisappear { requested = false; disarm(); Task { await vm.tearDown() } }
    }

    private func startIfReady() {
        guard link.automatic, requested, !watching, vm.isStreaming, vm.currentFrame != nil,
              phase == .active else { return }
        arm()
    }

    private func thumbnail(_ image: UIImage) -> [UInt8] {
        guard let cg = image.cgImage else { return [] }
        var pixels = [UInt8](repeating: 0, count: 40 * 32)
        let ok = pixels.withUnsafeMutableBytes { bytes -> Bool in
            guard let ctx = CGContext(data: bytes.baseAddress, width: 40, height: 32,
                bitsPerComponent: 8, bytesPerRow: 40, space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return false }
            ctx.interpolationQuality = .medium
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: 40, height: 32))
            return true
        }
        return ok ? pixels : []
    }

    private func disarm() {
        expiry?.cancel()
        pending = nil
        trial = UUID()
        vm.onWaveFrame = nil
        frames.removeAll()
        hands.removeAll()
        overlay = []
        needsRelease = false
        absent = 0
        resumeAt = 0
        watching = false
        note = sending ? "이미 보낸 요청 처리 중" : "감지 대기"
    }

    private func arm() {
        print(link.automatic ? "BOLD_STATUS auto-ready" : "BOLD_STATUS armed")
        let id = UUID()
        trial = id
        watching = true
        frames.removeAll()
        last = 0
        motion = WaveMotion()
        note = link.automatic ? "손 흔들기 또는 엄지척 2초" : "지금 손을 좌우로 흔드세요"
        vm.onWaveFrame = { image, t in
            guard trial == id, watching, !tracking, phase == .active,
                  ProcessInfo.processInfo.systemUptime-t < 0.4 else { return }
            let infer = t-last >= 0.18
            guard infer || (link.automatic && t-lastPreview >= 0.035) else { return }
            lastPreview = t
            let scale = min(1, 448/max(image.size.width, image.size.height))
            let size = CGSize(width: image.size.width*scale, height: image.size.height*scale)
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            let sample = UIGraphicsImageRenderer(size: size, format: format).image { _ in
                image.draw(in: CGRect(origin: .zero, size: size))
            }
            guard let cg = sample.cgImage else { return }
            tracking = true
            Task {
                defer { tracking = false }
                let points: HandPoints = link.automatic
                    ? await Task.detached(priority: .userInitiated) { handPoints(cg) }.value : []
                guard trial == id, watching, phase == .active,
                      ProcessInfo.processInfo.systemUptime-t < 0.45 else { return }
                overlay = points
                if link.automatic, uploading < 3, t >= retryPreview,
                   let bytes = sample.jpegData(compressionQuality: 0.60) {
                    uploading += 1
                    Task {
                        defer { uploading -= 1 }
                        guard trial == id, phase == .active else { return }
                        do { try await link.preview(bytes, points: points) }
                        catch { retryPreview = ProcessInfo.processInfo.systemUptime + 1 }
                    }
                }
                guard infer else { return }
                if t-last > 0.45 {
                    frames.removeAll()
                    hands.removeAll()
                    if resumeAt == 0 { motion = WaveMotion() }
                }
                last = t
                capture(sample, points: points, time: t, id: id)
            }
        }
        if link.automatic { return }
        Task {
            try? await Task.sleep(for: .seconds(7))
            if trial == id && watching { disarm(); note = "안경의 연속 영상이 부족합니다." }
        }
    }

    private func capture(_ sample: UIImage, points: HandPoints, time t: TimeInterval, id: UUID) {
        let wasHeld = needsRelease
        if needsRelease {
            absent = points.isEmpty ? absent + 1 : 0
            if absent >= 4 { needsRelease = false; absent = 0 }
        }
        guard !sending, t >= resumeAt else { return }
        if resumeAt > 0 || (wasHeld && !needsRelease) {
            resumeAt = 0
            note = needsRelease ? "손을 화면 밖으로 잠시 내려주세요" : "손 흔들기 또는 엄지척 2초"
            print(needsRelease ? "BOLD_STATUS hand-held" : "BOLD_STATUS auto-ready")
        }
        guard !needsRelease else { return }
        guard let jpeg = sample.jpegData(compressionQuality: 0.72) else { return }
        frames.append(jpeg.base64EncodedString())
        hands.append(points)
        if frames.count > 9 { frames.removeFirst(); hands.removeFirst() }
        let visible = hands.filter { !$0.isEmpty }.count
        let candidate = !link.automatic || visible >= 7 || (motion.observe(thumbnail(sample)) && visible >= 2)
        guard frames.count == 9, candidate else { return }
        let batch = frames
        let poses = hands
        needsRelease = visible >= 3
        absent = 0
        frames.removeAll()
        hands.removeAll()
        if !link.automatic {
            vm.onWaveFrame = nil
            watching = false
        }
        sending = true
        print("BOLD_STATUS captured")
        note = "Astra가 확인 중입니다"
        Task {
            defer { sending = false }
            do {
                let reply = try await link.send(batch, hands: poses, confirmation: pending)
                guard trial == id else { return }
                guard link.automatic else { note = reply; return }
                if reply.hasPrefix("ASK:") {
                    let token = String(reply.dropFirst(4))
                    pending = token
                    resumeAt = ProcessInfo.processInfo.systemUptime + 1
                    needsRelease = true
                    note = "손을 내린 다음 엄지척을 해 주세요"
                    print("BOLD_STATUS auto-wait")
                    expiry?.cancel()
                    expiry = Task {
                        try? await Task.sleep(for: .seconds(20))
                        guard !Task.isCancelled, pending == token else { return }
                        pending = nil
                        note = "확인 시간이 지났습니다"
                        await GlassHUDManager.shared.showRobot("요청 만료", "컵을 다시 가리켜 주세요")
                    }
                    await GlassHUDManager.shared.showRobot("컵을 가져다 드릴까요?", "손을 내렸다 엄지척 · 20초")
                } else if reply == "HANDOFF" {
                    expiry?.cancel()
                    pending = nil
                    note = "3D 로봇이 컵을 건네는 중"
                    print("BOLD_STATUS auto-wait")
                    await GlassHUDManager.shared.showRobot("컵을 건네고 있어요", "3D 로봇")
                    var done = false
                    for _ in 0..<20 {
                        try await Task.sleep(for: .milliseconds(750))
                        guard trial == id else { return }
                        let status = try await link.send([], hands: [], confirmation: nil, statusOnly: true)
                        if status != "MOVING" { done = status == "DONE"; break }
                    }
                    guard trial == id else { return }
                    note = done ? "컵 전달 완료" : "복귀 미확인"
                    resumeAt = ProcessInfo.processInfo.systemUptime + 1
                    await GlassHUDManager.shared.showRobot(note, "3D 로봇")
                } else if ["WAVE","THUMBS_UP","NONE","EXPIRED"].contains(reply) {
                    if reply != "NONE" { pending = nil; expiry?.cancel() }
                    resumeAt = ProcessInfo.processInfo.systemUptime + (reply == "WAVE" ? 16 : reply == "THUMBS_UP" ? 8 : 4)
                    note = reply == "WAVE" ? "인사 중 · 손을 내려주세요" :
                        reply == "THUMBS_UP" ? "엄지척 인식 · 끄덕이는 중" : "미감지 · 손을 잠시 내려주세요"
                    print("BOLD_STATUS auto-wait")
                    if reply == "EXPIRED" { note = "확인 만료 · 다시 가리켜 주세요" }
                    if reply != "NONE" { await GlassHUDManager.shared.showRobot(note, "Wave Studio") }
                } else {
                    requested = false
                    disarm()
                    note = reply
                    print("BOLD_STATUS auto-stopped")
                }
            } catch {
                guard trial == id else { return }
                requested = false
                disarm()
                print("BOLD_STATUS transport-error", (error as NSError).code)
                note = "Mac 연결 오류 · 네트워크와 수신기를 확인하세요."
            }
        }
    }
}
#endif
