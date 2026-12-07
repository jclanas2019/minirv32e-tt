#!/usr/bin/env python3
"""
train_tinyml.py — Clasificador de vibración para mini-rv32e v5 (TinyML)

Entrena una red neuronal pequeña, la cuantiza a int8 y la exporta al formato
que lee el firmware sw/tinyml.s.

    python3 ml/train_tinyml.py          # escribe sw/tinyml_model.s y ml/tinyml_ref.json

Problema: a partir de 16 muestras del eje X del ADXL345 (100 muestras/s,
1 LSB = 3,9 mg), decidir si la máquina está:
    0 normal      vibración pequeña
    1 desbalance  oscilación grande y lenta (5-12 Hz: un rotor desbalanceado)
    2 golpeteo    oscilación rápida (30-45 Hz: algo suelto, roce, rodamiento)

Datos: SINTÉTICOS (senoides + ruido + offset de gravedad), con clases que se
solapan. Para un equipo real hay que reentrenar con mediciones de esa máquina:
el flujo es el mismo.

Red:  16 entradas int8 -> 16 neuronas ReLU -> 3 salidas  (323 parámetros)

Aritmética ENTERA (idéntica en este archivo y en el chip):
    media   = (Σ s_i) >> 4                    (desplazamiento aritmético)
    x_i     = sat8(s_i - media)               (quita la gravedad / offset)
    acc_j   = b1_j + Σ_i W1[j][i] · x_i       (int32, con dot4)
    h_j     = clamp((acc_j · M1) >> SH1, 0, 127)   (ReLU + recuantización)
    z_k     = b2_k + Σ_j W2[k][j] · h_j       (int32)
    clase   = argmax_k z_k
"""
import json
import math
import os

import numpy as np

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
CLASSES = ["normal", "desbalance", "golpeteo"]
N_IN, N_HID, N_OUT = 16, 16, 3
FS = 100.0


# ----------------------------------------------------------------------------
# Datos sintéticos
# ----------------------------------------------------------------------------
def make_window(rng, cls):
    t = np.arange(N_IN) / FS
    # Clases que se SOLAPAN a propósito (amplitudes y frecuencias vecinas,
    # bastante ruido, a veces una segunda componente): con datos fáciles
    # cualquier red llega a 100% y eso no dice nada.
    offset = rng.uniform(-40, 40)                      # gravedad / montaje
    noise = rng.normal(0, 6.0, N_IN)
    ph = rng.uniform(0, 2 * np.pi, 2)
    if cls == 0:
        sig = rng.uniform(0, 18) * np.sin(2 * np.pi * rng.uniform(3, 40) * t + ph[0])
    elif cls == 1:
        sig = rng.uniform(12, 60) * np.sin(2 * np.pi * rng.uniform(4, 16) * t + ph[0])
    else:
        sig = rng.uniform(10, 50) * np.sin(2 * np.pi * rng.uniform(22, 45) * t + ph[0])
    if rng.random() < 0.3:                             # componente extra (otra máquina cerca)
        sig = sig + rng.uniform(0, 12) * np.sin(2 * np.pi * rng.uniform(3, 45) * t + ph[1])
    return np.clip(np.round(offset + sig + noise), -512, 511).astype(np.int64)


def dataset(rng, n):
    xs, ys = [], []
    for _ in range(n):
        c = int(rng.integers(0, 3))
        xs.append(make_window(rng, c))
        ys.append(c)
    return np.array(xs), np.array(ys)


def preprocess(s):
    """Igual que el firmware: quitar la media (con >> 4) y saturar a int8."""
    mean = int(np.sum(s)) >> 4
    return np.clip(s - mean, -128, 127).astype(np.int64)


