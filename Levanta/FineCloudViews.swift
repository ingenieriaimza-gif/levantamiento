import SceneKit
import SwiftUI
import UIKit
import os

/// Reconstruye en segundo plano la nube de detalle de un objeto encuadrado (FineCloud), con avance y cancelación,
/// y la guarda como PLY en «Mis escaneos».
final class FineCloudBuilder: ObservableObject {

    struct Request: Equatable {
        var directory: URL          // carpeta de tomas (RGBD_…)
        var frames: Int             // si se escaneó más, se vuelve a hacer
        var boxes: [CropBox]
    }

    enum Phase: Equatable {
        case idle
        case running
        case done
        case failed(String)
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var progress: Double = 0
    @Published private(set) var stage = ""
    @Published private(set) var cloud: FineCloud.Cloud?
    /// El PLY guardado (nil si no se pudo escribir).
    @Published private(set) var fileURL: URL?

    private(set) var request: Request?
    private var flag = CancelFlag()
    private var waiting: [(URL?) -> Void] = []
    private var lastPost = Date.distantPast          // solo en `work`
    private var lastStage = ""                       // solo en `work` (para el reporte de la app)
    private let work = DispatchQueue(label: "levanta.finecloud", qos: .userInitiated)
    private var bgTask = UIBackgroundTaskIdentifier.invalid
    private var idleBefore: Bool?

    /// Dónde queda el PLY de una carpeta de tomas: Escaneo_<fecha>_objeto.ply junto a ella.
    static func plyURL(forFrames dir: URL) -> URL {
        var base = dir.lastPathComponent
        if base.hasPrefix("RGBD_") { base = String(base.dropFirst(5)) }
        return dir.deletingLastPathComponent().appendingPathComponent("Escaneo_\(base)_objeto.ply")
    }

    /// Empieza (o sigue) la reconstrucción de `request`. `done` recibe el PLY al terminar (nil si falló o se canceló).
    /// Se llama en el hilo principal.
    func build(_ request: Request, done: ((URL?) -> Void)? = nil) {
        if request == self.request {
            if phase == .running {
                if let done { waiting.append(done) }
                return
            }
            if phase == .done {
                done?(fileURL)
                return
            }
        }
        cancel()
        let flag = CancelFlag()
        self.flag = flag
        self.request = request
        cloud = nil
        fileURL = nil
        progress = 0
        stage = "Buscando las tomas del objeto…"
        phase = .running
        if let done { waiting.append(done) }
        idleBefore = UIApplication.shared.isIdleTimerDisabled
        UIApplication.shared.isIdleTimerDisabled = true
        bgTask = UIApplication.shared.beginBackgroundTask(withName: "levanta.nube") { [weak self] in self?.endBackground() }
        work.async { [weak self] in
            let started = Date()
            self?.lastStage = ""
            var settings = FineCloud.Settings()
            let free = os_proc_available_memory()
            if free > 0 && free < 700_000_000 {          // iPhone apretado de memoria: menos puntos y menos fotos
                settings.maxPoints = 250_000
                settings.maxViews = 90
            }
            do {
                let cloud = try FineCloud.build(
                    framesDir: request.directory, boxes: request.boxes, settings: settings,
                    progress: { p, s in self?.post(flag, p, s) }, isCancelled: { flag.isSet })
                Diag.log(String(format: "Nube a detalle: %d puntos con %d tomas en %.1f s", cloud.count, cloud.views,
                                Date().timeIntervalSince(started)))
                let url = Self.plyURL(forFrames: request.directory)
                let saved = (try? FineCloud.writePLY(cloud, to: url)) != nil
                DispatchQueue.main.async {
                    guard let self, self.flag === flag, !flag.isSet else { return }
                    self.cloud = cloud
                    self.fileURL = saved ? url : nil
                    self.progress = 1
                    self.phase = .done
                    self.finish(saved ? url : nil)
                }
            } catch {
                let text = error.localizedDescription
                if !flag.isSet { Diag.log("Nube a detalle: no se pudo (\(text))") }
                DispatchQueue.main.async {
                    guard let self, self.flag === flag, !flag.isSet else { return }
                    self.phase = .failed(text)
                    self.finish(nil)
                }
            }
        }
    }

