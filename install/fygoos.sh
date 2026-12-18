#!/usr/bin/env bash
# FygoOS (ehem. FydeOS) als VM auf Proxmox VE – Einzeiler im Community-Scripts-Stil.
# Getestete Methode aus https://forum.proxmox.com/threads/install-fydeos-in-proxmox-ve.149345/
# (Download .img.xz -> xz -d -> qm disk import -> als SATA einhängen).
#
# Gebrauch (auf dem Proxmox-Host als root):
#   bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/FygoOS-Proxmox/main/install/fygoos.sh)"
#   VMID=200 CORES=4 RAM=8192 DISK=32 bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/FygoOS-Proxmox/main/install/fygoos.sh)"
#   bash fygoos.sh --variant iris --vmid 200 --cores 4 --memory 8192 --disk 32 --storage local-lvm --bridge vmbr0 --nic e1000
#   bash fygoos.sh --boot-disk virtio --bios seabios   # alternativen Boot-Pfad testen
#   bash fygoos.sh --image-url https://.../eigenes.img.xz   # eigene URL schlägt --variant immer
#   VARIANT=apu bash fygoos.sh                             # auto erkennt sonst per lscpu (AMD->apu, Intel->iris)
#   bash fygoos.sh --dry-run        # zeigt nur qm-Befehle, ändert nichts
#   bash fygoos.sh --yes            # keine Rückfragen (unattended, Defaults/ENV/Flags)
#   Bei TTY fragt das Script sonst zu Beginn ab (VMID, Name, Kerne, RAM, Disk,
#   Storage, Bridge, Variante, NIC – Community-Scripts-Stil, Enter = Default).
#   bash fygoos.sh --debug          # = bash -x, komplette Fehlermeldungskette + Log unter /tmp/fygoos-install-*.log
#   bash fygoos.sh --manual         # = --no-start: nur VM hinstellen, Start + Konsole manuell
#   bash fygoos.sh --serial-console # Kernel-Log auf seriell (Debug per "qm terminal VMID")
#   bash fygoos.sh --headless       # Server-Modus: VGA=none + serielle Konsole (Zugriff qm terminal/SSH)
#   bash fygoos.sh --no-grub-tweak  # ESP/grub.cfg unverändert lassen (Default: nomodeset-Tweak aktiv)
#   bash fygoos.sh --doctor --vmid 109 --fix   # bestehende VM prüfen + automatisch reparieren (keine Neuinstallation)
#
# Warum VM statt LXC: FygoOS ist ein vollständiges ChromeOS-artiges Desktop-OS
# (eigener Kernel, Android-/Linux-Container). Das läuft nicht in einem LXC.
#
# Bekannte Einschränkung (ehrlich, aus dem Forum + Live-Test):
#   FydeOS/FygoOS supportet offiziell nur VMware (.ova) bzw. Bare-Metal-PC-Images.
#   Die v23-PC-Images bringen keinen DRM-/Framebuffer-Treiber für QEMU-VGA mit (nur i915,
#   nouveau, udl) – im noVNC erscheint ohne physische GPU nur das OVMF-Logo/der Spinner,
#   obwohl das OS bootet. Für einen Desktop: --vga none + echte GPU per PCI-Passthrough
#   (--hostpci0 <PCI>,pcie=1, im Forum: RX550). Außerdem fehlen virtio_net (deshalb ist
#   NIC=e1000 Default) und ein eingebauter VirtIO-Block-Treiber (Bootdisk sata0 Default).
set -euo pipefail
# errtrace: ERR-Trap (die()) erbt auch in Funktionen – sonst schluckt run() Fehler still
set -E

# ---------------- Variablen (oben, per ENV oder Flag übersteuerbar) ----------------
VMID="${VMID:-}"                       # leer = nächste freie ID via pvesh get /cluster/nextid
NAME="${NAME:-fygoos}"
CORES="${CORES:-4}"
RAM="${RAM:-8192}"                     # MB; Forum: 2 GB = Reboot-Loop, 4096 teils Hänger -> Default 8192
DISK="${DISK:-32}"                     # GB, Zielgröße nach qm resize
STORAGE="${STORAGE:-}"                 # leer = Auto-Erkennung (local-lvm > local-zfs > local > erstbeste)
BRIDGE="${BRIDGE:-}"                   # leer = vmbr0 falls vorhanden, sonst erste vmbr*
NIC="${NIC:-e1000}"                    # e1000 (Default: FydeOS-PC-Images haben keinen virtio_net-Treiber) oder virtio (experimentell)
# Welche FydeOS-for-PC-Variante (Host-CPU/GPU passend wählen!):
#   auto   = per lscpu erkennen (kein AVX -> slim, AMD -> apu, Celeron/Pentium mit AVX -> iris, sonst Intel -> iris)
#   apu    = AMD-Grafik (AMD- oder Intel-CPU ab ~2011 + AMD-GPU) – Direkt-Link v23, SHA-256-Prüfung
#   iris   = Intel Modern (Intel Core 6.-14. Gen mit HD/UHD/Xe) – Direkt-Link v23, SHA-256-Prüfung.
#            Braucht AVX! Ohne AVX (z. B. Celeron J4105/N4100) panickt init mit "invalid opcode" -> slim.
#   slim   = Intel Slim (Celeron/Pentium ca. 2015-2019, z. B. J4105) – Direkt-Link v23, SHA-256-Prüfung.
#            non-AVX-Build; auto wählt slim, sobald das CPU-Flag "avx" fehlt.
#   legacy = Intel Legacy (Core 3.-5. Gen, supportet FydeOS nicht mehr) – KEIN Direkt-Link:
#            .bin.zip manuell laden, per scp nach /var/tmp kopieren und per
#            --image-url file:///var/tmp/<datei>.bin.zip übergeben.
# Eigene URL schlägt die Tabelle immer: --image-url <URL> oder IMAGE_URL=<URL> (auch file:///… lokal).
# Aktuelle Images sind .bin.zip (werden per unzip entpackt); eigene .img.xz-URLs gehen per xz -d,
# unkomprimierte .img/.raw/.bin werden direkt übernommen.
VARIANT="${VARIANT:-auto}"
IMAGE_URL="${IMAGE_URL:-}"
CPU_TYPE="${CPU_TYPE:-host}"           # Forum: "host" löst viele Boot-Hänger
BIOS="${BIOS:-ovmf}"                   # ovmf (UEFI, Standard) oder seabios (Experiment: protective MBR hat meist keinen Bootcode -> Erwartung niedrig)
BOOT_DISK="${BOOT_DISK:-sata}"         # sata (Forum-bewährt) | virtio | scsi – OVMF sieht nicht jeden Controller als Boot-Device
VGA="${VGA:-std}"                      # Falls schwarz: hinterher "qm set VMID --vga none" + GPU-Passthrough
GRUB_TWEAK="${GRUB_TWEAK:-1}"          # 1 = i915.modeset=1 -> "i915.modeset=0 nomodeset" in ESP/grub.cfg (QEMU hat keine Intel-GPU; dm-verity bleibt unangetastet). 0 = ESP unverändert lassen.
SERIAL_CONSOLE="${SERIAL_CONSOLE:-1}"  # 1 = Kernel-Log DOPPELT (console=tty0 + ttyS0 in grub.cfg/syslinux + qm serial0) + Boot-Watch – Standard AN, damit ein Hänger nicht blind bleibt. 0 = aus. Hinweis: slim-Kernel bleibt seriell stumm (keine eingebaute 8250-Konsole).
HEADLESS="${HEADLESS:-0}"              # 1 = Server-Modus ohne Desktop: VGA=none + SERIAL_CONSOLE=1 (Zugriff per "qm terminal VMID" bzw. SSH). Kein noVNC-Bild!
START="${START:-1}"                    # 1 = VM nach Erstellung starten, 0 = nur anlegen
DRY_RUN="${DRY_RUN:-0}"                # 1 = nur Befehle zeigen
YES="${YES:-0}"                        # 1 = keine Rückfragen (unattended). Default: bei TTY interaktiv abfragen
DOCTOR="${DOCTOR:-0}"                  # 1 = nur Diagnose einer bestehenden VM (mit --vmid), keine Neuinstallation
FIX="${FIX:-0}"                        # 1 = in Verbindung mit --doctor: gefundene Probleme automatisch beheben
FORCE="${FORCE:-0}"                    # 1 = Storage-Platzprüfung überspringen (RISIKO: Thin-Pool kann vollaufen)
LOG="/tmp/fygoos-install-$(date +%Y%m%d-%H%M%S).log"
TMPDIR_WORK="/var/tmp/fygoos-install"

log()  { echo "[*] $*" | tee -a "$LOG"; }
ok()   { echo "[OK] $*" | tee -a "$LOG"; }
warn() { echo "[!!] $*" | tee -a "$LOG" >&2; }
die()  {
  local code=$?
  echo "[XX] FEHLER (exit=$code) in Befehl: '${BASH_COMMAND}' (Zeile ${BASH_LINENO[0]:-?})" | tee -a "$LOG" >&2
  echo "[XX] Hinweis: Bei Befehlen mit '| tee' nennt die Zeile ggf. das letzte Kettenglied – entscheidend ist die Fehlermeldung direkt darüber." | tee -a "$LOG" >&2
  echo "[XX] $*" | tee -a "$LOG" >&2
  echo "[XX] Voll-Log: $LOG" | tee -a "$LOG" >&2
  echo "[XX] Tipp: DEBUG=1 bash fygoos.sh ...  (oder --debug) für bash -x Trace" | tee -a "$LOG" >&2
  if [ "${VM_CREATED:-0}" = "1" ] && [ -n "${VMID:-}" ] && [ "${DOCTOR:-0}" != "1" ]; then
    echo "[XX] VM $VMID wurde bereits angelegt. Aufräumen (falls nicht mehr gebraucht):" | tee -a "$LOG" >&2
    echo "[XX]   qm stop $VMID && qm destroy $VMID --purge" | tee -a "$LOG" >&2
    echo "[XX] Oder reparieren statt löschen: bash fygoos.sh --doctor --vmid $VMID --fix" | tee -a "$LOG" >&2
  fi
  exit "${code:-1}"
}
trap 'die "Abbruch."' ERR

VM_CREATED=0                     # für den Cleanup-Hinweis in die() (nur gesetzt, wenn qm create durchlief)
ensure_pkg() { # ensure_pkg <tool> <paket> – installiert fehlende Tools automatisch per apt
  local tool="$1" pkg="$2"
  command -v "$tool" >/dev/null 2>&1 && return 0
  if [ "${DRY_RUN:-0}" = "1" ]; then
    warn "'$tool' fehlt – für einen echten Lauf: apt install $pkg (Dry-Run installiert nichts)."
    return 1
  fi
  command -v apt-get >/dev/null 2>&1 || return 1
  if apt-get install -y "$pkg" >>"$LOG" 2>&1; then
    ok "'$tool' ($pkg) fehlte und wurde nachinstalliert."
    return 0
  fi
  apt-get update -qq >>"$LOG" 2>&1 || true
  if apt-get install -y "$pkg" >>"$LOG" 2>&1; then
    ok "'$tool' ($pkg) fehlte und wurde nachinstalliert (nach apt-get update)."
    return 0
  fi
  return 1
}

