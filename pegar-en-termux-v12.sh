cat > "$HOME/install-distro-desktop.sh" <<'INSTALL'
#!/data/data/com.termux/files/usr/bin/bash
# Instalador universal v12.7 (basado en la v11 que si funcionaba)
# v12.7: SE ELIMINA TODO LO DE Pop!_OS / GNOME (modos 4/5/6 y cambios de sesion).
#        Solo KDE Plasma. Se borran marcadores y paquetes de sesion GNOME/Pop
#        que hubiera dejado el intento anterior, para que no arranque otra sesion.
# v12.4: CAUSA REAL de "error starting process kwin_x11" + timeout de 120000ms:
#        kwin-x11 solo es Recommends de kde-plasma-desktop y se instala con
#        --no-install-recommends, así que NO estaba instalado. Se añade explicitamente.
#        Además se repara dpkg (dpkg --configure -a / apt-get -f install) antes de instalar.
# v12.3: el error "Backend not specified ... dummy, xrender, egl, glx" NO era de KWin:
#        sale de picom (sanitize_options). Se desactiva picom/compton y se matan al arrancar.
#        Se bloquean los diálogos de contraseña (KDE Wallet, bloqueo de pantalla, agente polkit).
#        Los nice negativos NO se aplican en proot (sin CAP_SYS_NICE): evita "Permission denied".
# v12.2: límite de RAM con margen virtual x4 (evita std::bad_alloc en Plasma 6),
#        nice/taskset probados COMO EL USUARIO REAL y menús con presets + modo manual libre.
# v12.1: deteccion del gestor por huellas del sistema (/etc/debian_version + dpkg,
#        /etc/pacman.conf, /etc/apk, /etc/zypp, rpm), NO solo por "command -v":
#        Debian trae un paquete llamado pacman y antes se elegia mal.
# Cambios v12:
#   1) HORA: zona horaria tomada de Android + intento de date -s + desfase con libfaketime
#      (en proot NO se puede cambiar el reloj del kernel sin root; faketime corrige solo el escritorio).
#   2) WI-FI: Android gestiona wlan0. Se copia el DNS de Termux, NO se lanza NetworkManager
#      sobre el Wi-Fi y se crea el perfil "Android-WiFi" con el SSID real (termux-api)
#      para que plasma-nm muestre la conexion en vez de "sin redes".
#   3) BUS: un unico bus del sistema; se reutiliza si ya esta vivo (evita peleas con D-Bus).
#   4) DRIVERS: todos los controladores Mesa/firmware disponibles por distro + menu de arranque
#      para elegir que driver iniciar (llvmpipe, softpipe, zink, virgl, freedreno, panfrost,
#      lima, radeonsi, iris, auto).
#   5) LIMITES: menu de nucleos CPU, RAM, nice e hilos GPU (LP_NUM_THREADS), persistente
#      en ~/.config/startdesktop.conf. Sin logs en /tmp.
set -u

STEP=0; T0=$(date +%s)
now() { date '+%H:%M:%S'; }
age() { local s=$(( $(date +%s) - T0 )); printf '%02d:%02d:%02d' $((s/3600)) $((s%3600/60)) $((s%60)); }
say()  { STEP=$((STEP+1)); printf '\n\033[1;36m==> [%02d] [%s] (+%s) %s\033[0m\n' "$STEP" "$(now)" "$(age)" "$*"; }
note() { printf '    \033[0;36m[i] [%s] %s\033[0m\n' "$(now)" "$*"; }
ok()   { printf '    \033[0;32m[OK] [%s] %s\033[0m\n' "$(now)" "$*"; }
warn() { printf '    \033[0;33m[!] [%s] %s\033[0m\n' "$(now)" "$*"; }
fail() { printf '\n\033[1;31m[!] [%s] %s\033[0m\n' "$(now)" "$*"; exit 1; }
bar() { # actual total etiqueta [1=salto de linea]
  local cur="$1" tot="$2" label="${3:-}" w=24 p=0 f=0
  [ "${tot:-0}" -gt 0 ] 2>/dev/null && p=$(( cur * 100 / tot ))
  [ "$p" -gt 100 ] && p=100
  f=$(( p * w / 100 ))
  printf '\r[%s] %3d%% [' "$(now)" "$p"
  printf '%*s' "$f" '' | tr ' ' '#'
  printf '%*s' "$((w-f))" '' | tr ' ' '.'
  printf '] %-*.*s' "$w" "$w" "$label"
  [ "${4:-0}" = 1 ] && printf '\n' || true
}

C="$PREFIX/var/lib/proot-distro/containers"
CFG="$HOME/.config/startdesktop.conf"
mkdir -p "$HOME/.config"

# ---------- Helpers de Android (hora / DNS) ----------
android_tz() {
  local tz=""
  if command -v getprop >/dev/null 2>&1; then
    tz=$(getprop persist.sys.timezone 2>/dev/null || true)
  elif [ -x /system/bin/getprop ]; then
    tz=$(/system/bin/getprop persist.sys.timezone 2>/dev/null || true)
  fi
  [ -z "$tz" ] && [ -f "$PREFIX/etc/timezone" ] && tz=$(cat "$PREFIX/etc/timezone" 2>/dev/null || true)
  [ -z "$tz" ] && tz=$(readlink "$PREFIX/etc/localtime" 2>/dev/null | sed -n 's#.*/zoneinfo/##p')
  [ -z "$tz" ] && tz="UTC"
  printf '%s' "$tz"
}

android_dns() {
  local d="" g=""
  [ -f "$PREFIX/etc/resolv.conf" ] && d=$(awk '/^nameserver[[:space:]]/{printf "%s ",$2}' "$PREFIX/etc/resolv.conf" 2>/dev/null)
  if [ -z "$d" ]; then
    g=$(command -v getprop 2>/dev/null || true)
    [ -z "$g" ] && [ -x /system/bin/getprop ] && g=/system/bin/getprop
    [ -n "$g" ] && d="$($g net.dns1 2>/dev/null) $($g net.dns2 2>/dev/null)"
  fi
  d=$(printf '%s\n' $d 2>/dev/null | grep -Ev '^(0\.0\.0\.0|)$' | tr '\n' ' ' | sed 's/ *$//')
  [ -z "$d" ] && d="8.8.8.8 1.1.1.1"
  printf '%s' "$d"
}

http_epoch() {
  local e=""
  e=$(curl -fsS --max-time 6 https://worldtimeapi.org/api/ip 2>/dev/null \
      | sed -n 's/.*"unixtime"[[:space:]]*:[[:space:]]*\([0-9][0-9]*\).*/\1/p' | head -1)
  case "$e" in ''|*[!0-9]*) e=0 ;; esac
  printf '%s' "$e"
}

TZ_ANDROID="$(android_tz)"

echo ">> Monitor en pantalla: barras con hora + progreso real del gestor (sin archivos de log)."
echo ">> Zona horaria detectada en Android: $TZ_ANDROID"

# ---------- 0) Base en Termux ----------
say "Base minima en Termux"
bar 1 2 "Actualizando indices de pkg" 1
pkg update -y || warn "pkg update con avisos"
bar 2 2 "Indices de pkg listos" 1
bar 1 2 "Instalando proot-distro, pulseaudio, termux-x11, termux-api, curl" 1
pkg install -y proot-distro pulseaudio termux-x11 termux-api curl || warn "pkg install con avisos"
bar 2 2 "Base Termux instalada" 1

# ---------- 1) Elegir distro ----------
say "Seleccion de distribucion"
echo
echo "  1) archlinux   (menci/archlinuxarm, recomendado en ARM)"
echo "  2) debian"
echo "  3) ubuntu"
echo "  4) fedora"
echo "  5) alpine"
echo "  6) void"
echo "  7) opensuse"
echo "  8) kali"
echo "  9) linuxmint"
echo " 10) parrot"
echo " 11) devuan"
echo "  M) escribir otro nombre (manual, texto libre)"
echo
read -rp "Elige distro [1]: " op
op=${op:-1}
case "$op" in
  1) NAME=archlinux ;;
  2) NAME=debian ;;
  3) NAME=ubuntu ;;
  4) NAME=fedora ;;
  5) NAME=alpine ;;
  6) NAME=void ;;
  7) NAME=opensuse ;;
  8) NAME=kali ;;
  9) NAME=linuxmint ;;
 10) NAME=parrot ;;
 11) NAME=devuan ;;
  M|m|*) read -rp "Nombre exacto para proot-distro (libre): " NAME ;;
esac
[[ -n "$NAME" ]] || fail "Nombre vacio."
echo ">> Distro elegida: $NAME"

echo
echo "Modo de operacion:"
echo "  1) INSTALAR desde cero (directo: sin purga, sin reset, sin backup)"
echo "  2) REINSTALAR guardando TODOS los paquetes (rootfs nuevo, Plasma nativo, SIN datos ni config)"
echo "  3) ACTUALIZAR paquetes y apps (sin purga, sin borrar, conserva datos y config)"
echo "  M) modo manual (libre: escribe 1/2/3 o install/reinstall/update)"
read -rp "Elige modo [1]: " mo
mo=${mo:-1}
case "${mo,,}" in
  2|reinstall|reinstalar) FULL=2 ;;
  3|update|actualizar)    FULL=3 ;;
  *)                      FULL=1 ;;
esac
case "$FULL" in
  1) note ">> Modo elegido: 1 = INSTALAR" ;;
  2) note ">> Modo elegido: 2 = REINSTALAR" ;;
  3) note ">> Modo elegido: 3 = ACTUALIZAR" ;;
esac
ALL=0
if [ "$FULL" = 2 ]; then
  echo
  echo ">> Reinstalacion pedida para: $NAME"
  read -rp "¿Reinstalar TODAS las distros instaladas? [s/N]: " all
  all=${all:-n}
  case "${all,,}" in s|si|y|yes|t|todas|todo) ALL=1 ;; *) ALL=0 ;; esac
  note ">> Se reinstalara: $([ "$ALL" = 1 ] && echo "TODAS las distros instaladas" || echo "SOLO '$NAME'")"
fi

note "Plan: distro=$NAME | modo=$FULL | todas=${ALL:-0} | TZ=$TZ_ANDROID"

BKBASE="$HOME/proot-backups"

# Guarda la lista COMPLETA de paquetes de una distro en Termux.
backup_manifest() {
  local n="$1"; mkdir -p "$BKBASE/$n"
  bar 1 2 "Leyendo TODOS los paquetes de '$n'" 1
  proot-distro login "$n" -- /bin/sh -s > "$BKBASE/$n/packages.txt" 2>/dev/null <<'MANIFEST'
# Debian tiene un paquete /usr/bin/pacman: hay que detectar por huellas del sistema.
PM=""
if [ -f /etc/debian_version ] && [ -f /var/lib/dpkg/status ] && command -v apt-get >/dev/null 2>&1; then
  PM=apt-get
elif [ -f /etc/pacman.conf ] && command -v pacman >/dev/null 2>&1; then
  PM=pacman
elif [ -d /etc/dnf ] || [ -d /etc/yum.repos.d ] || [ -d /var/lib/rpm ]; then
  command -v dnf >/dev/null 2>&1 && PM=dnf
elif [ -d /etc/apk ] && command -v apk >/dev/null 2>&1; then
  PM=apk
elif [ -d /etc/zypp ] && command -v zypper >/dev/null 2>&1; then
  PM=zypper
elif [ -d /var/db/xbps ] && command -v xbps-install >/dev/null 2>&1; then
  PM=xbps-install
fi
if [ -z "$PM" ]; then
  for c in apt-get pacman dnf apk zypper xbps-install; do
    command -v "$c" >/dev/null 2>&1 && { PM="$c"; break; }
  done
fi
case "$PM" in
  apt-get)      dpkg --get-selections 2>/dev/null | awk '$2=="install"{print $1}' ;;
  pacman)       pacman -Qqe 2>/dev/null ;;
  dnf|zypper)   rpm -qa --qf '%{NAME}\n' 2>/dev/null ;;
  apk)          apk info -q 2>/dev/null ;;
  xbps-install) xbps-query -m 2>/dev/null ;;