    func cancel() {
        flag.set()
        if phase == .running {
            phase = .idle
            finish(nil)
        }
    }

    /// Olvida la nube del escaneo anterior (al borrarlo y empezar de nuevo).
    func clear() {
        cancel()
        request = nil
        cloud = nil
        fileURL = nil
        progress = 0
        phase = .idle
    }

    private func post(_ flag: CancelFlag, _ p: Double, _ text: String) {
        if text != lastStage {
            lastStage = text
            Diag.log("Nube a detalle: \(text) \(Int(p * 100)) % · memoria libre \(os_proc_available_memory() / 1_048_576) MB")
        }
        let now = Date()
        if now.timeIntervalSince(lastPost) < 0.15 && p < 1 { return }
        lastPost = now
        DispatchQueue.main.async {
            guard self.flag === flag, self.phase == .running else { return }
            self.progress = max(self.progress, p)
            self.stage = text
        }
    }

    private func finish(_ url: URL?) {
        let callbacks = waiting
        waiting = []
        if let idleBefore { UIApplication.shared.isIdleTimerDisabled = idleBefore }
        idleBefore = nil
        endBackground()
        callbacks.forEach { $0(url) }
    }

    private func endBackground() {
        if bgTask != .invalid {
            UIApplication.shared.endBackgroundTask(bgTask)
            bgTask = .invalid
        }
    }

    private final class CancelFlag {
        private let lock = NSLock()
        private var value = false
        var isSet: Bool {
            lock.lock()
            defer { lock.unlock() }
            return value
        }
        func set() {
            lock.lock()
            value = true
            lock.unlock()
        }
    }
}

/// La nube lista para dibujarse con SceneKit.
enum CloudGeometry {
    /// sRGB → lineal: SceneKit toma el color por vértice como lineal y sin esto todo sale deslavado.
    static let linear: [Float] = (0...255).map { i in
        let s = Double(i) / 255
        return Float(s <= 0.04045 ? s / 12.92 : pow((s + 0.055) / 1.055, 2.4))
    }

    /// Cada punto mide un poco más que la separación entre ellos: se ve como superficie, sin huecos y sin engordar.
    /// (SceneKit dibuja el punto con cerca del doble de `pointSize` de diámetro.)
    static func make(_ cloud: FineCloud.Cloud) -> SCNGeometry? {
        let n = cloud.count
        guard n > 0, cloud.colors.count == n * 3 else { return nil }
        let vData = cloud.points.withUnsafeBufferPointer { Data(buffer: $0) }
        var colors = [Float](repeating: 0, count: n * 3)
        for i in 0..<(n * 3) { colors[i] = linear[Int(cloud.colors[i])] }
        let cData = colors.withUnsafeBufferPointer { Data(buffer: $0) }
        let vSource = SCNGeometrySource(data: vData, semantic: .vertex, vectorCount: n,
                                        usesFloatComponents: true, componentsPerVector: 3, bytesPerComponent: 4,
                                        dataOffset: 0, dataStride: MemoryLayout<SIMD3<Float>>.stride)
        let cSource = SCNGeometrySource(data: cData, semantic: .color, vectorCount: n,
                                        usesFloatComponents: true, componentsPerVector: 3, bytesPerComponent: 4,
                                        dataOffset: 0, dataStride: 12)
        let element = SCNGeometryElement(indices: (0..<Int32(n)).map { $0 }, primitiveType: .point)
        let spacing = cloud.spacing > 0 ? cloud.spacing : estimatedSpacing(cloud.points)
        element.pointSize = CGFloat(spacing) * 1.2
        element.minimumPointScreenSpaceRadius = 1
        element.maximumPointScreenSpaceRadius = 30
        let geometry = SCNGeometry(sources: [vSource, cSource], elements: [element])
        let material = SCNMaterial()
        material.lightingModel = .constant
        material.isDoubleSided = true
        geometry.materials = [material]
        return geometry
    }

