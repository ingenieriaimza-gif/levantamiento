import SwiftUI
import UIKit
import Security
import simd

// «Revisar con Claude»: unas pocas fotos del objeto encuadrado (recortadas a su caja) se mandan a la API de Anthropic con
// la clave del usuario, y Claude dice qué falta capturar. Nada sale del iPhone hasta que se toca «Enviar a Claude».

// MARK: - La clave (Llavero del iPhone)

enum ClaudeKey {
    private static var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "com.levanta.lidar.claude",
         kSecAttrAccount as String: "api-key"]
    }

    static func read() -> String? {
        var q = query
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data, let key = String(data: data, encoding: .utf8), !key.isEmpty else { return nil }
        return key
    }

    /// Guarda (o con texto vacío, borra) la clave. Solo en este iPhone: no viaja a iCloud ni a otros equipos.
    @discardableResult
    static func save(_ key: String) -> Bool {
        let clean = key.trimmingCharacters(in: .whitespacesAndNewlines)
        SecItemDelete(query as CFDictionary)
        if clean.isEmpty { return true }
        var q = query
        q[kSecValueData as String] = Data(clean.utf8)
        q[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        return SecItemAdd(q as CFDictionary, nil) == errSecSuccess
    }
}

// MARK: - Elegir las fotos

/// Una foto del objeto lista para mandar.
struct ReviewShot: Identifiable {
    let id = UUID()
    let jpeg: Data
    let side: String
    let distance: Float
}

/// Las fotos elegidas y qué lados del objeto ya se han visto.
struct ReviewMaterial {
    static let sides = ["frente", "frente derecha", "derecha", "atrás derecha",
                        "atrás", "atrás izquierda", "izquierda", "frente izquierda"]
    let shots: [ReviewShot]
    let seen: [String]
    let missing: [String]
    let size: String

    var coverageText: String {
        "Lados ya vistos: \(seen.isEmpty ? "ninguno" : seen.joined(separator: ", ")). "
            + "Sin ver: \(missing.isEmpty ? "ninguno" : missing.joined(separator: ", "))."
    }

    private struct Candidate {
        let jpg: URL
        let crop: CGRect
        let rotation: UIImage.Orientation
        let direction: SIMD3<Float>
        let distance: Float
    }

    private static func number(_ d: [String: Any], _ k: String) -> Float? { (d[k] as? NSNumber)?.floatValue }

