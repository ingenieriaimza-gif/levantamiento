import SwiftUI
import SceneKit
import WebKit

/// Revisar 3D: muestra el modelo terminado de la PC (con fotos), o el modelo en vivo de la PC,
/// o la nube del iPhone si no hay PC (y, con un objeto encuadrado, el objeto a detalle). Se gira con un dedo, se acerca con dos, doble toque para
/// acercarse a un punto, y con "Medir" se toca un punto y luego otro.
struct ReviewView: View {
    @ObservedObject var engine: ScanEngine
    @ObservedObject var link: PCLink
    @ObservedObject private var fine: FineCloudBuilder
    @Environment(\.dismiss) private var dismiss
    @StateObject private var finalMeasure = MeasureController()

    enum Source: Hashable {
        case photo(PCLink.PCModel)      // vista foto-realista entrenada en la PC (solo para ver)
        case final(PCLink.PCModel)
        case live
        case cloud
        case object                     // el objeto encuadrado, reconstruido a detalle en el iPhone
    }
    enum ReviewCamera { case perspective, top, front }

    @State private var source: Source?
    @State private var models: [PCLink.PCModel] = []
    @State private var content: SCNNode?
    @State private var center = SIMD3<Float>(repeating: 0)
    @State private var size = SIMD3<Float>(repeating: 1)
    @State private var triangles = 0
    @State private var pickPoints: [SIMD3<Float>] = []
    @State private var loading: String? = "Buscando el modelo…"
    @State private var view: ReviewCamera = .perspective
    @State private var cameraToken = 0
    @State private var measuring = false
    @State private var loadID = 0
    @State private var material: FineCloudBuilder.Request?     // fotos y cajas para el objeto a detalle
    @State private var showingFine = false                     // ya se ve la nube a detalle (no la vista rápida)
    @State private var fineCount = 0
    @State private var fineSpacing: Float = 0
    @State private var minSpan: Float = 0.5
    @State private var pickRadius: Float = 0.006

    /// Modelo de la PC que se abre directo (cuando se entra desde "Mis escaneos").
    private let initial: PCLink.PCModel?

    init(engine: ScanEngine, initial: PCLink.PCModel? = nil) {
        _engine = ObservedObject(wrappedValue: engine)
        _link = ObservedObject(wrappedValue: engine.link)
        _fine = ObservedObject(wrappedValue: engine.fineCloud)
        self.initial = initial
    }

    private var measure: MeasureController {
        if case .final = source { return finalMeasure }
        return engine.measure
    }

