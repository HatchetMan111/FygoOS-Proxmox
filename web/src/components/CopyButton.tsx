import { useEffect, useRef, useState } from 'react'
import { IconCheck, IconCopy } from './Icons'

async function copyText(text: string): Promise<boolean> {
  try {
    await navigator.clipboard.writeText(text)
    return true
  } catch {
    // Fallback (http, alte Webviews): verstecktes Textarea + execCommand
    const ta = document.createElement('textarea')
    ta.value = text
    ta.setAttribute('readonly', '')
    ta.style.position = 'fixed'
    ta.style.opacity = '0'
    document.body.appendChild(ta)
    ta.select()
    try {
      ta.setSelectionRange(0, ta.value.length)
    } catch {
      /* ältere Browser ohne setSelectionRange */
    }
    let ok = false
    try {
      ok = document.execCommand('copy')
    } catch {
      ok = false
    }
    ta.remove()
    return ok
  }
}

interface Props {
  text: string
  label?: string
  disabled?: boolean
  disabledTitle?: string
}

export function CopyButton({ text, label = 'Kopieren', disabled, disabledTitle }: Props) {
  const [state, setState] = useState<'idle' | 'ok' | 'fail'>('idle')
  const timer = useRef<number | undefined>(undefined)

  useEffect(() => () => window.clearTimeout(timer.current), [])

  const flash = (s: 'ok' | 'fail') => {
    setState(s)
    window.clearTimeout(timer.current)
    timer.current = window.setTimeout(() => setState('idle'), 2000)
  }

  const onClick = async () => {
    flash((await copyText(text)) ? 'ok' : 'fail')
  }

  const cls = state === 'idle' ? 'btn-copy' : `btn-copy ${state}`
  const text2 = disabled ? 'Blockiert' : state === 'ok' ? 'Kopiert' : state === 'fail' ? 'Fehlgeschlagen' : label

  return (
    <button
      type="button"
      className={cls}
      onClick={onClick}
      disabled={disabled}
      title={disabled ? disabledTitle : undefined}
      aria-disabled={disabled || undefined}
    >
      {state === 'ok' ? <IconCheck /> : <IconCopy />}
      <span>{text2}</span>
    </button>
  )
}
