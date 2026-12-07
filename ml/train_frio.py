#!/usr/bin/env python3
"""
train_frio.py — Mantenimiento predictivo de cámaras de frío (TinyML, mini-rv32e v5)

Detecta, con temperatura, humedad y vibración del compresor, dos fallas que
avanzan lentamente:

    0 normal
    1 burlete     goma de la puerta gastada: entra aire tibio y húmedo
    2 compresor   compresor o chiller perdiendo capacidad (válvulas, falta de
                  refrigerante, rodamientos): enfría más lento y vibra más

    python3 ml/train_frio.py                 # datos simulados (física simple)
    python3 ml/train_frio.py --csv datos.csv # datos REALES (ver formato abajo)

Escribe sw/frio_model.s (pesos + ventanas de prueba) y ml/frio_ref.json.

Cada VENTANA son 64 minutos de lecturas (una por minuto):
    T  temperatura en décimas de °C   (SHT31)
    H  humedad en décimas de %HR      (SHT31)
    V  vibración RMS en mg            (ADXL345 sobre el compresor)
De la ventana se calculan 16 RASGOS enteros (función rasgos(), idéntica a
sw/frio.s) y una red 16 -> 16 -> 3 int8 (la misma de train_tinyml.py) decide.

La vibración dice si el compresor está encendido (V > VIB_ON), así que no hace
falta cablear nada al compresor para saber su ciclo de trabajo.

Formato CSV para datos reales (una fila por minuto, en orden):
    T_C,HR_pct,vib_mg,clase           clase = normal | burlete | compresor
    3.2,86.5,62,normal
Se cortan ventanas de 64 filas seguidas con la misma clase.
"""
import argparse
import json
import os
import sys

import numpy as np

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
sys.path.insert(0, HERE)
from train_tinyml import train, float_predict, quantize  # noqa: E402  (misma red y cuantización)

CLASSES = ["normal", "burlete", "compresor"]
WIN = 64            # minutos por ventana (potencia de 2: la media es un >> 6)
SP_DECI = 30        # consigna de la cámara: 3,0 °C
VIB_ON = 20         # mg: sobre esto el compresor está encendido
DOOR_JUMP = 8       # +0,8 °C en un minuto = apertura de puerta
H_REF = 850         # 85,0 %HR (referencia para centrar la humedad)
ALARMA_T = 80       # alarma clásica: media de la ventana >= 8,0 °C

NOMBRES = ["ciclo de trabajo", "arranques", "T media - consigna", "T max - min",
           "subida T apagado", "bajada T encendido", "HR media", "HR max - min",
           "vibración media", "vibración máx", "aspereza vibración", "aperturas de puerta",
           "encendido más largo", "tendencia T", "T mínima - consigna", "actividad HR"]


