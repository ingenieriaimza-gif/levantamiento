import Foundation

/// Malla triangular en metros (mundo de ARKit, Y hacia arriba): 3 índices por triángulo.
struct TriMesh {
    var vertices: [SIMD3<Float>] = []
    var triangles: [Int32] = []
    var triangleCount: Int { triangles.count / 3 }

    /// Caja envolvente (mínimo, máximo); nil si no hay vértices.
    var bounds: (lo: SIMD3<Float>, hi: SIMD3<Float>)? {
        guard let first = vertices.first else { return nil }
        var lo = first
        var hi = first
        for p in vertices {
            lo = SIMD3<Float>(Swift.min(lo.x, p.x), Swift.min(lo.y, p.y), Swift.min(lo.z, p.z))
            hi = SIMD3<Float>(Swift.max(hi.x, p.x), Swift.max(hi.y, p.y), Swift.max(hi.z, p.z))
        }
        return (lo, hi)
    }
}

/// Escritor de archivos STEP (AP214) a partir de una malla triangular.
///
/// - Cada componente conexa de la malla es un casco.
/// - Casco cerrado (todas las aristas compartidas por 2 caras): sólido (FACETED_BREP).
/// - Casco abierto (lo normal en un escaneo): superficie (SHELL_BASED_SURFACE_MODEL con OPEN_SHELL).
/// - Cada triángulo es una cara plana (FACE_SURFACE sobre un PLANE, borde POLY_LOOP).
/// - Unidades: milímetros (la malla viene en metros). Los ejes se conservan (Y arriba, como en SolidWorks).
enum StepWriter {
    struct Info {
        var bytes: Int
        var faces: Int
        var closedShells: Int
        var openShells: Int
        var stlBytes: Int = 0           // 0 si no se pidió el STL o no se pudo escribir
    }

    enum StepError: LocalizedError {
        case empty
        case cancelled
        var errorDescription: String? {
            switch self {
            case .empty: return "El modelo no tiene superficie para guardar."
            case .cancelled: return "Cancelado."
            }
        }
    }

    private struct QuantKey: Hashable {
        var x: Int64
        var y: Int64
        var z: Int64
    }

    private static func f3(_ x: Double) -> String { String(format: "%.3f", x) }
    private static func f6(_ x: Double) -> String { String(format: "%.6f", x) }