# ---------- Storage-/Platz-Helfer (schützt vor vollem Thin-Pool) ----------
storage_supports_images() { # storage_supports_images <storage> – unterstützt die Storage VM-Disks (content images)?
  pvesh get "/storage/$1" --output-format json 2>/dev/null \
    | sed -n 's/.*"content":"\([^"]*\)".*/\1/p' \
    | tr ',' '\n' | grep -qx images
}
storage_available_kib() { # storage_available_kib <storage> – freie KiB laut pvesm (leer = unbekannt)
  pvesm status --storage "$1" 2>/dev/null | awk -v s="$1" '$1==s {print $6; exit}' || true
}
storage_type_of() { # storage_type_of <storage>
  pvesm status --storage "$1" 2>/dev/null | awk -v s="$1" '$1==s {print $2; exit}' || true
}
storage_dir_path() { # storage_dir_path <storage> – Basis-Pfad bei dir-Storage (leer bei lvmthin etc.)
  pvesh get "/storage/$1" --output-format json 2>/dev/null \
    | sed -n 's/.*"path":"\([^"]*\)".*/\1/p' | head -n1 || true
}
storage_accepts_move() { # dir-Storage auf DEMSELBEN Dateisystem wie der Download-Cache? -> Image per mv statt Copy
  local d
  [ "$(storage_type_of "$1")" = "dir" ] || return 1
  d="$(storage_dir_path "$1")"
  [ -n "$d" ] && [ -d "$d" ] || return 1
  [ "$(stat -c%d "$TMPDIR_WORK" 2>/dev/null || echo x)" = "$(stat -c%d "$d" 2>/dev/null || echo y)" ]
}
storage_fits_image() { # storage_fits_image <storage> <need_kib> – images-Content + genug Platz (oder Move-Fast-Path)
  local s="$1" need="$2" free
  storage_supports_images "$s" || return 1
  free="$(storage_available_kib "$s" || true)"
  [ -n "$free" ] || return 1
  if storage_accepts_move "$s"; then
    # Image liegt auf demselben Dateisystem und wird per mv in die Storage verschoben
    # (kein zweiter 7-GB-Copy) – nur etwas Puffer für efidisk/System reicht.
    [ "$free" -ge 524288 ]   # 512 MB
  else
    [ "$free" -ge "$need" ]
  fi
}
storage_candidates_images() { # aktive Storages mit images-Content, Wunschreihenfolge zuerst
  local all pref
  all="$(pvesm status --content images 2>/dev/null | awk 'NR>1 && $3=="active" {print $1}' || true)"
  for pref in local-lvm local-zfs local; do
    if printf '%s\n' "$all" | grep -qx "$pref"; then printf '%s\n' "$pref"; fi
  done
  printf '%s\n' "$all" | grep -vxE 'local-lvm|local-zfs|local' || true
  return 0
}
kib_to_gib() { # kib_to_gib <kib> – lesbare GiB-Angabe
  awk -v k="${1:-}" 'BEGIN { if (k == "" || k+0 <= 0) printf "?"; else printf "%.1f", k/1048576 }'
}
free_kib_of() { # free_kib_of <pfad> – freie KiB auf dem Dateisystem des Pfads
  df -Pk "$1" 2>/dev/null | awk 'NR==2 {print $4}' || true
}
raw_size_of() { stat -c%s "$1" 2>/dev/null || echo 0; }
zip_raw_size() { # zip_raw_size <zip> – unkomprimierte Größe des Image-Eintrags in Bytes (leer = unbekannt)
  unzip -l "$1" 2>/dev/null | awk '$4 ~ /\.(bin|img|raw)$/ {print $1; exit}' || true
}
xz_raw_size() { # xz_raw_size <xz> – unkomprimierte Größe in Bytes (leer = unbekannt)
  xz --robot --list "$1" 2>/dev/null | awk -F'\t' '$1=="file" {print $5; exit}' || true
}
check_storage_space() { # check_storage_space <raw-datei> – schützt Thin-Pools vor 100 %; setzt bei Auto ggf. STORAGE um
  local raw_file="$1" bytes need_kib free_kib cand picked="" list
  bytes="$(raw_size_of "$raw_file")"
  if [ "${bytes:-0}" -le 0 ]; then
    warn "Image-Größe nicht ermittelbar – Platzprüfung übersprungen."
    return 0
  fi
  need_kib=$(( (bytes + 1023) / 1024 ))
  need_kib=$(( need_kib + need_kib / 20 ))   # 5 % Puffer für Metadaten/Rundung
  if [ "${FORCE:-0}" = "1" ]; then
    warn "Platzprüfung per FORCE=1 übersprungen – Achtung: Storage kann vollaufen (Thin-Pool!), Risiko liegt bei dir."
    return 0
  fi
  free_kib="$(storage_available_kib "$STORAGE" || true)"
  if storage_fits_image "$STORAGE" "$need_kib"; then
    if storage_accepts_move "$STORAGE"; then
      log "Platzprüfung: $STORAGE (dir, gleiches Dateisystem) – entpacktes Image wird per mv übernommen (kein Zweit-Copy), frei: $(kib_to_gib "$free_kib") GB – ok."
    else
      log "Platzprüfung: $STORAGE hat $(kib_to_gib "$free_kib") GB frei, Image braucht $(kib_to_gib "$need_kib") GB – ok."
    fi
    return 0
  fi
  if [ "${STORAGE_AUTO:-0}" = "1" ]; then
    while IFS= read -r cand; do
      [ -n "$cand" ] || continue
      [ "$cand" = "$STORAGE" ] && continue
      if storage_fits_image "$cand" "$need_kib"; then
        picked="$cand"; break
      fi
    done <<< "$(storage_candidates_images)"
    if [ -n "$picked" ]; then
      warn "Storage '$STORAGE' hat zu wenig Platz (frei: $(kib_to_gib "$(storage_available_kib "$STORAGE" || true)") GB, Image braucht $(kib_to_gib "$need_kib") GB) – weiche automatisch auf '$picked' aus."
      STORAGE="$picked"
      if storage_accepts_move "$picked"; then
        log "Storage (Auto-Auswahl nach Platzprüfung): $picked (Move-Modus, gleiches Dateisystem – kein Zweit-Copy)"
      else
        log "Storage (Auto-Auswahl nach Platzprüfung): $picked"
      fi
      return 0
    fi
  fi
  echo "[XX] Ziel-Storage '$STORAGE' kann das Image nicht aufnehmen: Image braucht $(kib_to_gib "$need_kib") GB, frei sind $(kib_to_gib "$(storage_available_kib "$STORAGE" || true)") GB ($(storage_type_of "$STORAGE" || echo '?'))." | tee -a "$LOG" >&2
  list="$(storage_candidates_images || true)"
  if [ -n "$list" ]; then
    echo "  Aktive Storages mit images-Content:" | tee -a "$LOG" >&2
    while IFS= read -r cand; do
      [ -n "$cand" ] || continue
      printf '    %-14s %-8s frei: %6s GB\n' "$cand" "$(storage_type_of "$cand")" "$(kib_to_gib "$(storage_available_kib "$cand" || true)")" | tee -a "$LOG" >&2
    done <<< "$list"
  else
    echo "  Keine aktive Storage mit images-Content gefunden (z. B. hat 'local' oft nur iso/vztmpl/backup)." | tee -a "$LOG" >&2
  fi
  echo "  Abhilfe:" | tee -a "$LOG" >&2
  echo "    - Thin-Pool entlasten (alte/gestoppte VMs & LXCs prüfen, qm destroy <id> --purge)" | tee -a "$LOG" >&2
  echo "    - anderes Storage mit genug Platz wählen: --storage <name>" | tee -a "$LOG" >&2
  echo "    - images-Content bei einer Dir-Storage aktivieren (z. B. local) und dort installieren" | tee -a "$LOG" >&2
  echo "    - Notfall (auf eigenes Risiko, kann den Thin-Pool füllen): FORCE=1 ..." | tee -a "$LOG" >&2
  exit 1
}

usage() { cat <<'EOF'
FygoOS (ehem. FydeOS) als VM auf Proxmox VE – Einzeiler-Installer.

Einzeiler (auf dem Proxmox-Host als root):
  bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/FygoOS-Proxmox/main/install/fygoos.sh)"

Lokal (Repo geklont):
  bash fygoos.sh --variant iris --vmid 200 --cores 4 --memory 8192 --disk 32 \
       --storage local-lvm --bridge vmbr0 --nic e1000

ENV oder Flags (gleichwertig; ENV schlägt Default, Flags schlagen ENV):
  VMID=200 CORES=4 RAM=8192 DISK=32 bash fygoos.sh
  bash fygoos.sh --boot-disk virtio --bios seabios   # alternativen Boot-Pfad testen
  bash fygoos.sh --image-url https://.../eigenes.img.xz   # eigene URL schlägt --variant immer
  VARIANT=apu bash fygoos.sh                         # auto erkennt sonst per lscpu

Steuerung:
  --yes                keine Rückfragen (unattended, Defaults/ENV/Flags)
  --dry-run            zeigt nur qm-Befehle, ändert nichts
  --debug              bash -x-Trace, Log unter /tmp/fygoos-install-*.log
  --no-start|--manual  nur VM hinstellen, Start + Konsole manuell
  --serial-console     Kernel-Log auf seriell (lesen per "qm terminal VMID"; Standard: an, per SERIAL_CONSOLE=0 aus)
  --headless           Server-Modus: VGA=none + serielle Konsole
  --no-grub-tweak      ESP/grub.cfg unverändert lassen (Default: nomodeset aktiv)
  --doctor             bestehende VM nur diagnostizieren (braucht --vmid; prüft RAM/efidisk/
                       serial0/ESP-Patches, liest Kernel-Log seriell, gibt Fix-Befehle aus)
  --fix                nur mit --doctor: gefundene Probleme automatisch beheben
  --force              Storage-Platzprüfung überspringen (Achtung: voller Thin-Pool möglich)
  -h|--help            diese Hilfe

Ohne --yes fragt das Script bei TTY zu Beginn ab (VMID, Name, Kerne, RAM, Disk,
Storage, Bridge, Variante, NIC – Community-Scripts-Stil, Enter = Default).
EOF
}

need_value() { # need_value <flag> <verbleibende $#> – verhindert "unbound variable" bei Flag ohne Wert
  if [ "${2:-0}" -lt 2 ]; then
    echo "[XX] Flag $1 braucht einen Wert (siehe --help)." >&2
    exit 2
  fi
}

while [ $# -gt 0 ]; do
  case "$1" in
    --vmid) need_value "$1" "$#"; VMID="$2"; shift 2;;
    --name) need_value "$1" "$#"; NAME="$2"; shift 2;;
    --cores) need_value "$1" "$#"; CORES="$2"; shift 2;;
    --memory|--ram) need_value "$1" "$#"; RAM="$2"; shift 2;;
    --disk) need_value "$1" "$#"; DISK="$2"; shift 2;;
    --storage) need_value "$1" "$#"; STORAGE="$2"; shift 2;;
    --bridge) need_value "$1" "$#"; BRIDGE="$2"; shift 2;;
    --nic) need_value "$1" "$#"; NIC="$2"; shift 2;;
    --variant) need_value "$1" "$#"; VARIANT="$2"; shift 2;;
    --bios) need_value "$1" "$#"; BIOS="$2"; shift 2;;
    --boot-disk) need_value "$1" "$#"; BOOT_DISK="$2"; shift 2;;
    --image-url) need_value "$1" "$#"; IMAGE_URL="$2"; shift 2;;
    --cpu) need_value "$1" "$#"; CPU_TYPE="$2"; shift 2;;
    --vga) need_value "$1" "$#"; VGA="$2"; shift 2;;
    --grub-tweak) GRUB_TWEAK="1"; shift;;
    --no-grub-tweak) GRUB_TWEAK="0"; shift;;
    --serial-console) SERIAL_CONSOLE="1"; shift;;
    --headless) HEADLESS="1"; shift;;
    --no-start|--manual) START="0"; shift;;   # nur VM hinstellen, Start + Konsole manuell (wie PBS --manual)
    --dry-run) DRY_RUN="1"; shift;;
    --doctor) DOCTOR="1"; shift;;
    --fix) FIX="1"; shift;;
    --force) FORCE="1"; shift;;
    --yes|-y) YES="1"; shift;;
    --debug) DEBUG="1"; set -x; shift;;
    -h|--help) usage; exit 0;;
    *) echo "[XX] Unbekanntes Flag: $1 (siehe --help)" >&2; exit 2;;
  esac
done

if [ "${FIX:-0}" = "1" ] && [ "${DOCTOR:-0}" != "1" ]; then
  echo "[XX] --fix wirkt nur zusammen mit --doctor (siehe --help)." >&2
  exit 2
fi

if [ "${DEBUG:-0}" = "1" ]; then set -x; fi

[ "$(id -u)" = "0" ] || { echo "[XX] Bitte als root auf dem Proxmox-Host ausführen." >&2; exit 1; }
command -v qm >/dev/null || { echo "[XX] 'qm' nicht gefunden – kein Proxmox-Host?" >&2; exit 1; }
command -v pvesh >/dev/null || { echo "[XX] 'pvesh' nicht gefunden – kein Proxmox-Host?" >&2; exit 1; }
command -v pvesm >/dev/null || { echo "[XX] 'pvesm' nicht gefunden." >&2; exit 1; }
command -v curl >/dev/null || command -v wget >/dev/null || {
  ensure_pkg curl curl || { echo "[XX] Weder curl noch wget vorhanden und curl ließ sich nicht installieren (apt install curl)." >&2; exit 1; }
}
command -v xz >/dev/null || {
  ensure_pkg xz xz-utils || { echo "[XX] 'xz' fehlt und ließ sich nicht installieren (apt install xz-utils)." >&2; exit 1; }
}
# GRUB-/Serial-Tweak brauchen kpartx (multipath-tools) – früh sicherstellen, damit nicht
# erst nach dem Disk-Import der Tweak übersprungen wird und die VM im Grafik-Hänger landet.
if [ "${GRUB_TWEAK:-1}" = "1" ] || [ "${SERIAL_CONSOLE:-0}" = "1" ]; then
  if ! ensure_pkg kpartx multipath-tools; then
    if [ "$DRY_RUN" = "1" ]; then
      : # ensure_pkg hat oben bereits gewarnt – Dry-Run läuft ohne Installation weiter
    elif [ "${DOCTOR:-0}" = "1" ]; then
      warn "kpartx fehlt (Installation fehlgeschlagen) – Doctor prüft nur die Config-Teile."
    else
      echo "[XX] 'kpartx' fehlt und konnte nicht automatisch installiert werden (apt install multipath-tools)." >&2
      echo "[XX] Ohne kpartx können ESP/grub.cfg und syslinux nicht gepatcht werden – Abbruch vor der VM-Erstellung." >&2
      exit 1
    fi
  fi
fi

# ---------- Diagnose: Kernel-Log seriell auswerten (Doctor + Boot-Watch) ----------
find_esp_map() { # find_esp_map <disk-device> – ESP gerätespezifisch über kpartx finden
  # NICHT global per blkid greppen: Host-ESP oder fremde VM-Partitionen würden sonst fälschlich getroffen.
  # Stufe 1: PARTLABEL der Platte (EFI-SYSTEM / EFI System / ESP).
  # Stufe 2 (Fallback): erste FAT-Partition DIESER Platte – die ESP ist per Spec FAT32;
  #   der Aufrufer mountet sie danach und verifiziert per grub.cfg-Suche, bevor gepatcht wird.
  local disk="$1" map dev label type maps first_vfat=""
  maps="$(kpartx -l "$disk" 2>/dev/null | awk '{print $1}' || true)"
  while IFS= read -r map; do
    [ -n "$map" ] || continue
    dev="/dev/mapper/$map"
    [ -e "$dev" ] || continue
    label="$(blkid -p -o value -s PARTLABEL "$dev" 2>/dev/null || true)"
    case "${label,,}" in
      efi-system|'efi system'|esp) printf '%s\n' "$dev"; return 0 ;;
    esac
    if [ -z "$first_vfat" ]; then
      type="$(blkid -p -o value -s TYPE "$dev" 2>/dev/null || true)"
      case "${type,,}" in vfat) first_vfat="$dev" ;; esac
    fi
  done <<< "$maps"
  if [ -n "$first_vfat" ]; then
    printf '%s\n' "$first_vfat"
    return 0
  fi
  return 1
}

describe_partitions() { # describe_partitions <disk-device> – Diagnose: Label+Typ jeder Partition (fürs Paste)
  local disk="$1" map dev label type maps
  maps="$(kpartx -l "$disk" 2>/dev/null | awk '{print $1}' || true)"
  while IFS= read -r map; do
    [ -n "$map" ] || continue
    dev="/dev/mapper/$map"
    label="$(blkid -p -o value -s PARTLABEL "$dev" 2>/dev/null || true)"
    type="$(blkid -p -o value -s TYPE "$dev" 2>/dev/null || true)"
    printf '     %s: PARTLABEL="%s" TYPE=%s\n' "$dev" "${label:-<keine>}" "${type:-<keine>}"
  done <<< "$maps"
}

