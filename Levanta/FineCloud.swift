import Foundation
#if canImport(ImageIO)
import CoreGraphics
import ImageIO
#endif

/// Nube de puntos de detalle de un objeto encuadrado, hecha en el propio iPhone con las tomas que guardó el escaneo
/// (carpeta RGBD_…: foto, profundidad y posición de cada toma). No necesita la PC.
///
///  1. Toma solo las vistas que ven la caja y junta su profundidad en un volumen de 1.5 mm (TSDFMesher).
///  2. Corrige la deriva de ARKit: mueve cada toma unos milímetros para que calce con lo que dicen las demás.
///  3. Saca la superficie, quita la mesa y la alisa un poco sin encogerla.
///  4. Pone un punto cada 0.5 mm (más separados si el objeto es grande) sobre esa superficie.
///  5. Pinta cada punto con las fotos, a resolución completa, que lo ven más de frente y sin nada enfrente,
///     acomodando antes cada foto unos píxeles para que calce con las demás.
///
/// Solo usa Foundation (ImageIO para leer las fotos en iPhone y Mac), así que se prueba en una Mac (pruebas_ios).
enum FineCloud {

    struct Cloud {
        var points: [SIMD3<Float>] = []     // metros, mundo de ARKit (Y arriba)
        var colors: [UInt8] = []            // RGB (sRGB), 3 por punto
        var spacing: Float = 0              // separación entre puntos (m)
        var views = 0                       // tomas usadas
        var total = 0                       // puntos del archivo, si al leerlo se tomaron solo algunos (0 = todos)
        var count: Int { return points.count }
        var fileCount: Int { return total > 0 ? total : points.count }

        var bounds: (lo: SIMD3<Float>, hi: SIMD3<Float>) {
            guard var lo = points.first else { return (.zero, .zero) }
            var hi = lo
            for p in points {
                lo = SIMD3<Float>(Swift.min(lo.x, p.x), Swift.min(lo.y, p.y), Swift.min(lo.z, p.z))
                hi = SIMD3<Float>(Swift.max(hi.x, p.x), Swift.max(hi.y, p.y), Swift.max(hi.z, p.z))
            }
            return (lo, hi)
        }
    }

    /// Foto en RGB o RGBA, la fila de arriba primero (la orientación del sensor, como los intrínsecos).
    struct Photo {
        var width: Int
        var height: Int
        var bytesPerPixel: Int
        var data: [UInt8]
    }

    struct Settings {
        var voxel: Float = 0.0015
        var spacing: Float = 0.0005
        var maxPoints = 600_000
        var maxViews = 150
        var maxTan: Float = 5.0             // con el de los cuartos (2.5) la base de una pieza sale hueca
        var alignPasses = 2
    }

    enum Failure: LocalizedError {
        case noBox
        case fewViews
        case noSurface

        var errorDescription: String? {
            switch self {
            case .noBox:
                return "No hay un objeto encuadrado. Usa «Encuadrar objeto» antes o durante el escaneo."
            case .fewViews:
                return "Hay muy pocas tomas del objeto. Escanéalo de cerca (30–60 cm), rodeándolo despacio."
            case .noSurface:
                return "No salió superficie dentro de la caja. Encuádralo otra vez y rodéalo de cerca."
            }
        }
    }

    struct Cancelled: Error {}

    private struct Take {
        var frame: SavedFrame
        var depth: [Float]
        var photo: URL
    }

    // MARK: Proceso

