import type { ReactNode } from 'react'

interface Item {
  summary: string
  children: ReactNode
}

function Item({ summary, children }: Item) {
  return (
    <details className="trouble-item">
      <summary>
        {summary}
        <span className="chev" aria-hidden="true" />
      </summary>
      <div className="trouble-body">{children}</div>
    </details>
  )
}

function Cmd({ children }: { children: string }) {
  return (
    <pre className="cmd">
      <code>{children}</code>
    </pre>
  )
}

export function Troubleshooting() {
  return (
    <div className="trouble-list">
      <Item summary="VM hängt beim Boot – reparieren statt neu installieren">
        <p>
          Der Doctor prüft die bestehende VM (RAM, efidisk-Keys, serial0, ob <code>nomodeset</code> und die
          Console wirklich in der <code>grub.cfg</code> stehen) und liest das Kernel-Log von der seriellen
          Konsole. Mit <code>--fix</code> repariert er automatisch, startet die VM neu und testet den Boot selbst:
        </p>
        <Cmd>{`bash -c "$(wget -qLO - https://raw.githubusercontent.com/HatchetMan111/FygoOS-Proxmox/main/install/fygoos.sh)" fygoos.sh --doctor --vmid 109 --fix`}</Cmd>
        <p>
          VMID anpassen. Bei <code>Waiting for root device</code>, Kernel-Panic oder stummer Konsole druckt der
          Doctor die passenden nächsten Befehle fertig zum Kopieren aus — inklusive echter Disk-ID.
        </p>
      </Item>

      <Item summary="Schwarzer Bildschirm / kein Desktop im noVNC">
        <p>
          <strong>ohne GPU-Passthrough gibt es kein FydeOS-Bild im noVNC:</strong> Die v23-PC-Images bringen
          keinen DRM-Treiber für QEMU-VGA mit (nur i915, nouveau, udl) – im noVNC bleibt es beim
          OVMF-Logo/Spinner, obwohl die VM bootet. Für einen Desktop braucht es eine physische GPU:
        </p>
        <Cmd>{`qm set 100 --cpu host      # falls nicht schon host
qm set 100 --memory 8192   # mehr RAM
qm set 100 --vga none      # internes VGA aus + echte GPU per PCI-Passthrough
lspci | grep -i vga        # PCI-Adresse suchen
qm set 100 --hostpci0 <PCI>,pcie=1   # Forum: RX550 funktioniert`}</Cmd>
        <p>
          Ohne GPU-Passthrough bleibt die VM headless nutzbar (ARP/DHCP prüfen, SSH sobald sshd läuft). Außerdem
          gilt: <code>auto</code> wählt bei CPUs ohne AVX (z. B. Celeron J4105) automatisch <code>slim</code>, sonst
          panickt <code>iris</code> mit <code>invalid opcode</code>.
        </p>
      </Item>

      <Item summary="VM hat kein Netz">
        <p>
          <code>e1000</code> ist der Default, denn die v23-PC-Images haben keinen <code>virtio_net</code>-Treiber.
          Läuft die VM mit <code>virtio</code>, auf <code>e1000</code> wechseln und neu starten:
        </p>
        <Cmd>{`qm set 100 --delete net0
qm set 100 --net0 e1000,bridge=vmbr0
qm start 100`}</Cmd>
        <p>
          IP per <code>ip neigh</code> auf dem Host prüfen. In FygoOS (mit GPU-Passthrough):
          <kbd>Strg</kbd>+<kbd>Alt</kbd>+<kbd>F2</kbd> → Shell → <code>ifconfig eth0</code>.
        </p>
      </Item>

      <Item summary="Kernel-Panic „invalid opcode“ / AVX fehlt">
        <p>
          FydeOS <code>iris</code>/<code>apu</code> nutzen AVX-Instruktionen (<code>libselinux</code>). CPUs ohne
          AVX-Flag – z. B. Celeron J4105/N4100 (Gemini Lake) – panicken in <code>init</code> mit{' '}
          <code>invalid opcode</code>. <code>auto</code> erkennt das per <code>lscpu</code> und nimmt <code>slim</code>;
          bei manueller Variante entsprechend:
        </p>
        <Cmd>{`VARIANT=slim bash -c "$(wget -qLO - \\
  https://raw.githubusercontent.com/HatchetMan111/FygoOS-Proxmox/main/install/fygoos.sh)"`}</Cmd>
      </Item>

      <Item summary="Kernel-Log mitlesen (Serial Console)">
        <p>
          Mit Serial-Console hängt der Installer{' '}
          <code>console=tty0 console=ttyS0,115200n8 earlycon=uart,io,0x3f8,115200n8</code> an die Kernel-Zeilen in{' '}
          <code>grub.cfg</code> und an alle syslinux-Appends (idempotent) – das Log erscheint dadurch per{' '}
          <code>qm terminal</code> (<code>earlycon</code> ist nötig, der FydeOS-Kernel hat keine
          8250-Serienkonsole eingebaut). <strong>Achtung slim:</strong> Der slim-Kernel bleibt auch mit{' '}
          <code>earlycon</code> seriell stumm – das ist kein Hänger. OVMF-Firmware-Zeilen (<code>BdsDxe</code>) werden
          vom Boot-Watch gefiltert:
        </p>
        <Cmd>{`bash fygoos.sh --serial-console
qm terminal 100     # Kernel-Log live (beenden: Strg+O)
timeout 60 socat -u UNIX-CONNECT:/var/run/qemu-server/100.serial0 -   # nicht-interaktiv (QEMU-Socket .serial0)`}</Cmd>
        <p>
          Die letzten Zeilen vor dem Stillstand nennen die echte Ursache (<code>Waiting for root device</code>,{' '}
          <code>Kernel panic</code>, <code>invalid opcode</code>, Treiber-Fehler).
        </p>
      </Item>

      <Item summary="Neu installieren / Variante wechseln">
        <p>Ein In-Place-Upgrade gibt es nicht – neue VM aus neuem Image:</p>
        <Cmd>{`qm stop 100 && qm destroy 100 --purge   # spart Thin-Pool-Platz
VARIANT=iris NIC=e1000 bash -c "$(wget -qLO - \\
  https://raw.githubusercontent.com/HatchetMan111/FygoOS-Proxmox/main/install/fygoos.sh)"`}</Cmd>
      </Item>

      <Item summary="Reboot-Sicherheit belegen">
        <Cmd>{`qm reboot 100
sleep 90
qm status 100    # erwartet: status: running (onboot=1 ist gesetzt)`}</Cmd>
      </Item>

      <Item summary="VM wieder loswerden">
        <Cmd>{`qm stop 100 && qm destroy 100 --purge`}</Cmd>
        <p>Gibt Disk und efidisk im Thin-Pool frei. Das Download-Cache-Verzeichnis <code>/var/tmp/fygoos-install</code> räumt der Installer selbst auf.</p>
      </Item>
    </div>
  )
}
