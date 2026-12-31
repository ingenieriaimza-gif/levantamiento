#!/usr/bin/env python3
"""Un solo sistema de coordenadas por escaneo para la nube (nube.ply), la malla (FBX) y el sólido (STEP).

Sistema CAD: milímetros, Z arriba, piso en Z = 0, centro del espacio o de la pieza en X = Y = 0 y las paredes
paralelas a los ejes. Lo fija el primer paso que lo necesita (normalmente la nube) y queda en
<escaneo>/marco.json; todo lo que se crea después usa el mismo.

La corrección de escala se acumula en <escaneo>/escala.json: escalar.py la aplica a lo ya creado y los pasos que
vuelven a crear archivos la respetan."""
import json
import os
import time

import numpy as np

# mundo de ARKit (Y arriba) -> Z arriba
Y_A_Z_ARRIBA = np.array([[1, 0, 0], [0, 0, -1], [0, 1, 0]], dtype=float)
MARCA_PLY = b"comment levanta-cad-mm"


def _leer_json(ruta):
    try:
        with open(ruta, encoding="utf-8") as f:
            return json.load(f)
    except (OSError, ValueError):
        return None


def _guardar_json(ruta, datos):
    with open(ruta + ".parte", "w", encoding="utf-8") as f:
        json.dump(datos, f, indent=1)
    os.replace(ruta + ".parte", ruta)


def leer(carpeta):
    """(R 3×3, centro_mm, datos) del escaneo, o None si todavía no tiene sistema fijado."""
    d = _leer_json(os.path.join(carpeta, "marco.json"))
    try:
        return np.array(d["R"], float).reshape(3, 3), np.array(d["centro_mm"], float).reshape(3), d
    except (TypeError, ValueError, KeyError):
        return None


def guardar(carpeta, R, centro_mm, mano=False):
    _guardar_json(os.path.join(carpeta, "marco.json"),
                  {"R": np.asarray(R, float).tolist(), "centro_mm": np.asarray(centro_mm, float).tolist(),
                   "unidades": "mm", "arriba": "Z", "mano": bool(mano)})


def escala(carpeta):
    """Factor de escala acumulado de este escaneo (1.0 si no se ha corregido)."""
    try:
        k = float(_leer_json(os.path.join(carpeta, "escala.json"))["factor"])
    except (TypeError, ValueError, KeyError):
        return 1.0
    return k if 0.25 < k < 4 else 1.0


def anotar_escala(carpeta, factor):
    ruta = os.path.join(carpeta, "escala.json")
    d = _leer_json(ruta) or {}
    total = escala(carpeta) * factor
    historial = (d.get("historial") or []) + [{"fecha": time.strftime("%Y-%m-%d %H:%M"), "factor": factor}]
    _guardar_json(ruta, {"factor": total, "historial": historial[-50:]})
    return total


def centro_de(cad_sin_centrar, piso_pct=0.0):
    """Origen del sistema: centro en X e Y y lo más bajo en Z (piso_pct > 0 ignora puntos sueltos por debajo)."""
    p = np.asarray(cad_sin_centrar, float)
    lo, hi = p.min(0), p.max(0)
    piso = np.percentile(p[:, 2], piso_pct) if piso_pct else lo[2]
    return np.array([(lo[0] + hi[0]) / 2, (lo[1] + hi[1]) / 2, piso])


def a_cad(puntos_arkit, R, centro_mm, k=1.0):
    """Puntos del mundo de ARKit (metros) -> sistema CAD (milímetros)."""
    p = np.asarray(puntos_arkit, float)
    return (p @ np.asarray(R).T * 1000.0 - np.asarray(centro_mm)) * k


def a_visor(puntos_cad):
    """CAD (mm, Z arriba) -> visor de la PC y modelo del iPhone (m, Y arriba): el mismo giro que fbx_a_glb."""
    p = np.asarray(puntos_cad, float)
    return np.stack([p[..., 0], p[..., 2], -p[..., 1]], -1) / 1000.0


def ply_en_cad(ruta):
    """True si ese PLY ya está en el sistema CAD (los de versiones anteriores estaban en metros de ARKit)."""
    try:
        with open(ruta, "rb") as f:
            return MARCA_PLY in f.read(512)
    except OSError:
        return False


def escribir_ply(ruta, puntos_mm, colores):
    """PLY binario en el sistema CAD, con la marca que lo identifica. colores: 0..1 por punto."""
    n = len(puntos_mm)
    reg = np.empty(n, dtype=[("x", "<f4"), ("y", "<f4"), ("z", "<f4"), ("r", "u1"), ("g", "u1"), ("b", "u1")])
    reg["x"], reg["y"], reg["z"] = np.asarray(puntos_mm, float).T
    rgb = (np.clip(np.asarray(colores, float), 0, 1) * 255).round().astype(np.uint8)
    reg["r"], reg["g"], reg["b"] = rgb.T
    cabecera = ("ply\nformat binary_little_endian 1.0\n"
                "comment Levanta: milimetros, Z arriba, mismo sistema que el FBX y el STEP\n"
                f"{MARCA_PLY.decode()}\nelement vertex {n}\n"
                "property float x\nproperty float y\nproperty float z\n"
                "property uchar red\nproperty uchar green\nproperty uchar blue\nend_header\n")
    with open(ruta + ".parte", "wb") as f:
        f.write(cabecera.encode("ascii"))
        f.write(reg.tobytes())
    os.replace(ruta + ".parte", ruta)


def medidas_iphone(carpeta):
    """medidas_iphone.json en las coordenadas del modelo. Las que se hicieron mientras se escaneaba llegan en las
    de ARKit y se convierten al leerlas; las hechas sobre el modelo terminado ya vienen en las suyas."""
    d = _leer_json(os.path.join(carpeta, "medidas_iphone.json"))
    if not isinstance(d, dict):
        return None
    s = leer(carpeta)
    if d.get("sistema") == "arkit" and s and not s[2].get("mano"):
        R, centro, _ = s
        k = escala(carpeta)
        for m in d.get("medidas", []):
            try:
                m["a"], m["b"] = (a_visor(a_cad(m[p], R, centro, k)).tolist() for p in ("a", "b"))
            except (KeyError, TypeError, ValueError):
                pass
    return d
