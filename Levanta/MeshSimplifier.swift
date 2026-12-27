import Foundation

// MARK: - Vectores (sin depender de `simd`, para poder probar el código fuera del iPhone)

@inline(__always) private func dot3(_ a: SIMD3<Double>, _ b: SIMD3<Double>) -> Double {
    return a.x * b.x + a.y * b.y + a.z * b.z
}

@inline(__always) private func cross3(_ a: SIMD3<Double>, _ b: SIMD3<Double>) -> SIMD3<Double> {
    return SIMD3<Double>(a.y * b.z - a.z * b.y, a.z * b.x - a.x * b.z, a.x * b.y - a.y * b.x)
}

@inline(__always) private func length3(_ a: SIMD3<Double>) -> Double {
    return dot3(a, a).squareRoot()
}

// MARK: - Limpieza de mallas

enum MeshTools {

    /// Quita los vértices que ninguna cara usa y renumera.
    static func compact(_ mesh: TriMesh) -> TriMesh {
        let nv = mesh.vertices.count
        var remap = [Int32](repeating: -1, count: nv)
        var out = TriMesh()
        out.triangles.reserveCapacity(mesh.triangles.count)
        for idx in mesh.triangles {
            let i = Int(idx)
            if i < 0 || i >= nv { continue }
            if remap[i] < 0 {
                remap[i] = Int32(out.vertices.count)
                out.vertices.append(mesh.vertices[i])
            }
            out.triangles.append(remap[i])
        }
        return out
    }

    /// Se queda con los triángulos cuyo centro cae dentro de alguna de las cajas (agrandadas `margin` metros):
    /// recorta el modelo de un objeto encuadrado y quita lo que quedó pegado afuera de la caja.
    static func crop(_ mesh: TriMesh, boxes: [CropBox], margin: Float) -> TriMesh {
        if boxes.isEmpty { return mesh }
        let nv = mesh.vertices.count
        var out = TriMesh()
        out.vertices = mesh.vertices
        out.triangles.reserveCapacity(mesh.triangles.count)
        var t = 0
        while t + 2 < mesh.triangles.count {
            let ia = mesh.triangles[t], ib = mesh.triangles[t + 1], ic = mesh.triangles[t + 2]
            t += 3
            let a = Int(ia), b = Int(ib), c = Int(ic)
            if a < 0 || b < 0 || c < 0 || a >= nv || b >= nv || c >= nv { continue }
            let centroid = (mesh.vertices[a] + mesh.vertices[b] + mesh.vertices[c]) / 3
            if ObjectCrop.contains(boxes, centroid, margin: margin) {
                out.triangles.append(ia)
                out.triangles.append(ib)
                out.triangles.append(ic)
            }
        }
        return compact(out)
    }

    /// Deja solo el objeto: quita los triángulos que están al nivel del piso o la mesa de cada caja.
    static func removeSupport(_ mesh: TriMesh, boxes: [CropBox], clearance: Float = 0.005) -> TriMesh {
        let nv = mesh.vertices.count
        let floors: [(CropBox, Float)] = boxes.compactMap { box in
            ObjectCrop.supportHeight(mesh.vertices, box: box).map { (box, $0) }
        }
        if floors.isEmpty { return mesh }
        var out = TriMesh()
        out.vertices = mesh.vertices
        out.triangles.reserveCapacity(mesh.triangles.count)
        var t = 0
        while t + 2 < mesh.triangles.count {
            let ia = mesh.triangles[t], ib = mesh.triangles[t + 1], ic = mesh.triangles[t + 2]
            t += 3
            let a = Int(ia), b = Int(ib), c = Int(ic)
            if a < 0 || b < 0 || c < 0 || a >= nv || b >= nv || c >= nv { continue }
            let p = (mesh.vertices[a] + mesh.vertices[b] + mesh.vertices[c]) / 3
            if floors.contains(where: { $0.0.contains(p, margin: 0.004) && p.y < $0.1 + clearance }) { continue }
            out.triangles.append(ia)
            out.triangles.append(ib)
            out.triangles.append(ic)
        }
        // si casi no queda nada, el objeto es tan plano como el piso: mejor no tocarlo
        return out.triangles.count < 300 ? mesh : compact(out)
    }