esac
MANIFEST
  bar 2 2 "packages.txt: $(wc -l < "$BKBASE/$n/packages.txt" 2>/dev/null) paquetes guardados" 1
}

# No se guardan datos de usuario: la reinstalacion es sin conservar datos ni configuracion.

wipe_container() {
  local n="$1"
  bar 1 3 "Borrando rootfs de '$n' con proot-distro" 1
  proot-distro remove "$n" --force >/dev/null 2>&1 \
    || printf 'y\n' | proot-distro remove "$n" >/dev/null 2>&1 \
    || true
  bar 2 3 "Limpiando restos de '$n'" 1
  [ -d "$C/$n" ] && rm -rf "$C/$n" 2>/dev/null || true
  bar 3 3 "Rootfs de '$n' eliminada" 1
}

apps_for() {
case "$1" in
  archlinux)
    GRP=wheel
    APPS="
      sudo dbus dbus-x11 xdg-utils xdg-user-dirs xdg-desktop-portal xdg-desktop-portal-kde
      plasma-desktop plasma-workspace kwin systemsettings kglobalacceld
      plasma-pa plasma-nm plasma-discover breeze kde-gtk-config kwin-addons
      dolphin konsole kde-cli-tools kio-extras kio-admin ffmpegthumbs kdegraphics-thumbnailers
      ark gwenview okular kate kcalc kontact
      flatpak packagekit-qt6 polkit polkit-kde-agent
      pulseaudio pulseaudio-alsa pavucontrol pipewire libcanberra
      phonon-qt6-gstreamer qt6-multimedia gst-plugin-pulseaudio
      gstreamer gst-plugins-base gst-plugins-good gst-plugins-bad gst-libav
      networkmanager wpa_supplicant modemmanager
      mesa libglvnd libva-mesa-driver mesa-vulkan-drivers vulkan-tools linux-firmware
      iproute2 net-tools curl wget ca-certificates libfaketime
      firefox thunderbird libreoffice-fresh vlc mpv ffmpeg gimp inkscape krita
    " ;;
  debian|ubuntu|kali|linuxmint|parrot)
    GRP=sudo
    APPS="
      sudo dbus dbus-x11 xdg-utils xdg-user-dirs xdg-desktop-portal xdg-desktop-portal-kde
      kde-plasma-desktop kwin-x11 plasma-discover systemsettings kglobalacceld
      plasma-nm plasma-workspace-data plasma-desktop-data network-manager wpasupplicant modemmanager
      dolphin konsole kde-cli-tools kdegraphics-thumbnailers ffmpegthumbs
      ark gwenview okular kate kcalc kontact
      flatpak packagekit polkitd polkit-kde-agent-1
      pulseaudio pavucontrol pipewire
      libcanberra-pulse libcanberra-gtk3-module phonon4qt6 phonon4qt6-backend-vlc
      libqt6multimedia6 qml6-module-qtmultimedia gstreamer1.0-pulseaudio
      gstreamer1.0-plugins-base gstreamer1.0-plugins-good gstreamer1.0-plugins-bad gstreamer1.0-libav
      firefox-esr thunderbird libreoffice libreoffice-writer libreoffice-calc libreoffice-impress
      vlc mpv ffmpeg gimp inkscape krita
      kwin-addons qml-module-org-kde-qqc2desktopstyle libkf6qqc2desktopstyle-data plasma-widgets-addons qml6-module-org-kde-kirigami libkirigamiplatform6
      mesa-vulkan-drivers libgl1-mesa-dri libglx-mesa0 libegl-mesa0 libgles2 libgbm1
      libvulkan1 vulkan-tools mesa-va-drivers mesa-utils firmware-linux-free
      iproute2 net-tools curl wget ca-certificates faketime
    " ;;
  fedora)
    GRP=wheel
    APPS="
      sudo dbus dbus-x11 xdg-utils xdg-user-dirs xdg-desktop-portal xdg-desktop-portal-kde
      @kde-desktop kwin plasma-discover systemsettings kglobalacceld
      NetworkManager wpa_supplicant modemmanager kwin-addons
      dolphin konsole kde-cli-tools kdegraphics-thumbnailers ffmpegthumbs
      ark gwenview okular kate kcalc kontact
      flatpak packagekit polkit polkit-kde-agent
      pulseaudio pavucontrol pipewire libcanberra phonon-qt6-gstreamer qt6-qtmultimedia
      gstreamer1-plugins-base gstreamer1-plugins-good gstreamer1-plugins-bad-free gstreamer1-libav
      firefox thunderbird libreoffice libreoffice-writer libreoffice-calc libreoffice-impress
      vlc mpv ffmpeg gimp inkscape krita
      qqc2-desktop-style
      mesa-dri-drivers mesa-libGL mesa-libEGL mesa-libGLES mesa-libgbm
      mesa-vulkan-drivers vulkan vulkan-tools libva-mesa-driver linux-firmware
      iproute2 net-tools curl wget ca-certificates libfaketime
    " ;;
  alpine)
    GRP=wheel
    APPS="
      sudo dbus dbus-x11 xdg-utils xdg-user-dirs xdg-desktop-portal xdg-desktop-portal-kde
      plasma kwin systemsettings kglobalacceld
      network-manager wpa-supplicant modemmanager kwin-addons
      dolphin konsole ark gwenview okular kate kcalc kontact
      flatpak polkit polkit-kde-agent
      pulseaudio pavucontrol pipewire libcanberra phonon-qt6-gstreamer qt6-qtmultimedia
      gst-plugins-base gst-plugins-good gst-plugins-bad gst-libav
      firefox thunderbird libreoffice vlc mpv ffmpeg gimp inkscape krita
      mesa-dri-gallium mesa-gbm mesa-egl mesa-gles mesa-vulkan-broadcom mesa-vulkan-virtio
      vulkan-tools linux-firmware-other
      iproute2 net-tools curl wget ca-certificates faketime
    " ;;
  opensuse)
    GRP=wheel
    APPS="
      sudo dbus dbus-x11 xdg-utils xdg-user-dirs xdg-desktop-portal xdg-desktop-portal-kde
      plasma-desktop kwin systemsettings kglobalacceld plasma-nm
      NetworkManager wpa_supplicant modemmanager kwin-addons
      dolphin konsole ark gwenview okular kate kcalc kontact
      plasma-discover flatpak packagekit polkit polkit-kde-agent
      pulseaudio pavucontrol pipewire libcanberra phonon-qt6-gstreamer qt6-qtmultimedia
      gstreamer-plugins-base gstreamer-plugins-good gstreamer-plugins-bad gstreamer-plugins-libav
      firefox thunderbird libreoffice vlc mpv ffmpeg gimp inkscape krita
      Mesa-dri-plugins qqc2-desktop-style Mesa-libGL1 Mesa-libEGL1 Mesa-libGLESv2-2 Mesa-gbm1
      libvulkan1 vulkan-tools linux-firmware
      iproute2 net-tools curl wget ca-certificates libfaketime
    " ;;
  void)
    GRP=wheel
    APPS="
      sudo dbus dbus-x11 xdg-utils xdg-user-dirs xdg-desktop-portal xdg-desktop-portal-kde
      kde5 systemsettings kglobalacceld
      NetworkManager wpa_supplicant modemmanager kwin-addons
      dolphin konsole ark gwenview okular kate kcalc kontact
      discover flatpak polkit polkit-kde-agent
      pulseaudio pavucontrol pipewire libcanberra phonon-qt6-gstreamer qt6-qtmultimedia
      gst-plugins-base gst-plugins-good gst-plugins-bad gst-libav
      firefox thunderbird libreoffice vlc mpv ffmpeg gimp inkscape krita
      mesa-dri-driver-llvmpipe mesa-dri-driver-swrast mesa-dri-driver-freedreno
      mesa-dri-driver-panfrost mesa-dri-driver-lima mesa-dri-driver-radeonsi mesa-dri-driver-iris
      vulkan-loader linux-firmware
      iproute2 net-tools curl wget ca-certificates faketime
    " ;;
  *)
    GRP=wheel
    APPS="sudo dbus dbus-x11 xdg-utils xdg-user-dirs xdg-desktop-portal xdg-desktop-portal-kde flatpak pulseaudio pavucontrol pipewire networkmanager mesa libglvnd iproute2 net-tools curl wget ca-certificates" ;;
esac
}


build_one() {
  local NAME="$1" FULL="$2" FROM_BACKUP="${3:-0}" RST="${4:-1}" IDX="${5:-1}" TOT="${6:-1}"
# ---------- 2) Contenedor ----------
note ">>> TRABAJANDO EN: '$NAME' (modo $FULL) <<<"
say "Contenedor '$NAME' [$IDX/$TOT]: preparando rootfs"
bar 1 6 "Preparando rootfs de '$NAME' [$IDX/$TOT]" 1
if [[ -e "$C/$NAME/rootfs/bin/sh" ]]; then
  echo "Contenedor existente y valido: se reutiliza."
else
  proot-distro list -q 2>/dev/null | grep -qx "$NAME" && proot-distro remove "$NAME"
  lok=0
  for i in 1 2 3; do
    if [[ "$NAME" == "archlinux" ]]; then
      echo "Descargando menci/archlinuxarm (intento $i/3)..."
      proot-distro install menci/archlinuxarm --name archlinux && { lok=1; break; }
    else
      echo "Descargando $NAME (intento $i/3)..."
      proot-distro install "$NAME" && { lok=1; break; }
    fi
    echo "Reintentando en 5s..."
    sleep 5
  done
  [[ "$lok" == 1 ]] || fail "No se pudo instalar '$NAME'. Revisa nombre/conexion."
fi
[[ -e "$C/$NAME/rootfs/bin/sh" ]] || fail "rootfs de '$NAME' no valido."
bar 2 6 "Rootfs de '$NAME' lista" 1

# En reinstalacion: devolver solo el manifiesto (sin datos ni configuracion).
if [ "${FROM_BACKUP:-0}" = 1 ]; then
  note "Devolviendo el manifiesto al rootfs nuevo..."
  mkdir -p "$C/$NAME/rootfs/root"
  cp "$BKBASE/$NAME/packages.txt" "$C/$NAME/rootfs/root/installed-packages.txt" 2>/dev/null || true
  bar 3 6 "Manifiesto devuelto al rootfs (sin datos de usuario)" 1
else
  bar 3 6 "Sin manifiesto previo: instalacion limpia" 1
fi

# ---------- 3) Apps completas por distro ----------
# Nota: se instalan una por una; si un paquete no existe en esa distro, se omite y se sigue.
apps_for "$NAME"
bar 4 6 "Perfil cargado: $(printf '%s\n' $APPS | wc -w) paquetes base (+ drivers/firmware)" 1

# ---------- 4) Todo dentro del contenedor ----------
say "Instalando sistema completo en '$NAME'"
RESET=0
if [ "$FULL" = 2 ]; then
  RESET=1
  echo "   Reinstalacion: rootfs nuevo, config nativa, sin datos de usuario."
elif [ "$FULL" = 3 ]; then
  echo "   Actualizacion: se conservan datos y configuracion actuales."
else
  echo "   Instalacion directa desde cero: sin reset, sin purga, sin backup."
fi

bar 5 6 "Instalando y configurando dentro de '$NAME'" 1
proot-distro login "$NAME" -- /bin/sh -s "$NAME" "$GRP" "$APPS" "$RESET" "$FULL" "$TZ_ANDROID" <<'EOS'
NAME="$1"
GRP="$2"
APPS="$3"
RESET="${4:-0}"
FULL="${5:-0}"
TZ_ANDROID="${6:-}"
case "$FULL" in 2) RESET=1 ;; esac

