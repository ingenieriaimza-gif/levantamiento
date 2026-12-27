import Foundation

// MARK: - Cuadros guardados por la app (carpeta RGBD_…)

/// Un cuadro RGB-D grabado en el iPhone: solo lo necesario para el modelo (posición, cámara y profundidad).
struct SavedFrame {
    var index: Int
    /// Ejes de la cámara en el mundo (columnas de la matriz cámara→mundo de ARKit) y su posición.
    var c0: SIMD3<Double>
    var c1: SIMD3<Double>
    var c2: SIMD3<Double>
    var t: SIMD3<Double>
    /// Intrínsecos a la resolución del mapa de profundidad.
    var fx: Double
    var fy: Double
    var cx: Double
    var cy: Double
    var dw: Int
    var dh: Int
    var depthURL: URL
    var confURL: URL
}

enum FrameStore {

    /// Lee frames.jsonl y meta.json de una carpeta RGBD_… (formato de KeyframeRecorder).
    static func load(directory: URL) throws -> [SavedFrame] {
        let metaURL = directory.appendingPathComponent("meta.json")
        var dw = 256
        var dh = 192
        if let data = try? Data(contentsOf: metaURL),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let v = (obj["depthWidth"] as? NSNumber)?.intValue, v > 0 { dw = v }
            if let v = (obj["depthHeight"] as? NSNumber)?.intValue, v > 0 { dh = v }
        }
        let text = try String(contentsOf: directory.appendingPathComponent("frames.jsonl"), encoding: .utf8)
        let framesDir = directory.appendingPathComponent("frames", isDirectory: true)
        var out: [SavedFrame] = []
        for line in text.split(separator: "\n") {
            guard let data = line.data(using: .utf8),
                  let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let i = (obj["i"] as? NSNumber)?.intValue,
                  let Tn = obj["T"] as? [NSNumber], Tn.count == 16,
                  let fx = (obj["fx"] as? NSNumber)?.doubleValue,
                  let fy = (obj["fy"] as? NSNumber)?.doubleValue,
                  let cx = (obj["cx"] as? NSNumber)?.doubleValue,
                  let cy = (obj["cy"] as? NSNumber)?.doubleValue,
                  let w = (obj["w"] as? NSNumber)?.doubleValue, w > 0,
                  let h = (obj["h"] as? NSNumber)?.doubleValue, h > 0 else { continue }
            let T = Tn.map { $0.doubleValue }
            let sx = Double(dw) / w
            let sy = Double(dh) / h
            let name = String(format: "%06d", i)
            out.append(SavedFrame(
                index: i,
                c0: SIMD3<Double>(T[0], T[1], T[2]),
                c1: SIMD3<Double>(T[4], T[5], T[6]),
                c2: SIMD3<Double>(T[8], T[9], T[10]),
                t: SIMD3<Double>(T[12], T[13], T[14]),
                fx: fx * sx, fy: fy * sy,
                cx: (cx + 0.5) * sx - 0.5, cy: (cy + 0.5) * sy - 0.5,
                dw: dw, dh: dh,
                depthURL: framesDir.appendingPathComponent(name + ".depth"),
                confURL: framesDir.appendingPathComponent(name + ".conf")))
        }
        return out
    }

    /// Profundidad en metros (0 = sin dato), ya filtrada: solo confianza alta, rango útil y sin bordes de refilón.
    static func readDepth(_ f: SavedFrame, maxDepth: Float = 3.0, minDepth: Float = 0.15,
                          minConf: UInt8 = 2, maxTan: Float = 2.5) -> [Float]? {
        let n = f.dw * f.dh
        guard let dData = try? Data(contentsOf: f.depthURL), dData.count == n * 2 else { return nil }
        let d = [UInt8](dData)
        var conf: [UInt8]? = nil
        if let cData = try? Data(contentsOf: f.confURL), cData.count == n { conf = [UInt8](cData) }
        var z = [Float](repeating: 0, count: n)
        for i in 0..<n {
            let mm = UInt16(d[2 * i]) | (UInt16(d[2 * i + 1]) << 8)
            if mm == 0 { continue }
            if let c = conf, c[i] < minConf { continue }
            let m = Float(mm) / 1000.0
            if m < minDepth || m > maxDepth { continue }
            z[i] = m
        }
        // Bordes de refilón: la profundidad cambia demasiado de un píxel al siguiente (puntos "volando")
        var bad = [Bool](repeating: false, count: n)
        let fxf = Float(f.fx)
        for y in 0..<f.dh {
            for x in 0..<f.dw {
                let i = y * f.dw + x
                let a = z[i]
                if a <= 0 { continue }
                let lim = maxTan * a / fxf
                if x + 1 < f.dw {
                    let b = z[i + 1]
                    if b > 0 && abs(b - a) > lim { bad[i] = true; bad[i + 1] = true }
                }
                if y + 1 < f.dh {
                    let b = z[i + f.dw]
                    if b > 0 && abs(b - a) > lim { bad[i] = true; bad[i + f.dw] = true }
                }
            }
        }
        for i in 0..<n where bad[i] { z[i] = 0 }
        return z
    }
}