    @inline(__always) private static func edgeKey(_ a: Int32, _ b: Int32) -> UInt64 {
        let lo = UInt64(UInt32(Swift.min(a, b)))
        let hi = UInt64(UInt32(Swift.max(a, b)))
        return (lo << 32) | hi
    }

    /// Quita las caras que tocan una arista compartida por más de 2 caras (costuras de láminas muy finas):
    /// el simplificador no puede tocar esas zonas sin crear pliegues.
    static func removeNonManifold(_ mesh: TriMesh) -> (mesh: TriMesh, removed: Int) {
        let nt = mesh.triangleCount
        var count: [UInt64: Int32] = [:]
        count.reserveCapacity(nt * 3 / 2 + 16)
        for t in 0..<nt {
            let a = mesh.triangles[3 * t], b = mesh.triangles[3 * t + 1], c = mesh.triangles[3 * t + 2]
            count[edgeKey(a, b), default: 0] += 1
            count[edgeKey(b, c), default: 0] += 1
            count[edgeKey(c, a), default: 0] += 1
        }
        var out = TriMesh()
        out.vertices = mesh.vertices
        out.triangles.reserveCapacity(mesh.triangles.count)
        var removed = 0
        for t in 0..<nt {
            let a = mesh.triangles[3 * t], b = mesh.triangles[3 * t + 1], c = mesh.triangles[3 * t + 2]
            let ab = count[edgeKey(a, b)] ?? 0
            let bc = count[edgeKey(b, c)] ?? 0
            let ca = count[edgeKey(c, a)] ?? 0
            if ab > 2 || bc > 2 || ca > 2 {
                removed += 1
            } else {
                out.triangles.append(a); out.triangles.append(b); out.triangles.append(c)
            }
        }
        return (compact(out), removed)
    }

    /// Quita los pedacitos que solo se tocan con el resto en un vértice (o ni eso): para un programa de CAD cada uno es
    /// un cuerpo aparte, y el simplificador deja cientos de 1 a 10 caras. Se cuenta por ARISTAS compartidas, no por
    /// vértices (así lo ve el CAD). `minTriangles` es el tamaño mínimo que debe tener un pedazo para quedarse.
    static func dropTinyEdgeIslands(_ mesh: TriMesh, minTriangles: Int) -> (mesh: TriMesh, dropped: Int) {
        let nt = mesh.triangleCount
        if nt == 0 || minTriangles <= 1 { return (mesh, 0) }
        var parent = [Int32](repeating: 0, count: nt)
        for i in 0..<nt { parent[i] = Int32(i) }
        func find(_ x: Int32) -> Int32 {
            var r = x
            while parent[Int(r)] != r { r = parent[Int(r)] }
            var c = x
            while parent[Int(c)] != r {
                let n = parent[Int(c)]
                parent[Int(c)] = r
                c = n
            }
            return r
        }
        var firstTri: [UInt64: Int32] = [:]
        firstTri.reserveCapacity(nt * 3 / 2 + 16)
        func join(_ key: UInt64, _ t: Int32) {
            if let other = firstTri[key] {
                let ra = find(other)
                let rb = find(t)
                if ra != rb { parent[Int(rb)] = ra }
            } else {
                firstTri[key] = t
            }
        }
        for t in 0..<nt {
            let a = mesh.triangles[3 * t], b = mesh.triangles[3 * t + 1], c = mesh.triangles[3 * t + 2]
            join(edgeKey(a, b), Int32(t))
            join(edgeKey(b, c), Int32(t))
            join(edgeKey(c, a), Int32(t))
        }
        firstTri.removeAll()
        var size = [Int32](repeating: 0, count: nt)
        var rootOfTri = [Int32](repeating: 0, count: nt)
        for t in 0..<nt {
            let r = find(Int32(t))
            rootOfTri[t] = r
            size[Int(r)] += 1
        }
        var out = TriMesh()
        out.vertices = mesh.vertices
        out.triangles.reserveCapacity(mesh.triangles.count)
        var dropped = 0
        for t in 0..<nt {
            if Int(size[Int(rootOfTri[t])]) >= minTriangles {
                out.triangles.append(mesh.triangles[3 * t])
                out.triangles.append(mesh.triangles[3 * t + 1])
                out.triangles.append(mesh.triangles[3 * t + 2])
            } else {
                dropped += 1
            }
        }
        if dropped == 0 { return (mesh, 0) }
        return (compact(out), dropped)
    }

