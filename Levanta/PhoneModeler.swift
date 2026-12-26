import Foundation
import UIKit

/// Dónde se procesa un escaneo.
enum ProcessMode: String, CaseIterable, Identifiable {
    case pc        // el iPhone solo captura y la PC arma el modelo
    case phone     // el iPhone arma un modelo STEP por su cuenta

    var id: String { rawValue }
}

/// Cuánto detalle lleva el modelo STEP (número aproximado de caras triangulares).
enum StepDetail: String, CaseIterable, Identifiable {
    case light
    case normal
    case detailed

    var id: String { rawValue }

    var targetFaces: Int {
        switch self {
        case .light: return 15_000
        case .normal: return 50_000
        case .detailed: return 150_000
        }
    }

    var fileSuffix: String {
        switch self {
        case .light: return "ligero"
        case .normal: return "normal"
        case .detailed: return "detallado"
        }
    }

    var title: String {
        switch self {
        case .light: return "Ligero"
        case .normal: return "Normal"
        case .detailed: return "Detallado"
        }
    }

    var menuTitle: String {
        switch self {
        case .light: return "Ligero · unas 15 mil caras"
        case .normal: return "Normal · unas 50 mil caras"
        case .detailed: return "Detallado · unas 150 mil caras"
        }
    }
}

/// Arma en el propio iPhone un modelo 3D a partir de las fotos y la profundidad que grabó el escaneo
/// (carpeta RGBD_…) y lo guarda como STEP. Todo corre en un hilo aparte y se puede cancelar.
final class PhoneModeler: ObservableObject {

    enum Phase {
        case idle
        case running
        case done
        case failed
    }

    struct Output {
        var stepURL: URL
        var faces: Int
        var bytes: Int
        var voxelMM: Double
        var dimensions: String
        var detail: StepDetail
        var closedShells: Int
        var openShells: Int
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var progress: Double = 0
    @Published private(set) var stage: String = ""
    @Published private(set) var output: Output?
    @Published private(set) var errorText: String?
    @Published private(set) var preview: TriMesh?

    private struct Cancelled: Error {}

    private enum ModelError: LocalizedError {
        case tooFewFrames
        case noSurface
        case lowSpace

        var errorDescription: String? {
            switch self {
            case .tooFewFrames:
                return "El escaneo tiene muy pocas fotos con profundidad. Escanea un poco más y vuelve a intentarlo."
            case .noSurface:
                return "No se encontró superficie suficiente. Escanea con más cobertura (a menos de 3 m, sin moverte muy rápido)."
            case .lowSpace:
                return "El iPhone casi no tiene espacio libre. Borra escaneos viejos en \"Mis escaneos\" y vuelve a intentarlo."
            }
        }
    }

    private let work = DispatchQueue(label: "levanta.phonemodeler", qos: .userInitiated)
    private let lock = NSLock()
    private var cancelFlag = false
    private var lastPost = Date.distantPast
    private var bgTask = UIBackgroundTaskIdentifier.invalid

    private var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelFlag
    }

    private func setCancelled(_ value: Bool) {
        lock.lock()
        cancelFlag = value
        lock.unlock()
    }

    // MARK: Control (hilo principal)

    var isRunning: Bool { phase == .running }

    /// Empieza a armar el modelo de la carpeta `framesDir` (RGBD_…).
    func start(framesDir: URL, detail: StepDetail) {
        if phase == .running { return }
        setCancelled(false)
        progress = 0
        stage = "Leyendo las fotos del escaneo…"
        output = nil
        errorText = nil
        preview = nil
        phase = .running
        lastPost = Date.distantPast
        UIApplication.shared.isIdleTimerDisabled = true
        beginBackground()
        work.async { [weak self] in
            self?.run(framesDir: framesDir, detail: detail)
        }
    }

    func cancel() {
        setCancelled(true)
        if phase == .running { stage = "Cancelando…" }
    }

    /// Cierra el resultado (o el error) y libera la memoria de la vista previa.
    func dismiss() {
        if phase == .running { return }
        output = nil
        preview = nil
        errorText = nil
        progress = 0
        stage = ""
        phase = .idle
    }

    private func beginBackground() {
        endBackground()
        bgTask = UIApplication.shared.beginBackgroundTask(withName: "levanta.step") { [weak self] in
            self?.endBackground()
        }
    }

    private func endBackground() {
        if bgTask != .invalid {
            UIApplication.shared.endBackgroundTask(bgTask)
            bgTask = .invalid
        }
    }

    // MARK: Avance (desde el hilo de trabajo)

    private func report(_ p: Double, _ text: String? = nil, force: Bool = false) {
        let now = Date()
        if !force && now.timeIntervalSince(lastPost) < 0.12 { return }
        lastPost = now
        DispatchQueue.main.async {
            if p > self.progress { self.progress = p }
            if let text = text, self.phase == .running { self.stage = text }
        }
    }

    private func check() throws {
        if isCancelled { throw Cancelled() }
    }

    private func isCancelError(_ error: Error) -> Bool {
        if error is Cancelled { return true }
        if let s = error as? StepWriter.StepError, case .cancelled = s { return true }
        return false
    }

