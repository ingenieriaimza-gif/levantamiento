#!/usr/bin/env python3
"""
El objeto encuadrado en el iPhone, listo para revisarlo y redibujarlo (lo usa la herramienta «objeto» del conector):
  objeto/objeto.stl     solo el objeto, a 2 mm, sin la mesa, en milímetros, Z arriba, origen al centro de su base
  objeto/foto_N.jpg     recortes de las fotos desde ángulos distintos, derechos
  objeto/objeto.json    medidas de la malla y de la caja, lados vistos y sin ver

Uso: python3 -I objeto.py <carpeta del escaneo>   (necesita sus fotos y zonas.json)
"""
import json
import math
import os
import shutil
import sys

import cv2
import numpy as np
import open3d as o3d

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import procesar_rgbd as P      # noqa: E402

LADOS = ["frente", "frente derecha", "derecha", "atrás derecha", "atrás", "atrás izquierda", "izquierda",
         "frente izquierda"]


def quitar_mesa(mesh, centro, medio, holgura=0.004):
    """Quita la superficie de apoyo: el plano horizontal, bajo el centro de la caja, que llega hasta sus orillas
    (las caras del propio objeto no llegan, porque la caja lleva margen). Devuelve (malla, altura del apoyo o None)."""
    F, V = np.asarray(mesh.triangles), np.asarray(mesh.vertices)
    if len(F) == 0:
        return mesh, None
    mesh.compute_triangle_normals()
    N = np.asarray(mesh.triangle_normals)
    cen = V[F].mean(1)
    plano = (N[:, 1] > 0.9) & (cen[:, 1] < centro[1])
    orilla = (np.abs(cen[:, 0] - centro[0]) > medio[0] - 0.012) | (np.abs(cen[:, 2] - centro[2]) > medio[2] - 0.012)
    if (plano & orilla).sum() < 30:
        return mesh, None
    y = cen[plano & orilla, 1]
    paso = 0.003
    cuentas, bordes = np.histogram(y, bins=max(1, int(math.ceil((y.max() - y.min()) / paso)) + 1),
                                   range=(y.min(), y.min() + paso * (math.ceil((y.max() - y.min()) / paso) + 1)))
    k = int(cuentas.argmax())
    apoyo = float(np.median(y[(y >= bordes[k] - paso) & (y <= bordes[k + 1] + paso)]))
    limpia = o3d.geometry.TriangleMesh(mesh)
    limpia.remove_triangles_by_mask(cen[:, 1] < apoyo + holgura)
    limpia.remove_unreferenced_vertices()
    if len(limpia.triangles) == 0:
        return mesh, None
    # quitar los restos sueltos que deja el borde de la mesa
    ids, cuantos, _ = limpia.cluster_connected_triangles()
    ids, cuantos = np.asarray(ids), np.asarray(cuantos)
    limpia.remove_triangles_by_mask(cuantos[ids] < max(50, 0.05 * cuantos.max()))
    limpia.remove_unreferenced_vertices()
    return limpia, apoyo