    /// Corrige las caras volteadas: tras simplificar quedan unas pocas con el sentido contrario al de sus vecinas y un CAD lo
    /// avisa (o las corrige por su cuenta). Las caras se agrupan por aristas bien orientadas entre sí; cada grupo pequeño se
    /// voltea entero solo si así hay menos aristas mal orientadas. Nunca aumenta las aristas mal orientadas: si no mejora,
    /// devuelve la misma malla.
    static func orientConsistently(_ mesh: TriMesh) -> (mesh: TriMesh, flipped: Int) {
        let nt = mesh.triangleCount
        if nt == 0 { return (mesh, 0) }
        // 1) pares de caras que comparten una arista y si la recorren en el mismo sentido (mal orientadas entre sí)
        var pending: [UInt64: Int64] = [:]                    // arista → (cara << 1) | recorrida de menor a mayor
        pending.reserveCapacity(nt * 3 / 2 + 16)
        var pairA: [Int32] = []
        var pairB: [Int32] = []
        var pairBad: [Bool] = []
        for t in 0..<nt {
            for k in 0..<3 {
                let a = mesh.triangles[3 * t + k]
                let b = mesh.triangles[3 * t + (k + 1) % 3]
                let key = edgeKey(a, b)
                let dir: Int64 = a < b ? 1 : 0
                if let other = pending.removeValue(forKey: key) {
                    pairA.append(Int32(other >> 1))
                    pairB.append(Int32(t))
                    pairBad.append((other & 1) == dir)
                } else {
                    pending[key] = (Int64(t) << 1) | dir
                }
            }
        }
        pending.removeAll()
        let np = pairA.count
        var wrongBefore = 0
        for p in 0..<np where pairBad[p] { wrongBefore += 1 }
        if wrongBefore == 0 { return (mesh, 0) }

        // 2) grupos coherentes: caras unidas por aristas bien orientadas
        var parent = [Int32](repeating: 0, count: nt)
        for i in 0..<nt { parent[i] = Int32(i) }
        func find(_ x: Int32) -> Int32 {
            var r = x
            while parent[Int(r)] != r { r = parent[Int(r)] }
            var c = x
            while parent[Int(c)] != r {
                let n = parent[Int(c)]
                parent[Int(c)] = r
                c = n
            }
            return r
        }
        for p in 0..<np where !pairBad[p] {
            let ra = find(pairA[p])
            let rb = find(pairB[p])
            if ra != rb { parent[Int(rb)] = ra }
        }
        var groupOf = [Int32](repeating: -1, count: nt)       // raíz → número de grupo
        var groupSize: [Int] = []
        var triGroup = [Int32](repeating: 0, count: nt)
        for t in 0..<nt {
            let r = Int(find(Int32(t)))
            if groupOf[r] < 0 {
                groupOf[r] = Int32(groupSize.count)
                groupSize.append(0)
            }
            let g = Int(groupOf[r])
            triGroup[t] = Int32(g)
            groupSize[g] += 1
        }
        let ng = groupSize.count

        // 3) entre grupos distintos solo hay aristas mal orientadas: se voltea cada grupo (de menor a mayor) si tiene más
        //    aristas mal orientadas que bien orientadas con sus vecinos
        var incident = [[Int32]](repeating: [], count: ng)
        for p in 0..<np where pairBad[p] {
            let ga = triGroup[Int(pairA[p])]
            let gb = triGroup[Int(pairB[p])]
            if ga != gb {
                incident[Int(ga)].append(gb)
                incident[Int(gb)].append(ga)
            }
        }
        var flipGroup = [Bool](repeating: false, count: ng)
        let order = (0..<ng).sorted { groupSize[$0] < groupSize[$1] }
        for _ in 0..<8 {
            var changed = false
            for g in order {
                let list = incident[g]
                if list.isEmpty { continue }
                var wrong = 0
                for h in list where flipGroup[g] == flipGroup[Int(h)] { wrong += 1 }
                if wrong * 2 > list.count {
                    flipGroup[g] = !flipGroup[g]
                    changed = true
                }
            }
            if !changed { break }
        }
        var wrongAfter = 0
        for p in 0..<np {
            let fa = flipGroup[Int(triGroup[Int(pairA[p])])]
            let fb = flipGroup[Int(triGroup[Int(pairB[p])])]
            if pairBad[p] != (fa != fb) { wrongAfter += 1 }
        }
        if wrongAfter >= wrongBefore { return (mesh, 0) }
        var out = mesh
        var flippedTotal = 0
        for t in 0..<nt where flipGroup[Int(triGroup[t])] {
            out.triangles.swapAt(3 * t + 1, 3 * t + 2)
            flippedTotal += 1
        }
        return (out, flippedTotal)
    }