    /// Lee la grabación y elige hasta `count` fotos del último objeto encuadrado, lo más repartidas posible.
    static func load(directory: URL, count: Int = 6) -> ReviewMaterial? {
        guard let box = ObjectCrop.load(directory: directory).last,
              let text = try? String(contentsOf: directory.appendingPathComponent("frames.jsonl"), encoding: .utf8)
        else { return nil }
        let frames = directory.appendingPathComponent("frames")
        var all: [Candidate] = []
        var views = [Int](repeating: 0, count: 9)          // 8 lados + desde arriba
        var azimuth0: Float?

        for line in text.split(separator: "\n") {
            guard let obj = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
                  let i = obj["i"] as? Int,
                  let T = (obj["T"] as? [NSNumber])?.map({ $0.floatValue }), T.count == 16,
                  let fx = number(obj, "fx"), let fy = number(obj, "fy"),
                  let cx = number(obj, "cx"), let cy = number(obj, "cy"),
                  let w = number(obj, "w"), let h = number(obj, "h") else { continue }
            let right = SIMD3<Float>(T[0], T[1], T[2]), up = SIMD3<Float>(T[4], T[5], T[6])
            let back = SIMD3<Float>(T[8], T[9], T[10]), position = SIMD3<Float>(T[12], T[13], T[14])

            func project(_ p: SIMD3<Float>) -> (u: Float, v: Float, z: Float) {
                let d = p - position
                let z = -simd_dot(d, back)
                guard z > 0.02 else { return (0, 0, z) }
                return (fx * simd_dot(d, right) / z + cx, cy - fy * simd_dot(d, up) / z, z)
            }

            let c = project(box.center)
            guard c.z > 0.05, c.u >= 0, c.v >= 0, c.u < w, c.v < h else { continue }
            var lo = SIMD2<Float>(repeating: .greatestFiniteMagnitude), hi = SIMD2<Float>(repeating: -.greatestFiniteMagnitude)
            var behind = false
            for n in 0..<8 {
                let s = SIMD3<Float>(n & 1 == 0 ? -1 : 1, n & 2 == 0 ? -1 : 1, n & 4 == 0 ? -1 : 1)
                let p = project(box.center + s * box.half)
                if p.z <= 0.02 { behind = true; break }
                lo = simd_min(lo, SIMD2(p.u, p.v))
                hi = simd_max(hi, SIMD2(p.u, p.v))
            }
            guard !behind else { continue }
            let pad = (hi - lo) * 0.1
            let clippedLo = simd_max(lo - pad, SIMD2(0, 0)), clippedHi = simd_min(hi + pad, SIMD2(w, h))
            let size = clippedHi - clippedLo
            guard size.x >= 160, size.y >= 160 else { continue }

            let away = position - box.center
            let distance = simd_length(away)
            guard distance > 0.05 else { continue }
            let direction = away / distance
            let azimuth = atan2(direction.x, direction.z)
            if azimuth0 == nil { azimuth0 = azimuth }
            if asin(max(-1, min(1, direction.y))) > 55 * .pi / 180 {
                views[8] += 1
            } else {
                let turn = (azimuth - (azimuth0 ?? azimuth)) / (.pi / 4)
                views[((Int(turn.rounded()) % 8) + 8) % 8] += 1
            }

            // para que la foto quede derecha: hacia dónde cae «arriba» del mundo dentro de la imagen
            let ux = right.y, uy = up.y
            let rotation: UIImage.Orientation = abs(ux) > abs(uy) ? (ux < 0 ? .right : .left) : (uy < 0 ? .down : .up)
            all.append(Candidate(jpg: frames.appendingPathComponent(String(format: "%06d.jpg", i)),
                                 crop: CGRect(x: CGFloat(clippedLo.x), y: CGFloat(clippedLo.y),
                                              width: CGFloat(size.x), height: CGFloat(size.y)),
                                 rotation: rotation, direction: direction, distance: distance))
        }
        all = all.filter { FileManager.default.fileExists(atPath: $0.jpg.path) }
        guard let first = all.max(by: { $0.crop.width * $0.crop.height < $1.crop.width * $1.crop.height }) else { return nil }

        // la más grande primero; después, cada vez la vista más distinta de las ya elegidas
        var chosen = [first]
        while chosen.count < count {
            var best: Candidate?
            var bestAngle: Float = 15 * .pi / 180
            for cand in all {
                var nearest = Float.greatestFiniteMagnitude
                for other in chosen {
                    nearest = min(nearest, acos(max(-1, min(1, simd_dot(cand.direction, other.direction)))))
                }
                if nearest > bestAngle { best = cand; bestAngle = nearest }
            }
            guard let next = best else { break }
            chosen.append(next)
        }

        let names = sides + ["desde arriba"]
        let shots = chosen.compactMap { c -> ReviewShot? in
            guard let data = cropped(c) else { return nil }
            let side: String
            if asin(max(-1, min(1, c.direction.y))) > 55 * .pi / 180 {
                side = "desde arriba"
            } else {
                let turn = (atan2(c.direction.x, c.direction.z) - (azimuth0 ?? 0)) / (.pi / 4)
                side = sides[((Int(turn.rounded()) % 8) + 8) % 8]
            }
            return ReviewShot(jpeg: data, side: side, distance: c.distance)
        }
        guard !shots.isEmpty else { return nil }
        let s = box.half * 200
        return ReviewMaterial(shots: shots,
                              seen: names.indices.filter { views[$0] >= 2 }.map { names[$0] },
                              missing: names.indices.filter { views[$0] < 2 }.map { names[$0] },
                              size: String(format: "%.0f × %.0f × %.0f cm", s.x, s.y, s.z))
    }

    private static func cropped(_ c: Candidate) -> Data? {
        autoreleasepool {
            guard let source = UIImage(contentsOfFile: c.jpg.path)?.cgImage,
                  let part = source.cropping(to: c.crop.integral) else { return nil }
            let upright = UIImage(cgImage: part, scale: 1, orientation: c.rotation)
            let scale = min(1, 1092 / max(upright.size.width, upright.size.height))
            let size = CGSize(width: (upright.size.width * scale).rounded(), height: (upright.size.height * scale).rounded())
            let format = UIGraphicsImageRendererFormat()
            format.scale = 1
            format.opaque = true
            return UIGraphicsImageRenderer(size: size, format: format).jpegData(withCompressionQuality: 0.85) { _ in
                upright.draw(in: CGRect(origin: .zero, size: size))
            }
        }
    }
}

