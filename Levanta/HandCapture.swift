import AVFoundation
import CoreImage
import CoreImage.CIFilterBuiltins
import ImageIO
import SwiftUI

/// «Pieza en la mano»: el iPhone se queda fijo y la pieza se gira frente a la cámara. Aquí solo se captura y se manda
/// (imagen y profundidad); la PC calcula cuánto giró la pieza, la arma en vivo y al terminar entrega nada más la pieza.
/// Lo que está más lejos que la pieza (la cara, el cuarto) se pinta de negro ANTES de salir del iPhone.
enum HandCamera: String, CaseIterable, Identifiable {
    case front, back
    var id: String { rawValue }
    var title: String { self == .front ? "Frontal" : "Trasera (LiDAR)" }
    var position: AVCaptureDevice.Position { self == .front ? .front : .back }
    var deviceType: AVCaptureDevice.DeviceType { self == .front ? .builtInTrueDepthCamera : .builtInLiDARDepthCamera }
    /// La frontal se ve como espejo (así la mano se mueve hacia donde uno espera).
    var orientation: Image.Orientation { self == .front ? .leftMirrored : .right }
}

final class HandCapture: NSObject, ObservableObject, AVCaptureDataOutputSynchronizerDelegate {
    @Published private(set) var camera: HandCamera =
        HandCamera(rawValue: UserDefaults.standard.string(forKey: "handCamera") ?? "") ?? .front
    @Published private(set) var sending = false
    @Published private(set) var finished = false
    @Published private(set) var sent = 0
    @Published private(set) var distance: Float?
    @Published private(set) var preview: CGImage?
    @Published private(set) var problem: String?
    @Published var torch = false { didSet { applyTorch() } }

    private let session = AVCaptureSession()
    private let video = AVCaptureVideoDataOutput()
    private let depthOutput = AVCaptureDepthDataOutput()
    private var synchronizer: AVCaptureDataOutputSynchronizer?
    private var device: AVCaptureDevice?
    private let queue = DispatchQueue(label: "levanta.mano")
    private let context = CIContext(options: [.cacheIntermediates: false])
    private weak var link: PCLink?

    // solo se usan en `queue`
    private var capturing = false
    private var index = 0
    private var lastSent: TimeInterval = 0
    private var lastPreview: TimeInterval = 0
    private var pairs = 0, withIntrinsics = 0
    private var sizes = ""

    // MARK: Cámara

    func open(link: PCLink) {
        self.link = link
        configure(camera)
    }

    func close() {
        if sending { link?.sendDiscard() }
        sending = false
        queue.async {
            self.capturing = false
            self.session.stopRunning()
        }
    }

    /// Para «Probar todo»: enciende la cámara unos segundos y dice qué llegó de verdad.
    func selfTest(_ c: HandCamera) async -> (ok: Bool, text: String) {
        let error: String? = await withCheckedContinuation { done in
            queue.async {
                let e = self.setUp(c)
                if e == nil { self.session.startRunning() }
                done.resume(returning: e)
            }
        }
        if let error { return (false, error) }
        try? await Task.sleep(nanoseconds: 3_000_000_000)
        return await withCheckedContinuation { done in
            queue.async {
                self.session.stopRunning()
                let ok = self.pairs > 8 && self.withIntrinsics > 0
                done.resume(returning: (ok, "\(self.pairs) tomas en 3 s, \(self.withIntrinsics) con calibración, \(self.sizes)"))
            }
        }
    }

    func select(_ c: HandCamera) {
        guard !sending, c != camera else { return }
        camera = c
        UserDefaults.standard.set(c.rawValue, forKey: "handCamera")
        preview = nil
        distance = nil
        torch = false
        configure(c)
    }

    private static func isDepth(_ f: AVCaptureDevice.Format) -> Bool {
        let t = CMFormatDescriptionGetMediaSubType(f.formatDescription)
        return t == kCVPixelFormatType_DepthFloat32 || t == kCVPixelFormatType_DepthFloat16
    }

