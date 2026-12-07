#!/bin/bash
# =============================================================================
# preparar_github.sh — Deja el proyecto listo para Tiny Tapeout
#
#   ./preparar_github.sh <usuario_github> "<Tu Nombre>"
#
# Tiny Tapeout exige que el módulo top se llame tt_um_<algo_único>. Este script
# cambia tt_um_minirv32e_v5 por tt_um_<usuario>_minirv32e_v5 en todos los
# archivos que lo usan, y pone tu nombre como autor en info.yaml.
# =============================================================================
set -e
if [ -z "$1" ] || [ -z "$2" ]; then
    echo "uso: ./preparar_github.sh <usuario_github> \"<Tu Nombre>\""
    exit 1
fi
cd "$(dirname "$0")"

# En Verilog un nombre no puede tener '-': se cambia por '_' (y todo en minúsculas)
USUARIO=$(echo "$1" | tr 'A-Z-' 'a-z_')
NUEVO="tt_um_${USUARIO}_minirv32e_v5"
# Reemplaza el nombre que tenga ahora (el original o uno anterior de este script),
# así se puede volver a ejecutar para corregir el usuario.
PATRON='tt_um_[a-z0-9_]*minirv32e_v5'
for f in info.yaml src/project.v test/tb.v test/tb_fast.v Makefile micropython/minirv_run.py README.md; do
    sed -i '' -E "s/$PATRON/$NUEVO/g" "$f"
done
if ! grep -q "module $NUEVO" src/project.v || ! grep -q "\"$NUEVO\"" info.yaml; then
    echo "ERROR: no se pudo renombrar el módulo. Vuelve a descomprimir el zip."
    exit 1
fi
echo "Módulo top: $NUEVO"
sed -i '' "s/^  author: .*/  author:       \"$2\"/" info.yaml
echo "Autor: $2"
echo
echo "Comprobando que todo siga funcionando..."
make lint
make fast 2>&1 | grep -c "PASS" | xargs -I{} echo "make fast: {} de 11 PASS"
make clean >/dev/null
echo
echo "Listo. La carpeta quedó limpia para subirla a GitHub."