    /// Quita las islas pequeñas (ruido flotante): se queda con las componentes de al menos
    /// `minFraction` del tamaño de la mayor y `minTriangles` triángulos.
    static func dropSmallComponents(_ mesh: TriMesh, minFraction: Double = 0.02, minTriangles: Int = 50) -> TriMesh {
        let nv = mesh.vertices.count
        let nt = mesh.triangleCount
        if nt == 0 { return mesh }
        var parent = [Int32](repeating: 0, count: nv)
        for i in 0..<nv { parent[i] = Int32(i) }
        func find(_ x: Int32) -> Int32 {
            var r = x
            while parent[Int(r)] != r { r = parent[Int(r)] }
            var c = x
            while parent[Int(c)] != r {
                let n = parent[Int(c)]
                parent[Int(c)] = r
                c = n
            }
            return r
        }
        for t in 0..<nt {
            let ra = find(mesh.triangles[3 * t])
            let rb = find(mesh.triangles[3 * t + 1])
            if ra != rb { parent[Int(rb)] = ra }
            let rc = find(mesh.triangles[3 * t + 2])
            let ra2 = find(ra)
            if rc != ra2 { parent[Int(rc)] = ra2 }
        }
        var size: [Int32: Int] = [:]
        var rootOfTri = [Int32](repeating: 0, count: nt)
        for t in 0..<nt {
            let r = find(mesh.triangles[3 * t])
            rootOfTri[t] = r
            size[r, default: 0] += 1
        }
        let biggest = size.values.max() ?? 0
        let minSize = Swift.max(minTriangles, Int(Double(biggest) * minFraction))
        var out = TriMesh()
        out.vertices = mesh.vertices
        out.triangles.reserveCapacity(mesh.triangles.count)
        for t in 0..<nt {
            if (size[rootOfTri[t]] ?? 0) >= minSize {
                out.triangles.append(mesh.triangles[3 * t])
                out.triangles.append(mesh.triangles[3 * t + 1])
                out.triangles.append(mesh.triangles[3 * t + 2])
            }
        }
        return compact(out)
    }
}

// MARK: - Simplificación por colapso de aristas con error cuádrico (Garland–Heckbert)

/// Reduce la malla a ~`target` triángulos conservando la forma: las zonas planas quedan con pocos triángulos
/// grandes y los detalles (tubos, esquinas) conservan los pequeños. Los bordes abiertos de la malla se protegen.
final class QuadricSimplifier {

    private struct Cand {
        var cost: Double
        var u: Int32
        var v: Int32
        var su: Int32
        var sv: Int32
    }

