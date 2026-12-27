import Foundation
import simd

// Prueba, en una Mac, del mismo código de modelado que corre en el iPhone (Levanta/ModelPipeline.swift y
// los archivos que usa). Lee una carpeta de vistas con el formato de la app, arma el modelo con varios
// niveles de detalle y deja el STEP y la malla final para revisarlos.
//
// Uso: prueba_modelado <carpeta_vistas> <carpeta_salida> <objetivo[,objetivo…]> [--solo]
// Con --solo no corre las pruebas de cancelar ni la del escaneo vacío (sirve para medir la memoria de cada
// nivel de detalle por separado).
// Con --objeto cx,cy,cz,hx,hy,hz (centro y medio tamaño, en metros) además arma el modelo «Objeto» (solo lo de adentro
// de esa caja, vóxel de 2 mm, STL con todo el detalle y STEP ligero) y revisa que quede dentro de la caja.
// Con --planos x0,x1,y0,y1,z0,z1 mide el error de la malla contra las 6 caras reales de ese objeto.
//
// Termina con código distinto de 0 si algo falla (también las pruebas de cancelar y de escaneo vacío).

setvbuf(stdout, nil, _IOLBF, 0)

let args = CommandLine.arguments
guard args.count >= 4 else {
    print("uso: prueba_modelado <carpeta_vistas> <carpeta_salida> <objetivo[,objetivo…]> [--solo]")
    exit(2)
}
let framesDir = URL(fileURLWithPath: args[1])
let outDir = URL(fileURLWithPath: args[2])
// cada objetivo puede llevar su escala de vóxel: 15000@3.0 (si no, 1.0)
var runs: [(target: Int, scale: Float)] = []
for item in args[3].split(separator: ",") {
    let parts = item.split(separator: "@")
    if let t = Int(parts[0]) { runs.append((t, parts.count > 1 ? (Float(parts[1]) ?? 1.0) : 1.0)) }
}
let matrix = args.contains("--matriz")
let extras = !args.contains("--solo") && !matrix
// con --matriz se prueban varias escalas de vóxel (cada una multiplica el vóxel que elige el programa)
if matrix {
    let targetsOnly = runs.map { $0.target }
    runs = []
    for scale in [Float(1.0), 1.5, 2.0, 3.0, 4.0] { for t in targetsOnly { runs.append((t, scale)) } }
}
try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

let t0 = Date()
var failures: [String] = []

func peakMB() -> Double {
    var u = rusage()
    getrusage(RUSAGE_SELF, &u)
    return Double(u.ru_maxrss) / 1_048_576.0          // en macOS ru_maxrss viene en bytes
}

func stamp() -> String {
    String(format: "[%6.1f s, pico %5.0f MB]", Date().timeIntervalSince(t0), peakMB())
}

func writeMeshBin(_ mesh: TriMesh, to url: URL) throws {
    var floats = [Float]()
    floats.reserveCapacity(mesh.vertices.count * 3)
    for v in mesh.vertices {
        floats.append(v.x)
        floats.append(v.y)
        floats.append(v.z)
    }
    var data = Data()
    var nv = Int32(mesh.vertices.count)
    var nt = Int32(mesh.triangleCount)
    withUnsafeBytes(of: &nv) { data.append(contentsOf: $0) }
    withUnsafeBytes(of: &nt) { data.append(contentsOf: $0) }
    floats.withUnsafeBytes { data.append(contentsOf: $0) }
    mesh.triangles.withUnsafeBytes { data.append(contentsOf: $0) }
    try data.write(to: url)
}

