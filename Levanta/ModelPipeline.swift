import Foundation

/// Todo lo que hace falta para pasar de una carpeta de vistas (RGBD_…) a un archivo STEP:
/// leer las vistas, unir la profundidad en un volumen, sacar la superficie, limpiarla,
/// simplificarla y escribir el STEP. Solo usa Foundation, así que el mismo código se prueba en una
/// Mac (carpeta pruebas_ios) sin necesidad de un iPhone.
enum ModelPipeline {

    struct Cancelled: Error {}

    enum Failure: LocalizedError {
        case tooFewFrames
        case noSurface
        case noSurfaceInBox
        case noBox
        case lowSpace

        var errorDescription: String? {
            switch self {
            case .tooFewFrames:
                return "El escaneo tiene muy pocas fotos con profundidad. Escanea un poco más y vuelve a intentarlo."
            case .noSurface:
                return "No se encontró superficie suficiente. Escanea con más cobertura (a menos de 3 m, sin moverte muy rápido)."
            case .noSurfaceInBox:
                return "No se encontró superficie dentro de la caja del objeto. Encuádralo otra vez y escanéalo de cerca (30–60 cm), rodeándolo despacio."
            case .noBox:
                return "Este escaneo no tiene un objeto encuadrado. Usa «Encuadrar objeto» antes o durante el escaneo."
            case .lowSpace:
                return "El iPhone casi no tiene espacio libre. Borra escaneos viejos en \"Mis escaneos\" y vuelve a intentarlo."
            }
        }
    }

    struct Outcome {
        var mesh: TriMesh
        var stepURL: URL
        var stlURL: URL?               // el mismo modelo en STL (nil si no se pudo escribir)
        var faces: Int                 // caras del STEP
        var stlFaces: Int              // caras del STL (en un objeto es más detallado que el STEP)
        var bytes: Int
        var stlBytes: Int
        var voxel: Float
        var area: Double
        var rawTriangles: Int          // triángulos que salieron de la superficie, antes de simplificar
        var cleanTriangles: Int        // después de limpiar
        var closedShells: Int
        var openShells: Int
        var dimensions: String
    }

    /// (avance 0…1, texto de la etapa, forzar el aviso aunque sea muy seguido)
    typealias Progress = (_ fraction: Double, _ text: String?, _ force: Bool) -> Void

    static func countText(_ n: Int) -> String {
        if n >= 1_000_000 { return String(format: "%.1f millones", Double(n) / 1_000_000) }
        if n >= 1_000 { return String(format: "%.0f mil", Double(n) / 1_000) }
        return "\(n)"
    }