def fotos(frames, centro, medio, salida, cuantas=6):
    """Recortes de las vistas más distintas entre sí, y en qué lados hay al menos 2 vistas."""
    cand, vistas, az0 = [], [0] * 9, None
    for fr in frames:
        T = P.pose_matrix(fr)
        der, arr, atras, pos = T[:3, 0], T[:3, 1], T[:3, 2], T[:3, 3]
        w, h = float(fr.get("w", 1920)), float(fr.get("h", 1440))

        def proyectar(p):
            d = p - pos
            z = -float(d @ atras)
            if z <= 0.02:
                return None
            return np.array([fr["fx"] * float(d @ der) / z + fr["cx"], fr["cy"] - fr["fy"] * float(d @ arr) / z])

        c = proyectar(centro)
        if c is None or not (0 <= c[0] < w and 0 <= c[1] < h):
            continue
        esquinas = [proyectar(centro + medio * np.array([sx, sy, sz]))
                    for sx in (-1, 1) for sy in (-1, 1) for sz in (-1, 1)]
        if any(e is None for e in esquinas):
            continue
        lo, hi = np.min(esquinas, axis=0), np.max(esquinas, axis=0)
        aire = (hi - lo) * 0.1
        lo, hi = np.maximum(lo - aire, 0), np.minimum(hi + aire, [w, h])
        if (hi - lo).min() < 160:
            continue
        lejos = pos - centro
        dist = float(np.linalg.norm(lejos))
        if dist < 0.05:
            continue
        u = lejos / dist
        az = math.atan2(u[0], u[2])
        az0 = az if az0 is None else az0
        if math.asin(max(-1.0, min(1.0, u[1]))) > math.radians(55):
            lado = 8
        else:
            lado = int(math.floor((az - az0) / (math.pi / 4) + 0.5)) % 8
        vistas[lado] += 1
        ux, uy = der[1], arr[1]          # hacia dónde cae «arriba» del mundo dentro de la imagen
        if abs(ux) > abs(uy):
            giro = cv2.ROTATE_90_CLOCKWISE if ux < 0 else cv2.ROTATE_90_COUNTERCLOCKWISE
        else:
            giro = cv2.ROTATE_180 if uy < 0 else None
        cand.append({"jpg": fr["jpg"], "lo": lo, "hi": hi, "giro": giro, "u": u, "dist": dist, "lado": lado})

    elegidas = []
    if cand:
        elegidas.append(max(cand, key=lambda c: float(np.prod(c["hi"] - c["lo"]))))
        while len(elegidas) < cuantas:
            mejor, angulo = None, math.radians(15)
            for c in cand:
                a = min(math.acos(max(-1.0, min(1.0, float(c["u"] @ e["u"])))) for e in elegidas)
                if a > angulo:
                    mejor, angulo = c, a
            if mejor is None:
                break
            elegidas.append(mejor)

    nombres = LADOS + ["desde arriba"]
    hechas = []
    for c in elegidas:
        img = cv2.imread(c["jpg"], cv2.IMREAD_COLOR)
        if img is None:
            continue
        x0, y0 = c["lo"].astype(int)
        x1, y1 = np.ceil(c["hi"]).astype(int)
        parte = img[y0:y1, x0:x1]
        if c["giro"] is not None:
            parte = cv2.rotate(parte, c["giro"])
        f = 1400 / max(parte.shape[:2])
        if f < 1:
            parte = cv2.resize(parte, None, fx=f, fy=f, interpolation=cv2.INTER_AREA)
        nombre = f"foto_{len(hechas) + 1}.jpg"
        ok, enc = cv2.imencode(".jpg", parte, [cv2.IMWRITE_JPEG_QUALITY, 88])
        if ok:
            enc.tofile(os.path.join(salida, nombre))          # (imwrite falla en Windows con acentos en la ruta)
            hechas.append({"archivo": nombre, "lado": nombres[c["lado"]], "distancia_cm": round(c["dist"] * 100)})
    return {"fotos": hechas,
            "lados_vistos": [n for n, v in zip(nombres, vistas) if v >= 2],
            "lados_sin_ver": [n for n, v in zip(nombres, vistas) if v < 2]}


def preparar(carpeta, voxel=0.002):
    dirs = P.find_package_dirs(carpeta)
    dirs = [d for d in dirs if os.path.normpath(d) == os.path.normpath(carpeta)] or dirs[:1]
    if not dirs:
        raise ValueError("Este escaneo ya no tiene sus fotos (activa el modo de prueba ANTES de escanear).")
    zonas = P.cargar_zonas(dirs)
    if not zonas:
        raise ValueError("Este escaneo no tiene ningún objeto encuadrado (usa «Encuadrar objeto» en el iPhone).")
    meta, frames = P.load_frames(dirs)
    z = zonas[-1]
    centro, medio = np.asarray(z["centro"], float), np.asarray(z["medio"], float)
    salida = os.path.join(carpeta, "objeto")
    shutil.rmtree(salida, ignore_errors=True)
    os.makedirs(salida)

    info = {"objeto": z.get("nombre", "Objeto"), "caja_cm": [round(float(v) * 200, 1) for v in medio],
            "objetos_encuadrados": len(zonas)}
    info.update(fotos(frames, centro, medio, salida))

    fino = P._detalle_de_zona(meta, frames, z, 0, 1, 2, voxel)
    if fino is None:
        info["malla"] = None
        info["aviso"] = "Muy pocas tomas de cerca para reconstruir el objeto; escanéalo más, a menos de 1 m."
    else:
        limpia, apoyo = quitar_mesa(fino, centro, medio)
        # ARKit (Y arriba) -> Z arriba, mm, origen al centro de la base del objeto
        limpia.transform(P.Y_UP_TO_Z_UP)
        limpia.scale(1000.0, center=(0, 0, 0))
        caja = limpia.get_axis_aligned_bounding_box()
        lo, hi = caja.get_min_bound(), caja.get_max_bound()
        limpia.translate((-(lo[0] + hi[0]) / 2, -(lo[1] + hi[1]) / 2, -lo[2]))
        limpia.compute_triangle_normals()
        limpia.vertex_colors = o3d.utility.Vector3dVector()
        ruta = os.path.abspath(os.path.join(salida, "objeto.stl"))
        temporal = os.path.join(salida, "o.stl")
        if not o3d.io.write_triangle_mesh(temporal, limpia, write_ascii=False):
            raise ValueError("No se pudo escribir la malla del objeto.")
        os.replace(temporal, ruta)
        info["malla"] = ruta
        info["malla_triangulos"] = len(limpia.triangles)
        info["malla_medidas_mm"] = [round(float(v), 1) for v in (hi - lo)]
        info["mesa_quitada"] = apoyo is not None
    with open(os.path.join(salida, "objeto.json"), "w", encoding="utf-8") as f:
        json.dump(info, f, ensure_ascii=False, indent=1)
    return info


if __name__ == "__main__":
    try:
        preparar(sys.argv[1])
    except ValueError as e:
        print(f"@@ERROR {e}", flush=True)
        sys.exit(2)