/// Revisa el STEP escrito como lo haría un programa de CAD: sin puntos repetidos, sin caras degeneradas y con
/// todas las referencias válidas. (Una sola cara degenerada hace que OpenCASCADE no lea ninguna del casco.)
func validateStep(_ url: URL) -> [String] {
    struct Q: Hashable { var x: Int64; var y: Int64; var z: Int64 }
    guard let text = try? String(contentsOf: url, encoding: .utf8) else { return ["no se pudo leer el STEP"] }
    // números de entidad (#123) que aparecen en una línea
    func refs(_ s: Substring) -> [Int] {
        var out: [Int] = []
        var i = s.startIndex
        while i < s.endIndex {
            if s[i] == "#" {
                var j = s.index(after: i)
                var n = 0
                var any = false
                while j < s.endIndex, let d = s[j].wholeNumberValue {
                    n = n * 10 + d
                    any = true
                    j = s.index(after: j)
                }
                if any { out.append(n) }
                i = j
            } else {
                i = s.index(after: i)
            }
        }
        return out
    }
    var points: [Int: SIMD3<Double>] = [:]
    var seen = Set<Q>()
    var duplicates = 0
    var loops: [(Int, Int, Int)] = []
    var loopById: [Int: (Int, Int, Int)] = [:]
    var loopOfBound: [Int: Int] = [:]        // FACE_OUTER_BOUND → POLY_LOOP
    var boundOfFace: [Int: Int] = [:]        // FACE_SURFACE → FACE_OUTER_BOUND
    var shells: [[Int]] = []                 // caras de cada casco
    var inShell = false
    for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
        if inShell {
            shells[shells.count - 1] += refs(line)
            if line.contains("));") { inShell = false }
        } else if line.contains("=OPEN_SHELL('',(") || line.contains("=CLOSED_SHELL('',(") {
            var r = refs(line)
            if !r.isEmpty { r.removeFirst() }
            shells.append(r)
            inShell = !line.contains("));")
        } else if line.contains("=CARTESIAN_POINT('',(") {
            guard let eq = line.firstIndex(of: "="), let id = Int(line[line.index(after: line.startIndex)..<eq]),
                  let open = line.range(of: "CARTESIAN_POINT('',("), let close = line.range(of: "));") else { continue }
            let nums = line[open.upperBound..<close.lowerBound].split(separator: ",").compactMap { Double($0) }
            if nums.count != 3 { continue }
            points[id] = SIMD3<Double>(nums[0], nums[1], nums[2])
            if id >= 21 {
                let q = Q(x: Int64((nums[0] * 1000).rounded()), y: Int64((nums[1] * 1000).rounded()), z: Int64((nums[2] * 1000).rounded()))
                if !seen.insert(q).inserted { duplicates += 1 }
            }
        } else if line.contains("=POLY_LOOP('',(") {
            let r = refs(line)
            if r.count == 4 {
                loops.append((r[1], r[2], r[3]))
                loopById[r[0]] = (r[1], r[2], r[3])
            }
        } else if line.contains("=FACE_OUTER_BOUND('',#") {
            let r = refs(line)
            if r.count >= 2 { loopOfBound[r[0]] = r[1] }
        } else if line.contains("=FACE_SURFACE('',(#") {
            let r = refs(line)
            if r.count >= 2 { boundOfFace[r[0]] = r[1] }
        }
    }
    var problems: [String] = []
    if duplicates > 0 { problems.append("\(duplicates) puntos con las mismas coordenadas") }
    var missing = 0, repeated = 0, thin = 0
    for (a, b, c) in loops {
        guard let pa = points[a], let pb = points[b], let pc = points[c] else { missing += 1; continue }
        if a == b || b == c || a == c { repeated += 1; continue }
        let e1 = pb - pa, e2 = pc - pa, e3 = pc - pb
        let cr = SIMD3<Double>(e1.y * e2.z - e1.z * e2.y, e1.z * e2.x - e1.x * e2.z, e1.x * e2.y - e1.y * e2.x)
        let area2 = (cr.x * cr.x + cr.y * cr.y + cr.z * cr.z).squareRoot()
        let longest = max(max((e1 * e1).sum().squareRoot(), (e2 * e2).sum().squareRoot()), (e3 * e3).sum().squareRoot())
        if !(area2 >= 0.005 * longest) { thin += 1 }
    }
    if missing > 0 { problems.append("\(missing) caras con puntos que no existen") }
    if repeated > 0 { problems.append("\(repeated) caras con un vértice repetido") }
    if thin > 0 { problems.append("\(thin) caras degeneradas (altura menor de 5 µm)") }
    if loops.isEmpty { problems.append("el STEP no tiene caras") }

    // cascos: cada uno tiene que ser UNA pieza conectada por aristas (como la ve un CAD) y no ser un pedacito
    var notConnected = 0, tinyShells = 0, unresolved = 0
    var interiorEdges = 0, wrongWayEdges = 0
    var shellSizes: [Int] = []
    for faces in shells {
        var tris: [(Int, Int, Int)] = []
        for f in faces {
            if let bound = boundOfFace[f], let lp = loopOfBound[bound], let t = loopById[lp] {
                tris.append(t)
            } else {
                unresolved += 1
            }
        }
        shellSizes.append(tris.count)
        if tris.count < 12 { tinyShells += 1 }
        var parent = [Int](0..<tris.count)
        func find(_ x: Int) -> Int {
            var r = x
            while parent[r] != r { r = parent[r] }
            var c = x
            while parent[c] != r {
                let n = parent[c]
                parent[c] = r
                c = n
            }
            return r
        }
        var firstOfEdge: [Int64: Int] = [:]       // arista → (cara * 2) + (1 si la recorre de menor a mayor)
        for i in 0..<tris.count {
            let t = tris[i]
            let es: [(Int, Int)] = [(t.0, t.1), (t.1, t.2), (t.2, t.0)]
            for e in es {
                let key: Int64 = (Int64(min(e.0, e.1)) << 32) | Int64(max(e.0, e.1))
                let way = e.0 < e.1 ? 1 : 0
                if let packed = firstOfEdge[key] {
                    let j = packed >> 1
                    interiorEdges += 1
                    if (packed & 1) == way { wrongWayEdges += 1 }       // las dos caras la recorren en el mismo sentido
                    let ra = find(i)
                    let rb = find(j)
                    if ra != rb { parent[ra] = rb }
                } else {
                    firstOfEdge[key] = (i << 1) | way
                }
            }
        }
        var roots = Set<Int>()
        for i in 0..<tris.count { roots.insert(find(i)) }
        if roots.count > 1 { notConnected += 1 }
    }
    if unresolved > 0 { problems.append("\(unresolved) caras de un casco que no se pudieron leer") }
    if notConnected > 0 { problems.append("\(notConnected) cascos formados por piezas que solo se tocan en un vértice") }
    if tinyShells > 0 { problems.append("\(tinyShells) cascos de menos de 12 caras") }
    if shells.isEmpty { problems.append("el STEP no tiene cascos") }
    if interiorEdges > 0 && Double(wrongWayEdges) / Double(interiorEdges) > 0.0005 {
        problems.append("\(wrongWayEdges) de \(interiorEdges) aristas con las caras en sentidos contrarios")
    }
    let biggest = shellSizes.sorted(by: >).prefix(5).map { String($0) }.joined(separator: ", ")
    print("validación del STEP: \(points.count) puntos, \(loops.count) caras, \(shells.count) cascos (mayores: \(biggest)), "
          + "aristas con sentido contrario: \(wrongWayEdges) de \(interiorEdges), "
          + (problems.isEmpty ? "sin problemas" : problems.joined(separator: "; ")))
    return problems
}