now() { date '+%H:%M:%S'; }
bar() { # actual total etiqueta [1=salto de linea]
  local cur="$1" tot="$2" label="${3:-}" w=24 p=0 f=0
  [ "${tot:-0}" -gt 0 ] 2>/dev/null && p=$(( cur * 100 / tot ))
  [ "$p" -gt 100 ] && p=100
  f=$(( p * w / 100 ))
  printf '\r[%s] %3d%% [' "$(now)" "$p"
  printf '%*s' "$f" '' | tr ' ' '#'
  printf '%*s' "$((w-f))" '' | tr ' ' '.'
  printf '] %-*.*s' "$w" "$w" "$label"
  [ "${4:-0}" = 1 ] && printf '\n' || true
}

# --- Detectar gestor de paquetes ---
# Debian trae un paquete /usr/bin/pacman: detectar por huellas, no solo por binario.
PM=""
if [ -f /etc/debian_version ] && [ -f /var/lib/dpkg/status ] && command -v apt-get >/dev/null 2>&1; then
  PM=apt-get
elif [ -f /etc/pacman.conf ] && command -v pacman >/dev/null 2>&1; then
  PM=pacman
elif [ -d /etc/dnf ] || [ -d /etc/yum.repos.d ] || [ -d /var/lib/rpm ]; then
  command -v dnf >/dev/null 2>&1 && PM=dnf
elif [ -d /etc/apk ] && command -v apk >/dev/null 2>&1; then
  PM=apk
elif [ -d /etc/zypp ] && command -v zypper >/dev/null 2>&1; then
  PM=zypper
elif [ -d /var/db/xbps ] && command -v xbps-install >/dev/null 2>&1; then
  PM=xbps-install
fi
if [ -z "$PM" ]; then
  for c in apt-get pacman dnf apk zypper xbps-install; do
    command -v "$c" >/dev/null 2>&1 && { PM="$c"; break; }
  done
fi
echo "   Gestor detectado: $PM"
bar 1 5 "Fase 1/5 - actualizando indices del gestor" 1

# --- Actualizacion base ---
case "$PM" in
  pacman)
    # Doble seguridad: nunca tocar pacman.conf si no existe (Debian tiene un binario pacman).
    if [ -f /etc/pacman.conf ]; then
      sed -i "s/^DownloadUser[[:space:]]*=.*/#DownloadUser disabled/" /etc/pacman.conf
      grep -q "^DisableSandbox" /etc/pacman.conf || sed -i "/^\[options\]/a DisableSandbox" /etc/pacman.conf
      grep -q "^DisableDownloadTimeout" /etc/pacman.conf || sed -i "/^\[options\]/a DisableDownloadTimeout" /etc/pacman.conf
      sed -i "s/^ParallelDownloads[[:space:]]*=.*/ParallelDownloads = 2/" /etc/pacman.conf
      pacman-key --init >/dev/null 2>&1
      pacman-key --populate archlinuxarm >/dev/null 2>&1
    else
      echo "   (!) pacman sin /etc/pacman.conf: se omiten ajustes de pacman.conf"
    fi
    pacman -Syyu --noconfirm || echo "   (!) Fallo parcial en pacman -Syyu"
    ;;
  apt-get)
    # Reparar estados rotos de instalaciones anteriores (conflictos entre archivos)
    # antes de tocar nada: evita "trying to overwrite ... also in package ...".
    dpkg --configure -a >/dev/null 2>&1 || true
    apt-get -f install -y >/dev/null 2>&1 || true
    apt-get update -y ;;
  dnf)     dnf -y update ;;
  apk)     apk update ;;
  zypper)  zypper --non-interactive refresh ;;
  xbps-install) xbps-install -Suy ;;
esac

# --- HORA: zona horaria de Android (arregla el reloj del widget de Plasma) ---
mkdir -p /etc/profile.d
if [ -n "$TZ_ANDROID" ] && [ -e "/usr/share/zoneinfo/$TZ_ANDROID" ]; then
  ln -sf "/usr/share/zoneinfo/$TZ_ANDROID" /etc/localtime 2>/dev/null || true
  printf '%s\n' "$TZ_ANDROID" > /etc/timezone 2>/dev/null || true
  printf "export TZ='%s'\n" "$TZ_ANDROID" > /etc/profile.d/zz-timezone.sh
  chmod 644 /etc/profile.d/zz-timezone.sh 2>/dev/null || true
  echo "   [OK] Zona horaria sincronizada con Android: $TZ_ANDROID"
elif [ -n "$TZ_ANDROID" ]; then
  printf "export TZ='%s'\n" "$TZ_ANDROID" > /etc/profile.d/zz-timezone.sh
  echo "   [!]_zoneinfo no trae '$TZ_ANDROID'; se exporta TZ igualmente"
else
  echo "   [!] No se pudo leer la zona horaria de Android."
fi
mkdir -p /usr/local/bin
cat > /usr/local/bin/synctime <<'SYNC'
#!/bin/sh
# Diagnostico/ajuste de hora dentro de proot.
TARGET="${1:-}"
if [ -n "$TARGET" ]; then
  if date -s "@$TARGET" >/dev/null 2>&1 || su -c "date -s @$TARGET" >/dev/null 2>&1; then
    echo "[OK] Hora ajustada a epoch $TARGET"
    exit 0
  fi
  echo "[!] proot no permite cambiar el reloj del kernel (falta CAP_SYS_TIME)."
  echo "    Activa en Android: Ajustes > Gestion general > Fecha y hora > Hora automatica."
  echo "    El lanzador aplica ademas un desfase con libfaketime solo al escritorio."
  exit 1
fi
date '+%Y-%m-%d %H:%M:%S %Z (%z)'
SYNC
chmod +x /usr/local/bin/synctime 2>/dev/null || true

if [ "$FULL" = 3 ]; then
  echo "   Modo ACTUALIZACION: actualizando todos los paquetes instalados..."
  case "$PM" in
    apt-get)      DEBIAN_FRONTEND=noninteractive apt-get -y dist-upgrade || true ;;
    pacman)       pacman -Syu --noconfirm || true ;;
    dnf)          dnf -y upgrade || true ;;
    apk)          apk upgrade || true ;;
    zypper)       zypper --non-interactive update || true ;;
    xbps-install) xbps-install -Suy || true ;;
  esac
fi

bar 2 5 "Fase 2/5 - instalacion verificada de paquetes" 1

# --- Instalar y VERIFICAR de verdad (no confiar solo en el codigo de salida) ---
verified() {
  case "$PM" in
    apt-get)      dpkg -s "$1" 2>/dev/null | grep -q '^Status: install ok installed' ;;
    pacman)       pacman -Qi "$1" >/dev/null 2>&1 ;;
    dnf|zypper)   rpm -q "$1" >/dev/null 2>&1 ;;
    apk)          apk info -e "$1" >/dev/null 2>&1 ;;
    xbps-install) xbps-query -S "$1" >/dev/null 2>&1 ;;
    *)            return 1 ;;
  esac
}
inst() {
  p="$1"; i=1
  while [ "$i" -le 2 ]; do
    case "$PM" in
      apt-get)      DEBIAN_FRONTEND=noninteractive apt-get -o Dpkg::Progress=1 -o Dpkg::Progress-Fancy=1 install -y --no-install-recommends "$p" ;;
      pacman)       pacman -S --noconfirm --needed "$p" ;;
      dnf)          dnf -y install "$p" ;;
      apk)          apk add --no-cache "$p" ;;
      zypper)       zypper --non-interactive install "$p" ;;
      xbps-install) xbps-install -Sy "$p" ;;
    esac
    [ "$PM" = dnf ] && [ "${p#@}" != "$p" ] && return 0
    verified "$p" && return 0
    i=$((i+1))
  done
  return 1
}

bar 3 5 "Fase 3/5 - manifiesto, purga y reconstruccion" 1

# --- MODO 2: mostrar lista, purgar Plasma y reconstruir con esa misma lista ---
TOINSTALL="$APPS"
LIST=/root/installed-packages.txt
if [ "$FULL" = 2 ]; then
  echo
  echo "==================================================================="
  echo " PAQUETES INSTALADOS ANTES DE LA REINSTALACION: $(wc -l < "$LIST" 2>/dev/null)"
  echo "==================================================================="
  cat "$LIST" 2>/dev/null || true
  echo "=================== FIN DE LA LISTA ================================"
  echo

  echo "   Purgando Plasma/KDE completo..."
  case "$PM" in
    apt-get)
      PURGE=$(grep -E '^(plasma|kde|kwin|kf[0-9]|libkf[0-9]|qml6?-module-org-kde|kglobalacceld|kded|kio|kirigami|breeze|oxygen|qqc2|polkit-kde|xdg-desktop-portal-kde|packagekit|kbuildsycoca|baloo|akonadi|kontact|kmail|korganizer|konsole|dolphin|ark|gwenview|okular|kate|kcalc|kwrite|plasmashell)' "$LIST" 2>/dev/null | tr '\n' ' ')
      echo "   -> apt: $(printf '%s\n' $PURGE | wc -w) paquetes Plasma + perfil"
      DEBIAN_FRONTEND=noninteractive apt-get purge -y $PURGE $APPS || true
      apt-get autoremove --purge -y || true
      apt-get update -y || true
      ;;
    pacman)
      PURGE=$(grep -E '^(plasma|kde|kwin|kf[0-9]|libkf[0-9]|kirigami|breeze|oxygen|dolphin|konsole|ark|gwenview|okular|kate)' "$LIST" 2>/dev/null | tr '\n' ' ')
      echo "   -> pacman: $(printf '%s\n' $PURGE | wc -w) paquetes Plasma"
      pacman -Rsn --noconfirm $PURGE || true
      ;;
    dnf)     dnf remove -y $APPS || true ;;
    apk)     apk del $APPS || true ;;
    zypper)  zypper --non-interactive remove $APPS || true ;;
    xbps-install) xbps-remove -R $APPS || true ;;
  esac
  echo "   Purga terminada. Reconstruyendo desde la lista guardada..."
  TOINSTALL="$APPS $(tr '\n' ' ' < "$LIST" 2>/dev/null)"
  TOINSTALL=$(printf '%s\n' $TOINSTALL | sort -u | tr '\n' ' ')