capture_serial() { # capture_serial <VMID> <sekunden> – Kernel-Log in $BOOT_LOG + ins Logfile
  local _vmid="$1" _secs="${2:-45}" _sock
  # QEMU legt den Serial-Socket als <vmid>.serial0 an (nicht .serial); ältere PVE: .serial.
  _sock="/var/run/qemu-server/${_vmid}.serial0"
  [ -S "$_sock" ] || _sock="/var/run/qemu-server/${_vmid}.serial"
  if [ -S "$_sock" ]; then
    # -u = nur Socket->stdout lesen: mit 'socat -' schließt EOF auf stdin (Pipe/nohup)
    # die Verbindung sofort und QEMU verwirft die Boot-Ausgabe.
    BOOT_LOG="$(timeout "$_secs" socat -u "UNIX-CONNECT:$_sock" - 2>/dev/null || true)"
  else
    BOOT_LOG=""
  fi
  printf '%s\n' "${BOOT_LOG:-}" >>"$LOG" 2>/dev/null || true
}

CAPTURE_PID=""
capture_start() { # capture_start <VMID> <sekunden> – Hintergrund-Capture ab jetzt (Socket entsteht erst beim Start)
  # WICHTIG: vor 'qm start' aufrufen – nachträglich verbundenes socat verpasst die Boot-Zeilen (kein Puffer).
  local _vmid="$1" _secs="${2:-60}"
  CAPTURE_TMP="$(mktemp /tmp/fygoos-serial.XXXXXX)"
  (
    _sock="/var/run/qemu-server/${_vmid}.serial0"
    _end=$((SECONDS + _secs))
    while [ "$SECONDS" -lt "$_end" ]; do
      if [ ! -S "$_sock" ] && [ -S "/var/run/qemu-server/${_vmid}.serial" ]; then
        _sock="/var/run/qemu-server/${_vmid}.serial"
      fi
      if [ -S "$_sock" ]; then
        _left=$(( _end - SECONDS )); [ "$_left" -gt 0 ] || _left=1
        timeout "$_left" socat -u "UNIX-CONNECT:$_sock" - >>"$CAPTURE_TMP" 2>/dev/null || true
        [ "$SECONDS" -lt "$_end" ] && sleep 0.5
      else
        sleep 0.2
      fi
    done
  ) &
  CAPTURE_PID=$!
}
capture_collect() { # capture_collect [wait|now] – Ergebnis in $BOOT_LOG; "now" bricht das Warten ab
  [ -n "${CAPTURE_PID:-}" ] || { BOOT_LOG=""; return 0; }
  if [ "${1:-wait}" = "now" ]; then
    kill "$CAPTURE_PID" >/dev/null 2>&1 || true
  fi
  wait "$CAPTURE_PID" 2>/dev/null || true
  BOOT_LOG="$(cat "$CAPTURE_TMP" 2>/dev/null || true)"
  printf '%s\n' "${BOOT_LOG:-}" >>"$LOG" 2>/dev/null || true
  rm -f "$CAPTURE_TMP" 2>/dev/null || true
  CAPTURE_PID=""
}

SERIAL_ARGS="console=tty0 console=ttyS0,115200n8"
EARLYCON_ARGS="earlycon=uart,io,0x3f8,115200n8"

patch_grub_console() { # patch_grub_console <grub.cfg> – console=tty0+ttyS0 verifiziert eintragen; 0 = danach vorhanden
  local f="$1"
  grep -q 'console=ttyS0' "$f" 2>/dev/null && return 0
  sed -i "/root=/s/\$/ $SERIAL_ARGS/" "$f" 2>>"$LOG" || return 1
  grep -q 'console=ttyS0' "$f" 2>/dev/null && return 0
  # Manche grub.cfg führen Kernel-Parameter ohne root= auf der linux-Zeile
  sed -i "/^[[:space:]]*linuxefi\\?[[:space:]]/s/\$/ $SERIAL_ARGS/" "$f" 2>>"$LOG" || return 1
  grep -q 'console=ttyS0' "$f" 2>/dev/null
}

patch_grub_earlycon() { # patch_grub_earlycon <grub.cfg> – earlycon an console=ttyS0-Zeilen (sonst ist qm terminal stumm)
  local f="$1"
  grep -q 'earlycon=' "$f" 2>/dev/null && return 0
  sed -i "/console=ttyS0/s/\$/ $EARLYCON_ARGS/" "$f" 2>>"$LOG" || return 1
  grep -q 'earlycon=' "$f" 2>/dev/null
}

