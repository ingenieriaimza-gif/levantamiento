import ARKit
import os
import SceneKit
import Combine

/// Motor de escaneo: lee la profundidad del LiDAR en cada cuadro, la convierte
/// en puntos 3D del mundo con color y la acumula en una rejilla de vóxeles
/// (un punto promedio por cubito), lo que reduce ruido y duplicados.
final class ScanEngine: NSObject, ObservableObject, ARSessionDelegate {

    // MARK: Estado visible en la interfaz (solo se modifica en el hilo principal)
    @Published var isScanning = false {
        willSet {
            if newValue != isScanning {
                Diag.log(newValue ? "Empieza a escanear" : "Detiene el escaneo (\(keyframeCount) cuadros)")
            }
        }
        didSet { if isScanning != oldValue { updateTorch() } }
    }
    /// Flash: se deja activado antes de escanear; la linterna prende solo mientras se escanea.
    @Published var flashOnScan = UserDefaults.standard.bool(forKey: "flashAlEscanear") {
        didSet {
            UserDefaults.standard.set(flashOnScan, forKey: "flashAlEscanear")
            if isScanning { updateTorch() }
        }
    }
    @Published var pointCount = 0
    @Published var trackingText = "Preparando…"
    @Published var trackingOK = false
    @Published var statusMessage: String?
    @Published var lidarAvailable = true
    @Published var showCloud = true
    /// Se perdió la ubicación del iPhone: hay que volver a una zona ya escaneada para seguir.
    @Published var needRelocalize = false
    /// Cómo se pintan los puntos sobre la cámara: color real (por defecto) o cobertura (qué falta por escanear).
    @Published var colorMode: ColorMode = ColorMode(rawValue: UserDefaults.standard.string(forKey: "modoColor") ?? "") ?? .real {
        didSet {
            tintLiveMesh = colorMode == .coverage
            UserDefaults.standard.set(colorMode.rawValue, forKey: "modoColor")
        }
    }
    /// Qué tan finos se dibujan esos puntos (por defecto, puntitos finos como los de la nube de la PC).
    /// (La clave es nueva a propósito: "Finos" ahora es mucho más fino y así todos empiezan con él.)
    @Published var pointStyle: LivePointStyle = LivePointStyle(rawValue: UserDefaults.standard.string(forKey: "estiloPuntosV2") ?? "") ?? .fine {
        didSet { UserDefaults.standard.set(pointStyle.rawValue, forKey: "estiloPuntosV2") }
    }
    /// Qué tanto se oscurece la imagen de la cámara detrás de los puntos (por defecto atenuada: con el color real los puntos
    /// son del mismo color que la cámara y, sobre una pared clara, se confunden con ella).
    @Published var liveBackground: LiveBackground = LiveBackground(rawValue: UserDefaults.standard.string(forKey: "fondoVivo") ?? "") ?? .dim {
        didSet {
            UserDefaults.standard.set(liveBackground.rawValue, forKey: "fondoVivo")
            applyBackground()
        }
    }
    /// Distancia (m) a lo que apunta el centro de la pantalla; nil si no hay lectura.
    @Published var centerDistance: Float?
    /// Indicación corta cuando el seguimiento no es bueno (iniciando, poca textura…); nil si todo va bien.
    @Published var trackingHint: String?
    /// La app no tiene permiso para usar la cámara (hay que activarlo en Ajustes).
    @Published var cameraDenied = false
    /// Calor y memoria del iPhone: si se acercan al límite, la vista previa se aligera para que la app no se cierre.
    let health = SystemHealth()

    enum ColorMode: String, CaseIterable, Identifiable {
        case coverage = "Cobertura"
        case real = "Color real"
        var id: String { rawValue }
    }

    /// Fondo de la vista en vivo: la imagen de la cámara normal, atenuada o tapada del todo (solo la nube).
    enum LiveBackground: String, CaseIterable, Identifiable {
        case normal
        case dim
        case black
        var id: String { rawValue }

        var title: String {
            switch self {
            case .normal: return "Normal"
            case .dim: return "Atenuado"
            case .black: return "Negro"
            }
        }

        /// Opacidad de la capa negra sobre la cámara (0 = nada, 1 = negro total).
        var shade: CGFloat {
            switch self {
            case .normal: return 0
            case .dim: return 0.7
            case .black: return 1
            }
        }

        var symbol: String {
            switch self {
            case .normal: return "sun.max.fill"
            case .dim: return "circle.lefthalf.filled"
            case .black: return "moon.fill"
            }
        }

        var next: LiveBackground {
            switch self {
            case .normal: return .dim
            case .dim: return .black
            case .black: return .normal
            }
        }
    }

    /// Resumen de la nube para la revisión 3D.
    struct CloudStats {
        var points: Int
        var size: SIMD3<Float>     // ancho (x), alto (y), largo (z) en metros
        var center: SIMD3<Float>
        var weak: Int              // puntos con una sola lectura
    }

    // Ajustes (se aplican al reiniciar o al empezar un escaneo nuevo)
    /// Configuración fija (la mejor para levantamientos con la PC): no hay ajustes que mover.
    /// La nube del iPhone es solo una vista previa a 1 cm; la calidad final la hace la PC.
    @Published var voxelSizeCm: Double = 0.5
    @Published var maxDepth: Double = 3.5
    @Published var highConfidenceOnly = true
    @Published var minObservations: Int = 2
    @Published var smoothDepth = false
    /// Quitar personas en tiempo real (segmentación con IA de ARKit, en el chip del iPhone).
    @Published var removePeople = true {
        didSet {
            let on = removePeople
            queue.async { self.activeRemovePeople = on }
            startSession(reset: false)
        }
    }
    /// Borrar ruido: si en una vista nueva el LiDAR ve a través de un punto que ya estaba,
    /// ese punto era ruido (o algo que se movió) y se elimina.
    @Published var cleanNoise = true {
        didSet { let on = cleanNoise; queue.async { self.activeCleanNoise = on } }
    }
    /// Puntos borrados por la limpieza en este escaneo.
    @Published var removedPoints = 0
    /// Hay una persona frente a la cámara y se está ignorando.
    @Published var personInView = false
    @Published var peopleRemovalAvailable = true
    /// Guardar cuadros RGB-D (foto + profundidad + posición) para la fusión de alta calidad.
    @Published var recordRGBD = true
    @Published var keyframeCount = 0
    /// Exposición corta y balance de blancos fijos al escanear (fotos nítidas, color parejo).
    @Published var sharpCapture = true
    /// Te estás moviendo o girando demasiado rápido para fotos nítidas.
    @Published var tooFast = false
    /// El iPhone está quieto: ya se tomaron las lecturas de esta vista y no se agregan más puntos.
    @Published var holdingStill = false
    /// Enviar el escaneo a la PC por red local.
    @Published var streamToPC = true {
        didSet { link.setEnabled(streamToPC) }
    }
    @Published var liveMeshTriangles = 0

    let link = PCLink()
    let liveMeshNode = SCNNode()
    let measure = MeasureController()
    /// Piezas enfocadas (zonas de detalle de 2 mm).
    let focus = FocusController()
    /// Indicación mientras escaneas: acércate, aléjate, lista…
    @Published var guide: ScanGuide?
    /// Avance de cada pieza enfocada (0–100; 100 = lista).
    @Published var zoneProgress: [String: Int] = [:]
    /// Decir las indicaciones en voz alta.
    @Published var voiceGuide: Bool = (UserDefaults.standard.object(forKey: "vozGuia") as? Bool) ?? true {
        didSet { UserDefaults.standard.set(voiceGuide, forKey: "vozGuia") }
    }
    private let coach = ScanCoach()
    private let voice = GuideVoice()
    private var lastCenterDepth: Float?

    // puntos finos (2 mm) dentro de las piezas enfocadas (solo en `queue`)
    private let fineVoxel: Float = 0.002
    private var fineKeyToIndex: [Int64: Int32] = [:]
    private var fineSums: [SIMD3<Float>] = []
    private var fineColorSums: [SIMD3<Float>] = []
    private var fineCounts: [UInt16] = []
    /// Puntos de 2 mm: todo lo que se lee de cerca (≤ 1 m), no solo las piezas enfocadas. Es la definición
    /// real máxima del LiDAR (a 30–60 cm cada lectura cubre 1.5–2.5 mm; 1 mm sería solo ruido).
    private let maxFineVoxels = 8_000_000
    private let fineRange: Float = 1.0          // lecturas a menos de esto también van a la capa de 2 mm
    private let fineDrawRadius: Float = 1.6     // alrededor de ti se dibuja la capa de 2 mm
    private var lastCamPos = SIMD3<Float>(0, 0, 0)

    let pointsNode = SCNNode()
    /// Capa negra pegada a la cámara que atenúa (o tapa) la imagen de fondo; los puntos se dibujan después y no se oscurecen.
    private let shadeNode = SCNNode()
    let occluder = Occluder()
    private(set) var sceneView: ARSCNView?

    // MARK: Estado interno (solo se toca dentro de `queue`)
    private let queue = DispatchQueue(label: "levanta.scan", qos: .userInitiated)
    private var keyToIndex: [Int64: Int32] = [:]
    private var sums: [SIMD3<Float>] = []
    private var colorSums: [SIMD3<Float>] = []
    private var counts: [UInt16] = []
    private var keys: [Int64] = []          // llave de cada vóxel (para borrarlo del índice)
    private var misses: [UInt16] = []       // veces que el LiDAR vio a través del punto
    private var nearCounts: [UInt16] = []   // lecturas tomadas de cerca (≤ 1.5 m): las de buena calidad
    private var closeCounts: [UInt16] = []  // lecturas muy de cerca (≤ 1.0 m): las de calidad excelente
    private var firstDir: [SIMD3<Int8>] = [] // dirección de la primera lectura muy de cerca (0,0,0 = ninguna)
    private var diverse: [Bool] = []        // ya se leyó muy de cerca desde ángulos distintos (≥ 30°)
    private var activeCleanNoise = true
    private var carveCursor = 0
    private var removedTotal = 0
    private var scanning = false
    private var lastProcessTime: TimeInterval = 0
    private var activeVoxel: Float = 0.005
    private var activeMaxDepth: Float = 4.0
    private var activeMinConfidence: UInt8 = 2
    private var activeMinObs: UInt16 = 2
    private var activeSmooth = false
    private var activeRemovePeople = true
    private var personState = false
    private var personFrames = 0
    private let recorder = KeyframeRecorder()
    private var activeRecordRGBD = true
    private var tracking = false
    private var previewTimer: Timer?
    private var previewBusy = false
    private var previewTick = 0                  // hilo principal: con calor o poca memoria se arma la vista más espaciada
    /// Calor o memoria al límite: la nube del iPhone (solo vista previa) deja de crecer. Solo en `queue`.
    private var liveFrozen = false
    private var failureTimes: [Date] = []        // hilo principal: reinicios de la cámara tras un error
    private var lastDistanceTime: TimeInterval = 0
    // movimiento y envío a la PC (solo en `queue`)
    private var lastMotionPose: simd_float4x4?
    private var lastMotionTime: TimeInterval = 0
    private var speedEMA: Float = 0
    private var turnEMA: Float = 0
    private var tooFastState = false
    // pausa cuando no te mueves (solo en `queue`)
    private var anchorPose: simd_float4x4?
    private var stillReadings = 0
    private var stillState = false
    /// Lecturas que se toman de una misma vista antes de pausar (las suficientes para confirmar
    /// cada punto: "lecturas por punto" es 2 por omisión).
    private let readingsPerView = 4
    /// Movimiento mínimo para que cuente como vista nueva.
    private let newViewMove: Float = 0.02          // 2 cm
    private let newViewTurn: Float = 3 * .pi / 180  // 3°
    /// Cerca de una pieza enfocada: vistas nuevas con menos movimiento y más fotos.
    private var nearFocus = false
    private var lastStreamTime: TimeInterval = 0
    private var streamIndex = 0
    private let gaps = GapFinder()
    private var reviewing = false          // mirando Revisar 3D: el seguimiento sigue, pero no se suman puntos
    /// Conectado a la PC ("solo captura"): el iPhone manda fotos y profundidad y la PC arma el modelo. Aquí solo
    /// queda un mapa grueso (un punto cada 2 cm, 1 de cada 16 lecturas, sin la capa de 2 mm) para pintar por
    /// dónde ya pasaste y guiar el recorrido: gasta una fracción de memoria y procesador. Solo en `queue`.
    private var lightMode = false
    /// Lo mismo, para la pantalla: se está escaneando en modo "solo captura" con la PC.
    @Published var pcCapture = false

