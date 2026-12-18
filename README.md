# FygoOS auf Proxmox – Einzeiler-Installation (Community-Scripts-Stil, VM)

> Upstream: `https://fygonas.com/open-source` (FygoOS, ehem. FydeOS – nur Kernel-Source publiziert) + Images von `https://fydeos.io/download/` bzw. `https://fygonas.com/download`.
> Dieses Repo enthält **nur den Proxmox-Installer** (`install/fygoos.sh`) plus die Web-UI (`web/`). Die Methode folgt dem Forum-Thread `https://forum.proxmox.com/threads/install-fydeos-in-proxmox-ve.149345/` (Post #10, justinclift): Image (v23 `.bin.zip` oder v18 `.img.xz`) laden → entpacken → `qm disk import` → als SATA einhängen.
> Läuft vollständig lokal, keine Cloud nötig.

## Web-UI: Installer-Konfigurator

Wer nicht am Terminal tippt: Der [interaktive Konfigurator](https://hatchetman111.github.io/FygoOS-Proxmox/) baut den Befehl live – alle Flags und Varianten, plus die Warnungen des Scripts (RAM/Disk/legacy/SeaBIOS) als Vorschau, mit ENV-Einzeiler- und Flags-Stil zum Kopieren.

Lokal entwickeln:

```bash
cd web && npm install && npm run dev   # Dev-Server
npm run build                          # Produktions-Build nach web/dist
```

Deployment: automatisch per GitHub Actions (`.github/workflows/pages.yml`) auf GitHub Pages.

## Einzeiler (auf dem Proxmox-Host als root)

```bash
bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/FygoOS-Proxmox/main/install/fygoos.sh)"
```

Anpassungen (VMID immer **nächste freie**, außer gesetzt):

```bash
bash fygoos.sh --yes   # keine Rückfragen (unattended, Defaults/ENV/Flags)
```

Ohne `--yes` fragt das Script am Terminal alles ab (Community-Scripts-Stil, Enter = Default): VMID, Name, vCPU, **RAM**, **Disk**, Storage, Bridge, Variante, NIC, Boot-Disk, Firmware, Grafik, serielle Konsole und Headless — vorher zeigt es die **Thin-Pool-Füllstände** (`Data% über ~85% = kritisch`, Lehre aus einem vollgelaufenen `pve/data`) und den Bedarf (32 GB Thin-Volume als Default + ~8 GB Download-Cache). Mit `n` bei „Installieren?" brichst du ohne Änderung ab. Ohne TTY (z. B. curl-Pipe) läuft es automatisch mit Defaults weiter.

Die **Platzprüfung** läuft auch mit `--yes`: Vor `qm create` wird die echte Größe des entpackten Images gegen den freien Platz der Ziel-Storage geprüft (samt 5 % Puffer). Reicht der Platz nicht, weicht das Script bei Auto-Auswahl automatisch auf ein anderes aktives Storage mit `images`-Content und genug Platz aus (z. B. `local`, wenn dort `images` aktiviert ist) — sonst bricht es mit einer Kandidatenliste (frei vs. Bedarf) ab, **bevor** eine VM angelegt oder ein voller Thin-Pool riskiert wird. `FORCE=1` überspringt die Prüfung auf eigenes Risiko.

```bash
VMID=200 CORES=4 RAM=8192 DISK=64 bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/FygoOS-Proxmox/main/install/fygoos.sh)"
bash fygoos.sh --vmid 200 --cores 4 --memory 8192 --disk 64 --storage local-lvm --bridge vmbr0 --image-url https://download.fydeos.io/PFAD/zu/image.bin.zip
bash fygoos.sh --dry-run   # ändert nichts, zeigt nur qm-Befehle
bash fygoos.sh --debug     # = bash -x, komplette Fehlermeldungskette + Log unter /tmp/fygoos-install-*.log
bash fygoos.sh --no-start  # nur anlegen, nicht starten
FORCE=1 bash fygoos.sh     # Platzprüfung der Storage überspringen (nur mit Grund, Thin-Pool-Risiko!)
```

| Eigenschaft | Wert |
|---|---|
| VM-Name | `fygoos` |
| Zweck | FygoOS/FydeOS als Desktop-VM (ChromeOS-artig, inkl. Android-/Linux-Support) |
| Image | FydeOS-for-PC **v23** per `VARIANT`: `auto` (Default, `lscpu`: **kein AVX→`slim`**, AMD→`apu`, Celeron/Pentium mit AVX→`iris`, sonst Intel→`iris`), dazu SHA-256-Prüfung nach Download **und** bei bereits vorhandenem ZIP-Cache. `slim` ist Pflicht bei CPUs ohne AVX-Flag (z. B. Celeron J4105/N4100): `iris`/`apu` panicken dort in `init` mit `invalid opcode` (`libselinux`/AVX). `legacy` nur mit eigener `--image-url` (`.bin.zip` manuell laden, per `scp` nach `/var/tmp`, dann `IMAGE_URL=file:///var/tmp/<datei>.bin.zip`) – eigene URL schlägt die Variante immer |
| Image-Format | v23 `.bin.zip` (per `unzip`, inkl. SHA-256-Prüfung); eigene `.img.xz`-URL entpackt per `xz -d` – **kein** `.ova` (nur VMware, bootet unter KVM meist nicht) |
| Standard-Ressourcen | 4 vCPU (Typ `host`) / 8192 MB RAM / 32 GB Disk (RAM bewusst hoch: 2 GB = Reboot-Loop, 4096 teils Hänger) |
| NIC | `e1000` (Default – die v23-PC-Images bringen keinen `virtio_net`-Treiber mit); `--nic virtio` ist experimentell und wird meist nicht erkannt |
| VMID | immer die **nächste freie ID** (`pvesh get /cluster/nextid`), außer `--vmid` gesetzt |
| Storage | Auto-Auswahl: erstes aktives Storage mit `images`-Content und genug Platz (`local-lvm` → `local-zfs` → `local` → weitere); bei Platzmangel automatischer Ausweich auf das nächste passende Storage, sonst Abbruch mit Kandidatenliste; `--storage <name>` erzwingt eine Storage, `FORCE=1` überspringt die Platzprüfung |
| BIOS / Disk | UEFI (`ovmf` + efidisk **ohne** Secure-Boot-Keys: `pre-enrolled-keys=0`, FydeOS-GRUB ist unsigniert), Bootdisk `sata0`, `onboot: 1` (reboot-sicher) |

Das Skript (`set -euo pipefail`, `trap ERR` mit Befehl+Zeile+Exit-Code) installiert fehlende Helfer (`curl`/`xz`/`unzip`/`kpartx`/`sgdisk`/`socat`) bei Bedarf automatisch per apt nach:
1. prüft root/`qm`/`pvesh`/`pvesm`, nimmt die nächste freie VMID, erkennt Storage (`local-lvm` > `local-zfs` > `local`, bevorzugt aktive Storages mit `images`-Content) und Bridge (`vmbr0`),
2. löst die Variante auf (`auto` per `lscpu`: kein AVX→`slim`, AMD→`apu`, Celeron/Pentium (AVX)→`iris`, sonst Intel→`iris`; eigene `--image-url` gewinnt immer) und prüft die URL per Preflight **vor** `qm create` (`file://`-Pfade werden im Dateisystem geprüft),
3. **lädt und entpackt das Image vor der VM-Erstellung** (`.bin.zip` per `unzip` mit SHA-256-Hartprüfung – auch für den ZIP-Cache –, `.img.xz` per `xz -d` mit `xz -t`, unkomprimierte `.img/.raw/.bin` direkt). Ein abgebrochenes Entpacken wird erkannt: Die entpackte Datei muss exakt der Eintragsgröße im Archiv entsprechen, sonst wird sie gelöscht und neu entpackt (kein Import eines angeschnittenen Images); vorher prüft das Script den freien Platz in `/var/tmp` – ein kaputter Download hinterlässt keine VM-Leiche. Nach verifiziertem Entpacken wird das ZIP gelöscht und die Größe in `<image>.size` gemerkt: Der Platz wird für den Disk-Import frei, und ein erneuter Lauf erkennt das entpackte Image ohne ZIP wieder (kein Re-Download),
4. **Platzprüfung der Ziel-Storage** gegen die echte Image-Größe (+5 % Puffer, `FORCE=1` überspringt): reicht der Platz nicht, weicht die Auto-Auswahl auf das nächste aktive Storage mit `images`-Content und genug Platz aus; sonst Abbruch mit Kandidatenliste, bevor eine VM entsteht oder ein Thin-Pool vollläuft. **Sonderfall Dir-Storage auf demselben Dateisystem** (z. B. `local`, `/var/lib/vz` und `/var/tmp` auf demselben Root): Das entpackte Image wird per `mv` direkt als VM-Volume übernommen (`kein qm disk import`, keine zweite 7-GB-Kopie); dafür reichen 512 MB Puffer. Bei knappem Platz macht der Installer vorher Nullblöcke im Raw-Image per `fallocate -d` zu Löchern (Inhalt identisch, spart ~2 GB),
5. erstellt die VM (`ostype l26`, `cpu host`, UEFI+efidisk ohne Secure-Boot-Keys, Netz `e1000` als Default, `vga std`, Guest-Agent aus, `onboot: 1`) und importiert die Disk per `qm disk import` als Bootdisk (Default `sata0`, Boot-Order gesetzt, auf Zielgröße erweitert) – bei Dir-Storage auf demselben Dateisystem per `mv` statt Zweit-Copy (siehe 4.),
6. **GRUB-/syslinux-Tweak** (Default an, `--no-grub-tweak` zum Abschalten): mappt die ESP per `kpartx` **gerätespezifisch** (kein globales `blkid`-Greppen – keine fremde EFI-Partition wird getroffen), sichert `grub.cfg` + `syslinux/*.cfg` als `*.orig` (ohne Überschreiben) und ersetzt `i915.modeset=1` durch `i915.modeset=0 nomodeset` (QEMU hat keine Intel-GPU; dm-verity bleibt unangetastet – der syslinux-Teil ist der SeaBIOS-Bootpfad) – best-effort, bricht die Installation bei Fehlern nicht ab; der tatsächliche Patch-Status steht in der Schlussbilanz,
7. verifiziert `qm config` (Bootdisk vorhanden; `onboot` wird bei Fehlen nachgesetzt statt nur behauptet) und `qm status` (running), liest mit dem **Boot-Watch** ab dem Start 65 s Kernel-Log seriell ein und wertet es aus (Standard an; mit `SERIAL_CONSOLE=0` aus; der slim-Kernel bleibt seriell stumm – siehe unten) und sucht bis 90 s per ARP die DHCP-IP – bekannte Fehlermuster bekommen die Fix-Befehle direkt ins Terminal gedruckt.

## Kernel hängt? Serial-Console-Debug

```bash
bash fygoos.sh --serial-console   # oder SERIAL_CONSOLE=1 (ist inzwischen Default; SERIAL_CONSOLE=0 = aus)
qm terminal <VMID>                # Kernel-Log live (Beenden: Ctrl+O)
# nicht-interaktiv mitschneiden (QEMU-Socket heißt <VMID>.serial0, -u = nur lesen):
timeout 60 socat -u UNIX-CONNECT:/var/run/qemu-server/<VMID>.serial0 -
```

Das hängt `console=tty0 console=ttyS0,115200n8 earlycon=uart,io,0x3f8,115200n8` an alle syslinux-`append`-Zeilen **und** die Kernel-Zeilen in `grub.cfg` (idempotent: kein Doppel-Eintrag) und legt `serial0` an. Wo der Kernel earlycon unterstützt (iris/apu), erscheint das Kernel-Log **per `qm terminal`** (und auf tty0); `earlycon` ist nötig, weil der FydeOS-Kernel keine 8250-Serienkonsole eingebaut hat. **Achtung slim:** Der slim-Kernel liefert auch mit `earlycon` kein serielles Kernel-Log – der Socket bleibt leer (bzw. es kommen nur OVMF-Firmware-Zeilen wie `BdsDxe`); das ist **kein** Boot-Hänger. Der Boot-Watch filtert OVMF-Zeilen heraus und meldet bei stummer Konsole ausdrücklich, dass slim trotzdem booten kann. Direkt nach dem Start liest der Boot-Watch 65 s Kernel-Log (Socket `<VMID>.serial0`, unidirektional via `socat -u`) und wertet es aus: bei `Waiting for root device`, `Kernel panic` (inkl. `invalid opcode`/AVX-Hinweis auf `slim`), `No bootable device` oder stummer Konsole stehen die passenden Fix-Befehle sofort im Terminal.

## Storage voll? Platzprüfung, Auto-Ausweich und Aufräumen

Der Installer prüft vor `qm create` die echte Größe des entpackten Images gegen den freien Platz der Ziel-Storage (5 % Puffer):

- **Auto-Auswahl (`--storage` nicht gesetzt):** Reicht der Platz nicht, sucht das Script ein anderes aktives Storage mit `images`-Content (Reihenfolge `local-lvm` → `local-zfs` → `local` → weitere) und weicht automatisch aus – mit klarer Log-Zeile, welches Storage warum genommen wurde. Beispiel: `local-lvm` ist zu voll (95 %+), `local` hat `images`-Content und genug Platz → die VM landet auf `local`.
- **Kein Storage mit genug Platz:** Abbruch mit Kandidatenliste (frei vs. Bedarf), **bevor** eine VM angelegt wird. Das heruntergeladene/entpackte Image bleibt in `/var/tmp/fygoos-install` zwischengespeichert; nach dem Platzschaffen einfach neu starten (Cache wird per SHA-256 bzw. Eintragsgröße geprüft und wiederverwendet).
- **`--storage` explizit gesetzt:** Kein stiller Ausweich – Abbruch mit derselben Meldung. `FORCE=1` (oder `--force`) überspringt die Platzprüfung auf eigenes Risiko (kann einen Thin-Pool füllen und laufende VMs/LXCs ausbremsen).
- **`local` als VM-Storage nutzen:** `local` ist eine Dir-Storage auf dem Root-Dateisystem und hat standardmäßig oft keinen `images`-Content. Aktivieren und prüfen:
  ```bash
  pvesm set local --content iso,vztmpl,backup,snippets,rootdir,images
  pvesm status --content images
  ```
  Achtung: Auf `local` teilen sich VM-Disks, LXC-Dateien und `/var/tmp` den Root-Platz – vorher `df -h /` prüfen.
- **Thin-Pool (`local-lvm`) entlasten:** `lvs -a -o lv_name,lv_size,data_percent` zeigt die Belegung; gestoppte VMs/LXCs prüfen oder nicht mehr gebrauchte per `qm destroy <ID> --purge` entfernen. Der Installer warnt schon beim interaktiven Start, wenn `Data%` über ~85 % liegt.
- **Abgebrochenes Entpacken:** Wurde ein früherer Lauf beim `unzip` unterbrochen (z. B. SSH getrennt), liegt ein unvollständiges `.bin` herum. Der Installer vergleicht die entpackte Datei mit der Eintragsgröße aus dem ZIP und entpackt bei Abweichung automatisch neu – vorher wurde eine 884-MB-Ruine als „fertig entpackt" importiert.

## Bestehende VM prüfen: --doctor

```bash
bash fygoos.sh --doctor --vmid 109          # nur prüfen, Fix-Befehle werden ausgegeben
bash fygoos.sh --doctor --vmid 109 --fix    # prüfen + automatisch beheben (RAM, serial0, ESP-Patches)
```

Der Doctor prüft `memory` (Fix: 8192), `efidisk0`-Secure-Boot-Keys, `serial0`, ob `nomodeset` **wirklich** in der `grub.cfg` steht (Fix: nachtragen), ob die Console-Doppelbelegung (tty0+ttyS0) sitzt (Fix: ergänzen), liest 45 s Kernel-Log von der seriellen Konsole und sagt bei `Waiting for root device` / Panic / stummer Konsole exakt, welcher Befehl als Nächstes hilft – fertig zum Kopieren, mit echter VMID und Disk-ID. Kein Neuinstallations-Zwang mehr.

## Headless Server-Modus (ohne Desktop)

```bash
bash fygoos.sh --headless   # oder HEADLESS=1 ... (auch in den Prompts als Frage)
```

Setzt `VGA=none` + `SERIAL_CONSOLE=1` (die serielle Konsole und der Boot-Watch laufen dadurch automatisch mit): kein noVNC-Bild (bleibt schwarz — normal!), Zugriff per `qm terminal <VMID>`, SSH sobald Netz oben und `sshd` läuft. Hinweis: FygoOS kennt offiziell keinen Server-Modus — das ist Desktop-OS ohne Grafikkarte; und der slim-Kernel schreibt nicht auf die serielle Konsole (bei slim also weder noVNC-Bild noch Serial-Log – Fortschritt nur über Disk-/STATE-Aktivität und ARP/DHCP prüfbar). Ob `sshd` läuft und welche Zugangsdaten gelten, zeigt der erste Boot per `qm terminal` (iris/apu) bzw. muss über das Netz geprüft werden. Fährt die VM nicht hoch: `bash fygoos.sh --doctor --vmid <ID> --fix`.

## Neu installieren / Variante wechseln (ohne Altlasten)

```bash
qm stop <ID> && qm destroy <ID> --purge   # alte VM weg (spart Thin-Pool-Platz)
VARIANT=auto VGA=std BIOS=ovmf bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/FygoOS-Proxmox/main/install/fygoos.sh)"
# VARIANT: auto (Default, lscpu: kein AVX→slim, AMD→apu, Celeron/Pentium mit AVX→iris, Intel→iris) | apu | iris | slim | legacy
#          nur legacy hat keinen Direkt-Link → .bin.zip manuell laden, scp nach /var/tmp,
#          dann IMAGE_URL=file:///var/tmp/<datei>.bin.zip ...
# GRUB-Tweak abschalten: GRUB_TWEAK=0 ...  bzw.  bash fygoos.sh --no-grub-tweak
# Weitere Wege: --boot-disk sata|virtio|scsi, --bios ovmf|seabios, --serial-console (Kernel-Log)
```

Erwartete Schlussausgabe (Beispiel; BRIDGE/BOOT_DISK/BIOS/VGA je nach Optionen):

```text
[OK] Bootdisk sata0 vorhanden.
[OK] onboot gesetzt (reboot-sicher).
[OK] VM läuft (qm status = running).

════════════════ FYGOOS VM ERSTELLT ════════════════
  VM       : 100 (fygoos) – 4 vCPU (host) / 8192 MB / 32G
  Storage  : local-lvm (sata0, Boot order=sata0, BIOS=ovmf, onboot: gesetzt (reboot-sicher))
  IP       : <noch keine – ARP/DHCP prüfen (qm config 100 | grep net0; ip neigh)>
  Zugriff  : KEINE Web-UI (FygoOS ist ein Desktop-OS!). noVNC zeigt ohne GPU-Passthrough
             meist nur OVMF-Logo/Spinner (v23-PC-Images haben keinen DRM-Treiber für QEMU-VGA).
             Desktop nur mit echter GPU: --vga none + --hostpci0 <PCI>,pcie=1 (z. B. RX550).
  Starten  : qm start 100     Stoppen: qm stop 100     Konfig: qm config 100
  GRUB-Tweak: nomodeset aktiv (Nx gepatcht, .orig-Backup)
  Log      : /tmp/fygoos-install-…log

  ── WAS NUN? (erster Boot) ──
  1) Konsole öffnen …   2) Diagnose: bash fygoos.sh --doctor --vmid 100 --fix   …
  Deinstall: qm stop 100 && qm destroy 100 --purge
═════════════════════════════════════════════════════
```

Mit `--dry-run` lautet die Überschrift stattdessen „FYGOOS VM – DRY-RUN (nichts geändert)" – die Bilanz behauptet dann keine erstellte VM.

## Wichtig: Grafik / noVNC (bekannt aus dem Forum + Live-Test)

**Ohne GPU-Passthrough gibt es kein FydeOS-Bild im noVNC.** Die FydeOS-for-PC-v23-Kernel bringen nur `i915`, `nouveau`, `udl` und `vgem` als DRM-Treiber mit – **keinen** Treiber für QEMU-VGA (`bochs`/`virtio_gpu`/`qxl`/`vmware`/`simpledrm`). Unter KVM mit `vga std|virtio|qxl|vmware|cirrus` bleibt der Framebuffer daher leer: Im noVNC sieht man nur das OVMF-Firmware-Logo/den Spinner, obwohl das OS im Hintergrund bootet (Live-Test: die STATE-Partition wird fortlaufend beschrieben). Auch `nomodeset` hilft dagegen nicht – es verhindert nur einen Grafik-Init-Hänger.

Der Desktop braucht eine **physische GPU per PCI-Passthrough** (im Forum bewährt: RX550):

```bash
qm set 100 --cpu host          # falls nicht schon host
qm set 100 --memory 8192       # mehr RAM
qm set 100 --vga none          # internes VGA aus + echte GPU per PCI-Passthrough
lspci | grep -i vga            # PCI-Adresse suchen
qm set 100 --hostpci0 <PCI>,pcie=1
```

Ohne GPU-Passthrough bleibt die VM headless nutzbar (SSH sobald Netz/sshd oben, ARP/DHCP prüfen); der Installer kann fehlenden GPU-Support nicht wegzaubern. Details zu Varianten und AVX stehen oben in der Tabelle und im Abschnitt „Kernel-Panic“ beim Doctor.

## Reboot-Test (Reboot-sicher belegen)

```bash
VM=100
qm reboot $VM
sleep 90
qm status $VM   # erwartet: status: running
```

## Update / Deinstall

```bash
bash fygoos.sh --vmid 100 --image-url https://download.fydeos.io/PFAD/neues-image.bin.zip   # Update: neue VM aus neuem Image (In-Place-Upgrade gibt es nicht)
qm stop 100 && qm destroy 100 --purge                            # Deinstall
```

## Debugging

- Jeder Fehler gibt Befehl + Zeile + Exit-Code aus, Voll-Log unter `/tmp/fygoos-install-*.log`. Wurde die VM schon angelegt, nennt die Fehlermeldung auch den Aufräum- bzw. Doctor-Befehl.
- `bash fygoos.sh --debug` für `bash -x`-Trace.
- Bestehende VM klemmt? `bash fygoos.sh --doctor --vmid <ID>` (nur prüfen) bzw. `--fix` (reparieren + Kernel-Log auswerten) — siehe oben.
- Häufig: falsche Image-Variante (AVX-lose CPUs wie Celeron J4105 brauchen `slim`, sonst `invalid opcode` in `libselinux`/`init`), SeaBIOS statt OVMF, `cpu: kvm64` statt `host`, zu wenig RAM, Netz mit `virtio` (die PC-Images haben keinen `virtio_net`-Treiber – Default ist deshalb `e1000`), Bootdisk `virtio0` (FydeOS-Kernel hat keinen eingebauten VirtIO-Block-Treiber – `sata0` verwenden), kein Bild im noVNC ohne GPU-Passthrough (siehe oben), stumme serielle Konsole bei `slim` (normal, kein Hänger).

## Dateien

- `install/fygoos.sh` – Proxmox-Einzeiler (Host, root).
- `web/` – React+Vite-Installer-Konfigurator (GitHub Pages, deploy per Workflow).
- `.github/workflows/pages.yml` – baut `web/` und deployt nach GitHub Pages.
- `.github/workflows/shellcheck.yml` – `bash -n` + Shellcheck für `install/fygoos.sh` bei jedem Push.