# ----------------------------------------------------------------------------
# Simulador físico (minuto a minuto, vectorizado sobre n cámaras)
# ----------------------------------------------------------------------------
class Camaras:
    def __init__(self, rng, n, g=0.0, c=0.0):
        self.r, self.n = rng, n
        self.g = np.ones(n) * g                       # desgaste del burlete 0..1
        self.c = np.ones(n) * c                       # desgaste del compresor 0..1
        self.k_wall = rng.uniform(0.0025, 0.0045, n)  # aislación (1/min)
        self.q0 = rng.uniform(0.22, 0.32, n)          # capacidad de enfriamiento (°C/min)
        self.band = rng.uniform(1.0, 2.0, n)          # histéresis del termostato
        self.amb0 = rng.uniform(16, 28, n)            # temperatura del galpón
        self.amb_amp = rng.uniform(2, 6, n)           # ciclo diario
        self.load = rng.uniform(0, 0.02, n)           # carga de producto
        self.door_rate = rng.uniform(0, 3, n) / 60    # aperturas por minuto
        self.v0 = rng.uniform(40, 90, n)              # vibración propia de cada montaje
        self.T = SP_DECI / 10 + rng.uniform(-1, 1, n)
        self.H = rng.uniform(78, 90, n)
        self.on = rng.random(n) < 0.3
        self.t = rng.uniform(0, 1440, n)              # minuto del día

    def step(self):
        r, n = self.r, self.n
        amb = self.amb0 + self.amb_amp * np.sin(2 * np.pi * (self.t - 540) / 1440)
        sp = SP_DECI / 10
        self.on = np.where(self.T > sp + self.band / 2, True,
                           np.where(self.T < sp - self.band / 2, False, self.on))
        q = self.q0 * (1 - 0.75 * self.c)                       # compresor gastado: menos capacidad
        rise = (self.k_wall + 0.010 * self.g) * (amb - self.T) + self.load   # burlete: más filtración
        door = r.random(n) < self.door_rate
        self.T = (self.T + rise - self.on * q + r.normal(0, 0.03, n)
                  + door * r.uniform(0.5, 1.5, n) * (amb - self.T) / 20)
        inf = 0.02 + 0.12 * self.g                              # entra aire húmedo
        self.H = np.clip(self.H + inf * (97 - self.H) - self.on * 0.06 * (self.H - 72)
                         + door * r.uniform(4, 12, n) + r.normal(0, 0.3, n), 30, 100)
        vib = np.where(self.on, self.v0 * (1 + 1.2 * self.c) + r.normal(0, 1, n) * (4 + 10 * self.c),
                       np.abs(r.normal(4, 1.5, n)))
        vib = vib + (self.on & (r.random(n) < 0.1 * self.c)) * r.uniform(30, 80, n)   # golpes
        self.t = self.t + 1
        return (np.round(self.T * 10).astype(np.int64), np.round(self.H * 10).astype(np.int64),
                np.clip(np.round(vib), 0, 2000).astype(np.int64))

    def window(self):
        T, H, V = (np.zeros((self.n, WIN), dtype=np.int64) for _ in range(3))
        for i in range(WIN):
            T[:, i], H[:, i], V[:, i] = self.step()
        return T, H, V


