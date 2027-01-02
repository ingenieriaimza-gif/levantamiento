import SwiftUI
import ARKit
import AVFoundation
import Combine

struct ContentView: View {
    @StateObject private var engine = ScanEngine()
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showSettings = false
    @State private var showScans = false
    @State private var saving = false
    @State private var confirmReset = false
    @State private var claudeRequest: ClaudeRequest?
    @State private var review: ReviewRequest?
    @State private var toast: String?
    @State private var toastTask: Task<Void, Never>?
    @State private var cameraStatus = AVCaptureDevice.authorizationStatus(for: .video)
    @State private var demoViewer = false           // solo en el modo de demostración (capturas automáticas)
    @State private var demoCloud = false            // ídem
    @State private var showHand = false
    @State private var settingsDetent: PresentationDetent = .medium
    /// Panel de abajo extendido o minimizado (minimizado solo queda el botón de escanear, sin fondo).
    @State private var panelExpanded = true

    /// Abrir Revisar 3D: sin modelo (elige solo lo más útil) o con un modelo de la PC elegido en "Mis escaneos".
    struct ReviewRequest: Identifiable {
        let id = UUID()
        let model: PCLink.PCModel?
    }

    /// Abrir «Revisar con Claude» sobre una carpeta de vistas.
    struct ClaudeRequest: Identifiable {
        let id = UUID()
        let directory: URL?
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

    /// Sin permiso para la cámara (negado en Ajustes o por restricciones).
    private var cameraBlocked: Bool {
        engine.cameraDenied || cameraStatus == .denied || cameraStatus == .restricted
    }

