import SceneKit
import UIKit
import simd

/// Escena de demostración con SceneKit de verdad (la usan las capturas de las escenas «puntos» y «objeto-…», solo en el
/// simulador): la imagen de una «cámara» (un escritorio de madera con una base blanca encima), la capa que la atenúa y,
/// encima, los puntos de 2 mm dibujados con el mismo código y los mismos materiales que la vista en vivo
/// (`ScanEngine.assemble`) y la caja del objeto encuadrado (`FocusController.root`). Así se ve cómo quedan los puntos y la
/// caja sin tener un iPhone a la mano.
final class DemoPointsView: UIView {
    // «cámara»: mira a 45° hacia abajo, a unos 42 cm del objeto, con el campo de visión de la cámara del iPhone en vertical
    private let eye = SIMD3<Float>(0, 0.30, 0)
    private let lookAt = SIMD3<Float>(0, 0, -0.30)
    private let fovV: Float = 67.3                       // grados, vertical

    // el objeto: una base blanca (de espejo) sobre el escritorio
    static let objCenter = SIMD3<Float>(0, 0.03, -0.30)
    static let objHalf = SIMD3<Float>(0.06, 0.03, 0.04)
    /// La caja que se encuadra: el objeto con 2 cm de margen.
    static var boxHalf: SIMD3<Float> { objHalf + SIMD3<Float>(repeating: 0.02) }

    private let imageView = UIImageView()
    private let scn = SCNView()
    private let pointsNode = SCNNode()
    private let shadeNode = SCNNode()
    private let cameraNode = SCNNode()
    private let onlyObject: Bool
    private let shade: CGFloat
    private let style: LivePointStyle
    private var builtSize: CGSize = .zero