    static func build(framesDir: URL, boxes: [CropBox], settings: Settings = Settings(),
                      loadPhoto: (URL) -> Photo? = FineCloud.loadPhoto,
                      progress: (Double, String) -> Void = { _, _ in },
                      isCancelled: @escaping () -> Bool = { false }) throws -> Cloud {
        func check() throws {
            if isCancelled() { throw Cancelled() }
        }
        if boxes.isEmpty { throw Failure.noBox }

        // 1) las vistas que ven el objeto
        progress(0, "Buscando las tomas del objeto…")
        var views: [Take] = []
        var candidates = try FrameStore.load(directory: framesDir).filter { mayShow($0, boxes: boxes) }
        if candidates.count > 2 * settings.maxViews {          // miles de tomas: con el doble de las que se usan basta
            let all = candidates
            candidates = (0..<(2 * settings.maxViews)).map { all[$0 * all.count / (2 * settings.maxViews)] }
        }
        for f in candidates {
            try check()
            let photo = f.depthURL.deletingPathExtension().appendingPathExtension("jpg")
            guard FileManager.default.fileExists(atPath: photo.path),
                  var z = FrameStore.readDepth(f, maxDepth: 2.5, maxTan: .greatestFiniteMagnitude) else { continue }
            removeGrazing(&z, f, maxTan: settings.maxTan)
            soften(&z, f)
            guard pointsInside(f, z, boxes: boxes, step: 4).count >= 20 else { continue }
            views.append(Take(frame: f, depth: z, photo: photo))
        }
        if views.count < 4 { throw Failure.fewViews }
        if views.count > settings.maxViews {
            let all = views
            views = (0..<settings.maxViews).map { all[$0 * all.count / settings.maxViews] }
        }

        // 2) juntar la profundidad (vóxel de 1.5 mm; crece solo si el objeto es grande, para que quepa en memoria)
        let area = VoxelPlanner.estimateArea(frames: views.map { $0.frame }, crop: boxes)
        if area < 0.002 { throw Failure.noSurface }
        let voxel = Swift.max(settings.voxel, 0.75 * VoxelPlanner.chooseObjectVoxel(area: area))
        func fuse(_ list: [Take], _ from: Double, _ to: Double, _ text: String) throws -> TSDFVolume {
            let volume = TSDFVolume(voxel: voxel, truncVoxels: 4)
            volume.reserve(blocks: VoxelPlanner.expectedBlocks(area: area, voxel: voxel))
            for (k, v) in list.enumerated() {
                try check()
                volume.integrate(depth: v.depth, frame: v.frame, crop: boxes)
                progress(from + (to - from) * Double(k + 1) / Double(list.count), text)
            }
            return volume
        }
        var volume = try fuse(views, 0.05, 0.18, "Juntando la profundidad…")

        // 3) corregir la deriva: cada toma se acomoda contra lo que dicen todas
        let center = boxes[0].center
        for pass in 0..<settings.alignPasses {
            let from = 0.18 + 0.22 * Double(pass) / Double(Swift.max(settings.alignPasses, 1))
            let step = 0.22 / Double(Swift.max(settings.alignPasses, 1))
            var sampler = Sampler(volume)
            for k in views.indices {
                try check()
                let points = pointsInside(views[k].frame, views[k].depth, boxes: boxes, step: 2)
                if let fix = align(points, to: &sampler, center: center) {
                    views[k].frame = moved(views[k].frame, by: fix, center: center)
                }
                progress(from + step * 0.5 * Double(k + 1) / Double(views.count), "Acomodando las tomas…")
            }
            volume = try fuse(views, from + step * 0.5, from + step, "Acomodando las tomas…")
        }

        // 4) la superficie
        progress(0.42, "Sacando la superficie…")
        var mesh = volume.extractSurface(minWeight: 2, isCancelled: isCancelled)
        try check()
        mesh = MeshTools.removeSupport(MeshTools.crop(mesh, boxes: boxes, margin: 0.004), boxes: boxes)
        mesh = MeshTools.dropSmallComponents(mesh)
        if mesh.triangleCount < 100 { throw Failure.noSurface }
        smooth(&mesh, iterations: 6)
        try check()

        // 5) puntos parejos sobre la superficie
        progress(0.48, "Poniendo los puntos…")
        var (points, normals, spacing) = sample(mesh, spacing: settings.spacing, maxPoints: settings.maxPoints)
        try check()

        // 6) color de las fotos
        let colors = try colorize(points, normals, views: views, loadPhoto: loadPhoto,
                                  progress: { progress(0.5 + 0.5 * $0, "Pintando con las fotos…") },
                                  isCancelled: isCancelled)
        // lo que ninguna foto vio de frente (la cara apoyada, huecos) no se muestra
        var cloud = Cloud()
        cloud.spacing = spacing
        cloud.views = views.count
        cloud.points.reserveCapacity(points.count)
        cloud.colors.reserveCapacity(points.count * 3)
        for i in 0..<points.count {
            guard let c = colors[i] else { continue }
            cloud.points.append(points[i])
            cloud.colors.append(c.x)
            cloud.colors.append(c.y)
            cloud.colors.append(c.z)
        }
        points = []
        normals = []
        if cloud.count < 1000 { throw Failure.noSurface }
        progress(1, "Listo")
        return cloud
    }

    // MARK: Vistas

    /// Descarte rápido: ¿la caja podría verse en esta toma?
    private static func mayShow(_ f: SavedFrame, boxes: [CropBox]) -> Bool {
        let pose = Pose(f)
        for b in boxes {
            let p = pose.toCamera(b.center)
            let d = -p.z
            let r = length(b.half)
            if d < -r || d > 2.5 + r { continue }
            let depth = Swift.max(d, 0.1)
            if abs(p.x) <= depth * Float(Double(f.dw) * 0.5 / f.fx) + r,
               abs(p.y) <= depth * Float(Double(f.dh) * 0.5 / f.fy) + r { return true }
        }
        return false
    }

    /// Quita lo visto casi de refilón (puntos «volando» en las orillas). La pendiente se saca con Sobel 3×3, que
    /// aguanta el ruido: con la diferencia entre dos píxeles vecinos (la de los cuartos) la base de una pieza sale hueca.
    private static func removeGrazing(_ z: inout [Float], _ f: SavedFrame, maxTan: Float) {
        let w = f.dw, h = f.dh
        guard w > 2, h > 2, z.count == w * h else { return }
        let src = z
        let fx = Float(f.fx)
        for y in 1..<(h - 1) {
            for x in 1..<(w - 1) {
                let i = y * w + x
                let d = src[i]
                if d <= 0 { continue }
                let a = src[i - w - 1], b = src[i - w], c = src[i - w + 1]
                let l = src[i - 1], r = src[i + 1]
                let e = src[i + w - 1], g = src[i + w], k = src[i + w + 1]
                if a <= 0 || b <= 0 || c <= 0 || l <= 0 || r <= 0 || e <= 0 || g <= 0 || k <= 0 { continue }
                let gx = ((c + 2 * r + k) - (a + 2 * l + e)) / 8
                let gy = ((e + 2 * g + k) - (a + 2 * b + c)) / 8
                if (gx * gx + gy * gy).squareRoot() * fx / d > maxTan { z[i] = 0 }
            }
        }
    }