# ----------------------------------------------------------------------------
# Rasgos ENTEROS: bit a bit iguales a sw/frio.s
# ----------------------------------------------------------------------------
def tdiv(a, b):
    """División entera truncando hacia 0 (como el firmware); b >= 0, b = 0 -> 0."""
    bs = np.where(b == 0, 1, b)
    return np.where(b == 0, 0, np.sign(a) * (np.abs(a) // bs))


def rasgos(T, H, V):
    T, H, V = (np.atleast_2d(np.asarray(x, dtype=np.int64)) for x in (T, H, V))
    on = V > VIB_ON
    n_on = on.sum(1)
    starts = (on[:, 1:] & ~on[:, :-1]).sum(1)
    run = np.zeros(len(T), dtype=np.int64)
    best = np.zeros(len(T), dtype=np.int64)
    for i in range(WIN):
        run = np.where(on[:, i], run + 1, 0)
        best = np.maximum(best, run)
    d = T[:, 1:] - T[:, :-1]
    on1 = on[:, 1:]
    s_on, n_on_d = (d * on1).sum(1), on1.sum(1)
    s_off, n_off_d = (d * ~on1).sum(1), (WIN - 1) - on1.sum(1)
    pair = on[:, 1:] & on[:, :-1]
    rough = (np.abs(V[:, 1:] - V[:, :-1]) * pair).sum(1)
    f = np.stack([
        2 * n_on,                                   # 0 ciclo de trabajo (2 = 1 minuto)
        16 * starts,                                # 1 arranques del compresor
        (T.sum(1) >> 6) - SP_DECI,                  # 2 T media - consigna
        T.max(1) - T.min(1),                        # 3 excursión de T
        tdiv(16 * s_off, n_off_d),                  # 4 subida de T con compresor apagado
        tdiv(-16 * s_on, n_on_d),                   # 5 bajada de T con compresor encendido
        ((H.sum(1) >> 6) - H_REF) >> 1,             # 6 HR media
        (H.max(1) - H.min(1)) >> 1,                 # 7 excursión de HR
        tdiv(V.sum(1, where=on), n_on) >> 1,        # 8 vibración media encendido
        V.max(1) >> 2,                              # 9 vibración máxima
        tdiv(4 * rough, pair.sum(1)),               # 10 aspereza (cambio minuto a minuto)
        16 * (d > DOOR_JUMP).sum(1),                # 11 aperturas de puerta
        2 * best,                                   # 12 encendido continuo más largo
        T[:, -1] - T[:, 0],                         # 13 tendencia en la ventana
        T.min(1) - SP_DECI,                         # 14 T mínima - consigna
        np.abs(H[:, 1:] - H[:, :-1]).sum(1) >> 2,   # 15 actividad de HR
    ], axis=1)
    return np.clip(f, -128, 127)


def int_infer(q, X):
    """Red entera (igual que infer en sw/nn_lib.s), vectorizada."""
    X = np.atleast_2d(X)
    h = np.clip(((X @ q["w1"].T + q["b1"]) * q["m1"]) >> q["sh1"], 0, 127)
    z = h @ q["w2"].T + q["b2"]
    return np.argmax(z, axis=1), z                 # empate: la primera (igual que el chip)


# ----------------------------------------------------------------------------
# Datos
# ----------------------------------------------------------------------------
def simular(rng, n):
    y = rng.integers(0, 3, n)
    sano = lambda: rng.uniform(0, 0.15, n)
    malo = lambda: rng.uniform(0.35, 1.0, n)
    g = np.where(y == 1, malo(), sano())
    c = np.where(y == 2, malo(), sano())
    cam = Camaras(rng, n)
    cam.g, cam.c = g, c
    for _ in range(120):                             # 2 h para olvidar el estado inicial
        cam.step()
    T, H, V = cam.window()
    return T, H, V, y


def leer_csv(path):
    filas = []
    for ln in open(path):
        p = [x.strip() for x in ln.split(",")]
        if len(p) < 4 or ln.startswith("#"):
            continue
        try:
            t, h, v = float(p[0]), float(p[1]), float(p[2])
        except ValueError:
            continue                                  # encabezado
        cls = CLASSES.index(p[3]) if p[3] in CLASSES else int(p[3])
        filas.append((round(t * 10), round(h * 10), round(v), cls))
    Ts, Hs, Vs, ys = [], [], [], []
    i = 0
    while i + WIN <= len(filas):
        blk = filas[i:i + WIN]
        if all(f[3] == blk[0][3] for f in blk):
            Ts.append([f[0] for f in blk]); Hs.append([f[1] for f in blk])
            Vs.append([f[2] for f in blk]); ys.append(blk[0][3])
            i += WIN
        else:
            i += 1
    if len(ys) < 30:
        sys.exit("El CSV tiene solo %d ventanas de 64 minutos con clase pareja: muy pocas." % len(ys))
    return (np.array(Ts), np.array(Hs), np.array(Vs), np.array(ys))


# ----------------------------------------------------------------------------
# ¿Con cuánta anticipación avisa? (simulación de 120 días de desgaste)
# ----------------------------------------------------------------------------
def anticipacion(rng, q, tipo, n=30, dias=120, k=24, umbral=18):
    """tipo 0: sin desgaste (falsas alarmas); 1: burlete 0->100%; 2: compresor 0->100%.
    Aviso del modelo: >= `umbral` de las últimas `k` ventanas (~1 día) con la falla."""
    cam = Camaras(rng, n)
    nw = int(dias * 1440 / WIN)
    cls = np.zeros((n, nw), dtype=np.int64)
    meanT = np.zeros((n, nw), dtype=np.int64)
    for w in range(nw):
        frac = w / nw
        if tipo == 1:
            cam.g[:] = frac
        elif tipo == 2:
            cam.c[:] = frac
        T, H, V = cam.window()
        cls[:, w] = int_infer(q, rasgos(T, H, V))[0]
        meanT[:, w] = T.sum(1) >> 6
    falla = (cls == tipo) if tipo else (cls != 0)
    cs = np.cumsum(falla, axis=1)
    cuenta = cs - np.concatenate([np.zeros((n, k), dtype=np.int64), cs[:, :-k]], axis=1)
    aviso = cuenta >= umbral
    dia = lambda m: np.where(m.any(1), m.argmax(1) * WIN / 1440.0, np.nan)
    return dia(aviso), dia(meanT >= ALARMA_T), aviso, nw


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--csv", help="entrenar con datos reales")
    args = ap.parse_args()
    rng = np.random.default_rng(2026)

    if args.csv:
        T, H, V, y = leer_csv(args.csv)
        idx = rng.permutation(len(y))
        cut = int(0.75 * len(y))
        tr, te = idx[:cut], idx[cut:]
        Ttr, Htr, Vtr, ytr = T[tr], H[tr], V[tr], y[tr]
        Tte, Hte, Vte, yte = T[te], H[te], V[te], y[te]
        origen = "CSV " + os.path.basename(args.csv)
    else:
        Ttr, Htr, Vtr, ytr = simular(rng, 4000)
        Tte, Hte, Vte, yte = simular(rng, 1200)
        origen = "simulación física"

    xtr = rasgos(Ttr, Htr, Vtr).astype(float)
    xte = rasgos(Tte, Hte, Vte)
    w1, b1, w2, b2 = train(xtr, ytr, rng, epochs=1500)
    acc_f = float(np.mean(float_predict(xte.astype(float), w1, b1, w2, b2)[0] == yte))
    q = quantize(w1, b1, w2, b2, xtr)
    pred, _ = int_infer(q, xte)
    acc_q = float(np.mean(pred == yte))
    conf = np.zeros((3, 3), dtype=int)
    for t, p in zip(yte, pred):
        conf[t][p] += 1

    # 6 ventanas de prueba para el chip (2 por clase; una mal clasificada si hay)
    chosen = [i for c in range(3) for i in np.flatnonzero(yte == c)[:2]]
    wrong = [i for i in np.flatnonzero(pred != yte) if i not in chosen]
    if wrong and all(pred[i] == yte[i] for i in chosen):
        chosen[-1] = wrong[0]
    ref = []
    for i in chosen:
        cls, z = int_infer(q, xte[i])
        ref.append(dict(esperado=int(yte[i]), clase=int(cls[0]), logits=[int(v) for v in z[0]],
                        rasgos=[int(v) for v in xte[i]]))

    info = dict(origen=origen, clases=CLASSES, rasgos=NOMBRES, precision_float=acc_f,
                precision_int8=acc_q, matriz_confusion_int8=conf.tolist(),
                m1=q["m1"], sh1=q["sh1"], vectores=ref)

    print("Datos: %s. Precisión en %d ventanas de prueba: float %.1f%%  int8 %.1f%%"
          % (origen, len(yte), 100 * acc_f, 100 * acc_q))
    print("Matriz de confusión int8 (filas = real, columnas = predicho):")
    for c in range(3):
        print("  %-10s %s" % (CLASSES[c], conf[c].tolist()))

    if not args.csv:
        print("\nSimulación de 120 días en 30 cámaras distintas (aviso = 18 de 24 ventanas):")
        res = {}
        d0, dc0, aviso0, nw = anticipacion(np.random.default_rng(7), q, 0)
        fa_cam = int(np.sum(~np.isnan(d0)))
        fa_dias = float(np.sum(aviso0) * WIN / 1440.0)
        fc_cam = int(np.sum(~np.isnan(dc0)))
        print("  sin desgaste: modelo con falsa alarma en %d de 30 cámaras (%.1f días-cámara en aviso de 3.600);"
              " alarma clásica en %d de 30" % (fa_cam, fa_dias, fc_cam))
        res["sin_desgaste"] = dict(camaras_con_falsa_alarma=fa_cam, dias_en_aviso=fa_dias,
                                   camaras_con_alarma_clasica=fc_cam)
        for tipo in (1, 2):
            dm, dc, _, _ = anticipacion(np.random.default_rng(10 + tipo), q, tipo)
            ambos = ~np.isnan(dm) & ~np.isnan(dc)
            adel = dc[ambos] - dm[ambos]
            r = dict(dia_aviso_modelo_mediana=float(np.nanmedian(dm)),
                     desgaste_al_avisar_pct=float(100 * np.nanmedian(dm) / 120),
                     camaras_con_aviso=int(np.sum(~np.isnan(dm))),
                     camaras_con_alarma_clasica=int(np.sum(~np.isnan(dc))),
                     dia_alarma_clasica_mediana=float(np.nanmedian(dc)) if np.any(~np.isnan(dc)) else None,
                     anticipacion_dias_mediana=float(np.median(adel)) if len(adel) else None,
                     anticipacion_dias_min=float(np.min(adel)) if len(adel) else None,
                     camaras_sin_alarma_clasica_pero_con_aviso=int(np.sum(~np.isnan(dm) & np.isnan(dc))),
                     camaras_modelo_despues_que_clasica=int(np.sum(adel < 0)))
            res[CLASSES[tipo]] = r
            print("  %-9s aviso del modelo: día %.0f (desgaste ~%.0f%%) en %d/30 cámaras | "
                  "alarma clásica (>= 8 °C): %d/30 cámaras, día %s | anticipación mediana %s días (mínima %s; el modelo llegó después en %d)"
                  % (CLASSES[tipo], r["dia_aviso_modelo_mediana"], r["desgaste_al_avisar_pct"],
                     r["camaras_con_aviso"], r["camaras_con_alarma_clasica"],
                     "%.0f" % r["dia_alarma_clasica_mediana"] if r["dia_alarma_clasica_mediana"] else "-",
                     "%.0f" % r["anticipacion_dias_mediana"] if r["anticipacion_dias_mediana"] is not None else "-",
                     "%.0f" % r["anticipacion_dias_min"] if r["anticipacion_dias_min"] is not None else "-",
                     r["camaras_modelo_despues_que_clasica"]))
        info["anticipacion"] = res

    # ---- exportar ----
    L = ["# =============================================================================",
         "# frio_model.s — GENERADO por ml/train_frio.py (no editar a mano)",
         "# Red 16 -> 16 (ReLU) -> 3 int8 (mismo formato que tinyml_model.s) y",
         "# ventanas de prueba de 64 minutos: T[64], HR[64], vib[64] (int16).",
         "# =============================================================================",
         "        .equ M1,  %d" % q["m1"], "        .equ SH1, %d" % q["sh1"],
         "        .equ N_VEC, %d" % len(ref),
         "        .equ SP_DECI,   %d      # consigna (décimas de °C)" % SP_DECI,
         "        .equ VIB_ON,    %d      # mg: compresor encendido" % VIB_ON,
         "        .equ DOOR_JUMP, %d       # décimas de °C en un minuto" % DOOR_JUMP,
         "        .equ H_REF,     %d     # décimas de %%HR" % H_REF,
         "", "        .align 4", "layer1:"]
    for j in range(16):
        L.append("        .byte " + ", ".join(str(int(v)) for v in q["w1"][j]))
        L.append("        .word %d" % int(q["b1"][j]))
    L += ["layer1_end:", "layer2:"]
    for k in range(3):
        L.append("        .byte " + ", ".join(str(int(v)) for v in q["w2"][k]))
        L.append("        .word %d" % int(q["b2"][k]))
    L += ["layer2_end:", "", "        .align 2", "ventanas:                              # 384 bytes cada una"]
    for i in chosen:
        L.append("        # ---- %s ----" % CLASSES[int(yte[i])])
        for arr in (Tte[i], Hte[i], Vte[i]):
            L.append("        .half " + ", ".join(str(int(v)) for v in arr))
    open(os.path.join(ROOT, "sw", "frio_model.s"), "w").write("\n".join(L) + "\n")
    json.dump(info, open(os.path.join(HERE, "frio_ref.json"), "w"), indent=1)
    for r in ref:
        print("  vector esperado=%-9s chip debe dar clase=%-9s logits=%s"
              % (CLASSES[r["esperado"]], CLASSES[r["clase"]], r["logits"]))


if __name__ == "__main__":
    main()