// MARK: - TSDF disperso

/// Volumen de distancia con signo truncada (TSDF) en bloques de 8×8×8 vóxeles que solo existen cerca de las superficies.
/// Positivo = espacio libre (del lado de la cámara), negativo = detrás de la superficie.
final class TSDFVolume {
    static let bs = 8
    static let bs3 = 512

    let voxel: Float
    let trunc: Float
    private(set) var blockIndex: [Int64: Int32] = [:]
    private(set) var blockCoord: [SIMD3<Int32>] = []
    private(set) var tsdf: [Float] = []
    private(set) var weight: [UInt8] = []
    private var lastTouched: [Int32] = []
    private var frameStamp: Int32 = 0
    var blockCount: Int { return blockCoord.count }

    init(voxel: Float, truncVoxels: Float = 3.0) {
        self.voxel = voxel
        self.trunc = voxel * truncVoxels
    }

    func reserve(blocks: Int) {
        let n = Swift.max(16, blocks)
        blockIndex.reserveCapacity(n)
        blockCoord.reserveCapacity(n)
        tsdf.reserveCapacity(n * TSDFVolume.bs3)
        weight.reserveCapacity(n * TSDFVolume.bs3)
        lastTouched.reserveCapacity(n)
    }

    @inline(__always) static func blockKey(_ x: Int, _ y: Int, _ z: Int) -> Int64 {
        let off = 1 << 20
        return (Int64(x + off) << 42) | (Int64(y + off) << 21) | Int64(z + off)
    }

    private func allocBlock(_ key: Int64, _ x: Int, _ y: Int, _ z: Int) -> Int32 {
        let idx = Int32(blockCoord.count)
        blockIndex[key] = idx
        blockCoord.append(SIMD3<Int32>(Int32(x), Int32(y), Int32(z)))
        tsdf.append(contentsOf: repeatElement(Float(1.0), count: TSDFVolume.bs3))
        weight.append(contentsOf: repeatElement(UInt8(0), count: TSDFVolume.bs3))
        lastTouched.append(-1)
        return idx
    }