    init(engine: ScanEngine, scene: String) {
        // en «objeto-caja» solo se ve lo de adentro de la caja (el modo «Solo objeto»); en las demás, todo
        onlyObject = DemoMode.baseScene(scene) == "objeto-caja"
        shade = engine.liveBackground.shade
        style = engine.pointStyle
        super.init(frame: .zero)
        backgroundColor = .black

        imageView.contentMode = .scaleToFill
        imageView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(imageView)

        let s = SCNScene()
        scn.scene = s
        scn.backgroundColor = .clear
        scn.isOpaque = false
        scn.antialiasingMode = .multisampling2X
        scn.rendersContinuously = true
        scn.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(scn)

        let cam = SCNCamera()
        cam.fieldOfView = CGFloat(fovV)
        cam.zNear = 0.01
        cam.zFar = 20
        cameraNode.camera = cam
        cameraNode.position = SCNVector3(eye.x, eye.y, eye.z)
        let target = SCNNode()
        target.position = SCNVector3(lookAt.x, lookAt.y, lookAt.z)
        s.rootNode.addChildNode(target)
        let look = SCNLookAtConstraint(target: target)
        look.isGimbalLockEnabled = true
        cameraNode.constraints = [look]
        s.rootNode.addChildNode(cameraNode)
        scn.pointOfView = cameraNode

        // la capa negra que atenúa la «cámara» (igual que en la vista en vivo)
        let plane = SCNPlane(width: 6, height: 6)
        let m = SCNMaterial()
        m.lightingModel = .constant
        m.diffuse.contents = UIColor.black
        m.isDoubleSided = true
        m.blendMode = .alpha
        m.writesToDepthBuffer = false
        m.readsFromDepthBuffer = false
        m.transparency = shade
        plane.materials = [m]
        shadeNode.geometry = plane
        shadeNode.renderingOrder = -100
        shadeNode.position = SCNVector3(0, 0, -0.25)
        shadeNode.isHidden = shade <= 0
        cameraNode.addChildNode(shadeNode)

        s.rootNode.addChildNode(pointsNode)
        s.rootNode.addChildNode(engine.focus.root)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) no se usa")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        imageView.frame = bounds
        scn.frame = bounds
        guard bounds.width > 10, bounds.height > 10, bounds.size != builtSize else { return }
        builtSize = bounds.size
        imageView.image = renderCameraImage(size: bounds.size)
        pointsNode.geometry = makePoints()
    }

    // MARK: Cámara (proyección)

    /// Punto del mundo → píxel de la vista (la misma cámara que usa SceneKit).
    private func project(_ p: SIMD3<Float>, size: CGSize) -> CGPoint? {
        let f = simd_normalize(lookAt - eye)
        let r = simd_normalize(simd_cross(f, SIMD3<Float>(0, 1, 0)))
        let u = simd_cross(r, f)
        let d = p - eye
        let z = simd_dot(d, f)
        guard z > 0.02 else { return nil }
        let focal = Float(size.height) / 2 / tan(fovV * .pi / 360)
        return CGPoint(x: CGFloat(Float(size.width) / 2 + focal * simd_dot(d, r) / z),
                       y: CGFloat(Float(size.height) / 2 - focal * simd_dot(d, u) / z))
    }

    // MARK: Colores de las superficies

    private enum Surface { case desk, top, front }

    private static func baseColor(_ s: Surface) -> SIMD3<Float> {
        switch s {
        case .desk: return SIMD3<Float>(0.50, 0.34, 0.20)
        case .top: return SIMD3<Float>(0.93, 0.93, 0.91)
        case .front: return SIMD3<Float>(0.76, 0.76, 0.78)
        }
    }

    private struct Random {
        var state: UInt64
        mutating func next() -> Float {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Float((state >> 33) & 0xFFFFFF) / Float(0xFFFFFF)
        }
    }

    /// Foto de la «cámara»: el escritorio con su veta y la base blanca encima (con sombra).
    private func renderCameraImage(size: CGSize) -> UIImage {
        let renderer = UIGraphicsImageRenderer(size: size)
        return renderer.image { rc in
            let ctx = rc.cgContext
            let desk = Self.baseColor(.desk)
            ctx.setFillColor(UIColor(red: CGFloat(desk.x), green: CGFloat(desk.y), blue: CGFloat(desk.z), alpha: 1).cgColor)
            ctx.fill(CGRect(origin: .zero, size: size))
            // veta: líneas oscuras y claras a lo largo del escritorio (en el mundo, paralelas a X)
            var rng = Random(state: 7)
            for _ in 0..<420 {
                let z = -0.02 - rng.next() * 1.4
                let x0 = -0.6 + rng.next() * 0.6, x1 = x0 + 0.1 + rng.next() * 0.7
                guard let a = project(SIMD3<Float>(x0, 0, z), size: size), let b = project(SIMD3<Float>(x1, 0, z), size: size) else { continue }
                let dark = rng.next() < 0.6
                ctx.setStrokeColor((dark ? UIColor(white: 0, alpha: 0.10 + 0.10 * CGFloat(rng.next()))
                                         : UIColor(white: 1, alpha: 0.05 + 0.05 * CGFloat(rng.next()))).cgColor)
                ctx.setLineWidth(1 + 2 * CGFloat(rng.next()))
                ctx.move(to: a)
                ctx.addLine(to: b)
                ctx.strokePath()
            }
            // sombra del objeto sobre el escritorio
            let c = Self.objCenter, h = Self.objHalf
            let shadow: [SIMD3<Float>] = [SIMD3(c.x - h.x - 0.01, 0, c.z - h.z - 0.03), SIMD3(c.x + h.x + 0.03, 0, c.z - h.z - 0.03),
                                          SIMD3(c.x + h.x + 0.03, 0, c.z + h.z + 0.01), SIMD3(c.x - h.x - 0.01, 0, c.z + h.z + 0.01)]
            fill(ctx, shadow, size: size, color: UIColor(white: 0, alpha: 0.32))
            // la base: tapa y frente
            let topC = [SIMD3(c.x - h.x, c.y + h.y, c.z - h.z), SIMD3(c.x + h.x, c.y + h.y, c.z - h.z),
                        SIMD3(c.x + h.x, c.y + h.y, c.z + h.z), SIMD3(c.x - h.x, c.y + h.y, c.z + h.z)]
            let frontC = [SIMD3(c.x - h.x, c.y + h.y, c.z + h.z), SIMD3(c.x + h.x, c.y + h.y, c.z + h.z),
                          SIMD3(c.x + h.x, c.y - h.y, c.z + h.z), SIMD3(c.x - h.x, c.y - h.y, c.z + h.z)]
            let tb = Self.baseColor(.top), fb = Self.baseColor(.front)
            fill(ctx, topC, size: size, color: UIColor(red: CGFloat(tb.x), green: CGFloat(tb.y), blue: CGFloat(tb.z), alpha: 1))
            fill(ctx, frontC, size: size, color: UIColor(red: CGFloat(fb.x), green: CGFloat(fb.y), blue: CGFloat(fb.z), alpha: 1))
        }
    }

    private func fill(_ ctx: CGContext, _ poly: [SIMD3<Float>], size: CGSize, color: UIColor) {
        let pts = poly.compactMap { project($0, size: size) }
        guard pts.count == poly.count, let first = pts.first else { return }
        ctx.setFillColor(color.cgColor)
        ctx.move(to: first)
        for p in pts.dropFirst() { ctx.addLine(to: p) }
        ctx.closePath()
        ctx.fillPath()
    }

    // MARK: Puntos (los mismos que dibuja la vista en vivo)

    private func makePoints() -> SCNGeometry? {
        var verts: [SIMD3<Float>] = []
        var cols: [SIMD3<Float>] = []
        var groups = [[UInt32]](repeating: [], count: 6)
        var rng = Random(state: 99)
        let box = CropBox(center: Self.objCenter, half: Self.boxHalf)
        func add(_ p: SIMD3<Float>, _ s: Surface, layer: Int) {
            if onlyObject && !ObjectCrop.contains([box], p, margin: 0.015) { return }
            let base = Self.baseColor(s)
            let k = 1 + 0.07 * (rng.next() - 0.5)
            groups[layer * 2].append(UInt32(verts.count))
            verts.append(p)
            cols.append(simd_clamp(base * k, SIMD3<Float>(repeating: 0), SIMD3<Float>(repeating: 1)))
        }
        // el escritorio: puntos de 2 mm hasta 70 cm de la cámara y de 5 mm más lejos
        let h: Float = 0.002
        var x: Float = -0.30
        while x < 0.30 {
            var z: Float = 0.02
            while z > -0.64 {
                add(SIMD3<Float>(x, 0, z), .desk, layer: 2)
                z -= h
            }
            x += h
        }
        let c5: Float = 0.005
        x = -0.50
        while x < 0.50 {
            var z: Float = -0.64
            while z > -1.4 {
                add(SIMD3<Float>(x, 0, z), .desk, layer: 0)
                z -= c5
            }
            x += c5
        }
        // la base: tapa y frente, cada 2 mm
        let c = Self.objCenter, oh = Self.objHalf
        x = c.x - oh.x
        while x <= c.x + oh.x {
            var z = c.z - oh.z
            while z <= c.z + oh.z {
                add(SIMD3<Float>(x, c.y + oh.y, z), .top, layer: 2)
                z += h
            }
            var y = c.y - oh.y
            while y <= c.y + oh.y {
                add(SIMD3<Float>(x, y, c.z + oh.z), .front, layer: 2)
                y += h
            }
            x += h
        }
        guard !verts.isEmpty else { return nil }
        for k in cols.indices { cols[k] = ScanEngine.liveColor(cols[k]) }
        return ScanEngine.assemble(verts: verts, cols: cols, groups: groups, coverage: false, overlay: true,
                                   style: style, pointSize: 3, maxRadius: 3, layerSize: [0.00675, 0.027, 0.0032])
    }
}