    private var pos: [SIMD3<Double>]
    private var faces: [Int32]
    private var faceAlive: [Bool]
    private var vfaces: [[Int32]]
    private var q: [Double]            // 10 valores por vértice (cuádrica simétrica 4x4)
    private var stamp: [Int32]
    private var aliveV: [Bool]
    private var bnd: [Bool]
    private var refN: [SIMD3<Float>]   // normal original de cada cara (evita que se acumule un giro)
    private var heap: [Cand] = []
    private var edgeList: [Int32] = []
    private var liveFaces = 0

    // Umbrales (coseno del ángulo)
    private let minDot = 0.35          // cada cara que cambia no gira más de ~70° de un colapso
    private let minRefDot = 0.2        // ni se aleja más de ~78° de su normal original
    private let minDihedral = -0.25    // dos caras vecinas no pueden quedar casi opuestas (pliegues)
    private let boundaryWeight = 8.0

    // Memorias de trabajo reutilizadas (evita crear arreglos por cada colapso)
    private var shared: [Int32] = []
    private var nu: [Int32] = []
    private var nv: [Int32] = []
    private var starVerts: [Int32] = []
    private var starNew: [SIMD3<Double>] = []
    private var starOld: [SIMD3<Double>] = []

    init(_ mesh: TriMesh) {
        let n = mesh.vertices.count
        pos = mesh.vertices.map { SIMD3<Double>(Double($0.x), Double($0.y), Double($0.z)) }
        faces = mesh.triangles
        let nf = mesh.triangleCount
        faceAlive = [Bool](repeating: true, count: nf)
        vfaces = [[Int32]](repeating: [], count: n)
        q = [Double](repeating: 0, count: n * 10)
        stamp = [Int32](repeating: 0, count: n)
        aliveV = [Bool](repeating: true, count: n)
        bnd = [Bool](repeating: false, count: n)
        refN = [SIMD3<Float>](repeating: SIMD3<Float>(0, 0, 0), count: nf)
        liveFaces = nf
        for f in 0..<nf {
            for k in 0..<3 { vfaces[Int(faces[3 * f + k])].append(Int32(f)) }
        }
    }

    // MARK: Cuádricas

    @inline(__always) private func addPlane(_ v: Int, _ n: SIMD3<Double>, _ d: Double, _ w: Double) {
        let b = v * 10
        q[b] += w * n.x * n.x
        q[b + 1] += w * n.x * n.y
        q[b + 2] += w * n.x * n.z
        q[b + 3] += w * n.x * d
        q[b + 4] += w * n.y * n.y
        q[b + 5] += w * n.y * n.z
        q[b + 6] += w * n.y * d
        q[b + 7] += w * n.z * n.z
        q[b + 8] += w * n.z * d
        q[b + 9] += w * d * d
    }

    private func neighbors(of v: Int, into out: inout [Int32]) {
        out.removeAll(keepingCapacity: true)
        for f in vfaces[v] {
            let b = 3 * Int(f)
            for k in 0..<3 {
                let w = faces[b + k]
                if Int(w) != v && !out.contains(w) { out.append(w) }
            }
        }
    }