    /// Suma un cuadro de profundidad (metros, 0 = sin dato) al volumen.
    /// Con `crop` (cajas de objetos encuadrados) solo se reservan bloques para lo que cae dentro de alguna caja
    /// (agrandada `cropMargin`): el volumen queda del tamaño del objeto y se puede usar un vóxel mucho más fino.
    func integrate(depth z: [Float], frame f: SavedFrame, crop: [CropBox] = [], cropMargin: Float = 0.012) {
        frameStamp += 1
        let vd = Double(voxel)
        let td = Double(trunc)
        let blockSize = vd * Double(TSDFVolume.bs)

        // 1) Bloques que toca este cuadro: puntos a d−trunc, d y d+trunc de cada rayo (un píxel de cada 2)
        var touched: [Int32] = []
        var lastKey: Int64 = -1
        var lastIdx: Int32 = -1
        var y = 0
        while y < f.dh {
            var x = 0
            while x < f.dw {
                let zv = Double(z[y * f.dw + x])
                if zv > 0 {
                    let dirX = (Double(x) - f.cx) / f.fx
                    let dirY = -(Double(y) - f.cy) / f.fy
                    var wanted = true
                    if !crop.isEmpty {
                        // punto de la superficie en el mundo: solo cuenta si cae dentro de alguna caja
                        let sxc = dirX * zv, syc = dirY * zv, szc = -zv
                        let sx = f.c0.x * sxc + f.c1.x * syc + f.c2.x * szc + f.t.x
                        let sy = f.c0.y * sxc + f.c1.y * syc + f.c2.y * szc + f.t.y
                        let sz = f.c0.z * sxc + f.c1.z * syc + f.c2.z * szc + f.t.z
                        wanted = ObjectCrop.contains(crop, SIMD3<Float>(Float(sx), Float(sy), Float(sz)), margin: cropMargin)
                    }
                    if wanted {
                    for oi in 0..<3 {
                        let dd = Swift.max(zv + Double(oi - 1) * td, 0.05)
                        let cxp = dirX * dd, cyp = dirY * dd, czp = -dd
                        let px = f.c0.x * cxp + f.c1.x * cyp + f.c2.x * czp + f.t.x
                        let py = f.c0.y * cxp + f.c1.y * cyp + f.c2.y * czp + f.t.y
                        let pz = f.c0.z * cxp + f.c1.z * cyp + f.c2.z * czp + f.t.z
                        let bx = Int((px / blockSize).rounded(.down))
                        let by = Int((py / blockSize).rounded(.down))
                        let bz = Int((pz / blockSize).rounded(.down))
                        let key = TSDFVolume.blockKey(bx, by, bz)
                        let idx: Int32
                        if key == lastKey {
                            idx = lastIdx
                        } else if let found = blockIndex[key] {
                            idx = found
                        } else {
                            idx = allocBlock(key, bx, by, bz)
                        }
                        lastKey = key
                        lastIdx = idx
                        if lastTouched[Int(idx)] != frameStamp {
                            lastTouched[Int(idx)] = frameStamp
                            touched.append(idx)
                        }
                    }
                    }
                }
                x += 2
            }
            y += 2
        }
        if touched.isEmpty { return }

        // 2) Proyectar cada vóxel de esos bloques en la imagen de profundidad y promediar
        var tsdfL = tsdf
        tsdf = []
        var weightL = weight
        weight = []
        let bs = TSDFVolume.bs
        let dw = f.dw, dh = f.dh
        let fx = f.fx, fy = f.fy, cx = f.cx, cy = f.cy
        let truncF = trunc
        for bi in touched {
            let bc = blockCoord[Int(bi)]
            let gx0 = Double(Int(bc.x) * bs), gy0 = Double(Int(bc.y) * bs), gz0 = Double(Int(bc.z) * bs)
            let px = gx0 * vd - f.t.x
            let py = gy0 * vd - f.t.y
            let pz = gz0 * vd - f.t.z
            let X0 = f.c0.x * px + f.c0.y * py + f.c0.z * pz
            let Y0 = f.c1.x * px + f.c1.y * py + f.c1.z * pz
            let Z0 = f.c2.x * px + f.c2.y * py + f.c2.z * pz
            let dXx = f.c0.x * vd, dXy = f.c0.y * vd, dXz = f.c0.z * vd
            let dYx = f.c1.x * vd, dYy = f.c1.y * vd, dYz = f.c1.z * vd
            let dZx = f.c2.x * vd, dZy = f.c2.y * vd, dZz = f.c2.z * vd
            let base = Int(bi) * TSDFVolume.bs3
            for k in 0..<bs {
                let fk = Double(k)
                for j in 0..<bs {
                    let fj = Double(j)
                    for i in 0..<bs {
                        let fi = Double(i)
                        let X = X0 + dXx * fi + dXy * fj + dXz * fk
                        let Y = Y0 + dYx * fi + dYy * fj + dYz * fk
                        let Z = Z0 + dZx * fi + dZy * fj + dZz * fk
                        let d = -Z
                        if d < 0.05 { continue }
                        let inv = 1.0 / d
                        let u = fx * X * inv + cx
                        let v = -fy * Y * inv + cy
                        if u < -0.5 || v < -0.5 { continue }
                        let ui = Int(u + 0.5)
                        let vi = Int(v + 0.5)
                        if ui >= dw || vi >= dh { continue }
                        let zo = z[vi * dw + ui]
                        if zo <= 0 { continue }
                        let sdf = zo - Float(d)
                        if sdf < -truncF { continue }
                        let val = Swift.min(Float(1.0), sdf / truncF)
                        let idx = base + (k * bs + j) * bs + i
                        let w0 = weightL[idx]
                        let wf = Float(w0)
                        tsdfL[idx] = (tsdfL[idx] * wf + val) / (wf + 1.0)
                        if w0 < 255 { weightL[idx] = w0 + 1 }
                    }
                }
            }
        }
        tsdf = tsdfL
        weight = weightL
    }

