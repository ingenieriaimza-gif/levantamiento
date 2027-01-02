import SwiftUI
import UIKit
import simd

/// Modo de demostración para las capturas de pantalla automáticas (el simulador de GitHub no tiene cámara ni LiDAR):
/// cada pantalla se llena con datos de ejemplo sobre un fondo que imita la cámara. Solo se activa en el simulador con
/// el argumento de arranque `-levanta-demo <pantalla>`; en un iPhone (y en la app normal) no hace nada.
enum DemoMode {
    /// Solo existe en el simulador: en un iPhone de verdad siempre es `nil`, así que nada de esto puede activarse.
    static let scene: String? = {
        #if targetEnvironment(simulator)
        let args = ProcessInfo.processInfo.arguments
        guard let i = args.firstIndex(of: "-levanta-demo"), i + 1 < args.count else { return nil }
        return args[i + 1]
        #else
        return nil
        #endif
    }()

    static var isOn: Bool { scene != nil }

    /// Las escenas "...-abierto" dejan el panel de abajo extendido aunque se esté escaneando; "...-min" lo minimizan.
    static var keepsPanelOpen: Bool { scene?.hasSuffix("-abierto") == true }

    /// Las escenas «puntos…» y «objeto-…» se dibujan con SceneKit de verdad (los mismos puntos y la misma caja que la cámara).
    static func usesPointsView(_ scene: String) -> Bool {
        let b = baseScene(scene)
        return b == "puntos" || b.hasPrefix("objeto-")
    }

    /// El nombre de la escena sin los sufijos de estado del panel.
    static func baseScene(_ scene: String) -> String {
        for suffix in ["-abierto", "-min"] where scene.hasSuffix(suffix) {
            return String(scene.dropLast(suffix.count))
        }
        return scene
    }

    /// STL de ejemplo (una pequeña estructura con tuberías) para probar el visor 3D.
    static var sampleSTL: URL {
        let dir = (try? ScanStore.folder()) ?? FileManager.default.temporaryDirectory
        return dir.appendingPathComponent("Escaneo_2026-12-26_10-42-11_normal.stl")
    }

