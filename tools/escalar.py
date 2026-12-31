#!/usr/bin/env python3
"""Corrige la escala de un escaneo ya terminado sin volver a procesarlo (las fotos ya no hacen falta): multiplica la
nube, el FBX, el STEP y las medidas por el factor, alrededor del origen (centro, piso). El factor queda acumulado en
escala.json para lo que se cree después.

Uso: python -I escalar.py <carpeta del escaneo> <factor>"""
import json
import os
import re
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import numpy as np                          # noqa: E402

import marco as M                           # noqa: E402

_FBX_VERTICES = re.compile(r"(Vertices: \*\d+ \{\s*a: )([^}]*?)(\s*\})")
_STEP_PUNTO = re.compile(r"CARTESIAN_POINT\('',\(([^)]*)\)\)")


def _fbx(ruta, f):
    from formatos_cad import _arr
    with open(ruta, encoding="utf-8") as fh:
        texto = fh.read()

    def por(m):
        v = np.fromstring(m[2].replace("\n", "").replace("\t", ""), sep=",") * f
        return m[1] + _arr(v, "%.2f")[1] + m[3]
    nuevo, n = _FBX_VERTICES.subn(por, texto)
    if not n:
        raise ValueError("No se pudo leer la malla del FBX.")
    with open(ruta + ".escalado", "w", encoding="utf-8", newline="\n") as fh:
        fh.write(nuevo)


def _step(ruta, f):
    with open(ruta, encoding="ascii", errors="replace") as fh:
        texto = fh.read()
    nuevo = _STEP_PUNTO.sub(lambda m: "CARTESIAN_POINT('',({:.3f},{:.3f},{:.3f}))".format(
        *(float(x) * f for x in m[1].split(","))), texto)
    with open(ruta + ".escalado", "w", encoding="ascii", errors="replace") as fh:    # como lo escribe solido.py
        fh.write(nuevo)


def _ply(ruta, f):
    import open3d as o3d
    n = o3d.io.read_point_cloud(ruta)
    pts, col = np.asarray(n.points) * f, np.asarray(n.colors)
    if M.ply_en_cad(ruta):
        M.escribir_ply(ruta + ".escalado", pts, col)
    else:                                   # nube de una versión anterior: se queda en sus coordenadas
        n.points = o3d.utility.Vector3dVector(pts)
        o3d.io.write_point_cloud(ruta + ".escalado.ply", n)
        os.replace(ruta + ".escalado.ply", ruta + ".escalado")


def _medidas(ruta, f, del_visor):
    """Medidas guardadas en coordenadas del modelo. Las del iPhone hechas al escanear (ARKit) no se tocan aquí:
    se convierten al leerlas, ya con el factor acumulado."""
    with open(ruta, encoding="utf-8") as fh:
        d = json.load(fh)
    if not del_visor and d.get("sistema") == "arkit":
        return False
    for m in d.get("medidas", []):
        for p in ("a", "b"):
            if isinstance(m.get(p), list):
                m[p] = [float(x) * f for x in m[p]]
    if del_visor:
        d["escala"] = 1.0                   # el modelo ya queda corregido
    with open(ruta + ".escalado", "w", encoding="utf-8") as fh:
        json.dump(d, fh, indent=1)
    return True


def _reemplazar(origen, destino):
    for intento in range(20):               # en Windows el antivirus o el visor pueden tenerlo abierto un momento
        try:
            os.replace(origen, destino)
            return
        except PermissionError:
            if intento == 19:
                raise
            time.sleep(0.25)


def _cambiar(rutas):
    """Pone los archivos corregidos en su lugar: todos o ninguno (en Windows otro programa puede tener abierto alguno)."""
    apartados = []
    try:
        for ruta in rutas:
            _reemplazar(ruta, ruta + ".antes")
            apartados.append(ruta)
        for ruta in rutas:
            _reemplazar(ruta + ".escalado", ruta)
    except OSError:
        for ruta in apartados:
            _reemplazar(ruta + ".antes", ruta)
        raise
    for ruta in apartados:
        try:
            os.remove(ruta + ".antes")
        except OSError:
            pass


def aplicar(carpeta, f):
    """Aplica el factor a todo lo ya creado. Devuelve la lista de lo que se corrigió."""
    res = os.path.join(carpeta, "resultado")
    fbx = os.path.join(res, "obj", "modelo_navisworks.fbx")
    step = os.path.join(res, "solido.step")
    ply = os.path.join(res, "nube.ply")
    con_fotos = os.path.exists(os.path.join(carpeta, "frames.jsonl"))
    cambios, hechos = [], []
    try:
        # primero se escriben todos los archivos nuevos; solo si todos salieron bien se cambian los de verdad
        if os.path.exists(fbx):
            _fbx(fbx, f)
            cambios.append(fbx)
            hechos.append("FBX")
        if os.path.exists(step):
            _step(step, f)
            cambios.append(step)
            hechos.append("STEP")
        # una nube antigua que todavía se puede volver a crear se corregirá al pasarla al sistema nuevo
        if os.path.exists(ply) and (M.ply_en_cad(ply) or not con_fotos):
            _ply(ply, f)
            cambios.append(ply)
            hechos.append("nube")
        for nombre in ("medidas.json", "medidas_iphone.json"):
            ruta = os.path.join(carpeta, nombre)
            if os.path.exists(ruta) and _medidas(ruta, f, nombre == "medidas.json"):
                cambios.append(ruta)
        if not hechos:
            raise ValueError("Este escaneo no tiene nube ni modelo que corregir.")
        _cambiar(cambios)
    finally:
        for ruta in (fbx, step, ply, os.path.join(carpeta, "medidas.json"), os.path.join(carpeta, "medidas_iphone.json")):
            for resto in (ruta + ".escalado", ruta + ".escalado.parte", ruta + ".escalado.ply"):
                if os.path.exists(resto):
                    os.remove(resto)
    M.anotar_escala(carpeta, f)
    # copias para ver (se vuelven a crear solas a partir de lo corregido)
    glb = os.path.join(res, "modelo_texturizado.glb")
    if os.path.exists(glb):
        os.remove(glb)
    vista = os.path.join(res, "vista_foto.ply")
    if os.path.exists(vista):
        _reemplazar(vista, os.path.join(res, "vista_foto_sin_escala.ply"))
    return hechos


def main():
    carpeta, factor = sys.argv[1], float(sys.argv[2])
    try:
        hechos = aplicar(carpeta, factor)
    except (ValueError, OSError) as e:
        print(f"ERROR: {e}", flush=True)
        return 2
    print(f"Escala corregida ×{factor:.5f} en: {', '.join(hechos)}", flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
