import Foundation
import UIKit

/// Dónde se procesa un escaneo.
enum ProcessMode: String, CaseIterable, Identifiable {
    case pc        // el iPhone solo captura y la PC arma el modelo
    case phone     // el iPhone arma un modelo STEP por su cuenta

    var id: String { rawValue }
}

/// Cuánto detalle lleva el modelo (número aproximado de caras triangulares, en el STEP y en el STL).
enum StepDetail: String, CaseIterable, Identifiable {
    case light
    case normal
    case detailed
    /// Objeto encuadrado: solo lo de adentro de la caja, con vóxel de 2 mm (STL con todo el detalle y STEP ligero).
    case object

    var id: String { rawValue }

    /// Caras del modelo (en un objeto, las del STL: el STEP lleva `stepFaces`).
    var targetFaces: Int {
        switch self {
        case .light: return 15_000
        case .normal: return 50_000
        case .detailed: return 150_000
        case .object: return 400_000
        }
    }

    /// Caras del STEP cuando el STL lleva más (objeto): un CAD tarda mucho en abrir un STEP de cientos de miles de caras.
    var stepFaces: Int? { self == .object ? 40_000 : nil }

    /// Este nivel solo se puede si el escaneo tiene un objeto encuadrado.
    var needsBox: Bool { self == .object }

    /// Los niveles que se ofrecen: el del objeto solo si hay una caja encuadrada.
    /// Con «Solo objeto» y una caja, el único modelo que tiene sentido es el del objeto.
    static func available(hasBox: Bool, onlyObject: Bool = false) -> [StepDetail] {
        if hasBox && onlyObject { return [.object] }
        return allCases.filter { hasBox || !$0.needsBox }
    }

    /// Cuánto se agranda el vóxel respecto al que elige el programa. Con un vóxel más grueso el modelo ya es liviano
    /// desde la fusión y el simplificador sí llega al número de caras pedido (con el vóxel fino se atora en unas
    /// 76 mil caras por los huecos y las orillas del escaneo). En la prueba con un escaneo sintético de 14 m²:
    /// ligero 15 mil caras (vóxel 20 mm), normal 50 mil (10 mm), detallado 150 mil (6.7 mm).
    var voxelScale: Float {
        switch self {
        case .light: return 3.0
        case .normal: return 1.5
        case .detailed: return 1.0
        case .object: return 1.0
        }
    }

    var fileSuffix: String {
        switch self {
        case .light: return "ligero"
        case .normal: return "normal"
        case .detailed: return "detallado"
        case .object: return "objeto"
        }
    }

    var title: String {
        switch self {
        case .light: return "Ligero"
        case .normal: return "Normal"
        case .detailed: return "Detallado"
        case .object: return "Objeto"
        }
    }

    var menuTitle: String {
        switch self {
        case .light: return "Ligero · unas 15 mil caras (abre rápido en CAD)"
        case .normal: return "Normal · unas 50 mil caras"
        case .detailed: return "Detallado · 150 mil caras (el más fiel, pesado)"
        case .object: return "Objeto encuadrado · máximo detalle (2 mm)"
        }
    }
}

/// Arma en el propio iPhone un modelo 3D a partir de las fotos y la profundidad que grabó el escaneo
/// (carpeta RGBD_…) y lo guarda como STEP y como STL. Todo corre en un hilo aparte y se puede cancelar.
final class PhoneModeler: ObservableObject {

    enum Phase {
        case idle
        case running
        case done
        case failed
    }

    struct Output {
        var stepURL: URL
        var stlURL: URL?
        var faces: Int
        var stlFaces: Int
        var bytes: Int
        var stlBytes: Int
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

    private let work = DispatchQueue(label: "levanta.phonemodeler", qos: .userInitiated)
    private let lock = NSLock()
    private var cancelFlag = false
    private var lastPost = Date.distantPast
    private var bgTask = UIBackgroundTaskIdentifier.invalid
    private var idleBefore = false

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

    // MARK: Solo para las capturas de pantalla de prueba (ver DemoMode): no se usa en la app normal.

    func demo(phase: Phase, progress: Double, stage: String, output: Output?, preview: TriMesh?) {
        self.output = output
        self.preview = preview
        self.progress = progress
        self.stage = stage
        self.phase = phase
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
        idleBefore = UIApplication.shared.isIdleTimerDisabled
        UIApplication.shared.isIdleTimerDisabled = true      // la pantalla no se apaga mientras se arma el modelo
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

    private func isCancelError(_ error: Error) -> Bool {
        if error is ModelPipeline.Cancelled { return true }
        if let s = error as? StepWriter.StepError, case .cancelled = s { return true }
        return false
    }

    // MARK: Proceso completo (hilo de trabajo)

    private func run(framesDir: URL, detail: StepDetail) {
        do {
            if KeyframeRecorder.freeBytes() < 150_000_000 { throw ModelPipeline.Failure.lowSpace }

            // objeto: solo lo que está dentro de las cajas encuadradas (zonas.json de la carpeta)
            var crop: [CropBox] = []
            if detail.needsBox {
                crop = ObjectCrop.load(directory: framesDir)
                if crop.isEmpty { throw ModelPipeline.Failure.noBox }
            }
            let url = ScanStore.stepURL(forFrames: framesDir, detail: detail)
            let built = try ModelPipeline.build(
                framesDir: framesDir, targetFaces: detail.targetFaces, voxelScale: detail.voxelScale, outputURL: url,
                crop: crop, stepFaces: detail.stepFaces,
                progress: { [weak self] p, text, force in self?.report(p, text, force: force) },
                isCancelled: { [weak self] in self?.isCancelled ?? true })

            let result = Output(stepURL: built.stepURL, stlURL: built.stlURL, faces: built.faces,
                                stlFaces: built.stlFaces, bytes: built.bytes, stlBytes: built.stlBytes,
                                voxelMM: Double(built.voxel) * 1000, dimensions: built.dimensions, detail: detail,
                                closedShells: built.closedShells, openShells: built.openShells)
            let meshForPreview = built.mesh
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
        UIApplication.shared.isIdleTimerDisabled = idleBefore
        endBackground()
    }
}
