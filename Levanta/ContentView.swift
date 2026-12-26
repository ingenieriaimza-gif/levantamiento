import SwiftUI
import ARKit
import Combine

private let accent = Color(red: 0.96, green: 0.66, blue: 0.13)   // ámbar de topografía

struct ContentView: View {
    @StateObject private var engine = ScanEngine()
    @State private var showSettings = false
    @State private var showScans = false
    @State private var saving = false
    @State private var confirmReset = false
    @State private var review: ReviewRequest?
    @State private var toast: String?

    /// Abrir Revisar 3D: sin modelo (elige solo lo más útil) o con un modelo de la PC elegido en "Mis escaneos".
    struct ReviewRequest: Identifiable {
        let id = UUID()
        let model: PCLink.PCModel?
    }

    /// Conectado a la PC: el iPhone solo captura y manda; el modelo lo crea la PC.
    private var pcMode: Bool {
        engine.pcCapture || (engine.pointCount == 0 && !engine.isScanning && engine.processMode == .pc
                             && engine.streamToPC && engine.link.isConnected)
    }

    /// Se procesa en el iPhone: se graba todo aquí y al terminar se arma un modelo STEP.
    private var phoneMode: Bool { engine.processMode == .phone }

    /// El selector PC/iPhone solo se puede cambiar antes de empezar un escaneo.
    private var modeLocked: Bool {
        engine.isScanning || engine.pointCount > 0 || engine.keyframeCount > 0 || engine.modeler.isRunning
    }

