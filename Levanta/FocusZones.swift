import ARKit
import SceneKit
import SwiftUI
import Vision

/// Objetos encuadrados («zonas de detalle»): con el botón Objeto tocas una pieza, la IA del iPhone (Vision, recorte de
/// objetos) la separa del fondo, el LiDAR da su caja en 3D, y dentro de esa caja se guardan puntos cada 2 mm, se toman
/// más fotos y el modelo (en la PC o en el iPhone) se arma solo con lo de adentro y con el máximo detalle.
struct FocusZone: Identifiable, Equatable {
    let id: String
    var name: String
    var center: SIMD3<Float>
    var half: SIMD3<Float>          // medio tamaño de la caja (m), alineada a los ejes del mundo

    func contains(_ p: SIMD3<Float>, margin: Float = 0) -> Bool {
        let d = simd_abs(p - center)
        return d.x <= half.x + margin && d.y <= half.y + margin && d.z <= half.z + margin
    }

    /// Distancia de un punto a la caja (0 si está dentro).
    func distance(to p: SIMD3<Float>) -> Float {
        let d = simd_max(simd_abs(p - center) - half, SIMD3<Float>(repeating: 0))
        return simd_length(d)
    }

    /// La misma caja para recortar el modelo.
    var box: CropBox { CropBox(center: center, half: half) }

    var json: [String: Any] {
        ["id": id, "nombre": name, "centro": [center.x, center.y, center.z], "medio": [half.x, half.y, half.z]]
    }

    /// «14 × 11 × 9 cm» (ancho × fondo × alto).
    var sizeText: String {
        let s = half * 200
        return String(format: "%.0f × %.0f × %.0f cm", s.x, s.z, s.y)
    }
}

final class FocusController: ObservableObject {
    @Published private(set) var zones: [FocusZone] = []
    @Published var message: String?
    @Published private(set) var busy = false
    /// Esperando el toque que encuadra un objeto (botón «Objeto»). Solo mientras es true un toque en la cámara crea una caja.
    @Published private(set) var framing = false
    /// La caja que se ajusta con el pellizco y los botones − / +.
    @Published private(set) var selectedID: String?
    /// «Solo objeto»: en la cámara se ve únicamente lo que está dentro de las cajas (el objeto se arma limpio, sin el fondo).
    @Published var onlyObject: Bool = (UserDefaults.standard.object(forKey: "soloObjeto") as? Bool) ?? true {
        didSet {
            UserDefaults.standard.set(onlyObject, forKey: "soloObjeto")
            onChange?(zones)          // la PC y el escaneo guardado deben saberlo
        }
    }

    /// Se llama al cambiar la lista (para mandarla a la PC y guardarla con el escaneo).
    var onChange: (([FocusZone]) -> Void)?
    /// Copia para la cola de escaneo (se lee en cada cuadro).
    private(set) var snapshot: [FocusZone] = []
    private let lock = NSLock()

    let root = SCNNode()
    private var counter = 0
    private let color = UIColor(red: 0.96, green: 0.66, blue: 0.13, alpha: 1)
    private static let minHalf: Float = 0.02       // una caja no baja de 4 cm por lado
    private static let maxHalf: Float = 1.2        // ni pasa de 2.4 m

    func current() -> [FocusZone] {
        lock.lock(); defer { lock.unlock() }
        return snapshot
    }

    /// Las cajas listas para recortar (solo si «Solo objeto» está activo).
    func onlyBoxes() -> [CropBox] {
        onlyObject ? current().map { $0.box } : []
    }

    /// `notify`: avisar del cambio (manda la lista a la PC y la guarda). Mientras se pellizca no se avisa en cada cuadro.
    private func publish(_ z: [FocusZone], notify: Bool = true) {
        lock.lock(); snapshot = z; lock.unlock()
        zones = z
        if let id = selectedID, !z.contains(where: { $0.id == id }) { selectedID = z.last?.id }
        redraw()
        if notify { onChange?(z) }
    }

    func remove(_ id: String) {
        publish(zones.filter { $0.id != id })
        if zones.isEmpty { selectedID = nil; framing = false }
    }

    func clear() {
        counter = 0
        selectedID = nil
        framing = false
        publish([])
    }