    /// Dónde se procesa el escaneo: en la PC (el iPhone solo captura) o en el propio iPhone (modelo STEP).
    /// Solo se cambia antes de empezar un escaneo nuevo; se recuerda entre sesiones.
    @Published var processMode: ProcessMode = ProcessMode(rawValue: UserDefaults.standard.string(forKey: "modoProceso") ?? "") ?? .pc {
        didSet { UserDefaults.standard.set(processMode.rawValue, forKey: "modoProceso") }
    }
    /// Arma el modelo STEP en el iPhone a partir de las fotos y la profundidad grabadas.
    let modeler = PhoneModeler()
    /// La nube a detalle del objeto encuadrado, armada en el iPhone con las fotos y la profundidad grabadas.
    let fineCloud = FineCloudBuilder()
    /// El escaneo en curso se procesa en el iPhone: no se manda nada a la PC y todo se graba aquí. Solo en `queue`.
    private var activePhoneMode = false
    /// La cámara se queda en pausa mientras el iPhone arma el modelo (ahorra batería y memoria).
    private var cameraHeldForModel = false

    /// Al abrir/cerrar Revisar 3D en pleno escaneo: la sesión de ARKit no se pausa (así no se corren los objetos al seguir).
    func setReviewing(_ on: Bool) { queue.async { self.reviewing = on } }
    private var sessionName = ""        // solo en el hilo principal
    private var tintLiveMesh = false     // (se actualiza al cambiar colorMode)

    private let maxVoxels = 7_000_000
    private var phoneFullWarned = false
    private var lostWhileScanning = false
    private var relocCheck = 0
    /// Lo ya escaneado lejos de ti se guarda resumido (un punto cada 2 cm) para que la vista nunca se llene.
    private let archiveVoxel: Float = 0.02
    private var archiveKey: [Int64: Int32] = [:]
    private var archSums: [SIMD3<Float>] = []
    private var archColors: [SIMD3<Float>] = []
    private var archCounts: [UInt32] = []
    private var archQuality: [UInt8] = []     // 0 mala · 1 regular · 2 buena · 3 excelente
    private var archivedPoints = 0            // puntos de 5 mm que se resumieron (para el contador)
    private let maxArchive = 25_000_000
    private let processInterval: TimeInterval = 0.09   // ~11 cuadros por segundo
    private let pixelStep = 1                           // todos los píxeles del mapa de profundidad

    // MARK: Vista AR

