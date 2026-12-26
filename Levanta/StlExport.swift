import Foundation

/// Escritor de archivos STL binarios con la misma malla (ya unida y filtrada) que escribe el STEP.
///
/// Por qué existe: SolidWorks abre muy despacio un STEP hecho de decenas de miles de caras planas (crea y cose
/// cada cara una por una), pero abre un STL como cuerpo de malla en segundos. Mismas unidades (mm) y mismos ejes
/// (Y hacia arriba) que el STEP, así que los dos archivos coinciden al encimarlos, sin mover nada.
///
/// Formato (binario, little-endian): 80 bytes de encabezado, UInt32 con la cantidad de triángulos y, por cada
/// triángulo, 12 Float32 (normal y 3 vértices) y 2 bytes de atributo en cero = 50 bytes. Tamaño = 84 + 50 × triángulos.
enum StlWriter {

    /// Escribe en `url` los triángulos listados en `groups` (índices de triángulo dentro de `triangles`, que lleva
    /// 3 índices de punto por triángulo) con los puntos `points`, en milímetros. Devuelve el tamaño del archivo y
    /// los triángulos escritos. Si algo falla o se cancela no deja un archivo a medias.
    @discardableResult
    static func write(points: [SIMD3<Double>], triangles: [Int32], groups: [[Int32]], to url: URL,
                      isCancelled: (() -> Bool)? = nil) throws -> (bytes: Int, faces: Int) {
        var total = 0
        for g in groups { total += g.count }
        if total == 0 { throw StepWriter.StepError.empty }
        if let cancel = isCancelled, cancel() { throw StepWriter.StepError.cancelled }

        let fm = FileManager.default
        if fm.fileExists(atPath: url.path) { try fm.removeItem(at: url) }
        fm.createFile(atPath: url.path, contents: nil)
        let handle = try FileHandle(forWritingTo: url)
        var ok = false
        defer {
            try? handle.close()
            if !ok { try? fm.removeItem(at: url) }
        }

        // 80 bytes de encabezado (no debe empezar con «solid»: algunos programas lo tomarían por un STL de texto)
        // y la cantidad de triángulos
        var head = [UInt8](repeating: 0x20, count: 80)
        for (i, byte) in "Levanta - malla en milimetros".utf8.enumerated() where i < 80 { head[i] = byte }
        let count = UInt32(truncatingIfNeeded: total)
        head.append(UInt8(truncatingIfNeeded: count))
        head.append(UInt8(truncatingIfNeeded: count >> 8))
        head.append(UInt8(truncatingIfNeeded: count >> 16))
        head.append(UInt8(truncatingIfNeeded: count >> 24))
        try handle.write(contentsOf: Data(head))
        var written = head.count

        // triángulos por trozos de 1 MB
        let perChunk = 20_000
        var buf = [UInt8](repeating: 0, count: perChunk * 50)
        var inBuf = 0
        var done = 0

        func put(_ v: Float, _ o: Int) {
            let bits = v.bitPattern
            buf[o] = UInt8(truncatingIfNeeded: bits)
            buf[o + 1] = UInt8(truncatingIfNeeded: bits >> 8)
            buf[o + 2] = UInt8(truncatingIfNeeded: bits >> 16)
            buf[o + 3] = UInt8(truncatingIfNeeded: bits >> 24)
        }
        func flush() throws {
            if inBuf == 0 { return }
            try handle.write(contentsOf: Data(buf[0..<(inBuf * 50)]))
            written += inBuf * 50
            inBuf = 0
        }

        for g in groups {
            for t32 in g {
                let t = Int(t32)
                let p0 = points[Int(triangles[3 * t])]
                let p1 = points[Int(triangles[3 * t + 1])]
                let p2 = points[Int(triangles[3 * t + 2])]
                let e1 = p1 - p0
                let e2 = p2 - p0
                var n = SIMD3<Double>(e1.y * e2.z - e1.z * e2.y, e1.z * e2.x - e1.x * e2.z, e1.x * e2.y - e1.y * e2.x)
                let ln = (n.x * n.x + n.y * n.y + n.z * n.z).squareRoot()
                n = ln > 0 ? n / ln : SIMD3<Double>(0, 0, 0)
                let o = inBuf * 50
                put(Float(n.x), o)
                put(Float(n.y), o + 4)
                put(Float(n.z), o + 8)
                put(Float(p0.x), o + 12)
                put(Float(p0.y), o + 16)
                put(Float(p0.z), o + 20)
                put(Float(p1.x), o + 24)
                put(Float(p1.y), o + 28)
                put(Float(p1.z), o + 32)
                put(Float(p2.x), o + 36)
                put(Float(p2.y), o + 40)
                put(Float(p2.z), o + 44)
                buf[o + 48] = 0
                buf[o + 49] = 0
                inBuf += 1
                done += 1
                if inBuf == perChunk {
                    try flush()
                    if let cancel = isCancelled, cancel() { throw StepWriter.StepError.cancelled }
                }
            }
        }
        try flush()
        ok = true
        return (written, done)
    }
}
