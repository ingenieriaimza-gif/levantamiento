#!/usr/bin/env python3
"""Revisa que la nube (nube.ply), la malla (FBX) y el sólido (STEP) de un escaneo estén en las mismas coordenadas,
y que una corrección de escala los cambie a todos por igual.

Uso: python -I coordenadas.py <carpeta del escaneo> --guardar antes.json
     python -I coordenadas.py <carpeta del escaneo> --comparar antes.json --factor 1.1
Sale con error si algo no coincide."""
import argparse
import json
import os
import re
import sys

sys.path.insert(0, os.path.normpath(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "tools")))

import numpy as np                          # noqa: E402
import open3d as o3d                        # noqa: E402

import marco                                # noqa: E402
from solido import leer_fbx                 # noqa: E402

fallos = []


def revisar(ok, texto):
    print(("  bien  " if ok else "  MAL   ") + texto, flush=True)
    if not ok:
        fallos.append(texto)


def distancias(malla_v, malla_f, puntos):
    """Distancia (mm) de cada punto a la superficie de la malla."""
    escena = o3d.t.geometry.RaycastingScene()
    escena.add_triangles(o3d.core.Tensor(np.asarray(malla_v, np.float32)),
                         o3d.core.Tensor(np.asarray(malla_f, np.uint32)))
    return escena.compute_distance(o3d.core.Tensor(np.asarray(puntos, np.float32))).numpy()


def main():
    sys.stdout.reconfigure(errors="replace")            # consolas de Windows sin UTF-8
    ap = argparse.ArgumentParser()
    ap.add_argument("carpeta")
    ap.add_argument("--guardar")
    ap.add_argument("--comparar")
    ap.add_argument("--factor", type=float, default=1.0)
    a = ap.parse_args()
    res = os.path.join(a.carpeta, "resultado")
    resumen = {}

    ply = os.path.join(res, "nube.ply")
    revisar(marco.ply_en_cad(ply), "nube.ply está en milímetros y Z arriba")
    nube = np.asarray(o3d.io.read_point_cloud(ply).points)
    V, F = leer_fbx(os.path.join(res, "obj", "modelo_navisworks.fbx"))
    resumen["nube"] = [nube.min(0).tolist(), nube.max(0).tolist()]
    resumen["fbx"] = [V.min(0).tolist(), V.max(0).tolist()]
    for nombre in ("nube", "fbx"):
        lo, hi = np.array(resumen[nombre])
        print(f"        {nombre}: " + " × ".join(f"{x:.0f}" for x in hi - lo) + " mm; de "
              + str([int(x) for x in lo]) + " a " + str([int(x) for x in hi]), flush=True)

    muestra = nube[::max(1, len(nube) // 20000)]
    d = distancias(V, F, muestra)
    revisar(np.median(d) < 15 and np.percentile(d, 80) < 40,
            f"la nube cae sobre la malla: mediana {np.median(d):.1f} mm, 80 % a menos de {np.percentile(d, 80):.1f} mm")

    step = os.path.join(res, "solido.step")
    if os.path.exists(step):
        with open(step, encoding="ascii", errors="replace") as f:
            puntos = np.array([[float(x) for x in m.split(",")] for m in
                               re.findall(r"CARTESIAN_POINT\('',\(([^)]*)\)\)", f.read())])
        puntos = puntos[np.abs(puntos).sum(1) > 0]          # el punto (0,0,0) es de la definición del archivo
        resumen["step"] = [puntos.min(0).tolist(), puntos.max(0).tolist()]
        ds = distancias(V, F, puntos[::max(1, len(puntos) // 20000)])
        revisar(np.median(ds) < 25, f"el sólido cae sobre la malla: mediana {np.median(ds):.1f} mm")

    medidas = (marco.medidas_iphone(a.carpeta) or {}).get("medidas", [])
    if medidas:
        m = medidas[0]
        # visor (m, Y arriba) -> CAD (mm, Z arriba)
        p = np.array([[q[0], -q[2], q[1]] for q in (m["a"], m["b"])]) * 1000.0
        dm = distancias(V, F, p)
        resumen["medida"] = float(np.linalg.norm(p[0] - p[1]))
        revisar(dm.max() < 100, f"la medida hecha al escanear cae sobre el modelo (a {dm.max():.0f} mm de la superficie)")
        print(f"        medida: {resumen['medida']:.1f} mm", flush=True)

    if a.comparar:
        with open(a.comparar, encoding="utf-8") as f:
            antes = json.load(f)
        for nombre in ("nube", "fbx", "step"):
            if nombre in antes:
                esperado = np.array(antes[nombre]) * a.factor
                dif = np.abs(np.array(resumen.get(nombre, np.full_like(esperado, np.inf))) - esperado).max()
                revisar(dif < 0.6, f"{nombre} quedó ×{a.factor:g} (diferencia {dif:.2f} mm)")
        if "medida" in antes:
            dif = abs(resumen.get("medida", 0) - antes["medida"] * a.factor)
            revisar(dif < 0.6, f"la medida quedó ×{a.factor:g} (diferencia {dif:.2f} mm)")
    if a.guardar:
        with open(a.guardar, "w", encoding="utf-8") as f:
            json.dump(resumen, f)
    if fallos:
        print(f"ERROR: {len(fallos)} revisiones fallaron", flush=True)
        return 1
    print("Coordenadas correctas", flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