    private func buildQuadrics() {
        let nf = faces.count / 3
        for f in 0..<nf {
            let a = Int(faces[3 * f]), b = Int(faces[3 * f + 1]), c = Int(faces[3 * f + 2])
            let cr = cross3(pos[b] - pos[a], pos[c] - pos[a])
            let ln = length3(cr)
            if !(ln > 1e-18) { continue }
            let n = cr / ln
            refN[f] = SIMD3<Float>(Float(n.x), Float(n.y), Float(n.z))
            let d = -dot3(n, pos[a])
            let w = ln * 0.5
            addPlane(a, n, d, w)
            addPlane(b, n, d, w)
            addPlane(c, n, d, w)
        }
        // Aristas de borde (una sola cara): un plano perpendicular a la cara que pasa por la arista
        var nbr: [Int32] = []
        var cnt: [Int32] = []
        var owner: [Int32] = []
        edgeList.removeAll(keepingCapacity: true)
        for u in 0..<pos.count {
            nbr.removeAll(keepingCapacity: true)
            cnt.removeAll(keepingCapacity: true)
            owner.removeAll(keepingCapacity: true)
            for f in vfaces[u] {
                for k in 0..<3 {
                    let w = faces[3 * Int(f) + k]
                    if Int(w) <= u { continue }
                    if let i = nbr.firstIndex(of: w) {
                        cnt[i] += 1
                    } else {
                        nbr.append(w); cnt.append(1); owner.append(f)
                    }
                }
            }
            for i in 0..<nbr.count {
                let w = Int(nbr[i])
                edgeList.append(Int32(u))
                edgeList.append(nbr[i])
                if cnt[i] != 1 { continue }
                bnd[u] = true
                bnd[w] = true
                let fb = 3 * Int(owner[i])
                let a = Int(faces[fb]), b = Int(faces[fb + 1]), c = Int(faces[fb + 2])
                let cr = cross3(pos[b] - pos[a], pos[c] - pos[a])
                let ln = length3(cr)
                if !(ln > 1e-18) { continue }
                let fn = cr / ln
                let ed = pos[w] - pos[u]
                let el = length3(ed)
                if !(el > 1e-12) { continue }
                var m = cross3(fn, ed / el)
                let ml = length3(m)
                if !(ml > 1e-12) { continue }
                m = m / ml
                let d = -dot3(m, pos[u])
                let wgt = boundaryWeight * el * el
                addPlane(u, m, d, wgt)
                addPlane(w, m, d, wgt)
            }
        }
    }

    // MARK: Costo y posición óptima de un colapso

    private func bestPosition(_ u: Int, _ v: Int) -> (cost: Double, p: SIMD3<Double>) {
        let bu = u * 10, bv = v * 10
        let q0 = q[bu] + q[bv]
        let q1 = q[bu + 1] + q[bv + 1]
        let q2 = q[bu + 2] + q[bv + 2]
        let q3 = q[bu + 3] + q[bv + 3]
        let q4 = q[bu + 4] + q[bv + 4]
        let q5 = q[bu + 5] + q[bv + 5]
        let q6 = q[bu + 6] + q[bv + 6]
        let q7 = q[bu + 7] + q[bv + 7]
        let q8 = q[bu + 8] + q[bv + 8]
        let q9 = q[bu + 9] + q[bv + 9]
        let pu = pos[u]
        let pv = pos[v]

        func err(_ p: SIMD3<Double>) -> Double {
            let x = p.x, y = p.y, z = p.z
            var e = q0 * x * x + 2.0 * q1 * x * y
            e += 2.0 * q2 * x * z + 2.0 * q3 * x
            e += q4 * y * y + 2.0 * q5 * y * z
            e += 2.0 * q6 * y + q7 * z * z
            e += 2.0 * q8 * z + q9
            return e
        }

        var bestP = pu
        var bestE = Double.infinity
        func consider(_ p: SIMD3<Double>) {
            let e = err(p)
            if e < bestE { bestE = e; bestP = p }
        }

        if bnd[u] && !bnd[v] {
            consider(pu)
        } else if bnd[v] && !bnd[u] {
            consider(pv)
        } else if bnd[u] && bnd[v] {
            consider(pu)
            consider(pv)
        } else {
            consider(pu)
            consider(pv)
            let mid = (pu + pv) * 0.5
            consider(mid)
            let a00 = q0, a01 = q1, a02 = q2, a11 = q4, a12 = q5, a22 = q7
            let m00 = a11 * a22 - a12 * a12
            let m01 = a01 * a22 - a12 * a02
            let m02 = a01 * a12 - a11 * a02
            let det = a00 * m00 - a01 * m01 + a02 * m02
            let tr = abs(a00) + abs(a11) + abs(a22)
            let scale = tr * tr * tr
            if scale > 0 && abs(det) > 1e-9 * scale {
                let bx = -q3, by = -q6, bz = -q8
                let x1 = by * a22 - a12 * bz
                let x2 = by * a12 - a11 * bz
                let x = (bx * m00 - a01 * x1 + a02 * x2) / det
                let y1 = a01 * bz - by * a02
                let y = (a00 * x1 - bx * m01 + a02 * y1) / det
                let z1 = a11 * bz - by * a12
                let z2 = a01 * bz - by * a02
                let z = (a00 * z1 - a01 * z2 + bx * m02) / det
                let opt = SIMD3<Double>(x, y, z)
                if x.isFinite && y.isFinite && z.isFinite && length3(opt - mid) <= 1.5 * length3(pu - pv) {
                    consider(opt)
                }
            }
        }
        return (Swift.max(0.0, bestE), bestP)
    }