fi

n_ok=0; n_bad=0
NP=$(printf '%s\n' $TOINSTALL | wc -w); ip=0
for p in $TOINSTALL; do
  ip=$((ip+1))
  bar "$ip" "$NP" "$(printf '%3d/%3d %-20.20s' "$ip" "$NP" "$p")"
  if inst "$p"; then
    n_ok=$((n_ok+1))
    bar "$ip" "$NP" "$(printf '%3d/%3d %-20.20s OK' "$ip" "$NP" "$p")"
  else
    n_bad=$((n_bad+1))
    bar "$ip" "$NP" "$(printf '%3d/%3d %-20.20s FALLO' "$ip" "$NP" "$p")" 1
    echo "   (!) Realmente ausente: $p  (revisa la salida del gestor justo arriba)"
  fi
done
printf '\n'
echo "   Verificado: $n_ok instalados | $n_bad ausentes de verdad"

bar 4 5 "Fase 4/5 - usuario, D-Bus, polkit y PipeWire" 1

# --- Usuario real del sistema ---
groupadd "$GRP" 2>/dev/null || true
if ! id user >/dev/null 2>&1; then
  if [ -x /bin/bash ]; then
    useradd -m -u 1000 -s /bin/bash user 2>/dev/null || useradd -m -s /bin/bash user
  else
    useradd -m -u 1000 -s /bin/sh user 2>/dev/null || useradd -m -s /bin/sh user
  fi
fi
usermod -aG "$GRP",audio,video,storage user 2>/dev/null || true
passwd -d user >/dev/null 2>&1 || true
passwd -d root >/dev/null 2>&1 || true
mkdir -p /etc/sudoers.d
echo "user ALL=(ALL:ALL) NOPASSWD: ALL" > /etc/sudoers.d/user
chmod 440 /etc/sudoers.d/user

# --- Reset de configuracion heredada (de otro instalador / otra distro) ---
if [ "$RESET" = 1 ]; then
  BK="/home/user/.proot-reset-$(date +%Y%m%d%H%M%S)"
  mkdir -p "$BK"
  for d in .config .cache .local/share; do
    if [ -e "/home/user/$d" ]; then mv "/home/user/$d" "$BK/$d" 2>/dev/null || true; fi
  done
  echo "   Configuracion anterior respaldada en: $BK"
fi

# --- Bus del sistema propio para proot ---
id messagebus >/dev/null 2>&1 || useradd -r -s /usr/sbin/nologin -d /nonexistent messagebus 2>/dev/null || true
mkdir -p /etc/dbus-1 /run/dbus /etc/polkit-1/rules.d
cat > /etc/dbus-1/proot-system.conf <<'DBCFG'
<!DOCTYPE busconfig PUBLIC "-//freedesktop//DTD D-BUS Bus Configuration 1.0//EN" "http://www.freedesktop.org/standards/dbus/1.0/busconfig.dtd">
<busconfig>
  <type>system</type>
  <listen>unix:path=/run/dbus/system_bus_socket</listen>
  <auth>EXTERNAL</auth>
  <policy context="default">
    <allow user="*"/>
    <allow own="*"/>
    <allow send_type="method_call"/>
    <allow send_type="signal"/>
    <allow receive_sender="*"/>
    <allow receive_type="method_call"/>
    <allow receive_type="signal"/>
  </policy>
</busconfig>
DBCFG
cat > /etc/polkit-1/rules.d/49-proot-nopasswd.rules <<'POLKIT'
polkit.addRule(function(action, subject) {
    return polkit.Result.YES;
});
POLKIT
chown -R messagebus:messagebus /run/dbus 2>/dev/null || true
# No matar un bus que ya sirve a NetworkManager/polkit: solo reiniciar si esta caido.
if ! dbus-send --system --print-reply --dest=org.freedesktop.DBus / org.freedesktop.DBus.GetId >/dev/null 2>&1; then
  pkill -f "[d]bus-daemon" 2>/dev/null || true
  rm -f /run/dbus/system_bus_socket
  dbus-daemon --config-file=/etc/dbus-1/proot-system.conf --nofork >/dev/null 2>&1 &
  sleep 1
  dbus-send --system --print-reply --dest=org.freedesktop.DBus / org.freedesktop.DBus.GetId >/dev/null 2>&1 \
    || echo "(!) Bus caido"
else
  echo "   Bus del sistema ya activo: se reutiliza (sin conflictos)."
fi
if command -v polkitd >/dev/null 2>&1; then
  if ! ps 2>/dev/null | grep -q '[p]olkitd'; then polkitd --no-debug >/dev/null 2>&1 & fi
fi
mkdir -p /run/dbus /tmp/runtime-user /tmp/.ICE-unix
rm -rf /tmp/.ICE-unix; mkdir -p /tmp/.ICE-unix
chown root:root /tmp/.ICE-unix 2>/dev/null || true
chmod 1777 /tmp/.ICE-unix 2>/dev/null || true
chown user:user /tmp/runtime-user 2>/dev/null || true
chmod 700 /tmp/runtime-user 2>/dev/null || true
# Wi-Fi lo gestiona Android: no arrancar NetworkManager aqui (ver launcher).

# --- Flathub: sistema Y usuario ---
FLATHUB="https://dl.flathub.org/repo/flathub.flatpakrepo"
if command -v flatpak >/dev/null 2>&1; then
  flatpak remote-add --if-not-exists flathub "$FLATHUB" >/dev/null 2>&1 || true
  su user -c "XDG_RUNTIME_DIR=/tmp/runtime-user flatpak remote-add --user --if-not-exists flathub '$FLATHUB'" >/dev/null 2>&1 || true
  cat > /usr/local/bin/flatpak-user <<'FP'
#!/bin/sh
exec flatpak --user "$@"
FP
  chmod +x /usr/local/bin/flatpak-user 2>/dev/null || true
fi

# --- Solo Plasma: limpiar restos de sesion GNOME/Pop de intentos anteriores ---
rm -f /etc/startdesktop-session /etc/startdesktop-desktop /etc/dconf/db/local.d/99-proot 2>/dev/null || true
case "$PM" in
  apt-get)
    for p in gnome-shell gnome-session gnome-shell-extension-manager \
             pop-theme pop-gtk-theme pop-icon-theme; do
      if dpkg -s "$p" >/dev/null 2>&1; then
        DEBIAN_FRONTEND=noninteractive apt-get purge -y "$p" >/dev/null 2>&1 || true
      fi
    done
    ;;
  pacman) pacman -Rns --noconfirm gnome gnome-shell >/dev/null 2>&1 || true ;;
  dnf)    dnf -y remove gnome-shell gnome-session >/dev/null 2>&1 || true ;;
  apk)    apk del gnome gnome-shell >/dev/null 2>&1 || true ;;
  zypper) zypper --non-interactive remove -y gnome-shell gnome-session >/dev/null 2>&1 || true ;;
esac
command -v dconf >/dev/null 2>&1 && dconf update >/dev/null 2>&1 || true
echo "   [OK] Solo Plasma: marcadores y sesion GNOME/Pop limpiados."

# --- Silenciar solo lo que no sirve en proot ---
rm -f /usr/share/dbus-1/services/org.freedesktop.portal.Documents.service 2>/dev/null || true
rm -f /etc/xdg/autostart/pipewire*.desktop /etc/xdg/autostart/wireplumber*.desktop 2>/dev/null || true