/// Revisa el STL escrito como lo haría un programa de CAD o de mallas: tamaño exacto (84 + 50 bytes por triángulo),
/// encabezado que no parezca STL de texto, números finitos, triángulos sin degenerar, normales acordes con el giro de
/// los vértices y caras vecinas con el mismo sentido (la misma comprobación que el STEP).
/// El visor 3D de la app abre el STL con `StlReader`: tiene que devolver la misma malla (en metros) y rechazar
/// archivos que no sean un STL binario completo.
func checkStlReader(_ url: URL, faces: Int, original: TriMesh, label: String) {
    do {
        let back = try StlReader.read(url: url)
        if back.triangleCount != faces {
            fail("\(label): el lector de la app leyó \(back.triangleCount) triángulos y el STL tiene \(faces)")
        }
        // cada vértice del STL se repite en varios triángulos: al unirlos quedan entre 1/3 y 3 vértices por cara
        if back.vertices.count > 3 * back.triangleCount || back.vertices.count < back.triangleCount / 3 {
            fail("\(label): el lector unió mal los vértices (\(back.vertices.count) para \(back.triangleCount) triángulos)")
        }
        var repeated = 0
        var outOfRange = 0
        for t in 0..<back.triangleCount {
            let a = back.triangles[3 * t], b = back.triangles[3 * t + 1], c = back.triangles[3 * t + 2]
            if a == b || b == c || a == c { repeated += 1 }
            let n = Int32(back.vertices.count)
            if a < 0 || b < 0 || c < 0 || a >= n || b >= n || c >= n { outOfRange += 1 }
        }
        if repeated > 0 { fail("\(label): el lector devolvió \(repeated) triángulos con vértices repetidos") }
        if outOfRange > 0 { fail("\(label): el lector devolvió \(outOfRange) triángulos con índices fuera de rango") }
        if let b0 = original.bounds, let b1 = back.bounds {
            let tol: Float = 1e-4          // 0.1 mm
            let inside = b1.lo.x >= b0.lo.x - tol && b1.lo.y >= b0.lo.y - tol && b1.lo.z >= b0.lo.z - tol
                      && b1.hi.x <= b0.hi.x + tol && b1.hi.y <= b0.hi.y + tol && b1.hi.z <= b0.hi.z + tol
            if !inside { fail("\(label): la caja del STL leído no cabe en la de la malla original") }
            let d0 = b0.hi - b0.lo, d1 = b1.hi - b1.lo
            print(String(format: "lectura del STL en la app: %d vértices, %d triángulos, caja %.0f × %.0f × %.0f mm (original %.0f × %.0f × %.0f mm)",
                         back.vertices.count, back.triangleCount, d1.x * 1000, d1.y * 1000, d1.z * 1000,
                         d0.x * 1000, d0.y * 1000, d0.z * 1000))
        }
    } catch {
        fail("\(label): el lector de la app no pudo leer el STL: \(error)")
    }
    // un archivo cortado o que no es STL no debe abrirse (sin cerrar la app)
    if let full = try? Data(contentsOf: url) {
        let tmp = url.deletingLastPathComponent().appendingPathComponent("prueba_lector_roto.stl")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let cases: [(String, Data)] = [
            ("cortado (faltan 10 bytes)", full.prefix(full.count - 10)),
            ("solo el encabezado", full.prefix(84)),
            ("vacío", Data()),
            ("texto", Data("solid prueba\nendsolid prueba\n".utf8)),
        ]
        for (name, bytes) in cases {
            try? Data(bytes).write(to: tmp)
            if (try? StlReader.read(url: tmp)) != nil { fail("\(label): el lector aceptó un STL \(name)") }
        }
    }
}