    /// Para un PLY sin ese dato: separación media según cuántos centímetros cuadrados ocupa.
    static func estimatedSpacing(_ points: [SIMD3<Float>]) -> Float {
        var cells = Set<SIMD3<Int32>>()
        for p in points { cells.insert(SIMD3<Int32>(Int32((p.x * 100).rounded(.down)), Int32((p.y * 100).rounded(.down)),
                                                    Int32((p.z * 100).rounded(.down)))) }
        let area = Float(cells.count) * 1.2e-4
        return min(0.02, max(0.0005, (area / Float(max(points.count, 1))).squareRoot()))
    }

    /// Los puntos sobre los que se puede tocar para medir (no hacen falta todos).
    static func pickPoints(_ cloud: FineCloud.Cloud, limit: Int = 150_000) -> [SIMD3<Float>] {
        let step = max(1, cloud.count / limit)
        return stride(from: 0, to: cloud.count, by: step).map { cloud.points[$0] }
    }

    /// «12.4 × 8.0 × 9.1 cm» (ancho × fondo × alto); en metros si es algo grande.
    static func sizeText(_ size: SIMD3<Float>) -> String {
        if max(size.x, size.y, size.z) >= 1 { return String(format: "%.2f × %.2f × %.2f m", size.x, size.z, size.y) }
        let cm = size * 100
        return String(format: "%.1f × %.1f × %.1f cm", cm.x, cm.z, cm.y)
    }

    static func countText(_ n: Int) -> String {
        return ModelPipeline.countText(n) + " puntos"
    }

    /// «uno cada 0.5 mm»
    static func spacingText(_ spacing: Float) -> String {
        return String(format: "%.1f mm", spacing * 1000)
    }
}

/// Aviso sobre la cámara mientras «Guardar» arma el objeto a detalle.
struct FineCloudBanner: View {
    @ObservedObject var builder: FineCloudBuilder