serial_verdict() { # $1=VMID  $2=Volid der Bootdisk  $3=Boot-Device (sata0|virtio0|scsi0)
  local vmid="$1" volid="${2:-<volid>}" bootdev="${3:-sata0}" alt_dev="virtio0"
  [ "$bootdev" = "virtio0" ] && alt_dev="scsi0"
  [ "$bootdev" = "scsi0" ] && alt_dev="virtio0"
  local esc clean klog
  esc="$(printf '\033')"
  # ANSI-Sequenzen entfernen und OVMF-Firmware-Zeilen von echtem Kernel-Log trennen:
  # OVMF schreibt BdsDxe/Startup-Prompt auf denselben seriellen Port – das ist kein Kernel.
  clean="$(printf '%s\n' "${BOOT_LOG:-}" | sed -e "s/${esc}\[[0-9;?]*[A-Za-z]//g" -e 's/\r//g' | tr -d '\000' || true)"
  klog="$(printf '%s\n' "$clean" | grep -avE 'BdsDxe|OVMF|EDK II|UEFI|Shell\.efi|Press ESC|Bds' || true)"
  echo ""
  echo "  ── Kernel-Log-Analyse (seriell) ──"
  if [ -z "${clean//[[:space:]]/}" ] || [ -z "${klog//[[:space:]]/}" ]; then
    warn "Serielle Konsole liefert nur OVMF-Firmware-Zeilen oder bleibt stumm – kein Kernel-Log."
    echo "     Stumm heißt bei FydeOS-v23-PC-Images NICHT automatisch Boot-Hänger: besonders der"
    echo "     slim-Kernel hat keine eingebaute 8250-Serienkonsole/earlycon – der Socket bleibt leer,"
    echo "     die VM kann trotzdem bis zum Desktop booten."
    echo "     Besser prüfen: Disk-Aktivität (STATE-Beschreibung), ARP/DHCP (qm config $vmid | grep net0;"
    echo "     ip neigh), noVNC (bei iris/apu Kernel-Log; ohne GPU-Passthrough nur OVMF-Splash) und:"
    echo "       bash fygoos.sh --doctor --vmid $vmid --fix"
    echo "     Echter früher Hänger (iris/apu: gar kein Log trotz console=ttyS0+earlycon in grub.cfg) –"
    echo "     dann Bootdisk auf den anderen Controller legen (aktuell: $bootdev):"
    echo "       qm shutdown $vmid && qm wait $vmid --timeout 30"
    echo "       qm set $vmid --delete $bootdev"
    echo "       qm set $vmid --${alt_dev} $volid && qm set $vmid --boot order=${alt_dev} && qm start $vmid"
  elif printf '%s' "$klog" | grep -q 'Waiting for root device'; then
    warn "Kernel hängt: 'Waiting for root device'."
    if printf '%s' "$klog" | grep -qE '\[(sd|vd|nvme)[a-z0-9]+\]'; then
      echo "     Platte wurde als Block-Device erkannt, aber root=PARTUUID passt nicht -> Image/Partition verdächtig."
      echo "     Forum-bewährter Ausweg: v18-.img.xz von https://fydeos.io/download/ laden, nach /var/tmp kopieren,"
      echo "     neu installieren mit IMAGE_URL=file:///var/tmp/<datei>.img.xz VARIANT=iris"
    else
      echo "     KEINE Block-Device-Zeile ([sdX]/[vdX]/[nvme…]) im Log: der Kernel sieht die Platte nicht -> Controller wechseln:"
      echo "       qm shutdown $vmid && qm wait $vmid --timeout 30"
      echo "       qm set $vmid --delete $bootdev"
      echo "       qm set $vmid --${alt_dev} $volid && qm set $vmid --boot order=${alt_dev} && qm start $vmid"
    fi
  elif printf '%s' "$klog" | grep -qiE 'Kernel panic|not syncing'; then
    warn "Kernel panic – die letzten Zeilen nennen die Ursache:"
    printf '%s\n' "$klog" | tail -15 | sed 's/^/     /'
    if printf '%s' "$klog" | grep -qiE 'invalid opcode|illegal instruction'; then
      echo "     CPU-Befehlssatz passt nicht zum Image (typisch: AVX fehlt, z. B. Celeron J4105 mit iris-Image)."
      echo "     Fix: Neuinstallation mit VARIANT=slim (auto wählt slim bei CPUs ohne AVX)."
    fi
  elif printf '%s' "$klog" | grep -qiE 'Welcome to|login|fydeos|chrome|startup'; then
    ok "Boot sieht lebendig aus – erster Boot dauert Minuten (noVNC nur mit GPU-Passthrough sinnvoll)."
  else
    log "Muster nicht eindeutig – letzte 15 Zeilen (Voll-Log: $LOG):"
    printf '%s\n' "$klog" | tail -15 | sed 's/^/     /'
  fi
}

doctor() {
  local vmid="${VMID:-}" conf mem bootdev volid path esp_map mnt grubcfg running fixes=0
  if [ -z "$vmid" ]; then
    vmid="$(qm list 2>/dev/null | awk -v n="$NAME" '$2==n {print $1; exit}' || true)"
    [ -n "$vmid" ] && log "VM mit Name '$NAME' gefunden: $vmid"
  fi
  [ -n "$vmid" ] || { echo "[XX] --doctor: bitte --vmid <ID> angeben (oder per --name <name> suchen lassen)." >&2; exit 1; }
  qm status "$vmid" >/dev/null 2>&1 || { echo "[XX] VM $vmid existiert nicht (qm list)." >&2; exit 1; }
  # --fix repariert ESP/Config: niemals auf einer laufenden VM mounten/patchen (Korruptionsgefahr)
  if [ "$FIX" = "1" ] && [ "$(qm status "$vmid" 2>/dev/null | awk '/status:/ {print $2}')" = "running" ]; then
    log "Doctor --fix: stoppe VM $vmid für sichere Reparatur (wird am Ende neu gestartet) ..."
    qm stop "$vmid" >/dev/null 2>&1 || warn "qm stop meldete einen Fehler – ESP-Reparatur trotzdem nur auf gestoppter VM fortsetzen, falls nötig."
    qm wait "$vmid" --timeout 30 >/dev/null 2>&1 || true
  fi
  conf="$(qm config "$vmid")"
  echo ""
  echo "════════════ FygoOS Doctor – VM $vmid ════════════"
  mem="$(printf '%s\n' "$conf" | awk '/^memory:/ {print $2}')"
  if [ "${mem:-0}" -ge 8192 ] 2>/dev/null; then
    ok "memory=${mem} MB (>=8192)."
  else
    warn "memory=${mem:-?} MB < 8192 (Forum: darunter Reboot-Loops/Hänger)."
    if [ "$FIX" = "1" ]; then
      if qm set "$vmid" --memory 8192 >/dev/null 2>&1; then ok "FIX: memory=8192 gesetzt."; fixes=$((fixes+1)); else warn "FIX memory fehlgeschlagen."; fi
    fi
  fi
  if printf '%s\n' "$conf" | grep -q '^efidisk0:'; then
    if printf '%s\n' "$conf" | grep '^efidisk0:' | grep -q 'pre-enrolled-keys=0'; then
      ok "efidisk0 ohne Secure-Boot-Keys (pre-enrolled-keys=0)."
    else
      warn "efidisk0 MIT Secure-Boot-Keys – OVMF kann den unsignierten FydeOS-GRUB ablehnen ('No bootable device')."
      local _efi_storage
      _efi_storage="$(printf '%s\n' "$conf" | sed -n 's/^efidisk0: *\([^:]*\).*/\1/p' | head -n1)"
      [ -n "${_efi_storage:-}" ] || _efi_storage="<storage>"
      echo "     Fix (Boot-Einträge im NVRAM gehen verloren, Platte bleibt):"
      echo "       qm stop $vmid && qm set $vmid --delete efidisk0"
      echo "       qm set $vmid --efidisk0 ${_efi_storage}:1,pre-enrolled-keys=0 && qm start $vmid"
    fi
  else
    warn "kein efidisk0 (BIOS=seabios?) – OVMF-Pfad nicht aktiv."
  fi
  if printf '%s\n' "$conf" | grep -q '^serial0:'; then
    ok "serial0 vorhanden (Kernel-Log per 'qm terminal $vmid')."
  else
    warn "serial0 fehlt – 'qm terminal' ohne Funktion."
    if [ "$FIX" = "1" ]; then
      if qm set "$vmid" --serial0 socket >/dev/null 2>&1; then ok "FIX: serial0=socket gesetzt."; fixes=$((fixes+1)); else warn "FIX serial0 fehlgeschlagen."; fi
    fi
  fi
  # Bootdisk bevorzugt aus der Boot-Order bestimmen (nicht die erstbeste Disk-Zeile)
  bootdev=""
  local _boot_cand
  _boot_cand="$(printf '%s\n' "$conf" | sed -n 's/^boot: *order=\([^, ]*\).*/\1/p' | head -n1)"
  if [ -n "${_boot_cand:-}" ] && printf '%s\n' "$conf" | grep -q "^${_boot_cand}:"; then
    bootdev="$_boot_cand"
  else
    bootdev="$(printf '%s\n' "$conf" | awk -F: '/^(sata0|virtio0|scsi0):/ {print $1; exit}')"
  fi
  volid=""
  [ -n "$bootdev" ] && volid="$(printf '%s\n' "$conf" | sed -n "s/^${bootdev}: *//p" | head -n1 | cut -d, -f1)"
  if [ -n "$volid" ]; then
    path="$(pvesm path "$volid" 2>/dev/null || true)"
    if [ -n "$path" ] && [ -e "$path" ] && command -v kpartx >/dev/null; then
      if kpartx -av "$path" >>"$LOG" 2>&1; then
        sleep 1
        esp_map="$(find_esp_map "$path" || true)"
        if [ -n "$esp_map" ]; then
          mnt="$TMPDIR_WORK/doctor-esp"; mkdir -p "$mnt"
          umount "$mnt" >/dev/null 2>&1 || true
          local _mnt_opts="rw"
          # Laufende VM nur lesend einhängen (Diagnose ohne --fix darf die Live-Platte nicht anfassen)
          [ "$(qm status "$vmid" 2>/dev/null | awk '/status:/ {print $2}')" = "running" ] && _mnt_opts="ro"
          if mount -o "$_mnt_opts" "$esp_map" "$mnt" 2>>"$LOG"; then
            grubcfg="$(find "$mnt" -ipath '*efi/boot/grub.cfg' 2>/dev/null | head -n1 || true)"
            if [ -n "$grubcfg" ] && [ -f "$grubcfg" ]; then
              if grep -q nomodeset "$grubcfg" 2>/dev/null; then
                ok "grub.cfg: nomodeset aktiv."
              else
                warn "grub.cfg: nomodeset FEHLT – das ist der bekannte Grafik-Init-Hänger unter QEMU!"
                if [ "$FIX" = "1" ]; then
                  cp -n "$grubcfg" "$grubcfg.orig" 2>>"$LOG" || true
                  sed -i 's/i915\.modeset=1/i915.modeset=0 nomodeset/' "$grubcfg" 2>>"$LOG" || true
                  if grep -q nomodeset "$grubcfg" 2>/dev/null; then
                    ok "FIX: nomodeset nachgetragen (Backup grub.cfg.orig, verifiziert)."; fixes=$((fixes+1))
                  else
                    warn "FIX nomodeset NICHT wirksam – kein i915.modeset=1 in der grub.cfg gefunden (sed ohne Treffer). Kernel-Zeilen manuell prüfen."
                  fi
                fi
              fi
              if grep -q 'console=ttyS0' "$grubcfg" 2>/dev/null; then
                if grep -q 'console=tty0' "$grubcfg" 2>/dev/null; then
                  ok "grub.cfg: Kernel-Log auf tty0 UND seriell (tty0+ttyS0)."
                else
                  warn "grub.cfg: nur console=ttyS0 -> tty0-Ausgabe fehlt (Kernel-Log erscheint dann nur seriell, nicht auf der Grafik-Konsole)."
                  if [ "$FIX" = "1" ]; then
                    if sed -i 's/console=ttyS0/console=tty0 console=ttyS0/' "$grubcfg" 2>>"$LOG"; then
                      ok "FIX: console=tty0 ergänzt – Kernel-Log jetzt auch auf tty0."; fixes=$((fixes+1))
                    else
                      warn "FIX console=tty0 fehlgeschlagen."
                    fi
                  fi
                fi
              else
                warn "grub.cfg: kein console=ttyS0 – Kernel-Log nur auf tty0 (bzw. gar nicht ohne DRM-Treiber)."
                if [ "$FIX" = "1" ]; then
                  if patch_grub_console "$grubcfg"; then
                    ok "FIX: console=tty0+ttyS0 ergänzt (Log auf tty0 UND per qm terminal, verifiziert)."; fixes=$((fixes+1))
                  else
                    warn "FIX console NICHT wirksam – keine root=/linux-Zeile in der grub.cfg getroffen. Datei manuell prüfen."
                  fi
                fi
              fi
              # earlycon nötig: der FydeOS-Kernel hat keine 8250-Konsole – ohne earlycon bleibt qm terminal stumm
              if grep -q 'console=ttyS0' "$grubcfg" 2>/dev/null && ! grep -q 'earlycon=' "$grubcfg" 2>/dev/null; then
                warn "grub.cfg: kein earlycon – 'qm terminal' bleibt auf diesem Kernel stumm."
                if [ "$FIX" = "1" ]; then
                  if patch_grub_earlycon "$grubcfg"; then
                    ok "FIX: earlycon ergänzt (Kernel-Log per qm terminal lesbar, verifiziert)."; fixes=$((fixes+1))
                  else
                    warn "FIX earlycon fehlgeschlagen."
                  fi
                fi
              fi
            else
              warn "efi/boot/grub.cfg auf der ESP nicht gefunden – Layout manuell prüfen:"
              echo "       kpartx -av $path && blkid | grep -i efi"
            fi
            # syslinux-Pfad (MBR-SeaBIOS; manche Images booten auch unter OVMF darüber)
            local _nsys=0 _nser=0 _scfg
            for _scfg in "$mnt"/syslinux/*.cfg "$mnt"/syslinux.cfg; do
              [ -f "$_scfg" ] || continue
              if grep -q "i915.modeset=1" "$_scfg" 2>/dev/null; then
                if [ "$FIX" = "1" ]; then
                  cp -n "$_scfg" "$_scfg.orig" 2>>"$LOG" || true
                  if sed -i 's/i915\.modeset=1/i915.modeset=0 nomodeset/' "$_scfg" 2>>"$LOG" && grep -q nomodeset "$_scfg" 2>/dev/null; then
                    _nsys=$((_nsys+1)); fixes=$((fixes+1))
                  fi
                else
                  warn "syslinux: i915.modeset=1 aktiv in $(basename "$_scfg") – nomodeset fehlt (Fix: --doctor --fix)."
                fi
              fi
              if grep -qE '^[[:space:]]*append ' "$_scfg" 2>/dev/null; then
                if ! grep -q 'console=ttyS0' "$_scfg" 2>/dev/null; then
                  if [ "$FIX" = "1" ]; then
                    cp -n "$_scfg" "$_scfg.orig" 2>>"$LOG" || true
                    if sed -i 's/^\([[:space:]]*append .*\)/\1 console=tty0 console=ttyS0,115200n8/' "$_scfg" 2>>"$LOG" && grep -q 'console=ttyS0' "$_scfg" 2>/dev/null; then
                      _nser=$((_nser+1)); fixes=$((fixes+1))
                    fi
                  fi
                elif ! grep -q 'console=tty0' "$_scfg" 2>/dev/null; then
                  if [ "$FIX" = "1" ]; then
                    if sed -i 's/console=ttyS0/console=tty0 console=ttyS0/' "$_scfg" 2>>"$LOG" && grep -q 'console=tty0' "$_scfg" 2>/dev/null; then
                      _nser=$((_nser+1)); fixes=$((fixes+1))
                    fi
                  fi
                fi
              fi
            done
            if [ "$_nsys" -gt 0 ] || [ "$_nser" -gt 0 ]; then
              ok "syslinux: nomodeset in ${_nsys} cfg, console in ${_nser} cfg nachgetragen (verifiziert)."
            fi
            umount "$mnt" 2>>"$LOG" || true
          else
            warn "ESP-Mount fehlgeschlagen ($esp_map)."
          fi
        else
          warn "ESP auf dieser Platte nicht gefunden (PARTLABEL + FAT geprüft) – Partitionsliste der Platte:"
          describe_partitions "$path"
        fi
        kpartx -d "$path" >>"$LOG" 2>&1 || true
      else
        warn "kpartx-Mapping fehlgeschlagen ($path)."
      fi
    else
      warn "Bootdisk nicht prüfbar (Pfad nicht auflösbar oder kpartx fehlt): $volid"
    fi
  else
    warn "Keine Bootdisk (sata0/virtio0/scsi0) in der Config gefunden."
  fi
  # Gepatchte ESP/Config greift erst nach Neustart – laufende VM einmal durchstarten.
  # Capture wird VOR dem Start geöffnet, sonst sind die Boot-Zeilen schon verworfen.
  if [ "$FIX" = "1" ] && [ "${fixes:-0}" -ge 1 ]; then
    if [ "$(qm status "$vmid" 2>/dev/null | awk '/status:/ {print $2}')" = "running" ]; then
      log "Fixes angewendet ($fixes) – Neustart der VM, damit die neue Kernel-Config greift ..."
      qm stop "$vmid" >/dev/null 2>&1 || true
      qm wait "$vmid" --timeout 30 >/dev/null 2>&1 || true
      if command -v socat >/dev/null; then capture_start "$vmid" 60; fi
      qm start "$vmid" >/dev/null 2>&1 || warn "qm start nach Fixes fehlgeschlagen."
    fi
  fi
  running="$(qm status "$vmid" 2>/dev/null | awk '/status:/ {print $2}')"
  if [ "$running" = "running" ]; then
    if command -v socat >/dev/null; then
      if [ -n "${CAPTURE_PID:-}" ]; then
        log "VM läuft – werte das Capture seit dem Neustart aus ..."
        capture_collect wait
      else
        log "VM läuft – Capture 45s Kernel-Log von der seriellen Konsole ..."
        capture_serial "$vmid" 45
      fi
      serial_verdict "$vmid" "$volid" "${bootdev:-sata0}"
    else
      warn "socat fehlt (apt install socat) – Kernel-Log manuell: qm terminal $vmid"
    fi
  else
    echo ""
    log "VM steht – Boot-Test: qm start $vmid  (oder Doctor mit --fix startet selbst)"
    if [ "$FIX" = "1" ]; then
      [ -n "${CAPTURE_PID:-}" ] && capture_collect now
      if command -v socat >/dev/null; then capture_start "$vmid" 60; fi
      if qm start "$vmid" >/dev/null 2>&1; then
        if command -v socat >/dev/null; then
          log "Capture läuft seit dem Start – werte 60s Kernel-Log aus ..."
          capture_collect wait
          serial_verdict "$vmid" "$volid" "${bootdev:-sata0}"
        fi
      else
        [ -n "${CAPTURE_PID:-}" ] && capture_collect now
        warn "qm start fehlgeschlagen."
      fi
    fi
  fi
  echo "══════════════════════════════════════════════════"
}

if [ "${DOCTOR:-0}" = "1" ]; then
  ensure_pkg kpartx multipath-tools || true
  ensure_pkg socat socat || true
  doctor
  exit 0
fi
# socat für Boot-Watch (nur Annehmlichkeit, kein Pflicht-Dependency)
if [ "${SERIAL_CONSOLE:-0}" = "1" ] && [ "$DRY_RUN" != "1" ]; then
  ensure_pkg socat socat || warn "socat fehlt – Boot-Watch wird übersprungen (apt install socat)."
fi

# ---------- nächste freie VMID (Default; Kollision wird nach den Prompts geprüft) ----------
vmid_taken() { # VM- UND LXC-IDs teilen sich einen Nummernraum – beide prüfen!
  local cand="$1"
  qm status "$cand" >/dev/null 2>&1 && return 0
  [ -e "/etc/pve/qemu-server/${cand}.conf" ] && return 0
  [ -e "/etc/pve/lxc/${cand}.conf" ] && return 0
  if command -v pct >/dev/null 2>&1; then
    pct status "$cand" >/dev/null 2>&1 && return 0
  fi
  return 1
}
ensure_vmid_free() {
  if vmid_taken "$VMID"; then
    FREE_ID="$(pvesh get /cluster/nextid 2>>"$LOG" || true)"
    if [ -n "${FREE_ID:-}" ] && [ "$FREE_ID" != "$VMID" ] && ! vmid_taken "$FREE_ID"; then
      warn "VMID $VMID belegt (VM oder LXC) – weiche auf freie ID $FREE_ID aus (pvesh)."
      VMID="$FREE_ID"
    else
      for cand in $(seq 100 999); do
        if ! vmid_taken "$cand"; then
          warn "VMID $VMID belegt (VM oder LXC) – weiche auf freie ID $cand aus (Scan)."
          VMID="$cand"
          break
        fi
      done
    fi
  fi
  if vmid_taken "$VMID"; then
    echo "[XX] VMID $VMID ist belegt (VM oder LXC) und keine freie ID gefunden – bitte --vmid <frei> setzen." >&2
    exit 1
  fi
}
resolve_boot_dev() {
  case "$BOOT_DISK" in
    sata) BOOT_DEV="sata0";;
    virtio) BOOT_DEV="virtio0";;
    scsi) BOOT_DEV="scsi0";;
  esac
}
if [ -z "$VMID" ]; then
  if VMID="$(pvesh get /cluster/nextid 2>>"$LOG")"; then
    log "VMID (nächste freie): $VMID"
  else
    warn "pvesh nextid fehlgeschlagen – scanne 100..999."
    VMID=""
    for cand in $(seq 100 999); do
      if ! vmid_taken "$cand"; then
        VMID="$cand"; break
      fi
    done
    [ -n "$VMID" ] || { echo "[XX] Keine freie VMID gefunden." >&2; exit 1; }
  fi
fi

# ---------- Storage Auto-Erkennung ----------
STORAGE_AUTO=0
if [ -z "$STORAGE" ]; then
  STORAGE_AUTO=1
  # Bevorzugt aktive Storages mit images-Content (ohne die kann qm disk import nicht arbeiten).
  STORAGE="$(storage_candidates_images | head -n1 || true)"
  if [ -z "$STORAGE" ]; then
    for cand in local-lvm local-zfs local; do
      if pvesm status --storage "$cand" >/dev/null 2>&1; then STORAGE="$cand"; break; fi
    done
  fi
  if [ -z "$STORAGE" ]; then
    STORAGE="$(pvesm status 2>/dev/null | awk 'NR>1 && $1!="Name" && $1!="" {print $1}' | head -n1)"
  fi
  [ -n "${STORAGE:-}" ] || { echo "[XX] Kein Storage gefunden (pvesm status)." >&2; exit 1; }
  log "Storage (auto): $STORAGE"
fi
pvesm status --storage "$STORAGE" >/dev/null 2>&1 || { echo "[XX] Storage '$STORAGE' existiert nicht (pvesm ls)." >&2; exit 1; }

# ---------- Bridge Auto-Erkennung ----------
if [ -z "$BRIDGE" ]; then
  if ip link show vmbr0 >/dev/null 2>&1; then
    BRIDGE="vmbr0"
  else
    BRIDGE="$(ip -o link show 2>/dev/null | awk -F': ' '{print $2}' | grep -E '^vmbr[0-9]+' | head -n1 || true)"
  fi
  [ -n "${BRIDGE:-}" ] || { echo "[XX] Keine vmbr*-Bridge gefunden." >&2; exit 1; }
  log "Bridge (auto): $BRIDGE"
fi

# ---------- Interaktive Abfrage (Community-Scripts-Stil; --yes zum Überspringen) ----------
ask() { # ask VAR "Fragetext" "Default" – Enter übernimmt Default
  local __var="$1" __prompt="$2" __def="$3" __val
  printf '%s [%s]: ' "$__prompt" "$__def"
  read -r __val || __val=""
  if [ -n "$__val" ]; then printf -v "$__var" '%s' "$__val"; else printf -v "$__var" '%s' "$__def"; fi
}
is_num() { [[ "${1:-}" =~ ^[0-9]+$ ]]; }
if [ "${YES:-0}" != "1" ] && [ -t 0 ]; then
  echo ""
  echo "════════ FygoOS VM – Setup (Enter = Default) ════════"
  if command -v lvs >/dev/null 2>&1; then
    echo "--- Thin-Pools (Data% über ~85% = kritisch, dann lieber NICHT installieren) ---"
    lvs --noheadings -o lv_name,vg_name,data_percent 2>/dev/null | awk 'NF>=3 && $3 ~ /%/ {print "  Pool " $2 "/" $1 ": " $3}' | head -5
    echo "  Bedarf: ${DISK} GB Thin-Volume auf $STORAGE plus ~8 GB Download-Cache in /var/tmp"
  fi
  _d="$VMID"; ask VMID "VMID (nächste freie)" "$VMID"
  [ -n "$VMID" ] || { echo "[XX] VMID erforderlich (Zahl oder Abbruch mit Strg+C)." >&2; exit 1; }
  is_num "$VMID" || { warn "Keine Zahl – nehme $_d."; VMID="$_d"; }
  ensure_vmid_free
  ask NAME "VM-Name" "$NAME"
  _d="$CORES"; ask CORES "vCPU-Kerne (min. 2)" "$CORES"
  is_num "$CORES" || { warn "Keine Zahl – nehme $_d."; CORES="$_d"; }
  _d="$RAM"; ask RAM "RAM in MB (min. 8192, FydeOS-Reboot-Loop darunter)" "$RAM"
  is_num "$RAM" || { warn "Keine Zahl – nehme $_d."; RAM="$_d"; }
  _d="$DISK"; ask DISK "Disk in GB (min. 20, Thin-Pool beachten!)" "$DISK"
  is_num "$DISK" || { warn "Keine Zahl – nehme $_d."; DISK="$_d"; }
  _d="$STORAGE"; ask STORAGE "Storage" "$STORAGE"
  [ "$STORAGE" = "$_d" ] || STORAGE_AUTO=0   # manuell geändert = nicht mehr automatisch umschwenken
  ask BRIDGE "Bridge" "$BRIDGE"
  _d="$VARIANT"; ask VARIANT "Variante (auto|apu|iris|slim|legacy)" "$VARIANT"
  case "$VARIANT" in auto|apu|iris|slim|legacy) ;; *) warn "Unbekannt – nehme $_d."; VARIANT="$_d";; esac
  _d="$NIC"; ask NIC "NIC (e1000|virtio)" "$NIC"
  case "$NIC" in virtio|e1000) ;; *) warn "Unbekannt – nehme $_d."; NIC="$_d";; esac
  _d="$BOOT_DISK"; ask BOOT_DISK "Boot-Disk (sata|virtio|scsi)" "$BOOT_DISK"
  case "$BOOT_DISK" in sata|virtio|scsi) ;; *) warn "Unbekannt – nehme $_d."; BOOT_DISK="$_d";; esac
  _d="$BIOS"; ask BIOS "Firmware (ovmf|seabios)" "$BIOS"
  case "$BIOS" in ovmf|seabios) ;; *) warn "Unbekannt – nehme $_d."; BIOS="$_d";; esac
  _d="$VGA"; ask VGA "Grafik (std|virtio|none|qxl|vmware|cirrus)" "$VGA"
  case "$VGA" in std|virtio|none|qxl|vmware|cirrus) ;; *) warn "Unbekannt – nehme $_d."; VGA="$_d";; esac
  _d="$SERIAL_CONSOLE"; ask SERIAL_CONSOLE "Serielle Kernel-Konsole für Debug (0|1, lesen per: qm terminal VMID)" "$SERIAL_CONSOLE"
  case "$SERIAL_CONSOLE" in 0|1) ;; *) warn "Unbekannt – nehme $_d."; SERIAL_CONSOLE="$_d";; esac
  _d="$HEADLESS"; ask HEADLESS "Headless Server-Modus ohne Desktop (0|1: VGA=none + serielle Konsole, Zugriff per qm terminal/SSH)" "$HEADLESS"
  case "$HEADLESS" in 0|1) ;; *) warn "Unbekannt – nehme $_d."; HEADLESS="$_d";; esac
  echo ""
  echo "  VM $VMID ($NAME): $CORES vCPU ($CPU_TYPE) / $RAM MB / ${DISK}G auf $STORAGE, Bridge $BRIDGE, Variante $VARIANT, NIC $NIC, Boot $BOOT_DISK, FW $BIOS, VGA $VGA, Headless $HEADLESS"
  printf 'Installieren? [J/n]: '
  read -r _go || _go=""
  case "$_go" in n|N|nein|NEIN|no|NO) echo "Abgebrochen – nichts geändert."; exit 0;; esac
  echo ""
fi
ensure_vmid_free
resolve_boot_dev
# Headless Server-Modus: keine Grafikkarte, serielle Konsole als Hauptausgabe
if [ "${HEADLESS:-0}" = "1" ]; then
  VGA="none"
  SERIAL_CONSOLE="1"
  log "Headless-Modus: VGA=none, SERIAL_CONSOLE=1 (Zugriff per 'qm terminal $VMID' bzw. SSH – noVNC bleibt schwarz)."
fi

# Harte Eingabeprüfung (auch nicht-interaktiv) – sonst knallt qm create mit kryptischem Fehler
is_num "$CORES" || { echo "[XX] CORES muss eine Zahl sein ('$CORES')." >&2; exit 1; }
is_num "$RAM" || { echo "[XX] RAM muss eine Zahl in MB sein ('$RAM')." >&2; exit 1; }
is_num "$DISK" || { echo "[XX] DISK muss eine Zahl in GB sein ('$DISK')." >&2; exit 1; }
is_num "$VMID" || { echo "[XX] VMID muss eine Zahl sein ('$VMID') – oder leer für die nächste freie." >&2; exit 1; }
[ -n "${NAME//[[:space:]]/}" ] || { echo "[XX] VM-Name darf nicht leer sein." >&2; exit 1; }
[ -n "$CPU_TYPE" ] || { echo "[XX] CPU_TYPE darf nicht leer sein (Default: host)." >&2; exit 1; }
case "$VGA" in
  std|virtio|none|qxl|vmware|cirrus) ;;
  *) echo "[XX] VGA muss eines von std|virtio|none|qxl|vmware|cirrus sein (gewählt: $VGA)." >&2; exit 1;;
esac
[ "$RAM" -ge 8192 ] 2>/dev/null || warn "RAM=$RAM MB – Forum: 2 GB = Reboot-Loop, 4096 teils Hänger, nimm >= 8192 (Default)."
[ "$NIC" = "virtio" ] || [ "$NIC" = "e1000" ] || { echo "[XX] NIC muss 'virtio' oder 'e1000' sein (gewählt: $NIC)." >&2; exit 1; }
[ "$NIC" = "e1000" ] || warn "NIC=$NIC – die FydeOS-v23-PC-Images bringen keinen virtio_net-Treiber mit; e1000 ist Default und wird erkannt."
[ "$CORES" -ge 2 ] 2>/dev/null || warn "CORES=$CORES – nimm >= 2 (Default 4, Typ host)."
[ "$DISK" -ge 20 ] 2>/dev/null || warn "DISK=$DISK GB – Image ist ~7 GB entpackt, nimm >= 20 (Default 32)."
[ "$CPU_TYPE" = "host" ] || warn "CPU_TYPE=$CPU_TYPE – Forum empfiehlt 'host' gegen Boot-Hänger."
[ "$BIOS" = "ovmf" ] || [ "$BIOS" = "seabios" ] || { echo "[XX] BIOS muss 'ovmf' oder 'seabios' sein (gewählt: $BIOS)." >&2; exit 1; }
[ "$BIOS" = "ovmf" ] || warn "BIOS=$BIOS – Experiment: GPT-Schutz-MBR enthält meist keinen Bootcode, SeaBIOS-Boot unwahrscheinlich. efidisk wird übersprungen."
case "$BOOT_DISK" in
  sata|virtio|scsi) ;;
  *) echo "[XX] BOOT_DISK muss 'sata', 'virtio' oder 'scsi' sein (gewählt: $BOOT_DISK)." >&2; exit 1;;
esac
resolve_boot_dev

# ---------- Variante auflösen (VOR qm create, damit eine falsche URL keine VM-Leiche hinterlässt) ----------
URL_APU="https://download.fydeos.io/v23.0-SP1/FydeOS_for_PC_apu_v23.0-SP1-io.bin.zip"
URL_IRIS="https://download.fydeos.io/v23.0-SP1/FydeOS_for_PC_iris_v23.0-SP1-io.bin.zip"
URL_SLIM="https://download.fydeos.io/v23.0-SP1/FydeOS_for_PC_slim_v23.0-SP1-io.bin.zip"
# SHA-256 von den offiziellen Download-Seiten (fydeos.io/download/pc/*/); leere = keine Prüfung
SHA_APU="5902b60621d08af92816793f657affd1f3ac535c36acb8e0dfb0dd9bd3d5489b"
SHA_IRIS="21de5a478da1db4d973ea252bd708d10ceef3d8219689a0b7f7faee2a8e47f02"
SHA_SLIM="4679828fcc5300c2006a988076e8846ad5c77d7a7a45eb3c8bfcdc478f1cb2c8"
EXPECT_SHA=""
if [ "$VARIANT" = "auto" ]; then
  CPUINFO="$(lscpu 2>/dev/null || cat /proc/cpuinfo 2>/dev/null || true)"
  if ! echo "$CPUINFO" | grep -qw "avx"; then
    # FydeOS iris/apu/legacy nutzen AVX (vxorps in libselinux & Co.): ohne AVX panict init[1]
    # mit "invalid opcode" (Livefall Celeron J4105, Gemini Lake). slim ist der non-AVX-Build.
    VARIANT="slim"; log "CPU-Erkennung: kein AVX -> Variante slim (iris/apu würden mit 'invalid opcode' in init panicken)"
  elif echo "$CPUINFO" | grep -qi "AuthenticAMD"; then
    VARIANT="apu"; log "CPU-Erkennung: AMD -> Variante apu"
  elif echo "$CPUINFO" | grep -qiE "celeron|pentium"; then
    # AVX-fähige Celeron/Pentium: iris (UHD 600 = Gen9/Iris-Klasse); ohne AVX greift oben slim.
    VARIANT="iris"; log "CPU-Erkennung: Celeron/Pentium (mit AVX) -> Variante iris (slim nur bei CPUs ohne AVX per auto)"
  elif echo "$CPUINFO" | grep -qi "GenuineIntel"; then
    VARIANT="iris"; log "CPU-Erkennung: Intel -> Variante iris (Core 6.-14. Gen). Bei Core 3.-5. Gen: --variant legacy + IMAGE_URL von https://fydeos.io/download/pc/intel-hd/"
  else
    VARIANT="apu"; warn "CPU-Hersteller nicht erkennbar (lscpu?) – nehme apu (Forum-bewährt). Per --variant apu|iris|slim|legacy übersteuerbar."
  fi
fi
if [ -z "${IMAGE_URL:-}" ]; then
  case "$VARIANT" in
    apu) IMAGE_URL="$URL_APU"; EXPECT_SHA="$SHA_APU";;
    iris) IMAGE_URL="$URL_IRIS"; EXPECT_SHA="$SHA_IRIS";;
    slim) IMAGE_URL="$URL_SLIM"; EXPECT_SHA="$SHA_SLIM";;
    legacy) echo "[XX] Variante 'legacy' hat keinen Direkt-Link (FydeOS liefert v20+ nur via Drive/iCloud auf https://fydeos.io/download/)." >&2
      echo "[XX] So geht's: Variante ($VARIANT) als .bin.zip auf einem PC laden, per scp nach /var/tmp kopieren," >&2
      echo "[XX] dann: IMAGE_URL=file:///var/tmp/<datei>.bin.zip bash fygoos.sh  (ZIP-Support ist eingebaut)." >&2
      exit 1;;
    *) echo "[XX] Unbekannte Variante: $VARIANT (erlaubt: auto, apu, iris, slim, legacy + --image-url)." >&2; exit 1;;
  esac
  log "Variante $VARIANT -> $IMAGE_URL"
