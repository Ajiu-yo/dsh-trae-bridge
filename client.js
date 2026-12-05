/**
 * Minimal Web client half: one switch in the composer dock.
 *
 * The switch is not cosmetic. The tools refuse to submit while it is OFF, so the user
 * has an explicit, visible gate in front of "DSH drives my desktop IDE". State lives
 * on the Host (state.json); the browser caches the last value only to label the button
 * before the first status round-trip.
 */
window.__ModuleLoader__.load({
  id: '@local/external-agent',
  factory(require) {
    const React = require('react')

    return {
      inject: ['slots', 'remote', 'remote.commands'],
      apply(ctx) {
        const h = React.createElement
        const STORAGE_KEY = 'dsh.external-agent.enabled'

        const styles = {
          row: { display: 'flex', alignItems: 'center', gap: 8, padding: '2px 2px', fontSize: 12 },
          button: {
            font: 'inherit',
            fontSize: 12,
            lineHeight: '18px',
            padding: '2px 10px',
            borderRadius: 999,
            cursor: 'pointer',
            border: '1px solid var(--dsw-alias-border-l2)',
            background: 'var(--dsw-alias-bg-layer-1)',
            color: 'var(--dsw-alias-label-primary)',
          },
          on: {
            border: '1px solid var(--dsw-alias-state-success-primary, #3f9d63)',
            color: 'var(--dsw-alias-state-success-primary, #3f9d63)',
          },
          err: { color: 'var(--dsw-alias-state-error-primary, #d44)', fontSize: 11 },
        }

        const readCached = () => {
          try {
            const raw = window.localStorage.getItem(STORAGE_KEY)
            return raw === null ? null : raw === '1'
          } catch {
            return null
          }
        }

        const writeCached = (value) => {
          try { window.localStorage.setItem(STORAGE_KEY, value ? '1' : '0') } catch { /* private mode */ }
        }

        function Toggle(props) {
          const sessionId = props && props.sessionId
          const [enabled, setEnabled] = React.useState(readCached)
          const [busy, setBusy] = React.useState(false)
          const [error, setError] = React.useState(null)

          const run = React.useCallback(async (line) => {
            const result = await ctx.remote.commands.execute(sessionId, line, [])
            if (!result || !result.ok) throw new Error('command failed')
            return result.value
          }, [sessionId])

          // One cheap status round-trip on first mount so a persisted OFF state is not
          // shown as ON. Commands are log-only: they never become model messages.
          React.useEffect(() => {
            if (!sessionId || enabled !== null) return undefined
            let cancelled = false
            ;(async () => {
              try {
                const value = await run('/external-agent status')
                const text = (value && value.result && value.result.text) || ''
                if (!cancelled) setEnabled(/\bON\b/.test(text) ? true : /\bOFF\b/.test(text) ? false : true)
              } catch {
                if (!cancelled) setEnabled(true)
              }
            })()
            return () => { cancelled = true }
          }, [sessionId, enabled, run])

          if (!sessionId) return null

          const toggle = async () => {
            if (busy) return
            const next = !enabled
            setBusy(true)
            setError(null)
            try {
              await run(`/external-agent ${next ? 'on' : 'off'}`)
              setEnabled(next)
              writeCached(next)
            } catch {
              setError('切换失败：请先打开一个会话')
            } finally {
              setBusy(false)
            }
          }

          const label = enabled ? '✓ 已开启对 Trae CN 的操作' : '开启对 Trae CN 的操作'
          return h('div', { style: styles.row },
            h('button', {
              type: 'button',
              onClick: toggle,
              disabled: busy,
              title: '等价命令：/external-agent on | off | status',
              style: enabled ? { ...styles.button, ...styles.on } : styles.button,
            }, busy ? '切换中…' : label),
            error ? h('span', { style: styles.err }, error) : null,
          )
        }

        ctx.slots.inject('conversation.composer.dock', () => ctx.slots.register({
          name: 'conversation.composer.dock',
          id: 'external-agent-toggle',
          order: 20,
          label: 'External agent',
        }, Toggle))
      },
    }
  },
})