    /// Escaneo simulado de un objeto encuadrado (lo copia el script de las capturas a Documents/demo_objeto): con él se
    /// prueba la nube a detalle de punta a punta en el simulador.
    static var objectFrames: URL? {
        guard let docs = try? FileManager.default.url(for: .documentDirectory, in: .userDomainMask,
                                                      appropriateFor: nil, create: true) else { return nil }
        let dir = docs.appendingPathComponent("demo_objeto", isDirectory: true)
        let items = (try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        return items.first { $0.lastPathComponent.hasPrefix("RGBD_") }
    }

    /// Lo que abre la escena «visor-nube»: el PLY que dejó «revisar-objeto» o, si no está, las tomas.
    static var objectCloudSource: CloudSheet.Source? {
        guard let dir = objectFrames else { return nil }
        let ply = FineCloudBuilder.plyURL(forFrames: dir)
        return FileManager.default.fileExists(atPath: ply.path) ? .file(ply) : .frames(dir)
    }

    /// Estas escenas avisan que están listas cuando terminan de armar la nube (no a los pocos segundos).
    static var waitsForCloud: Bool { scene == "revisar-objeto" || scene == "visor-nube" }

    /// Avisa al script de las capturas que la pantalla de demostración ya está lista (así no se depende de la
    /// velocidad del simulador): deja un archivo en la carpeta Documents de la app.
    static func markReady() {
        guard let docs = try? FileManager.default.url(for: .documentDirectory, in: .userDomainMask,
                                                      appropriateFor: nil, create: true) else { return }
        try? Data("listo".utf8).write(to: docs.appendingPathComponent("demo_listo.txt"))
    }

    /// Fotos de ejemplo para la pantalla «Revisar con Claude».
    static func reviewMaterial() -> ReviewMaterial {
        let colors: [UIColor] = [.lightGray, .gray, .darkGray, .lightGray]
        let shots = colors.enumerated().map { n, color -> ReviewShot in
            let size = CGSize(width: 200, height: 200)
            let data = UIGraphicsImageRenderer(size: size).jpegData(withCompressionQuality: 0.8) { ctx in
                UIColor.brown.setFill()
                ctx.fill(CGRect(origin: .zero, size: size))
                color.setFill()
                ctx.fill(CGRect(x: 40 + n * 8, y: 60, width: 110, height: 80))
            }
            return ReviewShot(jpeg: data, side: ReviewMaterial.sides[n], distance: 0.35)
        }
        return ReviewMaterial(shots: shots, seen: ["frente", "frente derecha", "derecha", "desde arriba"],
                              missing: ["atrás derecha", "atrás", "atrás izquierda", "izquierda", "frente izquierda"],
                              size: "16 × 10 × 12 cm")
    }

    // MARK: Datos de ejemplo por pantalla

    static func prepare(scene: String, engine: ScanEngine) {
        if baseScene(scene) == "escaneos-vacio" { clearFiles() } else { prepareFiles() }
        let link = engine.link
        engine.trackingOK = true
        engine.trackingText = "Estable"
        engine.centerDistance = 1.2
        link.demoState(connected: true, frames: 0, processing: false, progress: nil)
        link.demoScans = pcScans()

        switch baseScene(scene) {
        case "escaneando":
            engine.processMode = .pc
            engine.pcCapture = true
            engine.isScanning = true
            engine.keyframeCount = 182
            engine.centerDistance = 2.1
            engine.tooFast = true
            engine.guide = ScanGuide(kind: .closer, text: "Acércate: estás a 2.1 m · a menos de 1.5 m sale exacto")
            link.demoState(connected: true, frames: 1184, processing: false, progress: nil)
        case "escaneando-iphone":
            engine.processMode = .phone
            engine.isScanning = true
            engine.pointCount = 640_000
            engine.keyframeCount = 96
            engine.personInView = true
            engine.holdingStill = true
            engine.guide = ScanGuide(kind: .ok, text: "Esta vista 72 % · buena distancia, muévete despacio")
        case "puntos":
            // escaneando el objeto de cerca: los puntos de 2 mm sobre la cámara atenuada
            engine.processMode = .phone
            engine.isScanning = true
            engine.pointCount = 412_000
            engine.keyframeCount = 38
            engine.centerDistance = 0.39
            engine.guide = ScanGuide(kind: .ok, text: "Esta vista 64 % · buena distancia, muévete despacio")
        case "objeto-encuadrar":
            // esperando el toque que encuadra el objeto
            engine.processMode = .phone
            engine.isScanning = true
            engine.pointCount = 412_000
            engine.keyframeCount = 38
            engine.centerDistance = 0.39
            engine.focus.demoFraming()
        case "objeto-caja":
            // el objeto ya encuadrado: solo se ve lo de adentro de la caja
            engine.processMode = .phone
            engine.isScanning = true
            engine.pointCount = 412_000
            engine.keyframeCount = 52
            engine.centerDistance = 0.39
            let zone = FocusZone(id: "demo1", name: "Objeto 1", center: DemoPointsView.objCenter, half: DemoPointsView.boxHalf)
            engine.focus.demoSet([zone])
            engine.zoneProgress = ["demo1": 46]
            engine.guide = ScanGuide(kind: .ok, text: "Objeto 1 46 % · buena distancia · rodéalo por la derecha")
        case "reposo-iphone":
            engine.processMode = .phone
            engine.pointCount = 640_000
            engine.keyframeCount = 96
        case "cobertura":
            engine.processMode = .phone
            engine.colorMode = .coverage
            engine.isScanning = true
            engine.pointCount = 1_240_000
            engine.keyframeCount = 182
            engine.guide = ScanGuide(kind: .gap, text: "Falta escanear el piso, a la derecha, a unos 2 m")
        case "procesando-pc":
            engine.processMode = .pc
            engine.pcCapture = true
            engine.keyframeCount = 240
            link.demoState(connected: true, frames: 2410, processing: true, progress: 0.42)
        case "mano":
            link.demoState(connected: true, frames: 184, processing: false, progress: nil)
        case "calor":
            engine.processMode = .pc
            engine.pcCapture = true
            engine.isScanning = true
            engine.keyframeCount = 182
            link.demoState(connected: true, frames: 1184, processing: false, progress: nil)
            engine.health.demoNotice("El iPhone está caliente: se aligeró la vista en vivo para que no se trabe.",
                                     symbol: "thermometer.sun.fill", critical: false)
        case "reubicar":
            engine.processMode = .phone
            engine.isScanning = true
            engine.pointCount = 910_000
            engine.keyframeCount = 130
            engine.needRelocalize = true
        case "aviso":
            engine.processMode = .phone
            engine.statusMessage = "El iPhone casi no tiene espacio: ya no se guardan más vistas para el STEP. Termina el escaneo o libera espacio."
            engine.trackingOK = false
            engine.trackingText = "Iniciando…"
            engine.trackingHint = "Mueve el iPhone despacio para empezar."
        case "escaneos-vacio":
            link.demoScans = []
        case "revisar-objeto", "visor-nube":
            engine.processMode = .phone
        case "modelo-creando":
            engine.processMode = .phone
            engine.pointCount = 640_000
            engine.keyframeCount = 96
            engine.modeler.demo(phase: .running, progress: 0.42, stage: "Fusionando la profundidad (vista 40 de 96)",
                                output: nil, preview: nil)
        case "modelo-listo":
            engine.processMode = .phone
            engine.pointCount = 640_000
            engine.keyframeCount = 96
            let stl = sampleSTL
            let out = PhoneModeler.Output(
                stepURL: stl.deletingPathExtension().appendingPathExtension("step"), stlURL: stl,
                faces: 49_960, stlFaces: 49_960, bytes: 9_300_000, stlBytes: 2_500_000, voxelMM: 5.0,
                dimensions: "2.00 × 1.20 × 0.95 m", detail: .normal, closedShells: 1, openShells: 0)
            engine.modeler.demo(phase: .done, progress: 1, stage: "Listo", output: out,
                                preview: try? StlReader.read(url: stl))
        case "version-nueva":
            engine.processMode = .pc
            link.demoAppUpdate()
        case "sin-camara":
            engine.cameraDenied = true
        default:
            break
        }
    }

    private static func pcScans() -> [PCLink.PCScan] {
        [
            PCLink.PCScan(carpeta: "2026-12-26_09-10-33", nombre: "Skid compresor", fecha: "26 dic, 09:10", estado: "listo",
                          cuadros: 2410, mb: 84, version: 3, progreso: nil, etapa: "", motivo: "",
                          miniatura: false, abrible: true, foto: true),
            PCLink.PCScan(carpeta: "2026-12-25_16-02-10", nombre: "Cuarto de bombas", fecha: "25 dic, 16:02", estado: "procesando",
                          cuadros: 1830, mb: 0, version: 1, progreso: 0.58, etapa: "Fusionando la profundidad", motivo: "",
                          miniatura: false, abrible: false, foto: false)
        ]
    }

    // MARK: Archivos de ejemplo en "Mis escaneos"

    /// Deja vacía la carpeta de escaneos (solo existe en el simulador de las capturas, con el argumento `-levanta-demo`).
    private static func clearFiles() {
        guard let dir = try? ScanStore.folder() else { return }
        let fm = FileManager.default
        for item in (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? [] {
            try? fm.removeItem(at: item)
        }
    }

    private static func prepareFiles() {
        guard let dir = try? ScanStore.folder() else { return }
        let fm = FileManager.default
        func write(_ name: String, bytes: Int) {
            let url = dir.appendingPathComponent(name)
            if !fm.fileExists(atPath: url.path) { try? Data(count: bytes).write(to: url) }
        }
        write("Escaneo_2026-12-26_10-42-11.ply", bytes: 24_800_000)
        write("Escaneo_2026-12-25_16-05-40.zip", bytes: 61_400_000)
        write("Escaneo_2026-12-26_10-42-11_normal.step", bytes: 9_300_000)
        let stl = sampleSTL
        if !fm.fileExists(atPath: stl.path) { writeSTL(sampleTriangles(), to: stl) }
        let frames = dir.appendingPathComponent("RGBD_2026-12-26_09-15-02", isDirectory: true)
        if !fm.fileExists(atPath: frames.path) {
            try? fm.createDirectory(at: frames, withIntermediateDirectories: true)
            try? Data("{}".utf8).write(to: frames.appendingPathComponent("meta.json"))
            for i in 0..<40 { try? Data(count: 300_000).write(to: frames.appendingPathComponent("vista_\(i).jpg")) }
        }
    }

    // MARK: Malla de ejemplo (STL)

    private static func sampleTriangles() -> [SIMD3<Float>] {
        var t: [SIMD3<Float>] = []
        addBox(center: SIMD3(0, 0.05, 0), half: SIMD3(1.0, 0.05, 0.6), into: &t)
        addCylinder(from: SIMD3(-0.9, 0.35, -0.3), to: SIMD3(0.9, 0.35, -0.3), radius: 0.12, into: &t)
        addCylinder(from: SIMD3(-0.9, 0.65, 0.1), to: SIMD3(0.9, 0.65, 0.1), radius: 0.08, into: &t)
        addCylinder(from: SIMD3(-0.5, 0.1, 0.35), to: SIMD3(-0.5, 0.95, 0.35), radius: 0.06, into: &t)
        addCylinder(from: SIMD3(0.5, 0.1, 0.35), to: SIMD3(0.5, 0.95, 0.35), radius: 0.06, into: &t)
        addCylinder(from: SIMD3(-0.4, 0.5, 0.45), to: SIMD3(0.7, 0.5, 0.45), radius: 0.2, into: &t)
        return t
    }

    private static func addBox(center c: SIMD3<Float>, half h: SIMD3<Float>, into t: inout [SIMD3<Float>]) {
        let signs: [SIMD3<Float>] = [SIMD3(-1, -1, -1), SIMD3(1, -1, -1), SIMD3(1, 1, -1), SIMD3(-1, 1, -1),
                                     SIMD3(-1, -1, 1), SIMD3(1, -1, 1), SIMD3(1, 1, 1), SIMD3(-1, 1, 1)]
        let p = signs.map { c + $0 * h }
        let quads: [[Int]] = [[0, 3, 2, 1], [4, 5, 6, 7], [0, 1, 5, 4], [2, 3, 7, 6], [1, 2, 6, 5], [0, 4, 7, 3]]
        for q in quads {
            t += [p[q[0]], p[q[1]], p[q[2]], p[q[0]], p[q[2]], p[q[3]]]
        }
    }

    private static func addCylinder(from a: SIMD3<Float>, to b: SIMD3<Float>, radius r: Float, into t: inout [SIMD3<Float>]) {
        let axis = simd_normalize(b - a)
        let helper: SIMD3<Float> = abs(axis.y) < 0.9 ? SIMD3(0, 1, 0) : SIMD3(1, 0, 0)
        let u = simd_normalize(simd_cross(axis, helper))
        let v = simd_cross(axis, u)
        let n = 28
        var ringA: [SIMD3<Float>] = []
        var ringB: [SIMD3<Float>] = []
        for i in 0..<n {
            let ang = Float(i) / Float(n) * 2 * .pi
            let off = u * (cos(ang) * r) + v * (sin(ang) * r)
            ringA.append(a + off)
            ringB.append(b + off)
        }
        for i in 0..<n {
            let j = (i + 1) % n
            t += [ringA[i], ringB[i], ringB[j], ringA[i], ringB[j], ringA[j]]
            t += [a, ringA[j], ringA[i]]
            t += [b, ringB[i], ringB[j]]
        }
    }

    private static func writeSTL(_ tris: [SIMD3<Float>], to url: URL) {
        var data = Data(count: 80)
        var count = UInt32(tris.count / 3).littleEndian
        withUnsafeBytes(of: &count) { data.append(contentsOf: $0) }
        func append(_ v: SIMD3<Float>) {
            for comp in [v.x, v.y, v.z] {
                var bits = comp.bitPattern.littleEndian
                withUnsafeBytes(of: &bits) { data.append(contentsOf: $0) }
            }
        }
        var i = 0
        while i + 2 < tris.count {
            let a = tris[i], b = tris[i + 1], c = tris[i + 2]
            append(simd_normalize(simd_cross(b - a, c - a)))
            append(a * 1000)
            append(b * 1000)
            append(c * 1000)
            data.append(contentsOf: [0, 0])
            i += 3
        }
        try? data.write(to: url)
    }
}

// MARK: - Fondo que imita la cámara (con una nube de puntos de ejemplo)

/// Fondo de las capturas de demostración: la escena de SceneKit para «puntos» y «objeto-…», o el fondo de ejemplo.
func demoBackdrop(engine: ScanEngine) -> UIView {
    if let scene = DemoMode.scene, DemoMode.usesPointsView(scene) { return DemoPointsView(engine: engine, scene: scene) }
    return DemoBackdrop()
}

final class DemoBackdrop: UIView {
    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        contentMode = .redraw
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
    }

    private struct Random {
        var state: UInt64
        mutating func next() -> CGFloat {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return CGFloat((state >> 33) & 0xFFFFFF) / CGFloat(0xFFFFFF)
        }
    }

    override func draw(_ rect: CGRect) {
        guard let ctx = UIGraphicsGetCurrentContext() else { return }
        let w = rect.width, h = rect.height
        // pared clara arriba (para ver cómo se lee todo sobre fondos claros) y piso más oscuro abajo, pero con puntos
        // en toda la pantalla (como la cámara real: la nube llega hasta el borde de abajo)
        let colors = [UIColor(red: 0.80, green: 0.80, blue: 0.78, alpha: 1).cgColor,
                      UIColor(red: 0.58, green: 0.58, blue: 0.58, alpha: 1).cgColor,
                      UIColor(red: 0.36, green: 0.34, blue: 0.32, alpha: 1).cgColor] as CFArray
        if let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 0.5, 1]) {
            ctx.drawLinearGradient(gradient, start: .zero, end: CGPoint(x: 0, y: h), options: [])
        }
        // tuberías, un tanque y una caja en el piso
        let pipes: [(CGRect, UIColor)] = [
            (CGRect(x: 0, y: h * 0.30, width: w, height: h * 0.05), UIColor(red: 0.30, green: 0.45, blue: 0.62, alpha: 1)),
            (CGRect(x: 0, y: h * 0.40, width: w, height: h * 0.035), UIColor(red: 0.75, green: 0.30, blue: 0.22, alpha: 1)),
            (CGRect(x: w * 0.12, y: h * 0.26, width: w * 0.035, height: h * 0.40), UIColor(red: 0.62, green: 0.62, blue: 0.64, alpha: 1)),
            (CGRect(x: w * 0.30, y: h * 0.50, width: w * 0.55, height: h * 0.14), UIColor(red: 0.85, green: 0.70, blue: 0.25, alpha: 1)),
            (CGRect(x: w * 0.06, y: h * 0.80, width: w * 0.38, height: h * 0.10), UIColor(red: 0.28, green: 0.40, blue: 0.30, alpha: 1))
        ]
        for (r, c) in pipes {
            ctx.setFillColor(c.cgColor)
            ctx.addPath(UIBezierPath(roundedRect: r, cornerRadius: min(r.width, r.height) / 2).cgPath)
            ctx.fillPath()
        }
        // nube de puntos de ejemplo sobre las tuberías y la pared
        var rng = Random(state: 42)
        let palette: [UIColor] = [.systemGreen, .systemYellow, .systemRed, .white, .systemTeal]
        for _ in 0..<7600 {
            let x = rng.next() * w
            let y = rng.next() * h
            let c = palette[Int(rng.next() * CGFloat(palette.count - 1))]
            ctx.setFillColor(c.withAlphaComponent(0.9).cgColor)
            ctx.fill(CGRect(x: x, y: y, width: 2, height: 2))
        }
    }
}