    /// Promedia cada lectura con sus vecinas que están casi a la misma distancia (3×3): quita el grano del LiDAR
    /// sin redondear las orillas.
    private static func soften(_ z: inout [Float], _ f: SavedFrame) {
        let w = f.dw, h = f.dh
        guard w > 2, h > 2, z.count == w * h else { return }
        let src = z
        for y in 1..<(h - 1) {
            for x in 1..<(w - 1) {
                let i = y * w + x
                let d = src[i]
                if d <= 0 { continue }
                var sum: Float = 0, total: Float = 0
                for dy in -1...1 {
                    for dx in -1...1 {
                        let q = src[i + dy * w + dx]
                        if q > 0 && abs(q - d) < 0.006 {
                            let k: Float = (dx == 0 ? 2 : 1) * (dy == 0 ? 2 : 1)
                            sum += q * k
                            total += k
                        }
                    }
                }
                z[i] = sum / total
            }
        }
    }

    /// Puntos de la profundidad (en el mundo) que caen dentro de alguna caja.
    private static func pointsInside(_ f: SavedFrame, _ z: [Float], boxes: [CropBox], step: Int) -> [SIMD3<Float>] {
        let pose = Pose(f)
        let fx = Float(f.fx), fy = Float(f.fy), cx = Float(f.cx), cy = Float(f.cy)
        var out: [SIMD3<Float>] = []
        var v = 0
        while v < f.dh {
            var u = 0
            while u < f.dw {
                let d = z[v * f.dw + u]
                if d > 0 {
                    let p = pose.toWorld(SIMD3<Float>((Float(u) - cx) / fx * d, -(Float(v) - cy) / fy * d, -d))
                    if ObjectCrop.contains(boxes, p, margin: 0.004) { out.append(p) }
                }
                u += step
            }
            v += step
        }
        return out
    }

    /// Posición de una toma: ejes de la cámara en el mundo (x derecha, y arriba, z atrás) y su lugar.
    private struct Pose {
        var x: SIMD3<Float>
        var y: SIMD3<Float>
        var z: SIMD3<Float>
        var t: SIMD3<Float>

        init(_ f: SavedFrame) {
            x = SIMD3<Float>(Float(f.c0.x), Float(f.c0.y), Float(f.c0.z))
            y = SIMD3<Float>(Float(f.c1.x), Float(f.c1.y), Float(f.c1.z))
            z = SIMD3<Float>(Float(f.c2.x), Float(f.c2.y), Float(f.c2.z))
            t = SIMD3<Float>(Float(f.t.x), Float(f.t.y), Float(f.t.z))
        }

        @inline(__always) func toCamera(_ p: SIMD3<Float>) -> SIMD3<Float> {
            let q = p - t
            return SIMD3<Float>(dot(x, q), dot(y, q), dot(z, q))
        }

        @inline(__always) func toWorld(_ p: SIMD3<Float>) -> SIMD3<Float> {
            return x * p.x + y * p.y + z * p.z + t
        }
    }

    // MARK: Acomodo de las tomas

    /// Corrección chica de una toma: giro (filas de la matriz) y desplazamiento alrededor del centro del objeto.
    private struct Rigid {
        var r0 = SIMD3<Float>(1, 0, 0)
        var r1 = SIMD3<Float>(0, 1, 0)
        var r2 = SIMD3<Float>(0, 0, 1)
        var t = SIMD3<Float>(repeating: 0)

        @inline(__always) func rotate(_ p: SIMD3<Float>) -> SIMD3<Float> {
            return SIMD3<Float>(dot(r0, p), dot(r1, p), dot(r2, p))
        }
    }

    /// Lectura interpolada del volumen: distancia con signo a la superficie y hacia dónde crece.
    private struct Sampler {
        let voxel: Float
        let trunc: Float
        let blocks: [Int64: Int32]
        let tsdf: [Float]
        let weight: [UInt8]
        private var lastKey: Int64 = Int64.min
        private var lastBlock: Int32 = -1

        init(_ v: TSDFVolume) {
            voxel = v.voxel
            trunc = v.trunc
            blocks = v.blockIndex
            tsdf = v.tsdf
            weight = v.weight
        }

        @inline(__always) private mutating func value(_ x: Int, _ y: Int, _ z: Int) -> Float? {
            let bx = x >> 3, by = y >> 3, bz = z >> 3
            let key = TSDFVolume.blockKey(bx, by, bz)
            if key != lastKey {
                lastKey = key
                lastBlock = blocks[key] ?? -1
            }
            if lastBlock < 0 { return nil }
            let i = Int(lastBlock) * TSDFVolume.bs3 + ((z & 7) * 8 + (y & 7)) * 8 + (x & 7)
            if weight[i] < 2 { return nil }
            return tsdf[i]
        }