    var body: some View {
        ZStack {
            Color(white: 0.06).ignoresSafeArea()

            if case .photo(let m) = source, let url = link.photoViewURL(m) {
                PhotoWebView(url: url)
                    .ignoresSafeArea()
            } else if let content {
                ReviewSceneView(content: content, center: center, size: size, camera: view,
                                cameraToken: cameraToken, points: pickPoints, measure: measure,
                                minSpan: minSpan, pickRadius: pickRadius, fit: source == .object)
                    .ignoresSafeArea()
            } else if loading == nil && !isPhoto {
                if source == .object, case .failed(let why) = fine.phase {
                    ContentUnavailableView("No se pudo armar el objeto", systemImage: "exclamationmark.triangle",
                                           description: Text(why))
                } else if !(source == .object && fine.phase == .running) {
                    ContentUnavailableView("Todavía no hay nada que revisar",
                                           systemImage: "cube.transparent",
                                           description: Text("Escanea con la PC conectada; al terminar, aquí aparece el modelo final."))
                }
            }

            if let loading {
                VStack(spacing: 10) {
                    ProgressView()
                    Text(loading).font(.footnote).foregroundStyle(.secondary)
                }
                .padding(18)
                .hudPanel(radius: 20)
            }

            VStack(spacing: 10) {
                HStack(spacing: 8) {
                    sourceMenu
                    Spacer()
                    Button {
                        if case .photo(let m) = source {
                            // se mide sobre el modelo exacto, no sobre la vista foto-realista
                            measuring = true
                            select(.final(m))
                            return
                        }
                        measuring.toggle()
                        measure.active = measuring
                    } label: {
                        Label("Medir", systemImage: "ruler")
                            .lineLimit(1)
                            .fixedSize()
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 14)
                            .frame(minHeight: 44)
                            .background(measuring ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(.regularMaterial),
                                        in: Capsule(style: .continuous))
                            .overlay(Capsule(style: .continuous)
                                .strokeBorder(Color.white.opacity(measuring ? 0 : 0.10), lineWidth: 0.5))
                            .foregroundStyle(measuring ? Color.black : Color.primary)
                    }
                    .buttonStyle(PressableStyle())
                    .disabled(content == nil && !isPhoto)
                    .sensoryFeedback(.selection, trigger: measuring)
                    Button("Cerrar") { dismiss() }
                        .lineLimit(1)
                        .fixedSize()
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 14)
                        .frame(minHeight: 44)
                        .hudCapsule()
                        .buttonStyle(PressableStyle())
                        .foregroundStyle(.primary)
                }
                .dynamicTypeSize(...DynamicTypeSize.xLarge)      // como las barras de iOS

                Spacer()

                if isPhoto {
                    Text("Vista foto-realista entrenada en la PC. Gira con un dedo, acerca con dos; doble toque para acercarte a un punto. Para medir toca Medir (cambia al modelo exacto).")
                        .font(.caption)
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .hudPanel(radius: 18)
                        .allowsHitTesting(false)
                } else if measuring {
                    if source == .object && !link.isConnected {
                        MeasurePanel(measure: measure, onDone: { measuring = false; measure.active = false },
                                     note: "Toca dos veces para acercarte a un punto. Un toque pone cada punto.")
                    } else {
                        MeasurePanel(measure: measure, onDone: { measuring = false; measure.active = false })
                    }
                } else if content != nil || (source == .object && fine.phase == .running) {
                    infoPanel
                }

                if !isPhoto {
                    HStack(spacing: 10) {
                        cameraButton("Perspectiva", .perspective)
                        cameraButton("Planta", .top)
                        cameraButton("Frente", .front)
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .foregroundStyle(.white)
            .dynamicTypeSize(...DynamicTypeSize.xxxLarge)      // como la barra de la cámara: crece, pero sin salirse
        }
        .onAppear(perform: start)
        .onChange(of: fine.phase) { _, phase in
            guard source == .object else { return }
            if phase == .done, let cloud = fine.cloud {
                showFine(cloud, id: loadID)
            } else if case .failed = phase {
                loading = nil
            }
        }
        .onDisappear {
            content = nil                  // suelta la copia de la nube al cerrar
            pickPoints = []
            engine.setReviewing(false)
            engine.measure.active = false
            finalMeasure.active = false
        }
    }

    // MARK: Fuente

    private var isPhoto: Bool {
        if case .photo = source { return true }
        return false
    }

    private var sourceTitle: String {
        switch source {
        case .photo: return "Foto-realista"
        case .final: return "Modelo final"
        case .live: return "En vivo (PC)"
        case .cloud: return "Nube del iPhone"
        case .object: return "Objeto"
        case nil: return "Revisar 3D"
        }
    }

    /// Hay un objeto encuadrado con fotos en el iPhone (o ya se reconstruyó).
    private var hasObject: Bool { material != nil || fine.cloud != nil }

    private var sourceMenu: some View {
        Menu {
            if hasObject { Button("Objeto a detalle (iPhone)") { select(.object) } }
            if models.contains(where: { $0.foto }) {
                Section("Vista foto-realista (PC)") {
                    ForEach(models.filter { $0.foto }) { m in
                        Button("\(m.nombre) · \(m.fecha)") { select(.photo(m)) }
                    }
                }
            }
            if !models.isEmpty {
                Section("Modelos para medir (PC)") {
                    ForEach(models) { m in
                        Button("\(m.nombre) · \(m.fecha)") { select(.final(m)) }
                    }
                }
            }
            if engine.lastLiveMesh != nil { Button("En vivo (PC)") { select(.live) } }
            if engine.pointCount > 0 { Button(engine.pcCapture ? "Mapa de recorrido (iPhone)" : "Nube de puntos") { select(.cloud) } }
        } label: {
            HStack(spacing: 4) {
                Text(sourceTitle).lineLimit(1).minimumScaleFactor(0.8)
                Image(systemName: "chevron.down").font(.caption2)
            }
            .font(.subheadline.weight(.semibold))
            .padding(.horizontal, 14)
            .frame(minHeight: 44)
            .hudCapsule()
            .foregroundStyle(.primary)
        }
    }

    /// Solo para las capturas de pantalla de prueba (ver DemoMode): no se usa en la app normal.
    private func demoStart() {
        if DemoMode.scene == "revisar-objeto" {           // de punta a punta: reconstruye el escaneo simulado
            guard let dir = DemoMode.objectFrames else { loading = nil; return }
            material = FineCloudBuilder.Request(directory: dir, frames: 0, boxes: ObjectCrop.load(directory: dir))
            select(.object)
            return
        }
        let model = PCLink.PCModel(carpeta: "demo", nombre: "Skid compresor", fecha: "26 dic, 09:10",
                                   version: 1, mb: 84, foto: false)
        models = [model]
        source = .final(model)
        loadID += 1
        let a: [NSNumber] = [-0.9, 0.47, -0.3]
        let b: [NSNumber] = [0.9, 0.47, -0.3]
        finalMeasure.load([["a": a, "b": b, "nombre": "iPhone 1"]])
        if let mesh = try? StlReader.read(url: DemoMode.sampleSTL), let geometry = MeshGeometry.geometry(mesh) {
            let node = SCNNode(geometry: geometry)
            let ambient = SCNNode()
            ambient.light = SCNLight()
            ambient.light?.type = .ambient
            ambient.light?.intensity = 450
            let sun = SCNNode()
            sun.light = SCNLight()
            sun.light?.type = .directional
            sun.light?.intensity = 650
            sun.eulerAngles = SCNVector3(-0.9, 0.5, 0)
            node.addChildNode(ambient)
            node.addChildNode(sun)
            show(node, tris: mesh.triangleCount, id: loadID)
        }
        if DemoMode.scene == "revisar-medir" {
            measuring = true
            finalMeasure.active = true
        }
    }

    private func start() {
        if DemoMode.isOn { demoStart(); return }
        engine.setReviewing(true)       // la sesión de seguimiento sigue viva; solo se dejan de sumar puntos mientras miras
        engine.measure.onChange = { [weak engine] list in engine?.sendMeasures(list) }
        // Los modelos finales vienen de la PC en una versión ligera hecha para el iPhone (texturas reducidas,
        // tope de triángulos): el modelo completo cerraba la app por memoria. Hay que estar conectado a la PC.
        models = []
        if let initial {
            models = [initial]
            select(.final(initial))
        }
        let direct = initial != nil
        engine.objectMaterial { request in
            material = request
            guard link.isConnected else {
                if !direct { chooseDefault() }
                return
            }
            // primero lo que ya está en el iPhone (antes, con la red cargada, no se veía nada mientras contestaba la PC)
            if !direct {
                if hasObject || engine.pointCount > 0 || engine.lastLiveMesh != nil { chooseDefault() }
                else { loading = "Buscando modelos en la PC…" }
            }
            link.fetchModels { list in
                if !list.isEmpty { models = list }
                if !direct && source == nil { chooseDefault() }
            }
        }
    }

    /// Lo más útil primero: el objeto encuadrado a detalle (si se escaneó en el iPhone); si no, el modelo final de la PC
    /// si es más nuevo que lo último escaneado; si hay un escaneo en curso, lo que la PC lleva en vivo.
    private func chooseDefault() {
        if hasObject && !engine.isScanning && !engine.pcCapture {
            select(.object)
            return
        }
        let newest = models.first
        let liveTime = engine.lastLiveMeshTime?.timeIntervalSince1970 ?? 0
        let inProgress = engine.isScanning || engine.pointCount > 0
        if let m = newest, !engine.isScanning, Double(m.version) > liveTime {
            select(.final(m))
        } else if inProgress, engine.lastLiveMesh != nil {
            select(.live)
        } else if engine.pointCount > 0 {
            select(.cloud)
        } else if let m = newest {
            select(.final(m))
        } else if engine.lastLiveMesh != nil {
            select(.live)
        } else {
            loading = nil
        }
    }

    private func select(_ s: Source) {
        measure.active = false
        source = s
        measure.active = measuring
        loadID += 1
        let id = loadID
        switch s {
        case .photo:
            measuring = false
            content = nil
            loading = nil
        case .final(let m): loadFinal(m, id: id)
        case .live: loadLive(id: id)
        case .cloud: loadCloud(id: id)
        case .object: loadObject(id: id)
        }
    }

    private func show(_ node: SCNNode, points: [SIMD3<Float>] = [], tris: Int, id: Int) {
        guard id == loadID else { return }
        let object = source == .object
        minSpan = object ? 0.08 : 0.5
        pickRadius = object && fineSpacing > 0 && showingFine ? max(0.0015, fineSpacing * 3) : 0.006
        let (lo, hi) = ReviewSceneView.worldBounds(node)
        center = (lo + hi) / 2
        size = hi - lo
        triangles = tris
        pickPoints = points
        content = node
        cameraToken += 1
        let span = max(size.x, max(size.y, size.z))
        measure.markScale = max(object ? 0.08 : 0.3, min(4, span / 2))
        loading = nil
    }

    private func loadFinal(_ m: PCLink.PCModel, id: Int) {
        loading = "Descargando el modelo final (\(String(format: "%.0f", m.mb)) MB)…"
        finalMeasure.onChange = { [weak engine] list in engine?.sendMeasures(list, carpeta: m.carpeta) }
        finalMeasure.load([])
        link.fetchMeasures(m.carpeta) { list in
            if id == loadID { finalMeasure.load(list) }
        }
        link.downloadModel(m, progress: { p in
            if id == loadID, p < 1 { loading = "Descargando el modelo final… \(Int(min(1, max(0, p)) * 100)) %" }
        }, done: { url in
            guard id == loadID else { return }
            guard let url else {
                loading = nil
                if engine.lastLiveMesh != nil { select(.live) }
                return
            }
            loading = "Abriendo el modelo…"
            DispatchQueue.global(qos: .userInitiated).async {
                let scene = try? SCNScene(url: url, options: [.checkConsistency: false])
                let node = SCNNode()
                var tris = 0
                if let scene {
                    for c in scene.rootNode.childNodes { node.addChildNode(c) }
                    node.enumerateHierarchy { n, _ in
                        guard let g = n.geometry else { return }
                        tris += g.elements.reduce(0) { $0 + $1.primitiveCount }
                        for mat in g.materials {
                            mat.lightingModel = .constant      // se ve como en las fotos, sin sombras falsas
                            mat.isDoubleSided = true
                        }
                    }
                }
                DispatchQueue.main.async {
                    if scene == nil { loading = "No se pudo abrir el modelo."; return }
                    show(node, tris: tris, id: id)
                }
            }
        })
    }

    private func loadLive(id: Int) {
        guard let data = engine.lastLiveMesh else { loading = nil; return }
        loading = "Preparando…"
        DispatchQueue.global(qos: .userInitiated).async {
            let g = FrameCodec.liveMeshGeometry(data, tint: false)
            g?.materials.first?.transparency = 1
            let tris = g?.elements.first?.primitiveCount ?? 0
            DispatchQueue.main.async {
                guard let g else { loading = nil; return }
                show(SCNNode(geometry: g), tris: tris, id: id)
            }
        }
    }

    private func loadCloud(id: Int) {
        loading = "Preparando la nube…"
        engine.makeReviewData(mode: .real) { geo, _, pts in
            guard id == loadID else { return }
            guard let geo else { loading = nil; return }
            show(SCNNode(geometry: geo), points: pts, tris: 0, id: id)
        }
    }

    /// El objeto encuadrado a detalle. Mientras se arma (unos segundos) se ve la nube rápida recortada a la caja.
    private func loadObject(id: Int) {
        showingFine = false
        content = nil
        pickPoints = []
        if let cloud = fine.cloud, material == nil || fine.request == material {
            showFine(cloud, id: id)
            return
        }
        guard let request = material else { loading = nil; return }
        loading = nil
        fine.build(request)
        if engine.pointCount > 0 {
            engine.makeReviewData(mode: .real, only: request.boxes) { geo, _, pts in
                guard id == loadID, !showingFine, let geo else { return }
                show(SCNNode(geometry: geo), points: pts, tris: 0, id: id)
            }
        }
    }

    private func showFine(_ cloud: FineCloud.Cloud, id: Int) {
        if content == nil { loading = "Preparando la nube…" }
        DispatchQueue.global(qos: .userInitiated).async {
            let geometry = CloudGeometry.make(cloud)
            let points = CloudGeometry.pickPoints(cloud)
            DispatchQueue.main.async {
                guard id == loadID else { return }
                guard let geometry else { loading = nil; return }
                showingFine = true
                fineCount = cloud.count
                fineSpacing = cloud.spacing
                show(SCNNode(geometry: geometry), points: points, tris: 0, id: id)
                if DemoMode.isOn { DemoMode.markReady() }
            }
        }
    }

    // MARK: Paneles

    private var infoPanel: some View {
        VStack(alignment: .leading, spacing: 6) {
            if content != nil {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Ancho × Largo × Alto").font(.caption).foregroundStyle(.secondary)
                        Text(source == .object ? CloudGeometry.sizeText(size)
                             : String(format: "%.2f × %.2f × %.2f m", size.x, size.z, size.y))
                            .font(.title3.weight(.semibold))
                            .monospacedDigit()
                    }
                    Spacer(minLength: 8)
                    if source == .object, showingFine, let url = fine.fileURL {
                        ShareLink(item: url) {
                            Label("Compartir", systemImage: "square.and.arrow.up")
                                .labelStyle(.iconOnly)
                                .font(.title3)
                                .frame(width: 44, height: 44)
                        }
                        .accessibilityLabel("Compartir la nube del objeto")
                    }
                }
            }
            if source == .object && fine.phase == .running && !showingFine {
                ProgressView(value: fine.progress)
                Text("Armando el objeto a detalle: \(fine.stage)").font(.caption).monospacedDigit()
            }
            Text(sourceNote).font(.caption).foregroundStyle(.secondary)
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .hudPanel(radius: 18)
    }

