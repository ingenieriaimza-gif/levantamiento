import Foundation
import simd

/// Caja de un objeto encuadrado en el iPhone: alineada con los ejes del mundo (Y arriba), en metros.
/// Es la misma caja que se guarda en `zonas.json` (y que usa la PC para reconstruir esa pieza a 2 mm).
/// Solo usa Foundation, así que el mismo código se prueba en una Mac (carpeta pruebas_ios).
struct CropBox: Equatable {
    var center: SIMD3<Float>
    var half: SIMD3<Float>          // medio tamaño en cada eje

    func contains(_ p: SIMD3<Float>, margin: Float = 0) -> Bool {
        let d = simd_abs(p - center)
        return d.x <= half.x + margin && d.y <= half.y + margin && d.z <= half.z + margin
    }

    /// Superficie de la caja (m²): da una idea de cuánta superficie puede caber dentro.
    var surface: Float { 8 * (half.x * half.y + half.y * half.z + half.x * half.z) }
}

enum ObjectCrop {
    static let fileName = "zonas.json"

    /// Cajas de los objetos encuadrados de una carpeta de vistas (RGBD_…): `zonas.json` con
    /// {"zonas":[{"centro":[x,y,z],"medio":[x,y,z], …}]}. Lo que no se entiende se ignora.
    static func load(directory: URL) -> [CropBox] {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent(fileName)),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let list = obj["zonas"] as? [[String: Any]] else { return [] }
        var out: [CropBox] = []
        for z in list {
            guard let c = z["centro"] as? [NSNumber], c.count == 3,
                  let h = z["medio"] as? [NSNumber], h.count == 3 else { continue }
            let center = SIMD3<Float>(c[0].floatValue, c[1].floatValue, c[2].floatValue)
            let half = SIMD3<Float>(h[0].floatValue, h[1].floatValue, h[2].floatValue)
            let finite = center.x.isFinite && center.y.isFinite && center.z.isFinite
                && half.x.isFinite && half.y.isFinite && half.z.isFinite
            // una caja de menos de 1 cm o de más de 3 m no es un objeto
            guard finite, half.x >= 0.005, half.y >= 0.005, half.z >= 0.005,
                  half.x <= 1.5, half.y <= 1.5, half.z <= 1.5 else { continue }
            out.append(CropBox(center: center, half: half))
        }
        return out
    }

    /// «Solo objeto»: el usuario quiere nada más lo de adentro de las cajas.
    static func onlyObject(directory: URL) -> Bool {
        guard let data = try? Data(contentsOf: directory.appendingPathComponent(fileName)),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return false }
        return (obj["solo"] as? Bool) ?? false
    }

    /// Altura del piso o la mesa donde está apoyado el objeto: la altura más repetida entre los puntos que quedan
    /// bajo el centro de la caja y junto a sus orillas (ahí ya no hay objeto, porque la caja lleva margen).
    static func supportHeight(_ points: [SIMD3<Float>], box: CropBox, minPoints: Int = 20) -> Float? {
        let step: Float = 0.004
        var bins: [Int: (count: Int, sum: Float)] = [:]
        for p in points where box.contains(p, margin: 0.004) && p.y < box.center.y {
            let d = simd_abs(p - box.center)
            guard d.x > box.half.x - 0.015 || d.z > box.half.z - 0.015 else { continue }
            let k = Int((p.y / step).rounded())
            let b = bins[k] ?? (0, 0)
            bins[k] = (b.count + 1, b.sum + p.y)
        }
        guard let best = bins.max(by: { $0.value.count < $1.value.count }) else { return nil }
        var count = 0
        var sum: Float = 0
        for k in (best.key - 1)...(best.key + 1) {
            if let b = bins[k] { count += b.count; sum += b.sum }
        }
        return count >= minPoints ? sum / Float(count) : nil
    }

    /// ¿El punto cae dentro de alguna de las cajas (agrandadas `margin` metros)?
    @inline(__always)
    static func contains(_ boxes: [CropBox], _ p: SIMD3<Float>, margin: Float = 0) -> Bool {
        for b in boxes where b.contains(p, margin: margin) { return true }
        return false
    }
}