func validateStl(_ url: URL, expectedFaces: Int) -> [String] {
    guard let data = try? Data(contentsOf: url) else { return ["no se pudo leer el STL"] }
    var problems: [String] = []
    if data.count < 84 { return ["el STL es demasiado corto (\(data.count) bytes)"] }
    func u32(_ o: Int) -> UInt32 {
        UInt32(data[o]) | (UInt32(data[o + 1]) << 8) | (UInt32(data[o + 2]) << 16) | (UInt32(data[o + 3]) << 24)
    }
    func f32(_ o: Int) -> Float { Float(bitPattern: u32(o)) }
    if String(decoding: data[0..<5], as: UTF8.self).lowercased() == "solid" {
        problems.append("el encabezado empieza con «solid» (algunos programas lo tomarían por un STL de texto)")
    }
    let n = Int(u32(80))
    if n != expectedFaces { problems.append("el STL dice \(n) triángulos y el STEP \(expectedFaces)") }
    if data.count != 84 + 50 * n { problems.append("el STL pesa \(data.count) bytes y tendría que pesar \(84 + 50 * n)") }
    if data.count < 84 + 50 * n { return problems }          // si no, se leería fuera del archivo

    struct V: Hashable { var x: UInt32; var y: UInt32; var z: UInt32 }
    var ids: [V: Int32] = [:]
    var edgeInfo: [UInt64: UInt8] = [:]       // bit 0: sentido del primer recorrido; bits 1-2: cuántas caras la usan (hasta 3)
    var interior = 0, wrongWay = 0, nonManifold = 0
    var nonFinite = 0, repeated = 0, degenerate = 0, badNormal = 0, badAttr = 0
    func vertexID(_ o: Int) -> Int32 {
        let key = V(x: u32(o), y: u32(o + 4), z: u32(o + 8))
        if let id = ids[key] { return id }
        let id = Int32(ids.count)
        ids[key] = id
        return id
    }
    func visit(_ a: Int32, _ b: Int32) {
        let key = (UInt64(UInt32(min(a, b))) << 32) | UInt64(UInt32(max(a, b)))
        let way: UInt8 = a < b ? 1 : 0
        if let info = edgeInfo[key] {
            let cnt = info >> 1
            if cnt == 1 {
                interior += 1
                if (info & 1) == way { wrongWay += 1 }      // las dos caras la recorren en el mismo sentido
            } else {
                nonManifold += 1
            }
            edgeInfo[key] = (min(cnt + 1, 3) << 1) | (info & 1)
        } else {
            edgeInfo[key] = (1 << 1) | way
        }
    }
    for i in 0..<n {
        let o = 84 + 50 * i
        var finite = true
        for k in 0..<12 where !f32(o + 4 * k).isFinite { finite = false }
        if !finite { nonFinite += 1; continue }
        if data[o + 48] != 0 || data[o + 49] != 0 { badAttr += 1 }
        let nrm = SIMD3<Double>(Double(f32(o)), Double(f32(o + 4)), Double(f32(o + 8)))
        let p0 = SIMD3<Double>(Double(f32(o + 12)), Double(f32(o + 16)), Double(f32(o + 20)))
        let p1 = SIMD3<Double>(Double(f32(o + 24)), Double(f32(o + 28)), Double(f32(o + 32)))
        let p2 = SIMD3<Double>(Double(f32(o + 36)), Double(f32(o + 40)), Double(f32(o + 44)))
        let a = vertexID(o + 12), b = vertexID(o + 24), c = vertexID(o + 36)
        if a == b || b == c || a == c { repeated += 1; continue }
        let e1 = p1 - p0, e2 = p2 - p0
        let cr = SIMD3<Double>(e1.y * e2.z - e1.z * e2.y, e1.z * e2.x - e1.x * e2.z, e1.x * e2.y - e1.y * e2.x)
        let len = (cr.x * cr.x + cr.y * cr.y + cr.z * cr.z).squareRoot()
        if !(len > 0) { degenerate += 1; continue }
        let dot = (cr.x * nrm.x + cr.y * nrm.y + cr.z * nrm.z) / len
        if !(dot > 0.9) { badNormal += 1 }
        visit(a, b)
        visit(b, c)
        visit(c, a)
    }
    var open = 0
    for (_, info) in edgeInfo where (info >> 1) == 1 { open += 1 }
    if nonFinite > 0 { problems.append("\(nonFinite) triángulos con números que no son finitos") }
    if repeated > 0 { problems.append("\(repeated) triángulos con un vértice repetido") }
    if degenerate > 0 { problems.append("\(degenerate) triángulos de área cero") }
    if badAttr > 0 { problems.append("\(badAttr) triángulos con el atributo distinto de cero") }
    if badNormal * 1000 > max(n, 1) { problems.append("\(badNormal) normales que no concuerdan con el giro de los vértices") }
    if interior > 0 && Double(wrongWay) / Double(interior) > 0.0005 {
        problems.append("\(wrongWay) de \(interior) aristas con las caras en sentidos contrarios")
    }
    print("validación del STL: \(n) triángulos, \(ids.count) vértices únicos, \(data.count) bytes, "
          + "aristas con sentido contrario: \(wrongWay) de \(interior), aristas con más de 2 caras: \(nonManifold), "
          + "aristas de borde: \(open), normales dudosas: \(badNormal), "
          + (problems.isEmpty ? "sin problemas" : problems.joined(separator: "; ")))
    return problems
}