    private var sourceNote: String {
        switch source {
        case .photo: return ""
        case .final: return "Modelo final de la PC con fotos (\(triangles >= 1000 ? "\(triangles / 1000) mil" : "\(triangles)") triángulos). Es el más exacto para medir."
        case .live: return "Vista en vivo de la PC (resolución de 1 cm). Para medir con exactitud usa el modelo final."
        case .cloud:
            if engine.pcCapture { return "Mapa de recorrido del iPhone (un punto cada 2 cm). El modelo exacto lo crea la PC." }
            return hasObject ? "Nube rápida del iPhone. El objeto encuadrado se ve mejor en «Objeto a detalle»."
                             : "Nube rápida del iPhone (sin PC). Encuadra un objeto para verlo a detalle."
        case .object:
            if showingFine {
                let text = "Tu objeto encuadrado, reconstruido en el iPhone: \(CloudGeometry.countText(fineCount)), uno cada \(CloudGeometry.spacingText(fineSpacing))."
                return fine.fileURL == nil ? text : text + " Ya quedó en Mis escaneos."
            }
            if case .failed(let why) = fine.phase { return why + (content == nil ? "" : " Se ve la nube rápida.") }
            return content == nil ? "Tarda unos segundos. Puedes cerrar y volver." : "Mientras tanto, esta es la vista rápida."
        case nil: return ""
        }
    }