    // MARK: Cola de prioridad (mínimo primero)

    private func heapPush(_ c: Cand) {
        heap.append(c)
        var i = heap.count - 1
        while i > 0 {
            let p = (i - 1) / 2
            if heap[p].cost <= heap[i].cost { break }
            heap.swapAt(p, i)
            i = p
        }
    }

    private func heapPop() -> Cand? {
        if heap.isEmpty { return nil }
        let top = heap[0]
        let last = heap.removeLast()
        if !heap.isEmpty {
            heap[0] = last
            var i = 0
            let n = heap.count
            while true {
                let l = 2 * i + 1
                let r = l + 1
                var m = i
                if l < n && heap[l].cost < heap[m].cost { m = l }
                if r < n && heap[r].cost < heap[m].cost { m = r }
                if m == i { break }
                heap.swapAt(i, m)
                i = m
            }
        }
        return top
    }

    private func pushEdge(_ a: Int, _ b: Int) {
        let u = Swift.min(a, b), v = Swift.max(a, b)
        let r = bestPosition(u, v)
        heapPush(Cand(cost: r.cost, u: Int32(u), v: Int32(v), su: stamp[u], sv: stamp[v]))
    }

    private func removeFace(_ f: Int32, from w: Int) {
        if let i = vfaces[w].firstIndex(of: f) {
            let last = vfaces[w].count - 1
            vfaces[w].swapAt(i, last)
            vfaces[w].removeLast()
        }
    }

    // MARK: Colapso

    /// ¿Se puede colapsar la arista (u,v) llevando el vértice a `p` sin pliegues ni cambios de topología?
    private func collapseIsSafe(_ u: Int, _ v: Int, _ p: SIMD3<Double>) -> Bool {
        starVerts.removeAll(keepingCapacity: true)
        starNew.removeAll(keepingCapacity: true)
        starOld.removeAll(keepingCapacity: true)
        for side in 0..<2 {
            let x = side == 0 ? u : v          // el vértice que se mueve a p
            let y = side == 0 ? v : u
            for f in vfaces[x] {
                let b = 3 * Int(f)
                let a0 = Int(faces[b]), a1 = Int(faces[b + 1]), a2 = Int(faces[b + 2])
                if a0 == y || a1 == y || a2 == y { continue }          // cara compartida: desaparece
                let o0 = pos[a0], o1 = pos[a1], o2 = pos[a2]
                let n0 = a0 == x ? p : o0
                let n1 = a1 == x ? p : o1
                let n2 = a2 == x ? p : o2
                let cr0 = cross3(o1 - o0, o2 - o0)
                let cr1 = cross3(n1 - n0, n2 - n0)
                let l0 = length3(cr0)
                let l1 = length3(cr1)
                if !(l1 > 1e-14) || !(l0 > 1e-18) { return false }
                if dot3(cr0, cr1) / (l0 * l1) < minDot { return false }
                let rn = refN[Int(f)]
                let rnd = SIMD3<Double>(Double(rn.x), Double(rn.y), Double(rn.z))
                if dot3(rnd, cr1) / l1 < minRefDot { return false }
                starVerts.append(a0 == x ? Int32(u) : Int32(a0))
                starVerts.append(a1 == x ? Int32(u) : Int32(a1))
                starVerts.append(a2 == x ? Int32(u) : Int32(a2))
                starNew.append(cr1 / l1)
                starOld.append(cr0 / l0)
            }
        }
        // dos caras vecinas (comparten una arista) no pueden quedar casi opuestas, salvo que ya lo estuvieran
        let k = starNew.count
        if k >= 2 {
            for i in 0..<(k - 1) {
                for j in (i + 1)..<k {
                    var common = 0
                    for a in 0..<3 {
                        let va = starVerts[3 * i + a]
                        for b in 0..<3 where starVerts[3 * j + b] == va { common += 1 }
                    }
                    if common != 2 { continue }
                    let nd = dot3(starNew[i], starNew[j])
                    if nd < minDihedral && nd < dot3(starOld[i], starOld[j]) - 0.15 { return false }
                }
            }
        }
        return true
    }