func fail(_ text: String) {
    print("FALLO: \(text)")
    failures.append(text)
}

// MARK: 1) modelos completos

var summary = ""
do {
  for (target, scale) in runs {
    let name = matrix ? "matriz_s\(Int(scale * 10))_t\(target)" : "modelo_\(target)"
    let stepURL = outDir.appendingPathComponent("\(name).step")
    try? FileManager.default.removeItem(at: stepURL)
    print("\n=== objetivo \(target) caras, escala de vóxel \(scale) ===")
    let tStart = Date()
    var lastStage = ""
    do {
        let r = try ModelPipeline.build(
            framesDir: framesDir, targetFaces: target, voxelScale: scale, outputURL: stepURL,
            progress: { p, text, force in
                if force, let text = text, text != lastStage {
                    lastStage = text
                    print("\(stamp()) \(String(format: "%.2f", p)) \(text)")
                }
            },
            isCancelled: { false })
        let secs = Date().timeIntervalSince(tStart)
        try writeMeshBin(r.mesh, to: outDir.appendingPathComponent("\(name).bin"))
        let size = (try? FileManager.default.attributesOfItem(atPath: stepURL.path)[.size] as? Int) ?? 0
        let line = String(format: "escala=%.1f objetivo=%d voxel_mm=%.2f area_m2=%.2f triangulos_crudos=%d limpios=%d finales=%d "
                          + "cascos_cerrados=%d cascos_abiertos=%d step_bytes=%d segundos=%.1f pico_MB=%.0f dims=%@",
                          Double(scale), target, Double(r.voxel) * 1000, r.area, r.rawTriangles, r.cleanTriangles, r.faces,
                          r.closedShells, r.openShells, size, secs, peakMB(), r.dimensions)
        print("RESULTADO \(line)")
        summary += line + "\n"
        if r.faces < 100 { fail("objetivo \(target): casi sin caras (\(r.faces))") }
        if size < 1000 { fail("objetivo \(target): el STEP casi no pesa (\(size) bytes)") }
        if r.bytes != size { fail("objetivo \(target): bytes del escritor (\(r.bytes)) ≠ tamaño del archivo (\(size))") }
        let stlURL = stepURL.deletingPathExtension().appendingPathExtension("stl")
        if matrix {
            try? FileManager.default.removeItem(at: stepURL)
            try? FileManager.default.removeItem(at: stlURL)
        } else {
            for problem in validateStep(stepURL) { fail("objetivo \(target): STEP con problemas: \(problem)") }
            if r.stlURL == nil {
                fail("objetivo \(target): no se escribió el STL")
            } else {
                let stlSize = (try? FileManager.default.attributesOfItem(atPath: stlURL.path)[.size] as? Int) ?? 0
                if r.stlBytes != stlSize { fail("objetivo \(target): bytes del STL (\(r.stlBytes)) ≠ tamaño del archivo (\(stlSize))") }
                if stlSize != 84 + 50 * r.faces {
                    fail("objetivo \(target): el STL pesa \(stlSize) bytes y con \(r.faces) caras tendría que pesar \(84 + 50 * r.faces)")
                }
                for problem in validateStl(stlURL, expectedFaces: r.faces) { fail("objetivo \(target): STL con problemas: \(problem)") }
                checkStlReader(stlURL, faces: r.faces, original: r.mesh, label: "objetivo \(target)")
            }
        }
    } catch {
        fail("objetivo \(target): \(error.localizedDescription)")
    }
  }
}


// MARK: 1b) objeto encuadrado (--objeto)

