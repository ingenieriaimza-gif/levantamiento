#!/usr/bin/env python3
"""Primer paso de todo escaneo: la nube de puntos con color (resultado/nube.ply), como la que enseña el iPhone.
Sale en milímetros y Z arriba, en el mismo sistema que la malla y el sólido (ver marco.py).

Recorriendo (cámara trasera) se arma directo con las posiciones del iPhone y tarda poco. Lo que quede dentro de
«Encuadrar objeto» sale fino (ver nube_fina.py). Con la pieza en la mano
primero hay que calcular cómo se fue girando (objeto_mano.preparar); eso queda guardado para la malla."""
import argparse
import json
import os
import sys
from concurrent.futures import ThreadPoolExecutor

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import cv2                                  # noqa: E402
import numpy as np                          # noqa: E402
import open3d as o3d                        # noqa: E402

import marco as M                           # noqa: E402
import procesar_rgbd as P                   # noqa: E402


def fijar_sistema(carpeta, nube, solo, mano):
    """(R, centro_mm) del escaneo. Si todavía no lo tiene, lo fija con la nube y queda para la malla y el sólido."""
    s = M.leer(carpeta)
    if s:
        return s[0], s[1]
    phi = 0.0
    if not solo and os.environ.get("LEVANTA_ESCUADRAR", "1") != "0":
        chica = nube.voxel_down_sample(0.03)        # ya repartida pareja: cada punto vale casi la misma área
        chica.estimate_normals(o3d.geometry.KDTreeSearchParamHybrid(radius=0.09, max_nn=30))
        phi = P.rumbo_de_normales(np.asarray(chica.normals), np.ones(len(chica.points)))
        if phi:
            print(f"Escuadrado: el escaneo estaba girado {np.degrees(phi):.2f}° respecto a sus paredes; se endereza",
                  flush=True)
    R = M.Y_A_Z_ARRIBA @ P.giro_vertical(phi)[:3, :3]
    centro = M.centro_de(np.asarray(nube.points) @ R.T * 1000.0, piso_pct=0.05)
    M.guardar(carpeta, R, centro, mano=mano)
    return R, centro


def puntos_de(fr, dw, dh, dmax):
    """Puntos (mundo, m) y colores de un cuadro; None si no aporta nada."""
    d = np.fromfile(fr["depth"], dtype="<u2")
    bgr = cv2.imread(fr["jpg"], cv2.IMREAD_COLOR)
    if d.size != dw * dh or bgr is None:
        return None
    d = d.reshape(dh, dw).copy()
    if os.path.exists(fr["conf"]):
        c = np.fromfile(fr["conf"], dtype=np.uint8)
        if c.size == dw * dh:
            d[c.reshape(dh, dw) < 2] = 0
    iw, ih = bgr.shape[1], bgr.shape[0]
    sx, sy = dw / float(fr.get("w", iw)), dh / float(fr.get("h", ih))
    fx, fy = fr["fx"] * sx, fr["fy"] * sy
    cx, cy = (fr["cx"] + 0.5) * sx - 0.5, (fr["cy"] + 0.5) * sy - 0.5
    d = P.quitar_rasantes(d, fx)                # fuera los puntos «voladores» de las orillas
    z = d.astype(np.float32) * 0.001
    v, u = np.nonzero((z > 0.1) & (z < dmax))
    if not len(v):
        return None
    z = z[v, u]
    pts = np.stack([(u - cx) / fx * z, -(v - cy) / fy * z, -z], 1)        # cámara de ARKit: y arriba, z atrás
    T = P.pose_matrix(fr)
    color = cv2.resize(bgr, (dw, dh), interpolation=cv2.INTER_AREA)[v, u, ::-1]
    return pts @ T[:3, :3].T + T[:3, 3], color / 255.0


def armar(meta, frames, voxel, dmax, zonas=None, avance=lambda f, t: None):
    dw, dh = int(meta["depthWidth"]), int(meta["depthHeight"])
    total = o3d.geometry.PointCloud()
    junto_p, junto_c = [], []

    def juntar():
        nonlocal total
        if junto_p:
            n = o3d.geometry.PointCloud(o3d.utility.Vector3dVector(np.concatenate(junto_p)))
            n.colors = o3d.utility.Vector3dVector(np.concatenate(junto_c))
            total = (total + n).voxel_down_sample(voxel)        # de a poco, para no llenar la memoria
            junto_p.clear()
            junto_c.clear()

    hilos = max(1, min(8, os.cpu_count() or 1))
    with ThreadPoolExecutor(hilos) as ex:
        for i in range(0, len(frames), 16):
            for r in ex.map(lambda fr: puntos_de(fr, dw, dh, dmax), frames[i:i + 16]):
                if r is None:
                    continue
                p, c = r
                if zonas:
                    dentro = P.en_zonas(p, zonas)
                    p, c = p[dentro], c[dentro]
                if len(p):
                    junto_p.append(p)
                    junto_c.append(c)
            juntar()
            avance(min(1.0, (i + 16) / len(frames)), f"Armando la nube de puntos ({min(i + 16, len(frames))} de {len(frames)})")
    if len(total.points) > 100:
        total, _ = total.remove_statistical_outlier(16, 2.5)
    return total