    /// Un aviso corto que se quita solo.
    func flash(_ text: String, seconds: Double = 6) {
        message = text
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
            guard let self, self.message == text, !self.busy else { return }
            self.message = nil
        }
    }

    // MARK: Demostración (capturas de pantalla en el simulador)

    /// Deja las cajas dadas como si ya se hubieran encuadrado (solo lo usa el modo de demostración).
    func demoSet(_ list: [FocusZone]) {
        counter = list.count
        selectedID = list.last?.id
        framing = false
        publish(list, notify: false)
        message = nil
    }

    /// El estado «esperando el toque que encuadra el objeto» (solo lo usa el modo de demostración).
    func demoFraming() {
        framing = true
        message = "Toca el objeto en la pantalla para encuadrarlo"
    }

    // MARK: Encuadrar

    /// Botón «Objeto»: el siguiente toque en la cámara encuadra la pieza que toques.
    func startFraming() {
        guard !busy else { return }
        framing = true
        message = "Toca el objeto en la pantalla para encuadrarlo"
    }

    func cancelFraming() {
        framing = false
        if !busy { message = nil }
    }

    func toggleFraming() {
        if framing { cancelFraming() } else { startFraming() }
    }

    /// Elige la caja que se ajusta (al tocar su ficha).
    func choose(_ id: String) {
        guard zones.contains(where: { $0.id == id }), selectedID != id else { return }
        selectedID = id
        redraw()
    }

    /// Cambia el tamaño de la caja elegida (botones − / +): `factor` > 1 la agranda.
    func scaleSelected(by factor: Float) {
        guard let id = selectedID ?? zones.last?.id, let k = zones.firstIndex(where: { $0.id == id }) else { return }
        var list = zones
        list[k].half = Self.clamp(list[k].half * factor)
        selectedID = id
        publish(list)
        flash("\(list[k].name): \(list[k].sizeText)", seconds: 3)
    }

    private var pinchBase: (id: String, half: SIMD3<Float>)?

    /// Pellizco sobre la cámara: se ve el cambio al momento y se avisa al terminar.
    func pinchBegan() {
        guard let id = selectedID ?? zones.last?.id, let z = zones.first(where: { $0.id == id }) else { return }
        pinchBase = (id, z.half)
        selectedID = id
    }

    func pinchChanged(scale: CGFloat) {
        guard let base = pinchBase, let k = zones.firstIndex(where: { $0.id == base.id }),
              scale.isFinite, scale > 0 else { return }
        var list = zones
        list[k].half = Self.clamp(base.half * Float(scale))
        publish(list, notify: false)
        message = "\(list[k].name): \(list[k].sizeText)"
    }

    func pinchEnded() {
        guard let base = pinchBase else { return }
        pinchBase = nil
        publish(zones)                      // ahora sí se manda a la PC y se guarda
        if let z = zones.first(where: { $0.id == base.id }) { flash("\(z.name): \(z.sizeText)", seconds: 3) }
    }

    private static func clamp(_ h: SIMD3<Float>) -> SIMD3<Float> {
        simd_clamp(h, SIMD3<Float>(repeating: minHalf), SIMD3<Float>(repeating: maxHalf))
    }

    // MARK: Seleccionar

    /// Toque en la pantalla: identifica el objeto bajo el dedo y crea su caja.
    func select(at tap: CGPoint, viewSize: CGSize, frame: ARFrame, orientation: UIInterfaceOrientation) {
        guard !busy else { return }
        guard let depth = frame.sceneDepth ?? frame.smoothedSceneDepth else {
            message = "Espera a que el LiDAR vea el objeto"
            return
        }
        framing = false
        busy = true
        message = "Identificando el objeto…"
        // punto tocado en coordenadas normalizadas de la imagen del sensor (0–1, arriba a la izquierda)
        let toImage = frame.displayTransform(for: orientation, viewportSize: viewSize).inverted()
        let norm = CGPoint(x: tap.x / viewSize.width, y: tap.y / viewSize.height).applying(toImage)
        let image = frame.capturedImage
        let K = frame.camera.intrinsics
        let T = frame.camera.transform
        let imgW = Float(CVPixelBufferGetWidth(image)), imgH = Float(CVPixelBufferGetHeight(image))
        let depthMap = depth.depthMap
        let confMap = depth.confidenceMap

        DispatchQueue.global(qos: .userInitiated).async {
            let zone = Self.segment(image: image, tap: norm, depthMap: depthMap, confMap: confMap,
                                    K: K, T: T, imgW: imgW, imgH: imgH)
            DispatchQueue.main.async {
                self.busy = false
                guard var z = zone.zone else {
                    self.framing = true             // se queda esperando otro toque
                    self.message = "No se encontró un objeto ahí; toca más cerca de él"
                    return
                }
                if let k = self.zones.firstIndex(where: { $0.contains(z.center) }) {
                    // tocar otra vez el mismo objeto: su caja se rehace (con el mismo nombre)
                    z.name = self.zones[k].name
                    var list = self.zones
                    list[k] = z
                    self.selectedID = z.id
                    self.publish(list)
                } else {
                    self.counter += 1
                    z.name = "Objeto \(self.counter)"
                    self.selectedID = z.id
                    self.publish(self.zones + [z])
                }
                self.flash(String(format: "%@ encuadrado (%@)%@. Pellizca para ajustar la caja; acércate a 30–60 cm y rodéalo.",
                                  z.name, z.sizeText, zone.byAI ? "" : " · caja alrededor del punto"))
                UINotificationFeedbackGenerator().notificationOccurred(.success)
            }
        }
    }

    /// Recorte del objeto (Vision) + LiDAR -> caja 3D. Si no hay objeto separable, caja de 40 cm alrededor del punto.
    private static func segment(image: CVPixelBuffer, tap: CGPoint, depthMap: CVPixelBuffer, confMap: CVPixelBuffer?,
                                K: simd_float3x3, T: simd_float4x4, imgW: Float, imgH: Float)
        -> (zone: FocusZone?, byAI: Bool) {
        CVPixelBufferLockBaseAddress(depthMap, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(depthMap, .readOnly) }
        if let c = confMap { CVPixelBufferLockBaseAddress(c, .readOnly) }
        defer { if let c = confMap { CVPixelBufferUnlockBaseAddress(c, .readOnly) } }
        guard let dBase = CVPixelBufferGetBaseAddress(depthMap) else { return (nil, false) }
        let dw = CVPixelBufferGetWidth(depthMap), dh = CVPixelBufferGetHeight(depthMap)
        let dRow = CVPixelBufferGetBytesPerRow(depthMap)
        let cBase = confMap.flatMap { CVPixelBufferGetBaseAddress($0) }
        let cRow = confMap.map { CVPixelBufferGetBytesPerRow($0) } ?? 0
        let sx = Float(dw) / imgW, sy = Float(dh) / imgH
        let fx = K[0][0] * sx, fy = K[1][1] * sy
        let cx = (K[2][0] + 0.5) * sx - 0.5, cy = (K[2][1] + 0.5) * sy - 0.5

        func depthAt(_ u: Int, _ v: Int) -> Float? {
            guard u >= 0, v >= 0, u < dw, v < dh else { return nil }
            let d = dBase.advanced(by: v * dRow).assumingMemoryBound(to: Float32.self)[u]
            if let cb = cBase, cb.advanced(by: v * cRow).assumingMemoryBound(to: UInt8.self)[u] < 1 { return nil }
            return d.isFinite && d > 0.1 && d < 4 ? d : nil
        }
        func world(_ u: Int, _ v: Int, _ d: Float) -> SIMD3<Float> {
            let pc = SIMD4<Float>((Float(u) - cx) / fx * d, -(Float(v) - cy) / fy * d, -d, 1)
            let w = T * pc
            return SIMD3<Float>(w.x, w.y, w.z)
        }
        let tu = Int((Float(tap.x) * Float(dw)).rounded(.down)), tv = Int((Float(tap.y) * Float(dh)).rounded(.down))
        // profundidad en el punto tocado (o la más cercana alrededor)
        var dTap: Float?
        search: for r in 0...6 {
            for dv in -r...r { for du in -r...r {
                if let d = depthAt(tu + du, tv + dv) { dTap = d; break search }
            } }
        }
        guard let d0 = dTap else { return (nil, false) }

        // 1) IA de Apple: recorte de la pieza bajo el dedo
        var pts: [SIMD3<Float>] = []
        let req = VNGenerateForegroundInstanceMaskRequest()
        let handler = VNImageRequestHandler(cvPixelBuffer: image, orientation: .up)
        if (try? handler.perform([req])) != nil, let obs = req.results?.first {
            let mask = obs.instanceMask
            CVPixelBufferLockBaseAddress(mask, .readOnly)
            if let mBase = CVPixelBufferGetBaseAddress(mask) {
                let mw = CVPixelBufferGetWidth(mask), mh = CVPixelBufferGetHeight(mask)
                let mRow = CVPixelBufferGetBytesPerRow(mask)
                func label(_ x: Float, _ y: Float) -> UInt8 {
                    let mx = min(mw - 1, max(0, Int(x * Float(mw)))), my = min(mh - 1, max(0, Int(y * Float(mh))))
                    return mBase.advanced(by: my * mRow).assumingMemoryBound(to: UInt8.self)[mx]
                }
                var lab = label(Float(tap.x), Float(tap.y))
                if lab == 0 {        // tocó justo en el borde: buscar la pieza más cercana (hasta 4 % de la imagen)
                    outer: for r in stride(from: Float(0.005), through: 0.04, by: 0.005) {
                        for a in stride(from: Float(0), to: 2 * .pi, by: .pi / 8) {
                            let l = label(Float(tap.x) + r * cos(a), Float(tap.y) + r * sin(a))
                            if l != 0 { lab = l; break outer }
                        }
                    }
                }
                if lab != 0 {
                    for v in 0..<dh { for u in 0..<dw {
                        guard label((Float(u) + 0.5) / Float(dw), (Float(v) + 0.5) / Float(dh)) == lab,
                              let d = depthAt(u, v), abs(d - d0) < 0.6 else { continue }
                        pts.append(world(u, v, d))
                    } }
                }
            }
            CVPixelBufferUnlockBaseAddress(mask, .readOnly)
        }
        if pts.count >= 40 {
            // caja robusta: percentiles 2–98 % por eje y 2 cm de margen (3 cm dejaba mucha mesa dentro de la caja)
            func pct(_ a: [Float], _ f: Float) -> Float { a.sorted()[min(a.count - 1, Int(Float(a.count - 1) * f))] }
            let xs = pts.map { $0.x }, ys = pts.map { $0.y }, zs = pts.map { $0.z }
            let lo = SIMD3<Float>(pct(xs, 0.02), pct(ys, 0.02), pct(zs, 0.02))
            let hi = SIMD3<Float>(pct(xs, 0.98), pct(ys, 0.98), pct(zs, 0.98))
            let half = (hi - lo) / 2 + 0.02
            // si la "pieza" es enorme (una pared, el piso) no sirve como zona de detalle
            if half.x < 1.2, half.y < 1.2, half.z < 1.2 {
                return (FocusZone(id: UUID().uuidString, name: "", center: (lo + hi) / 2,
                                  half: simd_max(half, SIMD3<Float>(repeating: 0.05))), true)
            }
        }
        // 2) Sin pieza separable: zona de 40 cm alrededor del punto tocado
        let p = world(min(max(tu, 0), dw - 1), min(max(tv, 0), dh - 1), d0)
        return (FocusZone(id: UUID().uuidString, name: "", center: p, half: SIMD3<Float>(repeating: 0.2)), false)
    }

    // MARK: Dibujo (caja en la cámara)

    /// Las 12 aristas de la caja como barras delgadas (una línea de OpenGL/Metal mide 1 píxel y casi no se ve) y,
    /// encima, el nombre. La caja elegida va completa; las demás un poco más tenues.
    private func redraw() {
        root.childNodes.forEach { $0.removeFromParentNode() }
        for z in zones {
            let chosen = z.id == selectedID || zones.count == 1
            let n = SCNNode()
            let c = z.center, h = z.half
            let t: CGFloat = 0.0012
            let material = MeasureController.overlayMaterial(color)
            material.transparency = chosen ? 1 : 0.55
            func bar(_ w: Float, _ hh: Float, _ l: Float, _ x: Float, _ y: Float, _ zz: Float) {
                let box = SCNBox(width: CGFloat(w), height: CGFloat(hh), length: CGFloat(l), chamferRadius: 0)
                box.firstMaterial = material
                let node = SCNNode(geometry: box)
                node.position = SCNVector3(x, y, zz)
                node.renderingOrder = 90
                n.addChildNode(node)
            }
            let tt = Float(t)
            for sy in [-1, 1] as [Float] { for sz in [-1, 1] as [Float] {
                bar(2 * h.x + tt, tt, tt, c.x, c.y + sy * h.y, c.z + sz * h.z)          // a lo ancho (X)
            } }
            for sx in [-1, 1] as [Float] { for sz in [-1, 1] as [Float] {
                bar(tt, 2 * h.y + tt, tt, c.x + sx * h.x, c.y, c.z + sz * h.z)          // a lo alto (Y)
            } }
            for sx in [-1, 1] as [Float] { for sy in [-1, 1] as [Float] {
                bar(tt, tt, 2 * h.z + tt, c.x + sx * h.x, c.y + sy * h.y, c.z)          // a lo largo (Z)
            } }
            let text = SCNText(string: z.name, extrusionDepth: 0)
            text.font = UIFont.systemFont(ofSize: 10, weight: .bold)
            text.flatness = 0.1
            text.firstMaterial = MeasureController.overlayMaterial(color)
            let tn = SCNNode(geometry: text)
            let (a, b) = text.boundingBox
            tn.pivot = SCNMatrix4MakeTranslation((a.x + b.x) / 2, a.y, 0)
            tn.scale = SCNVector3(0.0014, 0.0014, 0.0014)
            tn.position = SCNVector3(c.x, c.y + h.y + 0.012, c.z)
            tn.constraints = [SCNBillboardConstraint()]
            tn.renderingOrder = 91
            n.addChildNode(tn)
            root.addChildNode(n)
        }
    }
}

