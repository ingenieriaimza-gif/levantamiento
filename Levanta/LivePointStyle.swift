import Foundation
import CoreGraphics

/// Qué tan finos se dibujan los puntos de la nube sobre la cámara mientras escaneas.
/// El tamaño en pantalla de cada punto tiene un tope (radio en píxeles) para que de cerca no se vuelvan manchas:
/// "Finos" se parece a la nube de Revisar 3D; "Gruesos" es el dibujo anterior, una capa pintada continua.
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

    /// Multiplica el tamaño real que ocupa cada celda de la nube (5 mm, 2 mm o el mapa resumido de 2 cm).
    var sizeScale: CGFloat {
        switch self {
        case .fine: return 0.7
        case .normal: return 0.85
        case .big: return 1.0
        }
    }

    /// Radio mínimo de cada punto en pantalla (píxeles).
    var minRadius: CGFloat {
        switch self {
        case .fine: return 1.0
        case .normal: return 1.3
        case .big: return 1.5
        }
    }

    /// Radio máximo de cada punto en pantalla (píxeles). Con la PC el mapa del iPhone es más grueso (un punto cada
    /// 2 cm) y los puntos quedan más separados: ahí se dibujan un poco más grandes.
    func maxRadius(light: Bool) -> CGFloat {
        switch self {
        case .fine: return light ? 5 : 3
        case .normal: return light ? 10 : 6
        case .big: return 28
        }
    }

    /// Opacidad de lo que falta (o de todo, en color real) y de lo que ya quedó bien (solo en cobertura).
    var strongOpacity: CGFloat { self == .big ? 0.72 : 0.95 }
    var faintOpacity: CGFloat { self == .big ? 0.28 : 0.45 }
    var realOpacity: CGFloat { self == .big ? 0.9 : 1.0 }
}