    var body: some View {
        ZStack {
            ARContainer(engine: engine)
                .ignoresSafeArea()

            reticle

            PhoneModelHost(modeler: engine.modeler, onClosed: { engine.resumeCameraAfterModel() })

            if engine.isScanning && engine.needRelocalize {
                RelocalizeCard(onContinue: { engine.resumeHere() })
            }

            VStack(spacing: 12) {
                topBar
                if engine.streamToPC && !phoneMode {
                    PCStatusPill(link: engine.link, triangles: engine.liveMeshTriangles)
                }
                if engine.streamToPC {
                    AppUpdateBanner(link: engine.link)
                }
                if engine.colorMode == .coverage && (engine.isScanning || engine.pointCount > 0) {
                    QualityLegend()
                }
                FocusBar(focus: engine.focus,
                         guide: engine.isScanning ? engine.guide : nil,
                         progress: engine.zoneProgress,
                         voice: $engine.voiceGuide,
                         scanning: engine.isScanning)
                Spacer()
                if engine.isScanning && engine.personInView {
                    Label("Persona detectada: se ignora", systemImage: "person.fill.xmark")
                        .font(.footnote.weight(.semibold))
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .background(Color(red: 0.35, green: 0.69, blue: 1.0).opacity(0.9), in: Capsule())
                        .foregroundStyle(.black)
                        .transition(.opacity)
                }
                if engine.isScanning && engine.holdingStill && !engine.tooFast && engine.guide?.kind != .ready {
                    Label("Sin movimiento: en pausa hasta que te muevas", systemImage: "pause.circle.fill")
                        .font(.footnote.weight(.semibold))
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .background(.ultraThinMaterial, in: Capsule())
                        .transition(.opacity)
                }
                if engine.isScanning && engine.tooFast {
                    Label("Más despacio para fotos nítidas", systemImage: "tortoise.fill")
                        .font(.subheadline.weight(.bold))
                        .padding(.horizontal, 16).padding(.vertical, 10)
                        .background(Color(red: 0.95, green: 0.35, blue: 0.25).opacity(0.92), in: Capsule())
                        .foregroundStyle(.white)
                        .transition(.opacity)
                }
                if let msg = engine.statusMessage {
                    Text(msg)
                        .font(.footnote.weight(.semibold))
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .background(.red.opacity(0.85), in: Capsule())
                        .onTapGesture { engine.statusMessage = nil }
                }
                if let t = toast {
                    Text(t)
                        .font(.footnote.weight(.semibold))
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .background(.ultraThinMaterial, in: Capsule())
                        .transition(.opacity)
                }
                bottomBar
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }
        .sheet(isPresented: $showSettings) {
            SettingsView(engine: engine)
                .presentationDetents([.medium, .large])
        }
        .sheet(isPresented: $showScans) {
            ScansView(link: engine.link, onOpen: { m in
                // se cierra la lista y, ya cerrada, se abre el modelo de la PC en Revisar 3D
                showScans = false
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                    review = ReviewRequest(model: m)
                }
            }, onStep: { dir, detail in
                // se cierra la lista y, ya cerrada, empieza a armarse el STEP en el iPhone
                showScans = false
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                    engine.startModel(framesDir: dir, detail: detail)
                }
            })
        }
        .fullScreenCover(item: $review) { r in
            ReviewView(engine: engine, initial: r.model)
        }
        .confirmationDialog("¿Borrar el escaneo actual?", isPresented: $confirmReset, titleVisibility: .visible) {
            Button("Borrar y empezar de nuevo", role: .destructive) { engine.reset() }
            Button("Cancelar", role: .cancel) {}
        } message: {
            Text("Los puntos que no hayas guardado se perderán.")
        }
    }

    // MARK: Mira central con distancia

    private var reticle: some View {
        let d = engine.centerDistance
        let color: Color
        let hint: String
        if let d {
            if d < 0.25 { color = .red; hint = "muy cerca · aléjate" }
            else if d <= 1.5 { color = .green; hint = "precisión alta" }
            else if d <= 3.0 { color = accent; hint = "precisión media" }
            else { color = .red; hint = "muy lejos" }
        } else {
            color = .white.opacity(0.6); hint = "sin lectura"
        }
        return VStack(spacing: 6) {
            ZStack {
                Circle().stroke(color, lineWidth: 2).frame(width: 34, height: 34)
                Circle().fill(color).frame(width: 4, height: 4)
            }
            VStack(spacing: 0) {
                Text(d.map { String(format: "%.2f m", $0) } ?? "–")
                    .font(.system(size: 15, weight: .bold, design: .monospaced))
                Text(hint).font(.caption2)
            }
            .padding(.horizontal, 10).padding(.vertical, 4)
            .background(.black.opacity(0.45), in: Capsule())
            .foregroundStyle(color)
        }
        .allowsHitTesting(false)
    }

    // MARK: Barra superior

    private var topBar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                Circle()
                    .fill(engine.trackingOK ? Color.green : Color.orange)
                    .frame(width: 8, height: 8)
                Text(engine.trackingText)
                    .font(.footnote.weight(.medium))
                    .lineLimit(1)
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(.ultraThinMaterial, in: Capsule())

            Spacer()

            Button {
                engine.colorMode = engine.colorMode == .coverage ? .real : .coverage
            } label: {
                Image(systemName: engine.colorMode == .coverage ? "checkmark.seal.fill" : "paintpalette.fill")
                    .frame(width: 40, height: 40)
                    .background(.ultraThinMaterial, in: Circle())
            }
            .accessibilityLabel(engine.colorMode == .coverage ? "Ver color real" : "Ver cobertura")

            Button {
                engine.liveBackground = engine.liveBackground.next
            } label: {
                Image(systemName: engine.liveBackground.symbol)
                    .frame(width: 40, height: 40)
                    .background(.ultraThinMaterial, in: Circle())
            }
            .accessibilityLabel("Fondo de la cámara: \(engine.liveBackground.title)")

            Button {
                engine.showCloud.toggle()
            } label: {
                Image(systemName: engine.showCloud ? "circle.grid.3x3.fill" : "circle.grid.3x3")
                    .frame(width: 40, height: 40)
                    .background(.ultraThinMaterial, in: Circle())
            }
            .accessibilityLabel(engine.showCloud ? "Ocultar nube" : "Mostrar nube")

            Button {
                showSettings = true
            } label: {
                Image(systemName: "desktopcomputer")
                    .frame(width: 40, height: 40)
                    .background(.ultraThinMaterial, in: Circle())
            }
            .accessibilityLabel("Conexión con la PC")
        }
        .foregroundStyle(.white)
    }

    // MARK: Barra inferior

    private var bottomBar: some View {
        VStack(spacing: 14) {
            if !engine.isScanning {
                ProcessModePicker(engine: engine, locked: modeLocked)
            } else {
                // el modo se elige antes de empezar y queda fijo mientras escaneas: aquí se ve cuál es
                Label(phoneMode ? "Se procesa en el iPhone" : "Se procesa en la PC",
                      systemImage: phoneMode ? "iphone" : "desktopcomputer")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }

            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(formatCount(pcMode ? engine.link.pcFrames : engine.pointCount))
                    .font(.system(size: 34, weight: .bold, design: .monospaced))
                Text(pcMode ? "cuadros en la PC" : "puntos")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Spacer()
                VStack(alignment: .trailing, spacing: 2) {
                    Text(pcMode ? "solo captura · el 3D lo hace la PC"
                         : (phoneMode ? "el STEP se arma en el iPhone" : "2 mm de cerca · 5 mm de lejos"))
                    Text("\(engine.keyframeCount) fotos")
                }
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
            }

            HStack(spacing: 18) {
                circleButton("trash", label: "Borrar") { confirmReset = true }
                    .disabled(engine.isScanning)

                Button {
                    engine.toggleScanning()
                } label: {
                    ZStack {
                        Circle().stroke(.white, lineWidth: 4).frame(width: 78, height: 78)
                        if engine.isScanning {
                            RoundedRectangle(cornerRadius: 6).fill(accent).frame(width: 30, height: 30)
                        } else {
                            Circle().fill(accent).frame(width: 62, height: 62)
                        }
                    }
                }
                .disabled(!engine.lidarAvailable)
                .accessibilityLabel(engine.isScanning ? "Pausar escaneo" : "Iniciar escaneo")

                circleButton(saving ? "hourglass" : "square.and.arrow.down", label: "Guardar") {
                    save()
                }
                // en "solo captura" no hay nube fina que guardar en el iPhone: el modelo queda en la PC
                .disabled(engine.isScanning || saving || engine.pointCount == 0 || engine.pcCapture)
            }
            .frame(maxWidth: .infinity)

            if phoneMode {
                PhoneFinishButton(engine: engine)
            } else if engine.streamToPC {
                PCFinishButton(engine: engine, link: engine.link)
            }

            HStack(spacing: 24) {
                Button {
                    review = ReviewRequest(model: nil)
                } label: {
                    Label("Revisar 3D", systemImage: "rotate.3d")
                        .font(.footnote.weight(.semibold))
                }

                Button {
                    showScans = true
                } label: {
                    Label("Mis escaneos", systemImage: "folder")
                        .font(.footnote.weight(.semibold))
                }
            }
        }
        .padding(16)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 22))
        .foregroundStyle(.white)
    }

    private func circleButton(_ icon: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.title3)
                    .frame(width: 52, height: 52)
                    .background(Color.white.opacity(0.12), in: Circle())
                Text(label).font(.caption2)
            }
        }
    }

    private func save() {
        saving = true
        engine.exportPLY { result in
            var message = ""
            switch result {
            case .success(let url):
                message = "Nube guardada: \(url.lastPathComponent)"
            case .failure(let error):
                engine.statusMessage = error.localizedDescription
            }
            engine.finishRGBD { rgbd in
                saving = false
                switch rgbd {
                case .success(let parts):
                    if !parts.isEmpty {
                        message += message.isEmpty ? "" : " · "
                        message += parts.count == 1 ? "Paquete RGB-D listo" : "Paquete RGB-D en \(parts.count) partes"
                    }
                case .failure(let error):
                    engine.statusMessage = "RGB-D: \(error.localizedDescription)"
                }
                if !message.isEmpty { showToast(message) }
            }
        }
    }

    private func showToast(_ text: String) {
        withAnimation { toast = text }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
            withAnimation { toast = nil }
        }
    }

    private func formatCount(_ n: Int) -> String {
        if n >= 1_000_000 { return String(format: "%.2f M", Double(n) / 1_000_000) }
        if n >= 1_000 { return String(format: "%.0f k", Double(n) / 1_000) }
        return "\(n)"
    }
}