        mutating func distance(_ p: SIMD3<Float>) -> (d: Float, gradient: SIMD3<Float>)? {
            let g = p / voxel
            let fx = g.x.rounded(.down), fy = g.y.rounded(.down), fz = g.z.rounded(.down)
            let x = Int(fx), y = Int(fy), z = Int(fz)
            let a = g.x - fx, b = g.y - fy, c = g.z - fz
            guard let v000 = value(x, y, z), let v100 = value(x + 1, y, z),
                  let v010 = value(x, y + 1, z), let v110 = value(x + 1, y + 1, z),
                  let v001 = value(x, y, z + 1), let v101 = value(x + 1, y, z + 1),
                  let v011 = value(x, y + 1, z + 1), let v111 = value(x + 1, y + 1, z + 1) else { return nil }
            let x00 = v000 + (v100 - v000) * a, x10 = v010 + (v110 - v010) * a
            let x01 = v001 + (v101 - v001) * a, x11 = v011 + (v111 - v011) * a
            let y0 = x00 + (x10 - x00) * b, y1 = x01 + (x11 - x01) * b
            let value = y0 + (y1 - y0) * c
            if abs(value) > 0.9 { return nil }
            let gx0 = (v100 - v000) * (1 - b) + (v110 - v010) * b
            let gx1 = (v101 - v001) * (1 - b) + (v111 - v011) * b
            let gy0 = x10 - x00, gy1 = x11 - x01
            let gradient = SIMD3<Float>(gx0 * (1 - c) + gx1 * c, gy0 * (1 - c) + gy1 * c, y1 - y0) * (trunc / voxel)
            return (value * trunc, gradient)
        }
    }

    /// Gauss-Newton: gira y mueve los puntos de una toma hasta que queden sobre la superficie que ven todas.
    /// Lo que la forma no sujeta (una esfera que gira) se queda donde estaba.
    private static func align(_ points: [SIMD3<Float>], to sampler: inout Sampler, center: SIMD3<Float>) -> Rigid? {
        if points.count < 200 { return nil }
        var fix = Rigid()
        var total = SIMD3<Float>(repeating: 0)      // giro acumulado (para limitarlo)
        for _ in 0..<5 {
            var H = [Double](repeating: 0, count: 36)
            var g = [Double](repeating: 0, count: 6)
            var n = 0
            for p0 in points {
                let q = fix.rotate(p0 - center) + fix.t
                guard let s = sampler.distance(center + q) else { continue }
                let c = cross(q, s.gradient)
                let J: [Double] = [Double(c.x), Double(c.y), Double(c.z),
                                   Double(s.gradient.x), Double(s.gradient.y), Double(s.gradient.z)]
                let w = abs(s.d) <= 0.003 ? 1.0 : 0.003 / Double(abs(s.d))       // Huber: lo raro pesa menos
                for i in 0..<6 {
                    g[i] += w * J[i] * Double(s.d)
                    for j in i..<6 { H[i * 6 + j] += w * J[i] * J[j] }
                }
                n += 1
            }
            if n < 200 { return nil }
            for i in 0..<6 {
                for j in 0..<i { H[i * 6 + j] = H[j * 6 + i] }
                H[i * 6 + i] += Double(n) * (i < 3 ? 0.0002 : 0.02)       // freno: sin forma que sujete, no se mueve
            }
            guard let d = solve(H, g.map { -$0 }) else { return nil }
            let w = SIMD3<Float>(Float(d[0]), Float(d[1]), Float(d[2]))
            let dt = SIMD3<Float>(Float(d[3]), Float(d[4]), Float(d[5]))
            let step = rotation(w)
            var next = Rigid()
            next.r0 = step.r0.x * fix.r0 + step.r0.y * fix.r1 + step.r0.z * fix.r2
            next.r1 = step.r1.x * fix.r0 + step.r1.y * fix.r1 + step.r1.z * fix.r2
            next.r2 = step.r2.x * fix.r0 + step.r2.y * fix.r1 + step.r2.z * fix.r2
            next.t = step.rotate(fix.t) + dt
            fix = next
            total += w
            if length(dt) < 0.0002 && length(w) < 0.0005 { break }
        }
        // una corrección grande no es deriva: mejor dejar la toma como la dio ARKit
        if length(fix.t) > 0.015 || length(total) > 0.035 { return nil }
        return fix
    }

    private static func rotation(_ w: SIMD3<Float>) -> Rigid {
        var out = Rigid()
        let a = length(w)
        if a < 1e-9 { return out }
        let k = w / a
        let s = sin(a), c = cos(a), v = 1 - cos(a)
        out.r0 = SIMD3<Float>(c + k.x * k.x * v, k.x * k.y * v - k.z * s, k.x * k.z * v + k.y * s)
        out.r1 = SIMD3<Float>(k.y * k.x * v + k.z * s, c + k.y * k.y * v, k.y * k.z * v - k.x * s)
        out.r2 = SIMD3<Float>(k.z * k.x * v - k.y * s, k.z * k.y * v + k.x * s, c + k.z * k.z * v)
        return out
    }

    private static func moved(_ f: SavedFrame, by fix: Rigid, center: SIMD3<Float>) -> SavedFrame {
        var out = f
        let pose = Pose(f)
        func d(_ p: SIMD3<Float>) -> SIMD3<Double> { return SIMD3<Double>(Double(p.x), Double(p.y), Double(p.z)) }
        out.c0 = d(fix.rotate(pose.x))
        out.c1 = d(fix.rotate(pose.y))
        out.c2 = d(fix.rotate(pose.z))
        out.t = d(center + fix.rotate(pose.t - center) + fix.t)
        return out
    }