def con_detalle(nube, meta, frames, zonas, carpeta, mano, avance):
    """Cambia lo de adentro de las cajas por la versión fina. Devuelve (nube, puntos finos, separación en m)."""
    try:
        import nube_fina
        fina, hechas, paso = nube_fina.detallar(meta, frames, zonas, P.cargar_fotos_hr([carpeta]), mano, avance, print)
    except Exception as e:      # noqa: BLE001 — el detalle es un extra: sin él la nube sale como siempre
        print(f"  (detalle fino omitido: {e})", flush=True)
        return nube, 0, None
    if not hechas:
        return nube, 0, None
    fuera = np.nonzero(~P.en_zonas(np.asarray(nube.points), hechas))[0]
    return nube.select_by_index(fuera) + fina, len(fina.points), paso


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("carpeta")
    ap.add_argument("--salida", default=None)
    args, _ = ap.parse_known_args()
    salida = args.salida or os.path.join(args.carpeta, "resultado")
    try:
        meta, _frames = P.load_frames([args.carpeta])
        mano = meta.get("modo") == "mano"
        base, voxel, dmax, carpeta = 0.0, 0.006, 3.5, args.carpeta
        if mano:
            import objeto_mano
            carpeta = objeto_mano.preparar_o_reusar(args.carpeta)
            base, voxel, dmax = 0.42, 0.001, 2.0
        meta, frames = P.load_frames([carpeta])
        if not frames:
            raise ValueError("No llegó ningún cuadro con fotos y profundidad.")
        zonas = P.cargar_zonas([carpeta])
        solo = bool(zonas) and P.cargar_solo_objeto([carpeta])
        # con cajas («Encuadrar objeto» o pieza en la mano), la nube general es solo el contexto: lo de adentro
        # se reconstruye fino aparte y el resto de la barra es para eso
        tope = 0.4 if zonas else 0.95

        def general(v, desde=0.0, hasta=tope):
            return armar(meta, frames, v, dmax, zonas if solo else None,
                         lambda f, t: P.progreso(base + (1 - base) * (desde + (hasta - desde) * f), t))

        nube = general(0.006 if zonas else voxel)
        if not len(nube.points):
            raise ValueError("No salió ningún punto: acerca la cámara y vuelve a escanear.")
    except (ValueError, OSError, KeyError) as e:
        print(f"ERROR: {e}", flush=True)
        return 2
    os.makedirs(salida, exist_ok=True)
    # mismo sistema que el FBX y el STEP (mm, Z arriba), con la corrección de escala si ya se hizo
    R, centro = fijar_sistema(args.carpeta, nube, solo, mano)
    finos, paso = 0, None
    if zonas:
        nube, finos, paso = con_detalle(nube, meta, frames, zonas, carpeta, mano,
                                        lambda f, t: P.progreso(base + (1 - base) * (tope + (0.95 - tope) * f), t))
        if mano and not finos:              # sin detalle fino, como antes: las lecturas cada 1 mm
            nube = general(voxel, 0.9, 0.95)
    cad = M.a_cad(np.asarray(nube.points), R, centro, M.escala(args.carpeta))
    M.escribir_ply(os.path.join(salida, "nube.ply"), cad, np.asarray(nube.colors))
    # el visor usa esto para dibujar lo fino con puntos chicos (va al final de la nube)
    with open(os.path.join(salida, "nube_info.json"), "w", encoding="utf-8") as f:
        json.dump({"puntos": len(cad), "finos": finos, "paso_mm": round(paso * 1000, 2) if paso else None}, f)
    lado = (cad.max(0) - cad.min(0)) / 1000.0
    print(f"Nube lista: {len(cad):,} puntos · {lado[0]:.3f} × {lado[1]:.3f} × {lado[2]:.3f} m", flush=True)
    P.progreso(1.0, "Nube de puntos lista")
    return 0


if __name__ == "__main__":
    sys.exit(main())
