const FEATURES = [
  {
    title: 'Preflight vor qm create',
    text: 'Image-URL wird per Range-Request (1 KB) geprüft, bevor irgendetwas angelegt wird – eine falsche Variante hinterlässt keine VM-Leiche.',
  },
  {
    title: 'SHA-256-Prüfung',
    text: 'Die apu/iris/slim-Downloads werden gegen die offiziellen Checksummen geprüft; abgebrochene ZIPs entlarvt unzip -l in Sekunden.',
  },
  {
    title: 'Thin-Pool-Wache',
    text: 'Vor der Abfrage zeigt der Installer die LVM-Thin-Füllstände; vor qm create prüft er die echte Image-Größe gegen den freien Platz der Ziel-Storage und weicht bei Auto-Auswahl auf ein Storage mit genug Platz aus. Data% über ~85 % = kritisch – Lehre aus einem vollgelaufenen pve/data.',
  },
  {
    title: 'GRUB-/syslinux-Tweak',
    text: 'i915.modeset=0 + nomodeset auf der ESP (QEMU hat keine Intel-GPU). grub.cfg und syslinux/*.cfg werden als *.orig gesichert, dm-verity bleibt unangetastet.',
  },
  {
    title: 'Serial-Console-Debug',
    text: 'console=tty0 + ttyS0 + earlycon in grub.cfg und syslinux (idempotent) + serial0 – Kernel-Log per qm terminal (iris/apu) und OVMF-Firmware-Zeilen werden gefiltert. Ein Boot-Watch liest nach dem Start 65 s über den QEMU-Socket .serial0 mit und wertet aus (inkl. AVX-/invalid-opcode-Hinweis; slim bleibt seriell stumm und wird nicht als Hänger fehlgedeutet).',
  },
  {
    title: 'Doctor statt Neuinstallation',
    text: 'Nächste freie VMID, Abbruch statt Überschreiben, --dry-run – und hängt eine fertige VM, prüft und repariert --doctor sie in-place (inkl. Kernel-Log-Auswertung mit fertigen Fix-Befehlen).',
  },
]

export function Features() {
  return (
    <div className="feature-grid">
      {FEATURES.map((f) => (
        <article key={f.title} className="feature-card">
          <h3>{f.title}</h3>
          <p>{f.text}</p>
        </article>
      ))}
    </div>
  )
}