/// Indicación (acércate / aléjate / lista), fichas de los objetos con su avance y ✕ para quitarlos, y los botones para
/// ajustar la caja (− / +, o pellizcando la cámara) y para ver solo el objeto.
struct FocusBar: View {
    @ObservedObject var focus: FocusController
    let guide: ScanGuide?
    let progress: [String: Int]
    @Binding var voice: Bool
    let scanning: Bool

    private let amber = Theme.accent
    private let green = Color(red: 0.20, green: 0.78, blue: 0.42)

    var body: some View {
        VStack(spacing: 6) {
            if focus.framing {
                pill(focus.message ?? "Toca el objeto en la pantalla para encuadrarlo", icon: "hand.tap.fill",
                     bg: amber.opacity(0.95), fg: .black, big: true)
            } else if let m = focus.message {
                pill(m, icon: "viewfinder", bg: nil, fg: .primary)
            } else if let g = guide {
                HStack(spacing: 8) {
                    switch g.kind {
                    case .closer: pill(g.text, icon: "arrow.up.forward.circle.fill", bg: amber.opacity(0.95), fg: .black, big: true)
                    case .farther: pill(g.text, icon: "arrow.down.backward.circle.fill", bg: amber.opacity(0.95), fg: .black, big: true)
                    case .ready: pill(g.text, icon: "checkmark.seal.fill", bg: green.opacity(0.95), fg: .black, big: true)
                    case .gap: pill(g.text, icon: "exclamationmark.triangle.fill", bg: amber.opacity(0.95), fg: .black, big: true)
                    case .ok: pill(g.text, icon: "hand.thumbsup.fill", bg: nil, fg: .primary)
                    }
                    voiceButton
                }
            } else if scanning && focus.zones.isEmpty {
                HStack(spacing: 8) {
                    pill("Botón Objeto: encuadra una pieza para el máximo detalle", icon: "viewfinder",
                         bg: nil, fg: .primary)
                    voiceButton
                }
            }
            if !focus.zones.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(focus.zones) { z in
                            chip(z)
                        }
                    }
                    .padding(.horizontal, 16)
                }
                adjustRow
            }
        }
        .animation(.snappy(duration: 0.25), value: guide?.kind)
        .animation(.snappy(duration: 0.25), value: focus.framing)
    }

    private func chip(_ z: FocusZone) -> some View {
        let p = progress[z.id] ?? 0
        let done = p >= 100
        let chosen = z.id == focus.selectedID || focus.zones.count == 1
        return HStack(spacing: 6) {
            Image(systemName: done ? "checkmark.circle.fill" : "viewfinder")
            Text(done ? "\(z.name) lista" : "\(z.name) · \(p) %")
            Button { focus.remove(z.id) } label: { Image(systemName: "xmark.circle.fill") }
                .accessibilityLabel("Quitar \(z.name)")
        }
        .font(.caption.weight(.semibold).monospacedDigit())
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background((done ? green : amber).opacity(0.92), in: Capsule(style: .continuous))
        .overlay(Capsule(style: .continuous).strokeBorder(Color.white, lineWidth: chosen && focus.zones.count > 1 ? 2 : 0))
        .foregroundStyle(.black)
        .contentShape(Capsule(style: .continuous))
        .onTapGesture { focus.choose(z.id) }
        .accessibilityElement(children: .contain)
    }

    /// − / + para la caja elegida (también se ajusta pellizcando la cámara) y «Solo objeto».
    private var adjustRow: some View {
        HStack(spacing: 10) {
            Button { focus.scaleSelected(by: 1 / 1.1) } label: { Image(systemName: "minus") }
                .buttonStyle(HUDIconButtonStyle())
                .accessibilityLabel("Caja más chica")
            Button { focus.scaleSelected(by: 1.1) } label: { Image(systemName: "plus") }
                .buttonStyle(HUDIconButtonStyle())
                .accessibilityLabel("Caja más grande")
            Button { focus.onlyObject.toggle() } label: {
                Label("Solo objeto", systemImage: focus.onlyObject ? "checkmark.circle.fill" : "circle")
                    .font(.footnote.weight(.semibold))
                    .padding(.horizontal, 14).frame(height: 44)
                    .background(.regularMaterial, in: Capsule(style: .continuous))
                    .overlay(Capsule(style: .continuous).strokeBorder(Color.white.opacity(0.10), lineWidth: 0.5))
            }
            .buttonStyle(.plain)
            .foregroundStyle(.primary)
            .accessibilityLabel("Ver solo el objeto")
            .accessibilityValue(focus.onlyObject ? "activado" : "desactivado")
        }
        .sensoryFeedback(.selection, trigger: focus.onlyObject)
    }

    private var voiceButton: some View {
        Button { voice.toggle() } label: {
            Image(systemName: voice ? "speaker.wave.2.fill" : "speaker.slash.fill")
                .contentTransition(.symbolEffect(.replace))
        }
        .buttonStyle(HUDIconButtonStyle())
        .foregroundStyle(.primary)
        .sensoryFeedback(.selection, trigger: voice)
        .accessibilityLabel(voice ? "Silenciar indicaciones" : "Decir indicaciones en voz alta")
    }

    /// Indicación en una cápsula: con color sólido (las que piden una acción) o de material (las informativas).
    @ViewBuilder
    private func pill(_ text: String, icon: String, bg: Color?, fg: Color, big: Bool = false) -> some View {
        let label = Label(text, systemImage: icon)
            .font(big ? .subheadline.weight(.bold) : .footnote.weight(.semibold))
            .multilineTextAlignment(.center)
            .padding(.horizontal, 14).padding(.vertical, big ? 10 : 8)
        if let bg {
            label
                .background(bg, in: Capsule(style: .continuous))
                .foregroundStyle(fg)
                .shadow(color: .black.opacity(0.25), radius: 6, y: 2)
        } else {
            label
                .hudCapsule()
                .foregroundStyle(fg)
        }
    }
}