    /// Escribe `mesh` en `url`. `progress` recibe 0…1; `isCancelled` se consulta de vez en cuando.
    /// `minShellFaces`: los cascos de menos caras que eso no se escriben. Al unir puntos y descartar caras degeneradas
    /// puede quedar alguna cara suelta (unida al resto solo por un vértice); un CAD la vería como un cuerpo aparte.
    /// `stlURL`: si se da, al terminar el STEP se escribe además un STL binario con exactamente las mismas caras (SolidWorks
    /// lo abre en segundos; el STEP con muchas caras tarda). Si el STL no se puede escribir, el STEP sigue siendo válido.
    static func write(_ mesh: TriMesh, name: String, to url: URL, minShellFaces: Int = 1,
                      stlURL: URL? = nil,
                      progress: ((Double) -> Void)? = nil,
                      isCancelled: (() -> Bool)? = nil) throws -> Info {
        // 1) Vértices a la precisión con que se escriben (0.001 mm; los que caen en el mismo punto se unen) y
        //    triángulos válidos: sin vértices repetidos y sin ser una astilla de altura casi cero. Una sola cara
        //    degenerada basta para que OpenCASCADE y otros programas de CAD no lean NINGUNA cara del casco.
        let minHeightMM = 0.01
        let nvIn = mesh.vertices.count
        var weldIndex = [Int32](repeating: -1, count: nvIn)      // vértice original → vértice unido
        var weldOf: [QuantKey: Int32] = [:]
        var weldPts: [SIMD3<Double>] = []                        // mm, ya redondeados a 0.001
        func weld(_ v: Int) -> Int32 {
            let known = weldIndex[v]
            if known >= 0 { return known }
            let p = mesh.vertices[v]
            let q = QuantKey(x: Int64((Double(p.x) * 1_000_000).rounded()),
                             y: Int64((Double(p.y) * 1_000_000).rounded()),
                             z: Int64((Double(p.z) * 1_000_000).rounded()))
            let id: Int32
            if let e = weldOf[q] {
                id = e
            } else {
                id = Int32(weldPts.count)
                weldOf[q] = id
                weldPts.append(SIMD3<Double>(Double(q.x) / 1000.0, Double(q.y) / 1000.0, Double(q.z) / 1000.0))
            }
            weldIndex[v] = id
            return id
        }
        func usable(_ v: SIMD3<Float>) -> Bool {
            return v.x.isFinite && v.y.isFinite && v.z.isFinite
                && Swift.abs(v.x) < 1e5 && Swift.abs(v.y) < 1e5 && Swift.abs(v.z) < 1e5
        }
        var weldedTri: [Int32] = []
        weldedTri.reserveCapacity(mesh.triangles.count)
        let ntIn = mesh.triangles.count / 3
        for t in 0..<ntIn {
            let a = Int(mesh.triangles[3 * t])
            let b = Int(mesh.triangles[3 * t + 1])
            let c = Int(mesh.triangles[3 * t + 2])
            if a < 0 || b < 0 || c < 0 || a >= nvIn || b >= nvIn || c >= nvIn { continue }
            if a == b || b == c || a == c { continue }
            if !usable(mesh.vertices[a]) || !usable(mesh.vertices[b]) || !usable(mesh.vertices[c]) { continue }
            let wa = weld(a), wb = weld(b), wc = weld(c)
            if wa == wb || wb == wc || wa == wc { continue }
            let pa = weldPts[Int(wa)], pb = weldPts[Int(wb)], pc = weldPts[Int(wc)]
            let e1 = pb - pa
            let e2 = pc - pa
            let e3 = pc - pb
            let cr = SIMD3<Double>(e1.y * e2.z - e1.z * e2.y, e1.z * e2.x - e1.x * e2.z, e1.x * e2.y - e1.y * e2.x)
            let area2 = (cr.x * cr.x + cr.y * cr.y + cr.z * cr.z).squareRoot()      // 2 × el área, en mm²
            let l1 = (e1.x * e1.x + e1.y * e1.y + e1.z * e1.z).squareRoot()
            let l2 = (e2.x * e2.x + e2.y * e2.y + e2.z * e2.z).squareRoot()
            let l3 = (e3.x * e3.x + e3.y * e3.y + e3.z * e3.z).squareRoot()
            let longest = Swift.max(l1, Swift.max(l2, l3))
            if !(area2 > 0) || !(area2 >= minHeightMM * longest) { continue }       // altura = 2·área / lado mayor
            weldedTri.append(wa); weldedTri.append(wb); weldedTri.append(wc)
        }
        // solo se escriben los vértices que alguna cara usa
        var remap = [Int32](repeating: -1, count: weldPts.count)
        var pts: [SIMD3<Double>] = []
        var tri: [Int32] = []
        tri.reserveCapacity(weldedTri.count)
        for w in weldedTri {
            let wi = Int(w)
            if remap[wi] < 0 {
                remap[wi] = Int32(pts.count)
                pts.append(weldPts[wi])
            }
            tri.append(remap[wi])
        }
        let nt = tri.count / 3
        if nt == 0 { throw StepError.empty }
        let nv = pts.count

        // 2) Componentes conexas por ARISTAS compartidas (unión-búsqueda sobre triángulos). Dos caras que solo se tocan en
        //    un vértice son, para un CAD, cuerpos distintos: agruparlas en un mismo casco hace que lo lea mal o lo parta.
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
        @inline(__always) func ekey(_ a: Int32, _ b: Int32) -> UInt64 {
            let lo = UInt64(UInt32(Swift.min(a, b)))
            let hi = UInt64(UInt32(Swift.max(a, b)))
            return (lo << 32) | hi
        }
        var edgeCount: [UInt64: Int32] = [:]
        var edgeFirst: [UInt64: Int32] = [:]
        edgeCount.reserveCapacity(nt * 2)
        edgeFirst.reserveCapacity(nt * 2)
        func join(_ key: UInt64, _ t: Int32) {
            edgeCount[key, default: 0] += 1
            if let other = edgeFirst[key] {
                let ra = find(other)
                let rb = find(t)
                if ra != rb { parent[Int(rb)] = ra }
            } else {
                edgeFirst[key] = t
            }
        }
        for t in 0..<nt {
            let a = tri[3 * t], b = tri[3 * t + 1], c = tri[3 * t + 2]
            join(ekey(a, b), Int32(t))
            join(ekey(b, c), Int32(t))
            join(ekey(c, a), Int32(t))
        }
        edgeFirst.removeAll()
        var groupOfRoot: [Int32: Int] = [:]
        var groups: [[Int32]] = []
        for t in 0..<nt {
            let r = find(Int32(t))
            if let g = groupOfRoot[r] {
                groups[g].append(Int32(t))
            } else {
                groupOfRoot[r] = groups.count
                groups.append([Int32(t)])
            }
        }

        if minShellFaces > 1 {
            groups = groups.filter { $0.count >= minShellFaces }
            if groups.isEmpty { throw StepError.empty }
        }

        // 3) una componente es cerrada si todas sus aristas tienen exactamente 2 caras
        var groupClosed = [Bool](repeating: true, count: groups.count)
        for (g, list) in groups.enumerated() {
            var closed = true
            for t32 in list {
                let t = Int(t32)
                let a = tri[3 * t], b = tri[3 * t + 1], c = tri[3 * t + 2]
                if edgeCount[ekey(a, b)] != 2 || edgeCount[ekey(b, c)] != 2 || edgeCount[ekey(c, a)] != 2 {
                    closed = false
                    break
                }
            }
            groupClosed[g] = closed
        }
        edgeCount.removeAll()

        // 4) Escritura por trozos
        let fm = FileManager.default
        if fm.fileExists(atPath: url.path) { try fm.removeItem(at: url) }
        if let stl = stlURL, fm.fileExists(atPath: stl.path) { try? fm.removeItem(at: stl) }   // no dejar un STL viejo suelto
        fm.createFile(atPath: url.path, contents: nil)
        let handle = try FileHandle(forWritingTo: url)
        var written = 0
        var chunk = ""
        chunk.reserveCapacity(1 << 21)
        func flush() throws {
            if chunk.isEmpty { return }
            let data = Data(chunk.utf8)
            try handle.write(contentsOf: data)
            written += data.count
            chunk.removeAll(keepingCapacity: true)
        }
        func put(_ s: String) { chunk += s }

        var ok = false
        defer {
            try? handle.close()
            if !ok { try? fm.removeItem(at: url) }
        }

        let safeName = name.filter { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" || $0 == " " }
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: "Z", with: "")
        put("ISO-10303-21;\nHEADER;\n")
        put("FILE_DESCRIPTION(('Levanta LiDAR scan'),'2;1');\n")
        put("FILE_NAME('\(safeName).step','\(stamp)',('Levanta'),(''),'Levanta','Levanta','');\n")
        put("FILE_SCHEMA(('AUTOMOTIVE_DESIGN { 1 0 10303 214 1 1 1 1 }'));\nENDSEC;\nDATA;\n")
        put("#1=APPLICATION_CONTEXT('core data for automotive mechanical design processes');\n")
        put("#2=APPLICATION_PROTOCOL_DEFINITION('international standard','automotive_design',2000,#1);\n")
        put("#3=PRODUCT_CONTEXT('',#1,'mechanical');\n")
        put("#4=PRODUCT('\(safeName)','\(safeName)','',(#3));\n")
        put("#5=PRODUCT_DEFINITION_FORMATION('','',#4);\n")
        put("#6=PRODUCT_DEFINITION_CONTEXT('part definition',#1,'design');\n")
        put("#7=PRODUCT_DEFINITION('design','',#5,#6);\n")
        put("#8=PRODUCT_DEFINITION_SHAPE('','',#7);\n")
        put("#9=PRODUCT_RELATED_PRODUCT_CATEGORY('part','',(#4));\n")
        put("#10=( LENGTH_UNIT() NAMED_UNIT(*) SI_UNIT(.MILLI.,.METRE.) );\n")
        put("#11=( NAMED_UNIT(*) PLANE_ANGLE_UNIT() SI_UNIT($,.RADIAN.) );\n")
        put("#12=( NAMED_UNIT(*) SI_UNIT($,.STERADIAN.) SOLID_ANGLE_UNIT() );\n")
        put("#13=UNCERTAINTY_MEASURE_WITH_UNIT(LENGTH_MEASURE(1.E-03),#10,'distance_accuracy_value','confusion accuracy');\n")
        put("#14=( GEOMETRIC_REPRESENTATION_CONTEXT(3) GLOBAL_UNCERTAINTY_ASSIGNED_CONTEXT((#13)) GLOBAL_UNIT_ASSIGNED_CONTEXT((#10,#11,#12)) REPRESENTATION_CONTEXT('Context #1','3D Context with UNIT and UNCERTAINTY') );\n")
        put("#15=CARTESIAN_POINT('',(0.,0.,0.));\n#16=DIRECTION('',(0.,0.,1.));\n#17=DIRECTION('',(1.,0.,0.));\n")
        put("#18=AXIS2_PLACEMENT_3D('',#15,#16,#17);\n")
        // #19 y #20 (la representación) se escriben al final

        let firstPoint = 21
        for i in 0..<nv {
            let p = pts[i]
            put("#\(firstPoint + i)=CARTESIAN_POINT('',(\(f3(p.x)),\(f3(p.y)),\(f3(p.z))));\n")
            if chunk.utf8.count > (1 << 20) { try flush() }
        }
        var nid = firstPoint + nv

        var closedItems: [Int] = []
        var openShells: [Int] = []
        var facesDone = 0
        func list(_ ids: [Int]) -> String {
            var s = ""
            s.reserveCapacity(ids.count * 8)
            for (k, id) in ids.enumerated() {
                if k > 0 { s += (k % 16 == 0) ? ",\n" : "," }
                s += "#\(id)"
            }
            return s
        }

        for (g, tlist) in groups.enumerated() {
            if let c = isCancelled, c() { throw StepError.cancelled }
            var faceIDs: [Int] = []
            faceIDs.reserveCapacity(tlist.count)
            for t32 in tlist {
                let t = Int(t32)
                let a = Int(tri[3 * t]), b = Int(tri[3 * t + 1]), c = Int(tri[3 * t + 2])
                let p0 = pts[a], p1 = pts[b], p2 = pts[c]
                let e1 = p1 - p0
                let e2 = p2 - p0
                var n = SIMD3<Double>(e1.y * e2.z - e1.z * e2.y, e1.z * e2.x - e1.x * e2.z, e1.x * e2.y - e1.y * e2.x)
                let ln = (n.x * n.x + n.y * n.y + n.z * n.z).squareRoot()
                if !(ln > 1e-9) { continue }
                n = n / ln
                let dirID = nid
                put("#\(dirID)=DIRECTION('',(\(f6(n.x)),\(f6(n.y)),\(f6(n.z))));\n")
                let axID = nid + 1
                put("#\(axID)=AXIS2_PLACEMENT_3D('',#\(firstPoint + a),#\(dirID),$);\n")
                let plID = nid + 2
                put("#\(plID)=PLANE('',#\(axID));\n")
                let lpID = nid + 3
                put("#\(lpID)=POLY_LOOP('',(#\(firstPoint + a),#\(firstPoint + b),#\(firstPoint + c)));\n")
                let fbID = nid + 4
                put("#\(fbID)=FACE_OUTER_BOUND('',#\(lpID),.T.);\n")
                let fsID = nid + 5
                put("#\(fsID)=FACE_SURFACE('',(#\(fbID)),#\(plID),.T.);\n")
                nid += 6
                faceIDs.append(fsID)
                facesDone += 1
                if chunk.utf8.count > (1 << 20) {
                    try flush()
                    progress?(Double(facesDone) / Double(nt))
                    if let c = isCancelled, c() { throw StepError.cancelled }
                }
            }
            if faceIDs.isEmpty { continue }
            let shellID = nid
            nid += 1
            if groupClosed[g] {
                put("#\(shellID)=CLOSED_SHELL('',(\(list(faceIDs))));\n")
                put("#\(nid)=FACETED_BREP('',#\(shellID));\n")
                closedItems.append(nid)
                nid += 1
            } else {
                put("#\(shellID)=OPEN_SHELL('',(\(list(faceIDs))));\n")
                openShells.append(shellID)
            }
        }
        var items = closedItems
        if !openShells.isEmpty {
            put("#\(nid)=SHELL_BASED_SURFACE_MODEL('',(\(list(openShells))));\n")
            items.append(nid)
            nid += 1
        }
        if items.isEmpty { throw StepError.empty }
        let repType: String
        if openShells.isEmpty { repType = "FACETED_BREP_SHAPE_REPRESENTATION" }
        else if closedItems.isEmpty { repType = "MANIFOLD_SURFACE_SHAPE_REPRESENTATION" }
        else { repType = "SHAPE_REPRESENTATION" }
        put("#19=SHAPE_DEFINITION_REPRESENTATION(#8,#20);\n")
        put("#20=\(repType)('\(safeName)',(#18,\(list(items))),#14);\n")
        put("ENDSEC;\nEND-ISO-10303-21;\n")
        try flush()
        progress?(1.0)

        // STL con las mismas caras que el STEP (las de los cascos que se escribieron)
        var stlBytes = 0
        if let stl = stlURL {
            do {
                stlBytes = try StlWriter.write(points: pts, triangles: tri, groups: groups, to: stl,
                                               isCancelled: isCancelled).bytes
            } catch StepError.cancelled {
                throw StepError.cancelled
            } catch {
                stlBytes = 0
            }
        }
        ok = true
        return Info(bytes: written, faces: facesDone, closedShells: closedItems.count, openShells: openShells.count,
                    stlBytes: stlBytes)
    }
}