if let k = args.firstIndex(of: "--objeto"), k + 1 < args.count {
    let v = args[k + 1].split(separator: ",").compactMap { Float($0) }
    if v.count != 6 {
        fail("--objeto necesita 6 números: cx,cy,cz,hx,hy,hz")
    } else {
        let want = CropBox(center: SIMD3<Float>(v[0], v[1], v[2]), half: SIMD3<Float>(v[3], v[4], v[5]))
        print("\n=== objeto encuadrado: centro \(want.center) medio \(want.half) ===")

        // zonas.json tal como lo escribe la app (FocusZone.json) y como lo lee el modelado del iPhone
        let zdir = outDir.appendingPathComponent("zonas_prueba")
        try? FileManager.default.removeItem(at: zdir)
        try? FileManager.default.createDirectory(at: zdir, withIntermediateDirectories: true)
        let zone: [String: Any] = ["id": "t1", "nombre": "Objeto 1",
                                   "centro": [want.center.x, want.center.y, want.center.z],
                                   "medio": [want.half.x, want.half.y, want.half.z]]
        // tres cajas inservibles que se tienen que ignorar: sin números, demasiado chica y gigante
        let junk: [[String: Any]] = [["id": "m1", "centro": [0, 0], "medio": [1, 1, 1]],
                                     ["id": "m2", "centro": [0, 0, 0], "medio": [0.001, 0.001, 0.001]],
                                     ["id": "m3", "centro": [0, 0, 0], "medio": [9, 9, 9]]]
        var loaded: [CropBox] = []
        do {
            let data = try JSONSerialization.data(withJSONObject: ["zonas": [zone] + junk])
            try data.write(to: zdir.appendingPathComponent(ObjectCrop.fileName))
            loaded = ObjectCrop.load(directory: zdir)
            if loaded.count != 1 {
                fail("objeto: zonas.json con 1 caja buena y 3 inservibles dio \(loaded.count) cajas")
            } else if simd_length(loaded[0].center - want.center) > 1e-5 || simd_length(loaded[0].half - want.half) > 1e-5 {
                fail("objeto: la caja leída de zonas.json no es la que se escribió")
            }
            // un zonas.json roto o que no existe no debe cerrar nada: sin cajas
            try Data("esto no es json".utf8).write(to: zdir.appendingPathComponent(ObjectCrop.fileName))
            if !ObjectCrop.load(directory: zdir).isEmpty { fail("objeto: un zonas.json roto debería dar cero cajas") }
            if !ObjectCrop.load(directory: zdir.appendingPathComponent("no_existe")).isEmpty {
                fail("objeto: una carpeta sin zonas.json debería dar cero cajas")
            }
        } catch {
            fail("objeto: no se pudo probar zonas.json: \(error)")
        }
        if loaded.isEmpty { loaded = [want] }

        let stepURL = outDir.appendingPathComponent("objeto.step")
        let stlURL = outDir.appendingPathComponent("objeto.stl")
        try? FileManager.default.removeItem(at: stepURL)
        try? FileManager.default.removeItem(at: stlURL)
        let tStart = Date()
        var lastStage = ""
        do {
            let r = try ModelPipeline.build(
                framesDir: framesDir, targetFaces: 150_000, voxelScale: 1, outputURL: stepURL,
                crop: loaded, stepFaces: 20_000,
                progress: { p, text, force in
                    if force, let text = text, text != lastStage {
                        lastStage = text
                        print("\(stamp()) \(String(format: "%.2f", p)) \(text)")
                    }
                },
                isCancelled: { false })
            let secs = Date().timeIntervalSince(tStart)
            try writeMeshBin(r.mesh, to: outDir.appendingPathComponent("objeto.bin"))
            let size = (try? FileManager.default.attributesOfItem(atPath: stepURL.path)[.size] as? Int) ?? 0
            let line = String(format: "objeto voxel_mm=%.2f area_m2=%.3f triangulos_crudos=%d limpios=%d caras_stl=%d caras_step=%d "
                              + "step_bytes=%d stl_bytes=%d segundos=%.1f pico_MB=%.0f dims=%@",
                              Double(r.voxel) * 1000, r.area, r.rawTriangles, r.cleanTriangles, r.stlFaces, r.faces,
                              size, r.stlBytes, secs, peakMB(), r.dimensions)
            print("RESULTADO \(line)")
            summary += line + "\n"

            if r.voxel > 0.0025 { fail("objeto: el vóxel debía ser de 2 mm y fue de \(Double(r.voxel) * 1000) mm") }
            if r.stlFaces < 1000 { fail("objeto: casi sin caras en el STL (\(r.stlFaces))") }
            if r.stlFaces <= r.faces { fail("objeto: el STL (\(r.stlFaces) caras) debía tener más detalle que el STEP (\(r.faces))") }
            if r.faces > 21_000 { fail("objeto: el STEP ligero pasó de 20 mil caras (\(r.faces))") }
            if r.bytes != size { fail("objeto: bytes del escritor (\(r.bytes)) ≠ tamaño del archivo (\(size))") }

            // lo modelado no se sale de la caja (4 mm de margen del recorte + lo que se pueda mover un vértice al simplificar)
            if let b = r.mesh.bounds {
                let lo = want.center - want.half, hi = want.center + want.half
                let out = max(max(lo.x - b.lo.x, lo.y - b.lo.y, lo.z - b.lo.z), max(b.hi.x - hi.x, b.hi.y - hi.y, b.hi.z - hi.z))
                print(String(format: "la malla se sale de la caja hasta %.1f mm; mide %.0f × %.0f × %.0f mm (caja %.0f × %.0f × %.0f mm)",
                             Double(out) * 1000, Double(b.hi.x - b.lo.x) * 1000, Double(b.hi.y - b.lo.y) * 1000,
                             Double(b.hi.z - b.lo.z) * 1000, Double(want.half.x) * 2000, Double(want.half.y) * 2000,
                             Double(want.half.z) * 2000))
                if out > 0.02 { fail("objeto: la malla se sale \(Int(out * 1000)) mm de la caja") }
            }

            // error contra las 6 caras reales (si se dieron con --planos)
            if let kp = args.firstIndex(of: "--planos"), kp + 1 < args.count {
                let pl = args[kp + 1].split(separator: ",").compactMap { Float($0) }
                if pl.count == 6 {
                    var worst: Float = 0
                    for axis in 0..<3 {
                        for side in 0..<2 {
                            let plane = pl[axis * 2 + side]
                            var errs: [Float] = []
                            for p in r.mesh.vertices {
                                let c = [p.x, p.y, p.z]
                                let o1 = (axis + 1) % 3, o2 = (axis + 2) % 3
                                // solo puntos bien adentro de la cara (a 2 cm de sus orillas) y a menos de 2 cm del plano
                                let inFace = c[o1] > min(pl[o1 * 2], pl[o1 * 2 + 1]) + 0.02 && c[o1] < max(pl[o1 * 2], pl[o1 * 2 + 1]) - 0.02
                                           && c[o2] > min(pl[o2 * 2], pl[o2 * 2 + 1]) + 0.02 && c[o2] < max(pl[o2 * 2], pl[o2 * 2 + 1]) - 0.02
                                if inFace && abs(c[axis] - plane) < 0.02 { errs.append(c[axis] - plane) }
                            }
                            if errs.count < 200 { print("cara \(["x", "y", "z"][axis])\(side): \(errs.count) vértices (no se vio lo suficiente para medirla)"); continue }
                            errs.sort()
                            let med = errs[errs.count / 2]
                            let spread = errs[errs.count * 9 / 10] - errs[errs.count / 10]
                            print(String(format: "cara %@%d: %d vértices, mediana %.1f mm, dispersión 10–90 %% %.1f mm",
                                         ["x", "y", "z"][axis], side, errs.count, Double(med) * 1000, Double(spread) * 1000))
                            worst = max(worst, abs(med))
                        }
                    }
                    print(String(format: "peor sesgo de una cara: %.1f mm", Double(worst) * 1000))
                    if worst > 0.015 { fail("objeto: una cara quedó a \(Int(worst * 1000)) mm de su lugar real") }
                }
            }

            for problem in validateStep(stepURL) { fail("objeto: STEP con problemas: \(problem)") }
            if r.stlURL == nil {
                fail("objeto: no se escribió el STL")
            } else {
                let stlSize = (try? FileManager.default.attributesOfItem(atPath: stlURL.path)[.size] as? Int) ?? 0
                if r.stlBytes != stlSize { fail("objeto: bytes del STL (\(r.stlBytes)) ≠ tamaño del archivo (\(stlSize))") }
                if stlSize != 84 + 50 * r.stlFaces {
                    fail("objeto: el STL pesa \(stlSize) bytes y con \(r.stlFaces) caras tendría que pesar \(84 + 50 * r.stlFaces)")
                }
                for problem in validateStl(stlURL, expectedFaces: r.stlFaces) { fail("objeto: STL con problemas: \(problem)") }
                checkStlReader(stlURL, faces: r.stlFaces, original: r.mesh, label: "objeto")
            }
        } catch {
            fail("objeto: \(error.localizedDescription)")
        }
    }
}