    // MARK: Superficie (surface nets)

    @inline(__always) private static func cellKey(_ x: Int, _ y: Int, _ z: Int) -> Int64 {
        let off = 1 << 20
        return (Int64(x + off) << 42) | (Int64(y + off) << 21) | Int64(z + off)
    }

    /// Extrae la superficie (donde el TSDF cruza cero) como malla de triángulos, con las normales hacia el lado libre.
    /// Solo se crean triángulos donde los 8 vértices de la celda se vieron al menos `minWeight` veces.
    func extractSurface(minWeight: UInt8, isCancelled: (() -> Bool)? = nil) -> TriMesh {
        let bs = TSDFVolume.bs
        let ap = bs + 1                 // lado del "apron" (el bloque más una capa de los vecinos)
        var apronT = [Float](repeating: 1, count: ap * ap * ap)
        var apronW = [UInt8](repeating: 0, count: ap * ap * ap)
        var verts: [SIMD3<Float>] = []
        var cellMask: [UInt8] = []
        var cellG: [SIMD3<Int32>] = []
        var cellIndex: [Int64: Int32] = [:]

        // las 12 aristas de una celda: pares de esquinas que difieren en un solo eje (esquina = bit0 x, bit1 y, bit2 z)
        var edgeA: [Int] = []
        var edgeB: [Int] = []
        for ax in 0..<3 {
            for a in 0..<8 where (a >> ax) & 1 == 0 {
                edgeA.append(a)
                edgeB.append(a | (1 << ax))
            }
        }
        let cornerOffX: [Int] = [0, 1, 0, 1, 0, 1, 0, 1]
        let cornerOffY: [Int] = [0, 0, 1, 1, 0, 0, 1, 1]
        let cornerOffZ: [Int] = [0, 0, 0, 0, 1, 1, 1, 1]
        let vd = voxel

        for b in 0..<blockCoord.count {
            if b % 256 == 0, let c = isCancelled, c() { break }
            let bc = blockCoord[b]
            // llenar el apron con este bloque y los vecinos +x, +y, +z
            for dz in 0..<2 {
                for dy in 0..<2 {
                    for dx in 0..<2 {
                        let nb = blockIndex[TSDFVolume.blockKey(Int(bc.x) + dx, Int(bc.y) + dy, Int(bc.z) + dz)]
                        let nx = dx == 0 ? bs : 1
                        let ny = dy == 0 ? bs : 1
                        let nz = dz == 0 ? bs : 1
                        for z in 0..<nz {
                            for y in 0..<ny {
                                for x in 0..<nx {
                                    let ai = (dx * bs + x) + ap * ((dy * bs + y) + ap * (dz * bs + z))
                                    if let n = nb {
                                        let li = Int(n) * TSDFVolume.bs3 + x + bs * (y + bs * z)
                                        apronT[ai] = tsdf[li]
                                        apronW[ai] = weight[li]
                                    } else {
                                        apronT[ai] = 1
                                        apronW[ai] = 0
                                    }
                                }
                            }
                        }
                    }
                }
            }
            for k in 0..<bs {
                for j in 0..<bs {
                    for i in 0..<bs {
                        var mask = 0
                        var allSeen = true
                        for c in 0..<8 {
                            let ai = (i + cornerOffX[c]) + ap * ((j + cornerOffY[c]) + ap * (k + cornerOffZ[c]))
                            if apronW[ai] < minWeight { allSeen = false; break }
                            if apronT[ai] < 0 { mask |= (1 << c) }
                        }
                        if !allSeen || mask == 0 || mask == 255 { continue }
                        var accX: Float = 0, accY: Float = 0, accZ: Float = 0
                        var cnt: Float = 0
                        for e in 0..<12 {
                            let ea = edgeA[e], eb = edgeB[e]
                            if ((mask >> ea) & 1) == ((mask >> eb) & 1) { continue }
                            let ia = (i + cornerOffX[ea]) + ap * ((j + cornerOffY[ea]) + ap * (k + cornerOffZ[ea]))
                            let ib = (i + cornerOffX[eb]) + ap * ((j + cornerOffY[eb]) + ap * (k + cornerOffZ[eb]))
                            let fa = apronT[ia], fb = apronT[ib]
                            let s = fa / (fa - fb)
                            accX += Float(cornerOffX[ea]) + s * Float(cornerOffX[eb] - cornerOffX[ea])
                            accY += Float(cornerOffY[ea]) + s * Float(cornerOffY[eb] - cornerOffY[ea])
                            accZ += Float(cornerOffZ[ea]) + s * Float(cornerOffZ[eb] - cornerOffZ[ea])
                            cnt += 1
                        }
                        if cnt == 0 { continue }
                        let gx = Int(bc.x) * bs + i
                        let gy = Int(bc.y) * bs + j
                        let gz = Int(bc.z) * bs + k
                        let p = SIMD3<Float>((Float(gx) + accX / cnt) * vd,
                                             (Float(gy) + accY / cnt) * vd,
                                             (Float(gz) + accZ / cnt) * vd)
                        cellIndex[TSDFVolume.cellKey(gx, gy, gz)] = Int32(verts.count)
                        verts.append(p)
                        cellMask.append(UInt8(mask))
                        cellG.append(SIMD3<Int32>(Int32(gx), Int32(gy), Int32(gz)))
                    }
                }
            }
        }

        // Cada arista de la rejilla que cruza la superficie une las 4 celdas que la rodean en un cuadrilátero
        var tris: [Int32] = []
        tris.reserveCapacity(verts.count * 6)
        let units: [SIMD3<Int>] = [SIMD3<Int>(1, 0, 0), SIMD3<Int>(0, 1, 0), SIMD3<Int>(0, 0, 1)]
        for vi in 0..<verts.count {
            let g = cellG[vi]
            let gx = Int(g.x), gy = Int(g.y), gz = Int(g.z)
            let m = Int(cellMask[vi])
            for ax in 0..<3 {
                let c1 = 1 << ax
                if ((m >> 0) & 1) == ((m >> c1) & 1) { continue }
                let ej = units[(ax + 1) % 3]
                let ek = units[(ax + 2) % 3]
                guard let b = cellIndex[TSDFVolume.cellKey(gx - ej.x, gy - ej.y, gz - ej.z)],
                      let c = cellIndex[TSDFVolume.cellKey(gx - ej.x - ek.x, gy - ej.y - ek.y, gz - ej.z - ek.z)],
                      let d = cellIndex[TSDFVolume.cellKey(gx - ek.x, gy - ek.y, gz - ek.z)] else { continue }
                let a = Int32(vi)
                if (m & 1) == 0 {
                    // la esquina mínima está del lado libre: se invierte el giro para que la normal mire al lado libre
                    tris.append(d); tris.append(c); tris.append(b)
                    tris.append(d); tris.append(b); tris.append(a)
                } else {
                    tris.append(a); tris.append(b); tris.append(c)
                    tris.append(a); tris.append(c); tris.append(d)
                }
            }
        }
        var mesh = TriMesh()
        mesh.vertices = verts
        mesh.triangles = tris
        return mesh
    }
}