else
  log "IMAGE_URL manuell gesetzt (schlägt Variante $VARIANT): $IMAGE_URL"
fi
case "$IMAGE_URL" in
  *.zip)
    if ! ensure_pkg unzip unzip; then
      [ "$DRY_RUN" = "1" ] || { echo "[XX] 'unzip' fehlt und ließ sich nicht installieren (apt install unzip)." >&2; exit 1; }
    fi
    ;;
  *.img.xz)
    command -v xz >/dev/null || ensure_pkg xz xz-utils || true
    ;;
esac
# Preflight: URL erreichbar? (Range-Request, lädt nur 1 KB – fängt 404/typo bevor eine VM angelegt wird)
log "Prüfe Image-URL (Preflight) ..."
case "$IMAGE_URL" in
  file://*)
    _local_img="${IMAGE_URL#file://}"
    if [ "$DRY_RUN" = "1" ]; then
      echo "[DRY] test -f $_local_img"
    elif [ -f "$_local_img" ]; then
      ok "Lokale Image-Datei vorhanden: $_local_img"
    else
      echo "[XX] Lokale Image-Datei nicht gefunden: $_local_img" | tee -a "$LOG" >&2
      echo "[XX] Pfad prüfen (Datei per scp nach /var/tmp kopieren?) oder --image-url korrigieren." | tee -a "$LOG" >&2
      exit 1
    fi
    ;;
  *)
    if [ "$DRY_RUN" = "1" ]; then
      echo "[DRY] curl -fsSL --max-time 30 -r 0-1023 -o /dev/null $IMAGE_URL"
    elif command -v curl >/dev/null && curl -fsSL --max-time 30 -r 0-1023 -o /dev/null "$IMAGE_URL" 2>>"$LOG"; then
      ok "Image-URL erreichbar (Range-Request ok)."
    elif command -v curl >/dev/null && curl -fsSI --max-time 30 -o /dev/null "$IMAGE_URL" 2>>"$LOG"; then
      ok "Image-URL erreichbar (Server ignoriert Range-Requests – der Download entscheidet)."
    else
      echo "[XX] Image-URL nicht ladbar: $IMAGE_URL" | tee -a "$LOG" >&2
      echo "[XX] Falsche Variante? Aktuell: $VARIANT. Versuche VARIANT=apu|iris|slim oder eine eigene URL von https://fydeos.io/download/ per --image-url." | tee -a "$LOG" >&2
      exit 1
    fi
    ;;
esac

run() {
  if [ "$DRY_RUN" = "1" ]; then echo "[DRY] $*"; else echo "[+] $*" >>"$LOG"; "$@"; fi
}

log "Lege VM $VMID an ($NAME): $CORES vCPU ($CPU_TYPE) / $RAM MB / ${DISK}G, BIOS=$BIOS, VGA=$VGA, Storage=$STORAGE, Bridge=$BRIDGE"
log "Image: $IMAGE_URL"
log "Log: $LOG"

