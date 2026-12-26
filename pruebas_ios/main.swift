import Foundation

// Prueba, en una Mac, del mismo código de modelado que corre en el iPhone (Levanta/ModelPipeline.swift y
// los archivos que usa). Lee una carpeta de vistas con el formato de la app, arma el modelo con varios
// niveles de detalle y deja el STEP y la malla final para revisarlos.
//
// Uso: prueba_modelado <carpeta_vistas> <carpeta_salida> <objetivo[,objetivo…]> [--solo]
// Con --solo no corre las pruebas de cancelar ni la del escaneo vacío (sirve para medir la memoria de cada
// nivel de detalle por separado).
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
let targets = args[3].split(separator: ",").compactMap { Int($0) }
let matrix = args.contains("--matriz")
let extras = !args.contains("--solo") && !matrix
// con --matriz se prueban varias escalas de vóxel (cada una multiplica el vóxel que elige el programa)
let scales: [Float] = matrix ? [1.0, 1.5, 2.0, 3.0, 4.0] : [1.0]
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

func fail(_ text: String) {
    print("FALLO: \(text)")
    failures.append(text)
}

// MARK: 1) modelos completos

var summary = ""
for scale in scales {
  for target in targets {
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
        if matrix { try? FileManager.default.removeItem(at: stepURL) }
    } catch {
        fail("objetivo \(target): \(error.localizedDescription)")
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
        print("\(stamp()) cancelado tras \(views) vistas: \(cancelled ? "ok" : "MAL")")
    }

    // MARK: 3) cancelar durante la simplificación y durante la escritura

    for (label, minFraction) in [("simplificación", 0.72), ("escritura del STEP", 0.95)] {
        print("\n=== cancelar durante la \(label) ===")
        let stepURL = outDir.appendingPathComponent("cancelado_\(minFraction).step")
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
}

try? summary.write(to: outDir.appendingPathComponent("resumen_prueba.txt"), atomically: true, encoding: .utf8)
print("\n\(stamp()) fin; fallos: \(failures.count)")
for f in failures { print(" - \(f)") }
exit(failures.isEmpty ? 0 : 1)