// MARK: - Vista AR

struct ARContainer: UIViewRepresentable {
    let engine: ScanEngine
    func makeUIView(context: Context) -> ARSCNView { engine.makeView() }
    func updateUIView(_ uiView: ARSCNView, context: Context) {}
}

// MARK: - Ajustes

struct SettingsView: View {
    @ObservedObject var engine: ScanEngine
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                LiveViewSection(engine: engine)
                PCSettingsSection(engine: engine, link: engine.link)
                Section {
                    Text("La app ya viene con la mejor configuración: lecturas de alta confianza a menos de 3.5 m, 2 lecturas por punto, fotos nítidas con color fijo, sin personas, borra el ruido y se pausa si no te mueves. La calidad final la hace la PC.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Conexión con la PC")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Listo") { dismiss() }
                }
            }
        }
    }
}

// MARK: - Escaneos guardados

struct ScansView: View {
    @ObservedObject var link: PCLink
    /// Abrir en Revisar 3D un modelo terminado de la PC.
    var onOpen: (PCLink.PCModel) -> Void = { _ in }
    /// Armar un modelo STEP en el iPhone con las vistas de una carpeta RGBD_….
    var onStep: (URL, StepDetail) -> Void = { _, _ in }
    @State private var scans: [URL] = []
    @State private var sizes: [String: String] = [:]
    @State private var totalBytes = 0
    @State private var pcScans: [PCLink.PCScan] = []
    @State private var pcLoaded = false
    @State private var toDelete: URL?
    @State private var confirmAll = false
    @State private var error: String?
    @State private var viewing: ViewerItem?
    @Environment(\.dismiss) private var dismiss
    private let refresh = Timer.publish(every: 4, on: .main, in: .common).autoconnect()