# ---------- Image laden + entpacken ----------
mkdir -p "$TMPDIR_WORK"
IMG_BASENAME="$(basename "$IMAGE_URL")"
[ -n "$IMG_BASENAME" ] || { echo "[XX] IMAGE_URL hat keinen Dateinamen: $IMAGE_URL" >&2; exit 1; }
XZ_FILE="$TMPDIR_WORK/$IMG_BASENAME"
ZIP_FILE=""
RAW_FILE="${XZ_FILE%.xz}"
case "$IMG_BASENAME" in
  *.img.xz) RAW_FILE="${XZ_FILE%.xz}";;
  *.bin.zip) ZIP_FILE="$XZ_FILE"; XZ_FILE=""; RAW_FILE="$TMPDIR_WORK/${IMG_BASENAME%.zip}";;
  *.zip) ZIP_FILE="$XZ_FILE"; XZ_FILE=""; RAW_FILE="$TMPDIR_WORK/${IMG_BASENAME%.zip}.bin";;
  *.img|*.raw|*.bin) RAW_FILE="$XZ_FILE"; XZ_FILE="";;
  *.ova) echo "[XX] .ova ist das VMware-Image (nur für VMware supportet, bootet unter KVM meist nicht: 'No bootable device'). Nimm FydeOS-for-PC (VARIANT=auto|apu|iris|slim, siehe --variant)." >&2; exit 1;;
  *) warn "Unerwartete Endung ($IMG_BASENAME) – erwarte .img.xz oder .bin.zip. Versuche es trotzdem."; RAW_FILE="$TMPDIR_WORK/image.img";;
esac

# Resume ohne ZIP-Cache: nach verifiziertem Entpacken wird das ZIP gelöscht (Platz!) und
# die erwartete Größe in <raw>.size gemerkt. Passt die Größe, ist weder Download noch
# Entpacken nötig – auch wenn das ZIP nicht mehr da ist.
ZIP_RESUMED=0
if [ -n "${ZIP_FILE:-}" ] && [ "$DRY_RUN" != "1" ] && [ -s "$RAW_FILE" ] && [ -s "${RAW_FILE}.size" ] \
   && [ "$(raw_size_of "$RAW_FILE")" = "$(cat "${RAW_FILE}.size" 2>/dev/null || true)" ]; then
  ZIP_RESUMED=1
  ok "Entpacktes Image vorhanden und vollständig ($RAW_FILE, $(raw_size_of "$RAW_FILE") Bytes) – kein Download/Entpacken nötig."
  log "Image-Typ: $(file -b "$RAW_FILE" 2>/dev/null || echo unbekannt)"
fi

if [ -n "${ZIP_FILE:-}" ] && [ "$ZIP_RESUMED" = "0" ]; then
  # v20+: .bin.zip (Direktlink, oder manuell per scp nach /var/tmp + file://-URL)
  # Nur Größe prüfen reicht NICHT (abgebrochene Downloads!) – unzip -l liest nur das
  # Zentralverzeichnis am Dateiende und entlarvt Stümpfe in Sekunden.
  NEED_DL=0
  if [ ! -s "$ZIP_FILE" ]; then
    NEED_DL=1
  elif [ "$DRY_RUN" = "1" ]; then
    ok "Image-ZIP vorhanden (Dry-Run, keine Prüfung): $ZIP_FILE"
  elif unzip -l "$ZIP_FILE" >/dev/null 2>>"$LOG"; then
    ok "Image-ZIP bereits vorhanden und Struktur ok: $ZIP_FILE"
    if [ -n "${EXPECT_SHA:-}" ]; then
      # Auch der Cache muss den SHA treffen – ein korruptes ZIP mit intaktem Zentralverzeichnis
      # würde sonst durchrutschen und erst beim Booten auffallen.
      GOT_SHA="$(sha256sum "$ZIP_FILE" 2>/dev/null | awk '{print $1}' || true)"
      if [ "${GOT_SHA:-}" = "$EXPECT_SHA" ]; then
        ok "SHA-256 stimmt (Cache): $GOT_SHA"
      else
        warn "SHA-256 des vorhandenen ZIP weicht ab (erwartet $EXPECT_SHA, erhalten ${GOT_SHA:-?}) – lade neu."
        rm -f "$ZIP_FILE"
        NEED_DL=1
      fi
    fi
  else
    warn "Image-ZIP unvollständig/korrupt (früherer Abbruch?) – lösche und lade neu."
    rm -f "$ZIP_FILE"
    NEED_DL=1
  fi
  if [ "$NEED_DL" = "1" ]; then
    log "Lade Image-ZIP (kann >2 GB sein, dauert) ..."
    if [ "$DRY_RUN" = "1" ]; then
      echo "[DRY] curl -fSL --retry 3 -o $ZIP_FILE $IMAGE_URL"
    else
      if command -v curl >/dev/null; then
        curl -fSL --retry 3 --retry-delay 5 -o "$ZIP_FILE" "$IMAGE_URL" 2>&1 | tee -a "$LOG"
      else
        wget -O "$ZIP_FILE" "$IMAGE_URL" 2>&1 | tee -a "$LOG"
      fi
      if [ -n "${EXPECT_SHA:-}" ]; then
        GOT_SHA="$(sha256sum "$ZIP_FILE" 2>/dev/null | awk '{print $1}' || true)"
        if [ "${GOT_SHA:-}" = "$EXPECT_SHA" ]; then
          ok "SHA-256 stimmt: $GOT_SHA"
        else
          # Hart abbrechen: ein korruptes Image bootet nie (stundenlange Fehlersuche) – lieber laut scheitern.
          echo "[XX] SHA-256 weicht ab (Zip defekt/abgebrochen oder Image wurde neu veröffentlicht)." | tee -a "$LOG" >&2
          echo "[XX] erwartet: $EXPECT_SHA" | tee -a "$LOG" >&2
          echo "[XX] erhalten: ${GOT_SHA:-?} – lösche $ZIP_FILE und breche ab. Erneut starten lädt frisch." | tee -a "$LOG" >&2
          rm -f "$ZIP_FILE"
          exit 1
        fi
      fi
    fi
  fi
  if [ "$DRY_RUN" = "1" ]; then
    echo "[DRY] unzip -o $ZIP_FILE -d $TMPDIR_WORK  # .bin -> $RAW_FILE"
  else
    EXPECT_RAW_SIZE="$(zip_raw_size "$ZIP_FILE")"
    [ -n "${EXPECT_RAW_SIZE:-}" ] || warn "Eintragsgröße im ZIP nicht lesbar – Vollständigkeitsprüfung nur über unzip-Exit."
    CUR_SIZE="$(raw_size_of "$RAW_FILE")"
    if [ -s "$RAW_FILE" ]; then
      # Frühere Abbrüche hinterlassen ein angeschnittenes .bin – das würde sonst als
      # "schon entpackt" durchgehen und als kaputte Disk importiert (Livefall: 884 MB von 7,3 GB).
      if [ -z "${EXPECT_RAW_SIZE:-}" ] || [ "$CUR_SIZE" = "$EXPECT_RAW_SIZE" ]; then
        ok "Entpacktes Image vorhanden: $RAW_FILE ($CUR_SIZE Bytes)."
      else
        warn "Entpacktes Image unvollständig ($CUR_SIZE von $EXPECT_RAW_SIZE Bytes – früherer Abbruch) – lösche und entpacke neu."
        rm -f "$RAW_FILE"
      fi
    fi
    if [ ! -s "$RAW_FILE" ]; then
      if [ -n "${EXPECT_RAW_SIZE:-}" ]; then
        NEED_RAW_KIB=$(( (EXPECT_RAW_SIZE + 1023) / 1024 + 262144 ))  # +256 MB Puffer
        FREE_WORK_KIB="$(free_kib_of "$TMPDIR_WORK" || true)"
        if [ -n "${FREE_WORK_KIB:-}" ] && [ "$FREE_WORK_KIB" -lt "$NEED_RAW_KIB" ]; then
          echo "[XX] Zu wenig Platz in $TMPDIR_WORK: $(kib_to_gib "$FREE_WORK_KIB") GB frei, Entpacken braucht $(kib_to_gib "$NEED_RAW_KIB") GB." | tee -a "$LOG" >&2
          echo "[XX] Platz schaffen (z. B. alte Dateien in /var/tmp löschen) und Installer erneut starten – das ZIP bleibt erhalten." | tee -a "$LOG" >&2
          exit 1
        fi
      fi
      log "Entpacke ZIP ($ZIP_FILE, dauert) ..."
      rm -f "$RAW_FILE"
      if ! unzip -o "$ZIP_FILE" -d "$TMPDIR_WORK" 2>&1 | tee -a "$LOG"; then
        rm -f "$RAW_FILE"
        echo "[XX] Entpacken fehlgeschlagen – unvollständiges $RAW_FILE gelöscht, ZIP bleibt für den nächsten Versuch." | tee -a "$LOG" >&2
        exit 1
      fi
      FOUND_BIN="$(find "$TMPDIR_WORK" -maxdepth 1 \( -name '*.bin' -o -name '*.img' -o -name '*.raw' \) -printf '%T@ %p\n' 2>/dev/null | sort -rn | head -n1 | cut -d' ' -f2- || true)"
      [ -n "${FOUND_BIN:-}" ] || { echo "[XX] Kein .bin/.img/.raw im ZIP gefunden (unzip -l $ZIP_FILE prüfen)." >&2; exit 1; }
      [ "$FOUND_BIN" = "$RAW_FILE" ] || mv "$FOUND_BIN" "$RAW_FILE"
      if [ -n "${EXPECT_RAW_SIZE:-}" ] && [ "$(raw_size_of "$RAW_FILE")" != "$EXPECT_RAW_SIZE" ]; then
        echo "[XX] Entpacktes Image hat $(raw_size_of "$RAW_FILE") statt $EXPECT_RAW_SIZE Bytes – lösche $RAW_FILE (ZIP bleibt)." | tee -a "$LOG" >&2
        rm -f "$RAW_FILE"
        exit 1
      fi
    fi
    # Größe verifiziert: Sidecar schreiben und das ZIP freigeben – auf knappen Hosts
    # (z. B. local-Root) fehlt sonst der Platz für den Disk-Import.
    if [ -n "${EXPECT_RAW_SIZE:-}" ] && [ -s "$RAW_FILE" ] && [ "$(raw_size_of "$RAW_FILE")" = "$EXPECT_RAW_SIZE" ]; then
      printf '%s\n' "$EXPECT_RAW_SIZE" > "${RAW_FILE}.size" 2>/dev/null || true
      if [ -s "$ZIP_FILE" ]; then
        ZIP_KIB=$(( ($(raw_size_of "$ZIP_FILE") + 1023) / 1024 ))
        if rm -f "$ZIP_FILE"; then
          ok "ZIP-Cache nach verifiziertem Entpacken gelöscht ($(kib_to_gib "$ZIP_KIB") GB frei; entpacktes Image bleibt)."
          ZIP_FILE=""
        fi
      fi
    fi
    # Bei knappem Platz Nullblöcke zu Löchern machen (Inhalt bleibt identisch, spart oft ~2 GB):
    # unzip schreibt auch Nullbytes, qm disk import erzeugt dagegen ein dünnes Ziel.
    if command -v fallocate >/dev/null 2>&1 && [ -s "$RAW_FILE" ]; then
      RAW_KIB=$(( ($(raw_size_of "$RAW_FILE") + 1023) / 1024 ))
      ALLOC_KIB="$(du -k "$RAW_FILE" 2>/dev/null | awk '{print $1; exit}' || echo 0)"
      FREE_WORK_KIB="$(free_kib_of "$TMPDIR_WORK" || true)"
      if [ -n "${FREE_WORK_KIB:-}" ] && [ "$FREE_WORK_KIB" -lt "$(( RAW_KIB + RAW_KIB / 2 ))" ] \
         && [ "${ALLOC_KIB:-0}" -gt "$(( RAW_KIB / 2 ))" ]; then
        log "Platz knapp – mache Nullblöcke im Image zu Löchern (fallocate -d, Inhalt bleibt gleich) ..."
        if fallocate -d "$RAW_FILE" >>"$LOG" 2>&1; then
          NEW_ALLOC_KIB="$(du -k "$RAW_FILE" 2>/dev/null | awk '{print $1; exit}' || echo 0)"
          ok "Image belegt $(kib_to_gib "$NEW_ALLOC_KIB") GB statt $(kib_to_gib "$ALLOC_KIB") GB auf der Platte (logische Größe unverändert)."
        else
          warn "fallocate -d fehlgeschlagen – weiter ohne."
        fi
      fi
    fi
    log "Image-Typ: $(file -b "$RAW_FILE" 2>/dev/null || echo unbekannt)"
  fi