    /// Resuelve A·x = b (6×6) por eliminación con pivoteo.
    private static func solve(_ A: [Double], _ b: [Double]) -> [Double]? {
        var M = A
        var v = b
        let n = 6
        for col in 0..<n {
            var pivot = col
            for r in (col + 1)..<n where abs(M[r * n + col]) > abs(M[pivot * n + col]) { pivot = r }
            if abs(M[pivot * n + col]) < 1e-12 { return nil }
            if pivot != col {
                for k in 0..<n { M.swapAt(col * n + k, pivot * n + k) }
                v.swapAt(col, pivot)
            }
            for r in (col + 1)..<n {
                let f = M[r * n + col] / M[col * n + col]
                for k in col..<n { M[r * n + k] -= f * M[col * n + k] }
                v[r] -= f * v[col]
            }
        }
        var x = [Double](repeating: 0, count: n)
        for r in stride(from: n - 1, through: 0, by: -1) {
            var s = v[r]
            for k in (r + 1)..<n { s -= M[r * n + k] * x[k] }
            x[r] = s / M[r * n + r]
        }
        return x
    }

    // MARK: Superficie y puntos

    /// Alisado de Taubin: quita el escalonado del vóxel sin encoger la pieza.
    private static func smooth(_ mesh: inout TriMesh, iterations: Int) {
        let n = mesh.vertices.count
        var sum = [SIMD3<Float>](repeating: .zero, count: n)
        var deg = [Float](repeating: 0, count: n)
        for it in 0..<iterations {
            let factor: Float = it % 2 == 0 ? 0.5 : -0.53
            for i in 0..<n { sum[i] = .zero; deg[i] = 0 }
            var t = 0
            while t + 2 < mesh.triangles.count {
                let a = Int(mesh.triangles[t]), b = Int(mesh.triangles[t + 1]), c = Int(mesh.triangles[t + 2])
                t += 3
                sum[a] += mesh.vertices[b] + mesh.vertices[c]; deg[a] += 2
                sum[b] += mesh.vertices[a] + mesh.vertices[c]; deg[b] += 2
                sum[c] += mesh.vertices[a] + mesh.vertices[b]; deg[c] += 2
            }
            for i in 0..<n where deg[i] > 0 {
                mesh.vertices[i] += (sum[i] / deg[i] - mesh.vertices[i]) * factor
            }
        }
    }

    /// Puntos repartidos parejo (sucesión de baja discrepancia) con la normal de la superficie en cada uno.
    private static func sample(_ mesh: TriMesh, spacing: Float, maxPoints: Int)
        -> (points: [SIMD3<Float>], normals: [SIMD3<Float>], spacing: Float) {
        var vn = [SIMD3<Float>](repeating: .zero, count: mesh.vertices.count)
        var area: Float = 0
        var t = 0
        while t + 2 < mesh.triangles.count {
            let a = Int(mesh.triangles[t]), b = Int(mesh.triangles[t + 1]), c = Int(mesh.triangles[t + 2])
            t += 3
            let n = cross(mesh.vertices[b] - mesh.vertices[a], mesh.vertices[c] - mesh.vertices[a])
            vn[a] += n; vn[b] += n; vn[c] += n
            area += length(n) * 0.5
        }
        let s = Swift.max(spacing, (area / Float(Swift.max(maxPoints, 1))).squareRoot())
        let expected = Int(area / (s * s)) + 16
        var points: [SIMD3<Float>] = []
        var normals: [SIMD3<Float>] = []
        points.reserveCapacity(expected)
        normals.reserveCapacity(expected)
        var owed: Float = 0.5
        var r1: Float = 0.5, r2: Float = 0.5
        t = 0
        while t + 2 < mesh.triangles.count {
            let a = Int(mesh.triangles[t]), b = Int(mesh.triangles[t + 1]), c = Int(mesh.triangles[t + 2])
            t += 3
            let pa = mesh.vertices[a], pb = mesh.vertices[b], pc = mesh.vertices[c]
            owed += length(cross(pb - pa, pc - pa)) * 0.5 / (s * s)
            while owed >= 1 {
                owed -= 1
                r1 += 0.7548777; if r1 >= 1 { r1 -= 1 }
                r2 += 0.5698403; if r2 >= 1 { r2 -= 1 }
                let q = r1.squareRoot()
                let wa = 1 - q, wb = q * (1 - r2), wc = q * r2
                points.append(pa * wa + pb * wb + pc * wc)
                let n = vn[a] * wa + vn[b] * wb + vn[c] * wc
                let l = length(n)
                normals.append(l > 0 ? n / l : SIMD3<Float>(0, 1, 0))
            }
        }
        return (points, normals, s)
    }

    // MARK: Color

    /// Luminancia de una foto a la mitad y a la cuarta parte: para acomodarla sin gastar memoria en la original.
    private struct Gray {
        var w: Int
        var h: Int
        var v: [Float]

        init(_ p: Photo, step: Int) {
            w = p.width / step
            h = p.height / step
            var out = [Float](repeating: 0, count: w * h)
            let bpp = p.bytesPerPixel, W = p.width
            let half = Swift.max(step / 2, 1)
            p.data.withUnsafeBufferPointer { d in
                for y in 0..<(p.height / step) {
                    for x in 0..<(p.width / step) {
                        var sum = 0
                        for dy in 0..<2 {
                            for dx in 0..<2 {
                                let o = ((y * step + dy * half) * W + x * step + dx * half) * bpp
                                sum += Int(d[o]) * 77 + Int(d[o + 1]) * 150 + Int(d[o + 2]) * 29
                            }
                        }
                        out[y * (p.width / step) + x] = Float(sum) / (4 * 256)
                    }
                }
            }
            v = out
        }

