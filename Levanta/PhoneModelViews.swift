import SwiftUI
import SceneKit
import simd

// MARK: - Selector: dónde se procesa

/// "Procesar en: PC | iPhone". Solo se puede cambiar antes de empezar un escaneo.
struct ProcessModePicker: View {
    @ObservedObject var engine: ScanEngine
    let locked: Bool

    private var caption: String {
        if locked { return "El modo queda fijo mientras haya un escaneo. Para cambiarlo, bórralo primero (papelera)." }
        return engine.processMode == .pc
            ? "La PC arma el modelo con fotos, Navisworks y SolidWorks."
            : "El iPhone arma un modelo STEP (y STL para SolidWorks) y lo compartes por WhatsApp. Ideal para zonas pequeñas."
    }

    var body: some View {
        VStack(spacing: 8) {
            Picker("Procesar", selection: $engine.processMode) {
                Text("Procesar en la PC").tag(ProcessMode.pc)
                Text("Procesar en el iPhone").tag(ProcessMode.phone)
            }
            .pickerStyle(.segmented)
            .disabled(locked)
            .sensoryFeedback(.selection, trigger: engine.processMode)
            Text(caption)
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

// MARK: - Botón para terminar en el iPhone

struct PhoneFinishButton: View {
    @ObservedObject var engine: ScanEngine
    /// Se observa aparte: la opción «Objeto» aparece cuando hay una caja encuadrada.
    @ObservedObject var focus: FocusController
    @State private var confirm = false

    var body: some View {
        Button {
            confirm = true
        } label: {
            Label("Terminar y crear el STEP en el iPhone", systemImage: "cube.fill")
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(HUDProminentButtonStyle())
        .disabled(engine.keyframeCount < 3 || engine.modeler.isRunning)
        .confirmationDialog("¿Terminar el escaneo?", isPresented: $confirm, titleVisibility: .visible) {
            ForEach(StepDetail.available(hasBox: !focus.zones.isEmpty, onlyObject: focus.onlyObject)) { d in
                Button(d.menuTitle) { engine.finishOnPhone(detail: d) }
            }
            Button("Seguir escaneando", role: .cancel) {}
        } message: {
            Text("El iPhone arma el modelo con lo que escaneaste; puede tardar varios minutos. Deja la app abierta y el iPhone conectado a la corriente si el escaneo es grande.")
        }
    }
}

// MARK: - Ventana de avance y resultado

/// Presenta la ventana del modelo mientras haya algo que mostrar (avance, resultado o error).
struct PhoneModelHost: View {
    @ObservedObject var modeler: PhoneModeler
    let onClosed: () -> Void

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .sheet(isPresented: Binding(
                get: { modeler.phase != .idle },
                set: { shown in if !shown { modeler.dismiss() } })) {
                PhoneModelSheet(modeler: modeler)
                    .presentationDragIndicator(.visible)
            }
            .onChange(of: modeler.phase) { _, newPhase in
                if newPhase == .idle { onClosed() }
            }
    }
}

struct PhoneModelSheet: View {
    @ObservedObject var modeler: PhoneModeler
    @State private var noAppForStep = false

    var body: some View {
        NavigationStack {
            Group {
                switch modeler.phase {
                case .running: runningView
                case .done: doneView
                case .failed: failedView
                case .idle: Color.clear
                }
            }
            .navigationTitle("Modelo 3D")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    if modeler.phase == .done || modeler.phase == .failed {
                        Button("Cerrar") { modeler.dismiss() }
                    }
                }
            }
        }
        .interactiveDismissDisabled(modeler.phase == .running)
        .sensoryFeedback(.success, trigger: modeler.phase) { _, new in new == .done }
        .sensoryFeedback(.error, trigger: modeler.phase) { _, new in new == .failed }
        .alert("No hay una app para abrir STEP", isPresented: $noAppForStep) {
            Button("Entendido", role: .cancel) {}
        } message: {
            Text("Instala eDrawings (o usa Compartir para mandarlo a otra app) y vuelve a intentar.")
        }
    }

    private var progressValue: Double { min(1, max(0, modeler.progress)) }

    // Armando el modelo
    private var runningView: some View {
        VStack(spacing: 20) {
            Spacer()
            Image(systemName: "cube.transparent")
                .font(.system(size: 56, weight: .light))
                .foregroundStyle(Theme.accent)
                .symbolEffect(.pulse)
            VStack(spacing: 6) {
                Text("Creando el modelo en el iPhone")
                    .font(.title3.weight(.semibold))
                Text(modeler.stage)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
            }
            VStack(spacing: 8) {
                ProgressView(value: progressValue)
                    .tint(Theme.accent)
                Text("\(Int(progressValue * 100)) %")
                    .font(.title2.weight(.semibold))
                    .monospacedDigit()
                    .contentTransition(.numericText())
            }
            .padding(.horizontal, 32)
            Text("Deja la app abierta y el iPhone encendido hasta que termine. Si el escaneo es muy grande conviene hacerlo en la PC.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)
            Spacer()
            Button(role: .destructive) {
                modeler.cancel()
            } label: {
                Text("Cancelar").frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
            .controlSize(.large)
            .padding(.horizontal, 24)
            .padding(.bottom, 20)
        }
    }

    // Terminado: vista previa y compartir
    private var doneView: some View {
        Form {
            if let out = modeler.output {
                if let mesh = modeler.preview {
                    Section {
                        MeshPreview(mesh: mesh)
                            .frame(height: 260)
                            .listRowInsets(EdgeInsets())
                    }
                }
                Section {
                    LabeledContent("Archivo", value: out.stepURL.deletingPathExtension().lastPathComponent)
                    if out.detail == .object, out.stlURL != nil {
                        LabeledContent("Caras del STL", value: countText(out.stlFaces) + " (máximo detalle)")
                        LabeledContent("Caras del STEP", value: countText(out.faces) + " (ligero, abre rápido)")
                    } else {
                        LabeledContent("Caras", value: countText(out.faces) + " (detalle \(out.detail.title.lowercased()))")
                    }
                    LabeledContent("Archivo STEP", value: sizeText(out.bytes))
                    if out.stlURL != nil { LabeledContent("Archivo STL", value: sizeText(out.stlBytes)) }
                    LabeledContent("Tamaño", value: out.dimensions)
                    LabeledContent("Precisión del vóxel", value: String(format: "%.1f mm", out.voxelMM))
                } header: {
                    Text("Modelo")
                } footer: {
                    Text("Es una superficie de caras planas tomada del escaneo (no un sólido con operaciones): sirve para ver, medir y como referencia en CAD.")
                }
                Section {
                    Button {
                        if !OpenInApp.shared.open(out.stepURL) { noAppForStep = true }
                    } label: {
                        Label("Abrir el STEP en eDrawings", systemImage: "cube.transparent")
                    }
                    ShareLink(item: out.stepURL) {
                        Label("Compartir STEP (WhatsApp, Archivos…)", systemImage: "square.and.arrow.up")
                    }
                    if let stl = out.stlURL {
                        ShareLink(item: stl) {
                            Label("Compartir STL (para SolidWorks)", systemImage: "square.and.arrow.up")
                        }
                    }
                } header: {
                    Text("Abrir y compartir")
                } footer: {
                    Text("SolidWorks tarda en abrir un STEP con muchas caras (cada triángulo es una cara): para SolidWorks usa el STL, que abre en segundos (Archivo › Abrir › tipo STL › Opciones › malla, en milímetros). Si eDrawings abre el archivo pero no dibuja el modelo, usa la vista de arriba o «Ver en 3D» en Mis escaneos. Los archivos también quedan en la app Archivos › Levanta › Escaneos.")
                }
            }
        }
    }

    private func sizeText(_ bytes: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }

    private func countText(_ n: Int) -> String {
        let f = NumberFormatter()
        f.numberStyle = .decimal
        return f.string(from: NSNumber(value: n)) ?? "\(n)"
    }

    // Error
    private var failedView: some View {
        ContentUnavailableView("No se pudo crear el modelo",
                               systemImage: "exclamationmark.triangle.fill",
                               description: Text(modeler.errorText ?? "Error desconocido."))
    }
}

// MARK: - Vista previa 3D

enum MeshGeometry {

    /// Geometría de SceneKit con normales suaves (se promedian las de las caras vecinas).
    static func geometry(_ mesh: TriMesh) -> SCNGeometry? {
        let n = mesh.vertices.count
        let tri = mesh.triangles
        guard n > 0, tri.count >= 3 else { return nil }
        var normals = [SIMD3<Float>](repeating: SIMD3<Float>(0, 0, 0), count: n)
        var i = 0
        while i + 2 < tri.count {
            let a = Int(tri[i])
            let b = Int(tri[i + 1])
            let c = Int(tri[i + 2])
            i += 3
            if a < 0 || b < 0 || c < 0 || a >= n || b >= n || c >= n { continue }
            let pa = mesh.vertices[a]
            let pb = mesh.vertices[b]
            let pc = mesh.vertices[c]
            let fn = simd_cross(pb - pa, pc - pa)
            normals[a] += fn
            normals[b] += fn
            normals[c] += fn
        }
        var verts: [SCNVector3] = []
        var norms: [SCNVector3] = []
        verts.reserveCapacity(n)
        norms.reserveCapacity(n)
        for k in 0..<n {
            let p = mesh.vertices[k]
            var nn = normals[k]
            let len = simd_length(nn)
            if len > 1e-12 {
                nn = nn / len
            } else {
                nn = SIMD3<Float>(0, 1, 0)
            }
            verts.append(SCNVector3(p.x, p.y, p.z))
            norms.append(SCNVector3(nn.x, nn.y, nn.z))
        }
        let vertexSource = SCNGeometrySource(vertices: verts)
        let normalSource = SCNGeometrySource(normals: norms)
        let element = SCNGeometryElement(indices: tri, primitiveType: .triangles)
        let geometry = SCNGeometry(sources: [vertexSource, normalSource], elements: [element])
        let material = SCNMaterial()
        material.diffuse.contents = UIColor(white: 0.82, alpha: 1)
        material.lightingModel = .blinn
        material.isDoubleSided = true
        geometry.materials = [material]
        return geometry
    }
}

/// Visor 3D de un modelo guardado (el STL que acompaña a cada STEP): se gira con un dedo y se acerca con dos.
/// Sirve cuando eDrawings u otra app abre el archivo pero no lo dibuja.
struct StlViewerSheet: View {
    let url: URL
    @Environment(\.dismiss) private var dismiss
    @State private var mesh: TriMesh?
    @State private var failed = false

    private var info: String {
        guard let mesh, let b = mesh.bounds else { return "" }
        let d = (b.hi - b.lo) * 1000
        let faces = mesh.triangleCount
        let facesText = faces >= 1000 ? String(format: "%.0f mil caras", Double(faces) / 1000) : "\(faces) caras"
        let detail = ScanName.extra(url).map { $0 + " · " } ?? ""
        return detail + String(format: "%@ · %.0f × %.0f × %.0f mm", facesText, d.x, d.y, d.z)
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Color(white: 0.1).ignoresSafeArea()
                if let mesh {
                    MeshPreview(mesh: mesh)
                        .ignoresSafeArea(edges: .bottom)
                } else if failed {
                    ContentUnavailableView("No se pudo abrir el modelo",
                                           systemImage: "exclamationmark.triangle",
                                           description: Text("El archivo STL puede estar incompleto. Vuelve a crear el modelo desde las vistas."))
                } else {
                    ProgressView("Abriendo el modelo…")
                }
            }
            .navigationTitle(ScanName.title(url))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Cerrar") { dismiss() }
                }
            }
            .safeAreaInset(edge: .bottom) {
                if mesh != nil {
                    VStack(spacing: 2) {
                        Text(info).font(.footnote.weight(.medium)).monospacedDigit()
                        Text("Gíralo con un dedo · acerca con dos dedos")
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
        .preferredColorScheme(.dark)
        .task {
            let file = url
            let loaded: TriMesh? = await Task.detached(priority: .userInitiated) {
                try? StlReader.read(url: file)
            }.value
            if let loaded { mesh = loaded } else { failed = true }
        }
    }
}

/// Modelo girable con el dedo. La geometría de SceneKit se arma fuera del hilo principal (con cientos de miles de
/// triángulos tardaba lo suficiente para que la pantalla se trabara al abrirlo).
struct MeshPreview: UIViewRepresentable {
    let mesh: TriMesh

    func makeUIView(context: Context) -> SCNView {
        let view = SCNView(frame: .zero)
        view.backgroundColor = UIColor(white: 0.1, alpha: 1)
        view.autoenablesDefaultLighting = true
        view.allowsCameraControl = true
        view.antialiasingMode = .multisampling4X
        view.scene = SCNScene()
        let mesh = self.mesh
        Task.detached(priority: .userInitiated) { [weak view] in
            let geometry = MeshGeometry.geometry(mesh)
            let bounds = mesh.bounds
            guard let target = view else { return }
            await MainActor.run {
                guard let geometry, let b = bounds, let scene = target.scene else { return }
                let center = (b.lo + b.hi) * 0.5
                let extent = b.hi - b.lo
                let radius = max(Float(0.1), simd_length(extent) * 0.5)
                let node = SCNNode(geometry: geometry)
                node.position = SCNVector3(-center.x, -center.y, -center.z)
                scene.rootNode.addChildNode(node)
                let camera = SCNCamera()
                camera.zNear = Double(radius) * 0.01
                camera.zFar = Double(radius) * 30
                let cameraNode = SCNNode()
                cameraNode.camera = camera
                cameraNode.position = SCNVector3(radius * 0.9, radius * 0.7, radius * 2.2)
                cameraNode.look(at: SCNVector3(0, 0, 0))
                scene.rootNode.addChildNode(cameraNode)
                target.pointOfView = cameraNode
            }
        }
        return view
    }

    func updateUIView(_ uiView: SCNView, context: Context) {}
}