    private func configure(_ c: HandCamera) {
        queue.async {
            let error = self.setUp(c)
            if let error { Diag.log("!! Pieza en la mano, cámara \(c.rawValue): \(error)") }
            DispatchQueue.main.async { self.problem = error }
            if error == nil && !self.session.isRunning { self.session.startRunning() }
        }
    }

    /// Devuelve el problema a mostrar, o nil si quedó lista.
    private func setUp(_ c: HandCamera) -> String? {
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        synchronizer = nil
        session.inputs.forEach { session.removeInput($0) }
        session.outputs.forEach { session.removeOutput($0) }
        let none = c == .front ? "Este iPhone no tiene cámara frontal con profundidad."
            : "Este iPhone no tiene LiDAR en la cámara trasera."
        guard let dev = AVCaptureDevice.default(c.deviceType, for: .video, position: c.position),
              let input = try? AVCaptureDeviceInput(device: dev), session.canAddInput(input) else { return none }
        session.addInput(input)
        video.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange]
        video.alwaysDiscardsLateVideoFrames = true
        depthOutput.isFilteringEnabled = false          // sin suavizado: no inventa profundidad en las orillas
        depthOutput.alwaysDiscardsLateDepthData = true
        guard session.canAddOutput(video), session.canAddOutput(depthOutput) else { return none }
        session.addOutput(video)
        session.addOutput(depthOutput)