extension StepWriter {
    /// Escribe solo el STL binario (mm, mismos ejes que el STEP) de `mesh`, con las mismas reglas de limpieza que el STEP:
    /// vértices unidos a 0.001 mm y sin caras degeneradas ni astillas. Sirve para guardar el modelo de máximo detalle de
    /// un objeto (cientos de miles de caras), cuyo STEP se arma con una malla más ligera porque un CAD tarda mucho en abrir
    /// un STEP con tantas caras. Si algo falla o se cancela no deja un archivo a medias.
    static func writeStlOnly(_ mesh: TriMesh, to url: URL,
                             isCancelled: (() -> Bool)? = nil) throws -> (bytes: Int, faces: Int) {
        let minHeightMM = 0.01
        let nvIn = mesh.vertices.count
        var weldIndex = [Int32](repeating: -1, count: nvIn)
        var weldOf: [QuantKey: Int32] = [:]
        var weldPts: [SIMD3<Double>] = []
        func weld(_ v: Int) -> Int32 {
            let known = weldIndex[v]
            if known >= 0 { return known }
            let p = mesh.vertices[v]
            let q = QuantKey(x: Int64((Double(p.x) * 1_000_000).rounded()),
                             y: Int64((Double(p.y) * 1_000_000).rounded()),
                             z: Int64((Double(p.z) * 1_000_000).rounded()))
            let id: Int32
            if let e = weldOf[q] {
                id = e
            } else {
                id = Int32(weldPts.count)
                weldOf[q] = id
                weldPts.append(SIMD3<Double>(Double(q.x) / 1000.0, Double(q.y) / 1000.0, Double(q.z) / 1000.0))
            }
            weldIndex[v] = id
            return id
        }
        func usable(_ v: SIMD3<Float>) -> Bool {
            return v.x.isFinite && v.y.isFinite && v.z.isFinite
                && Swift.abs(v.x) < 1e5 && Swift.abs(v.y) < 1e5 && Swift.abs(v.z) < 1e5
        }
        var weldedTri: [Int32] = []
        weldedTri.reserveCapacity(mesh.triangles.count)
        let ntIn = mesh.triangles.count / 3
        for t in 0..<ntIn {
            if t % 50_000 == 0, let c = isCancelled, c() { throw StepError.cancelled }
            let a = Int(mesh.triangles[3 * t])
            let b = Int(mesh.triangles[3 * t + 1])
            let c = Int(mesh.triangles[3 * t + 2])
            if a < 0 || b < 0 || c < 0 || a >= nvIn || b >= nvIn || c >= nvIn { continue }
            if a == b || b == c || a == c { continue }
            if !usable(mesh.vertices[a]) || !usable(mesh.vertices[b]) || !usable(mesh.vertices[c]) { continue }
            let wa = weld(a), wb = weld(b), wc = weld(c)
            if wa == wb || wb == wc || wa == wc { continue }
            let pa = weldPts[Int(wa)], pb = weldPts[Int(wb)], pc = weldPts[Int(wc)]
            let e1 = pb - pa
            let e2 = pc - pa
            let e3 = pc - pb
            let cr = SIMD3<Double>(e1.y * e2.z - e1.z * e2.y, e1.z * e2.x - e1.x * e2.z, e1.x * e2.y - e1.y * e2.x)
            let area2 = (cr.x * cr.x + cr.y * cr.y + cr.z * cr.z).squareRoot()
            let l1 = (e1.x * e1.x + e1.y * e1.y + e1.z * e1.z).squareRoot()
            let l2 = (e2.x * e2.x + e2.y * e2.y + e2.z * e2.z).squareRoot()
            let l3 = (e3.x * e3.x + e3.y * e3.y + e3.z * e3.z).squareRoot()
            let longest = Swift.max(l1, Swift.max(l2, l3))
            if !(area2 > 0) || !(area2 >= minHeightMM * longest) { continue }
            weldedTri.append(wa); weldedTri.append(wb); weldedTri.append(wc)
        }
        var remap = [Int32](repeating: -1, count: weldPts.count)
        var pts: [SIMD3<Double>] = []
        var tri: [Int32] = []
        tri.reserveCapacity(weldedTri.count)
        for w in weldedTri {
            let wi = Int(w)
            if remap[wi] < 0 {
                remap[wi] = Int32(pts.count)
                pts.append(weldPts[wi])
            }
            tri.append(remap[wi])
        }
        let nt = tri.count / 3
        if nt == 0 { throw StepError.empty }
        var all = [Int32]()
        all.reserveCapacity(nt)
        for t in 0..<nt { all.append(Int32(t)) }
        return try StlWriter.write(points: pts, triangles: tri, groups: [all], to: url, isCancelled: isCancelled)
    }
}