    private func cameraButton(_ title: String, _ cam: ReviewCamera) -> some View {
        Button(title) { view = cam; cameraToken += 1 }
            .font(.footnote.weight(.semibold))
            .padding(.horizontal, 16)
            .frame(minHeight: 44)
            .background(view == cam ? Color.white.opacity(0.28) : Color.white.opacity(0.1), in: Capsule(style: .continuous))
            .buttonStyle(PressableStyle())
            .sensoryFeedback(.selection, trigger: view)
    }
}

/// Página de la PC con la vista foto-realista (Gaussian Splatting), dentro de la app.
struct PhotoWebView: UIViewRepresentable {
    let url: URL

    func makeUIView(context: Context) -> WKWebView {
        let v = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        v.isOpaque = false
        v.backgroundColor = UIColor(white: 0.06, alpha: 1)
        v.scrollView.isScrollEnabled = false
        v.scrollView.bounces = false
        v.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData))
        context.coordinator.url = url
        return v
    }

    func updateUIView(_ v: WKWebView, context: Context) {
        if context.coordinator.url != url {
            context.coordinator.url = url
            v.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData))
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }
    final class Coordinator { var url: URL? }
}

/// Vista SceneKit: girar, acercar, doble toque para acercarse a un punto y toque para medir.
struct ReviewSceneView: UIViewRepresentable {
    let content: SCNNode
    let center: SIMD3<Float>
    let size: SIMD3<Float>
    let camera: ReviewView.ReviewCamera
    let cameraToken: Int
    let points: [SIMD3<Float>]
    let measure: MeasureController
    var minSpan: Float = 0.5          // un objeto chico se encuadra de cerca
    var pickRadius: Float = 0.006     // radio que se promedia al tocar un punto para medir
    var fit = false                   // objetos: que quepan a lo ancho de la pantalla (en vertical es lo angosto)

