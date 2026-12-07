# Subir mini-rv32e v5 a GitHub para Tiny Tapeout

Lo que se hace en la web va marcado **(web)** y lo que se hace en la Terminal, **(Terminal)**. Copia los comandos de a uno. Si alguno muestra un error, detente.

## Parte A: Llave SSH (solo la primera vez)

GitHub no acepta usuario y contraseña para git: usa una llave SSH.

1. **(Terminal)** Revisa si ya tienes una:
   ```bash
   ls ~/.ssh/id_ed25519.pub
   ```
   Si muestra el archivo, salta al paso 4.

2. **(Terminal)** Crea la llave (con el correo de tu cuenta de GitHub). Presiona Enter en todas las preguntas:
   ```bash
   ssh-keygen -t ed25519 -C "tu_correo@ejemplo.com"
   ```

3. **(Terminal)** Guárdala en el llavero de macOS:
   ```bash
   eval "$(ssh-agent -s)"
   ssh-add --apple-use-keychain ~/.ssh/id_ed25519
   printf 'Host github.com\n  AddKeysToAgent yes\n  UseKeychain yes\n  IdentityFile ~/.ssh/id_ed25519\n' >> ~/.ssh/config
   ```

4. **(Terminal)** Copia la parte pública al portapapeles:
   ```bash
   pbcopy < ~/.ssh/id_ed25519.pub
   ```

5. **(web)** Tu foto (arriba a la derecha) → **Settings** → **SSH and GPG keys** → **New SSH key**:
   - **Title:** `MacBook Pro M4`
   - **Key:** pega con ⌘V

   Presiona **Add SSH key**.

6. **(Terminal)** Prueba la conexión. Si pregunta, escribe `yes`:
   ```bash
   ssh -T git@github.com
   ```
   Debe decir `Hi TU_USUARIO! You've successfully authenticated`.

## Parte B: Preparar el proyecto

7. **(Terminal)** Descomprime el zip en `Documents/proyectos`, reemplazando la carpeta anterior:
   ```bash
   cd ~/Documents/proyectos
   rm -rf mini-rv32e
   unzip ~/Downloads/mini-rv32e.zip
   cd mini-rv32e
   ```

8. **(Terminal)** Pon tu nombre al chip. Tiny Tapeout exige un nombre de módulo único:
   ```bash
   ./preparar_github.sh TU_USUARIO "Tu Nombre"
   ```
   Debe terminar con `make fast: 11 de 11 PASS` y `Listo`.

## Parte C: Crear el repositorio y subir

9. **(web)** Abre https://github.com/TinyTapeout/ttsky-verilog-template
   - **Use this template** → **Create a new repository**
   - **Repository name:** `minirv32e-tt`
   - **Public** (obligatorio)
   - **Create repository**

10. **(web)** En tu repositorio nuevo: **Settings** → **Pages** → **Source:** elige **GitHub Actions**.

11. **(Terminal)** Clona, copia tu proyecto encima de la plantilla y sube:
    ```bash
    cd ~/Documents/proyectos
    git clone git@github.com:TU_USUARIO/minirv32e-tt.git
    cd minirv32e-tt
    rsync -a --exclude .git ../mini-rv32e/ ./
    git add -A
    git commit -m "mini-rv32e v5"
    git push
    ```

## Parte D: Ver el resultado (30 a 60 minutos)

12. **(web)** Pestaña **Actions** del repositorio:
    - **gds** en verde ✓ = **el chip cabe en 8×2 tiles**. Entra y baja al resumen: ocupación, tiempos y enlace para ver el chip en 3D.
    - **test** en verde = las pruebas pasan también en GitHub.
    - **docs** en verde = la documentación está bien.

    Si algo queda en rojo ✗, entra, copia el error y pégalo en el chat.

> **Nota:** al 7 de diciembre de 2026 no hay ningún shuttle de SKY130 abierto. Los últimos cerraron el 30 de noviembre, y los de GF180 cierran hoy. Esta subida sirve para **comprobar que el chip cabe** y tener todo listo para el próximo shuttle de SKY130.
