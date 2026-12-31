#!/usr/bin/env python3
"""Sólido STEP (para SolidWorks y otros CAD) a partir de la malla ya creada (resultado/obj/modelo_navisworks.fbx).

Es un B-rep de caras planas triangulares. Si la malla queda cerrada sale como sólido; si le faltan partes, como
superficies (se dice cuál de las dos fue)."""
import os
import re
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))

import numpy as np                          # noqa: E402
import open3d as o3d                        # noqa: E402

CARAS = 40_000                              # con más, un CAD tarda muchísimo en abrir el STEP


def progreso(f, texto):
    base = float(os.environ.get("LEVANTA_AVANCE_BASE", "0"))
    print(f"@@PROGRESO {base + (1 - base) * f:.4f}|{texto}", flush=True)


def leer_fbx(ruta):
    """Vértices (mm) y triángulos del FBX de texto que escribe formatos_cad.write_fbx."""
    with open(ruta, encoding="utf-8", errors="replace") as f:
        texto = f.read()
    V, F, base = [], [], 0
    for m in re.finditer(r"Vertices: \*\d+ \{\s*a: ([^}]*)\}\s*PolygonVertexIndex: \*\d+ \{\s*a: ([^}]*)\}", texto):
        v = np.fromstring(m[1].replace("\n", "").replace("\t", ""), sep=",").reshape(-1, 3)
        i = np.fromstring(m[2].replace("\n", "").replace("\t", ""), sep=",", dtype=np.int64).reshape(-1, 3)
        i[:, 2] = -i[:, 2] - 1                  # FBX marca el fin de cada cara con el índice negado
        V.append(v)
        F.append(i + base)
        base += len(v)
    if not V:
        raise ValueError("La malla está vacía o no se pudo leer.")
    return np.concatenate(V), np.concatenate(F)


def preparar(V, F, caras=CARAS):
    """Une vértices repetidos, aligera y trata de cerrar los huecos. Devuelve (vértices, caras)."""
    m = o3d.geometry.TriangleMesh(o3d.utility.Vector3dVector(V), o3d.utility.Vector3iVector(F))
    m.merge_close_vertices(0.01)
    m.remove_duplicated_triangles()
    m.remove_degenerate_triangles()
    if len(m.triangles) > caras:
        m = m.simplify_quadric_decimation(caras)
    m.remove_degenerate_triangles()
    m.remove_non_manifold_edges()
    # tapar huecos (no muy grandes: tapar media pieza sería inventarla)
    lado = float(np.linalg.norm(m.get_axis_aligned_bounding_box().get_extent()))
    try:
        # ojo: se copian los arreglos mientras el objeto de Open3D sigue vivo (si no, salen vértices basura)
        entrada = o3d.t.geometry.TriangleMesh.from_legacy(m)
        tapada = entrada.fill_holes(hole_size=0.25 * lado)
        v = np.array(tapada.vertex.positions.numpy(), dtype=np.float64)
        i = np.array(tapada.triangle.indices.numpy(), dtype=np.int32)
        antes = np.abs(np.asarray(m.vertices)).max()
        if len(i) >= len(m.triangles) and np.isfinite(v).all() and np.abs(v).max() <= antes + 1:
            m = o3d.geometry.TriangleMesh(o3d.utility.Vector3dVector(v), o3d.utility.Vector3iVector(i))
        else:
            print("No se pudieron tapar los huecos de la malla.", flush=True)
    except Exception:                           # noqa: BLE001 — sin tapar también sirve
        pass
    if len(m.triangles):                        # fuera las migajas sueltas (menos del 1 % del área)
        grupo, _n, area = m.cluster_connected_triangles()
        area = np.asarray(area)
        m.remove_triangles_by_mask(area[np.asarray(grupo)] < 0.01 * area.sum())
    m.orient_triangles()
    m.remove_unreferenced_vertices()
    return np.asarray(m.vertices), np.asarray(m.triangles)