elif [ -n "${XZ_FILE:-}" ]; then
  if [ ! -s "$XZ_FILE" ]; then
    log "Lade Image (kann >1,5 GB sein, dauert je nach Leitung) ..."
    if [ "$DRY_RUN" = "1" ]; then
      echo "[DRY] curl -fSL --retry 3 -o $XZ_FILE $IMAGE_URL"
    else
      if command -v curl >/dev/null; then
        curl -fSL --retry 3 --retry-delay 5 -o "$XZ_FILE" "$IMAGE_URL" 2>&1 | tee -a "$LOG"
      else
        wget -O "$XZ_FILE" "$IMAGE_URL" 2>&1 | tee -a "$LOG"
      fi
    fi
  else
    ok "Image bereits vorhanden: $XZ_FILE"
  fi
  if [ "$DRY_RUN" = "1" ]; then
    echo "[DRY] xz -t $XZ_FILE && xz -dkf $XZ_FILE"
  else
    log "Prüfe xz-Archiv ..."
    if ! xz -t "$XZ_FILE" 2>&1 | tee -a "$LOG"; then
      warn "xz-Archiv korrupt (früherer Abbruch?) – lösche $XZ_FILE."
      rm -f "$XZ_FILE" "$RAW_FILE"
      echo "[XX] Bitte Installer erneut starten – das Archiv wird neu geladen." >&2
      exit 1
    fi
    EXPECT_RAW_SIZE="$(xz_raw_size "$XZ_FILE")"
    CUR_SIZE="$(raw_size_of "$RAW_FILE")"
    if [ -s "$RAW_FILE" ]; then
      if [ -z "${EXPECT_RAW_SIZE:-}" ] || [ "$CUR_SIZE" = "$EXPECT_RAW_SIZE" ]; then
        ok "Entpacktes Image vorhanden: $RAW_FILE ($CUR_SIZE Bytes)."
      else
        warn "Entpacktes Image unvollständig ($CUR_SIZE von $EXPECT_RAW_SIZE Bytes – früherer Abbruch) – lösche und entpacke neu."
        rm -f "$RAW_FILE"
      fi
    fi
    if [ ! -s "$RAW_FILE" ]; then
      if [ -n "${EXPECT_RAW_SIZE:-}" ]; then
        NEED_RAW_KIB=$(( (EXPECT_RAW_SIZE + 1023) / 1024 + 262144 ))  # +256 MB Puffer
        FREE_WORK_KIB="$(free_kib_of "$TMPDIR_WORK" || true)"
        if [ -n "${FREE_WORK_KIB:-}" ] && [ "$FREE_WORK_KIB" -lt "$NEED_RAW_KIB" ]; then
          echo "[XX] Zu wenig Platz in $TMPDIR_WORK: $(kib_to_gib "$FREE_WORK_KIB") GB frei, Entpacken braucht $(kib_to_gib "$NEED_RAW_KIB") GB." | tee -a "$LOG" >&2
          echo "[XX] Platz schaffen und Installer erneut starten – das xz-Archiv bleibt erhalten." | tee -a "$LOG" >&2
          exit 1
        fi
      fi
      log "Entpacke ($XZ_FILE -> $RAW_FILE, ~7 GB, dauert) ..."
      rm -f "$RAW_FILE"
      if ! xz -dkf "$XZ_FILE" 2>&1 | tee -a "$LOG"; then
        rm -f "$RAW_FILE"
        echo "[XX] Entpacken fehlgeschlagen – unvollständiges $RAW_FILE gelöscht, xz-Archiv bleibt." | tee -a "$LOG" >&2
        exit 1
      fi
      if [ -n "${EXPECT_RAW_SIZE:-}" ] && [ "$(raw_size_of "$RAW_FILE")" != "$EXPECT_RAW_SIZE" ]; then
        echo "[XX] Entpacktes Image hat $(raw_size_of "$RAW_FILE") statt $EXPECT_RAW_SIZE Bytes – lösche $RAW_FILE." | tee -a "$LOG" >&2
        rm -f "$RAW_FILE"
        exit 1
      fi
    fi
    log "Image-Typ: $(file -b "$RAW_FILE" 2>/dev/null || echo unbekannt)"
  fi
elif [ "$ZIP_RESUMED" = "0" ]; then
  # Direktes .img/.raw/.bin ohne Archiv: RAW_FILE zeigt bereits auf TMPDIR_WORK/<name> –
  # falls die Datei noch fehlt, laden (z. B. eigene --image-url auf ein unkomprimiertes Image).
  if [ "$DRY_RUN" = "1" ]; then
    echo "[DRY] curl -fSL --retry 3 -o $RAW_FILE $IMAGE_URL"
  elif [ ! -s "$RAW_FILE" ]; then
    log "Lade unkomprimiertes Image ($IMAGE_URL, dauert) ..."
    if command -v curl >/dev/null; then
      curl -fSL --retry 3 --retry-delay 5 -o "$RAW_FILE" "$IMAGE_URL" 2>&1 | tee -a "$LOG"
    else
      wget -O "$RAW_FILE" "$IMAGE_URL" 2>&1 | tee -a "$LOG"
    fi
  else
    ok "Image bereits vorhanden: $RAW_FILE"
  fi
fi

# Platzprüfung VOR qm create: ein voller Thin-Pool würde sonst beim Import die
# laufenden VMs/LXCs mit in den IO-Stillstand reißen (queue_if_no_space).
if [ "$DRY_RUN" != "1" ]; then
  check_storage_space "$RAW_FILE"
fi

# VMID direkt vor dem Anlegen ERNEUT prüfen: Zwischen nextid und hier liegt der
# (mehrminütige) Download – die ID kann inzwischen belegt worden sein (VM/LXC).
ensure_vmid_free

# ---------- VM anlegen ----------
run qm create "$VMID" --name "$NAME" --ostype l26 \
  --cores "$CORES" --cpu "$CPU_TYPE" --memory "$RAM" --balloon 0 \
  --bios "$BIOS" --machine q35 \
  --scsihw virtio-scsi-pci \
  --net0 "$NIC,bridge=$BRIDGE" \
  --vga "$VGA" \
  --onboot 1 --agent enabled=0 || die "VM $VMID anlegen fehlgeschlagen – ID evtl. belegt (VM/LXC, z. B. während des Downloads erstellt). Freie ID: ohne --vmid neu starten oder --vmid <freie ID> setzen."
VM_CREATED=1

# EFI-Disk für OVMF (nötig zum Booten). pre-enrolled-keys=0 ist Pflicht:
# FydeOS-GRUB ist nicht Microsoft-signiert – ohne das Flag enrollt Proxmox die
# MS-Keys (Default pre-enrolled-keys=1) und Secure Boot lehnt den Loader ab.
if [ "$BIOS" = "ovmf" ]; then
  run qm set "$VMID" --efidisk0 "${STORAGE}:1,pre-enrolled-keys=0" 2>&1 | tee -a "$LOG" || die "efidisk anlegen fehlgeschlagen."
  [ "$DRY_RUN" = "1" ] || ok "efidisk0 ohne Secure-Boot-Keys (pre-enrolled-keys=0, FydeOS-GRUB ist unsigniert)."
fi

# Serielle Konsole für Kernel-Log (nur mit --serial-console / SERIAL_CONSOLE=1)
if [ "${SERIAL_CONSOLE:-0}" = "1" ]; then
  if [ "$DRY_RUN" = "1" ]; then
    echo "[DRY] qm set $VMID --serial0 socket  (Kernel-Log lesen: qm terminal $VMID)"
  else
    run qm set "$VMID" --serial0 socket 2>&1 | tee -a "$LOG" || warn "serial0 setzen fehlgeschlagen – Kernel-Log nur auf tty0 (ggf. ohne DRM-Treiber nicht sichtbar)."
  fi
fi

# ---------- Disk importieren/übernehmen + als Bootdisk einhängen ----------
if [ "$DRY_RUN" = "1" ]; then
  log "Importiere Disk nach $STORAGE (qm disk import, dauert) ..."
  echo "[DRY] qm disk import $VMID $RAW_FILE $STORAGE"
  echo "[DRY] qm set $VMID --${BOOT_DEV} $STORAGE:vm-$VMID-disk-0 --boot order=${BOOT_DEV}"
  if [ "${GRUB_TWEAK:-1}" = "1" ]; then echo "[DRY] GRUB-Tweak: kpartx ESP mappen, grub.cfg + syslinux/*.cfg sichern, s/i915.modeset=1/i915.modeset=0 nomodeset/"; else echo "[DRY] GRUB-Tweak deaktiviert"; fi
  echo "[DRY] GPT-Backup fixieren (sgdisk -e), falls sgdisk vorhanden"