    func makeView() -> ARSCNView {
        if let v = sceneView { return v }
        let view = ARSCNView(frame: .zero)
        view.automaticallyUpdatesLighting = false
        view.rendersCameraGrain = false
        view.scene.rootNode.addChildNode(occluder.node)
        view.scene.rootNode.addChildNode(pointsNode)
        liveMeshNode.renderingOrder = -1
        view.scene.rootNode.addChildNode(liveMeshNode)
        view.scene.rootNode.addChildNode(focus.root)
        view.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tappedCamera(_:))))
        view.addGestureRecognizer(UIPinchGestureRecognizer(target: self, action: #selector(pinchedCamera(_:))))
        focus.onChange = { [weak self] zones in self?.zonesChanged(zones) }
        coach.onGuide = { [weak self] g, prog in
            guard let self, self.isScanning else { return }
            if self.guide != g { self.guide = g }
            if self.zoneProgress != prog { self.zoneProgress = prog }
            self.voice.handle(g, enabled: self.voiceGuide)
        }
        // menos suavizado en los bordes: los puntos son de tamaño fijo y no lo necesitan; ahorra memoria de video y calor
        view.antialiasingMode = .multisampling2X
        health.onLevelChange = { [weak self] level in self?.healthChanged(level) }
        health.start()
        link.onMesh = { [weak self] data in self?.receiveLiveMesh(data) }
        link.onConnected = { [weak self] in
            guard let self else { return }
            if self.isScanning && self.processMode == .pc { self.link.sendStart(name: self.currentSessionName()) }
            if !self.measure.measures.isEmpty { self.sendMeasures(self.measure.measures) }
            if !self.focus.zones.isEmpty { self.sendZones(self.focus.zones) }
        }
        measure.onChange = { [weak self] list in self?.sendMeasures(list) }
        view.session.delegate = self
        view.session.delegateQueue = queue
        sceneView = view
        startSession(reset: true)
        startPreviewTimer()
        applyBackground()
        link.setEnabled(true)          // siempre busca la PC
        return view
    }

    private func startSession(reset: Bool) {
        guard let view = sceneView else { return }
        let config = ARWorldTrackingConfiguration()
        if ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) {
            config.frameSemantics.insert(.sceneDepth)
            if ARWorldTrackingConfiguration.supportsFrameSemantics(.smoothedSceneDepth) {
                config.frameSemantics.insert(.smoothedSceneDepth)
            }
        } else {
            lidarAvailable = false
            statusMessage = "Este dispositivo no tiene LiDAR."
        }
        let peopleSemantics: ARConfiguration.FrameSemantics = [.sceneDepth, .personSegmentationWithDepth]
        if removePeople {
            if ARWorldTrackingConfiguration.supportsFrameSemantics(peopleSemantics) {
                config.frameSemantics.insert(.personSegmentationWithDepth)
                peopleRemovalAvailable = true
            } else {
                peopleRemovalAvailable = false
            }
        }
        config.worldAlignment = .gravity
        config.planeDetection = [.horizontal, .vertical]       // para avisar qué piso o pared falta por leer
        // Fotos de 12 MP: si iOS ofrece un formato pensado para capturarlas y no cambia la resolución
        // del video normal (la profundidad y el seguimiento quedan igual), se usa.
        // Video 4K (3840×2160): fotos con el doble de detalle y sin sonido de obturador. Si este iPhone no entrega
        // profundidad con ese formato, o la profundidad no cubre lo mismo que la foto, se vuelve al formato normal.
        usingHiRes = false
        if Self.highResPhotos,
           let hr = ARWorldTrackingConfiguration.recommendedVideoFormatForHighResolutionFrameCapturing,
           hr.imageResolution.width <= 2000 {
            config.videoFormat = hr
        }
        if Self.hiResVideo, !UserDefaults.standard.bool(forKey: "hiResMalo"),
           let f4k = ARWorldTrackingConfiguration.recommendedVideoFormatFor4KResolution {
            config.videoFormat = f4k
            usingHiRes = true
            hiResFramesChecked = 0
        }
        if reset { queue.async { self.gaps.reset() } }
        let options: ARSession.RunOptions = reset ? [.resetTracking, .removeExistingAnchors] : []
        view.session.run(config, options: options)
    }

    /// Vuelve a encender la cámara (por ejemplo, al regresar de Ajustes después de darle permiso a la app).
    func restartCamera() {
        cameraDenied = false
        startSession(reset: true)
    }

    // MARK: Controles

    func toggleScanning() {
        let start = !isScanning
        isScanning = start
        if !start { guide = nil }
        if start { fineCloud.cancel() }          // escanear tiene prioridad sobre armar la nube a detalle
        // (con flash, la exposición se fija después de que prende: ver updateTorch)
        if start && sharpCapture && !flashOnScan { CameraTuning.apply(sharp: true) }
        let phone = processMode == .phone
        if start && link.isConnected && !phone {
            link.sendStart(name: currentSessionName())
            sendZones(focus.current())          // por si el objeto se encuadró antes de conectar
        }
        let voxel = Float(voxelSizeCm / 100.0)
        let depth = Float(maxDepth)
        let conf: UInt8 = highConfidenceOnly ? 2 : 1
        let minObs = UInt16(max(1, minObservations))
        let smooth = smoothDepth
        let rgbd = recordRGBD || phone              // el modelo del iPhone se arma con las fotos y la profundidad grabadas
        let pcMode = streamToPC && link.isConnected && !phone
        queue.async {
            self.activeSmooth = smooth
            self.activeRecordRGBD = rgbd
            if start && rgbd && !self.recorder.isActive {
                do {
                    try self.recorder.begin()
                    self.persistZones(self.focus.current())          // las cajas encuadradas antes de empezar también se guardan
                } catch {
                    DispatchQueue.main.async {
                        self.statusMessage = "No se pudo iniciar la grabación RGB-D: \(error.localizedDescription)"
                    }
                }
            }
            if start && self.sums.isEmpty {
                // el modo se decide al empezar un escaneo nuevo y se conserva hasta borrarlo
                self.activePhoneMode = phone
                self.lightMode = pcMode
                self.activeVoxel = pcMode ? 0.01 : voxel          // solo captura: mapa de 1 cm (fino y ligero)
                DispatchQueue.main.async { self.pcCapture = pcMode }
            }
            self.activeMaxDepth = depth
            self.activeMinConfidence = conf
            self.activeMinObs = minObs
            self.scanning = start
        }
    }

    /// Prende la linterna mientras se escanea (si el flash está activado) y la apaga al parar.
    /// La exposición fija se ajusta ya con la luz prendida; si no, las fotos saldrían quemadas u oscuras.
    private func updateTorch() {
        let on = isScanning && flashOnScan
        guard let device = ARWorldTrackingConfiguration.configurableCaptureDeviceForPrimaryCamera,
              device.hasTorch else { return }
        let was = device.torchMode == .on
        guard on || was else { return }
        CameraTuning.apply(sharp: false)
        do {
            try device.lockForConfiguration()
            if on && device.isTorchAvailable {
                try? device.setTorchModeOn(level: 0.7)        // a tope calienta más y brilla en piezas lisas
            } else {
                device.torchMode = .off
            }
            device.unlockForConfiguration()
        } catch {
            statusMessage = "No se pudo usar el flash."
        }
        if isScanning && sharpCapture {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) { [weak self] in
                if let self, self.isScanning { CameraTuning.apply(sharp: true) }
            }
        }
    }

    // MARK: Objetos encuadrados

    /// Toque en la cámara: solo cuenta mientras se está encuadrando (botón «Objeto»); identifica el objeto bajo el
    /// dedo y le pone su caja. Así un toque sin querer no deja cajas por todos lados.
    @objc private func tappedCamera(_ g: UITapGestureRecognizer) {
        guard focus.framing, let v = sceneView, let frame = v.session.currentFrame else { return }
        let o = v.window?.windowScene?.interfaceOrientation ?? .portrait
        focus.select(at: g.location(in: v), viewSize: v.bounds.size, frame: frame, orientation: o)
    }

    /// Pellizco: agranda o achica la caja elegida (se ve al momento; al soltar se guarda y se manda a la PC).
    @objc private func pinchedCamera(_ g: UIPinchGestureRecognizer) {
        switch g.state {
        case .began: focus.pinchBegan()
        case .changed: focus.pinchChanged(scale: g.scale)
        case .ended, .cancelled, .failed: focus.pinchEnded()
        default: break
        }
    }

    /// Botón «Objeto»: el siguiente toque encuadra lo que toques (o cancela el encuadre).
    func toggleFraming() {
        focus.toggleFraming()
    }

    private func zonesChanged(_ zones: [FocusZone]) {
        sendZones(zones)
        // se guardan con el escaneo del iPhone (para procesarlo después en la PC y para crear el modelo «Objeto»);
        // en `queue`, la misma cola que abre y cierra la grabación
        queue.async { self.persistZones(zones) }
    }

    /// Escribe zonas.json en la carpeta de la grabación en curso (si la hay). Se llama también al empezar y al terminar la
    /// grabación: las cajas que se encuadraron antes de empezar a escanear también quedan guardadas.
    private func persistZones(_ zones: [FocusZone]) {
        guard let dir = recorder.directory,
              let data = try? JSONSerialization.data(withJSONObject: ["zonas": zones.map { $0.json },
                                                                     "solo": focus.onlyObject] as [String: Any]) else { return }
        try? data.write(to: dir.appendingPathComponent(ObjectCrop.fileName), options: .atomic)
    }

    /// La carpeta de la grabación en curso (para «Revisar con Claude»), ya con las cajas guardadas.
    func currentFramesDirectory(_ done: @escaping (URL?) -> Void) {
        let zones = focus.current()
        queue.async {
            self.persistZones(zones)
            let dir = self.recorder.directory
            DispatchQueue.main.async { done(dir) }
        }
    }

    /// Con qué armar la nube a detalle del escaneo en curso: su carpeta de tomas y las cajas encuadradas.
    /// nil si no se encuadró nada o el iPhone no guardó fotos (conectado a la PC, las fotos se van a la PC).
    func objectMaterial(_ done: @escaping (FineCloudBuilder.Request?) -> Void) {
        let zones = focus.current()
        queue.async {
            self.persistZones(zones)
            var request: FineCloudBuilder.Request?
            if let dir = self.recorder.directory, self.recorder.count >= 5, !zones.isEmpty {
                self.recorder.flush()          // que las últimas fotos ya estén en disco
                request = FineCloudBuilder.Request(directory: dir, frames: self.recorder.count,
                                                   boxes: zones.map { $0.box })
            }
            DispatchQueue.main.async { done(request) }
        }
    }

    func sendZones(_ zones: [FocusZone]) {
        guard link.isConnected else { return }
        if let d = FrameCodec.pack(kind: 6, header: ["zonas": zones.map { $0.json }, "solo": focus.onlyObject] as [String: Any]) { link.send(d, important: true) }
    }

    func reset() {
        if link.isConnected, processMode == .pc, let d = FrameCodec.pack(kind: 4, header: [:]) {
            link.send(d, important: true)            // la PC descarta lo recibido de este escaneo
        }
        isScanning = false
        measure.clear()
        fineCloud.clear()
        focus.clear()
        pointCount = 0
        pointsNode.geometry = nil
        occluder.clear()
        liveMeshNode.geometry = nil
        lastLiveMesh = nil
        lastLiveMeshTime = nil
        liveMeshTriangles = 0
        tooFast = false
        holdingStill = false
        guide = nil
        zoneProgress = [:]
        voice.reset()
        queue.async { self.coach.reset(); self.gaps.reset() }
        queue.async { self.anchorPose = nil; self.stillReadings = 0; self.stillState = false }
        CameraTuning.apply(sharp: false)
        sessionName = ""
        pointsNode.isHidden = false
        needRelocalize = false
        queue.async { self.lostWhileScanning = false }
        queue.async {
            self.streamIndex = 0
            self.lastMotionPose = nil
        }
        let voxel = Float(voxelSizeCm / 100.0)
        queue.async {
            self.scanning = false
            self.recorder.discard()
            DispatchQueue.main.async { self.keyframeCount = 0 }
            self.keyToIndex.removeAll(keepingCapacity: false)
            self.sums.removeAll(keepingCapacity: false)
            self.colorSums.removeAll(keepingCapacity: false)
            self.counts.removeAll(keepingCapacity: false)
            self.keys.removeAll(keepingCapacity: false)
            self.misses.removeAll(keepingCapacity: false)
            self.nearCounts.removeAll(keepingCapacity: false)
            self.fineKeyToIndex.removeAll(keepingCapacity: false)
            self.fineSums.removeAll(keepingCapacity: false)
            self.fineColorSums.removeAll(keepingCapacity: false)
            self.fineCounts.removeAll(keepingCapacity: false)
            self.closeCounts.removeAll(keepingCapacity: false)
            self.firstDir.removeAll(keepingCapacity: false)
            self.diverse.removeAll(keepingCapacity: false)
            self.carveCursor = 0
            self.archiveKey.removeAll(keepingCapacity: false)
            self.archSums.removeAll(keepingCapacity: false)
            self.archColors.removeAll(keepingCapacity: false)
            self.archCounts.removeAll(keepingCapacity: false)
            self.archQuality.removeAll(keepingCapacity: false)
            self.archivedPoints = 0
            self.phoneFullWarned = false
            self.removedTotal = 0
            DispatchQueue.main.async { self.removedPoints = 0 }
            self.activeVoxel = voxel
            self.activePhoneMode = false
            DispatchQueue.main.async {
                if !self.cameraHeldForModel { self.startSession(reset: true) }
            }
        }
    }

    /// Seguir escaneando aunque no se haya regresado a la zona anterior (empieza a partir de aquí).
    func resumeHere() {
        needRelocalize = false
        queue.async {
            self.lostWhileScanning = false
            // si la cámara sigue intentando reubicarse (no se regresó a la zona anterior), se empieza de nuevo desde aquí;
            // sin esto el escaneo se quedaba esperando para siempre
            if !self.tracking { DispatchQueue.main.async { self.startSession(reset: true) } }
        }
    }

    /// ¿Lo que ve el LiDAR ahora coincide con puntos ya escaneados? (en `queue`)
    private func matchesScanned(_ frame: ARFrame) -> Bool {
        guard let depthData = frame.sceneDepth ?? frame.smoothedSceneDepth,
              let confMap = depthData.confidenceMap else { return false }
        let dm = depthData.depthMap
        CVPixelBufferLockBaseAddress(dm, .readOnly); CVPixelBufferLockBaseAddress(confMap, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(dm, .readOnly); CVPixelBufferUnlockBaseAddress(confMap, .readOnly) }
        guard let dBase = CVPixelBufferGetBaseAddress(dm), let cBase = CVPixelBufferGetBaseAddress(confMap) else { return false }
        let dw = CVPixelBufferGetWidth(dm), dh = CVPixelBufferGetHeight(dm)
        guard dw > 8, dh > 8, CVPixelBufferGetWidth(confMap) >= dw, CVPixelBufferGetHeight(confMap) >= dh else { return false }
        let dRow = CVPixelBufferGetBytesPerRow(dm), cRow = CVPixelBufferGetBytesPerRow(confMap)
        let K = frame.camera.intrinsics
        let img = frame.camera.imageResolution
        let sx = Float(dw) / Float(img.width), sy = Float(dh) / Float(img.height)
        let fx = K[0][0] * sx, fy = K[1][1] * sy
        let cx = (K[2][0] + 0.5) * sx - 0.5, cy = (K[2][1] + 0.5) * sy - 0.5
        let T = frame.camera.transform
        let inv = 1 / activeVoxel
        let half: Int64 = 1 << 20
        var samples = 0, hits = 0
        for v in stride(from: 3, to: dh, by: 6) {
            let dp = dBase.advanced(by: v * dRow).assumingMemoryBound(to: Float32.self)
            let cp = cBase.advanced(by: v * cRow).assumingMemoryBound(to: UInt8.self)
            for u in stride(from: 3, to: dw, by: 6) {
                let d = dp[u]
                guard cp[u] >= 2, d.isFinite, d > 0.3, d < 3.0 else { continue }
                let pw = T * SIMD4<Float>((Float(u) - cx) * d / fx, -(Float(v) - cy) * d / fy, -d, 1)
                let bx = Int64((pw.x * inv).rounded(.down)), by = Int64((pw.y * inv).rounded(.down))
                let bz = Int64((pw.z * inv).rounded(.down))
                samples += 1
                var found = false
                outer: for dx in -1...1 { for dy in -1...1 { for dz in -1...1 {
                    let key = ((bx + Int64(dx) + half) << 42) | ((by + Int64(dy) + half) << 21) | (bz + Int64(dz) + half)
                    if keyToIndex[key] != nil { found = true; break outer }
                } } }
                if found { hits += 1 }
            }
        }
        return samples >= 150 && Float(hits) / Float(samples) >= 0.55
    }

    func updateMinObservations(_ value: Int) {
        let v = UInt16(max(1, value))
        queue.async { self.activeMinObs = v }
    }

    // MARK: ARSessionDelegate (se llama en `queue`)

    func session(_ session: ARSession, didAdd anchors: [ARAnchor]) { gaps.add(anchors) }
    func session(_ session: ARSession, didUpdate anchors: [ARAnchor]) { gaps.add(anchors) }
    func session(_ session: ARSession, didRemove anchors: [ARAnchor]) { gaps.remove(anchors) }

    /// ¿Hay lectura del LiDAR en este punto? (capa fina de 5 mm o resumen de 2 cm)
    private func voxelOccupied(_ p: SIMD3<Float>) -> Bool {
        let half: Int64 = 1 << 20
        let inv = 1 / activeVoxel
        let k = ((Int64((p.x * inv).rounded(.down)) + half) << 42) |
                ((Int64((p.y * inv).rounded(.down)) + half) << 21) | (Int64((p.z * inv).rounded(.down)) + half)
        if keyToIndex[k] != nil { return true }
        let ia = 1 / archiveVoxel
        let ka = ((Int64((p.x * ia).rounded(.down)) + half) << 42) |
                 ((Int64((p.y * ia).rounded(.down)) + half) << 21) | (Int64((p.z * ia).rounded(.down)) + half)
        return archiveKey[ka] != nil
    }

    /// ¿La posición y la cámara del cuadro son números válidos? Un solo NaN en la posición hace que Swift cierre la app
    /// al convertirlo a entero (llave del vóxel); con este filtro ese cuadro simplemente se salta.
    private static func frameIsSane(_ frame: ARFrame) -> Bool {
        func finite(_ v: SIMD4<Float>) -> Bool { v.x.isFinite && v.y.isFinite && v.z.isFinite && v.w.isFinite }
        let t = frame.camera.transform
        guard finite(t.columns.0), finite(t.columns.1), finite(t.columns.2), finite(t.columns.3) else { return false }
        let k = frame.camera.intrinsics
        let r = frame.camera.imageResolution
        return k[0][0].isFinite && k[0][0] > 1 && k[1][1].isFinite && k[1][1] > 1
            && k[2][0].isFinite && k[2][1].isFinite && r.width > 1 && r.height > 1
    }

    func session(_ session: ARSession, didUpdate frame: ARFrame) {
        guard Self.frameIsSane(frame) else { return }
        if usingHiRes { checkHiRes(frame) }
        if frame.timestamp - lastDistanceTime >= 0.25 {
            lastDistanceTime = frame.timestamp
            let d = centerDepth(frame)
            lastCenterDepth = d
            DispatchQueue.main.async { self.centerDistance = d }
        }
        guard scanning, tracking, !reviewing else { return }
        noteProgress(frame.timestamp)
        if showCloud { occluder.update(frame: frame) }
        if lostWhileScanning {
            // después de perder la ubicación solo se sigue si lo que ve el LiDAR coincide con lo ya
            // escaneado; si no, la posición quedó corrida y se duplicarían superficies
            relocCheck &+= 1
            guard relocCheck % 3 == 0 else { return }
            if matchesScanned(frame) {
                lostWhileScanning = false
                DispatchQueue.main.async {
                    self.needRelocalize = false
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                }
            } else {
                return
            }
        }
        guard frame.timestamp - lastProcessTime >= processInterval else { return }
        lastProcessTime = frame.timestamp
        let chosen = activeSmooth ? (frame.smoothedSceneDepth ?? frame.sceneDepth)
                                  : (frame.sceneDepth ?? frame.smoothedSceneDepth)
        var mask: [Bool]?
        if activeRemovePeople, let dm = chosen?.depthMap {
            mask = FrameCodec.personMask(frame, w: CVPixelBufferGetWidth(dm), h: CVPixelBufferGetHeight(dm))
        }
        updatePersonIndicator(mask != nil)
        updateMotion(frame)
        let zones = focus.current()
        let camT = frame.camera.transform
        let camP = SIMD3<Float>(camT.columns.3.x, camT.columns.3.y, camT.columns.3.z)
        nearFocus = zones.contains { $0.distance(to: camP) < 1.0 }
        gaps.check(frame: frame, occupied: { self.voxelOccupied($0) })
        coach.gapHint = gaps.current(frame.timestamp)
        // si no te mueves, la misma vista ya está leída: no se agregan más puntos ni se manda a la PC
        guard isNewView(frame.camera.transform) else {
            coach.guide(frame: frame, zones: zones, centerDepth: lastCenterDepth)
            return
        }
        let stats = integrate(frame, mask: mask)
        coach.ingest(stats, frame: frame, zones: zones)
        coach.guide(frame: frame, zones: zones, centerDepth: lastCenterDepth)
        var savedKeyframe = false
        if activeRecordRGBD && recorder.isActive, let depth = chosen,
           recorder.consider(frame: frame, depth: depth, mask: mask, dense: nearFocus,
                             saveLocal: !link.isConnected || activePhoneMode) {
            savedKeyframe = true
            let n = recorder.selected
            DispatchQueue.main.async { self.keyframeCount = n }
            if recorder.phoneFull && !phoneFullWarned {
                phoneFullWarned = true
                let pc = link.isConnected && !activePhoneMode
                let phone = activePhoneMode
                DispatchQueue.main.async {
                    if phone {
                        self.statusMessage = "El iPhone casi no tiene espacio: ya no se guardan más vistas para el STEP. Termina el escaneo o libera espacio."
                    } else {
                        self.statusMessage = pc
                            ? "El iPhone se quedó sin espacio: las fotos nuevas se siguen guardando en la PC."
                            : "El iPhone se quedó sin espacio y no hay PC conectada: conéctala para seguir guardando fotos."
                    }
                }
            }
        }
        if savedKeyframe { requestHighRes(session: session, at: frame.timestamp) }
        if link.isConnected, !activePhoneMode, let depth = chosen,
           savedKeyframe || frame.timestamp - lastStreamTime >= 0.15 {
            lastStreamTime = frame.timestamp
            streamFrame(frame, depth: depth, keyframe: savedKeyframe, mask: mask)
        }
    }

    /// true mientras haya que tomar lecturas: al moverse 2 cm o girar 3° desde la última vista,
    /// o en las primeras lecturas de una vista nueva.
    private func isNewView(_ T: simd_float4x4) -> Bool {
        var moved = true
        if let A = anchorPose {
            let dp = simd_distance(SIMD3<Float>(T.columns.3.x, T.columns.3.y, T.columns.3.z),
                                   SIMD3<Float>(A.columns.3.x, A.columns.3.y, A.columns.3.z))
            var ang = (simd_quatf(A).inverse * simd_quatf(T)).angle
            if ang > .pi { ang = 2 * .pi - ang }
            moved = nearFocus ? (dp > newViewMove * 0.5 || ang > newViewTurn * 0.6)
                              : (dp > newViewMove || ang > newViewTurn)
        }
        if moved {
            anchorPose = T
            stillReadings = 1
        } else {
            stillReadings += 1
        }
        let still = stillReadings > readingsPerView
        if still != stillState {
            stillState = still
            DispatchQueue.main.async { self.holdingStill = still }
        }
        return !still
    }

    /// Indicador "persona ignorada" con un poco de histéresis para que no parpadee.
    private func updatePersonIndicator(_ seen: Bool) {
        personFrames = seen ? min(personFrames + 1, 6) : max(personFrames - 1, 0)
        let state = personState ? personFrames > 0 : personFrames >= 2
        if state != personState {
            personState = state
            DispatchQueue.main.async { self.personInView = state }
        }
    }

    /// Velocidad de avance y de giro (suavizadas) para avisar cuando hay que ir más despacio.
    private func updateMotion(_ frame: ARFrame) {
        let T = frame.camera.transform
        defer { lastMotionPose = T; lastMotionTime = frame.timestamp }
        guard let L = lastMotionPose else { return }
        let dt = Float(frame.timestamp - lastMotionTime)
        guard dt > 0.01 && dt < 1 else { return }
        let dp = simd_distance(SIMD3<Float>(T.columns.3.x, T.columns.3.y, T.columns.3.z),
                               SIMD3<Float>(L.columns.3.x, L.columns.3.y, L.columns.3.z))
        var ang = (simd_quatf(L).inverse * simd_quatf(T)).angle
        if ang > .pi { ang = 2 * .pi - ang }
        speedEMA = 0.7 * speedEMA + 0.3 * (dp / dt)
        turnEMA = 0.7 * turnEMA + 0.3 * (ang / dt * 180 / .pi)
        let fast = speedEMA > 0.45 || turnEMA > 32
        let calm = speedEMA < 0.30 && turnEMA < 22
        if fast != tooFastState && (fast || calm) {
            tooFastState = fast
            DispatchQueue.main.async { self.tooFast = fast }
        }
    }

    // MARK: Fotos de 12 MP (4032×3024) para la textura

    /// Fotos de 12 MP (iOS reproduce el sonido de obturador en cada una; es normal).
    static let highResPhotos = true
    static let hiResVideo = false
    private var usingHiRes = false
    private var hiResFramesChecked = 0

    /// Comprueba (en los primeros cuadros) que el formato 4K trae profundidad que cubre lo mismo que la foto.
    /// Si no, lo recuerda y reinicia la sesión con el formato normal (sin perder la posición).
    private func checkHiRes(_ frame: ARFrame) {
        guard usingHiRes else { return }
        hiResFramesChecked += 1
        if let d = frame.sceneDepth ?? frame.smoothedSceneDepth {
            let dw = Double(CVPixelBufferGetWidth(d.depthMap)), dh = Double(CVPixelBufferGetHeight(d.depthMap))
            let iw = Double(frame.camera.imageResolution.width), ih = Double(frame.camera.imageResolution.height)
            if abs(dw / dh - iw / ih) / (iw / ih) < 0.03 {
                usingHiRes = false            // todo bien; ya no se revisa
                return
            }
        } else if hiResFramesChecked < 90 {
            return
        }
        usingHiRes = false
        UserDefaults.standard.set(true, forKey: "hiResMalo")
        DispatchQueue.main.async {
            self.statusMessage = "Este iPhone no combina video 4K con el LiDAR: se usa el formato normal."
            self.startSession(reset: false)
        }
    }

    private var droppedFrames = 0
    private var lastDiagTime: TimeInterval = 0

    /// Cada 10 s deja en el reporte cómo va el escaneo (si la app se cierra, se sabe en qué estado iba).
    private func noteProgress(_ time: TimeInterval) {
        guard time - lastDiagTime >= 10 else { return }
        lastDiagTime = time
        Diag.log("Escaneando: \(sums.count) puntos · memoria libre \(os_proc_available_memory() / 1_048_576) MB · "
                 + "por enviar \(link.backlogBytes / 1_000_000) MB · cuadros no enviados \(droppedFrames)")
    }

    private let hrLock = NSLock()
    private let hrQueue = DispatchQueue(label: "levanta.hr", qos: .userInitiated)
    private var hrBusy = false
    private var hrLastTime: TimeInterval = 0
    private var hrFailures = 0
    private var hrSent = 0
    private var hrDisabled = false

    /// En cada foto clave pide a iOS una foto de máxima resolución (con su propia posición e intrínsecos)
    /// y la manda a la PC, que la usa para la textura. La profundidad y la fusión siguen con los cuadros normales.
    private func requestHighRes(session: ARSession, at time: TimeInterval) {
        guard Self.highResPhotos, link.isConnected, health.level == .normal,
              time - hrLastTime >= 1.2, link.backlogBytes <= 8_000_000 else { return }
        hrLock.lock()
        if hrBusy { hrLock.unlock(); return }
        hrBusy = true
        hrLock.unlock()
        hrLastTime = time
        session.captureHighResolutionFrame { [weak self] hrFrame, error in
            guard let self else { return }
            guard let hrFrame, error == nil else {
                self.hrLock.lock()
                self.hrBusy = false
                self.hrFailures += 1
                self.hrLock.unlock()
                return
            }
            self.hrQueue.async {
              autoreleasepool {
                if let jpg = FrameCodec.jpeg(hrFrame, scale: 1.0, quality: 0.93) {
                    var h = FrameCodec.header(hrFrame, index: 0, scale: 1.0)
                    h["nj"] = jpg.count
                    if let msg = FrameCodec.pack(kind: 7, header: h, payload: [jpg]) {
                        self.link.send(msg, important: true)
                    }
                }
              }
                self.hrLock.lock()
                self.hrBusy = false
                self.hrSent += 1
                self.hrLock.unlock()
            }
        }
    }

    /// Envía un cuadro completo (foto a resolución completa, profundidad, confianza y posición) a la PC.
    private func streamFrame(_ frame: ARFrame, depth: ARDepthData, keyframe: Bool, mask: [Bool]?) {
        // Los cuadros que no son fotos clave sirven para la FORMA: lo valioso es su profundidad, que pesa poco.
        // Antes, si la red estaba ocupada (fotos de 12 MP en camino) se tiraban completos, y la PC se quedaba sin
        // la profundidad de zonas que el iPhone sí mostraba como escaneadas → huecos en el modelo.
        // Ahora nunca se tiran: si la red va cargada se mandan con una foto chiquita, pero con toda su profundidad.
        let backlog = link.backlogBytes
        // Lo que no ha salido se queda en la memoria del iPhone: sin un tope bajo iOS cerraba la app y la PC
        // mostraba lo escaneado con minutos de atraso.
        if backlog > (keyframe ? 40_000_000 : 12_000_000) {
            droppedFrames += 1
            return
        }
        let congested = !keyframe && backlog > 4_000_000
        let big = CVPixelBufferGetWidth(frame.capturedImage) > 2500
        let sc: CGFloat = keyframe ? 1.0 : (congested ? (big ? 0.15 : 0.3) : (big ? 0.5 : 1.0))
        guard let jpg = FrameCodec.jpeg(frame, scale: sc, quality: congested ? 0.6 : 0.85),
              let dc = FrameCodec.depthAndConfidence(depth, mask: mask) else { return }
        var h = FrameCodec.header(frame, index: streamIndex, scale: Float(sc))
        h["dw"] = dc.w
        h["dh"] = dc.h
        h["kf"] = keyframe
        h["nj"] = jpg.count
        h["nd"] = dc.depth.count
        h["nc"] = dc.conf.count
        guard let msg = FrameCodec.pack(kind: 1, header: h, payload: [jpg, dc.depth, dc.conf]) else { return }
        streamIndex += 1
        link.send(msg, important: true)
    }

    private func currentSessionName() -> String {
        if sessionName.isEmpty {
            let f = DateFormatter()
            f.locale = Locale(identifier: "es_MX")
            f.dateFormat = "yyyy-MM-dd_HH-mm-ss"
            sessionName = f.string(from: Date())
        }
        return sessionName
    }

    /// Envía las medidas hechas en el iPhone a la PC (mismas coordenadas que el modelo).
    /// `carpeta`: medidas sobre un modelo terminado (se guardan con ese escaneo en la PC).
    func sendMeasures(_ list: [MeasureController.Measure], carpeta: String? = nil) {
        guard link.isConnected else { return }
        let items: [[String: Any]] = list.map { m in
            ["id": m.id, "nombre": m.name, "a": [m.a.x, m.a.y, m.a.z], "b": [m.b.x, m.b.y, m.b.z]]
        }
        var h: [String: Any] = ["medidas": items]
        if let carpeta { h["carpeta"] = carpeta }
        if let d = FrameCodec.pack(kind: 5, header: h) { link.send(d, important: true) }
    }

    /// Termina el escaneo y le pide a la PC que procese todo en alta calidad.
    func finishOnPC() {
        if isScanning { toggleScanning() }
        link.sendEnd()
        sessionName = ""
        queue.async { self.streamIndex = 0 }
    }

    /// Termina el escaneo y arma el modelo STEP en el propio iPhone con las fotos y la profundidad grabadas.
    func finishOnPhone(detail: StepDetail) {
        if modeler.isRunning { return }
        if isScanning { toggleScanning() }
        queue.async {
            self.scanning = false
            // cierra la grabación (escribe meta.json) y deja la carpeta para armar el modelo y para repetirlo después
            self.persistZones(self.focus.current())
            guard let dir = self.recorder.finish() else {
                DispatchQueue.main.async {
                    self.statusMessage = "No hay vistas guardadas para armar el modelo. Escanea un poco más."
                }
                return
            }
            DispatchQueue.main.async {
                self.keyframeCount = 0
                self.startModel(framesDir: dir, detail: detail, releaseScan: true)
            }
        }
    }

    /// Arma un modelo STEP con una carpeta de vistas del iPhone (RGBD_…).
    /// Con `releaseScan` (recién terminado el escaneo) se libera la nube en vivo; sin escaneo en curso, la cámara
    /// queda en pausa mientras se arma el modelo para dejarle la memoria y la batería.
    func startModel(framesDir: URL, detail: StepDetail, releaseScan: Bool = false) {
        if modeler.isRunning { return }
        if releaseScan || (!isScanning && pointCount == 0) {
            cameraHeldForModel = true
            sceneView?.session.pause()
            if releaseScan { reset() }
        }
        modeler.start(framesDir: framesDir, detail: detail)
    }

    /// «Pieza en la mano» usa la cámara por su cuenta: ARKit se pausa mientras esa pantalla está abierta.
    func pauseCameraForHand() {
        guard !isScanning else { return }
        cameraHeldForModel = true
        sceneView?.session.pause()
    }

    /// Al cerrar la ventana del modelo: la cámara vuelve a prenderse.
    func resumeCameraAfterModel() {
        guard cameraHeldForModel else { return }
        cameraHeldForModel = false
        startSession(reset: true)
    }

    /// Último modelo en vivo que mandó la PC (para verlo y medirlo en Revisar 3D).
    private(set) var lastLiveMesh: Data?
    private(set) var lastLiveMeshTime: Date?

    private func receiveLiveMesh(_ data: Data) {
        lastLiveMesh = data
        lastLiveMeshTime = Date()
        // En la cámara solo se ven los puntos del iPhone (pintados por calidad): la superficie de la PC
        // tapaba la vista. Se guarda para Revisar 3D ("En vivo (PC)").
        if let u = FrameCodec.unpack(data), let nt = (u.header["nt"] as? NSNumber)?.intValue {
            DispatchQueue.main.async { self.liveMeshTriangles = nt }
        }
    }

    func session(_ session: ARSession, cameraDidChangeTrackingState camera: ARCamera) {
        let ok: Bool
        let text: String          // corto: cabe en la cápsula de arriba
        var hint: String?         // la indicación completa, en un aviso aparte
        switch camera.trackingState {
        case .normal:
            ok = true; text = "Estable"
        case .notAvailable:
            ok = false; text = "Sin seguimiento"
            hint = "El seguimiento no está disponible. Mueve el iPhone despacio."
        case .limited(let reason):
            ok = false
            switch reason {
            case .initializing:
                text = "Iniciando…"
                hint = "Mueve el iPhone despacio para empezar."
            case .excessiveMotion:
                text = "Muy rápido"
                hint = "Más despacio: se está perdiendo el seguimiento."
            case .insufficientFeatures:
                text = "Poca textura"
                hint = "Apunta a una zona con más detalle."
            case .relocalizing:
                text = "Reubicando…"
                hint = "Apunta a algo que ya escaneaste."
            @unknown default:
                text = "Limitado"
            }
        }
        tracking = ok
        if !ok && scanning && sums.count > 2000 && !lostWhileScanning {
            if case .limited(.initializing) = camera.trackingState {} else {
                lostWhileScanning = true
                DispatchQueue.main.async { self.needRelocalize = true }
            }
        }
        DispatchQueue.main.async {
            self.trackingOK = ok
            self.trackingText = text
            self.trackingHint = hint
        }
    }

    // MARK: Interrupciones y errores de la cámara

    /// Tras una interrupción (llamada, otra app) se intenta volver al mismo origen; si el iPhone regresa al lugar donde
    /// estaba, el escaneo sigue alineado con lo que ya tenía.
    func sessionShouldAttemptRelocalization(_ session: ARSession) -> Bool { true }

    func sessionWasInterrupted(_ session: ARSession) {
        Diag.log("Cámara interrumpida")
        if scanning && sums.count > 2000 && !lostWhileScanning {
            lostWhileScanning = true
            DispatchQueue.main.async { self.needRelocalize = true }
        }
        DispatchQueue.main.async {
            self.trackingOK = false
            self.trackingText = "En pausa"
            self.trackingHint = "La cámara se pausó (llamada u otra app)."
        }
    }

    func sessionInterruptionEnded(_ session: ARSession) {
        DispatchQueue.main.async {
            self.trackingHint = nil
            self.updateTorch()          // iOS apaga la linterna al salir de la app
        }
    }

    func session(_ session: ARSession, didFailWithError error: Error) {
        let code = (error as? ARError)?.code
        Diag.log("!! Error de la cámara (ARKit): \(error.localizedDescription)")
        DispatchQueue.main.async {
            if code == .cameraUnauthorized {
                self.cameraDenied = true
                return
            }
            // sin esto, tras un error la imagen se quedaba congelada: se vuelve a encender la cámara (máximo 3 veces por minuto)
            let now = Date()
            self.failureTimes = self.failureTimes.filter { now.timeIntervalSince($0) < 60 } + [now]
            let attempt = self.failureTimes.count
            if attempt <= 3 {
                self.trackingOK = false
                self.trackingText = "Reiniciando…"
                self.trackingHint = "La cámara tuvo un problema; se está reiniciando."
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) {
                    self.startSession(reset: attempt > 1)
                }
            } else {
                self.statusMessage = "La cámara dejó de responder. Cierra la app y vuelve a abrirla. (\(error.localizedDescription))"
            }
        }
    }

    // MARK: Integración de profundidad

    @discardableResult
    private func integrate(_ frame: ARFrame, mask: [Bool]?) -> FrameStats {
        let chosen = activeSmooth ? (frame.smoothedSceneDepth ?? frame.sceneDepth)
                                  : (frame.sceneDepth ?? frame.smoothedSceneDepth)
        guard let depthData = chosen,
              let confMap = depthData.confidenceMap else { return FrameStats() }
        let depthMap = depthData.depthMap
        let image = frame.capturedImage

        CVPixelBufferLockBaseAddress(depthMap, .readOnly)
        CVPixelBufferLockBaseAddress(confMap, .readOnly)
        CVPixelBufferLockBaseAddress(image, .readOnly)
        defer {
            CVPixelBufferUnlockBaseAddress(depthMap, .readOnly)
            CVPixelBufferUnlockBaseAddress(confMap, .readOnly)
            CVPixelBufferUnlockBaseAddress(image, .readOnly)
        }

        guard let dBase = CVPixelBufferGetBaseAddress(depthMap),
              let cBase = CVPixelBufferGetBaseAddress(confMap),
              CVPixelBufferGetPlaneCount(image) >= 2,
              let yBase = CVPixelBufferGetBaseAddressOfPlane(image, 0),
              let uvBase = CVPixelBufferGetBaseAddressOfPlane(image, 1) else { return FrameStats() }

        let dw = CVPixelBufferGetWidth(depthMap)
        let dh = CVPixelBufferGetHeight(depthMap)
        // la confianza debe tener el mismo tamaño que la profundidad (así lo entrega ARKit); si no, no se lee fuera de la memoria
        guard dw > 2, dh > 2, CVPixelBufferGetWidth(confMap) >= dw, CVPixelBufferGetHeight(confMap) >= dh else { return FrameStats() }
        let dRow = CVPixelBufferGetBytesPerRow(depthMap)
        let cRow = CVPixelBufferGetBytesPerRow(confMap)
        let imgW = CVPixelBufferGetWidthOfPlane(image, 0)
        let imgH = CVPixelBufferGetHeightOfPlane(image, 0)
        guard imgW > 1, imgH > 1 else { return FrameStats() }
        let yRow = CVPixelBufferGetBytesPerRowOfPlane(image, 0)
        let uvRow = CVPixelBufferGetBytesPerRowOfPlane(image, 1)

        // Intrínsecos de la cámara escalados a la resolución del mapa de profundidad
        let K = frame.camera.intrinsics
        let sx = Float(dw) / Float(imgW)
        let sy = Float(dh) / Float(imgH)
        let fx = K[0][0] * sx
        let fy = K[1][1] * sy
        // Centro óptico escalado respecto al centro del píxel (convención de píxel centrado)
        let cx = (K[2][0] + 0.5) * sx - 0.5
        let cy = (K[2][1] + 0.5) * sy - 0.5
        let T = frame.camera.transform
        let camPos = SIMD3<Float>(T.columns.3.x, T.columns.3.y, T.columns.3.z)
        let zones = focus.current()
        let hasZones = !zones.isEmpty
        lastCamPos = camPos
        if fineSums.count >= maxFineVoxels { trimFine(around: camPos) }
        let fineInv = 1.0 / fineVoxel
        let fineLimit = Float((1 << 20) - 1)

        let inv = 1.0 / activeVoxel
        let maxD = activeMaxDepth
        let minConf = activeMinConfidence
        let half: Int64 = 1 << 20
        let limit: Float = Float(half - 2)

        if sums.count >= maxVoxels {
            // lleno: primero se quita el ruido (una sola lectura); si no alcanza, lo que quedó lejos de ti
            // se resume a 2 cm. Así la vista nunca se detiene; el modelo exacto lo hace la PC con las fotos.
            pruneWeak()
            var radius: Float = 4
            while sums.count > maxVoxels * 75 / 100 && radius >= 0.75 {
                archiveFar(from: camPos, radius: radius)
                radius *= 0.6
            }
        }
        if sums.count >= maxVoxels || liveFrozen {
            // la nube del iPhone es solo vista previa: se deja de crecer (lleno, o calor / memoria al límite),
            // pero el escaneo sigue (fotos y profundidad se siguen mandando a la PC y guardando para procesar)
            return FrameStats()
        }
        var st = FrameStats()
        st.zoneIDs = zones.map { $0.id }
        st.zoneHits = [Int](repeating: 0, count: zones.count)
        st.zoneConfirmed = st.zoneHits
        st.zoneDepth = [Float](repeating: 0, count: zones.count)
        st.depths.reserveCapacity(1600)
        var sampleTick = 0
        let light = lightMode
        // solo captura: mapa de 1 cm con 1 de cada 4 lecturas (celda al doble y paso al doble: cada celda recibe las
        // mismas lecturas por cuadro que una de 5 mm con todas, así la cobertura se mide igual). Con un objeto
        // encuadrado se recorren todos los píxeles: los que no son de esa rejilla solo sirven dentro de la caja, para
        // su capa de 2 mm.
        let step = (light && !hasZones) ? 2 : pixelStep
        let tickMask = light ? 7 : 31               // misma cantidad de muestras de distancia para la guía

        for v in stride(from: 0, to: dh, by: step) {
            let dPtr = dBase.advanced(by: v * dRow).assumingMemoryBound(to: Float32.self)
            let cPtr = cBase.advanced(by: v * cRow).assumingMemoryBound(to: UInt8.self)
            let iv = min(imgH - 1, Int((Float(v) + 0.5) / sy))
            for u in stride(from: 0, to: dw, by: step) {
                let onGrid = !light || ((u | v) & 1) == 0
                if cPtr[u] < minConf { continue }
                if let mask, mask[v * dw + u] { continue }       // persona: no se integra
                let d = dPtr[u]
                if !d.isFinite || d < 0.15 || d > maxD { continue }

                // Píxel -> espacio de cámara de ARKit (x derecha, y arriba, z hacia atrás)
                let xc = (Float(u) - cx) * d / fx
                let yc = (Float(v) - cy) * d / fy
                let pw = T * SIMD4<Float>(xc, -yc, -d, 1)
                let p = SIMD3<Float>(pw.x, pw.y, pw.z)
                if onGrid {
                    sampleTick &+= 1
                    if sampleTick & tickMask == 0 { st.depths.append(d) }
                }
                var zi = -1
                if hasZones {
                    for k in 0..<zones.count where zones[k].contains(p) { zi = k; break }
                    if zi >= 0 && onGrid { st.zoneHits[zi] += 1; st.zoneDepth[zi] += d }
                }
                if !onGrid && zi < 0 { continue }

                let fxv = (p.x * inv).rounded(.down)
                let fyv = (p.y * inv).rounded(.down)
                let fzv = (p.z * inv).rounded(.down)
                // (escrito así para que un NaN también se descarte: con NaN, `abs(x) > limit` es falso y Int64(NaN) cierra la app)
                if !(abs(fxv) <= limit && abs(fyv) <= limit && abs(fzv) <= limit) { continue }
                let key = ((Int64(fxv) + half) << 42) | ((Int64(fyv) + half) << 21) | (Int64(fzv) + half)

                // Color desde la imagen YCbCr (BT.601, rango completo)
                let iu = min(imgW - 1, Int((Float(u) + 0.5) / sx))
                let yv = Float(yBase.load(fromByteOffset: iv * yRow + iu, as: UInt8.self))
                let uvOff = (iv / 2) * uvRow + (iu / 2) * 2
                let cb = Float(uvBase.load(fromByteOffset: uvOff, as: UInt8.self)) - 128
                let cr = Float(uvBase.load(fromByteOffset: uvOff + 1, as: UInt8.self)) - 128
                let r = min(255, max(0, yv + 1.402 * cr))
                let g = min(255, max(0, yv - 0.344136 * cb - 0.714136 * cr))
                let b = min(255, max(0, yv + 1.772 * cb))
                let c = SIMD3<Float>(r, g, b)

                // dentro de un objeto encuadrado (y de cerca): además, un punto cada 2 mm (en «solo captura» solo ahí)
                let wantFine = zi >= 0 ? d <= 1.2 : (!light && d <= fineRange)
                if wantFine && fineSums.count < maxFineVoxels {
                    let gx = (p.x * fineInv).rounded(.down), gy = (p.y * fineInv).rounded(.down)
                    let gz = (p.z * fineInv).rounded(.down)
                    if abs(gx) < fineLimit && abs(gy) < fineLimit && abs(gz) < fineLimit {
                        let fk = ((Int64(gx) + half) << 42) | ((Int64(gy) + half) << 21) | (Int64(gz) + half)
                        if let fi = fineKeyToIndex[fk] {
                            let i = Int(fi)
                            if fineCounts[i] < 50_000 {
                                fineSums[i] += p; fineColorSums[i] += c; fineCounts[i] += 1
                            }
                            if zi >= 0 && !light && fineCounts[i] >= 3 { st.zoneConfirmed[zi] += 1 }
                        } else {
                            fineKeyToIndex[fk] = Int32(fineSums.count)
                            fineSums.append(p); fineColorSums.append(c); fineCounts.append(1)
                        }
                    }
                }
                if !onGrid { continue }          // (solo captura) fuera de la rejilla solo se alimenta la capa de 2 mm

                let near: UInt16 = d <= 1.5 ? 1 : 0
                let close = d <= 1.0
                var dirQ = SIMD3<Int8>(0, 0, 0)
                var dirF = SIMD3<Float>(0, 0, 0)
                if close {
                    dirF = simd_normalize(p - camPos)
                    let q = simd_clamp(dirF * 127, SIMD3<Float>(repeating: -127), SIMD3<Float>(repeating: 127))
                    dirQ = SIMD3<Int8>(Int8(q.x.rounded()), Int8(q.y.rounded()), Int8(q.z.rounded()))
                    if dirQ == SIMD3<Int8>(0, 0, 0) { dirQ.z = 1 }
                }
                if let idx = keyToIndex[key] {
                    let i = Int(idx)
                    if counts[i] < 50_000 {
                        sums[i] += p
                        colorSums[i] += c
                        counts[i] += 1
                        nearCounts[i] += near
                        if close {
                            closeCounts[i] &+= 1
                            let f0 = firstDir[i]
                            if f0 == SIMD3<Int8>(0, 0, 0) {
                                firstDir[i] = dirQ
                            } else if !diverse[i] {
                                let a = simd_normalize(SIMD3<Float>(Float(f0.x), Float(f0.y), Float(f0.z)))
                                if simd_dot(a, dirF) < 0.866 { diverse[i] = true }      // más de 30° de diferencia
                            }
                        }
                    }
                    st.total += 1
                    // solo captura: sin capa de 2 mm, la pieza enfocada cuenta como leída con 3 lecturas del mapa grueso
                    if light && zi >= 0 && counts[i] >= 3 { st.zoneConfirmed[zi] += 1 }
                    if nearCounts[i] >= 8 || (closeCounts[i] >= 8 && diverse[i]) { st.good += 1 }
                } else {
                    st.total += 1
                    keyToIndex[key] = Int32(sums.count)
                    sums.append(p)
                    colorSums.append(c)
                    counts.append(1)
                    keys.append(key)
                    misses.append(0)
                    nearCounts.append(near)
                    closeCounts.append(close ? 1 : 0)
                    firstDir.append(dirQ)
                    diverse.append(false)
                }
            }
        }
        if activeCleanNoise && !light {
            carve(dBase: dBase, cBase: cBase, dw: dw, dh: dh, dRow: dRow, cRow: cRow,
                  fx: fx, fy: fy, cx: cx, cy: cy, T: T, mask: mask)
        }
        return st
    }

    // MARK: Limpieza cuando se llena

    /// Quita los vóxeles débiles: una sola lectura, o dos lecturas tomadas de lejos (> 1.5 m).
    /// Casi siempre son ruido u orillas lejanas que se volverán a leer mejor al acercarte.
    private func pruneWeak() {
        let n = sums.count
        var w = 0
        for i in 0..<n {
            let c = counts[i]
            if c < 2 || (c < 3 && nearCounts[i] == 0) { continue }
            if w != i {
                sums[w] = sums[i]; colorSums[w] = colorSums[i]; counts[w] = counts[i]
                keys[w] = keys[i]; misses[w] = misses[i]; nearCounts[w] = nearCounts[i]
                closeCounts[w] = closeCounts[i]; firstDir[w] = firstDir[i]; diverse[w] = diverse[i]
            }
            w += 1
        }
        let drop = n - w
        guard drop > 0 else { return }
        sums.removeLast(drop); colorSums.removeLast(drop); counts.removeLast(drop)
        keys.removeLast(drop); misses.removeLast(drop); nearCounts.removeLast(drop)
        closeCounts.removeLast(drop); firstDir.removeLast(drop); diverse.removeLast(drop)
        keyToIndex.removeAll(keepingCapacity: true)
        for i in 0..<w { keyToIndex[keys[i]] = Int32(i) }
        carveCursor = 0
    }

    /// Pasa los puntos a más de `radius` de la cámara al resumen de 2 cm.
    private func archiveFar(from cam: SIMD3<Float>, radius: Float) {
        let n = sums.count
        let inv = 1 / archiveVoxel
        let half: Int64 = 1 << 20
        let r2 = radius * radius
        var w = 0
        for i in 0..<n {
            let c = counts[i]
            let p = sums[i] / Float(c)
            if simd_distance_squared(p, cam) > r2 && archSums.count < maxArchive {
                let key = ((Int64((p.x * inv).rounded(.down)) + half) << 42) |
                          ((Int64((p.y * inv).rounded(.down)) + half) << 21) |
                          (Int64((p.z * inv).rounded(.down)) + half)
                let q: UInt8 = (closeCounts[i] >= 8 && diverse[i]) ? 3 : nearCounts[i] >= 8 ? 2 : c >= 4 ? 1 : 0
                if let a = archiveKey[key] {
                    let j = Int(a)
                    archSums[j] += sums[i]; archColors[j] += colorSums[i]; archCounts[j] += UInt32(c)
                    archQuality[j] = max(archQuality[j], q)
                } else {
                    archiveKey[key] = Int32(archSums.count)
                    archSums.append(sums[i]); archColors.append(colorSums[i])
                    archCounts.append(UInt32(c)); archQuality.append(q)
                }
                archivedPoints += 1
                continue
            }
            if w != i {
                sums[w] = sums[i]; colorSums[w] = colorSums[i]; counts[w] = counts[i]
                keys[w] = keys[i]; misses[w] = misses[i]; nearCounts[w] = nearCounts[i]
                closeCounts[w] = closeCounts[i]; firstDir[w] = firstDir[i]; diverse[w] = diverse[i]
            }
            w += 1
        }
        let drop = n - w
        guard drop > 0 else { return }
        sums.removeLast(drop); colorSums.removeLast(drop); counts.removeLast(drop)
        keys.removeLast(drop); misses.removeLast(drop); nearCounts.removeLast(drop)
        closeCounts.removeLast(drop); firstDir.removeLast(drop); diverse.removeLast(drop)
        keyToIndex.removeAll(keepingCapacity: true)
        for i in 0..<w { keyToIndex[keys[i]] = Int32(i) }
        carveCursor = 0
    }

    // MARK: Limpieza: borrar lo que el LiDAR ve a través

    /// Revisa una parte de los puntos (unos 600 mil por cuadro, en rotación) contra la vista actual.
    /// Si un punto queda claramente DELANTE de lo que mide el LiDAR en ese píxel (y de sus vecinos),
    /// el sensor está viendo a través de él: era ruido o algo que ya no está. Con 2 vistas así,
    /// y si se vio a través al menos la mitad de las veces que se leyó, se borra.
    private func carve(dBase: UnsafeMutableRawPointer, cBase: UnsafeMutableRawPointer, dw: Int, dh: Int,
                       dRow: Int, cRow: Int, fx: Float, fy: Float, cx: Float, cy: Float,
                       T: simd_float4x4, mask: [Bool]?) {
        let n = sums.count
        guard n > 0, dw > 2, dh > 2 else { return }
        // profundidad confiable de este cuadro y su mínimo en 3×3 (protege bordes y piezas delgadas)
        var depth = [Float](repeating: 0, count: dw * dh)
        for v in 0..<dh {
            let dp = dBase.advanced(by: v * dRow).assumingMemoryBound(to: Float32.self)
            let cp = cBase.advanced(by: v * cRow).assumingMemoryBound(to: UInt8.self)
            for u in 0..<dw {
                let d = dp[u]
                let masked = mask?[v * dw + u] ?? false
                if cp[u] >= 2 && !masked && d.isFinite && d > 0.15 && d < activeMaxDepth { depth[v * dw + u] = d }
            }
        }
        var minDepth = [Float](repeating: 0, count: dw * dh)   // 0 = no se sabe
        for v in 1..<(dh - 1) {
            for u in 1..<(dw - 1) {
                var m = Float.greatestFiniteMagnitude
                var ok = true
                for dv in -1...1 {
                    for du in -1...1 {
                        let d = depth[(v + dv) * dw + u + du]
                        if d == 0 { ok = false; break }
                        m = min(m, d)
                    }
                    if !ok { break }
                }
                if ok { minDepth[v * dw + u] = m }
            }
        }

        let inv = simd_inverse(T)
        let span = min(n, 600_000)
        if carveCursor >= n { carveCursor = 0 }
        var toRemove: [Int] = []
        var idx = carveCursor
        for _ in 0..<span {
            let c = counts[idx]
            let p = sums[idx] / Float(max(1, c))
            let q = inv * SIMD4<Float>(p.x, p.y, p.z, 1)
            let z = -q.z
            if z > 0.15 {
                let u = Int((cx + fx * q.x / z).rounded())
                let v = Int((cy - fy * q.y / z).rounded())
                if u > 0 && v > 0 && u < dw - 1 && v < dh - 1 {
                    let D = minDepth[v * dw + u]
                    if D > 0 && z < D - max(0.02, 0.02 * D) {
                        let m = misses[idx] &+ 1
                        misses[idx] = m
                        if m >= 2 && UInt32(m) * 2 >= UInt32(c) { toRemove.append(idx) }
                    }
                }
            }
            idx += 1
            if idx >= n { idx = 0 }
        }
        carveCursor = idx
        guard !toRemove.isEmpty else { return }
        // borrar intercambiando con el último (de mayor a menor índice para no mover los pendientes)
        for i in toRemove.sorted(by: >) {
            let last = sums.count - 1
            keyToIndex.removeValue(forKey: keys[i])
            if i != last {
                sums[i] = sums[last]; colorSums[i] = colorSums[last]; counts[i] = counts[last]
                keys[i] = keys[last]; misses[i] = misses[last]; nearCounts[i] = nearCounts[last]
                closeCounts[i] = closeCounts[last]; firstDir[i] = firstDir[last]; diverse[i] = diverse[last]
                keyToIndex[keys[i]] = Int32(i)
            }
            sums.removeLast(); colorSums.removeLast(); counts.removeLast()
            keys.removeLast(); misses.removeLast(); nearCounts.removeLast()
            closeCounts.removeLast(); firstDir.removeLast(); diverse.removeLast()
        }
        removedTotal += toRemove.count
        let total = removedTotal
        DispatchQueue.main.async { self.removedPoints = total }
    }

    // MARK: Vista previa en vivo

    private func startPreviewTimer() {
        previewTimer?.invalidate()
        previewTimer = Timer.scheduledTimer(withTimeInterval: 0.8, repeats: true) { [weak self] _ in
            self?.refreshPreview()
        }
    }

    /// Pone, quita o ajusta la capa negra que atenúa la imagen de la cámara. Se llama en el hilo principal.
    private func applyBackground() {
        guard Thread.isMainThread else {
            DispatchQueue.main.async { self.applyBackground() }
            return
        }
        guard let cam = sceneView?.pointOfView else { return }       // todavía no hay cámara: se reintenta con la siguiente vista previa
        if shadeNode.geometry == nil {
            let plane = SCNPlane(width: 6, height: 6)
            let m = SCNMaterial()
            m.lightingModel = .constant
            m.diffuse.contents = UIColor.black
            m.isDoubleSided = true
            m.blendMode = .alpha
            m.writesToDepthBuffer = false
            m.readsFromDepthBuffer = false
            plane.materials = [m]
            shadeNode.geometry = plane
            shadeNode.renderingOrder = -100          // antes que todo lo demás: solo oscurece la imagen de la cámara
            shadeNode.castsShadow = false
            shadeNode.position = SCNVector3(0, 0, -0.25)
        }
        if shadeNode.parent !== cam {
            shadeNode.removeFromParentNode()
            cam.addChildNode(shadeNode)
        }
        let shade = liveBackground.shade
        shadeNode.isHidden = shade <= 0
        shadeNode.geometry?.firstMaterial?.transparency = shade
    }

    /// El calor o la poca memoria ya no dejan que la vista en vivo se trabe: se arma menos seguido y con menos puntos.
    func healthChanged(_ level: SystemHealth.Level) {
        sceneView?.preferredFramesPerSecond = level == .normal ? 60 : 30
        queue.async {
            self.liveFrozen = level == .critical
            if level == .critical { self.shedMemory() }
        }
    }

    /// Memoria al límite (en `queue`): se suelta lo que más pesa y es solo vista previa. Las fotos y la profundidad
    /// que se guardan o se mandan a la PC no se tocan, así que el modelo final no pierde nada.
    private func shedMemory() {
        fineKeyToIndex = [:]
        fineSums = []
        fineColorSums = []
        fineCounts = []
        DispatchQueue.main.async {
            self.lastLiveMesh = nil
            self.lastLiveMeshTime = nil
        }
    }

    private func refreshPreview() {
        previewTick &+= 1
        let level = health.level
        if level == .caution && previewTick % 2 != 0 { return }
        if level == .critical && previewTick % 4 != 0 { return }
        guard !previewBusy else { return }
        previewBusy = true
        let show = showCloud
        let mode = colorMode
        let style = pointStyle
        let only = focus.onlyBoxes()            // «Solo objeto»: solo lo de adentro de las cajas encuadradas
        let cap = level == .normal ? 900_000 : (level == .caution ? 450_000 : 150_000)
        queue.async {
            let minObs = self.activeMinObs
            let total = self.counts.reduce(0) { $0 + ($1 >= minObs ? 1 : 0) } + self.archivedPoints
            let geometry = show ? self.buildGeometry(mode: mode, maxPoints: cap,
                                                     pointSize: 3, maxRadius: 3, overlay: true,
                                                     style: style, only: only) : nil
            DispatchQueue.main.async {
                self.pointCount = total
                self.pointsNode.geometry = geometry
                self.applyBackground()          // (la cámara de la vista AR existe solo después del primer cuadro)
                self.previewBusy = false
            }
        }
    }

    /// Geometría y resumen para la revisión 3D fuera de la cámara.
    /// También devuelve los puntos confiables (para tocar y medir sobre ellos).
    /// `only`: solo lo de adentro de estas cajas (la vista rápida de un objeto encuadrado).
    func makeReviewData(mode: ColorMode, only: [CropBox] = [],
                        completion: @escaping (SCNGeometry?, CloudStats, [SIMD3<Float>]) -> Void) {
        queue.async {
            // más liviano: cada vez que se abre se arman copias de la nube; con millones de puntos eso, sumado a la
            // memoria del escaneo, cerraba la app. Aquí 800 mil puntos (la PC sigue recibiendo todo sin recorte).
            var result: (SCNGeometry?, CloudStats, [SIMD3<Float>])?
            autoreleasepool {
                let geometry = self.buildGeometry(mode: mode, maxPoints: 800_000, pointSize: 4, maxRadius: 3,
                                                  only: only)
                let stats = self.computeStats()
                var pick = self.reliablePoints(maxPoints: 800_000)
                if !only.isEmpty { pick = pick.filter { ObjectCrop.contains(only, $0, margin: 0.008) } }
                result = (geometry, stats, pick)
            }
            DispatchQueue.main.async {
                if let r = result { completion(r.0, r.1, r.2) } else { completion(nil, CloudStats(points: 0, size: .zero, center: .zero, weak: 0), []) }
            }
        }
    }

    /// Puntos con suficientes lecturas (los mismos que se guardan), promediados por vóxel.
    private func reliablePoints(maxPoints: Int) -> [SIMD3<Float>] {
        let n = sums.count
        guard n > 0 else { return [] }
        let minObs = activeMinObs
        var out: [SIMD3<Float>] = []
        out.reserveCapacity(min(n, maxPoints))
        let step = max(1, n / maxPoints)
        var i = 0
        while i < n {
            let c = counts[i]
            if c >= minObs { out.append(sums[i] / Float(c)) }
            i += step
        }
        for j in Swift.stride(from: 0, to: archSums.count, by: step) {
            out.append(archSums[j] / Float(archCounts[j]))
        }
        return out
    }

    private func computeStats() -> CloudStats {
        let minObs = activeMinObs
        var lo = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
        var hi = SIMD3<Float>(repeating: -.greatestFiniteMagnitude)
        var kept = 0
        var weak = 0
        for i in 0..<sums.count {
            let c = counts[i]
            if c == 1 { weak += 1 }
            guard c >= minObs else { continue }
            let p = sums[i] / Float(c)
            lo = simd_min(lo, p)
            hi = simd_max(hi, p)
            kept += 1
        }
        if kept == 0 {
            return CloudStats(points: 0, size: .zero, center: .zero, weak: weak)
        }
        return CloudStats(points: kept, size: hi - lo, center: (hi + lo) / 2, weak: weak)
    }

    /// Calidad de cada zona (no solo si ya se vio):
    /// verde oscuro = excelente: leída muy de cerca (≤ 1 m) varias veces y desde ángulos distintos
    ///   (≥ 30°) → ya no vale la pena seguir pasando por ahí;
    /// verde = leída de cerca (≤ 1.5 m) desde al menos 2 vistas → sale nítida y exacta;
    /// amarillo = vista, pero de lejos o desde una sola vista → acércate o rodéala;
    /// rojo = apenas vista.
    static let qualityExcellent = SIMD3<Float>(0.00, 0.62, 0.40)
    static let qualityGood = SIMD3<Float>(0.40, 0.90, 0.35)
    static let qualityFair = SIMD3<Float>(1.00, 0.66, 0.00)
    static let qualityPoor = SIMD3<Float>(1.00, 0.12, 0.18)

    private func qualityColor(count: UInt16, near: UInt16, close: UInt16, diverse: Bool) -> SIMD3<Float> {
        if close >= 8 && diverse { return Self.qualityExcellent }
        if near >= 8 { return Self.qualityGood }
        if count >= 4 { return Self.qualityFair }
        return Self.qualityPoor
    }

    /// Calidad en un punto del espacio (busca su vóxel y los 6 vecinos). Solo en `queue`.
    private func quality(at p: SIMD3<Float>) -> SIMD3<Float> {
        let inv = 1.0 / activeVoxel
        let half: Int64 = 1 << 20
        let bx = Int64((p.x * inv).rounded(.down)), by = Int64((p.y * inv).rounded(.down)), bz = Int64((p.z * inv).rounded(.down))
        var bestCount: UInt16 = 0, bestNear: UInt16 = 0, bestClose: UInt16 = 0, anyDiverse = false
        for (dx, dy, dz) in [(0, 0, 0), (1, 0, 0), (-1, 0, 0), (0, 1, 0), (0, -1, 0), (0, 0, 1), (0, 0, -1)] {
            let key = ((bx + Int64(dx) + half) << 42) | ((by + Int64(dy) + half) << 21) | (bz + Int64(dz) + half)
            if let i = keyToIndex[key] {
                bestCount = max(bestCount, counts[Int(i)])
                bestNear = max(bestNear, nearCounts[Int(i)])
                bestClose = max(bestClose, closeCounts[Int(i)])
                anyDiverse = anyDiverse || diverse[Int(i)]
            }
        }
        return qualityColor(count: bestCount, near: bestNear, close: bestClose, diverse: anyDiverse)
    }

    /// La capa de 2 mm se llenó: se quita lo de una sola lectura y lo que quedó a más de 2.5 m de ti
    /// (ahí sigue la capa de 5 mm con sus colores de calidad; al regresar se vuelve a llenar a 2 mm).
    private func trimFine(around cam: SIMD3<Float>) {
        let n = fineSums.count
        var w = 0
        for i in 0..<n {
            let c = fineCounts[i]
            let p = fineSums[i] / Float(c)
            if c < 2 || simd_distance(p, cam) > 2.5 { continue }
            if w != i { fineSums[w] = fineSums[i]; fineColorSums[w] = fineColorSums[i]; fineCounts[w] = c }
            w += 1
        }
        if w > maxFineVoxels * 85 / 100 {
            // aún lleno: solo lo más cercano (1.2 m)
            var w2 = 0
            for i in 0..<w where simd_distance(fineSums[i] / Float(fineCounts[i]), cam) <= 1.2 {
                fineSums[w2] = fineSums[i]; fineColorSums[w2] = fineColorSums[i]; fineCounts[w2] = fineCounts[i]
                w2 += 1
            }
            w = w2
        }
        let drop = n - w
        fineSums.removeLast(drop); fineColorSums.removeLast(drop); fineCounts.removeLast(drop)
        let inv = 1.0 / fineVoxel
        let half: Int64 = 1 << 20
        fineKeyToIndex.removeAll(keepingCapacity: true)
        for i in 0..<w {
            let p = fineSums[i] / Float(fineCounts[i])
            let k = ((Int64((p.x * inv).rounded(.down)) + half) << 42) | ((Int64((p.y * inv).rounded(.down)) + half) << 21)
                | (Int64((p.z * inv).rounded(.down)) + half)
            fineKeyToIndex[k] = Int32(i)
        }
    }


    /// sRGB → lineal (1024 pasos).
    private static let srgbToLinear: [Float] = (0...1023).map { i in
        let s = Double(i) / 1023
        return Float(s <= 0.04045 ? s / 12.92 : pow((s + 0.055) / 1.055, 2.4))
    }

    /// SceneKit toma el color por vértice como si ya fuera lineal (a un UIColor sí le aplica la conversión desde sRGB),
    /// y sin convertirlo todo sale aclarado hacia blanco: el tubo rojo sale rosa, el amarillo casi blanco, y los colores
    /// de cobertura no coinciden con los de la leyenda. Esta conversión hace que se vea el color que se quiso.
    private static func linearColor(_ c: SIMD3<Float>) -> SIMD3<Float> {
        func lin(_ x: Float) -> Float { Self.srgbToLinear[Int(min(1, max(0, x)) * 1023 + 0.5)] }
        return SIMD3<Float>(lin(c.x), lin(c.y), lin(c.z))
    }

    /// Color con que se dibuja un punto de «color real» sobre la cámara: el color de la escena ya convertido, con un poco
    /// más de saturación (así se distingue de la imagen de fondo) y el negro un poco levantado para que lo oscuro no
    /// desaparezca. Solo afecta lo que se dibuja, no lo que se guarda.
    static func liveColor(_ c: SIMD3<Float>) -> SIMD3<Float> {
        let l = 0.299 * c.x + 0.587 * c.y + 0.114 * c.z
        func lin(_ x: Float) -> Float {
            let v = Self.srgbToLinear[Int(min(1, max(0, x)) * 1023 + 0.5)]
            return 0.04 + 0.96 * v
        }
        return SIMD3<Float>(lin(l + (c.x - l) * 1.25), lin(l + (c.y - l) * 1.25), lin(l + (c.z - l) * 1.25))
    }

    /// Construye la geometría de puntos. En modo cobertura se incluyen también los puntos
    /// de una sola lectura (en rojo) para que se vea el ruido y lo que falta reforzar.
    ///
    /// overlay = vista sobre la cámara. "Finos" y "Normales": puntitos de tamaño fijo en pantalla (como la nube de la PC).
    /// "Gruesos": cada punto mide lo mismo que su celda (5 mm, 1–2 cm, 2 mm), así que de cerca se tocan y forman una
    /// capa pintada continua sobre la superficie, y de lejos se ven chicos.
    /// En cobertura lo que ya quedó bien (verde) se pinta más chico y tenue, para que la vista se vaya limpiando conforme
    /// avanzas, y lo que falta (amarillo/rojo) más grande y fuerte: el ojo se va solo a donde hay que repasar.
    ///
    /// only: cajas de los objetos encuadrados; si hay, solo se dibuja lo que está dentro de ellas (1.5 cm de margen).
    private func buildGeometry(mode: ColorMode, maxPoints: Int,
                               pointSize: CGFloat, maxRadius: CGFloat, overlay: Bool = false,
                               style: LivePointStyle = .big, only: [CropBox] = []) -> SCNGeometry? {
        let n = sums.count
        guard n > 0 || !archSums.isEmpty else { return nil }
        let step = max(1, n / maxPoints)
        // sobre la cámara no se dibuja lo leído una sola vez: la PC exige al menos 2 lecturas por punto
        // y eso no saldría en el modelo (solo confundiría al escanear).
        let minObs: UInt16 = mode == .coverage ? (overlay ? 2 : 1) : activeMinObs
        var verts: [SIMD3<Float>] = []
        var cols: [SIMD3<Float>] = []
        verts.reserveCapacity(n / step + 1)
        cols.reserveCapacity(n / step + 1)
        // grupos: capa (0 = celdas normales, 1 = resumido lejano, 2 = 2 mm cerca de ti) × (0 = falta, 1 = ya bien)
        var groups = [[UInt32]](repeating: [], count: 6)
        let coverage = mode == .coverage
        @inline(__always) func isDone(_ c: SIMD3<Float>) -> Bool {
            coverage && (c == Self.qualityExcellent || c == Self.qualityGood)
        }
        @inline(__always) func add(_ p: SIMD3<Float>, _ c: SIMD3<Float>, _ layer: Int) {
            groups[layer * 2 + (isDone(c) ? 1 : 0)].append(UInt32(verts.count))
            verts.append(p)
            cols.append(c)
        }
        let cam = lastCamPos
        let r2 = fineDrawRadius * fineDrawRadius
        let fineOn = !fineSums.isEmpty
        let clip = !only.isEmpty
        // «Solo objeto»: el piso o la mesa dentro de la caja tampoco se dibuja
        var floors: [(CropBox, Float)] = []
        if clip {
            for box in only {
                var near: [SIMD3<Float>] = []
                for j in 0..<n where counts[j] >= minObs {
                    let p = sums[j] / Float(counts[j])
                    if box.contains(p, margin: 0.015) { near.append(p) }
                }
                if let y = ObjectCrop.supportHeight(near, box: box) { floors.append((box, y)) }
            }
        }
        @inline(__always) func visible(_ p: SIMD3<Float>) -> Bool {
            if !clip { return true }
            if !ObjectCrop.contains(only, p, margin: 0.008) { return false }
            return !floors.contains { $0.0.contains(p, margin: 0.015) && p.y < $0.1 + 0.008 }
        }
        // en «solo captura» la capa de 2 mm existe solo dentro de las cajas: lo demás de cerca se sigue dibujando grueso
        let fineEverywhere = !lightMode
        let fineBoxes: [CropBox] = fineEverywhere ? [] : focus.current().map { $0.box }
        var i = 0
        while i < n {
            let cnt = counts[i]
            if cnt >= minObs {
                let k = Float(cnt)
                let pt = sums[i] / k
                if !visible(pt) {
                    i += step
                    continue
                }
                if fineOn && closeCounts[i] > 0 && simd_distance_squared(pt, cam) < r2
                    && (fineEverywhere || ObjectCrop.contains(fineBoxes, pt)) {
                    i += step
                    continue          // cerca de ti se dibujan los puntos de 2 mm
                }
                add(pt, coverage ? qualityColor(count: cnt, near: nearCounts[i], close: closeCounts[i], diverse: diverse[i])
                                 : colorSums[i] / (k * 255), 0)
            }
            i += step
        }
        // lo resumido (lejos de ti, un punto cada 2 cm)
        if !archSums.isEmpty {
            let aStep = max(1, archSums.count / max(1, maxPoints / 3))
            let qcol = [Self.qualityPoor, Self.qualityFair, Self.qualityGood, Self.qualityExcellent]
            for j in Swift.stride(from: 0, to: archSums.count, by: aStep) {
                let k = Float(archCounts[j])
                let pa = archSums[j] / k
                if !visible(pa) { continue }
                add(pa, coverage ? qcol[Int(archQuality[j])] : archColors[j] / (k * 255), 1)
            }
        }
        // puntos de 2 mm alrededor de ti, con el color de calidad de su zona (el mismo de la leyenda)
        let fineMin: UInt16 = 2
        let fineBudget = 1_500_000
        var nearIdx: [Int32] = []
        nearIdx.reserveCapacity(min(fineSums.count, fineBudget * 2))
        for j in 0..<fineSums.count where fineCounts[j] >= fineMin {
            let pf = fineSums[j] / Float(fineCounts[j])
            if simd_distance_squared(pf, cam) < r2 && visible(pf) {
                nearIdx.append(Int32(j))
            }
        }
        let fStep = max(1, nearIdx.count / fineBudget)
        let inv5 = 1.0 / activeVoxel
        let half5: Int64 = 1 << 20
        for t in Swift.stride(from: 0, to: nearIdx.count, by: fStep) {
            let j = Int(nearIdx[t])
            let k = Float(fineCounts[j])
            let p = fineSums[j] / k
            var c = Self.qualityFair
            if coverage {
                let key = ((Int64((p.x * inv5).rounded(.down)) + half5) << 42) |
                          ((Int64((p.y * inv5).rounded(.down)) + half5) << 21) | (Int64((p.z * inv5).rounded(.down)) + half5)
                if let ci = keyToIndex[key] {
                    let q = Int(ci)
                    c = qualityColor(count: counts[q], near: nearCounts[q], close: closeCounts[q], diverse: diverse[q])
                }
            } else {
                c = fineColorSums[j] / (k * 255)
            }
            add(p, c, 2)
        }
        guard !verts.isEmpty else { return nil }
        // SceneKit toma estos colores como lineales: se convierten para que se vean como en la leyenda / la escena
        // (en Revisar 3D faltaba y todo salía deslavado)
        if overlay && !coverage {
            for k in cols.indices { cols[k] = Self.liveColor(cols[k]) }
        } else {
            for k in cols.indices { cols[k] = Self.linearColor(cols[k]) }
        }

        // tamaño real de cada capa (un poco más que la celda para que se toquen y no queden rendijas)
        let layerSize: [CGFloat] = [CGFloat(activeVoxel) * 1.35, 0.027, CGFloat(fineVoxel) * 1.6]
        return Self.assemble(verts: verts, cols: cols, groups: groups, coverage: coverage, overlay: overlay,
                             style: style, pointSize: pointSize, maxRadius: maxRadius, layerSize: layerSize)
    }

    /// Arma la geometría de SceneKit con los puntos ya agrupados (capa × falta / ya bien). Es lo mismo que se dibuja sobre
    /// la cámara; las capturas de demostración también la usan para ver cómo se ven los puntos sin un iPhone.
    /// `layerSize`: tamaño real de cada capa (un poco más que la celda para que se toquen y no queden rendijas).
    static func assemble(verts: [SIMD3<Float>], cols: [SIMD3<Float>], groups: [[UInt32]], coverage: Bool, overlay: Bool,
                         style: LivePointStyle, pointSize: CGFloat, maxRadius: CGFloat,
                         layerSize: [CGFloat]) -> SCNGeometry {
        let vStride = MemoryLayout<SIMD3<Float>>.stride   // 16 bytes (incluye relleno)
        let vData = verts.withUnsafeBufferPointer { Data(buffer: $0) }
        let cData = cols.withUnsafeBufferPointer { Data(buffer: $0) }
        let vSource = SCNGeometrySource(data: vData, semantic: .vertex, vectorCount: verts.count,
                                        usesFloatComponents: true, componentsPerVector: 3,
                                        bytesPerComponent: 4, dataOffset: 0, dataStride: vStride)
        let cSource = SCNGeometrySource(data: cData, semantic: .color, vectorCount: cols.count,
                                        usesFloatComponents: true, componentsPerVector: 3,
                                        bytesPerComponent: 4, dataOffset: 0, dataStride: vStride)
        var elements: [SCNGeometryElement] = []
        var materials: [SCNMaterial] = []
        for g in 0..<groups.count where !groups[g].isEmpty {
            let element = SCNGeometryElement(indices: groups[g], primitiveType: .point)
            if overlay {
                if let r = style.fixedRadius(coverage: coverage, strong: g % 2 == 0) {
                    // puntito de tamaño fijo en pantalla: el tamaño real es casi nada y el radio mínimo = máximo lo manda
                    element.pointSize = 0.0002
                    element.minimumPointScreenSpaceRadius = r
                    element.maximumPointScreenSpaceRadius = r
                } else {
                    element.pointSize = layerSize[g / 2] * style.sizeScale
                    element.minimumPointScreenSpaceRadius = style.minRadius
                    element.maximumPointScreenSpaceRadius = style.maxRadius
                }
            } else {
                element.pointSize = pointSize
                element.minimumPointScreenSpaceRadius = 1
                element.maximumPointScreenSpaceRadius = maxRadius
            }
            elements.append(element)
            let material = SCNMaterial()
            material.lightingModel = .constant
            material.diffuse.contents = UIColor.white
            material.isDoubleSided = true
            if overlay {
                // capa translúcida: se sigue viendo la cámara debajo (lo que ya está bien, casi transparente)
                material.transparency = coverage ? (g % 2 == 1 ? style.faintOpacity : style.strongOpacity) : style.realOpacity
                material.blendMode = .alpha
                material.writesToDepthBuffer = false
                material.readsFromDepthBuffer = true      // la pared invisible sigue tapando lo de atrás
            }
            materials.append(material)
        }
        let geometry = SCNGeometry(sources: [vSource, cSource], elements: elements)
        geometry.materials = materials
        return geometry
    }

    /// Profundidad en el centro de la imagen (mediana de una ventana de 5×5), en metros.
    private func centerDepth(_ frame: ARFrame) -> Float? {
        guard let depthData = frame.smoothedSceneDepth ?? frame.sceneDepth else { return nil }
        let map = depthData.depthMap
        CVPixelBufferLockBaseAddress(map, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(map, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(map) else { return nil }
        let w = CVPixelBufferGetWidth(map)
        let h = CVPixelBufferGetHeight(map)
        guard w >= 8, h >= 8 else { return nil }
        let row = CVPixelBufferGetBytesPerRow(map)
        var values: [Float] = []
        values.reserveCapacity(25)
        for v in (h / 2 - 2)...(h / 2 + 2) {
            let ptr = base.advanced(by: v * row).assumingMemoryBound(to: Float32.self)
            for u in (w / 2 - 2)...(w / 2 + 2) {
                let d = ptr[u]
                if d.isFinite && d > 0 { values.append(d) }
            }
        }
        guard !values.isEmpty else { return nil }
        values.sort()
        return values[values.count / 2]
    }

    // MARK: Exportar

    /// Cierra la grabación RGB-D actual y la empaqueta en partes .zip listas para compartir.
    func finishRGBD(completion: @escaping (Result<[URL], Error>) -> Void) {
        queue.async {
            self.persistZones(self.focus.current())
            guard let dir = self.recorder.finish() else {
                DispatchQueue.main.async { completion(.success([])) }
                return
            }
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let parts = try KeyframeRecorder.packageParts(dir)
                    DispatchQueue.main.async {
                        self.keyframeCount = 0
                        completion(.success(parts))
                    }
                } catch {
                    DispatchQueue.main.async { completion(.failure(error)) }
                }
            }
        }
    }

    /// Guarda la nube como PLY binario (x, y, z en metros + color) en Documentos/Escaneos.
    func exportPLY(completion: @escaping (Result<URL, Error>) -> Void) {
        queue.async {
            let minObs = self.activeMinObs
            var keep: [Int] = []
            keep.reserveCapacity(self.counts.count)
            for (i, c) in self.counts.enumerated() where c >= minObs { keep.append(i) }

            let nArch = self.archSums.count
            guard !keep.isEmpty || nArch > 0 else {
                DispatchQueue.main.async {
                    completion(.failure(NSError(domain: "Levanta", code: 1,
                        userInfo: [NSLocalizedDescriptionKey: "No hay puntos para guardar."])))
                }
                return
            }

            let header = """
            ply
            format binary_little_endian 1.0
            comment Levanta LiDAR scan, units meters, Y up
            element vertex \(keep.count + nArch)
            property float x
            property float y
            property float z
            property uchar red
            property uchar green
            property uchar blue
            end_header

            """
            var data = Data(header.utf8)
            var body = [UInt8](repeating: 0, count: (keep.count + nArch) * 15)
            var o = 0
            @inline(__always) func putFloat(_ f: Float) {
                let b = f.bitPattern
                body[o] = UInt8(b & 0xff)
                body[o + 1] = UInt8((b >> 8) & 0xff)
                body[o + 2] = UInt8((b >> 16) & 0xff)
                body[o + 3] = UInt8((b >> 24) & 0xff)
                o += 4
            }
            for i in keep {
                let k = Float(self.counts[i])
                let p = self.sums[i] / k
                let c = self.colorSums[i] / k
                putFloat(p.x); putFloat(p.y); putFloat(p.z)
                body[o] = UInt8(min(255, max(0, c.x.rounded())))
                body[o + 1] = UInt8(min(255, max(0, c.y.rounded())))
                body[o + 2] = UInt8(min(255, max(0, c.z.rounded())))
                o += 3
            }
            for j in 0..<nArch {          // lo resumido a 2 cm
                let k = Float(self.archCounts[j])
                let p = self.archSums[j] / k
                let c = self.archColors[j] / k
                putFloat(p.x); putFloat(p.y); putFloat(p.z)
                body[o] = UInt8(min(255, max(0, c.x.rounded())))
                body[o + 1] = UInt8(min(255, max(0, c.y.rounded())))
                body[o + 2] = UInt8(min(255, max(0, c.z.rounded())))
                o += 3
            }
            data.append(contentsOf: body)

            do {
                let url = try ScanStore.newScanURL()
                try data.write(to: url, options: .atomic)
                DispatchQueue.main.async { completion(.success(url)) }
            } catch {
                DispatchQueue.main.async { completion(.failure(error)) }
            }
        }
    }
}