    private func countText(_ n: Int) -> String {
        if n >= 1_000_000 { return String(format: "%.1f millones", Double(n) / 1_000_000) }
        if n >= 1_000 { return String(format: "%.0f mil", Double(n) / 1_000) }
        return "\(n)"
    }

    // MARK: Proceso completo (hilo de trabajo)

    private func run(framesDir: URL, detail: StepDetail) {
        do {
            if KeyframeRecorder.freeBytes() < 150_000_000 { throw ModelError.lowSpace }

            // 1) fotos y poses
            report(0.0, "Leyendo las fotos del escaneo…", force: true)
            let all = try FrameStore.load(directory: framesDir)
            let frames = all.filter { FileManager.default.fileExists(atPath: $0.depthURL.path) }
            if frames.count < 3 { throw ModelError.tooFewFrames }
            try check()

            // 2) tamaño de lo escaneado → tamaño de vóxel
            report(0.03, "Midiendo lo escaneado…", force: true)
            let area = VoxelPlanner.estimateArea(frames: frames, isCancelled: { self.isCancelled })
            try check()
            if area < 0.05 { throw ModelError.noSurface }
            let voxel = VoxelPlanner.chooseVoxel(area: area)
            report(0.08, "Vóxel de \(String(format: "%.1f", Double(voxel) * 1000)) mm", force: true)

            // 3) unir la profundidad de todas las vistas y sacar la superficie
            let fused = try fuse(frames: frames, voxel: voxel, area: area)
            try check()

            // 4) limpiar
            report(0.65, "Limpiando la malla…", force: true)
            let manifold = MeshTools.removeNonManifold(fused).mesh
            let cleaned = MeshTools.dropSmallComponents(manifold)
            if cleaned.triangleCount < 100 { throw ModelError.noSurface }
            try check()

            // 5) simplificar
            var finalMesh = cleaned
            if cleaned.triangleCount > detail.targetFaces {
                report(0.67, "Simplificando el modelo (\(countText(cleaned.triangleCount)) caras)…", force: true)
                let simplifier = QuadricSimplifier(cleaned)
                finalMesh = simplifier.run(target: detail.targetFaces,
                                           progress: { p in self.report(0.67 + 0.25 * p) },
                                           isCancelled: { self.isCancelled })
                try check()
            }
            if finalMesh.triangleCount < 4 { throw ModelError.noSurface }

            // 6) archivo STEP
            report(0.92, "Escribiendo el archivo STEP (\(countText(finalMesh.triangleCount)) caras)…", force: true)
            let url = ScanStore.stepURL(forFrames: framesDir, detail: detail)
            let info = try StepWriter.write(finalMesh, name: url.deletingPathExtension().lastPathComponent, to: url,
                                            progress: { p in self.report(0.92 + 0.08 * p) },
                                            isCancelled: { self.isCancelled })

            var dims = ""
            if let b = finalMesh.bounds {
                dims = String(format: "%.2f × %.2f × %.2f m (X × alto × Z)",
                              b.hi.x - b.lo.x, b.hi.y - b.lo.y, b.hi.z - b.lo.z)
            }
            let result = Output(stepURL: url, faces: info.faces, bytes: info.bytes,
                                voxelMM: Double(voxel) * 1000, dimensions: dims, detail: detail,
                                closedShells: info.closedShells, openShells: info.openShells)
            let meshForPreview = finalMesh
            DispatchQueue.main.async {
                self.output = result
                self.preview = meshForPreview
                self.progress = 1
                self.stage = "Listo"
                self.phase = .done
                self.finishWork()
            }
        } catch {
            if isCancelError(error) {
                DispatchQueue.main.async {
                    self.output = nil
                    self.preview = nil
                    self.errorText = nil
                    self.progress = 0
                    self.stage = ""
                    self.phase = .idle
                    self.finishWork()
                }
            } else {
                let text = error.localizedDescription
                DispatchQueue.main.async {
                    self.errorText = text
                    self.phase = .failed
                    self.finishWork()
                }
            }
        }
    }

    private func finishWork() {
        UIApplication.shared.isIdleTimerDisabled = false
        endBackground()
    }

    /// Une todas las vistas en un volumen de distancias y devuelve la superficie. El volumen (lo que más
    /// memoria ocupa) se libera al salir de esta función, antes de limpiar y simplificar la malla.
    private func fuse(frames: [SavedFrame], voxel: Float, area: Double) throws -> TriMesh {
        let volume = TSDFVolume(voxel: voxel)
        volume.reserve(blocks: VoxelPlanner.expectedBlocks(area: area, voxel: voxel))
        let n = frames.count
        for (k, f) in frames.enumerated() {
            if isCancelled { throw Cancelled() }
            autoreleasepool {
                if let z = FrameStore.readDepth(f) {
                    volume.integrate(depth: z, frame: f)
                }
            }
            report(0.08 + 0.47 * Double(k + 1) / Double(n), "Uniendo la profundidad: vista \(k + 1) de \(n)…")
        }
        if isCancelled { throw Cancelled() }
        report(0.55, "Sacando la superficie…", force: true)
        let mesh = volume.extractSurface(minWeight: 2, isCancelled: { self.isCancelled })
        if isCancelled { throw Cancelled() }
        return mesh
    }
}
