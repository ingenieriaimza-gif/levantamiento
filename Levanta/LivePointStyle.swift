import Foundation
import CoreGraphics

/// Qué tan finos se dibujan los puntos de la nube sobre la cámara mientras escaneas.
///
/// "Finos" y "Normales" dibujan puntitos de tamaño fijo en pantalla (igual que el visor de nube de puntos de la PC):
/// no crecen al acercarte ni forman una capa pintada. "Gruesos" es el dibujo anterior: cada punto mide lo que su celda,
/// de cerca se tocan y quedan como una capa continua.
enum LivePointStyle: String, CaseIterable, Identifiable {
    case fine
    case normal
    case big

    var id: String { rawValue }

    var title: String {
        switch self {
        case .fine: return "Finos"
        case .normal: return "Normales"
        case .big: return "Gruesos"
        }
    }

    /// Radio fijo del punto en pantalla (el de SceneKit, en píxeles: la mitad de su ancho). nil = tamaño real de la celda.
    /// (Con 0.8 —un punto de 1.6 píxeles— el color real casi no se distinguía de la imagen de la cámara: de cerca los puntos
    /// de 2 mm quedan a ~10 píxeles uno del otro y eran apenas una pizca. Con 2.0 aún salían de 2 píxeles; con 3.0 se ven claros y siguen siendo finos.)
    /// - En color real todos los puntos son iguales.
    /// - En cobertura, lo que ya quedó bien (verde) va más chico y lo que falta (amarillo/rojo) más grande,
    ///   para que el ojo se vaya a donde hay que repasar.
    func fixedRadius(coverage: Bool, strong: Bool) -> CGFloat? {
        switch self {
        case .fine:
            if !coverage { return 3.0 }
            return strong ? 3.6 : 2.2
        case .normal:
            if !coverage { return 4.5 }
            return strong ? 5.2 : 3.2
        case .big:
            return nil
        }
    }

    // Solo "Gruesos" (tamaño real de la celda):

    /// Multiplica el tamaño real que ocupa cada celda de la nube (5 mm, 2 mm o el mapa resumido de 2 cm).
    var sizeScale: CGFloat { 1.0 }
    /// Radio mínimo y máximo de cada punto en pantalla (SceneKit).
    var minRadius: CGFloat { 1.5 }
    var maxRadius: CGFloat { 28 }

    /// Opacidad de lo que falta (o de todo, en color real) y de lo que ya quedó bien (solo en cobertura).
    var strongOpacity: CGFloat { self == .big ? 0.72 : 1.0 }
    var faintOpacity: CGFloat { self == .big ? 0.28 : 0.7 }
    var realOpacity: CGFloat { self == .big ? 0.9 : 1.0 }
}