// MARK: - Tamaño de vóxel

enum VoxelPlanner {

    /// Área aproximada de superficie escaneada (m²): celdas de 2 cm tocadas por una muestra de los cuadros.
    /// Con `crop` solo cuenta lo que cae dentro de las cajas de los objetos encuadrados.
    static func estimateArea(frames: [SavedFrame], crop: [CropBox] = [], isCancelled: (() -> Bool)? = nil) -> Double {
        var cells = Set<Int64>()
        var k = 0
        while k < frames.count {
            if let c = isCancelled, c() { break }
            let f = frames[k]
            k += 3
            guard let z = FrameStore.readDepth(f) else { continue }
            var y = 0
            while y < f.dh {
                var x = 0
                while x < f.dw {
                    let d = Double(z[y * f.dw + x])
                    if d > 0 {
                        let xc = (Double(x) - f.cx) * d / f.fx
                        let yc = -(Double(y) - f.cy) * d / f.fy
                        let zc = -d
                        let px = f.c0.x * xc + f.c1.x * yc + f.c2.x * zc + f.t.x
                        let py = f.c0.y * xc + f.c1.y * yc + f.c2.y * zc + f.t.y
                        let pz = f.c0.z * xc + f.c1.z * yc + f.c2.z * zc + f.t.z
                        if !crop.isEmpty && !ObjectCrop.contains(crop, SIMD3<Float>(Float(px), Float(py), Float(pz)), margin: 0.01) {
                            x += 4
                            continue
                        }
                        let gx = Int((px / 0.02).rounded(.down))
                        let gy = Int((py / 0.02).rounded(.down))
                        let gz = Int((pz / 0.02).rounded(.down))
                        cells.insert(TSDFVolume.blockKey(gx, gy, gz))
                    }
                    x += 4
                }
                y += 4
            }
        }
        return Double(cells.count) * 0.02 * 0.02
    }