else
  if storage_accepts_move "$STORAGE" && [ -s "$RAW_FILE" ]; then
    # Fast-Path: Dir-Storage auf demselben Dateisystem – das entpackte Image wird per mv
    # direkt zum VM-Volume (kein zweiter 7-GB-Copy, kein zusätzlicher Platzbedarf).
    log "Übernehme entpacktes Image direkt nach $STORAGE (gleiches Dateisystem, kein Zweit-Copy) ..."
    IMG_DIR="$(storage_dir_path "$STORAGE")/images/$VMID"
    mkdir -p "$IMG_DIR"
    DISK_N=1
    while [ -e "$IMG_DIR/vm-${VMID}-disk-${DISK_N}.raw" ]; do DISK_N=$((DISK_N+1)); done
    TARGET_DISK="$IMG_DIR/vm-${VMID}-disk-${DISK_N}.raw"
    run mv "$RAW_FILE" "$TARGET_DISK"
    chmod 640 "$TARGET_DISK" 2>/dev/null || true
    UNUSED="$STORAGE:$VMID/$(basename "$TARGET_DISK")"
    ok "Image nach $UNUSED verschoben (kein qm disk import nötig)."
  else
    log "Importiere Disk nach $STORAGE (qm disk import, dauert) ..."
    run qm disk import "$VMID" "$RAW_FILE" "$STORAGE" 2>&1 | tee -a "$LOG"
    UNUSED="$(qm config "$VMID" | grep -oP '^unused0: \K[^,]+' | head -n1 || true)"
    [ -n "${UNUSED:-}" ] || { echo "[XX] unused0 nach 'qm disk import' nicht gefunden (qm config $VMID prüfen)." >&2; exit 1; }
  fi
  # Forum-bewährt: als SATA einhängen (SCSI/IDE/VirtIO booten oft gar nicht)
  run qm set "$VMID" --"$BOOT_DEV" "$UNUSED" 2>&1 | tee -a "$LOG"
  run qm set "$VMID" --boot "order=${BOOT_DEV}" 2>&1 | tee -a "$LOG"
  # Auf Zielgröße erweitern (Image selbst ist ~7 GB, thin)
  if [ "$DISK" -gt 8 ] 2>/dev/null; then
    run qm resize "$VMID" "$BOOT_DEV" "${DISK}G" 2>&1 | tee -a "$LOG" || warn "qm resize fehlgeschlagen – VM nutzt Image-Größe, läuft trotzdem."
  fi
  # GPT-Backup-Header ans Disk-Ende versetzen (qm resize verschiebt das Ende;
  # parted/kpartx/OVMF meckern sonst über "Alternate GPT header not at end"). Best-effort.
  ensure_pkg sgdisk gdisk || true
  if command -v sgdisk >/dev/null; then
    DISK_DEV_FIX="$(pvesm path "$UNUSED" 2>/dev/null || true)"
    if [ -n "${DISK_DEV_FIX:-}" ] && [ -e "$DISK_DEV_FIX" ]; then
      if sgdisk -e "$DISK_DEV_FIX" >>"$LOG" 2>&1; then
        ok "GPT-Backup-Header ans Ende versetzt."
      else
        warn "sgdisk -e fehlgeschlagen – harmlos (primäre GPT ist intakt), weiter."
      fi
    else
      warn "Backing-Device für GPT-Fix nicht auflösbar – übersprungen (harmlos)."
    fi
  else
    warn "sgdisk fehlt (apt install gdisk) – GPT-Backup bleibt versetzt (harmlos, nur Warnungen bei parted/kpartx)."
  fi
  # ---------- GRUB-Tweak auf der ESP (best-effort, bricht Install bei Fehler NICHT ab) ----------
  # Befund: FydeOS-Kernel hängt mit i915.modeset=1 (keine Intel-GPU unter QEMU).
  # Die ESP wird per kpartx gemappt, grub.cfg gesichert + gepatcht, alles wieder aufgeräumt.
  PATCHED_N=0
  if [ "${GRUB_TWEAK:-1}" != "1" ] && [ "${SERIAL_CONSOLE:-0}" != "1" ]; then
    log "GRUB-Tweak deaktiviert und Serial-Console aus – ESP bleibt unverändert."
  elif ! command -v kpartx >/dev/null; then
    warn "kpartx fehlt (apt install multipath-tools) – ESP-Tweaks übersprungen."
  else
    DISK_DEV="$(pvesm path "$UNUSED" 2>/dev/null || true)"
    if [ -z "${DISK_DEV:-}" ] || [ ! -e "$DISK_DEV" ]; then
      warn "Backing-Device für $UNUSED nicht auflösbar – GRUB-Tweak übersprungen."
    elif kpartx -av "$DISK_DEV" >>"$LOG" 2>&1; then
      ESP_MAP="$(find_esp_map "$DISK_DEV" || true)"
      if [ -z "${ESP_MAP:-}" ]; then
        warn "ESP auf dieser Platte nicht gefunden (PARTLABEL + FAT geprüft) – GRUB-Tweak übersprungen. Partitionsliste:"
        describe_partitions "$DISK_DEV"
      else
        MNT="$TMPDIR_WORK/esp"
        mkdir -p "$MNT"
        umount "$MNT" >/dev/null 2>&1 || true
        NTWEAK=0; NSYS=0; PATCHED_N=0
        if mount -o rw "$ESP_MAP" "$MNT" 2>>"$LOG"; then
          GRUBCFG="$(find "$MNT" -ipath '*efi/boot/grub.cfg' 2>/dev/null | head -n1 || true)"
          if [ "${GRUB_TWEAK:-1}" != "1" ]; then
            log "GRUB-Tweak deaktiviert (--no-grub-tweak) – nur Serial-Console-Patch auf der ESP."
          elif [ -n "${GRUBCFG:-}" ] && [ -f "$GRUBCFG" ]; then
              cp -n "$GRUBCFG" "$GRUBCFG.orig"
              sed -i 's/i915\.modeset=1/i915.modeset=0 nomodeset/' "$GRUBCFG" || warn "sed grub.cfg fehlgeschlagen."
              NTWEAK="$(grep -c nomodeset "$GRUBCFG" || true)"
              PATCHED_N=$((PATCHED_N + NTWEAK))
              ok "GRUB-Tweak gesetzt: ${NTWEAK}x nomodeset in $(basename "$(dirname "$GRUBCFG")")/$(basename "$GRUBCFG") (Backup: grub.cfg.orig)."
            else
              warn "efi/boot/grub.cfg nicht auf ESP – GRUB-Teil übersprungen."
            fi
            if [ "${GRUB_TWEAK:-1}" = "1" ]; then
              # SeaBIOS-Pfad bootet via MBR->syslinux (NICHT grub.cfg) -> dort ebenfalls nomodeset
              for cfg in "$MNT"/syslinux/*.cfg "$MNT"/syslinux.cfg; do
                [ -f "$cfg" ] || continue
                if grep -q "i915.modeset=1" "$cfg" 2>/dev/null; then
                  cp -n "$cfg" "$cfg.orig" 2>>"$LOG" || true
                  if sed -i 's/i915\.modeset=1/i915.modeset=0 nomodeset/' "$cfg" 2>>"$LOG"; then NSYS=$((NSYS+1)); PATCHED_N=$((PATCHED_N+1)); fi
                fi
              done
              ok "syslinux-Tweak: $NSYS cfg-Datei(en) mit nomodeset gepatcht (SeaBIOS-Boot)."
            fi
            if [ "${SERIAL_CONSOLE:-0}" = "1" ]; then
              NSER=0
              for cfg in "$MNT"/syslinux/*.cfg "$MNT"/syslinux.cfg; do
                [ -f "$cfg" ] || continue
                if grep -qE '^[[:space:]]*append ' "$cfg" 2>/dev/null && ! grep -q "console=ttyS0" "$cfg" 2>/dev/null; then
                  cp -n "$cfg" "$cfg.orig" 2>>"$LOG" || true
                  if sed -i 's/^\([[:space:]]*append .*\)/\1 console=tty0 console=ttyS0,115200n8 earlycon=uart,io,0x3f8,115200n8/' "$cfg" 2>>"$LOG"; then NSER=$((NSER+1)); fi
                elif grep -qE '^[[:space:]]*append ' "$cfg" 2>/dev/null && grep -q "console=ttyS0" "$cfg" 2>/dev/null && ! grep -q "console=tty0" "$cfg" 2>/dev/null; then
                  cp -n "$cfg" "$cfg.orig" 2>>"$LOG" || true
                  if sed -i 's/console=ttyS0/console=tty0 console=ttyS0/' "$cfg" 2>>"$LOG"; then NSER=$((NSER+1)); fi
                fi
                if grep -qE '^[[:space:]]*append ' "$cfg" 2>/dev/null && grep -q 'console=ttyS0' "$cfg" 2>/dev/null && ! grep -q 'earlycon=' "$cfg" 2>/dev/null; then
                  if sed -i '/^[[:space:]]*append /s/$/ earlycon=uart,io,0x3f8,115200n8/' "$cfg" 2>>"$LOG"; then NSER=$((NSER+1)); fi
                fi
              done
              ok "Serial-Tweak: $NSER cfg-Datei(en) mit console=ttyS0+earlycon (Kernel-Log per 'qm terminal $VMID' lesbar)."
              # OVMF/GRUB-Pfad: der Kernel läuft über grub.cfg (nicht syslinux) – dort ebenfalls
              # console ergänzen, sonst bleibt 'qm terminal' auf dem Default-Pfad stumm.
              # Bewusst DOPPELT: tty0 + ttyS0 – tty0 ist die Grafik-Konsole (mit echtem GPU-Passthrough),
              # ttyS0 die serielle (iris/apu). Bei slim bleibt die serielle Konsole stumm.
              # Nur ttyS0 allein würde die Grafik-Konsole dunkel lassen.
              if [ -n "${GRUBCFG:-}" ] && [ -f "$GRUBCFG" ] && ! grep -q "console=ttyS0" "$GRUBCFG" 2>/dev/null; then
                if patch_grub_console "$GRUBCFG"; then
                  ok "grub.cfg: console=tty0+ttyS0 ergänzt (Log auf tty0 UND per 'qm terminal $VMID', verifiziert)."
                else
                  warn "grub.cfg Serial-Patch NICHT wirksam – keine root=/linux-Zeile getroffen. Kernel-Log nur auf tty0 (ohne DRM-Treiber ggf. gar nicht)."
                fi
              fi
              # earlycon: der FydeOS-Kernel hat keine 8250-Konsole – ohne earlycon bleibt der Serial-Socket stumm.
              if [ -n "${GRUBCFG:-}" ] && [ -f "$GRUBCFG" ] && ! grep -q 'earlycon=' "$GRUBCFG" 2>/dev/null; then
                if patch_grub_earlycon "$GRUBCFG"; then
                  ok "grub.cfg: earlycon ergänzt (Kernel-Log per 'qm terminal $VMID' lesbar, verifiziert)."
                else
                  warn "grub.cfg: earlycon NICHT ergänzt – Serial-Log bleibt ggf. stumm."
                fi
              fi
            fi
          umount "$MNT" 2>>"$LOG" || warn "umount $MNT fehlgeschlagen – bitte manuell: umount $MNT"
        else
          warn "ESP-Mount fehlgeschlagen – Tweak übersprungen."
        fi
      fi
      kpartx -d "$DISK_DEV" >>"$LOG" 2>&1 || warn "kpartx -d $DISK_DEV fehlgeschlagen – bitte manuell aufräumen."
    else
      warn "kpartx -av $DISK_DEV fehlgeschlagen – Tweak übersprungen."
    fi
  fi
fi

# ---------- Verifikation ----------
if [ "$DRY_RUN" = "1" ]; then
  echo "[DRY] qm config $VMID | grep -E '$BOOT_DEV|boot|efidisk|onboot'"
else
  log "Verifiziere ..."
  qm config "$VMID" 2>&1 | tee -a "$LOG"
  qm config "$VMID" | grep -q "$BOOT_DEV:" || { echo "[XX] $BOOT_DEV fehlt in qm config $VMID." >&2; exit 1; }
  ok "Bootdisk $BOOT_DEV vorhanden."
  ONBOOT_STATUS="gesetzt (reboot-sicher)"
  if ! qm config "$VMID" | grep -q "onboot: 1"; then
    warn "onboot fehlt – versuche Nachsetzen ..."
    if qm set "$VMID" --onboot 1 >/dev/null 2>&1 && qm config "$VMID" | grep -q "onboot: 1"; then
      ok "onboot nachgesetzt (reboot-sicher)."
    else
      ONBOOT_STATUS="FEHLT – bitte setzen: qm set $VMID --onboot 1"
      warn "onboot konnte nicht gesetzt werden ($ONBOOT_STATUS)."
    fi
  else
    ok "onboot gesetzt (reboot-sicher)."
  fi
fi

# ---------- Start ----------
if [ "$START" = "1" ]; then
  log "Starte VM $VMID ..."
  if [ "$DRY_RUN" = "1" ]; then
    echo "[DRY] qm start $VMID"
    echo "[DRY] qm status $VMID"
  else
    # Boot-Watch-Capture VOR dem Start öffnen – sonst sind die Boot-Zeilen verworfen
    if [ "${SERIAL_CONSOLE:-0}" = "1" ] && command -v socat >/dev/null; then
      capture_start "$VMID" 65
    fi
    run qm start "$VMID" 2>&1 | tee -a "$LOG" || warn "qm start meldete Fehler – qm status $VMID prüfen (Grafik-Init kann Minuten dauern)."
    sleep 5
    run qm status "$VMID" 2>&1 | tee -a "$LOG"
    if qm status "$VMID" 2>/dev/null | grep -q "status: running"; then
      ok "VM läuft (qm status = running)."
      # Boot-Watch jetzt auswerten (Capture läuft seit dem Start, sammelt weiter)
      if [ -n "${CAPTURE_PID:-}" ]; then
        log "Boot-Watch: werte das Kernel-Log-Capture seit dem Start aus (60 s Fenster; bei iris/apu Kernel-Log, bei slim meist stumm) ..."
        capture_collect wait
        serial_verdict "$VMID" "${UNUSED:-}" "${BOOT_DEV:-sata0}"
      fi
      # IP via ARP/Neightable ermitteln (FygoOS hat keinen qemu-guest-agent,
      # daher DHCP-Lease aus der Host-Neightable der Bridge lesen).
      # MAC generisch aus net0 (virtio=... UND e1000=...), sonst findet der
      # e1000-Fallback keine IP.
      VM_MAC="$(qm config "$VMID" | grep -oiP '^net0:.*?\K([0-9a-f]{2}:){5}[0-9a-f]{2}' | head -n1 || true)"
      if [ -n "${VM_MAC:-}" ]; then
        log "Warte auf DHCP-Lease (ARP-Lookup MAC $VM_MAC, max. 90s) ..."
        VM_IP=""
        attempt=0
        while [ "$attempt" -lt 18 ]; do
          attempt=$((attempt+1))
          sleep 5
          VM_IP="$(ip neigh show dev "$BRIDGE" 2>/dev/null | grep -i "$VM_MAC" | awk '{print $1}' | head -n1 || true)"
          [ -n "$VM_IP" ] && break
          # Ping-Flush erzwingt neue ARP-Einträge im Subnetz der Bridge
          ping -c1 -W1 -I "$BRIDGE" 255.255.255.255 >/dev/null 2>&1 || true
        done
        if [ -n "${VM_IP:-}" ]; then
          ok "VM-IP (via ARP auf $BRIDGE): $VM_IP"
        else
          warn "Keine IP via ARP gefunden (VM hat evtl. noch keine DHCP-Lease oder kein Netz). Konsole nutzen: Proxmox-WebUI -> VM $VMID -> Konsole. Dort: Strg+Alt+F2 -> Shell -> 'ifconfig eth0'."
        fi
      fi
    else
      warn "VM läuft (noch) nicht – Ausgabe oben + Log prüfen: $LOG"
      [ -n "${CAPTURE_PID:-}" ] && capture_collect now
    fi
  fi
fi

# Aufräumen nur bei Erfolg (bei Fehler Dateien für Re-Analyse liegen lassen)
if [ "$DRY_RUN" = "0" ] && [ -n "${RAW_FILE:-}" ]; then
  if [ -f "$RAW_FILE" ]; then
    log "Räume $TMPDIR_WORK auf (Image-Cache wird gelöscht, VM-Disk bleibt auf $STORAGE) ..."
  fi
  rm -f "$RAW_FILE" "${RAW_FILE}.size" ${XZ_FILE:+$XZ_FILE} ${ZIP_FILE:+$ZIP_FILE} 2>/dev/null || true
fi

# Echten Patch-Status aus dem Verlauf zeigen (nicht nur die Flag-Annahme)
if [ "$DRY_RUN" = "1" ]; then
  TWEAK_STATUS="wird im echten Lauf auf der ESP angewendet"
  ONBOOT_STATUS="wird gesetzt (qm create --onboot 1)"
elif [ "${GRUB_TWEAK:-1}" != "1" ]; then
  TWEAK_STATUS="aus (--no-grub-tweak)"
  ONBOOT_STATUS="${ONBOOT_STATUS:-gesetzt (reboot-sicher)}"
elif [ "${PATCHED_N:-0}" -gt 0 ]; then
  TWEAK_STATUS="nomodeset aktiv (${PATCHED_N}x gepatcht, .orig-Backup)"
  ONBOOT_STATUS="${ONBOOT_STATUS:-gesetzt (reboot-sicher)}"
else
  TWEAK_STATUS="NICHT angewendet (siehe [!!] oben) – Fix: bash fygoos.sh --doctor --vmid $VMID --fix"
  ONBOOT_STATUS="${ONBOOT_STATUS:-gesetzt (reboot-sicher)}"
fi

echo ""
if [ "$DRY_RUN" = "1" ]; then
  echo "════════════════ FYGOOS VM – DRY-RUN (nichts geändert) ════════════════"
else
  echo "════════════════ FYGOOS VM ERSTELLT ════════════════"
fi
echo "  VM       : $VMID ($NAME) – $CORES vCPU ($CPU_TYPE) / $RAM MB / ${DISK}G"
echo "  Storage  : $STORAGE ($BOOT_DEV, Boot order=$BOOT_DEV, BIOS=$BIOS, onboot: $ONBOOT_STATUS)"
  echo "  IP       : ${VM_IP:-<noch keine – ARP/DHCP prüfen (qm config $VMID | grep net0; ip neigh)>}"
echo "  Zugriff  : KEINE Web-UI (FygoOS ist ein Desktop-OS!). noVNC zeigt ohne GPU-Passthrough"
echo "             meist nur OVMF-Logo/Spinner (v23-PC-Images haben keinen DRM-Treiber für QEMU-VGA)."
echo "             Desktop nur mit echter GPU: --vga none + --hostpci0 <PCI>,pcie=1 (z. B. RX550)."
if [ "${HEADLESS:-0}" = "1" ]; then
echo "  Headless : VGA=none (noVNC bleibt SCHWARZ, normal!) – Zugriff per: qm terminal $VMID"
echo "             SSH sobald Netz + sshd oben sind: ssh <user>@<IP aus der ARP-Zeile oben>"
fi
echo "  Starten  : qm start $VMID     Stoppen: qm stop $VMID     Konfig: qm config $VMID"
echo "  GRUB-Tweak: $TWEAK_STATUS"
if [ "${SERIAL_CONSOLE:-0}" = "1" ]; then
echo "  Kernel-Log: qm terminal $VMID  (oder: timeout 60 socat -u UNIX-CONNECT:/var/run/qemu-server/$VMID.serial0 -)"
fi
echo "  Log      : $LOG"
if [ "$DRY_RUN" = "1" ]; then
  echo ""
  echo "  Dry-Run beendet – es wurde nichts geändert. Für den echten Lauf --dry-run weglassen."
else
  echo ""
  echo "  ── WAS NUN? (erster Boot) ──"
  echo "  1) Konsole: Proxmox-WebUI -> VM $VMID -> Konsole (noVNC). Erster Boot dauert Minuten."
  echo "     Hinweis: Die v23-PC-Images haben keinen DRM/fb-Treiber für QEMU-VGA (nur i915/nouveau/udl) –"
  echo "     noVNC bleibt ohne GPU-Passthrough oft beim OVMF-Splash/Spinner, die VM bootet trotzdem."
  echo "     Für den Desktop: echte GPU per Passthrough (qm set $VMID --vga none --hostpci0 <PCI>,pcie=1)."
  echo "  2) Komplett-Diagnose der fertigen VM in EINEM Befehl (prüft RAM/efidisk/serial0/ESP, liest"
  echo "     das Kernel-Log und nennt den passenden Fix, falls was hakt):"
  echo "       bash fygoos.sh --doctor --vmid $VMID --fix"
  echo "  3) Kernel-Log live: qm terminal $VMID   (beenden: Strg+O)"
  echo "  4) 'Waiting for root device' im Log? Doctor gibt den Controller-Wechsel-Befehl fertig aus."
  echo "  5) Kein Netz: e1000 ist Default (PC-Images haben keinen virtio_net-Treiber). Prüfen: ip neigh / ifconfig im Gast."
  echo "  6) Falsche Variante? VARIANT=apu|iris|slim erzwingen und neu installieren (Core 3.-5. Gen: --variant legacy)."
  echo "  7) Weiter schwarz: echte GPU per Passthrough (lspci | grep -i vga -> qm set $VMID --hostpci0 <PCI>,pcie=1)"
  echo "     + qm set $VMID --vga none (im Forum: RX550 erfolgreich)"
  echo "  Deinstall: qm stop $VMID && qm destroy $VMID --purge"
fi
echo "═════════════════════════════════════════════════════"