# ----------------------------------------------------------------------------
# Entrenamiento en punto flotante (numpy, sin frameworks)
# ----------------------------------------------------------------------------
def train(xtr, ytr, rng, epochs=400, lr=0.01):
    w1 = rng.normal(0, 1 / math.sqrt(N_IN), (N_HID, N_IN))
    b1 = np.zeros(N_HID)
    w2 = rng.normal(0, 1 / math.sqrt(N_HID), (N_OUT, N_HID))
    b2 = np.zeros(N_OUT)
    params = [w1, b1, w2, b2]
    m = [np.zeros_like(p) for p in params]
    v = [np.zeros_like(p) for p in params]
    x = xtr / 64.0                                  # escala cómoda para entrenar
    y1h = np.eye(N_OUT)[ytr]
    for ep in range(1, epochs + 1):
        a1 = x @ w1.T + b1
        h = np.maximum(a1, 0)
        z = h @ w2.T + b2
        z -= z.max(axis=1, keepdims=True)
        p = np.exp(z) / np.exp(z).sum(axis=1, keepdims=True)
        dz = (p - y1h) / len(x)
        gw2 = dz.T @ h
        gb2 = dz.sum(0)
        dh = dz @ w2
        da1 = dh * (a1 > 0)
        gw1 = da1.T @ x
        gb1 = da1.sum(0)
        for i, g in enumerate([gw1, gb1, gw2, gb2]):     # Adam
            m[i] = 0.9 * m[i] + 0.1 * g
            v[i] = 0.999 * v[i] + 0.001 * g * g
            params[i] -= lr * (m[i] / (1 - 0.9 ** ep)) / (np.sqrt(v[i] / (1 - 0.999 ** ep)) + 1e-8)
    w1, b1, w2, b2 = params
    return w1 / 64.0, b1, w2, b2                    # deshacer la escala de x


def float_predict(xs, w1, b1, w2, b2):
    h = np.maximum(xs @ w1.T + b1, 0)
    return np.argmax(h @ w2.T + b2, axis=1), h


# ----------------------------------------------------------------------------
# Cuantización a int8 e inferencia entera (la referencia del chip)
# ----------------------------------------------------------------------------
def quantize(w1, b1, w2, b2, xcal):
    s_w1 = np.abs(w1).max() / 127.0
    w1q = np.clip(np.round(w1 / s_w1), -127, 127).astype(np.int64)
    b1q = np.round(b1 / s_w1).astype(np.int64)                 # escala de x = 1
    _, hcal = float_predict(xcal, w1, b1, w2, b2)
    s_h = np.percentile(hcal, 99.9) / 127.0                     # calibración
    ratio = s_w1 / s_h                                          # acc1 -> h
    sh1 = int(math.floor(math.log2(255.0 / ratio)))
    m1 = int(round(ratio * (1 << sh1)))
    assert 1 <= m1 <= 255, m1
    s_w2 = np.abs(w2).max() / 127.0
    w2q = np.clip(np.round(w2 / s_w2), -127, 127).astype(np.int64)
    b2q = np.round(b2 / (s_w2 * s_h)).astype(np.int64)
    return dict(w1=w1q, b1=b1q, w2=w2q, b2=b2q, m1=m1, sh1=sh1)


def int_infer(q, s):
    """Inferencia ENTERA, bit a bit igual que sw/tinyml.s."""
    x = preprocess(s)
    acc1 = q["b1"] + q["w1"] @ x
    h = np.clip((acc1 * q["m1"]) >> q["sh1"], 0, 127)
    z = q["b2"] + q["w2"] @ h
    cls = int(np.argmax(z))                       # empate: el primero (igual que el chip)
    return cls, [int(v) for v in z]