    /// Vóxel más fino que cabe en memoria y da una malla manejable (entre 4 mm y 3 cm).
    static func chooseVoxel(area: Double) -> Float {
        let a = Swift.max(area, 0.01)
        let quadBudget = 700_000.0           // celdas con superficie que se aceptan (~1.4 millones de triángulos)
        let maxVoxels = 24_000_000.0         // vóxeles en memoria (~120 MB)
        let vTri = (2.3 * a / quadBudget).squareRoot()
        let vMem = (10.5 * a / maxVoxels).squareRoot()
        return Float(Swift.min(0.03, Swift.max(0.004, Swift.max(vTri, vMem))))
    }

    /// Vóxel de un objeto encuadrado: lo más fino que da el LiDAR (2 mm; a 30–60 cm cada lectura cubre 1.5–2.5 mm y
    /// menos que eso sería solo ruido), y más grueso si la caja es grande (para que quepa en memoria y la malla sea manejable).
    static func chooseObjectVoxel(area: Double) -> Float {
        let a = Swift.max(area, 0.01)
        let quadBudget = 1_000_000.0         // celdas con superficie que se aceptan en un objeto (~2 millones de triángulos)
        let maxVoxels = 24_000_000.0
        let vTri = (2.3 * a / quadBudget).squareRoot()
        let vMem = (10.5 * a / maxVoxels).squareRoot()
        return Float(Swift.min(0.012, Swift.max(0.002, Swift.max(vTri, vMem))))
    }

    /// Bloques que habrá que reservar (para no copiar los arreglos al crecer).
    static func expectedBlocks(area: Double, voxel: Float) -> Int {
        let v = Double(voxel)
        let voxels = 10.5 * Swift.max(area, 0.01) / (v * v)
        return Int(voxels / 512.0 * 1.3)
    }
}