    var body: some View {
        if builder.phase == .running {
            VStack(alignment: .leading, spacing: 6) {
                Text("Armando el objeto a detalle… \(Int(builder.progress * 100)) %")
                    .font(.footnote.weight(.semibold))
                    .monospacedDigit()
                ProgressView(value: builder.progress)
                Text("No cierres la app.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(14)
            .frame(maxWidth: 320)
            .hudPanel(radius: 18)
            .accessibilityElement(children: .combine)
        }
    }
}

/// Visor de una nube: un PLY guardado, o la reconstrucción a detalle de una carpeta de tomas con objeto encuadrado.
struct CloudSheet: View {
    enum Source {
        case file(URL)
        case frames(URL)
    }

    let source: Source
    @Environment(\.dismiss) private var dismiss
    @StateObject private var builder = FineCloudBuilder()
    @StateObject private var measure = MeasureController()
    @State private var content: SCNNode?
    @State private var center = SIMD3<Float>(repeating: 0)
    @State private var size = SIMD3<Float>(repeating: 0.2)
    @State private var picks: [SIMD3<Float>] = []
    @State private var count = 0
    @State private var pickRadius: Float = 0.006
    @State private var cameraToken = 0
    @State private var failure: String?
    @State private var measuring = false

    private var title: String {
        // corto, para que quepa entre los botones (la fecha ya se ve en la lista)
        switch source {
        case .file(let url): return url.lastPathComponent.hasSuffix("_objeto.ply") ? "Objeto" : "Nube de puntos"
        case .frames: return "Objeto"
        }
    }

    private var shareURL: URL? {
        switch source {
        case .file(let url): return url
        case .frames: return builder.fileURL
        }
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Color(white: 0.06).ignoresSafeArea()
                if let content {
                    ReviewSceneView(content: content, center: center, size: size, camera: .perspective,
                                    cameraToken: cameraToken, points: picks, measure: measure, minSpan: 0.08,
                                    pickRadius: pickRadius, fit: true)
                        .ignoresSafeArea(edges: .bottom)
                } else if let failure {
                    ContentUnavailableView("No se pudo mostrar", systemImage: "exclamationmark.triangle",
                                           description: Text(failure))
                } else if builder.phase == .running {
                    VStack(spacing: 10) {
                        ProgressView(value: builder.progress)
                        Text(builder.stage).font(.footnote).foregroundStyle(.secondary)
                    }
                    .padding(18)
                    .frame(maxWidth: 300)
                    .hudPanel(radius: 20)
                } else {
                    ProgressView("Abriendo la nube…")
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if content != nil {
                        Button {
                            measuring.toggle()
                            measure.active = measuring
                        } label: {
                            Label("Medir", systemImage: measuring ? "ruler.fill" : "ruler")
                        }
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    if content != nil, let shareURL {
                        ShareLink(item: shareURL) { Label("Compartir", systemImage: "square.and.arrow.up") }
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Cerrar") { dismiss() }
                }
            }
            .safeAreaInset(edge: .bottom) {
                if content != nil {
                    if measuring {
                        MeasurePanel(measure: measure, onDone: { measuring = false; measure.active = false },
                                     note: "Toca dos veces para acercarte a un punto. Un toque pone cada punto.")
                            .padding(.horizontal, 12)
                    } else {
                        VStack(spacing: 2) {
                            Text("\(CloudGeometry.countText(count)) · \(CloudGeometry.sizeText(size))")
                                .font(.footnote.weight(.medium))
                                .monospacedDigit()
                            Text("Gira con un dedo, acerca con dos; doble toque para ir a un punto")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .multilineTextAlignment(.center)
                        .padding(.vertical, 10)
                        .frame(maxWidth: .infinity)
                        .background(.regularMaterial)
                    }
                }
            }
        }
        .preferredColorScheme(.dark)
        .task { load() }
        .onChange(of: builder.phase) { _, phase in
            if phase == .done, let cloud = builder.cloud { show(cloud) }
            if case .failed(let text) = phase { failure = text }
        }
        .onDisappear { builder.cancel() }
    }

    private func load() {
        switch source {
        case .file(let url):
            Task.detached(priority: .userInitiated) {
                let cloud = FineCloud.readPLY(url, maxPoints: 1_200_000)
                await MainActor.run {
                    if let cloud { show(cloud) } else { failure = "El archivo no es una nube de esta app." }
                }
            }
        case .frames(let dir):
            let boxes = ObjectCrop.load(directory: dir)
            let frames = (try? FrameStore.load(directory: dir).count) ?? 0
            builder.build(FineCloudBuilder.Request(directory: dir, frames: frames, boxes: boxes))
        }
    }

    private func show(_ cloud: FineCloud.Cloud) {
        Task.detached(priority: .userInitiated) {
            let geometry = CloudGeometry.make(cloud)
            let points = CloudGeometry.pickPoints(cloud)
            let bounds = cloud.bounds
            await MainActor.run {
                guard let geometry else {
                    failure = "La nube está vacía."
                    return
                }
                center = (bounds.lo + bounds.hi) * 0.5
                size = bounds.hi - bounds.lo
                count = cloud.fileCount
                // en una nube fina se promedia en un radio chico al medir (6 mm redondearía las orillas)
                pickRadius = cloud.spacing > 0 ? max(0.0015, cloud.spacing * 3) : 0.006
                picks = points
                content = SCNNode(geometry: geometry)
                cameraToken += 1
                measure.markScale = max(0.08, min(4, max(size.x, size.y, size.z) / 2))
                if DemoMode.isOn { DemoMode.markReady() }
            }
        }
    }
}