// MARK: - La consulta

enum ClaudeAPI {
    static let model = "claude-sonnet-5-6"

    struct Failure: LocalizedError {
        let errorDescription: String?
    }

    private static let instructions = """
    Ayudas a una persona que escanea un objeto con el LiDAR y la cámara de su iPhone para después redibujarlo en \
    SolidWorks. Recibes recortes de fotos del objeto desde varios ángulos y un resumen, calculado por la app, de los \
    lados ya vistos («frente» es el lado desde donde empezó). Responde en español, en texto sencillo sin Markdown y breve:
    1. Qué parece ser el objeto, en una frase.
    2. Qué falta capturar (lados, agujeros, cavidades, bordes, la parte de abajo) y cómo mover el iPhone para lograrlo.
    3. Qué le va a costar al escáner en este objeto (superficie lisa, blanca, brillante o delgada, sombras, la mesa \
    pegada) y cómo resolverlo.
    4. Qué medidas conviene tomar con vernier para dibujarlo bien.
    Di solo lo que se ve en las fotos y no inventes medidas. No describas personas ni documentos que aparezcan al fondo.
    """

    static func review(_ material: ReviewMaterial, key: String) async throws -> String {
        var content: [[String: Any]] = []
        for (n, shot) in material.shots.enumerated() {
            content.append(["type": "text",
                            "text": String(format: "Foto %d: %@, a %.0f cm.", n + 1, shot.side, shot.distance * 100)])
            content.append(["type": "image", "source": ["type": "base64", "media_type": "image/jpeg",
                                                        "data": shot.jpeg.base64EncodedString()]])
        }
        content.append(["type": "text", "text": "La caja que encierra el objeto mide \(material.size) (lleva unos cm de "
                        + "margen). \(material.coverageText) ¿Qué me falta para capturarlo con el máximo detalle?"])
        let body: [String: Any] = ["model": model, "max_tokens": 8000, "system": instructions,
                                   "messages": [["role": "user", "content": content]]]

        guard let url = URL(string: "https://api.anthropic.com/v1/messages") else { throw Failure(errorDescription: "URL") }
        var request = URLRequest(url: url, timeoutInterval: 150)
        request.httpMethod = "POST"
        request.setValue(key, forHTTPHeaderField: "x-api-key")
        request.setValue("2026-10-21", forHTTPHeaderField: "anthropic-version")
        request.setValue("application/json", forHTTPHeaderField: "content-type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        guard status == 200 else {
            let detail = (json?["error"] as? [String: Any])?["message"] as? String ?? ""
            let message: String
            switch status {
            case 401: message = "La clave no es válida. Revísala en Ajustes."
            case 403: message = "Tu clave no tiene permiso para esta consulta. \(detail)"
            case 429: message = "Demasiadas consultas o sin saldo. Espera un momento o revisa tu cuenta. \(detail)"
            case 500...599: message = "El servicio de Claude está ocupado. Intenta de nuevo en un momento."
            default: message = "Claude respondió con un error (\(status)). \(detail)"
            }
            throw Failure(errorDescription: message)
        }
        let blocks = json?["content"] as? [[String: Any]] ?? []
        let answer = blocks.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }
            .joined(separator: "\n")
        guard !answer.isEmpty else { throw Failure(errorDescription: "Claude no devolvió texto. Intenta de nuevo.") }
        return json?["stop_reason"] as? String == "max_tokens" ? answer + "\n\n(La respuesta se cortó.)" : answer
    }
}

// MARK: - La pantalla

struct ClaudeReviewSheet: View {
    let directory: URL?
    @Environment(\.dismiss) private var dismiss
    @State private var material: ReviewMaterial?
    @State private var loading = true
    @State private var sending = false
    @State private var answer: String?
    @State private var error: String?
    @State private var hasKey = false
    @State private var newKey = ""
    @State private var task: Task<Void, Never>?