        /// Valor y pendiente (por píxel de esta imagen) en un punto, o nil si cae en la orilla.
        @inline(__always) func sample(_ x: Float, _ y: Float) -> (Float, Float, Float)? {
            if !(x >= 1 && y >= 1 && x < Float(w - 2) && y < Float(h - 2)) { return nil }
            let ix = Int(x), iy = Int(y)
            let a = x - Float(ix), b = y - Float(iy)
            let o = iy * w + ix
            let v00 = v[o], v10 = v[o + 1], v01 = v[o + w], v11 = v[o + w + 1]
            let value = (v00 * (1 - a) + v10 * a) * (1 - b) + (v01 * (1 - a) + v11 * a) * b
            let gx = (v10 - v00) * (1 - b) + (v11 - v01) * b
            let gy = (v01 - v00) * (1 - a) + (v11 - v10) * a
            return (value, gx, gy)
        }
    }

    /// Mueve la foto unos píxeles hasta que calce con lo ya pintado (lo que queda de error de posición), de grueso a fino.
    private static func shift(_ photo: Photo, _ u: [Float], _ v: [Float], _ target: [Float], gain: Float) -> SIMD2<Float> {
        var d = SIMD2<Float>(0, 0)
        if target.count < 400 { return d }
        for step in [4, 2] {
            let gray = Gray(photo, step: step)
            let k = 1 / Float(step)
            for _ in 0..<6 {
                var hxx: Float = 0, hxy: Float = 0, hyy: Float = 0, bx: Float = 0, by: Float = 0
                for i in 0..<target.count {
                    guard let s = gray.sample((u[i] + d.x + 0.5) * k - 0.5, (v[i] + d.y + 0.5) * k - 0.5) else { continue }
                    let r = s.0 * gain - target[i]
                    let w: Float = abs(r) <= 20 ? 1 : 20 / abs(r)
                    let gx = s.1 * gain, gy = s.2 * gain
                    hxx += w * gx * gx; hxy += w * gx * gy; hyy += w * gy * gy
                    bx += w * gx * r; by += w * gy * r
                }
                let damp = 0.02 * (hxx + hyy) + 1
                hxx += damp; hyy += damp
                let det = hxx * hyy - hxy * hxy
                if det <= 0 { break }
                let mx = -(hyy * bx - hxy * by) / det * Float(step)
                let my = -(hxx * by - hxy * bx) / det * Float(step)
                d += SIMD2<Float>(Swift.max(-4, Swift.min(4, mx)), Swift.max(-4, Swift.min(4, my)))
                if abs(mx) + abs(my) < 0.2 { break }
            }
        }
        // mucho más que eso ya no es error de posición: mejor como venía
        return abs(d.x) > 14 || abs(d.y) > 14 ? SIMD2<Float>(0, 0) : d
    }