/// Archivos de escaneo en Documentos/Escaneos (visibles también en la app Archivos).
enum ScanStore {
    static func folder() throws -> URL {
        let docs = try FileManager.default.url(for: .documentDirectory, in: .userDomainMask,
                                               appropriateFor: nil, create: true)
        let dir = docs.appendingPathComponent("Escaneos", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    static func newScanURL() throws -> URL {
        let f = DateFormatter()
        f.locale = Locale(identifier: "es_MX")
        f.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        return try folder().appendingPathComponent("Escaneo_\(f.string(from: Date())).ply")
    }

    /// Lo que hay guardado en el iPhone: nubes (.ply), paquetes (.zip), modelos (.step y .stl) y carpetas de vistas RGBD_…
    /// ya cerradas (con ellas se puede armar un STEP en cualquier momento).
    static func list() -> [URL] {
        guard let dir = try? folder(),
              let items = try? FileManager.default.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey]) else { return [] }
        return items.filter { url in
            if ["ply", "zip", "step", "stl"].contains(url.pathExtension.lowercased()) { return true }
            return isFramesFolder(url)
        }.sorted { a, b in
            let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return da > db
        }
    }

    /// Carpeta RGBD_… cerrada (tiene meta.json): las vistas con las que se arma un modelo STEP en el iPhone.
    static func isFramesFolder(_ url: URL) -> Bool {
        guard url.lastPathComponent.hasPrefix("RGBD_") else { return false }
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), isDir.boolValue else { return false }
        return FileManager.default.fileExists(atPath: url.appendingPathComponent("meta.json").path)
    }

    /// Dónde se guarda el STEP de una carpeta de vistas: Escaneo_<fecha>_<detalle>.step junto a ella.
    static func stepURL(forFrames dir: URL, detail: StepDetail) -> URL {
        var base = dir.lastPathComponent
        if base.hasPrefix("RGBD_") { base = String(base.dropFirst(5)) }
        return dir.deletingLastPathComponent().appendingPathComponent("Escaneo_\(base)_\(detail.fileSuffix).step")
    }

    /// Bytes que ocupa un archivo o una carpeta completa.
    static func bytes(_ url: URL) -> Int {
        let fm = FileManager.default
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: url.path, isDirectory: &isDir) else { return 0 }
        if !isDir.boolValue {
            return (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        }
        var total = 0
        if let e = fm.enumerator(at: url, includingPropertiesForKeys: [.fileSizeKey]) {
            for case let f as URL in e {
                total += (try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            }
        }
        return total
    }

    static func sizeText(_ url: URL) -> String {
        return ByteCountFormatter.string(fromByteCount: Int64(bytes(url)), countStyle: .file)
    }
}