    var body: some View {
        NavigationStack {
            Form {
                if loading {
                    Section { ProgressView("Buscando las mejores fotos…") }
                } else if let material {
                    content(material)
                } else {
                    Section {
                        Text("No hay fotos del objeto todavía. Toca «Encuadrar objeto», escanéalo unos segundos y vuelve aquí.")
                    }
                }
            }
            .navigationTitle("Revisar con Claude")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Cerrar") { dismiss() } }
            }
        }
        .task { await prepare() }
        .onDisappear { task?.cancel() }
    }

    @ViewBuilder
    private func content(_ m: ReviewMaterial) -> some View {
        if let answer {
            Section("Claude dice") {
                Text(answer).textSelection(.enabled)
            }
        }
        if let error {
            Section { Text(error).foregroundStyle(.red) }
        }
        Section {
            InfoRow("Ya se vio", m.seen.isEmpty ? "—" : m.seen.joined(separator: ", "), stacked: true)
            InfoRow("Falta ver", m.missing.isEmpty ? "Nada" : m.missing.joined(separator: ", "), stacked: true)
        } header: {
            Text("Lados del objeto")
        } footer: {
            Text("Lo calcula el iPhone, sin internet. «Frente» es el lado desde donde empezaste.")
        }
        Section {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(m.shots) { shot in
                        if let image = UIImage(data: shot.jpeg) {
                            Image(uiImage: image)
                                .resizable()
                                .scaledToFill()
                                .frame(width: 96, height: 96)
                                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                                .accessibilityLabel("Foto: \(shot.side)")
                        }
                    }
                }
            }
        } header: {
            Text("Fotos que se enviarán")
        } footer: {
            Text("Solo estos \(m.shots.count) recortes salen del iPhone, hacia Anthropic, cuando tocas el botón. Revísalos: si sale algo privado, no los envíes. Cada consulta se cobra a tu cuenta de la API (suele ser de pocos centavos de dólar).")
        }
        if hasKey {
            Section {
                Button {
                    send(m)
                } label: {
                    HStack {
                        Label(answer == nil ? "Enviar a Claude" : "Preguntar de nuevo", systemImage: "paperplane.fill")
                        Spacer()
                        if sending { ProgressView() }
                    }
                }
                .disabled(sending)
            }
        } else {
            ClaudeKeyFields(newKey: $newKey) { hasKey = ClaudeKey.read() != nil }
        }
    }

    private func prepare() async {
        if DemoMode.isOn {
            material = DemoMode.reviewMaterial()
            hasKey = DemoMode.scene != "revision-sin-clave"
            if hasKey {
                answer = "(Ejemplo) Parece la base de un espejo lateral.\n\nFalta ver la parte de atrás y la izquierda: rodéala por la izquierda a unos 30 cm, apuntando un poco desde arriba."
            }
            loading = false
            return
        }
        hasKey = ClaudeKey.read() != nil
        if let directory {
            material = await Task.detached(priority: .userInitiated) { ReviewMaterial.load(directory: directory) }.value
        }
        loading = false
    }

    private func send(_ m: ReviewMaterial) {
        guard let key = ClaudeKey.read() else { hasKey = false; return }
        sending = true
        error = nil
        task = Task {
            do {
                answer = try await ClaudeAPI.review(m, key: key)
            } catch is CancellationError {
            } catch let failure as URLError {
                if failure.code != .cancelled { error = "No hay conexión a internet (\(failure.localizedDescription))" }
            } catch let other {
                error = other.localizedDescription
            }
            sending = false
        }
    }
}

/// Campo para escribir la clave (en la revisión y en Ajustes).
struct ClaudeKeyFields: View {
    @Binding var newKey: String
    let saved: () -> Void
    @State private var failed = false

    var body: some View {
        Section {
            SecureField("Clave de la API (sk-ant-…)", text: $newKey)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("Guardar clave") {
                failed = !ClaudeKey.save(newKey)
                if !failed { newKey = ""; saved() }
            }
            .disabled(newKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        } header: {
            Text("Tu clave de Claude")
        } footer: {
            Text(failed ? "No se pudo guardar la clave en este iPhone."
                 : "Se crea en console.anthropic.com (se paga aparte). Se guarda cifrada en el Llavero de este iPhone.")
        }
    }
}

/// Sección de Ajustes.
struct ClaudeSettingsSection: View {
    @State private var hasKey = false
    @State private var newKey = ""

    var body: some View {
        Group {
            if hasKey {
                Section {
                    LabeledContent("Clave de la API", value: "Guardada")
                    Button("Borrar clave", role: .destructive) {
                        ClaudeKey.save("")
                        hasKey = false
                    }
                } header: {
                    Text("Revisar con Claude")
                }
            } else {
                ClaudeKeyFields(newKey: $newKey) { hasKey = true }
            }
        }
        .onAppear { hasKey = ClaudeKey.read() != nil }
    }
}