# ----------------------------------------------------------------------------
# Exportación
# ----------------------------------------------------------------------------
def export_asm(q, vectors, path):
    lines = [
        "# =============================================================================",
        "# tinyml_model.s — GENERADO por ml/train_tinyml.py (no editar a mano)",
        "# Red 16 -> 16 (ReLU) -> 3, pesos int8. Cada neurona es un registro de 20",
        "# bytes: 16 pesos (4 palabras, para dot4) + sesgo int32. Así los pesos se",
        "# leen en orden y el búfer de datos de 1 línea los entrega en ráfagas.",
        "# =============================================================================",
        "        .equ M1,  %d" % q["m1"],
        "        .equ SH1, %d" % q["sh1"],
        "        .equ N_VEC, %d" % len(vectors),
        "",
        "        .align 4",
        "layer1:",
    ]
    for j in range(N_HID):
        lines.append("        .byte " + ", ".join(str(int(v)) for v in q["w1"][j]))
        lines.append("        .word %d" % int(q["b1"][j]))
    lines.append("layer1_end:")
    lines.append("layer2:")
    for k in range(N_OUT):
        lines.append("        .byte " + ", ".join(str(int(v)) for v in q["w2"][k]))
        lines.append("        .word %d" % int(q["b2"][k]))
    lines.append("layer2_end:")
    lines.append("")
    lines.append("        .align 2")
    lines.append("vectors:                               # ventanas de prueba: 16 muestras int16")
    for s, cls in vectors:
        lines.append("        .half " + ", ".join(str(int(v)) for v in s) + "   # %s" % CLASSES[cls])
    open(path, "w").write("\n".join(lines) + "\n")


def main():
    rng = np.random.default_rng(2026)
    xtr_raw, ytr = dataset(rng, 3000)
    xte_raw, yte = dataset(rng, 900)
    xtr = np.array([preprocess(s) for s in xtr_raw], dtype=float)
    xte = np.array([preprocess(s) for s in xte_raw], dtype=float)

    w1, b1, w2, b2 = train(xtr, ytr, rng, epochs=1500)
    acc_f = float(np.mean(float_predict(xte, w1, b1, w2, b2)[0] == yte))
    q = quantize(w1, b1, w2, b2, xtr)
    pred_q = [int_infer(q, s)[0] for s in xte_raw]
    acc_q = float(np.mean(np.array(pred_q) == yte))

    # 6 ventanas de prueba (2 por clase) que se ejecutarán en el chip. Se
    # incluye a propósito una que el modelo int8 CLASIFICA MAL (si existe): el
    # chip debe equivocarse igual que la referencia, bit a bit.
    vectors = []
    for c in range(3):
        idx = [i for i in range(len(yte)) if yte[i] == c][:2]
        vectors += [(xte_raw[i], c) for i in idx]
    chosen = [i for c in range(3) for i in [j for j in range(len(yte)) if yte[j] == c][:2]]
    wrong = [i for i in range(len(yte)) if pred_q[i] != yte[i] and i not in chosen]
    if wrong and all(pred_q[i] == yte[i] for i in chosen):
        vectors[-1] = (xte_raw[wrong[0]], int(yte[wrong[0]]))
    ref = []
    for s, c in vectors:
        cls, z = int_infer(q, s)
        ref.append(dict(esperado=c, clase=cls, logits=z))

    export_asm(q, vectors, os.path.join(ROOT, "sw", "tinyml_model.s"))
    conf = np.zeros((3, 3), dtype=int)
    for t, p in zip(yte, pred_q):
        conf[t][p] += 1
    info = dict(clases=CLASSES, precision_float=acc_f, precision_int8=acc_q,
                parametros=int(w1.size + b1.size + w2.size + b2.size),
                bytes_modelo=N_HID * 20 + N_OUT * 20, m1=q["m1"], sh1=q["sh1"],
                matriz_confusion_int8=conf.tolist(), vectores=ref)
    json.dump(info, open(os.path.join(HERE, "tinyml_ref.json"), "w"), indent=1)

    print("Precisión en %d ventanas de prueba: float %.1f%%  int8 %.1f%%"
          % (len(yte), 100 * acc_f, 100 * acc_q))
    print("Matriz de confusión int8 (filas = real, columnas = predicho):")
    for c in range(3):
        print("  %-10s %s" % (CLASSES[c], conf[c].tolist()))
    print("Modelo: %d parámetros, %d bytes en flash, M1=%d SH1=%d"
          % (info["parametros"], info["bytes_modelo"], q["m1"], q["sh1"]))
    for r in ref:
        print("  vector esperado=%-10s chip debe dar clase=%-10s logits=%s"
              % (CLASSES[r["esperado"]], CLASSES[r["clase"]], r["logits"]))


if __name__ == "__main__":
    main()