    func makeUIView(context: Context) -> SCNView {
        let v = SCNView(frame: .zero)
        v.backgroundColor = UIColor(white: 0.06, alpha: 1)
        v.allowsCameraControl = true
        v.antialiasingMode = .multisampling4X
        v.scene = SCNScene()
        let holder = SCNNode()
        holder.name = "holder"
        v.scene?.rootNode.addChildNode(holder)
        let camNode = SCNNode()
        camNode.camera = SCNCamera()
        camNode.camera?.zNear = 0.005
        camNode.camera?.zFar = 500
        camNode.camera?.fieldOfView = 60
        camNode.camera?.projectionDirection = .vertical
        camNode.name = "cam"
        v.scene?.rootNode.addChildNode(camNode)
        v.pointOfView = camNode
        v.delegate = context.coordinator

        let c = context.coordinator
        c.view = v
        let double = UITapGestureRecognizer(target: c, action: #selector(Coordinator.doubleTapped(_:)))
        double.numberOfTapsRequired = 2
        let single = UITapGestureRecognizer(target: c, action: #selector(Coordinator.tapped(_:)))
        single.require(toFail: double)
        v.addGestureRecognizer(double)
        v.addGestureRecognizer(single)
        update(v, c)
        return v
    }

    func updateUIView(_ v: SCNView, context: Context) {
        update(v, context.coordinator)
    }

    private func update(_ v: SCNView, _ c: Coordinator) {
        c.points = points
        c.pickRadius = pickRadius
        c.measure = measure
        guard let holder = v.scene?.rootNode.childNode(withName: "holder", recursively: false) else { return }
        if c.content !== content {
            holder.childNodes.forEach { $0.removeFromParentNode() }
            holder.addChildNode(content)
            c.content = content
        }
        if measure.root.parent !== v.scene?.rootNode {
            v.scene?.rootNode.childNodes.filter { $0.name == "medidas" }.forEach { $0.removeFromParentNode() }
            measure.root.removeFromParentNode()
            measure.root.name = "medidas"
            v.scene?.rootNode.addChildNode(measure.root)
        }
        if c.cameraToken != cameraToken {
            c.cameraToken = cameraToken
            placeCamera(v)
        }
    }

    private func placeCamera(_ v: SCNView) {
        guard let camNode = v.scene?.rootNode.childNode(withName: "cam", recursively: false) else { return }
        let c = SCNVector3(center.x, center.y, center.z)
        let span = max(minSpan, max(size.x, max(size.y, size.z)))
        let dist = span * 1.3
        var offset: SIMD3<Float>            // de dónde se mira, respecto al centro
        var up = SIMD3<Float>(0, 1, 0)
        switch camera {
        case .perspective: offset = SIMD3<Float>(0.6, 0.5, 0.8) * dist
        case .top:
            offset = SIMD3<Float>(0, 1.2, 0) * dist
            up = SIMD3<Float>(0, 0, -1)
        case .front: offset = SIMD3<Float>(0, 0, 1.2) * dist
        }
        if fit {
            // el campo de visión vertical es de 60°; el horizontal sale de la forma de la vista (al crearse aún no la tiene)
            let aspect = v.bounds.height > 0 ? Float(v.bounds.width / v.bounds.height) : 0.46
            let dir = simd_normalize(offset)
            let right = simd_normalize(simd_cross(up, dir))
            let halfW = simd_dot(simd_abs(right), size * 0.5)
            let halfD = simd_dot(simd_abs(dir), size * 0.5)
            let needed = halfW / (tan(Float.pi / 6) * max(0.3, aspect)) * 1.05 + halfD * 0.4
            if needed > simd_length(offset) { offset = dir * needed }
        }
        camNode.simdPosition = center + offset
        if camera == .top {
            camNode.look(at: c, up: SCNVector3(0, 0, -1), localFront: SCNVector3(0, 0, -1))
        } else {
            camNode.look(at: c)
        }
        v.pointOfView = camNode
        v.defaultCameraController.target = c
    }

    /// Caja envolvente en coordenadas del mundo (incluye todos los hijos).
    static func worldBounds(_ node: SCNNode) -> (SIMD3<Float>, SIMD3<Float>) {
        var lo = SIMD3<Float>(repeating: .greatestFiniteMagnitude)
        var hi = SIMD3<Float>(repeating: -.greatestFiniteMagnitude)
        node.enumerateHierarchy { n, _ in
            guard n.geometry != nil else { return }
            let (a, b) = n.boundingBox
            for x in [a.x, b.x] { for y in [a.y, b.y] { for z in [a.z, b.z] {
                let p = n.simdConvertPosition(SIMD3<Float>(x, y, z), to: nil)
                lo = simd_min(lo, p); hi = simd_max(hi, p)
            } } }
        }
        if lo.x > hi.x { return (.zero, .zero) }
        return (lo, hi)
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator: NSObject, SCNSceneRendererDelegate {
        weak var view: SCNView?
        var content: SCNNode?
        var cameraToken = -1
        var points: [SIMD3<Float>] = []
        var pickRadius: Float = 0.006
        weak var measure: MeasureController?
        private var lastScaleCheck: TimeInterval = 0
        private var lastScale: Float = 0

        /// Punto 3D bajo el dedo: sobre la superficie del modelo (exacto) o, en la nube, el punto más cercano.
        func point(at p: CGPoint) -> SIMD3<Float>? {
            guard let v = view else { return nil }
            if !points.isEmpty { return PointPicker.pick(at: p, in: v, points: points, smooth: pickRadius) }
            guard let content else { return nil }
            let hits = v.hitTest(p, options: [.searchMode: SCNHitTestSearchMode.closest.rawValue,
                                              .rootNode: content, .ignoreHiddenNodes: true])
            return hits.first?.simdWorldCoordinates
        }

        @objc func tapped(_ g: UITapGestureRecognizer) {
            guard let v = view, let m = measure, m.active else { return }
            if let p = point(at: g.location(in: v)) { m.tap(p) } else { m.missed = true }
        }

        /// Doble toque: acercarse a ese punto (cada doble toque acerca más) y girar alrededor de él.
        @objc func doubleTapped(_ g: UITapGestureRecognizer) {
            guard let v = view, let pov = v.pointOfView, let hit = point(at: g.location(in: v)) else { return }
            let from = pov.simdWorldPosition
            let dist = simd_distance(from, hit)
            let newDist = max(0.06, min(0.45, dist * 0.45))
            let dir = simd_normalize(from - hit)
            SCNTransaction.begin()
            SCNTransaction.animationDuration = 0.35
            pov.simdWorldPosition = hit + dir * newDist
            pov.simdLook(at: hit)
            SCNTransaction.commit()
            v.defaultCameraController.target = SCNVector3(hit.x, hit.y, hit.z)
        }

        /// Marcas de medida de tamaño parecido en pantalla, de lejos o de cerca.
        func renderer(_ renderer: SCNSceneRenderer, updateAtTime time: TimeInterval) {
            guard time - lastScaleCheck > 0.25, let v = view, let pov = v.pointOfView else { return }
            lastScaleCheck = time
            let t = v.defaultCameraController.target
            let d = simd_distance(pov.simdWorldPosition, SIMD3<Float>(t.x, t.y, t.z))
            let s = max(0.08, min(6, d / 0.8))
            if lastScale == 0 || abs(s - lastScale) / lastScale > 0.25 {
                lastScale = s
                DispatchQueue.main.async { [weak self] in self?.measure?.markScale = s }
            }
        }
    }
}