    /// Simplifica hasta ~`target` triángulos. `progress` recibe 0…1.
    func run(target: Int, progress: ((Double) -> Void)? = nil, isCancelled: (() -> Bool)? = nil) -> TriMesh {
        buildQuadrics()
        heap.reserveCapacity(edgeList.count / 2 + 16)
        var e = 0
        while e + 1 < edgeList.count {
            pushEdge(Int(edgeList[e]), Int(edgeList[e + 1]))
            e += 2
        }
        edgeList = []

        let startFaces = liveFaces
        var collapses = 0
        while liveFaces > target {
            guard let c = heapPop() else { break }
            let u = Int(c.u), v = Int(c.v)
            if !aliveV[u] || !aliveV[v] || stamp[u] != c.su || stamp[v] != c.sv { continue }

            shared.removeAll(keepingCapacity: true)
            for f in vfaces[u] {
                let b = 3 * Int(f)
                if faces[b] == c.v || faces[b + 1] == c.v || faces[b + 2] == c.v { shared.append(f) }
            }
            if shared.isEmpty || shared.count > 2 { continue }
            // condición de enlace: los vecinos comunes de u y v deben ser justo los vértices de las caras compartidas
            neighbors(of: u, into: &nu)
            neighbors(of: v, into: &nv)
            var common = 0
            for w in nu where nv.contains(w) { common += 1 }
            if common != shared.count { continue }
            if bnd[u] && bnd[v] && shared.count == 2 { continue }      // uniría dos bordes distintos

            let best = bestPosition(u, v)
            if !collapseIsSafe(u, v, best.p) { continue }

            // colapsar v en u
            pos[u] = best.p
            let bu = u * 10, bv = v * 10
            for i in 0..<10 { q[bu + i] += q[bv + i] }
            bnd[u] = bnd[u] || bnd[v]
            aliveV[v] = false
            let vlist = vfaces[v]
            for f in vlist {
                let b = 3 * Int(f)
                if shared.contains(f) {
                    faceAlive[Int(f)] = false
                    liveFaces -= 1
                    for k in 0..<3 {
                        let w = Int(faces[b + k])
                        if w != u && w != v { removeFace(f, from: w) }
                    }
                    removeFace(f, from: u)
                } else {
                    for k in 0..<3 where faces[b + k] == c.v { faces[b + k] = c.u }
                    vfaces[u].append(f)
                }
            }
            vfaces[v].removeAll()
            stamp[u] += 1
            neighbors(of: u, into: &nu)
            for w in nu { pushEdge(u, Int(w)) }

            collapses += 1
            if collapses % 5000 == 0 {
                progress?(Double(startFaces - liveFaces) / Double(Swift.max(1, startFaces - target)))
                if let cancelled = isCancelled, cancelled() { break }
            }
        }
        progress?(1.0)

        var out = TriMesh()
        out.triangles.reserveCapacity(liveFaces * 3)
        var remap = [Int32](repeating: -1, count: pos.count)
        for f in 0..<faceAlive.count where faceAlive[f] {
            for k in 0..<3 {
                let w = Int(faces[3 * f + k])
                if remap[w] < 0 {
                    remap[w] = Int32(out.vertices.count)
                    let p = pos[w]
                    out.vertices.append(SIMD3<Float>(Float(p.x), Float(p.y), Float(p.z)))
                }
                out.triangles.append(remap[w])
            }
        }
        return out
    }
}