    /// Color de cada punto: de las dos fotos que mejor lo ven (de frente, de cerca y sin nada enfrente). Antes de pintar,
    /// cada foto se acomoda unos píxeles y se empareja su brillo con lo ya pintado (la cámara ajusta la exposición sola).
    /// nil = ninguna foto lo vio.
    private static func colorize(_ points: [SIMD3<Float>], _ normals: [SIMD3<Float>], views: [Take],
                                 loadPhoto: (URL) -> Photo?, progress: (Double) -> Void,
                                 isCancelled: () -> Bool) throws -> [SIMD3<UInt8>?] {
        let count = points.count
        var w1 = [Float](repeating: 0, count: count), w2 = w1
        var c1 = [SIMD3<Float>](repeating: .zero, count: count), c2 = c1
        let zw = 384, zh = 288
        var zbuf = [Float](repeating: 0, count: zw * zh)
        var seen: [(i: Int32, u: Float, v: Float, w: Float)] = []
        var us: [Float] = [], vs: [Float] = [], targets: [Float] = []
        var used = 0
        for (k, view) in views.enumerated() {
            if isCancelled() { throw Cancelled() }
            progress(Double(k) / Double(views.count))
            guard let photo = loadPhoto(view.photo), photo.width > 64, photo.height > 64,
                  photo.data.count >= photo.width * photo.height * photo.bytesPerPixel else { continue }
            let f = view.frame
            let pose = Pose(f)
            let W = photo.width, H = photo.height
            // cámara a la resolución de la foto, y la misma para la imagen de profundidad propia (384×288)
            let sx = Float(W) / Float(f.dw), sy = Float(H) / Float(f.dh)
            let fx = Float(f.fx) * sx, fy = Float(f.fy) * sy
            let cx = (Float(f.cx) + 0.5) * sx - 0.5, cy = (Float(f.cy) + 0.5) * sy - 0.5
            let kx = Float(zw) / Float(W), ky = Float(zh) / Float(H)

            // lo más cercano en cada píxel: lo que queda detrás no se ve en esta foto
            for i in 0..<zbuf.count { zbuf[i] = .greatestFiniteMagnitude }
            for p in points {
                let q = pose.toCamera(p)
                let d = -q.z
                if d < 0.08 { continue }
                let u = (fx * q.x / d + cx) * kx, v = (-fy * q.y / d + cy) * ky
                if !(u >= 0 && v >= 0 && u < Float(zw - 1) && v < Float(zh - 1)) { continue }
                let o = Int(v) * zw + Int(u)
                if d < zbuf[o] { zbuf[o] = d }
                if d < zbuf[o + 1] { zbuf[o + 1] = d }
                if d < zbuf[o + zw] { zbuf[o + zw] = d }
                if d < zbuf[o + zw + 1] { zbuf[o + zw + 1] = d }
            }

            seen.removeAll(keepingCapacity: true)
            let margin: Float = 20
            for i in 0..<count {
                let p = points[i]
                let q = pose.toCamera(p)
                let d = -q.z
                if d < 0.08 { continue }
                let u = fx * q.x / d + cx, v = -fy * q.y / d + cy
                if !(u >= margin && v >= margin && u < Float(W) - margin && v < Float(H) - margin) { continue }
                if d > zbuf[Int(v * ky) * zw + Int(u * kx)] + 0.006 { continue }      // tapado por el propio objeto
                let toCam = pose.t - p
                let cosine = dot(normals[i], toCam) / length(toCam)
                if cosine < 0.2 { continue }
                let du = Int((u + 0.5) / sx), dv = Int((v + 0.5) / sy)
                if du >= 0 && dv >= 0 && du < f.dw && dv < f.dh {
                    let z = view.depth[dv * f.dw + du]
                    if z > 0 && z < d - 0.02 { continue }                              // una mano u otra cosa enfrente
                }
                let edge = Swift.min(1, Swift.min(u, v, Float(W) - u, Float(H) - v) / (0.08 * Float(W)))
                let c2c = cosine * cosine
                let c4 = c2c * c2c
                seen.append((Int32(i), u, v, c4 * c4 * edge / (d * d)))
            }
            if seen.isEmpty { continue }

            // lo ya pintado que esta foto también ve sirve para acomodarla y emparejar su brillo
            us.removeAll(keepingCapacity: true); vs.removeAll(keepingCapacity: true); targets.removeAll(keepingCapacity: true)
            var ref = SIMD2<Double>(0, 0)
            var painted = 0
            for s in seen where w1[Int(s.i)] > 0 { painted += 1 }
            let every = Swift.max(1, painted / 6000)
            var n = 0
            photo.data.withUnsafeBufferPointer { data in
                let bpp = photo.bytesPerPixel
                for s in seen where w1[Int(s.i)] > 0 {
                    n += 1
                    if n % every != 0 { continue }
                    let o = (Int(s.v) * W + Int(s.u)) * bpp
                    let target = luma(c1[Int(s.i)])
                    ref.x += Double(target)
                    ref.y += Double(luma(SIMD3<Float>(Float(data[o]), Float(data[o + 1]), Float(data[o + 2]))))
                    us.append(s.u); vs.append(s.v); targets.append(target)
                }
            }
            let gain = ref.y > 2000 ? Float(Swift.min(1.25, Swift.max(0.8, ref.x / ref.y))) : 1
            let move = shift(photo, us, vs, targets, gain: gain)

            photo.data.withUnsafeBufferPointer { data in
                let bpp = photo.bytesPerPixel
                @inline(__always) func pixel(_ u: Int, _ v: Int) -> SIMD3<Float> {
                    let o = (v * W + u) * bpp
                    return SIMD3<Float>(Float(data[o]), Float(data[o + 1]), Float(data[o + 2]))
                }
                for s in seen {
                    let i = Int(s.i)
                    if s.w <= w2[i] { continue }
                    let u = s.u + move.x, v = s.v + move.y
                    let iu = Int(u), iv = Int(v)
                    let a = u - Float(iu), b = v - Float(iv)
                    let top = pixel(iu, iv) * (1 - a) + pixel(iu + 1, iv) * a
                    let bottom = pixel(iu, iv + 1) * (1 - a) + pixel(iu + 1, iv + 1) * a
                    let c = (top * (1 - b) + bottom * b) * gain
                    if s.w > w1[i] {
                        w2[i] = w1[i]; c2[i] = c1[i]
                        w1[i] = s.w; c1[i] = c
                    } else {
                        w2[i] = s.w; c2[i] = c
                    }
                }
            }
            used += 1
        }
        progress(1)
        if used == 0 { throw Failure.fewViews }
        var out = [SIMD3<UInt8>?](repeating: nil, count: count)
        for i in 0..<count where w1[i] > 0 {
            // casi todo de la mejor foto (así se lee un rótulo) y un poco de la segunda para que no se vea el cambio
            let a = w1[i] * w1[i], b = w2[i] * w2[i]
            let c = a + b > 0 ? (c1[i] * a + c2[i] * b) / (a + b) : c1[i]
            out[i] = SIMD3<UInt8>(UInt8(Swift.min(255, Swift.max(0, c.x.rounded()))),
                                  UInt8(Swift.min(255, Swift.max(0, c.y.rounded()))),
                                  UInt8(Swift.min(255, Swift.max(0, c.z.rounded()))))
        }
        return out
    }

    // MARK: Archivos