// MARK: - Botones para encuadrar

/// Panel extendido: encuadra un objeto (o cancela el encuadre) para sacarle el máximo detalle.
struct FrameObjectButton: View {
    @ObservedObject var focus: FocusController
    let action: () -> Void

    private var title: String {
        if focus.framing { return "Cancelar encuadre" }
        return focus.zones.isEmpty ? "Encuadrar objeto (máximo detalle)" : "Encuadrar otro objeto"
    }

    var body: some View {
        Button(action: action) {
            Label(title, systemImage: focus.framing ? "xmark.circle" : "viewfinder")
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .frame(maxWidth: .infinity)
        }
        .font(.subheadline.weight(.semibold))
        .buttonStyle(.bordered)
        .buttonBorderShape(.capsule)
        .controlSize(.large)
        .tint(Theme.accent)
        .accessibilityHint("Toca el objeto en la pantalla para ponerle una caja y escanearlo con el máximo detalle")
    }
}

/// «Revisar con Claude»: solo con un objeto encuadrado (se revisan las fotos de su caja).
struct ClaudeReviewButton: View {
    @ObservedObject var focus: FocusController
    let action: () -> Void

    var body: some View {
        if !focus.zones.isEmpty {
            Button(action: action) {
                Label("Revisar con Claude: ¿qué falta?", systemImage: "sparkles")
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .frame(maxWidth: .infinity)
            }
            .font(.subheadline.weight(.semibold))
            .buttonStyle(.bordered)
            .buttonBorderShape(.capsule)
            .controlSize(.large)
            .tint(Theme.accent)
        }
    }
}

/// Panel minimizado (mientras escaneas): el mismo botón, redondo y flotante, a la izquierda del botón de escanear.
struct ObjectFlankButton: View {
    @ObservedObject var focus: FocusController
    let action: () -> Void

    var body: some View {
        HUDFloatingAction(title: focus.framing ? "Cancelar" : "Objeto",
                          symbol: focus.framing ? "xmark" : "viewfinder",
                          active: focus.framing, action: action)
            .accessibilityHint("Toca el objeto en la pantalla para ponerle una caja y escanearlo con el máximo detalle")
    }
}