def escribir_step(ruta, V, F, nombre):
    """Devuelve (caras escritas, cuerpos sólidos, superficies abiertas)."""
    V = np.round(V, 3)
    V, inv = np.unique(V, axis=0, return_inverse=True)
    F = inv.reshape(-1)[F]
    n = np.cross(V[F[:, 1]] - V[F[:, 0]], V[F[:, 2]] - V[F[:, 0]])
    area2 = np.linalg.norm(n, axis=1)
    lados = np.stack([np.linalg.norm(V[F[:, a]] - V[F[:, b]], axis=1) for a, b in ((0, 1), (1, 2), (2, 0))])
    bien = (area2 >= 0.01 * lados.max(0)) & (area2 > 0)     # una sola astilla hace que un CAD no lea nada
    F, n = F[bien], n[bien] / area2[bien, None]
    if not len(F):
        raise ValueError("No quedó ninguna cara válida para el STEP.")

    # cuerpos: caras unidas por aristas; cerrado = cada arista con exactamente dos caras
    aristas = np.sort(F[:, [[0, 1], [1, 2], [2, 0]]].reshape(-1, 2), axis=1)
    _, cual, cuantas = np.unique(aristas, axis=0, return_inverse=True, return_counts=True)
    cual = cual.reshape(-1)
    padre = np.arange(len(F))

    def raiz(x):
        while padre[x] != x:
            padre[x] = padre[padre[x]]
            x = padre[x]
        return x

    primera = {}
    for k, e in enumerate(cual.tolist()):
        t = k // 3
        if e in primera:
            a, b = raiz(primera[e]), raiz(t)
            if a != b:
                padre[b] = a
        else:
            primera[e] = t
    grupo = np.array([raiz(t) for t in range(len(F))])
    abierta = (cuantas[cual] != 2).reshape(-1, 3).any(1)

    nombre = "".join(c for c in nombre if c.isalnum() or c in "_- ") or "pieza"
    ahora = time.strftime("%Y-%m-%dT%H:%M:%S")
    o = [f"ISO-10303-21;\nHEADER;\nFILE_DESCRIPTION(('Levantamiento 3D'),'2;1');\n"
         f"FILE_NAME('{nombre}.step','{ahora}',('Levanta'),(''),'Levanta','Levanta','');\n"
         "FILE_SCHEMA(('AUTOMOTIVE_DESIGN { 1 0 10303 214 1 1 1 1 }'));\nENDSEC;\nDATA;\n",
         "#1=APPLICATION_CONTEXT('core data for automotive mechanical design processes');\n"
         "#2=APPLICATION_PROTOCOL_DEFINITION('international standard','automotive_design',2000,#1);\n"
         "#3=PRODUCT_CONTEXT('',#1,'mechanical');\n"
         f"#4=PRODUCT('{nombre}','{nombre}','',(#3));\n"
         "#5=PRODUCT_DEFINITION_FORMATION('','',#4);\n#6=PRODUCT_DEFINITION_CONTEXT('part definition',#1,'design');\n"
         "#7=PRODUCT_DEFINITION('design','',#5,#6);\n#8=PRODUCT_DEFINITION_SHAPE('','',#7);\n"
         "#9=PRODUCT_RELATED_PRODUCT_CATEGORY('part','',(#4));\n"
         "#10=( LENGTH_UNIT() NAMED_UNIT(*) SI_UNIT(.MILLI.,.METRE.) );\n"
         "#11=( NAMED_UNIT(*) PLANE_ANGLE_UNIT() SI_UNIT($,.RADIAN.) );\n"
         "#12=( NAMED_UNIT(*) SI_UNIT($,.STERADIAN.) SOLID_ANGLE_UNIT() );\n"
         "#13=UNCERTAINTY_MEASURE_WITH_UNIT(LENGTH_MEASURE(1.E-03),#10,'distance_accuracy_value','confusion accuracy');\n"
         "#14=( GEOMETRIC_REPRESENTATION_CONTEXT(3) GLOBAL_UNCERTAINTY_ASSIGNED_CONTEXT((#13)) "
         "GLOBAL_UNIT_ASSIGNED_CONTEXT((#10,#11,#12)) REPRESENTATION_CONTEXT('Context #1','3D Context') );\n"
         "#15=CARTESIAN_POINT('',(0.,0.,0.));\n#16=DIRECTION('',(0.,0.,1.));\n#17=DIRECTION('',(1.,0.,0.));\n"
         "#18=AXIS2_PLACEMENT_3D('',#15,#16,#17);\n"]
    base = 21
    o += [f"#{base + i}=CARTESIAN_POINT('',({p[0]:.3f},{p[1]:.3f},{p[2]:.3f}));\n" for i, p in enumerate(V.tolist())]
    k = base + len(V)

    def lista(ids):
        return ",\n".join(",".join(f"#{i}" for i in ids[j:j + 16]) for j in range(0, len(ids), 16))

    solidos, abiertas = [], []
    for g in np.unique(grupo):
        caras = np.nonzero(grupo == g)[0]
        ids = []
        for t in caras.tolist():
            a, b, c = (base + int(x) for x in F[t])
            o.append(f"#{k}=DIRECTION('',({n[t, 0]:.6f},{n[t, 1]:.6f},{n[t, 2]:.6f}));\n"
                     f"#{k + 1}=AXIS2_PLACEMENT_3D('',#{a},#{k},$);\n#{k + 2}=PLANE('',#{k + 1});\n"
                     f"#{k + 3}=POLY_LOOP('',(#{a},#{b},#{c}));\n#{k + 4}=FACE_OUTER_BOUND('',#{k + 3},.T.);\n"
                     f"#{k + 5}=FACE_SURFACE('',(#{k + 4}),#{k + 2},.T.);\n")
            ids.append(k + 5)
            k += 6
        if not abierta[caras].any():
            o.append(f"#{k}=CLOSED_SHELL('',({lista(ids)}));\n#{k + 1}=FACETED_BREP('',#{k});\n")
            solidos.append(k + 1)
            k += 2
        else:
            o.append(f"#{k}=OPEN_SHELL('',({lista(ids)}));\n")
            abiertas.append(k)
            k += 1
    items = list(solidos)
    if abiertas:
        o.append(f"#{k}=SHELL_BASED_SURFACE_MODEL('',({lista(abiertas)}));\n")
        items.append(k)
    tipo = ("FACETED_BREP_SHAPE_REPRESENTATION" if not abiertas else
            "MANIFOLD_SURFACE_SHAPE_REPRESENTATION" if not solidos else "SHAPE_REPRESENTATION")
    o.append(f"#19=SHAPE_DEFINITION_REPRESENTATION(#8,#20);\n#20={tipo}('{nombre}',(#18,{lista(items)}),#14);\n"
             "ENDSEC;\nEND-ISO-10303-21;\n")
    with open(ruta + ".parcial", "w", encoding="ascii", errors="replace") as f:
        f.writelines(o)
    os.replace(ruta + ".parcial", ruta)
    return len(F), len(solidos), len(abiertas)


def main():
    carpeta = sys.argv[1]
    res = os.path.join(carpeta, "resultado")
    try:
        progreso(0.05, "Leyendo la malla")
        V, F = leer_fbx(os.path.join(res, "obj", "modelo_navisworks.fbx"))
        progreso(0.3, "Cerrando huecos y aligerando la malla")
        V, F = preparar(V, F)
        progreso(0.6, "Escribiendo el sólido STEP")
        caras, solidos, abiertas = escribir_step(os.path.join(res, "solido.step"), V, F,
                                                 os.path.basename(carpeta).replace("RGBD_", ""))
    except (ValueError, OSError) as e:
        print(f"ERROR: {e}", flush=True)
        return 2
    que = (f"sólido cerrado ({solidos} cuerpo(s))" if not abiertas else
           f"{solidos} sólido(s) y {abiertas} superficie(s) abierta(s): al escaneo le faltan partes")
    print(f"STEP listo: {caras:,} caras · {que}", flush=True)
    progreso(1.0, "Sólido listo")
    return 0


if __name__ == "__main__":
    sys.exit(main())
