import Foundation

// Prueba, en una Mac, de la nube a detalle del objeto encuadrado (Levanta/FineCloud.swift), la misma que corre en el
// iPhone: lee las fotos JPEG con ImageIO, la arma, la guarda, la vuelve a leer y revisa lo básico.
//
// Uso: prueba_nube <carpeta_vistas> <salida.ply>
//
// Termina con código distinto de 0 si algo falla.

setvbuf(stdout, nil, _IOLBF, 0)

let args = CommandLine.arguments
guard args.count >= 3 else {
    print("uso: prueba_nube <carpeta_vistas> <salida.ply>")
    exit(2)
}
let dir = URL(fileURLWithPath: args[1])
let out = URL(fileURLWithPath: args[2])
let boxes = ObjectCrop.load(directory: dir)
let start = Date()
var failures: [String] = []

func stamp() -> String {
    var u = rusage()
    getrusage(RUSAGE_SELF, &u)
    return String(format: "[%5.1f s, pico %4.0f MB]", Date().timeIntervalSince(start), Double(u.ru_maxrss) / 1_048_576)
}

do {
    var last = ""
    let cloud = try FineCloud.build(framesDir: dir, boxes: boxes, progress: { p, stage in
        if stage != last {
            last = stage
            print("\(stamp()) \(Int(p * 100)) % \(stage)")
        }
    })
    let b = cloud.bounds
    let size = b.hi - b.lo
    print("\(stamp()) \(cloud.count) puntos con \(cloud.views) tomas, uno cada \(cloud.spacing * 1000) mm; "
          + String(format: "mide %.1f × %.1f × %.1f cm", size.x * 100, size.z * 100, size.y * 100))
    if cloud.count < 50_000 { failures.append("muy pocos puntos: \(cloud.count)") }
    if !cloud.points.allSatisfy({ ObjectCrop.contains(boxes, $0, margin: 0.006) }) {
        failures.append("hay puntos fuera de la caja")
    }
    // si las fotos no se leyeran bien, todo saldría del mismo color
    var lo = [255, 255, 255], hi = [0, 0, 0]
    for i in 0..<cloud.count {
        for k in 0..<3 {
            let v = Int(cloud.colors[i * 3 + k])
            lo[k] = min(lo[k], v)
            hi[k] = max(hi[k], v)
        }
    }
    print("colores de \(lo) a \(hi)")
    if hi[0] - lo[0] < 100 { failures.append("los colores no varían: las fotos no se leyeron") }
    try FineCloud.writePLY(cloud, to: out)
    if let back = FineCloud.readPLY(out) {
        if back.points != cloud.points || back.colors != cloud.colors { failures.append("el PLY releído no es igual") }
        if abs(back.spacing - cloud.spacing) > 1e-6 { failures.append("el PLY no conserva la separación") }
    } else {
        failures.append("no se pudo releer el PLY")
    }
    if let small = FineCloud.readPLY(out, maxPoints: 10_000) {
        if small.count > 10_000 || small.fileCount != cloud.count { failures.append("la lectura reducida falla") }
    } else {
        failures.append("no se pudo leer reducido")
    }
} catch {
    print("error: \(error.localizedDescription)")
    exit(1)
}

// cancelar y sin objeto encuadrado
do {
    _ = try FineCloud.build(framesDir: dir, boxes: boxes, isCancelled: { true })
    failures.append("cancelar no detuvo el trabajo")
} catch is FineCloud.Cancelled {
    print("cancelar: bien")
} catch {
    failures.append("cancelar dio otro error: \(error.localizedDescription)")
}
do {
    _ = try FineCloud.build(framesDir: dir, boxes: [])
    failures.append("sin caja no avisó")
} catch {
    print("sin caja: \(error.localizedDescription)")
}

if failures.isEmpty {
    print("\(stamp()) TODO BIEN")
    exit(0)
}
print("FALLÓ: \(failures.joined(separator: " · "))")
exit(1)
