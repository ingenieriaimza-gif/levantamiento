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
        case lowSpace

        var errorDescription: String? {
            switch self {
            case .tooFewFrames:
                return "El escaneo tiene muy pocas fotos con profundidad. Escanea un poco más y vuelve a intentarlo."
            case .noSurface:
                return "No se encontró superficie suficiente. Escanea con más cobertura (a menos de 3 m, sin moverte muy rápido)."
            case .lowSpace:
                return "El iPhone casi no tiene espacio libre. Borra escaneos viejos en \"Mis escaneos\" y vuelve a intentarlo."
            }
        }
    }

    struct Outcome {
        var mesh: TriMesh
        var stepURL: URL
        var stlURL: URL?               // el mismo modelo en STL (nil si no se pudo escribir)
        var faces: Int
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
    static func build(framesDir: URL, targetFaces: Int, voxelScale: Float = 1, outputURL: URL,
                      progress: @escaping Progress,
                      isCancelled: @escaping () -> Bool) throws -> Outcome {
        func check() throws {
            if isCancelled() { throw Cancelled() }
        }

        // 1) fotos y poses
        progress(0.0, "Leyendo las fotos del escaneo…", true)
        let all = try FrameStore.load(directory: framesDir)
        let frames = all.filter { FileManager.default.fileExists(atPath: $0.depthURL.path) }
        if frames.count < 3 { throw Failure.tooFewFrames }
        try check()

        // 2) tamaño de lo escaneado → tamaño de vóxel
        progress(0.03, "Midiendo lo escaneado…", true)
        let area = VoxelPlanner.estimateArea(frames: frames, isCancelled: isCancelled)
        try check()
        if area < 0.05 { throw Failure.noSurface }
        let voxel = Swift.min(0.06, VoxelPlanner.chooseVoxel(area: area) * Swift.max(voxelScale, 1))
        progress(0.08, "Vóxel de \(String(format: "%.1f", Double(voxel) * 1000)) mm", true)

        // 3) unir la profundidad de todas las vistas y sacar la superficie
        let fused = try fuse(frames: frames, voxel: voxel, area: area, progress: progress, isCancelled: isCancelled)
        let rawTriangles = fused.triangleCount
        try check()

        // 4) limpiar
        progress(0.65, "Limpiando la malla…", true)
        let manifold = MeshTools.removeNonManifold(fused).mesh
        let cleaned = MeshTools.dropSmallComponents(manifold)
        if cleaned.triangleCount < 100 { throw Failure.noSurface }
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
        progress(0.92, "Escribiendo los archivos STEP y STL (\(countText(finalMesh.triangleCount)) caras)…", true)
        let stlURL = outputURL.deletingPathExtension().appendingPathExtension("stl")
        let info = try StepWriter.write(finalMesh, name: outputURL.deletingPathExtension().lastPathComponent,
                                        to: outputURL, minShellFaces: 12, stlURL: stlURL,
                                        progress: { p in progress(0.92 + 0.08 * p, nil, false) },
                                        isCancelled: isCancelled)

        var dims = ""
        if let b = finalMesh.bounds {
            dims = String(format: "%.2f × %.2f × %.2f m (X × alto × Z)",
                          b.hi.x - b.lo.x, b.hi.y - b.lo.y, b.hi.z - b.lo.z)
        }
        return Outcome(mesh: finalMesh, stepURL: outputURL, stlURL: info.stlBytes > 0 ? stlURL : nil,
                      faces: info.faces, bytes: info.bytes, stlBytes: info.stlBytes,
                      voxel: voxel, area: area, rawTriangles: rawTriangles,
                      cleanTriangles: cleaned.triangleCount,
                      closedShells: info.closedShells, openShells: info.openShells, dimensions: dims)
    }

    /// Une todas las vistas en un volumen de distancias y devuelve la superficie. El volumen (lo que más
    /// memoria ocupa) se libera al salir de esta función, antes de limpiar y simplificar la malla.
    private static func fuse(frames: [SavedFrame], voxel: Float, area: Double,
                             progress: @escaping Progress,
                             isCancelled: @escaping () -> Bool) throws -> TriMesh {
        let volume = TSDFVolume(voxel: voxel)
        volume.reserve(blocks: VoxelPlanner.expectedBlocks(area: area, voxel: voxel))
        let n = frames.count
        for (k, f) in frames.enumerated() {
            if isCancelled() { throw Cancelled() }
            autoreleasepool {
                if let z = FrameStore.readDepth(f) {
                    volume.integrate(depth: z, frame: f)
                }
            }
            progress(0.08 + 0.47 * Double(k + 1) / Double(n), "Uniendo la profundidad: vista \(k + 1) de \(n)…", false)
        }
        if isCancelled() { throw Cancelled() }
        progress(0.55, "Sacando la superficie…", true)
        let mesh = volume.extractSurface(minWeight: 2, isCancelled: isCancelled)
        if isCancelled() { throw Cancelled() }
        return mesh
    }
}