    var body: some View {
        ZStack {
            ARContainer(engine: engine)
                .ignoresSafeArea()

            if cameraBlocked {
                CameraAccessView()
            } else {
                if !(engine.isScanning && engine.needRelocalize) {
                    reticle
                }

                PhoneModelHost(modeler: engine.modeler, onClosed: { engine.resumeCameraAfterModel() })

                if !engine.lidarAvailable {
                    NoLidarCard()
                }

                hud
            }
        }
        .tint(Theme.accent)
        .onAppear {
            guard let scene = DemoMode.scene else { return }
            DemoMode.prepare(scene: scene, engine: engine)
            if scene.hasSuffix("-min") { panelExpanded = false }
            if scene == "ajustes-grande" { settingsDetent = .large }
            showSettings = scene == "ajustes" || scene == "ajustes-grande"
            showScans = scene == "escaneos" || scene == "escaneos-vacio"
            if scene.hasPrefix("revision") { claudeRequest = ClaudeRequest(directory: nil) }
            if scene.hasPrefix("revisar") { review = ReviewRequest(model: nil) }
            demoViewer = scene == "visor"
            demoCloud = scene == "visor-nube"
            showHand = scene == "mano"
            if !DemoMode.waitsForCloud {
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 2_500_000_000)
                    DemoMode.markReady()
                }
            }
        }
        // la cámara de ARKit vuelve cuando la otra pantalla ya soltó la suya
        .fullScreenCover(isPresented: $showHand, onDismiss: {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { engine.resumeCameraAfterModel() }
        }) {
            HandCaptureView(link: engine.link, demo: DemoMode.isOn, onClose: { showHand = false })
        }
        .sheet(isPresented: $demoViewer) {
            StlViewerSheet(url: DemoMode.sampleSTL)
        }
        .sheet(isPresented: $demoCloud) {
            if let source = DemoMode.objectCloudSource { CloudSheet(source: source) }
        }
        .onChange(of: scenePhase) { _, phase in
            // al volver de Ajustes (donde se pudo dar permiso a la cámara) se vuelve a revisar y a encender
            guard phase == .active else { return }
            cameraStatus = AVCaptureDevice.authorizationStatus(for: .video)
            if cameraStatus == .authorized && engine.cameraDenied { engine.restartCamera() }
        }
        .sheet(isPresented: $showSettings) {
            SettingsView(engine: engine)
                .presentationDetents([.medium, .large], selection: $settingsDetent)
                .presentationDragIndicator(.visible)
        }
        .sheet(isPresented: $showScans) {
            ScansView(link: engine.link, onOpen: { m in
                // se cierra la lista y, ya cerrada, se abre el modelo de la PC en Revisar 3D
                showScans = false
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 600_000_000)
                    review = ReviewRequest(model: m)
                }
            }, onClaude: { dir in
                showScans = false
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 600_000_000)
                    claudeRequest = ClaudeRequest(directory: dir)
                }
            }, onStep: { dir, detail in
                // se cierra la lista y, ya cerrada, empieza a armarse el STEP en el iPhone
                showScans = false
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: 600_000_000)
                    engine.startModel(framesDir: dir, detail: detail)
                }
            })
            .presentationDragIndicator(.visible)
        }
        .sheet(item: $claudeRequest) { r in
            ClaudeReviewSheet(directory: r.directory)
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
        .onChange(of: engine.isScanning) { _, scanning in
            // al empezar a escanear el panel se minimiza (se ven todos los puntos); al parar vuelve a extenderse
            if DemoMode.keepsPanelOpen { return }
            withAnimation(.snappy(duration: 0.3)) { panelExpanded = !scanning }
        }
        .sensoryFeedback(.impact(flexibility: .soft), trigger: panelExpanded)
        .sensoryFeedback(.impact(weight: .medium), trigger: engine.isScanning)
        .sensoryFeedback(.warning, trigger: engine.tooFast) { _, tooFast in tooFast }
        .sensoryFeedback(.success, trigger: toast) { _, new in new != nil }
        .sensoryFeedback(.selection, trigger: engine.colorMode)
        .sensoryFeedback(.selection, trigger: engine.liveBackground)
        .sensoryFeedback(.selection, trigger: engine.showCloud)
    }

    // MARK: Pantalla de escaneo

    private var hud: some View {
        VStack(spacing: 10) {
            topBar

            VStack(spacing: 8) {
                if engine.streamToPC && !phoneMode {
                    PCStatusPill(link: engine.link, triangles: engine.liveMeshTriangles, onTap: { showSettings = true })
                }
                if engine.streamToPC {
                    AppUpdateBanner(link: engine.link)
                }
                HealthBanner(health: engine.health)
                if let hint = engine.trackingHint, !engine.needRelocalize {
                    HUDNotice(text: hint, symbol: "iphone.gen3.radiowaves.left.and.right", tint: .yellow)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
                if engine.colorMode == .coverage && (engine.isScanning || engine.pointCount > 0) {
                    QualityLegend()
                }
            }

            FocusBar(focus: engine.focus,
                     guide: engine.isScanning ? engine.guide : nil,
                     progress: engine.zoneProgress,
                     voice: $engine.voiceGuide,
                     scanning: engine.isScanning)

            Spacer(minLength: 0)

            // se perdió la ubicación: el aviso va en el espacio libre, sin quedar tapado por el panel de abajo
            if engine.isScanning && engine.needRelocalize {
                RelocalizeCard(onContinue: { engine.resumeHere() })
                    .transition(.opacity.combined(with: .scale(scale: 0.96)))
                Spacer(minLength: 0)
            }

            notices

            if saving {
                FineCloudBanner(builder: engine.fineCloud)
            }

            bottomPanel
                .disabled(saving)          // mientras se guarda no se puede volver a escanear ni borrar
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .animation(.snappy(duration: 0.28), value: engine.isScanning)
        .animation(.snappy(duration: 0.28), value: engine.personInView)
        .animation(.snappy(duration: 0.28), value: engine.holdingStill)
        .animation(.snappy(duration: 0.28), value: engine.tooFast)
        .animation(.snappy(duration: 0.28), value: engine.statusMessage)
        .animation(.snappy(duration: 0.28), value: engine.trackingHint)
        .animation(.snappy(duration: 0.28), value: engine.needRelocalize)
        .animation(.snappy(duration: 0.28), value: toast)
    }

    /// Avisos de lo que pasa en este momento (se van solos cuando deja de pasar).
    @ViewBuilder
    private var notices: some View {
        // como en las apps de Apple: un solo aviso a la vez, el más importante
        VStack(spacing: 8) {
            if let msg = engine.statusMessage {
                HUDNotice(text: msg, symbol: "exclamationmark.triangle.fill", tint: .yellow,
                          onDismiss: { engine.statusMessage = nil })
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            } else if let t = toast {
                HUDNotice(text: t, symbol: "checkmark.circle.fill", tint: .green)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            } else if engine.isScanning && engine.tooFast {
                HUDNotice(text: "Más despacio para fotos nítidas", symbol: "tortoise.fill", tint: .orange)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            } else if engine.isScanning && engine.holdingStill && engine.guide?.kind != .ready {
                HUDNotice(text: "Sin movimiento: en pausa hasta que te muevas", symbol: "pause.circle.fill", tint: .secondary)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            } else if engine.isScanning && engine.personInView {
                HUDNotice(text: "Persona detectada: se ignora", symbol: "person.fill.xmark", tint: .cyan)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
    }

    // MARK: Mira central con distancia

    private var reticle: some View {
        let d = engine.centerDistance
        let color: Color
        let hint: String
        if let d {
            if d < 0.25 { color = .red; hint = "Muy cerca · aléjate" }
            else if d <= 1.5 { color = .green; hint = "Precisión alta" }
            else if d <= 3.0 { color = Theme.accent; hint = "Precisión media" }
            else { color = .red; hint = "Muy lejos" }
        } else {
            color = Color.white.opacity(0.6); hint = "Sin lectura"
        }
        let distance = d.map { String(format: "%.2f m", $0) } ?? "–"
        return VStack(spacing: 8) {
            ZStack {
                Circle().strokeBorder(color, lineWidth: 1.5).frame(width: 34, height: 34)
                Circle().fill(color).frame(width: 4, height: 4)
            }
            VStack(spacing: 1) {
                Text(distance)
                    .font(.system(.subheadline, design: .rounded).weight(.semibold))
                    .monospacedDigit()
                Text(hint).font(.caption2.weight(.medium))
            }
            .padding(.horizontal, 12).padding(.vertical, 5)
            .background(Color.black.opacity(0.45), in: Capsule(style: .continuous))
            .foregroundStyle(color)
        }
        .animation(.easeOut(duration: 0.15), value: color)
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Distancia al centro de la imagen")
        .accessibilityValue(d == nil ? "sin lectura" : "\(distance), \(hint)")
    }

    // MARK: Barra superior

    private var topBar: some View {
        HStack(alignment: .center, spacing: 8) {
            HStack(spacing: 7) {
                Image(systemName: "circle.fill")
                    .font(.system(size: 8))
                    .foregroundStyle(engine.trackingOK ? Color.green : Color.orange)
                    .symbolEffect(.pulse, isActive: !engine.trackingOK && !reduceMotion)
                Text(engine.trackingText)
                    .font(.footnote.weight(.medium))
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
            .padding(.horizontal, 12)
            .frame(height: 36)
            .hudCapsule()
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Seguimiento: \(engine.trackingText)")

            Spacer(minLength: 0)

            HStack(spacing: 0) {
                Button {
                    engine.colorMode = engine.colorMode == .coverage ? .real : .coverage
                } label: {
                    Image(systemName: engine.colorMode == .coverage ? "checkmark.seal.fill" : "paintpalette.fill")
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(engine.colorMode == .coverage ? "Ver color real" : "Ver cobertura")

                Divider().frame(height: 22)

                Button {
                    engine.liveBackground = engine.liveBackground.next
                } label: {
                    Image(systemName: engine.liveBackground.symbol)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Fondo de la cámara: \(engine.liveBackground.title)")

                Divider().frame(height: 22)

                Button {
                    engine.flashOnScan.toggle()
                    showToast(engine.flashOnScan ? "Flash activado: prende mientras escaneas" : "Flash apagado")
                } label: {
                    Image(systemName: engine.flashOnScan ? "bolt.fill" : "bolt.slash.fill")
                        .foregroundStyle(engine.flashOnScan ? Theme.accent : Color.primary)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(engine.flashOnScan ? "Flash al escanear: activado" : "Flash al escanear: apagado")

                Divider().frame(height: 22)

                Button {
                    engine.showCloud.toggle()
                } label: {
                    Image(systemName: engine.showCloud ? "circle.grid.3x3.fill" : "circle.grid.3x3")
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel(engine.showCloud ? "Ocultar nube" : "Mostrar nube")
            }
            .font(.system(size: 17, weight: .semibold))
            .buttonStyle(PressableStyle())
            .foregroundStyle(.primary)
            .hudCapsule()

            Button {
                showSettings = true
            } label: {
                Image(systemName: "gearshape.fill")
            }
            .buttonStyle(HUDIconButtonStyle())
            .foregroundStyle(.primary)
            .accessibilityLabel("Ajustes y conexión con la PC")
        }
    }

    // MARK: Panel inferior

    /// Panel de abajo. Extendido tiene todo (modo, contadores, botones); minimizado no tiene fondo y solo deja el
    /// botón de escanear/detener (y el asa para volver a extenderlo), para ver los puntos sin nada encima.
    private var bottomPanel: some View {
        VStack(spacing: 10) {
            PanelGrabber(expanded: panelExpanded, toggle: togglePanel)

            if panelExpanded {
                VStack(spacing: 14) {
                    modeRow
                    counterRow
                }
                .transition(.opacity)
            }

            controlsRow

            if panelExpanded {
                VStack(spacing: 14) {
                    if phoneMode {
                        PhoneFinishButton(engine: engine, focus: engine.focus)
                    } else if engine.streamToPC {
                        PCFinishButton(engine: engine, link: engine.link)
                    }
                    FrameObjectButton(focus: engine.focus) { frameObject() }
                    if !modeLocked {
                        HandModeButton(link: engine.link) {
                            engine.pauseCameraForHand()
                            showHand = true
                        }
                    }
                    if !engine.isScanning && engine.keyframeCount > 0 {
                        ClaudeReviewButton(focus: engine.focus) {
                            engine.currentFramesDirectory { claudeRequest = ClaudeRequest(directory: $0) }
                        }
                    }
                    shortcutsRow
                }
                .transition(.opacity)
            }
        }
        .padding(.horizontal, panelExpanded ? 16 : 0)
        .padding(.bottom, panelExpanded ? 16 : 0)
        .hudPanel(radius: 28, visible: panelExpanded)
        .foregroundStyle(.primary)
    }

    private func togglePanel() {
        withAnimation(.snappy(duration: 0.3)) { panelExpanded.toggle() }
    }

    /// Botón «Encuadrar objeto» del panel: el siguiente toque en la cámara le pone su caja al objeto. Para poder tocarlo se
    /// necesita ver la cámara, así que el panel se minimiza.
    private func frameObject() {
        engine.toggleFraming()
        if engine.focus.framing {
            withAnimation(.snappy(duration: 0.3)) { panelExpanded = false }
        }
    }

    /// El modo se elige antes de empezar; mientras escaneas queda fijo y el texto de abajo del contador dice cuál es.
    @ViewBuilder
    private var modeRow: some View {
        if !engine.isScanning {
            ProcessModePicker(engine: engine, locked: modeLocked)
        }
    }

    private var counterRow: some View {
        let count = pcMode ? engine.link.pcFrames : engine.pointCount
        let late = pcMode && engine.link.backlogBytes > 4_000_000
        let caption = pcMode ? (late ? "⚠️ La red va lenta y la PC va atrasada: muévete más despacio"
                                     : "Solo captura · el 3D lo hace la PC")
            : (phoneMode ? "El STEP se arma en el iPhone" : "2 mm de cerca · 5 mm de lejos")
        return VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(formatCount(count))
                    .font(.largeTitle.weight(.bold))
                    .monospacedDigit()
                    .contentTransition(.numericText())
                    .animation(.snappy, value: count)
                Text(pcMode ? "cuadros en la PC" : "puntos")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 8)
                Label("\(engine.keyframeCount)", systemImage: "camera.fill")
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("\(engine.keyframeCount) fotos")
            }
            Text(caption)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private var controlsRow: some View {
        // Borrar y Guardar solo con el panel extendido y sin escanear (si no, ni se ven ni responden al toque)
        let flanks = panelExpanded && !engine.isScanning
        // minimizado, en lugar de Borrar queda el botón de encuadrar un objeto (flotante)
        let objectFlank = !panelExpanded
        return HStack(alignment: .center) {
            ZStack {
                HUDRoundAction(title: "Borrar", symbol: "trash") { confirmReset = true }
                    .disabled(engine.isScanning)
                    .opacity(flanks ? 1 : 0)
                    .allowsHitTesting(flanks)
                    .accessibilityHidden(!flanks)
                ObjectFlankButton(focus: engine.focus) { engine.toggleFraming() }
                    .opacity(objectFlank ? 1 : 0)
                    .allowsHitTesting(objectFlank)
                    .accessibilityHidden(!objectFlank)
            }
            .frame(maxWidth: .infinity)

            RecordButton(recording: engine.isScanning) { engine.toggleScanning() }
                .disabled(!engine.lidarAvailable)

            // en "solo captura" no hay nube fina que guardar en el iPhone: el modelo queda en la PC
            HUDRoundAction(title: saving ? "Guardando" : "Guardar",
                           symbol: saving ? "hourglass" : "square.and.arrow.down") { save() }
                .disabled(engine.isScanning || saving || engine.pointCount == 0 || engine.pcCapture)
                .opacity(flanks ? 1 : 0)
                .allowsHitTesting(flanks)
                .accessibilityHidden(!flanks)
                .frame(maxWidth: .infinity)
        }
    }

    private var shortcutsRow: some View {
        HStack(spacing: 10) {
            Button {
                review = ReviewRequest(model: nil)
            } label: {
                Label("Revisar 3D", systemImage: "rotate.3d")
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .frame(maxWidth: .infinity)
            }
            Button {
                showScans = true
            } label: {
                Label("Mis escaneos", systemImage: "folder.fill")
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .frame(maxWidth: .infinity)
            }
        }
        .font(.subheadline.weight(.semibold))
        .buttonStyle(.bordered)
        .buttonBorderShape(.capsule)
        .controlSize(.regular)
        .tint(.white)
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
            // con un objeto encuadrado se arma a detalle antes de empaquetar (al empaquetar se borra la carpeta de fotos)
            engine.objectMaterial { material in
                guard let material else {
                    packagePhotos(message)
                    return
                }
                engine.fineCloud.build(material) { url in
                    if url != nil {
                        message = "Nube y objeto a detalle guardados"
                    } else if case .failed(let why) = engine.fineCloud.phase {
                        engine.statusMessage = "Objeto a detalle: \(why)"
                    }
                    packagePhotos(message)
                }
            }
        }
    }

    /// Último paso de «Guardar»: las fotos del escaneo en partes .zip para compartir.
    private func packagePhotos(_ saved: String) {
        engine.finishRGBD { rgbd in
            var message = saved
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

    private func showToast(_ text: String) {
        toastTask?.cancel()
        withAnimation(.snappy) { toast = text }
        toastTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            if !Task.isCancelled { withAnimation(.snappy) { toast = nil } }
        }
    }

    private func formatCount(_ n: Int) -> String {
        let v = max(0, n)
        if v >= 1_000_000 { return String(format: "%.2f M", Double(v) / 1_000_000) }
        if v >= 100_000 { return String(format: "%.0f mil", Double(v) / 1_000) }
        if v >= 10_000 { return String(format: "%.1f mil", Double(v) / 1_000) }
        return v.formatted()
    }
}

// MARK: - Vista AR

struct ARContainer: UIViewRepresentable {
    let engine: ScanEngine

    func makeUIView(context: Context) -> UIView {
        // (en el modo de demostración de las capturas automáticas no hay cámara: se dibuja un fondo de ejemplo)
        if DemoMode.isOn { return demoBackdrop(engine: engine) }
        return engine.makeView()
    }

    func updateUIView(_ uiView: UIView, context: Context) {}
}

// MARK: - Sin permiso de cámara / sin LiDAR

/// La app necesita la cámara: se explica y se lleva a Ajustes (como hacen las apps de Apple).
struct CameraAccessView: View {
    var body: some View {
        ContentUnavailableView {
            Label("Se necesita la cámara", systemImage: "camera.fill")
        } description: {
            Text("Levanta usa la cámara y el LiDAR para escanear. Actívala en Ajustes › Levanta › Cámara.")
        } actions: {
            Button("Abrir Ajustes") {
                if let url = URL(string: UIApplication.openSettingsURLString) {
                    UIApplication.shared.open(url)
                }
            }
            .buttonStyle(HUDProminentButtonStyle(fill: false))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black.ignoresSafeArea())
    }
}

/// Este iPhone no tiene LiDAR: no se puede escanear, pero sí ver lo ya guardado.
struct NoLidarCard: View {
    var body: some View {
        ContentUnavailableView("Este iPhone no tiene LiDAR",
                               systemImage: "iphone.slash",
                               description: Text("Para escanear hace falta un iPhone Pro (12 Pro o posterior). Aun así puedes ver tus escaneos y modelos."))
            .padding(20)
            .hudPanel(radius: 28)
            .padding(.horizontal, 24)
            .allowsHitTesting(false)
    }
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
                ClaudeSettingsSection()
                DiagnosticsSection(engine: engine, link: engine.link)
                Section {
                    LabeledContent("Versión", value: "\(PCLink.ownVersion) (\(PCLink.ownBuild))")
                } header: {
                    Text("Acerca de")
                } footer: {
                    Text("La app ya viene con la mejor configuración: lecturas de alta confianza a menos de 3.5 m, 2 lecturas por punto, fotos nítidas con color fijo, sin personas, borra el ruido y se pausa si no te mueves. La calidad final la hace la PC.")
                }
            }
            .navigationTitle("Ajustes")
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
    /// Revisar con Claude las vistas de una carpeta RGBD_….
    var onClaude: (URL) -> Void = { _ in }
    @State private var scans: [URL] = []
    @State private var infos: [String: ScanInfo] = [:]
    @State private var totalBytes = 0
    @State private var pcScans: [PCLink.PCScan] = []
    @State private var pcLoaded = false
    @State private var toDelete: URL?
    @State private var confirmAll = false
    @State private var error: String?
    @State private var viewing: ViewerItem?
    @State private var infoTask: Task<Void, Never>?
    @Environment(\.dismiss) private var dismiss
    private let refresh = Timer.publish(every: 4, on: .main, in: .common).autoconnect()

    /// Modelo o nube que se abre en el visor 3D de la app.
    private struct ViewerItem: Identifiable {
        let id = UUID()
        let url: URL
        var cloud: CloudSheet.Source? = nil       // nil: es un STL
    }

    /// Lo que se calcula de cada archivo fuera del hilo principal (medir una carpeta de fotos tarda).
    private struct ScanInfo {
        var size: String
        var date: String
        /// El STL que se puede ver en 3D: el propio archivo, o el que acompaña a un STEP (mismo nombre).
        var stl: URL?
        /// Carpeta de vistas con un objeto encuadrado (zonas.json): permite crear el modelo «Objeto» de máximo detalle.
        var hasBox: Bool = false
        var onlyObject: Bool = false
    }

    private enum Kind {
        case cloud, package, step, stl, frames

        var symbol: String {
            switch self {
            case .cloud: return "circle.grid.3x3.fill"
            case .package: return "doc.zipper"
            case .step: return "cube.fill"
            case .stl: return "view.3d"
            case .frames: return "camera.on.rectangle.fill"
            }
        }

        var color: Color {
            switch self {
            case .cloud: return .teal
            case .package: return .gray
            case .step: return Theme.accent
            case .stl: return .blue
            case .frames: return .indigo
            }
        }

        var title: String {
            switch self {
            case .cloud: return "Nube de puntos"
            case .package: return "Paquete RGB-D"
            case .step: return "STEP"
            case .stl: return "STL"
            case .frames: return "Vistas para crear un modelo"
            }
        }
    }

    private static func kind(of url: URL) -> Kind {
        switch url.pathExtension.lowercased() {
        case "ply": return .cloud
        case "zip": return .package
        case "step": return .step
        case "stl": return .stl
        default: return .frames          // la lista solo trae nubes, paquetes, modelos y carpetas de vistas
        }
    }

    init(link: PCLink, onOpen: @escaping (PCLink.PCModel) -> Void = { _ in },
         onClaude: @escaping (URL) -> Void = { _ in },
         onStep: @escaping (URL, StepDetail) -> Void = { _, _ in }) {
        _link = ObservedObject(wrappedValue: link)
        self.onOpen = onOpen
        self.onStep = onStep
        self.onClaude = onClaude
    }

    /// Vuelve a leer la lista; los tamaños y fechas se calculan aparte para que la pantalla nunca se trabe
    /// (una carpeta con cientos de fotos tarda en medirse).
    private func reload() {
        let list = ScanStore.list()
        scans = list
        infoTask?.cancel()
        infoTask = Task {
            let result = await Task.detached(priority: .utility) { () -> ([String: ScanInfo], Int) in
                var map: [String: ScanInfo] = [:]
                var total = 0
                let relative = RelativeDateTimeFormatter()
                relative.locale = Locale(identifier: "es_MX")
                relative.unitsStyle = .short
                for u in list {
                    if Task.isCancelled { break }
                    let b = ScanStore.bytes(u)
                    total += b
                    let modified = try? u.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
                    var stl: URL?
                    var hasBox = false
                    switch u.pathExtension.lowercased() {
                    case "stl":
                        stl = u
                    case "step":
                        let candidate = u.deletingPathExtension().appendingPathExtension("stl")
                        if FileManager.default.fileExists(atPath: candidate.path) { stl = candidate }
                    case "ply", "zip":
                        break
                    default:
                        hasBox = !ObjectCrop.load(directory: u).isEmpty
                    }
                    map[u.path] = ScanInfo(size: ByteCountFormatter.string(fromByteCount: Int64(b), countStyle: .file),
                                           date: modified.map { relative.localizedString(for: $0, relativeTo: Date()) } ?? "",
                                           stl: stl, hasBox: hasBox,
                                           onlyObject: hasBox && ObjectCrop.onlyObject(directory: u))
                }
                return (map, total)
            }.value
            if !Task.isCancelled {
                infos = result.0
                totalBytes = result.1
            }
        }
    }

    private func subtitle(_ url: URL) -> String {
        let kind = Self.kind(of: url)
        var parts = [kind.title]
        if let extra = ScanName.extra(url) { parts.append(extra) }
        if let info = infos[url.path] {
            parts.append(info.size)
            // si el nombre no trae la fecha (archivos con otro nombre), se muestra cuándo se modificó
            if !info.date.isEmpty, ScanName.title(url) == url.deletingPathExtension().lastPathComponent {
                parts.append(info.date)
            }
        }
        return parts.joined(separator: " · ")
    }

    private func rowLabel(_ url: URL, accessory: AnyView? = nil) -> some View {
        let kind = Self.kind(of: url)
        return HStack(spacing: 12) {
            Image(systemName: kind.symbol)
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 40, height: 40)
                .background(kind.color.gradient, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                // (Color.primary y no .primary: dentro de un botón, .primary es el nivel principal del color de acento)
                Text(ScanName.title(url))
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(Color.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(subtitle(url))
                    .font(.caption)
                    .foregroundStyle(Color.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            if let accessory { accessory }
        }
        .contentShape(Rectangle())
    }

    @ViewBuilder
    private func scanRow(_ url: URL) -> some View {
        let kind = Self.kind(of: url)
        if kind == .frames {
            // carpeta de vistas: al tocarla se elige con cuánto detalle crear el modelo
            Menu {
                if infos[url.path]?.hasBox == true {
                    Button { viewing = ViewerItem(url: url, cloud: .frames(url)) } label: {
                        Label("Ver el objeto a detalle", systemImage: "circle.grid.3x3.fill")
                    }
                }
                Section("Crear el modelo STEP y STL") {
                    ForEach(StepDetail.available(hasBox: infos[url.path]?.hasBox ?? false,
                                                   onlyObject: infos[url.path]?.onlyObject ?? false)) { d in
                        Button(d.menuTitle) { onStep(url, d) }
                    }
                }
                if infos[url.path]?.hasBox == true {
                    Button { onClaude(url) } label: {
                        Label("Revisar con Claude", systemImage: "sparkles")
                    }
                }
                Button(role: .destructive) { toDelete = url } label: {
                    Label("Borrar", systemImage: "trash")
                }
            } label: {
                rowLabel(url, accessory: AnyView(
                    Text(infos[url.path]?.hasBox == true ? "Opciones" : "Crear modelo")
                        .font(.caption.weight(.semibold)).foregroundStyle(Theme.accent)))
            }
            .buttonStyle(.borderless)
            .accessibilityLabel((infos[url.path]?.hasBox == true ? "Opciones de las vistas de " : "Crear modelo con las vistas de ")
                                + ScanName.title(url))
        } else {
            HStack(spacing: 4) {
                primaryButton(url, kind: kind)
                moreMenu(url, kind: kind)
            }
        }
    }

    /// Lo más común al tocar el archivo: verlo en 3D si se puede, o compartirlo.
    @ViewBuilder
    private func primaryButton(_ url: URL, kind: Kind) -> some View {
        if let stl = infos[url.path]?.stl ?? (kind == .stl ? url : nil) {
            Button {
                viewing = ViewerItem(url: stl)
            } label: {
                rowLabel(url, accessory: AnyView(Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)))
            }
            .buttonStyle(.borderless)
            .accessibilityHint("Abre el modelo en 3D")
        } else if kind == .cloud {
            Button {
                viewing = ViewerItem(url: url, cloud: .file(url))
            } label: {
                rowLabel(url, accessory: AnyView(Image(systemName: "chevron.right").font(.caption.weight(.semibold)).foregroundStyle(.tertiary)))
            }
            .buttonStyle(.borderless)
            .accessibilityHint("Abre la nube en 3D")
        } else {
            ShareLink(item: url) {
                rowLabel(url, accessory: AnyView(Image(systemName: "square.and.arrow.up").font(.callout).foregroundStyle(.secondary)))
            }
            .buttonStyle(.borderless)
            .accessibilityHint("Compartir el archivo")
        }
    }

    private func moreMenu(_ url: URL, kind: Kind) -> some View {
        Menu {
            if let stl = infos[url.path]?.stl ?? (kind == .stl ? url : nil) {
                Button { viewing = ViewerItem(url: stl) } label: { Label("Ver en 3D", systemImage: "view.3d") }
            }
            if kind == .cloud {
                Button { viewing = ViewerItem(url: url, cloud: .file(url)) } label: {
                    Label("Ver en 3D", systemImage: "view.3d")
                }
            }
            if kind == .step {
                Button {
                    if !OpenInApp.shared.open(url) {
                        error = "No hay una app que abra archivos STEP. Instala eDrawings o usa Compartir."
                    }
                } label: { Label("Abrir en eDrawings", systemImage: "cube.transparent") }
            }
            ShareLink(item: url) { Label("Compartir", systemImage: "square.and.arrow.up") }
            Button(role: .destructive) { toDelete = url } label: { Label("Borrar", systemImage: "trash") }
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.title3)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityLabel("Más acciones")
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
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        } else {
            Image(systemName: s.icon)
                .font(.title3)
                .foregroundStyle(.secondary)
                .frame(width: 56, height: 56)
                .background(Color.gray.opacity(0.15), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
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
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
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
                        if pcLoaded {
                            Label("La PC todavía no tiene escaneos.", systemImage: "tray")
                                .foregroundStyle(.secondary)
                        } else {
                            HStack(spacing: 10) {
                                ProgressView()
                                Text("Consultando la PC…").foregroundStyle(.secondary)
                            }
                        }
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
                    Section {
                        ContentUnavailableView("Sin escaneos en el iPhone",
                                               systemImage: "tray",
                                               description: Text("Los escaneos y modelos que guardes aquí aparecerán en esta lista."))
                            .listRowBackground(Color.clear)
                    }
                } else {
                    Section {
                        ForEach(scans, id: \.self) { url in
                            scanRow(url)
                                .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                    Button(role: .destructive) { toDelete = url } label: {
                                        Label("Borrar", systemImage: "trash")
                                    }
                                }
                        }
                    } header: {
                        Text("En el iPhone")
                    } footer: {
                        Text("Ocupan \(totalText) en el iPhone. Si ya los procesaste en la PC, puedes borrarlos aquí; en la PC se conservan.")
                    }
                }
                if let error {
                    Section {
                        Label(error, systemImage: "exclamationmark.triangle.fill")
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle("Mis escaneos")
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if !scans.isEmpty {
                        Menu {
                            Button(role: .destructive) { confirmAll = true } label: {
                                Label("Borrar todos…", systemImage: "trash")
                            }
                        } label: {
                            Image(systemName: "ellipsis.circle")
                        }
                        .accessibilityLabel("Más opciones")
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Cerrar") { dismiss() }
                }
            }
            .sheet(item: $viewing, onDismiss: { reload() }) { item in
                if let source = item.cloud {
                    CloudSheet(source: source)
                } else {
                    StlViewerSheet(url: item.url)
                }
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
            .onDisappear { infoTask?.cancel() }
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
        .padding(.horizontal, 12).padding(.vertical, 7)
        .hudCapsule()
        .foregroundStyle(.primary)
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
    var onTap: () -> Void = {}

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 10) {
                Image(systemName: icon)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(iconTint)
                    .frame(width: 22)
                VStack(alignment: .leading, spacing: 1) {
                    Text(link.state.text).font(.footnote.weight(.semibold)).lineLimit(1)
                    if case .connected = link.state {
                        Text(detail).font(.caption2.monospacedDigit()).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 14).padding(.vertical, 9)
            .hudPanel(radius: 18)
            .foregroundStyle(.primary)
            .contentShape(Rectangle())
        }
        .buttonStyle(PressableStyle())
        .accessibilityHint("Abre los ajustes de conexión con la PC")
    }

    private var icon: String {
        if link.pcDiskFull { return "externaldrive.badge.exclamationmark" }
        switch link.state {
        case .connected: return "desktopcomputer"
        case .failed: return "exclamationmark.triangle.fill"
        default: return "antenna.radiowaves.left.and.right"
        }
    }

    private var iconTint: Color {
        if link.pcDiskFull { return .red }
        switch link.state {
        case .connected: return .green
        case .failed: return .orange
        default: return .secondary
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
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .firstTextBaseline) {
                    Text("Creando el modelo en la PC").font(.subheadline.weight(.semibold))
                    Spacer()
                    Text(percentText)
                        .font(.subheadline.monospacedDigit().weight(.bold))
                }
                ProgressView(value: min(1, max(0, link.pcProgress ?? 0)))
                    .tint(Theme.accent)
                HStack {
                    Text(link.pcStage).lineLimit(1)
                    Spacer()
                    Text(remainingText)
                }
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
            }
            .padding(14)
            .background(Color.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        } else {
            finishButton
        }
    }

    private var percentText: String {
        guard let p = link.pcProgress else { return "…" }
        return "\(Int(min(1, max(0, p)) * 100)) %"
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
            Label("Terminar y crear el modelo", systemImage: "checkmark.circle.fill")
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .minimumScaleFactor(0.8)
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(HUDProminentButtonStyle())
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
            .labelsHidden()
        } header: {
            Text("Colores")
        } footer: {
            Text("Color real pinta cada punto con el color de la escena. Qué falta usa rojo, amarillo y verde para guiarte; también se cambia con el botón de la paleta.")
        }

        Section {
            Picker("Puntos", selection: $engine.pointStyle) {
                ForEach(LivePointStyle.allCases) { s in
                    Text(s.title).tag(s)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
        } header: {
            Text("Puntos")
        } footer: {
            Text("Finos y Normales dibujan puntitos de tamaño fijo, como la nube de la PC (Finos es el más fino). Gruesos pinta una capa continua.")
        }

        Section {
            Picker("Fondo", selection: $engine.liveBackground) {
                ForEach(ScanEngine.LiveBackground.allCases) { b in
                    Text(b.title).tag(b)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
        } header: {
            Text("Fondo de la cámara")
        } footer: {
            Text("Atenuado oscurece la imagen para que los puntos de color se distingan; Negro la tapa y deja solo la nube; Normal la deja como está. También se cambia con el botón del sol y la luna.")
        }
    }
}

struct PCSettingsSection: View {
    @ObservedObject var engine: ScanEngine
    @ObservedObject var link: PCLink

    var body: some View {
        Section {
            LabeledContent("Estado") {
                Text(link.state.text)
                    .multilineTextAlignment(.trailing)
                    .foregroundStyle(.secondary)
            }
            TextField("Dirección manual (ej. 192.168.137.1:8765)", text: $link.manualAddress)
                .keyboardType(.numbersAndPunctuation)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("Reconectar") { link.reconnect() }
        } header: {
            Text("Procesar en la PC")
        } footer: {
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
                    Image(systemName: "arrow.down.app.fill")
                        .font(.title3)
                        .foregroundStyle(Theme.accent)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Hay una versión nueva en tu PC").font(.footnote.weight(.semibold))
                        Text("\(link.pcAppVersion) (build \(link.pcAppBuild)) · tienes la build \(PCLink.ownBuild)")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.tertiary)
                }
                .padding(.horizontal, 14).padding(.vertical, 9)
                .hudPanel(radius: 18)
                .foregroundStyle(.primary)
                .contentShape(Rectangle())
            }
            .buttonStyle(PressableStyle())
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
                .presentationDragIndicator(.visible)
            }
        }
    }
}

/// Se perdió la ubicación: como en las apps de escaneo profesionales, se pausa hasta volver a una zona
/// ya escaneada (así no se duplican superficies corridas).
struct RelocalizeCard: View {
    let onContinue: () -> Void
    @State private var showEscape = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "iphone.gen3.radiowaves.left.and.right")
                .font(.system(size: 34, weight: .semibold))
                .foregroundStyle(Theme.accent)
                .symbolEffect(.pulse, isActive: !reduceMotion)
            Text("Regresa al área anterior para reanudar")
                .font(.headline)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            Text("El iPhone perdió su ubicación. Apunta despacio a algo que ya escaneaste; seguirá solo cuando coincida.")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            if showEscape {
                Button("Seguir desde aquí", action: onContinue)
                    .buttonStyle(.bordered)
                    .buttonBorderShape(.capsule)
                    .controlSize(.regular)
                    .tint(.white)
                    .transition(.opacity)
            }
        }
        .padding(18)
        .frame(maxWidth: 340)
        .hudPanel(radius: 28)
        .animation(.snappy, value: showEscape)
        .task {
            showEscape = false
            try? await Task.sleep(nanoseconds: 15_000_000_000)
            if !Task.isCancelled { showEscape = true }
        }
    }
}