    /// Modelo que se abre en el visor 3D de la app.
    private struct ViewerItem: Identifiable {
        let id = UUID()
        let url: URL
    }

    /// El STL que se puede ver en 3D: el propio archivo, o el que acompaña a un STEP (mismo nombre).
    private func stlToView(_ url: URL) -> URL? {
        switch url.pathExtension.lowercased() {
        case "stl":
            return url
        case "step":
            let stl = url.deletingPathExtension().appendingPathExtension("stl")
            return FileManager.default.fileExists(atPath: stl.path) ? stl : nil
        default:
            return nil
        }
    }

    init(link: PCLink, onOpen: @escaping (PCLink.PCModel) -> Void = { _ in },
         onStep: @escaping (URL, StepDetail) -> Void = { _, _ in }) {
        _link = ObservedObject(wrappedValue: link)
        self.onOpen = onOpen
        self.onStep = onStep
    }

    /// Vuelve a leer la lista y los tamaños (las carpetas de vistas se miden una sola vez, no en cada redibujado).
    private func reload() {
        let list = ScanStore.list()
        var map: [String: String] = [:]
        var total = 0
        for u in list {
            let b = ScanStore.bytes(u)
            total += b
            map[u.path] = ByteCountFormatter.string(fromByteCount: Int64(b), countStyle: .file)
        }
        scans = list
        sizes = map
        totalBytes = total
    }