        // formato 4:3 con la profundidad más fina y una foto de buen tamaño (sin pasar de 1920 de ancho)
        func width(_ f: AVCaptureDevice.Format) -> Int32 { CMVideoFormatDescriptionGetDimensions(f.formatDescription).width }
        func score(_ f: AVCaptureDevice.Format) -> Int {
            let depth = f.supportedDepthDataFormats.filter(Self.isDepth).map(width).max() ?? 0
            return Int(depth) * 10_000 + Int(width(f))
        }
        let usable = dev.formats.filter { f in
            let d = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
            return CMFormatDescriptionGetMediaSubType(f.formatDescription) == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
                && d.width * 3 == d.height * 4 && d.width <= 1920 && f.supportedDepthDataFormats.contains(where: Self.isDepth)
        }
        guard let format = usable.max(by: { score($0) < score($1) }),
              let depthFormat = format.supportedDepthDataFormats.filter(Self.isDepth).max(by: {
                  let a = width($0), b = width($1)
                  if a != b { return a < b }
                  return CMFormatDescriptionGetMediaSubType($0.formatDescription) != kCVPixelFormatType_DepthFloat32
              }) else { return none }
        do {
            try dev.lockForConfiguration()
            dev.activeFormat = format
            dev.activeDepthDataFormat = depthFormat
            if dev.isFocusModeSupported(.continuousAutoFocus) { dev.focusMode = .continuousAutoFocus }
            if dev.isExposureModeSupported(.continuousAutoExposure) { dev.exposureMode = .continuousAutoExposure }
            dev.unlockForConfiguration()
        } catch {
            return "No se pudo preparar la cámara: \(error.localizedDescription)"
        }
        // imagen tal como sale del sensor (sin espejo ni giros): es la que corresponde con la profundidad
        for connection in [video.connection(with: .video), depthOutput.connection(with: .depthData)] {
            guard let connection, connection.isVideoMirroringSupported else { continue }
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = false
        }
        if let v = video.connection(with: .video), v.isCameraIntrinsicMatrixDeliverySupported {
            v.isCameraIntrinsicMatrixDeliveryEnabled = true
        }
        let sync = AVCaptureDataOutputSynchronizer(dataOutputs: [video, depthOutput])
        sync.setDelegate(self, queue: queue)
        synchronizer = sync
        device = dev
        return nil
    }

    private func applyTorch() {
        let on = torch && sending
        queue.async {
            guard let dev = self.device, dev.hasTorch, (try? dev.lockForConfiguration()) != nil else { return }
            if on { try? dev.setTorchModeOn(level: 0.5) } else { dev.torchMode = .off }
            dev.unlockForConfiguration()
        }
    }

    /// Con la luz ya ajustada se fija la exposición y el balance de blancos: la pieza se ve igual en todas las tomas.
    private func lockLook(_ lock: Bool) {
        queue.asyncAfter(deadline: .now() + (lock ? 0.8 : 0)) {
            guard let dev = self.device, lock == self.capturing, (try? dev.lockForConfiguration()) != nil else { return }
            let exposure: AVCaptureDevice.ExposureMode = lock ? .locked : .continuousAutoExposure
            let white: AVCaptureDevice.WhiteBalanceMode = lock ? .locked : .continuousAutoWhiteBalance
            if dev.isExposureModeSupported(exposure) { dev.exposureMode = exposure }
            if dev.isWhiteBalanceModeSupported(white) { dev.whiteBalanceMode = white }
            dev.unlockForConfiguration()
        }
    }

    // MARK: Escaneo

    func start() {
        guard let link, link.isConnected, !sending, problem == nil else { return }
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        link.sendStart(name: "Pieza_" + formatter.string(from: Date()),
                       extra: ["modo": "mano", "camara": camera.rawValue])
        sending = true
        finished = false
        sent = 0
        queue.async {
            self.index = 0
            self.lastSent = 0
            self.capturing = true
        }
        Diag.log("Pieza en la mano: empieza (cámara \(camera.rawValue))")
        applyTorch()
        lockLook(true)
    }

    func finish() {
        guard sending else { return }
        sending = false
        finished = true
        Diag.log("Pieza en la mano: termina con \(sent) tomas enviadas")
        queue.async {
            self.capturing = false
            // detrás de los cuadros que ya iban saliendo
            DispatchQueue.main.async { self.link?.sendEnd() }
        }
        applyTorch()
        lockLook(false)
    }

    // MARK: Cuadros

    func dataOutputSynchronizer(_ synchronizer: AVCaptureDataOutputSynchronizer,
                                didOutput collection: AVCaptureSynchronizedDataCollection) {
        guard let v = collection.synchronizedData(for: video) as? AVCaptureSynchronizedSampleBufferData,
              let d = collection.synchronizedData(for: depthOutput) as? AVCaptureSynchronizedDepthData,
              !v.sampleBufferWasDropped, !d.depthDataWasDropped,
              let pixels = CMSampleBufferGetImageBuffer(v.sampleBuffer) else { return }
        let time = CMSampleBufferGetPresentationTimeStamp(v.sampleBuffer).seconds
        // 5 tomas por segundo a la PC; la pantalla se refresca a 10
        let send = capturing && time - lastSent >= 0.2 && (link?.backlog ?? 0) <= 4
        let show = time - lastPreview >= 0.1
        guard send || show else { return }

        let depth = d.depthData.converting(toDepthDataType: kCVPixelFormatType_DepthFloat32)
        pairs += 1
        if Self.intrinsics(depth: d.depthData, sample: v.sampleBuffer, width: CVPixelBufferGetWidth(pixels),
                           height: CVPixelBufferGetHeight(pixels)) != nil { withIntrinsics += 1 }
        sizes = "imagen \(CVPixelBufferGetWidth(pixels))×\(CVPixelBufferGetHeight(pixels)), profundidad "
            + "\(CVPixelBufferGetWidth(depth.depthDataMap))×\(CVPixelBufferGetHeight(depth.depthDataMap))"
        guard let near = Self.nearDepth(depth.depthDataMap) else { return }
        let w = CVPixelBufferGetWidth(pixels), h = CVPixelBufferGetHeight(pixels)
        let image = CIImage(cvPixelBuffer: pixels)
        let mask = CIImage(bitmapData: near.mask, bytesPerRow: near.w,
                           size: CGSize(width: near.w, height: near.h), format: .L8, colorSpace: nil)
            .transformed(by: CGAffineTransform(scaleX: CGFloat(w) / CGFloat(near.w), y: CGFloat(h) / CGFloat(near.h)))

        if show {
            lastPreview = time
            // en pantalla el fondo se ve apagado (para saber qué está tomando); a la PC va en negro
            let dim = image.applyingFilter("CIColorMatrix", parameters: [
                "inputRVector": CIVector(x: 0.25, y: 0, z: 0, w: 0),
                "inputGVector": CIVector(x: 0, y: 0.25, z: 0, w: 0),
                "inputBVector": CIVector(x: 0, y: 0, z: 0.25, w: 0)])
            let blend = CIFilter.blendWithMask()
            blend.inputImage = image
            blend.backgroundImage = dim
            blend.maskImage = mask
            let small = CGAffineTransform(scaleX: 640 / CGFloat(w), y: 640 / CGFloat(w))
            if let out = blend.outputImage?.transformed(by: small) {
                let cg = context.createCGImage(out, from: out.extent.integral)
                DispatchQueue.main.async {
                    self.preview = cg
                    self.distance = near.distance
                }
            }
        }

        guard send, let k = Self.intrinsics(depth: d.depthData, sample: v.sampleBuffer, width: w, height: h) else { return }
        let scale = min(1, 1280 / Float(w))
        let blend = CIFilter.blendWithMask()
        blend.inputImage = image
        blend.backgroundImage = CIImage(color: .black).cropped(to: image.extent)
        blend.maskImage = mask
        let key = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
        let sw = Int((Float(w) * scale).rounded()), sh = Int((Float(h) * scale).rounded())
        guard let out = blend.outputImage?
                .transformed(by: CGAffineTransform(scaleX: CGFloat(scale), y: CGFloat(scale)))
                .cropped(to: CGRect(x: 0, y: 0, width: sw, height: sh)),
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let jpeg = context.jpegRepresentation(of: out, colorSpace: space, options: [key: 0.85]) else { return }
        let header: [String: Any] = [
            "i": index, "t": time,
            "fx": k.fx * scale, "fy": k.fy * scale,
            "cx": (k.cx + 0.5) * scale - 0.5, "cy": (k.cy + 0.5) * scale - 0.5,
            "w": sw, "h": sh,
            "T": [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1],     // el giro lo calcula la PC
            "dw": near.w, "dh": near.h, "nj": jpeg.count, "nd": near.depth.count, "nc": 0]
        guard let message = FrameCodec.pack(kind: 1, header: header, payload: [jpeg, near.depth]) else { return }
        link?.send(message, important: false)
        lastSent = time
        index += 1
        let n = index
        DispatchQueue.main.async { self.sent = n }
    }

    /// Lo cercano: máscara (255) de la pieza y las manos, profundidad en décimas de milímetro (0 fuera) y a qué
    /// distancia está lo que hay al centro.
    static func nearDepth(_ map: CVPixelBuffer) -> (mask: Data, depth: Data, w: Int, h: Int, distance: Float?)? {
        CVPixelBufferLockBaseAddress(map, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(map, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(map) else { return nil }
        let w = CVPixelBufferGetWidth(map), h = CVPixelBufferGetHeight(map)
        let row = CVPixelBufferGetBytesPerRow(map)
        var center: [Float] = []
        for v in stride(from: h / 4, to: h * 3 / 4, by: 4) {
            let p = base.advanced(by: v * row).assumingMemoryBound(to: Float32.self)
            for u in stride(from: w / 4, to: w * 3 / 4, by: 4) where p[u] > 0.12 && p[u] < 0.6 {
                center.append(p[u])
            }
        }
        center.sort()
        let distance: Float? = center.count > 40 ? center[center.count / 3] : nil
        let far: Float = min((distance ?? 0.3) + 0.15, 0.6)
        var mask = [UInt8](repeating: 0, count: w * h)
        var depth = [UInt16](repeating: 0, count: w * h)
        for v in 0..<h {
            let p = base.advanced(by: v * row).assumingMemoryBound(to: Float32.self)
            for u in 0..<w {
                let z = p[u]
                if z > 0.12 && z < far {
                    depth[v * w + u] = UInt16((z * 10_000).rounded())
                    mask[v * w + u] = 255
                }
            }
        }
        // se agranda un poco para no comerse las orillas de la pieza
        let grow = max(2, w / 160)
        var wide = mask
        for v in 0..<h {
            for u in 0..<w where mask[v * w + u] != 0 {
                for k in max(0, u - grow)...min(w - 1, u + grow) { wide[v * w + k] = 255 }
            }
        }
        var out = wide
        for v in 0..<h {
            for u in 0..<w where wide[v * w + u] != 0 {
                for k in max(0, v - grow)...min(h - 1, v + grow) { out[k * w + u] = 255 }
            }
        }
        // los iPhone son little-endian: los bytes van tal cual
        return (Data(out), depth.withUnsafeBufferPointer { Data(buffer: $0) }, w, h, distance)
    }

    /// Intrínsecos a la resolución de la imagen de video.
    static func intrinsics(depth: AVDepthData, sample: CMSampleBuffer, width: Int, height: Int)
        -> (fx: Float, fy: Float, cx: Float, cy: Float)? {
        if let calibration = depth.cameraCalibrationData {
            let k = calibration.intrinsicMatrix
            let reference = calibration.intrinsicMatrixReferenceDimensions
            let sx = Float(width) / Float(reference.width), sy = Float(height) / Float(reference.height)
            return (k[0][0] * sx, k[1][1] * sy, (k[2][0] + 0.5) * sx - 0.5, (k[2][1] + 0.5) * sy - 0.5)
        }
        guard let data = CMGetAttachment(sample, key: kCMSampleBufferAttachmentKey_CameraIntrinsicMatrix,
                                         attachmentModeOut: nil) as? Data,
              data.count >= MemoryLayout<matrix_float3x3>.size else { return nil }
        var k = matrix_float3x3()
        _ = withUnsafeMutableBytes(of: &k) { data.copyBytes(to: $0) }
        return (k[0][0], k[1][1], k[2][0], k[2][1])
    }

    // MARK: Capturas de pantalla automáticas (simulador)

    func demo() {
        sending = true
        sent = 184
        distance = 0.31
        let size = CGSize(width: 640, height: 480)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        preview = UIGraphicsImageRenderer(size: size, format: format).image { ctx in
            UIColor.black.setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
            UIColor(red: 0.75, green: 0.55, blue: 0.45, alpha: 1).setFill()
            ctx.cgContext.fillEllipse(in: CGRect(x: 300, y: 250, width: 190, height: 110))
            UIColor(white: 0.9, alpha: 1).setFill()
            ctx.cgContext.fillEllipse(in: CGRect(x: 180, y: 130, width: 270, height: 200))
            UIColor.systemBlue.setFill()
            for p in [(240, 180), (300, 260), (360, 190), (270, 230), (390, 250)] {
                ctx.fill(CGRect(x: p.0, y: p.1, width: 18, height: 18))
            }
        }.cgImage
    }
}

// MARK: - Pantalla

struct HandCaptureView: View {
    @ObservedObject var link: PCLink
    var demo = false
    var onClose: () -> Void
    @StateObject private var capture = HandCapture()

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let image = capture.preview {
                Image(decorative: image, scale: 1, orientation: capture.camera.orientation)
                    .resizable()
                    .scaledToFit()
                    .ignoresSafeArea()
            }
            VStack(spacing: 10) {
                HStack {
                    Button(action: onClose) {
                        Image(systemName: "xmark").font(.headline).frame(width: 44, height: 44)
                            .background(.ultraThinMaterial, in: Circle())
                    }
                    .accessibilityLabel("Cerrar")
                    Spacer()
                    if capture.camera == .back {
                        Button { capture.torch.toggle() } label: {
                            Image(systemName: capture.torch ? "flashlight.on.fill" : "flashlight.off.fill")
                                .font(.headline).frame(width: 44, height: 44)
                                .background(.ultraThinMaterial, in: Circle())
                                .foregroundStyle(capture.torch ? .yellow : .white)
                        }
                        .accessibilityLabel("Flash al escanear")
                    }
                }
                Picker("Cámara", selection: Binding(get: { capture.camera }, set: { capture.select($0) })) {
                    ForEach(HandCamera.allCases) { Text($0.title).tag($0) }
                }
                .pickerStyle(.segmented)
                .disabled(capture.sending)

                if let problem = capture.problem {
                    HUDNotice(text: problem, symbol: "exclamationmark.triangle.fill", tint: .yellow)
                }
                if !link.isConnected {
                    HUDNotice(text: "Sin conexión con la PC", symbol: "wifi.slash", tint: .orange)
                }
                Spacer(minLength: 0)
                bottom
            }
            .padding(16)
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        }
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
            if demo { capture.demo() } else { capture.open(link: link) }
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            capture.close()
        }
        .sensoryFeedback(.impact(weight: .medium), trigger: capture.sending)
    }

    private var bottom: some View {
        VStack(spacing: 10) {
            if capture.finished {
                Label("Listo: la PC está creando el modelo de la pieza", systemImage: "checkmark.circle.fill")
                    .font(.subheadline.weight(.semibold))
                    .multilineTextAlignment(.center)
                if let p = link.pcProgress {
                    ProgressView(value: p)
                    Text(link.pcStage).font(.caption).foregroundStyle(.secondary)
                }
                Button("Cerrar", action: onClose).buttonStyle(.borderedProminent)
            } else {
                Text(distanceText).font(.headline).foregroundStyle(distanceColor)
                if capture.sending {
                    Text("\(capture.sent) tomas enviadas · mira la PC")
                        .font(.subheadline.monospacedDigit())
                    if !link.pcMessage.isEmpty {
                        Text(link.pcMessage).font(.footnote).multilineTextAlignment(.center)
                    }
                } else {
                    Text("Deja el iPhone fijo. Gira la pieza despacio frente a la cámara y muestra todos sus lados. "
                         + "Si es lisa o de un solo color, pégale pedacitos de cinta o rayas de plumón.")
                        .font(.footnote)
                        .multilineTextAlignment(.center)
                }
                RecordButton(recording: capture.sending) {
                    if capture.sending { capture.finish() } else { capture.start() }
                }
                .disabled(!link.isConnected || capture.problem != nil)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(16)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
    }

    private var distanceText: String {
        guard let d = capture.distance else { return "Pon la pieza frente a la cámara (25 a 40 cm)" }
        let cm = Int((d * 100).rounded())
        if d < 0.22 { return "A \(cm) cm · aléjala" }
        if d > 0.42 { return "A \(cm) cm · acércala" }
        return "A \(cm) cm · bien"
    }

    private var distanceColor: Color {
        guard let d = capture.distance else { return .white }
        return d < 0.22 || d > 0.42 ? .orange : .green
    }
}

/// Botón del panel principal que abre «Pieza en la mano».
struct HandModeButton: View {
    @ObservedObject var link: PCLink
    var action: () -> Void

    private var ready: Bool { link.isConnected && link.pcSupportsHand }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: "hand.raised.fill")
                VStack(alignment: .leading, spacing: 1) {
                    Text("Pieza en la mano (iPhone fijo)").font(.subheadline.weight(.semibold))
                    Text(ready ? "Gira la pieza y mírala formarse en la PC"
                         : (link.isConnected ? "Actualiza el programa de la PC" : "Necesita estar conectado a la PC"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, minHeight: 44)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(!ready)
        .opacity(ready ? 1 : 0.55)
    }
}