if extras {
    // MARK: 2) cancelar en medio de la fusión

    do {
        print("\n=== cancelar durante la fusión ===")
        let stepURL = outDir.appendingPathComponent("cancelado_fusion.step")
        try? FileManager.default.removeItem(at: stepURL)
        var views = 0
        var cancelled = false
        do {
            _ = try ModelPipeline.build(
                framesDir: framesDir, targetFaces: 20_000, outputURL: stepURL,
                progress: { _, text, _ in
                    if let text = text, text.hasPrefix("Uniendo la profundidad") { views += 1 }
                },
                isCancelled: { views >= 5 })
        } catch is ModelPipeline.Cancelled {
            cancelled = true
        } catch {
            fail("cancelar en la fusión lanzó otro error: \(error)")
        }
        if !cancelled { fail("cancelar en la fusión no detuvo el proceso") }
        if FileManager.default.fileExists(atPath: stepURL.path) { fail("al cancelar en la fusión quedó un STEP a medias") }
        if FileManager.default.fileExists(atPath: stepURL.deletingPathExtension().appendingPathExtension("stl").path) {
            fail("al cancelar en la fusión quedó un STL a medias")
        }
        print("\(stamp()) cancelado tras \(views) vistas: \(cancelled ? "ok" : "MAL")")
    }

    // MARK: 3) cancelar durante la simplificación y durante la escritura

    for (label, minFraction) in [("simplificación", 0.72), ("escritura del STEP", 0.95), ("escritura del STL", 1.0)] {
        print("\n=== cancelar durante la \(label) ===")
        let stepURL = outDir.appendingPathComponent("cancelado_\(Int(minFraction * 100)).step")
        try? FileManager.default.removeItem(at: stepURL)
        var reached = false
        var cancelled = false
        do {
            _ = try ModelPipeline.build(
                framesDir: framesDir, targetFaces: 20_000, outputURL: stepURL,
                progress: { p, _, _ in if p >= minFraction { reached = true } },
                isCancelled: { reached })
        } catch is ModelPipeline.Cancelled {
            cancelled = true
        } catch let e as StepWriter.StepError {
            if case .cancelled = e { cancelled = true } else { fail("cancelar (\(label)): StepError inesperado \(e)") }
        } catch {
            fail("cancelar (\(label)) lanzó otro error: \(error)")
        }
        if !cancelled { fail("cancelar durante la \(label) no detuvo el proceso") }
        if FileManager.default.fileExists(atPath: stepURL.path) { fail("al cancelar (\(label)) quedó un STEP a medias") }
        if FileManager.default.fileExists(atPath: stepURL.deletingPathExtension().appendingPathExtension("stl").path) {
            fail("al cancelar (\(label)) quedó un STL a medias")
        }
        print("\(stamp()) \(label): \(cancelled ? "ok" : "MAL")")
    }

    // MARK: 4) escaneo sin vistas con profundidad

    do {
        print("\n=== escaneo sin profundidad ===")
        let empty = outDir.appendingPathComponent("vacio")
        try? FileManager.default.removeItem(at: empty)
        try FileManager.default.createDirectory(at: empty, withIntermediateDirectories: true)
        for f in ["meta.json", "frames.jsonl"] {
            try FileManager.default.copyItem(at: framesDir.appendingPathComponent(f), to: empty.appendingPathComponent(f))
        }
        do {
            _ = try ModelPipeline.build(framesDir: empty, targetFaces: 20_000,
                                        outputURL: outDir.appendingPathComponent("vacio.step"),
                                        progress: { _, _, _ in }, isCancelled: { false })
            fail("un escaneo sin profundidad debería fallar")
        } catch ModelPipeline.Failure.tooFewFrames {
            print("\(stamp()) escaneo sin profundidad: ok (\(ModelPipeline.Failure.tooFewFrames.localizedDescription))")
        } catch {
            fail("un escaneo sin profundidad lanzó otro error: \(error)")
        }
    }

    // MARK: 4b) objeto sin superficie dentro de la caja

    if args.contains("--objeto") {
        print("\n=== objeto: caja sin superficie ===")
        let far = CropBox(center: SIMD3<Float>(8, 8, 8), half: SIMD3<Float>(0.1, 0.1, 0.1))
        let stepURL = outDir.appendingPathComponent("objeto_vacio.step")
        do {
            _ = try ModelPipeline.build(framesDir: framesDir, targetFaces: 20_000, outputURL: stepURL, crop: [far],
                                        stepFaces: 5_000, progress: { _, _, _ in }, isCancelled: { false })
            fail("una caja sin superficie debería fallar")
        } catch ModelPipeline.Failure.noSurfaceInBox {
            print("\(stamp()) caja sin superficie: ok (\(ModelPipeline.Failure.noSurfaceInBox.localizedDescription))")
        } catch {
            fail("una caja sin superficie lanzó otro error: \(error)")
        }
        if FileManager.default.fileExists(atPath: stepURL.path) { fail("la caja sin superficie dejó un STEP") }
    }
}

try? summary.write(to: outDir.appendingPathComponent("resumen_prueba.txt"), atomically: true, encoding: .utf8)
print("\n\(stamp()) fin; fallos: \(failures.count)")
for f in failures { print(" - \(f)") }
exit(failures.isEmpty ? 0 : 1)