    private func scanRow(_ url: URL) -> some View {
        let isFolder = ScanStore.isFramesFolder(url)
        let size = sizes[url.path] ?? ""
        return HStack(spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text(url.deletingPathExtension().lastPathComponent)
                    .font(.subheadline.weight(.medium))
                Text(isFolder ? "Vistas para crear un modelo (STEP y STL) · \(size)"
                              : "\(url.pathExtension.uppercased()) · \(size)")
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if isFolder {
                Menu {
                    ForEach(StepDetail.allCases) { d in
                        Button(d.menuTitle) { onStep(url, d) }
                    }
                } label: {
                    Image(systemName: "cube.fill")
                        .frame(width: 36, height: 36)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Crear modelo STEP y STL")
            } else {
                if let stl = stlToView(url) {
                    Button {
                        viewing = ViewerItem(url: stl)
                    } label: {
                        Image(systemName: "view.3d")
                            .frame(width: 36, height: 36)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Ver en 3D")
                }
                if url.pathExtension.lowercased() == "step" {
                    Button {
                        if !OpenInApp.shared.open(url) {
                            error = "No hay una app que abra archivos STEP. Instala eDrawings o usa Compartir."
                        }
                    } label: {
                        Image(systemName: "cube.transparent")
                            .frame(width: 36, height: 36)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Abrir en eDrawings")
                }
                ShareLink(item: url) {
                    Image(systemName: "square.and.arrow.up")
                        .frame(width: 36, height: 36)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Compartir")
            }
            Button(role: .destructive) {
                toDelete = url
            } label: {
                Image(systemName: "trash")
                    .frame(width: 36, height: 36)
                    .foregroundStyle(.red)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Borrar")
        }
    }

    private var pcConnected: Bool {
        if case .connected = link.state { return true }
        return false
    }

    private func loadPC() {
        link.fetchScans { list in
            pcScans = list
            pcLoaded = true
        }
    }

    @ViewBuilder
    private func pcThumb(_ s: PCLink.PCScan) -> some View {
        if s.miniatura, let url = link.thumbnailURL(s.carpeta, version: s.version) {
            AsyncImage(url: url) { img in
                img.resizable().scaledToFill()
            } placeholder: {
                Color.gray.opacity(0.2)
            }
            .frame(width: 56, height: 56)
            .clipShape(RoundedRectangle(cornerRadius: 10))
        } else {
            Image(systemName: s.icon)
                .font(.title3)
                .foregroundStyle(.secondary)
                .frame(width: 56, height: 56)
                .background(Color.gray.opacity(0.15), in: RoundedRectangle(cornerRadius: 10))
        }
    }

    private func pcRow(_ s: PCLink.PCScan) -> some View {
        Button {
            if let m = s.model { onOpen(m) }
        } label: {
            HStack(spacing: 12) {
                pcThumb(s)
                VStack(alignment: .leading, spacing: 3) {
                    Text(s.nombre)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(Color.primary)
                    Text(s.detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    if s.estado == "procesando" {
                        ProgressView(value: min(1, max(0, s.progreso ?? 0)))
                    }
                }
                Spacer()
                if s.abrible {
                    Image(systemName: "chevron.right")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .disabled(!s.abrible)
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if !pcConnected {
                        Label("Conéctate a la PC para ver sus modelos.", systemImage: "desktopcomputer")
                            .foregroundStyle(.secondary)
                    } else if pcScans.isEmpty {
                        Text(pcLoaded ? "La PC todavía no tiene escaneos." : "Consultando la PC…")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(pcScans) { s in
                            pcRow(s)
                        }
                    }
                } header: {
                    Text("En la PC")
                } footer: {
                    Text("Los modelos se crean y se guardan en la PC. Toca uno listo para abrirlo en Revisar 3D; hay que estar conectado a la PC.")
                }

                if scans.isEmpty {
                    Text("No hay escaneos guardados en el iPhone.")
                        .foregroundStyle(.secondary)
                } else {
                    Section {
                        ForEach(scans, id: \.self) { url in
                            scanRow(url)
                        }
                        .onDelete { idx in
                            for i in idx { remove(scans[i]) }
                        }
                    } footer: {
                        Text("Ocupan \(totalText) en el iPhone. Si ya los procesaste en la PC, puedes borrarlos aquí; en la PC se conservan.")
                    }
                }
                if let error {
                    Text(error).font(.footnote).foregroundStyle(.red)
                }
            }
            .navigationTitle("Mis escaneos")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if !scans.isEmpty {
                        Button("Borrar todos", role: .destructive) { confirmAll = true }
                            .tint(.red)
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Cerrar") { dismiss() }
                }
            }
            .sheet(item: $viewing) { item in
                StlViewerSheet(url: item.url)
            }
            .confirmationDialog("¿Borrar este escaneo del iPhone?",
                                isPresented: Binding(get: { toDelete != nil }, set: { if !$0 { toDelete = nil } }),
                                titleVisibility: .visible) {
                Button("Borrar", role: .destructive) {
                    if let u = toDelete { remove(u) }
                    toDelete = nil
                }
                Button("Cancelar", role: .cancel) { toDelete = nil }
            } message: {
                Text(toDelete?.lastPathComponent ?? "")
            }
            .confirmationDialog("¿Borrar todos los escaneos del iPhone?", isPresented: $confirmAll,
                                titleVisibility: .visible) {
                Button("Borrar \(scans.count) escaneos", role: .destructive) {
                    for u in scans { remove(u, reload: false) }
                    reload()
                }
                Button("Cancelar", role: .cancel) {}
            } message: {
                Text("Los que ya están en la PC se conservan allá.")
            }
            .onAppear {
                reload()
                loadPC()
            }
            .onReceive(refresh) { _ in
                if pcConnected { loadPC() }
            }
        }
    }

    private var totalText: String {
        return ByteCountFormatter.string(fromByteCount: Int64(totalBytes), countStyle: .file)
    }

    private func remove(_ url: URL, reload: Bool = true) {
        do {
            try FileManager.default.removeItem(at: url)
            error = nil
        } catch {
            self.error = "No se pudo borrar \(url.lastPathComponent): \(error.localizedDescription)"
        }
        if reload { self.reload() }
    }
}


// MARK: - Leyenda de calidad

struct QualityLegend: View {
    var body: some View {
        HStack(spacing: 10) {
            item(ScanEngine.qualityExcellent, "Excelente")
            item(ScanEngine.qualityGood, "Bien")
            item(ScanEngine.qualityFair, "Acércate")
            item(ScanEngine.qualityPoor, "Falta")
        }
        .font(.caption2.weight(.semibold))
        .padding(.horizontal, 12).padding(.vertical, 6)
        .background(.ultraThinMaterial, in: Capsule())
        .foregroundStyle(.white)
        .accessibilityElement(children: .combine)
    }

    private func item(_ c: SIMD3<Float>, _ t: String) -> some View {
        HStack(spacing: 5) {
            Circle().fill(Color(red: Double(c.x), green: Double(c.y), blue: Double(c.z))).frame(width: 9, height: 9)
            Text(t)
        }
    }
}

// MARK: - PC (red local)

struct PCStatusPill: View {
    @ObservedObject var link: PCLink
    let triangles: Int

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
            VStack(alignment: .leading, spacing: 1) {
                Text(link.state.text).font(.footnote.weight(.semibold)).lineLimit(1)
                if case .connected = link.state {
                    Text(detail).font(.caption2.monospaced()).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
        .foregroundStyle(.white)
    }

    private var icon: String {
        if link.pcDiskFull { return "externaldrive.badge.exclamationmark" }
        switch link.state {
        case .connected: return "desktopcomputer"
        case .failed: return "exclamationmark.triangle.fill"
        default: return "antenna.radiowaves.left.and.right"
        }
    }

    private var detail: String {
        var parts = ["PC: \(link.pcFrames) cuadros"]
        if link.pcDiskFull {
            parts.append("DISCO LLENO")
        } else if let gb = link.pcFreeGB {
            let h = link.pcFreeHours ?? 0
            parts.append(String(format: "%.0f GB libres", gb) + (h >= 1 ? String(format: " (~%.0f h)", h) : String(format: " (~%.0f min)", h * 60)))
        }
        if link.pcProcessing { parts = [link.pcMessage] }
        return parts.joined(separator: " · ")
    }
}

struct PCFinishButton: View {
    @ObservedObject var engine: ScanEngine
    @ObservedObject var link: PCLink
    @State private var confirm = false

    var body: some View {
        if link.pcProcessing {
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline) {
                    Text("Creando el modelo en la PC").font(.subheadline.weight(.semibold))
                    Spacer()
                    Text(link.pcProgress.map { "\(Int($0 * 100)) %" } ?? "…")
                        .font(.subheadline.monospacedDigit().weight(.bold))
                }
                ProgressView(value: link.pcProgress ?? 0)
                    .tint(Color(red: 0.96, green: 0.66, blue: 0.13))
                HStack {
                    Text(link.pcStage).lineLimit(1)
                    Spacer()
                    Text(remainingText)
                }
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
            }
            .padding(12)
            .background(Color.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 12))
        } else {
            finishButton
        }
    }

    private var remainingText: String {
        guard let r = link.pcRemaining else { return "calculando…" }
        if r < 60 { return "falta menos de 1 min" }
        let m = Int((Double(r) / 60).rounded())
        return m < 60 ? "faltan ~\(m) min" : "faltan ~\(m / 60) h \(m % 60) min"
    }

    private var finishButton: some View {
        Button {
            confirm = true
        } label: {
            Label("Terminar y crear el modelo en la PC", systemImage: "checkmark.circle.fill")
                .font(.subheadline.weight(.semibold))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
                .background(Color.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 12))
        }
        .disabled(!link.isConnected || link.pcFrames == 0)
        .confirmationDialog("¿Terminar el escaneo?", isPresented: $confirm, titleVisibility: .visible) {
            Button("Terminar y crear el modelo") { engine.finishOnPC() }
            Button("Seguir escaneando", role: .cancel) {}
        } message: {
            Text("La PC creará los archivos para Navisworks y SolidWorks y el modelo con fotos. Verás el avance aquí y en la PC.")
        }
    }
}

/// Cómo se ven los puntos sobre la cámara mientras escaneas.
struct LiveViewSection: View {
    @ObservedObject var engine: ScanEngine

    var body: some View {
        Section {
            Picker("Colores", selection: $engine.colorMode) {
                ForEach(ScanEngine.ColorMode.allCases) { m in
                    Text(m == .real ? "Color real" : "Qué falta").tag(m)
                }
            }
            .pickerStyle(.segmented)
            Picker("Puntos", selection: $engine.pointStyle) {
                ForEach(LivePointStyle.allCases) { s in
                    Text(s.title).tag(s)
                }
            }
            .pickerStyle(.segmented)
            Picker("Fondo", selection: $engine.liveBackground) {
                ForEach(ScanEngine.LiveBackground.allCases) { b in
                    Text(b.title).tag(b)
                }
            }
            .pickerStyle(.segmented)
        } header: {
            Text("Vista en vivo")
        } footer: {
            Text("Color real pinta cada punto con el color de la escena. Qué falta usa rojo, amarillo y verde para guiarte (también se cambia con el botón de la paleta, arriba a la derecha). Puntos: Finos y Normales dibujan puntitos de tamaño fijo, como la nube de puntos de la PC (Finos es el más fino); Gruesos pinta una capa continua. Fondo: Atenuado oscurece la imagen de la cámara para que los puntos de color se distingan (con una pared clara de fondo se confunden); Negro la tapa y deja solo la nube; Normal la deja como está. Se cambia también con el botón del sol/luna, arriba.")
        }
    }
}

struct PCSettingsSection: View {
    @ObservedObject var engine: ScanEngine
    @ObservedObject var link: PCLink

    var body: some View {
        Section {
            Text(link.state.text).font(.footnote).foregroundStyle(.secondary)
            TextField("Dirección manual (ej. 192.168.137.1:8765)", text: $link.manualAddress)
                .keyboardType(.numbersAndPunctuation)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("Reconectar") { link.reconnect() }
        } header: {
            Text("Procesar en la PC")
        } footer: {
            Text("Versión de la app: \(PCLink.ownVersion) (build \(PCLink.ownBuild)). ") +
            Text("Abre el programa Levantamiento 3D en tu PC. Funciona con el mismo Wi-Fi, con el hotspot del iPhone (también por cable USB) o con la zona con cobertura inalámbrica de Windows; no necesita internet. Si la app no encuentra la PC sola, escribe la dirección que muestra el programa.")
        }
    }
}


// MARK: - Aviso de versión nueva guardada en la PC

struct AppUpdateBanner: View {
    @ObservedObject var link: PCLink
    @State private var showHelp = false

    var body: some View {
        if link.hasNewerAppOnPC {
            Button {
                showHelp = true
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "arrow.down.app.fill").font(.title3)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Hay una versión nueva en tu PC").font(.footnote.weight(.bold))
                        Text("\(link.pcAppVersion) (build \(link.pcAppBuild)) · tienes la build \(PCLink.ownBuild)")
                            .font(.caption2)
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right").font(.caption)
                }
                .padding(.horizontal, 12).padding(.vertical, 9)
                .background(Color(red: 0.96, green: 0.66, blue: 0.13).opacity(0.95), in: RoundedRectangle(cornerRadius: 14))
                .foregroundStyle(Color(red: 0.1, green: 0.07, blue: 0.02))
            }
            .sheet(isPresented: $showHelp) {
                NavigationStack {
                    List {
                        Section {
                            Text("Apple no permite que una app se actualice sola fuera de la App Store, así que la instalación se hace desde la PC con tu Apple ID. Tus escaneos guardados se conservan.")
                        }
                        Section("Pasos") {
                            Label("Conecta el iPhone a la PC por cable.", systemImage: "cable.connector")
                            Label("En el programa de la PC: Actualizaciones › Instalar en el iPhone. Se abre Sideloadly con la app nueva.", systemImage: "desktopcomputer")
                            Label("Pulsa Start en Sideloadly y espera a que termine.", systemImage: "play.circle")
                        }
                    }
                    .navigationTitle("Actualizar la app")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) { Button("Listo") { showHelp = false } }
                    }
                }
                .presentationDetents([.medium])
            }
        }
    }
}

/// Se perdió la ubicación: como en las apps de escaneo profesionales, se pausa hasta volver a una zona
/// ya escaneada (así no se duplican superficies corridas).
struct RelocalizeCard: View {
    let onContinue: () -> Void
    @State private var showEscape = false

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "iphone.gen3.radiowaves.left.and.right")
                .font(.system(size: 40, weight: .semibold))
            Text("Regresa al área anterior para reanudar")
                .font(.headline)
                .multilineTextAlignment(.center)
            Text("El iPhone perdió su ubicación. Apunta despacio a algo que ya escaneaste; seguirá solo cuando coincida.")
                .font(.footnote)
                .multilineTextAlignment(.center)
                .opacity(0.85)
            if showEscape {
                Button("Seguir desde aquí", action: onContinue)
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 18).padding(.vertical, 10)
                    .background(.white.opacity(0.18), in: Capsule())
            }
        }
        .foregroundStyle(.white)
        .padding(22)
        .frame(maxWidth: 320)
        .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 22))
        .onAppear {
            showEscape = false
            DispatchQueue.main.asyncAfter(deadline: .now() + 15) { showEscape = true }
        }
    }
}
