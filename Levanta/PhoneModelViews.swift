import SwiftUI
import SceneKit
import simd

private let stepAccent = Color(red: 0.96, green: 0.66, blue: 0.13)

// MARK: - Selector: dónde se procesa

/// "Procesar en: PC | iPhone". Solo se puede cambiar antes de empezar un escaneo.
struct ProcessModePicker: View {
    @ObservedObject var engine: ScanEngine
    let locked: Bool

    var body: some View {
        VStack(spacing: 6) {
            Picker("Procesar en", selection: $engine.processMode) {
                Text("Procesar en la PC").tag(ProcessMode.pc)
                Text("Procesar en el iPhone").tag(ProcessMode.phone)
            }
            .pickerStyle(.segmented)
            .disabled(locked)
            Text(locked
                 ? "El modo queda fijo en cuanto hay un escaneo. Para cambiarlo, borra primero el escaneo actual (papelera)."
                 : (engine.processMode == .pc
                    ? "La PC arma el modelo con fotos, Navisworks y SolidWorks."
                    : "El iPhone arma un modelo STEP (y STL para SolidWorks) y lo compartes por WhatsApp. Ideal para zonas pequeñas."))
                .font(.caption2)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

// MARK: - Botón para terminar en el iPhone

struct PhoneFinishButton: View {
    @ObservedObject var engine: ScanEngine
    @State private var confirm = false

    var body: some View {
        Button {
            confirm = true
        } label: {
            Label("Terminar y crear el STEP en el iPhone", systemImage: "cube.fill")
                .font(.subheadline.weight(.semibold))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
                .background(Color.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 12))
        }
        .disabled(engine.keyframeCount < 3 || engine.modeler.isRunning)
        .confirmationDialog("¿Terminar el escaneo?", isPresented: $confirm, titleVisibility: .visible) {
            ForEach(StepDetail.allCases) { d in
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
        .alert("No hay una app para abrir STEP", isPresented: $noAppForStep) {
            Button("Entendido", role: .cancel) {}
        } message: {
            Text("Instala eDrawings (o usa Compartir para mandarlo a otra app) y vuelve a intentar.")
        }
    }

    // Armando el modelo
    private var runningView: some View {
        VStack(spacing: 18) {
            Spacer()
            Image(systemName: "cube.transparent")
                .font(.system(size: 54))
                .foregroundStyle(stepAccent)
            Text("Creando el modelo en el iPhone")
                .font(.headline)
            VStack(spacing: 8) {
                ProgressView(value: min(1, max(0, modeler.progress)))
                    .tint(stepAccent)
                HStack {
                    Text(modeler.stage).lineLimit(2)
                    Spacer()
                    Text("\(Int(min(1, max(0, modeler.progress)) * 100)) %")
                        .font(.body.monospacedDigit().weight(.bold))
                }
                .font(.footnote)
                .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 24)
            Text("Deja la app abierta y el iPhone encendido hasta que termine. Si el escaneo es muy grande conviene hacerlo en la PC.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 28)
            Spacer()
            Button(role: .destructive) {
                modeler.cancel()
            } label: {
                Text("Cancelar").frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .padding(.horizontal, 24)
            .padding(.bottom, 20)
        }
    }

    // Terminado: vista previa y compartir
    private var doneView: some View {
        ScrollView {
            VStack(spacing: 0) {
                if let mesh = modeler.preview {
                    MeshPreview(mesh: mesh)
                        .frame(maxWidth: .infinity)
                        .frame(height: 260)
                }
                if let out = modeler.output {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(out.stepURL.deletingPathExtension().lastPathComponent)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Group {
                            row("Caras", countText(out.faces) + " (detalle \(out.detail.title.lowercased()))")
                            row("Archivo STEP", sizeText(out.bytes))
                            if out.stlURL != nil { row("Archivo STL", sizeText(out.stlBytes)) }
                            row("Tamaño", out.dimensions)
                            row("Precisión del vóxel", String(format: "%.1f mm", out.voxelMM))
                        }
                        Text("Es una superficie de caras planas tomada del escaneo (no un sólido con operaciones): sirve para ver, medir y como referencia en CAD.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        Button {
                            if !OpenInApp.shared.open(out.stepURL) { noAppForStep = true }
                        } label: {
                            Label("Abrir el STEP en eDrawings", systemImage: "cube.transparent")
                                .font(.headline)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 8)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(stepAccent)
                        .foregroundStyle(.black)
                        ShareLink(item: out.stepURL) {
                            Label("Compartir STEP (WhatsApp, Archivos, correo…)", systemImage: "square.and.arrow.up")
                                .font(.subheadline.weight(.semibold))
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 6)
                        }
                        .buttonStyle(.bordered)
                        .tint(stepAccent)
                        if let stl = out.stlURL {
                            ShareLink(item: stl) {
                                Label("Compartir STL (para SolidWorks)", systemImage: "square.and.arrow.up")
                                    .font(.subheadline.weight(.semibold))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 6)
                            }
                            .buttonStyle(.bordered)
                            .tint(stepAccent)
                            Text("SolidWorks tarda en abrir un STEP con muchas caras (cada triángulo es una cara). Para SolidWorks usa el STL: abre en segundos. Archivo › Abrir › tipo STL › Opciones › importar como malla, en milímetros.")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Text("«Abrir el STEP en eDrawings» muestra la lista de apps que abren STEP: toca eDrawings (si abre pero no dibuja el modelo, usa la vista de arriba o el botón «Ver en 3D» de Mis escaneos). En «Compartir» elige WhatsApp. Los archivos también quedan en la app Archivos › Levanta › Escaneos.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(16)
                }
            }
        }
    }

    private func sizeText(_ bytes: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }

    private func row(_ title: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title).foregroundStyle(.secondary)
            Spacer()
            Text(value).multilineTextAlignment(.trailing)
        }
        .font(.footnote)
    }

    private func countText(_ n: Int) -> String {
        let f = NumberFormatter()
        f.numberStyle = .decimal
        return f.string(from: NSNumber(value: n)) ?? "\(n)"
    }

    // Error
    private var failedView: some View {
        VStack(spacing: 16) {
            Spacer()
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 46))
                .foregroundStyle(.orange)
            Text("No se pudo crear el modelo")
                .font(.headline)
            Text(modeler.errorText ?? "Error desconocido.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 28)
            Spacer()
        }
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
        return String(format: "%@ · %.0f × %.0f × %.0f mm", facesText, d.x, d.y, d.z)
    }

    var body: some View {
        NavigationStack {
            ZStack {
                Color(white: 0.1).ignoresSafeArea()
                if let mesh {
                    MeshPreview(mesh: mesh)
                        .ignoresSafeArea(edges: .bottom)
                } else if failed {
                    VStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.largeTitle)
                        Text("No se pudo abrir el modelo.")
                            .font(.headline)
                        Text("El archivo STL puede estar incompleto. Vuelve a crear el modelo desde las vistas.")
                            .font(.footnote)
                            .multilineTextAlignment(.center)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 32)
                    }
                    .foregroundStyle(.white)
                } else {
                    ProgressView("Abriendo el modelo…")
                        .tint(.white)
                        .foregroundStyle(.white)
                }
            }
            .navigationTitle(url.deletingPathExtension().lastPathComponent)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Cerrar") { dismiss() }
                }
            }
            .safeAreaInset(edge: .bottom) {
                if mesh != nil {
                    Text(info + "\nGíralo con un dedo · acerca con dos dedos")
                        .font(.caption.monospaced())
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.white.opacity(0.8))
                        .padding(.vertical, 8)
                        .frame(maxWidth: .infinity)
                        .background(.black.opacity(0.45))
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

/// Modelo girable con el dedo.
struct MeshPreview: UIViewRepresentable {
    let mesh: TriMesh

    func makeUIView(context: Context) -> SCNView {
        let view = SCNView(frame: .zero)
        view.backgroundColor = UIColor(white: 0.1, alpha: 1)
        view.autoenablesDefaultLighting = true
        view.allowsCameraControl = true
        view.antialiasingMode = .multisampling4X
        let scene = SCNScene()
        view.scene = scene
        if let geo = MeshGeometry.geometry(mesh), let b = mesh.bounds {
            let center = (b.lo + b.hi) * 0.5
            let extent = b.hi - b.lo
            let radius = max(Float(0.1), simd_length(extent) * 0.5)
            let node = SCNNode(geometry: geo)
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
            view.pointOfView = cameraNode
        }
        return view
    }

    func updateUIView(_ uiView: SCNView, context: Context) {}
}