    /// Arma el modelo de `framesDir` y lo guarda como STEP en `outputURL` (y como STL con el mismo nombre y las mismas
    /// caras). Lanza `Cancelled` si `isCancelled()` devuelve true en cualquier momento.
    ///
    /// `crop`: cajas de objetos encuadrados (zonas.json). Con cajas solo se modela lo de adentro, con el vóxel más fino
    /// que da el LiDAR (2 mm), y el STL sale con todo el detalle (`targetFaces`) mientras que el STEP se arma con una malla
    /// más ligera (`stepFaces`), porque un CAD tarda mucho en abrir un STEP con cientos de miles de caras.
    static func build(framesDir: URL, targetFaces: Int, voxelScale: Float = 1, outputURL: URL,
                      crop: [CropBox] = [], stepFaces: Int? = nil,
                      progress: @escaping Progress,
                      isCancelled: @escaping () -> Bool) throws -> Outcome {
        func check() throws {
            if isCancelled() { throw Cancelled() }
        }
        let objectMode = !crop.isEmpty

        // 1) fotos y poses
        progress(0.0, "Leyendo las fotos del escaneo…", true)
        let all = try FrameStore.load(directory: framesDir)
        let frames = all.filter { FileManager.default.fileExists(atPath: $0.depthURL.path) }
        if frames.count < 3 { throw Failure.tooFewFrames }
        try check()

        // 2) tamaño de lo escaneado → tamaño de vóxel
        progress(0.03, objectMode ? "Midiendo el objeto…" : "Midiendo lo escaneado…", true)
        let area = VoxelPlanner.estimateArea(frames: frames, crop: crop, isCancelled: isCancelled)
        try check()
        if area < (objectMode ? 0.004 : 0.05) { throw objectMode ? Failure.noSurfaceInBox : Failure.noSurface }
        let voxel: Float = objectMode
            ? VoxelPlanner.chooseObjectVoxel(area: area)
            : Swift.min(0.06, VoxelPlanner.chooseVoxel(area: area) * Swift.max(voxelScale, 1))
        progress(0.08, "Vóxel de \(String(format: "%.1f", Double(voxel) * 1000)) mm", true)

        // 3) unir la profundidad de todas las vistas y sacar la superficie
        let fused = try fuse(frames: frames, voxel: voxel, area: area, crop: crop,
                             progress: progress, isCancelled: isCancelled)
        let rawTriangles = fused.triangleCount
        try check()

        // 4) limpiar
        progress(0.65, "Limpiando la malla…", true)
        let manifold = MeshTools.removeNonManifold(fused).mesh
        let cleaned = MeshTools.dropSmallComponents(manifold)
        if cleaned.triangleCount < 100 { throw objectMode ? Failure.noSurfaceInBox : Failure.noSurface }
        try check()

        // 5) simplificar
        var finalMesh = cleaned
        if cleaned.triangleCount > targetFaces {
            progress(0.67, "Simplificando el modelo (\(countText(cleaned.triangleCount)) caras)…", true)
            let simplifier = QuadricSimplifier(cleaned)
            finalMesh = simplifier.run(target: targetFaces,
                                       progress: { p in progress(0.67 + 0.25 * p, nil, false) },
                                       isCancelled: isCancelled)
            try check()
        }
        if finalMesh.triangleCount < 4 { throw Failure.noSurface }
        // pedacitos de pocas caras que quedan unidos al modelo por un solo vértice (un CAD los vería como cuerpos
        // sueltos): se quitan los de menos del 0.1 % de las caras (mínimo 30)
        let tidy = MeshTools.dropTinyEdgeIslands(finalMesh, minTriangles: Swift.max(30, finalMesh.triangleCount / 1000))
        if tidy.mesh.triangleCount >= 4 { finalMesh = tidy.mesh }
        finalMesh = MeshTools.orientConsistently(finalMesh).mesh
        try check()

        // 6) archivos STEP y STL
        let stlURL = outputURL.deletingPathExtension().appendingPathExtension("stl")
        var stepMesh = finalMesh
        var separateStl = false
        if let limit = stepFaces, finalMesh.triangleCount > limit {
            // objeto: el STL lleva todo el detalle y el STEP una malla más ligera (se abre en un CAD sin tardar minutos)
            separateStl = true
            progress(0.90, "Preparando el STEP ligero (\(countText(limit)) caras)…", true)
            var m = QuadricSimplifier(finalMesh).run(target: limit,
                                                     progress: { p in progress(0.90 + 0.02 * p, nil, false) },
                                                     isCancelled: isCancelled)
            try check()
            let lite = MeshTools.dropTinyEdgeIslands(m, minTriangles: Swift.max(30, m.triangleCount / 1000))
            if lite.mesh.triangleCount >= 4 { m = lite.mesh }
            stepMesh = MeshTools.orientConsistently(m).mesh
            try check()
        }
        progress(0.92, "Escribiendo los archivos STEP y STL (\(countText(stepMesh.triangleCount)) caras)…", true)
        let stepShare = separateStl ? 0.04 : 0.08
        let info = try StepWriter.write(stepMesh, name: outputURL.deletingPathExtension().lastPathComponent,
                                        to: outputURL, minShellFaces: 12, stlURL: separateStl ? nil : stlURL,
                                        progress: { p in progress(0.92 + stepShare * p, nil, false) },
                                        isCancelled: isCancelled)
        var stlBytes = info.stlBytes
        var stlFaces = info.faces
        if separateStl {
            progress(0.96, "Escribiendo el STL de máximo detalle (\(countText(finalMesh.triangleCount)) caras)…", true)
            do {
                let w = try StepWriter.writeStlOnly(finalMesh, to: stlURL, isCancelled: isCancelled)
                stlBytes = w.bytes
                stlFaces = w.faces
            } catch StepWriter.StepError.cancelled {
                try? FileManager.default.removeItem(at: outputURL)         // sin archivos a medias
                throw StepWriter.StepError.cancelled
            } catch {
                stlBytes = 0
                stlFaces = 0
            }
        }

        var dims = ""
        if let b = finalMesh.bounds {
            dims = String(format: "%.2f × %.2f × %.2f m (X × alto × Z)",
                          b.hi.x - b.lo.x, b.hi.y - b.lo.y, b.hi.z - b.lo.z)
        }
        return Outcome(mesh: finalMesh, stepURL: outputURL, stlURL: stlBytes > 0 ? stlURL : nil,
                      faces: info.faces, stlFaces: stlFaces, bytes: info.bytes, stlBytes: stlBytes,
                      voxel: voxel, area: area, rawTriangles: rawTriangles,
                      cleanTriangles: cleaned.triangleCount,
                      closedShells: info.closedShells, openShells: info.openShells, dimensions: dims)
    }

    /// Une todas las vistas en un volumen de distancias y devuelve la superficie. El volumen (lo que más
    /// memoria ocupa) se libera al salir de esta función, antes de limpiar y simplificar la malla.
    private static func fuse(frames: [SavedFrame], voxel: Float, area: Double, crop: [CropBox],
                             progress: @escaping Progress,
                             isCancelled: @escaping () -> Bool) throws -> TriMesh {
        // un objeto se ve de cerca y con mucho ruido por lectura: más truncamiento (8 mm con vóxel de 2 mm) para no abrir huecos
        let volume = TSDFVolume(voxel: voxel, truncVoxels: crop.isEmpty ? 3.0 : 4.0)
        volume.reserve(blocks: VoxelPlanner.expectedBlocks(area: area, voxel: voxel))
        let n = frames.count
        for (k, f) in frames.enumerated() {
            if isCancelled() { throw Cancelled() }
            autoreleasepool {
                if let z = FrameStore.readDepth(f) {
                    volume.integrate(depth: z, frame: f, crop: crop)
                }
            }
            progress(0.08 + 0.47 * Double(k + 1) / Double(n), "Uniendo la profundidad: vista \(k + 1) de \(n)…", false)
        }
        if isCancelled() { throw Cancelled() }
        progress(0.55, "Sacando la superficie…", true)
        var mesh = volume.extractSurface(minWeight: 2, isCancelled: isCancelled)
        if isCancelled() { throw Cancelled() }
        if !crop.isEmpty {
            mesh = MeshTools.removeSupport(MeshTools.crop(mesh, boxes: crop, margin: 0.004), boxes: crop)
        }
        return mesh
    }
}