# picom/compton son compositores externos: KWin ya compone en Plasma. Si picom
# arranca sin backend imprime exactamente:
#   "Backend not specified. You must choose one explicitly. Valid ones are:
#    dummy, xrender, egl, glx"   -> sanitize_options ERROR / session_init FATAL
# Se desactivan sus entradas de autostart y se deja un picom.conf con backend.
for f in /etc/xdg/autostart/*picom*.desktop /etc/xdg/autostart/*compton*.desktop \
         /etc/xdg/autostart/*kwallet*.desktop /etc/xdg/autostart/*polkit*.desktop \
         /etc/xdg/autostart/*screenlocker*.desktop /etc/xdg/autostart/*kscreenlocker*.desktop \
         /home/user/.config/autostart/*picom*.desktop /home/user/.config/autostart/*compton*.desktop \
         /home/user/.config/autostart/*kwallet*.desktop /home/user/.config/autostart/*polkit*.desktop \
         /home/user/.config/autostart/*screenlocker*.desktop; do
  if [ -e "$f" ]; then printf '[Desktop Entry]\nHidden=true\n' > "$f" 2>/dev/null || true; fi
done
mkdir -p /home/user/.config/autostart
printf 'backend = "glx";\n' > /home/user/.config/picom.conf 2>/dev/null || true

mkdir -p /etc/pipewire
cat > /etc/pipewire/client.conf <<'PWCLIENT'
context.properties = {
    log.level = 0
}
PWCLIENT

# --- Entorno base (el driver se elige en startdesktop, NO se fija aqui) ---
cat > /etc/profile.d/zz-proot-env.sh <<'ENV'
export DISPLAY="${DISPLAY:-:0}"
export XDG_SESSION_TYPE=x11
export XDG_CURRENT_DESKTOP=KDE
export DBUS_SYSTEM_BUS_ADDRESS=unix:path=/run/dbus/system_bus_socket
ENV
chmod 644 /etc/profile.d/zz-proot-env.sh 2>/dev/null || true

bar 5 5 "Fase 5/5 - configuracion nativa de Plasma" 1

# --- Configuracion como user ---
chown -R user:user /home/user 2>/dev/null || true
mkdir -p /home/user/.config /home/user/.config/kdedefaults /home/user/.local/share /home/user/.config/pipewire
[ -f /home/user/.config/kdedefaults/package ] || printf '[General]\nPackage=kde\n' > /home/user/.config/kdedefaults/package

cat > /home/user/.config/pipewire/client.conf <<'PWCLIENT'
context.properties = {
    log.level = 0
}
PWCLIENT
cat > /home/user/.config/pipewire/pipewire.conf <<'PWDAEMON'
context.modules = [
    { name = libpipewire-module-protocol-native args = { } }
    { name = libpipewire-module-pulse-tunnel
      flags = [ ( ifexists ) ( nofail ) ]
      args = {
        tunnel.mode = sink
        pulse.server.address = "tcp:127.0.0.1"
        pulse.latency = 200
      }
    }
]
PWDAEMON
chown -R user:user /home/user/.config/pipewire 2>/dev/null || true
[ -d /etc/skel ] && cp -r /etc/skel/. /home/user/ 2>/dev/null || true
update-desktop-database /usr/share/applications 2>/dev/null || true
update-mime-database /usr/share/mime 2>/dev/null || true
fc-cache -f >/dev/null 2>&1 || true

if command -v startplasma-x11 >/dev/null 2>&1; then
  # Backend explícito solo como compatibilidad. El error "Backend not specified ...
  # dummy, xrender, egl, glx" venía de picom (ya desactivado arriba), no de KWin.
  cat > /home/user/.config/kwinrc <<EOF
[Compositing]
Enabled=true
Backend=glx
OpenGLBackend=glx
EOF
  # Algunas versiones leen el backend desde aquí; escribir las dos es inofensivo.
  printf '[General]\nBackend=glx\n' > /home/user/.config/kwinsessionrc 2>/dev/null || true
  cat > /home/user/.config/kdeglobals <<EOF
[General]
GraphicEffectsLevel=0
EOF
  # En proot no hay sesión real: KDE Wallet y el bloqueo de pantalla pueden pedir
  # una contraseña que nunca se creó. Se desactivan de forma persistente.
  cat > /home/user/.config/kwalletrc <<'KWALL'
[Wallet]
Enabled=false
KWALL
  cat > /home/user/.config/kscreenlockerrc <<'KLOCK'
[Daemon]
Autolock=false
LockOnResume=false
LockOnStart=false
KLOCK
fi

# --- Inventario de drivers disponibles para el menu del launcher ---
: > /etc/startdesktop-drivers
printf 'auto\n' > /etc/startdesktop-drivers
for d in llvmpipe softpipe swrast kms_swrast zink virgl freedreno panfrost lima radeonsi iris nouveau r600; do
  if find /usr/lib /lib -type f -name "*${d}*.so" 2>/dev/null | grep -q . \
     || find /usr/lib /lib -type f -name "${d}*_dri.so" 2>/dev/null | grep -q .; then
    printf '%s\n' "$d" >> /etc/startdesktop-drivers
  fi
done
grep -qx llvmpipe /etc/startdesktop-drivers || printf 'llvmpipe\n' >> /etc/startdesktop-drivers
grep -qx softpipe /etc/startdesktop-drivers || printf 'softpipe\n' >> /etc/startdesktop-drivers
printf 'android\n' > /etc/startdesktop-network
echo "   Drivers detectados: $(tr '\n' ' ' < /etc/startdesktop-drivers)"

for k in kbuildsycoca6 kbuildsycoca5 kbuildsycoca; do
  command -v "$k" >/dev/null 2>&1 && su user -c "XDG_CONFIG_HOME=/home/user/.config $k --noincremental" >/dev/null 2>&1 && break
done
for b in balooctl6 balooctl5 balooctl; do
  command -v "$b" >/dev/null 2>&1 && su user -c "$b disable" >/dev/null 2>&1 && break
done
chown -R user:user /home/user/.config /home/user/.local 2>/dev/null || true
rm -f /root/.config/kwinrc /root/.config/kdeglobals 2>/dev/null || true
echo "   UID user = $(id -u user) / grupo = $GRP"
EOS

if [[ "${FULL:-0}" == 2 ]]; then
  cp "$C/$NAME/rootfs/root/installed-packages.txt" "$HOME/installed-packages-$NAME.txt" 2>/dev/null || true
  echo "Lista completa guardada tambien en: $HOME/installed-packages-$NAME.txt"
fi
bar 6 6 "'$NAME' terminado" 1
}

# ---------- 4b) Ejecucion (una o todas las distros) ----------
if [ "$FULL" = 2 ]; then
  TARGETS=()
  if [ "$ALL" = 1 ]; then
    for d in "$C"/*/rootfs/bin/sh; do
      [[ -e "$d" ]] || continue
      n=${d#"$C"/}; n=${n%%/*}; TARGETS+=("$n")
    done
  else
    TARGETS+=("$NAME")
  fi
  (( ${#TARGETS[@]} )) || fail "No hay distros objetivo para reinstalar."
  echo
  echo "==================================================================="
  echo " DESTINOS DE LA REINSTALACION (${#TARGETS[@]}): ${TARGETS[*]}"
  echo "==================================================================="
  read -rp "¿Continuar con ESTOS destinos? [s/N]: " cf
  cf=${cf:-n}
  case "${cf,,}" in s|si|y|yes) ;; *) echo "Cancelado: no se borro nada."; exit 0 ;; esac
  ii=0
  for t in "${TARGETS[@]}"; do
    ii=$((ii+1))
    say "DISTRO $ii/${#TARGETS[@]} -> '$t'"
    if [[ -e "$C/$t/rootfs/bin/sh" ]]; then
      note "Respaldando TODOS los paquetes de '$t' (sin datos ni configuracion)"
      backup_manifest "$t"
      echo "   Manifest: $BKBASE/$t/packages.txt ($(wc -l < "$BKBASE/$t/packages.txt" 2>/dev/null) paquetes)"
      say "Borrando rootfs completo de '$t'"
      wipe_container "$t"
      say "Reinstalando '$t' con TODOS sus paquetes y Plasma nativo"
      build_one "$t" 2 1 1 "$ii" "${#TARGETS[@]}"
      ok "'$t' reinstalada con Plasma nativo"
    else
      note "'$t' no estaba instalada: instalacion limpia de '$t'"
      build_one "$t" 1 0 0 "$ii" "${#TARGETS[@]}"
      ok "'$t' instalada desde cero"
    fi
  done
else
  build_one "$NAME" "$FULL" 0 "${RESET:-0}" 1 1
fi


# ---------- 5) Lanzador ----------
say "Instalando el lanzador startdesktop"
mkdir -p "$PREFIX/bin"
cat > "$PREFIX/bin/startdesktop" <<'LAUNCHER'
#!/data/data/com.termux/files/usr/bin/bash
# Configurar primero, ejecutar despues. Sin logs en /tmp: config en ~/.config/startdesktop.conf
set -u
now() { date '+%H:%M:%S'; }
bar() { # actual total etiqueta [1=salto de linea]
  local cur="$1" tot="$2" label="${3:-}" w=24 p=0 f=0
  [ "${tot:-0}" -gt 0 ] 2>/dev/null && p=$(( cur * 100 / tot ))
  [ "$p" -gt 100 ] && p=100
  f=$(( p * w / 100 ))
  printf '\r[%s] %3d%% [' "$(now)" "$p"
  printf '%*s' "$f" '' | tr ' ' '#'
  printf '%*s' "$((w-f))" '' | tr ' ' '.'
  printf '] %-*.*s' "$w" "$w" "$label"
  [ "${4:-0}" = 1 ] && printf '\n' || true
}
BASE="$PREFIX/var/lib/proot-distro/containers"
CFG="$HOME/.config/startdesktop.conf"
mkdir -p "$HOME/.config"
if [ ! -f "$CFG" ]; then
  cat > "$CFG" <<'CFGEOF'
DRIVER='llvmpipe'
CPU_CORES='0'
RAM_MB='0'
NICE='0'
GPU_THREADS='0'
NETMODE='android'
DRIVER_EXTRA=''
EXTRA_ENV=''
CFGEOF
fi
# Migracion silenciosa: campos nuevos para configuraciones v12.1 ya existentes.
for _k in DRIVER_EXTRA EXTRA_ENV; do
  grep -q "^$_k=" "$CFG" || printf "%s=''\n" "$_k" >> "$CFG"
done
unset _k
# Config bajo nuestro control: safe de leer con source.
# shellcheck disable=SC1090
. "$CFG"
[ -n "${DRIVER:-}" ] || DRIVER=llvmpipe
# Comillas simples escapadas para poder guardar TEXTO LIBRE sin romper el source.
q() { local s="${1//\'/\'\\\'\'}"; printf '%s' "$s"; }
clean_free() { printf '%s' "$1" | tr -d '\n\r\t' | tr -d "\`;|&<>()"; }
save_cfg() {
  {
    printf "DRIVER='%s'\n"       "$(q "${DRIVER:-llvmpipe}")"
    printf "CPU_CORES='%s'\n"    "$(q "${CPU_CORES:-0}")"
    printf "RAM_MB='%s'\n"       "$(q "${RAM_MB:-0}")"
    printf "NICE='%s'\n"         "$(q "${NICE:-0}")"
    printf "GPU_THREADS='%s'\n"  "$(q "${GPU_THREADS:-0}")"
    printf "NETMODE='%s'\n"      "$(q "${NETMODE:-android}")"
    printf "DRIVER_EXTRA='%s'\n" "$(q "${DRIVER_EXTRA:-}")"
    printf "EXTRA_ENV='%s'\n"    "$(q "${EXTRA_ENV:-}")"
  } > "$CFG"
}
android_tz() {
  local tz=""
  if command -v getprop >/dev/null 2>&1; then tz=$(getprop persist.sys.timezone 2>/dev/null || true)
  elif [ -x /system/bin/getprop ]; then tz=$(/system/bin/getprop persist.sys.timezone 2>/dev/null || true); fi
  [ -z "$tz" ] && [ -f "$PREFIX/etc/timezone" ] && tz=$(cat "$PREFIX/etc/timezone" 2>/dev/null || true)
  [ -z "$tz" ] && tz=$(readlink "$PREFIX/etc/localtime" 2>/dev/null | sed -n 's#.*/zoneinfo/##p')
  [ -z "$tz" ] && tz=UTC
  printf '%s' "$tz"
}
android_dns() {
  local d="" g=""
  [ -f "$PREFIX/etc/resolv.conf" ] && d=$(awk '/^nameserver[[:space:]]/{printf "%s ",$2}' "$PREFIX/etc/resolv.conf" 2>/dev/null)
  if [ -z "$d" ]; then
    g=$(command -v getprop 2>/dev/null || true)
    [ -z "$g" ] && [ -x /system/bin/getprop ] && g=/system/bin/getprop
    [ -n "$g" ] && d="$($g net.dns1 2>/dev/null) $($g net.dns2 2>/dev/null)"
  fi
  d=$(printf '%s\n' $d 2>/dev/null | grep -Ev '^(0\.0\.0\.0|)$' | tr '\n' ' ' | sed 's/ *$//')
  [ -z "$d" ] && d="8.8.8.8 1.1.1.1"
  printf '%s' "$d"
}
http_epoch() {
  local e=""
  e=$(curl -fsS --max-time 6 https://worldtimeapi.org/api/ip 2>/dev/null \
      | sed -n 's/.*"unixtime"[[:space:]]*:[[:space:]]*\([0-9][0-9]*\).*/\1/p' | head -1)
  case "$e" in ''|*[!0-9]*) e=0 ;; esac
  printf '%s' "$e"
}
read_num() { # etiqueta, valor actual
  local v
  read -rp "$1" v
  case "$v" in
    "") printf '%s' "$2" ;;
    *[!0-9-]*) echo ">> Solo numeros; se mantiene $2"; printf '%s' "$2" ;;
    *) printf '%s' "$v" ;;
  esac
}