    /// Foto como bytes RGBA, sin girar (la orientación del sensor, la misma de los intrínsecos).
    static func loadPhoto(_ url: URL) -> Photo? {
        #if canImport(ImageIO)
        return autoreleasepool { () -> Photo? in
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
                  let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
                  let space = CGColorSpace(name: CGColorSpace.sRGB) else { return nil }
            let w = image.width, h = image.height
            var data = [UInt8](repeating: 0, count: w * h * 4)
            let drawn = data.withUnsafeMutableBytes { buffer -> Bool in
                guard let context = CGContext(data: buffer.baseAddress, width: w, height: h, bitsPerComponent: 8,
                                              bytesPerRow: w * 4, space: space,
                                              bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
                context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
                return true
            }
            return drawn ? Photo(width: w, height: h, bytesPerPixel: 4, data: data) : nil
        }
        #else
        return nil
        #endif
    }

    /// PLY binario (x, y, z en metros + color), como el que guarda la app con «Guardar».
    static func writePLY(_ cloud: Cloud, to url: URL) throws {
        let n = cloud.count
        let header = """
        ply
        format binary_little_endian 1.0
        comment Levanta detail cloud, units meters, Y up
        comment spacing \(cloud.spacing)
        element vertex \(n)
        property float x
        property float y
        property float z
        property uchar red
        property uchar green
        property uchar blue
        end_header

        """
        var data = Data(header.utf8)
        var body = [UInt8](repeating: 0, count: n * 15)
        body.withUnsafeMutableBytes { out in
            var o = 0
            for i in 0..<n {
                let p = cloud.points[i]
                for value in [p.x, p.y, p.z] {
                    out.storeBytes(of: value.bitPattern.littleEndian, toByteOffset: o, as: UInt32.self)
                    o += 4
                }
                out[o] = cloud.colors[i * 3]
                out[o + 1] = cloud.colors[i * 3 + 1]
                out[o + 2] = cloud.colors[i * 3 + 2]
                o += 3
            }
        }
        data.append(contentsOf: body)
        try data.write(to: url, options: .atomic)
    }

    /// Lee un PLY de los que guarda esta app (binario, x y z float + red green blue uchar). nil si es otra cosa.
    static func readPLY(_ url: URL, maxPoints: Int = Int.max) -> Cloud? {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe),
              let end = data.range(of: Data("end_header\n".utf8)),
              let header = String(data: data.subdata(in: data.startIndex..<end.upperBound), encoding: .utf8),
              header.hasPrefix("ply\nformat binary_little_endian") else { return nil }
        var n = 0
        var spacing: Float = 0
        var properties: [String] = []
        for line in header.split(separator: "\n") {
            let parts = line.split(separator: " ")
            if parts.count == 3 && parts[0] == "comment" && parts[1] == "spacing" { spacing = Float(parts[2]) ?? 0 }
            if parts.count == 3 && parts[0] == "element" && parts[1] == "vertex" { n = Int(parts[2]) ?? 0 }
            if parts.count == 3 && parts[0] == "property" { properties.append(parts[1] + " " + parts[2]) }
        }
        let expected = ["float x", "float y", "float z", "uchar red", "uchar green", "uchar blue"]
        let start = end.upperBound - data.startIndex
        guard n > 0, n < 30_000_000, properties == expected, data.count - start >= n * 15 else { return nil }
        // una nube de un cuarto entero trae millones de puntos: para verla en el iPhone se toma uno de cada tantos
        let limit = max(1, maxPoints)
        let step = n <= limit ? 1 : (n - 1) / limit + 1          // (sin sumar a Int.max: se desbordaba)
        let m = (n + step - 1) / step
        var cloud = Cloud()
        cloud.total = n
        // con menos puntos, la separación entre ellos crece
        cloud.spacing = spacing.isFinite && spacing > 0 && spacing < 0.05 ? spacing * Float(step).squareRoot() : 0
        cloud.points = [SIMD3<Float>](repeating: .zero, count: m)
        cloud.colors = [UInt8](repeating: 0, count: m * 3)
        data.withUnsafeBytes { raw in
            for i in 0..<m {
                let o = start + i * step * 15
                var p = SIMD3<Float>(repeating: 0)
                for k in 0..<3 {
                    let bits = raw.loadUnaligned(fromByteOffset: o + k * 4, as: UInt32.self)
                    p[k] = Float(bitPattern: UInt32(littleEndian: bits))
                }
                cloud.points[i] = p
                for k in 0..<3 { cloud.colors[i * 3 + k] = raw[o + 12 + k] }
            }
        }
        return cloud
    }

    // MARK: Vectores (sin `simd`, como MeshSimplifier, para probar fuera del iPhone)

    @inline(__always) private static func dot(_ a: SIMD3<Float>, _ b: SIMD3<Float>) -> Float {
        return a.x * b.x + a.y * b.y + a.z * b.z
    }

    @inline(__always) private static func cross(_ a: SIMD3<Float>, _ b: SIMD3<Float>) -> SIMD3<Float> {
        return SIMD3<Float>(a.y * b.z - a.z * b.y, a.z * b.x - a.x * b.z, a.x * b.y - a.y * b.x)
    }

    @inline(__always) private static func length(_ a: SIMD3<Float>) -> Float {
        return dot(a, a).squareRoot()
    }

    @inline(__always) private static func luma(_ c: SIMD3<Float>) -> Float {
        return 0.299 * c.x + 0.587 * c.y + 0.114 * c.z
    }
}