DISTROS=()
for d in "$BASE"/*/rootfs/bin/sh; do
  [[ -e "$d" ]] || continue
  n=${d#"$BASE"/}; n=${n%%/*}; DISTROS+=("$n")
done
(( ${#DISTROS[@]} )) || { echo "No hay distros instaladas."; exit 1; }

if [[ -n "${1:-}" ]]; then
  SEL="$1"; [[ -e "$BASE/$SEL/rootfs/bin/sh" ]] || { echo "No existe '$SEL'."; exit 1; }
else
  while true; do
    echo; echo "===== 1/5 DISTRO ====="; echo; echo "  0) Automatico"
    i=1; for n in "${DISTROS[@]}"; do printf '  %s) %s\n' "$i" "$n"; ((i++)); done; echo
    read -rp "Elige distro [0]: " opt; opt=${opt:-0}
    [[ "$opt" =~ ^[0-9]+$ ]] || { echo ">> Solo numeros."; continue; }
    if (( opt == 0 )); then
      if (( ${#DISTROS[@]} == 1 )); then SEL=${DISTROS[0]}; echo ">> Unica distro: $SEL"; break; fi
      echo ">> Hay ${#DISTROS[@]} distros. Elige una."; continue
    fi
    (( opt >= 1 && opt <= ${#DISTROS[@]} )) && { SEL=${DISTROS[$((opt-1))]}; break; }
    echo ">> Invalido."
  done
fi
DRVFILE="$BASE/$SEL/rootfs/etc/startdesktop-drivers"
mark() { grep -qx "$1" "$DRVFILE" 2>/dev/null && printf ' [instalado]' || printf ' [no detectado]'; }

AUTOUSER=""
if grep -q '^user:' "$BASE/$SEL/rootfs/etc/passwd" 2>/dev/null; then AUTOUSER=user
else AUTOUSER=$(awk -F: '$3>=1000 && $3<65534 {print $1; exit}' "$BASE/$SEL/rootfs/etc/passwd" 2>/dev/null); fi
[[ -z "$AUTOUSER" ]] && AUTOUSER=root

if [[ -n "${2:-}" ]]; then MODE="$2"; RUNAS="${3:-$AUTOUSER}"; [[ "$MODE" == root ]] && RUNAS=root
else
  while true; do
    echo; echo "===== 2/5 MODO ====="; echo
    echo "  1) user -> $AUTOUSER (predeterminado)"
    echo "  2) root -> mismo entorno que Termux"
    echo "  3) escribir usuario"
    echo "  4) root directo (sin su, HOME=/root)"
    echo "  M) modo/usuario manual (texto libre)"; echo
    read -rp "Elige modo [1]: " m; m=${m:-1}
    case "$m" in
      1|user)  MODE=user; RUNAS="$AUTOUSER"; break ;;
      2|root)  MODE=root; RUNAS=root; break ;;
      4|direct) MODE=rootdirect; RUNAS=root; break ;;
      3|M|m|*) read -rp "Usuario exacto (o 'root'): " RUNAS
               RUNAS=$(clean_free "$RUNAS")
               [[ -z "$RUNAS" ]] && { echo ">> Vacio."; continue; }
               MODE=custom; break ;;
    esac
  done
fi
case "$MODE" in
  1|user) MODE=user ;;
  2|root) MODE=root; RUNAS=root ;;
  4|rootdirect|direct) MODE=rootdirect; RUNAS=root ;;
  3|custom) MODE=custom ;;
  *) exit 1 ;;
esac

echo; echo "===== 3/5 DRIVER GRAFICO ====="
echo "  Actual: ${DRIVER:-llvmpipe}"
echo
echo "  1) llvmpipe  (software, recomendado en Termux)$(mark llvmpipe)"
echo "  2) softpipe  (software alternativo)$(mark softpipe)"
echo "  3) zink      (OpenGL sobre Vulkan)$(mark zink)"
echo "  4) virgl     (virtio-GPU)$(mark virgl)"
echo "  5) freedreno (Adreno / Qualcomm)$(mark freedreno)"
echo "  6) panfrost  (Mali Bifrost/Valhall)$(mark panfrost)"
echo "  7) lima      (Mali Midgard/T6xx)$(mark lima)"
echo "  8) radeonsi  (AMD)$(mark radeonsi)"
echo "  9) iris      (Intel)$(mark iris)"
echo " 10) auto      (deja elegir a Mesa)$(mark auto)"
echo " 11) swrast    (Mesa software generico)$(mark swrast)"
echo " 12) kms_swrast (software sobre DRM)$(mark kms_swrast)"
echo " 13) nouveau   (NVIDIA)$(mark nouveau)"
echo " 14) r600      (AMD antigua)$(mark r600)"
echo "  0) Mantener el actual"
echo "  M) escribir driver/env manual (libre: GALLIUM_DRIVER=... LIBGL_ALWAYS_SOFTWARE=1)"; echo
if [[ -n "${4:-}" ]]; then
  case "$4" in
    1|llvmpipe) DRIVER=llvmpipe ;; 2|softpipe) DRIVER=softpipe ;; 3|zink) DRIVER=zink ;;
    4|virgl) DRIVER=virgl ;; 5|freedreno) DRIVER=freedreno ;; 6|panfrost) DRIVER=panfrost ;;
    7|lima) DRIVER=lima ;; 8|radeonsi) DRIVER=radeonsi ;; 9|iris) DRIVER=iris ;;
    10|auto) DRIVER=auto ;;
    11|swrast) DRIVER=swrast ;; 12|kms_swrast) DRIVER=kms_swrast ;;
    13|nouveau) DRIVER=nouveau ;; 14|r600) DRIVER=r600 ;;
    0|"") ;;
    *=*) DRIVER=custom; DRIVER_EXTRA=$(clean_free "$4") ;;
    *) DRIVER=$(clean_free "$4") ;;
  esac
else
  read -rp "Elige driver [0]: " d
  case "$d" in
    1) DRIVER=llvmpipe ;; 2) DRIVER=softpipe ;; 3) DRIVER=zink ;; 4) DRIVER=virgl ;;
    5) DRIVER=freedreno ;; 6) DRIVER=panfrost ;; 7) DRIVER=lima ;;
    8) DRIVER=radeonsi ;; 9) DRIVER=iris ;; 10) DRIVER=auto ;;
    11) DRIVER=swrast ;; 12) DRIVER=kms_swrast ;; 13) DRIVER=nouveau ;; 14) DRIVER=r600 ;;
    0|"") ;;
    M|m) read -rp "Texto libre para Mesa (variables de entorno): " DRIVER_EXTRA
         DRIVER_EXTRA=$(clean_free "$DRIVER_EXTRA"); DRIVER=custom ;;
    *=*) DRIVER=custom; DRIVER_EXTRA=$(clean_free "$d") ;;
    *) DRIVER=$(clean_free "$d") ;;
  esac
fi

echo; echo "===== 4/5 LIMITES DE RECURSOS ====="
echo "  (0 = sin limite / automatico; RAM se aplica con margen virtual x4; nice<0 se ignora en proot)"
echo
echo "  1) Personalizado (pregunta los 4 valores)"
echo "  2) Preset bajo  : CPU=2  RAM=3072 MB  nice=10  GPU=2 hilos"
echo "  3) Preset medio : CPU=4  RAM=4096 MB  nice=0   GPU=4 hilos"
echo "  4) Preset alto  : CPU=8  RAM=6144 MB  nice=0   GPU=8 hilos"
echo "  5) Sin limites  : todo 0"
echo "  0) Mantener los actuales"
echo "  M) Manual libre: escribe variables extra para env/ulimit"; echo
read -rp "Elige limites [1]: " lim
case "$lim" in
  2) CPU_CORES=2; RAM_MB=3072; NICE=10; GPU_THREADS=2 ;;
  3) CPU_CORES=4; RAM_MB=4096; NICE=0;  GPU_THREADS=4 ;;
  4) CPU_CORES=8; RAM_MB=6144; NICE=0;  GPU_THREADS=8 ;;
  5) CPU_CORES=0; RAM_MB=0;   NICE=0;  GPU_THREADS=0 ;;
  0) ;;
  M|m) read -rp "Texto libre (ej. KWIN_BACKEND=xrender QT_QUICK_BACKEND=software): " EXTRA_ENV
       EXTRA_ENV=$(clean_free "$EXTRA_ENV") ;;
  1|*) CPU_CORES=$(read_num "  Nucleos CPU [actual ${CPU_CORES:-0}]: " "${CPU_CORES:-0}")
       RAM_MB=$(read_num "  RAM en MB [actual ${RAM_MB:-0}]: " "${RAM_MB:-0}")
       NICE=$(read_num "  Prioridad nice (-20 a 19) [actual ${NICE:-0}]: " "${NICE:-0}")
       GPU_THREADS=$(read_num "  Hilos GPU / LP_NUM_THREADS [actual ${GPU_THREADS:-0}]: " "${GPU_THREADS:-0}") ;;
esac
[[ "$CPU_CORES" =~ ^[0-9]+$ ]] || CPU_CORES=0
[[ "$RAM_MB" =~ ^[0-9]+$ ]] || RAM_MB=0
[[ "$GPU_THREADS" =~ ^[0-9]+$ ]] || GPU_THREADS=0
[[ "$NICE" =~ ^-?[0-9]+$ ]] || NICE=0
[ "$CPU_CORES" -gt 128 ] 2>/dev/null && CPU_CORES=0
[ "$RAM_MB" -gt 16384 ] 2>/dev/null && RAM_MB=0
[ "$GPU_THREADS" -gt 128 ] 2>/dev/null && GPU_THREADS=0
[ "$NICE" -lt -20 ] 2>/dev/null && NICE=-20
[ "$NICE" -gt 19 ] 2>/dev/null && NICE=19
NETMODE=android
save_cfg

echo; echo "===== 5/5 RESUMEN ====="; echo
echo "  Distro : $SEL"
echo "  Modo   : $MODE ($RUNAS)"
echo "  Driver : ${DRIVER:-llvmpipe}${DRIVER_EXTRA:+  [extra: $DRIVER_EXTRA]}"
echo "  Limites: CPU=${CPU_CORES:-0} nucleos | RAM=${RAM_MB:-0} MB | nice=${NICE:-0} | hilosGPU=${GPU_THREADS:-0}"
echo "  Extra  : ${EXTRA_ENV:-(ninguno)}"
echo "  Hora   : zona de Android (faketime si proot no permite date -s)"
echo "  Red    : Android (DNS copiado de Termux, perfil Android-WiFi)"; echo
read -rp "¿Iniciar? [S/n]: " go; go=${go:-s}
case "${go,,}" in s|si|y|yes) ;; *) echo "Cancelado."; exit 0;; esac

echo
TZAndroid="$(android_tz)"
DNSAndroid="$(android_dns)"
EPOCH_HTTP="$(http_epoch)"
WIFI_JSON="$(termux-wifi-connectioninfo 2>/dev/null || printf '{}')"
[ "$EPOCH_HTTP" -gt 0 ] 2>/dev/null || EPOCH_HTTP=0

bar 1 5 "Hora/DNS/Wi-Fi desde Android (TZ=$TZAndroid, epoch=$EPOCH_HTTP)" 1
termux-wake-lock 2>/dev/null
bar 2 5 "PulseAudio TCP en 127.0.0.1" 1
pkill -f 'termux.x11' 2>/dev/null; sleep 1
unset PULSE_SERVER
pulseaudio --kill 2>/dev/null; sleep 1
pulseaudio --start --exit-idle-time=-1 --load="module-native-protocol-tcp auth-anonymous=1 auth-ip-acl=127.0.0.1"
export XDG_RUNTIME_DIR="$TMPDIR"
bar 3 5 "termux-x11 :0" 1
termux-x11 :0 >/dev/null 2>&1 & sleep 3
command -v am >/dev/null 2>&1 && am start --user 0 -n com.termux.x11/com.termux.x11.MainActivity >/dev/null 2>&1
sleep 1
bar 4 5 "Entrando en '$SEL' ($DRIVER)" 1
echo ">> Senal: $SEL / $MODE / $RUNAS"
proot-distro login "$SEL" --shared-tmp -- /bin/sh -s "$MODE" "$RUNAS" "$SEL" \
  "$DNSAndroid" "$TZAndroid" "$EPOCH_HTTP" "$DRIVER" "$CPU_CORES" "$RAM_MB" \
  "$NICE" "$GPU_THREADS" "$NETMODE" "$WIFI_JSON" "$DRIVER_EXTRA" "$EXTRA_ENV" <<'INNER_EOF'
MODE="$1"; RUNAS="$2"; SEL="$3"
DNS_ARG="${4:-}"; TZ_ARG="${5:-}"; EPOCH_ARG="${6:-0}"
DRIVER="${7:-llvmpipe}"; CPU_CORES="${8:-0}"; RAM_MB="${9:-0}"
NICE="${10:-0}"; GPU_THREADS="${11:-0}"; NETMODE="${12:-android}"; WIFI_JSON="${13:-{}}"
DRIVER_EXTRA="${14:-}"; EXTRA_ENV="${15:-}"
export LANG=C.UTF-8; export LC_ALL=C.UTF-8
export DISPLAY=:0 XDG_SESSION_TYPE=x11 XDG_CURRENT_DESKTOP=KDE
export DBUS_SYSTEM_BUS_ADDRESS=unix:path=/run/dbus/system_bus_socket
unset DBUS_SESSION_BUS_ADDRESS
now() { date '+%H:%M:%S'; }
bar() { # actual total etiqueta [1=salto de linea]
  local cur="$1" tot="$2" label="${3:-}" w=24 p=0 f=0
  [ "${tot:-0}" -gt 0 ] 2>/dev/null && p=$(( cur * 100 / tot ))
  [ "$p" -gt 100 ] && p=100
  f=$(( p * w / 100 ))
  printf '\r[%s] %3d%% [' "$(now)" "$p"
  printf '%*s' "$f" '' | tr ' ' '#'
  printf '%*s' "$((w-f))" '' | tr ' ' '.'
  printf '] %-*.*s' "$w" "$w" "$label"
  [ "${4:-0}" = 1 ] && printf '\n' || true
}

# --- Usuario efectivo ---
if [ "$MODE" = root ] || [ "$MODE" = rootdirect ]; then U=root
elif id "$RUNAS" >/dev/null 2>&1; then U="$RUNAS"
else echo ">> '$RUNAS' no existe en $SEL. Se usa root."; U=root; fi
HOMEU="/home/$U"; [ "$U" = root ] && HOMEU=/root
mkdir -p "$HOMEU/.config" 2>/dev/null || true

# --- DNS: copiar el de Termux/Android (antes se forzaba 8.8.8.8 y parecia "sin red") ---
if [ -n "$DNS_ARG" ]; then
  : > /etc/resolv.conf
  for s in $DNS_ARG; do printf 'nameserver %s\n' "$s" >> /etc/resolv.conf; done
  echo ">> DNS desde Termux: $DNS_ARG"
else
  printf 'nameserver 8.8.8.8\nnameserver 1.1.1.1\n' > /etc/resolv.conf
  echo ">> DNS de emergencia (Termux no devolvio servidores)"
fi

# --- Zona horaria (otra vez por si Android cambio de TZ desde la instalacion) ---
if [ -n "$TZ_ARG" ] && [ -e "/usr/share/zoneinfo/$TZ_ARG" ]; then
  ln -sf "/usr/share/zoneinfo/$TZ_ARG" /etc/localtime 2>/dev/null || true
  printf '%s\n' "$TZ_ARG" > /etc/timezone 2>/dev/null || true
  printf "export TZ='%s'\n" "$TZ_ARG" > /etc/profile.d/zz-timezone.sh 2>/dev/null || true
fi

# --- Hora: date -s si se puede; si no, desfase con libfaketime solo para el escritorio ---
FAKE_LIB=""; FAKETIME=""; TIME_NOTE=""
if [ "$EPOCH_ARG" -gt 0 ] 2>/dev/null; then
  printf '%s\n' "$EPOCH_ARG" > "$HOMEU/.config/startdesktop-time-target" 2>/dev/null || true
  if date -s "@$EPOCH_ARG" >/dev/null 2>&1; then
    TIME_NOTE="hora del kernel ajustada"
  elif command -v su >/dev/null 2>&1 && su -c "date -s @$EPOCH_ARG" >/dev/null 2>&1; then
    TIME_NOTE="hora ajustada con root"
  else
    FAKE_LIB=$(find /usr/lib /lib -name 'libfaketime.so.1' 2>/dev/null | head -1)
    if [ -n "$FAKE_LIB" ]; then
      DIFF=$(( EPOCH_ARG - $(date +%s) ))
      if [ "$DIFF" -ge 0 ]; then FAKETIME="+${DIFF}s"; else FAKETIME="${DIFF}s"; fi
      TIME_NOTE="reloj protegido por proot: libfaketime $FAKETIME"
    else
      TIME_NOTE="sin root ni libfaketime: activa la hora automatica en Android"
    fi
  fi
fi
[ -n "$TIME_NOTE" ] && echo ">> Hora: $TIME_NOTE"

mkdir -p "/tmp/runtime-$U"; chown "$U": "/tmp/runtime-$U" 2>/dev/null; chmod 700 "/tmp/runtime-$U"
mkdir -p /tmp/.ICE-unix /run/dbus
chown root:root /tmp/.ICE-unix 2>/dev/null; chmod 1777 /tmp/.ICE-unix 2>/dev/null

bar 1 5 "Bus del sistema (unico)" 1
id messagebus >/dev/null 2>&1 || useradd -r -s /usr/sbin/nologin -d /nonexistent messagebus 2>/dev/null || true
mkdir -p /etc/dbus-1 /etc/polkit-1/rules.d
if [ ! -f /etc/dbus-1/proot-system.conf ]; then
  cat > /etc/dbus-1/proot-system.conf <<'DBCFGL'
<!DOCTYPE busconfig PUBLIC "-//freedesktop//DTD D-BUS Bus Configuration 1.0//EN" "http://www.freedesktop.org/standards/dbus/1.0/busconfig.dtd">
<busconfig>
  <type>system</type>
  <listen>unix:path=/run/dbus/system_bus_socket</listen>
  <auth>EXTERNAL</auth>
  <policy context="default">
    <allow user="*"/>
    <allow own="*"/>
    <allow send_type="method_call"/>
    <allow send_type="signal"/>
    <allow receive_sender="*"/>
    <allow receive_type="method_call"/>
    <allow receive_type="signal"/>
  </policy>
</busconfig>
DBCFGL
fi
cat > /etc/polkit-1/rules.d/49-proot-nopasswd.rules <<'POLKITL'
polkit.addRule(function(action, subject) {
    return polkit.Result.YES;
});
POLKITL
if dbus-send --system --print-reply --dest=org.freedesktop.DBus / org.freedesktop.DBus.GetId >/dev/null 2>&1; then
  echo ">> Bus ya activo: se reutiliza (no se mata)."
else
  pkill -x polkitd 2>/dev/null || true
  pkill -x NetworkManager 2>/dev/null || true
  pkill -x kglobalacceld 2>/dev/null || true
  pkill -f "[d]bus-daemon" 2>/dev/null || true
  rm -f /run/dbus/system_bus_socket
  chown -R messagebus:messagebus /run/dbus 2>/dev/null || true
  dbus-daemon --config-file=/etc/dbus-1/proot-system.conf --nofork >/dev/null 2>&1 &
  sleep 1
  dbus-send --system --print-reply --dest=org.freedesktop.DBus / org.freedesktop.DBus.GetId >/dev/null 2>&1 \
    || echo "(!) Bus caido"
fi
bar 2 5 "Polkit" 1
if command -v polkitd >/dev/null 2>&1; then
  if ! ps 2>/dev/null | grep -q '[p]olkitd'; then polkitd --no-debug >/dev/null 2>&1 & fi
fi
bar 3 5 "Red Android (Wi-Fi gestionado por el sistema)" 1
# NetworkManager NO debe pelearse con el wlan0 de Android. Solo DNS + perfil informativo.
SSID=$(printf '%s' "$WIFI_JSON" | sed -n 's/.*"ssid"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' 2>/dev/null)
IPW=$(printf '%s' "$WIFI_JSON" | sed -n 's/.*"ip"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' 2>/dev/null)
IFACE=$(ip -4 route 2>/dev/null | awk '/default/{print $5; exit}')
printf 'SSID=%s\nIP=%s\nIFACE=%s\nESTADO=Android gestiona la interfaz; DNS copiado de Termux\n' \
  "${SSID:--}" "${IPW:--}" "${IFACE:--}" > "$HOMEU/.config/android-wifi.txt" 2>/dev/null || true
chown "$U": "$HOMEU/.config/android-wifi.txt" 2>/dev/null || true
echo ">> Wi-Fi: SSID='${SSID:--}' IP='${IPW:--}' iface='${IFACE:--}' (gestionado por Android)"
if [ -n "$IFACE" ]; then
  # Keyfile directo: aunque no haya NetworkManager corriendo, el perfil queda listo
  # para cuando plasma-nm arranque (y no se pelea con la interfaz de Android).
  mkdir -p /etc/NetworkManager/system-connections 2>/dev/null || true
  cat > /etc/NetworkManager/system-connections/Android-WiFi.nmconnection <<NMCONF
[connection]
id=Android-WiFi
uuid=12345678-1234-1234-1234-1234567890ab
type=generic
interface-name=$IFACE
autoconnect=false

[ipv4]
method=disabled

[ipv6]
method=disabled
NMCONF
  chmod 600 /etc/NetworkManager/system-connections/Android-WiFi.nmconnection 2>/dev/null || true
  echo ">> Perfil 'Android-WiFi' preparado para plasma-nm (iface=$IFACE)."
fi
# Si por otra via ya hay NetworkManager activo, se intenta registrar el perfil ahi tambien.
if command -v nmcli >/dev/null 2>&1 && [ -n "$IFACE" ]; then
  nmcli connection delete "Android-WiFi" >/dev/null 2>&1 || true
  nmcli connection add type generic con-name "Android-WiFi" ifname "$IFACE" autoconnect no >/dev/null 2>&1 || true
fi
if command -v kglobalacceld >/dev/null 2>&1; then
  if ! ps 2>/dev/null | grep -q '[k]globalacceld'; then
    su "$U" -c "XDG_RUNTIME_DIR=/tmp/runtime-$U DBUS_SYSTEM_BUS_ADDRESS=unix:path=/run/dbus/system_bus_socket kglobalacceld" >/dev/null 2>&1 &
  fi
fi
bar 4 5 "PipeWire" 1
if command -v pipewire >/dev/null 2>&1; then
  if ! ps 2>/dev/null | grep -q '[p]ipewire'; then
    su "$U" -c "XDG_RUNTIME_DIR=/tmp/runtime-$U PULSE_SERVER=tcp:127.0.0.1 DBUS_SYSTEM_BUS_ADDRESS=unix:path=/run/dbus/system_bus_socket pipewire" >/dev/null 2>&1 &
  fi
fi
sleep 3

# --- Quitar compositores ajenos y diálogos de contraseña antes de Plasma ---
# KWin ya compone: picom/compton sobran y picom sin backend imprime
# "Backend not specified ... dummy, xrender, egl, glx" (sanitize_options ERROR).
pkill -x picom 2>/dev/null || true
pkill -x compton 2>/dev/null || true
for f in /etc/xdg/autostart/*picom*.desktop /etc/xdg/autostart/*compton*.desktop \
         /etc/xdg/autostart/*kwallet*.desktop /etc/xdg/autostart/*polkit*.desktop \
         /etc/xdg/autostart/*screenlocker*.desktop /etc/xdg/autostart/*kscreenlocker*.desktop \
         "$HOMEU/.config/autostart/"*picom*.desktop "$HOMEU/.config/autostart/"*compton*.desktop \
         "$HOMEU/.config/autostart/"*kwallet*.desktop "$HOMEU/.config/autostart/"*polkit*.desktop \
         "$HOMEU/.config/autostart/"*screenlocker*.desktop; do
  if [ -e "$f" ]; then printf '[Desktop Entry]\nHidden=true\n' > "$f" 2>/dev/null || true; fi
done
mkdir -p "$HOMEU/.config/autostart"
printf 'backend = "glx";\n' > "$HOMEU/.config/picom.conf" 2>/dev/null || true
printf '[Wallet]\nEnabled=false\n' > "$HOMEU/.config/kwalletrc" 2>/dev/null || true
printf '[Daemon]\nAutolock=false\nLockOnResume=false\nLockOnStart=false\n' > "$HOMEU/.config/kscreenlockerrc" 2>/dev/null || true
chown -R "$U": "$HOMEU/.config" 2>/dev/null || true
echo ">> Sin picom/compton ni diálogos de contraseña: compone KWin."

# Solo KDE Plasma: se ignora cualquier marcador de otra sesion que haya quedado.
rm -f /etc/startdesktop-session /etc/startdesktop-desktop /etc/dconf/db/local.d/99-proot 2>/dev/null || true
DE=""
command -v startplasma-x11 >/dev/null 2>&1 && DE=startplasma-x11
[ -z "$DE" ] && { echo "No hay KDE Plasma (startplasma-x11) en '$SEL'."; exit 1; }
echo ">> Sesion: Plasma (KWin)"

# plasma-desktop NO trae el WM por defecto cuando se instala con
# --no-install-recommends: sin kwin_x11 las ventanas salen sin bordes ni botones
# y D-Bus espera 120000 ms activando org.kde.KWin. Aviso explicito.
if ! command -v kwin_x11 >/dev/null 2>&1; then
  echo "(!) Falta kwin_x11 en '$SEL'. Instala 'kwin-x11' (Debian/Ubuntu) o 'kwin' (Arch/Fedora) y vuelve a ejecutar el instalador."
fi

# --- Driver grafico elegido ---
DRV_ENV=""
case "$DRIVER" in
  llvmpipe)        DRV_ENV="LIBGL_ALWAYS_SOFTWARE=1 GALLIUM_DRIVER=llvmpipe MESA_LOADER_DRIVER_OVERRIDE=llvmpipe" ;;
  swrast|kms_swrast) DRV_ENV="LIBGL_ALWAYS_SOFTWARE=1 GALLIUM_DRIVER=$DRIVER MESA_LOADER_DRIVER_OVERRIDE=$DRIVER" ;;
  softpipe)        DRV_ENV="LIBGL_ALWAYS_SOFTWARE=1 GALLIUM_DRIVER=softpipe MESA_LOADER_DRIVER_OVERRIDE=swrast" ;;
  zink)            DRV_ENV="GALLIUM_DRIVER=zink MESA_LOADER_DRIVER_OVERRIDE=zink" ;;
  virgl)           DRV_ENV="GALLIUM_DRIVER=virgl MESA_LOADER_DRIVER_OVERRIDE=virgl" ;;
  freedreno)       DRV_ENV="GALLIUM_DRIVER=freedreno MESA_LOADER_DRIVER_OVERRIDE=freedreno" ;;
  panfrost)        DRV_ENV="GALLIUM_DRIVER=panfrost MESA_LOADER_DRIVER_OVERRIDE=panfrost" ;;
  lima)            DRV_ENV="GALLIUM_DRIVER=lima MESA_LOADER_DRIVER_OVERRIDE=lima" ;;
  radeonsi)        DRV_ENV="GALLIUM_DRIVER=radeonsi MESA_LOADER_DRIVER_OVERRIDE=radeonsi" ;;
  iris)            DRV_ENV="GALLIUM_DRIVER=iris MESA_LOADER_DRIVER_OVERRIDE=iris" ;;
  nouveau|r600)    DRV_ENV="GALLIUM_DRIVER=$DRIVER MESA_LOADER_DRIVER_OVERRIDE=$DRIVER" ;;
  auto)            DRV_ENV="" ;;
  custom|manual|libre) DRV_ENV="$DRIVER_EXTRA" ;;
  *)               DRV_ENV="LIBGL_ALWAYS_SOFTWARE=1 GALLIUM_DRIVER=$DRIVER MESA_LOADER_DRIVER_OVERRIDE=$DRIVER" ;;
esac
# Compatibilidad: el error "Backend not specified ... dummy, xrender, egl, glx"
# venía de picom (ya desactivado), no de KWin. Estas variables se dejan por si
# alguna versión antigua las consulta; las que no existan se ignoran.
KWIN_ENV="KWIN_BACKEND=glx KWIN_X11_BACKEND=glx KWIN_RENDER_BACKEND=glx KWIN_SESSION_BACKEND=glx"
DRV_ENV="$KWIN_ENV $DRV_ENV $EXTRA_ENV"
if [ "$GPU_THREADS" -gt 0 ] 2>/dev/null; then
  DRV_ENV="$DRV_ENV LP_NUM_THREADS=$GPU_THREADS"
elif [ "$CPU_CORES" -gt 0 ] 2>/dev/null; then
  DRV_ENV="$DRV_ENV LP_NUM_THREADS=$CPU_CORES"
fi
if [ -n "$FAKE_LIB" ] && [ -n "$FAKETIME" ]; then
  DRV_ENV="$DRV_ENV LD_PRELOAD=$FAKE_LIB FAKETIME=$FAKETIME FAKETIME_DONT_FAKE_MONOTONIC=1"
fi

LPREFIX=""
# taskset/nice pueden fallar en proot: probarlos COMO EL USUARIO QUE ARRANCA,
# no como root (root podía "pasar" la prueba y luego fallar dentro de su).
run_as_user() { if [ "$U" = root ]; then sh -c "$1"; else su "$U" -c "$1"; fi; }
if [ "$CPU_CORES" -gt 0 ] 2>/dev/null && command -v taskset >/dev/null 2>&1 \
   && run_as_user "taskset -c 0-$((CPU_CORES-1)) true" >/dev/null 2>&1; then
  LPREFIX="taskset -c 0-$((CPU_CORES-1))"
else
  [ "$CPU_CORES" -gt 0 ] 2>/dev/null && echo ">> taskset no permitido para '$U': se omite affinity"
fi
if [ "$NICE" != 0 ] && [ -n "$NICE" ]; then
  if [ "$NICE" -lt 0 ] 2>/dev/null; then
    # Un usuario sin CAP_SYS_NICE no puede bajar la nice: incluso si la prueba
    # "su -c" diera 0, el exec real imprimiría "nice: cannot set niceness:
    # Permission denied". Nunca se aplica un valor negativo dentro de proot.
    echo ">> nice=$NICE negativo requiere CAP_SYS_NICE: se omite en proot (usa 0 o positivo)"
  elif run_as_user "nice -n $NICE true" >/dev/null 2>&1; then
    LPREFIX="nice -n $NICE $LPREFIX"
  else
    echo ">> nice=$NICE no permitido para '$U': se omite (usa 0 o un valor positivo)"
  fi
fi
# ulimit -v limita MEMORIA VIRTUAL, no RAM física. Qt6/QML reserva varias veces
# más de lo que consume: 2 GB virtuales daban "std::bad_alloc" en plasmashell.
case "$RAM_MB" in
  ''|0) RAM_KB=0 ;;
  *) RAM_KB=$((RAM_MB * 1024 * 4))
     [ "$RAM_KB" -lt $((8192 * 1024)) ] && RAM_KB=$((8192 * 1024))
     echo ">> RAM ${RAM_MB} MB -> ulimit -v $((RAM_KB / 1024)) MB virtual (x4, minimo 8 GB)" ;;
esac

ENVSTR="DISPLAY=:0 PULSE_SERVER=tcp:127.0.0.1 XDG_RUNTIME_DIR=/tmp/runtime-$U DBUS_SYSTEM_BUS_ADDRESS=unix:path=/run/dbus/system_bus_socket XDG_SESSION_TYPE=x11 XDG_CURRENT_DESKTOP=KDE LANG=C.UTF-8 LC_ALL=C.UTF-8 MALLOC_ARENA_MAX=2 $DRV_ENV"
[ -n "$TZ_ARG" ] && ENVSTR="$ENVSTR TZ=$TZ_ARG"
RUN=""; command -v dbus-run-session >/dev/null 2>&1 && RUN="dbus-run-session --"

bar 5 5 "$DE como '$U' (driver=$DRIVER)" 1
if [ "$U" != root ]; then
  echo ">> $DE como '$U' (UID $(id -u "$U")) en '$SEL' | driver=$DRIVER | comp=KWin (picom off) | CPU=${CPU_CORES:-0} RAM=${RAM_MB:-0} nice=${NICE:-0}"
  exec su "$U" -c "cd '$HOMEU' 2>/dev/null || cd /; [ $RAM_KB -gt 0 ] && ulimit -v $RAM_KB 2>/dev/null || true; exec $LPREFIX env $ENVSTR $RUN $DE"
else
  echo ">> $DE como root en '$SEL' | driver=$DRIVER | comp=KWin (picom off) | CPU=${CPU_CORES:-0} RAM=${RAM_MB:-0} nice=${NICE:-0}"
  exec sh -c "cd /root 2>/dev/null || cd /; [ $RAM_KB -gt 0 ] && ulimit -v $RAM_KB 2>/dev/null || true; exec $LPREFIX env $ENVSTR $RUN $DE"
fi
INNER_EOF
exit $?
LAUNCHER
chmod +x "$PREFIX/bin/startdesktop"

say "TERMINADO"
echo "Distro instalada: $NAME"
echo "Arranca con: startdesktop"
echo "Driver / limites se eligen en el menu y se guardan en ~/.config/startdesktop.conf"
echo "Hora: synctime  |  Tienda: flatpak-user install flathub <app>"
INSTALL
chmod +x "$HOME/install-distro-desktop.sh"
bash "$HOME/install-distro-desktop.sh"
