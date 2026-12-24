'use client'

import { Suspense, useCallback, useEffect, useMemo, useState } from 'react'
import { useSearchParams } from 'next/navigation'

const ALLOWED_CALLBACK = 'com.konradgnat.luminalog://wallet-callback'

interface EthereumProvider {
  request: (args: { method: string; params?: unknown[] }) => Promise<unknown>
}

function decodeBase64Url(input: string): string {
  const padded = input.replace(/-/g, '+').replace(/_/g, '/') + '='.repeat((4 - (input.length % 4)) % 4)
  const binary = atob(padded)
  const bytes = Uint8Array.from(binary, (c) => c.charCodeAt(0))
  return new TextDecoder().decode(bytes)
}

function utf8ToHex(text: string): string {
  const bytes = new TextEncoder().encode(text)
  return '0x' + Array.from(bytes, (b) => b.toString(16).padStart(2, '0')).join('')
}

function WalletHandoffInner() {
  const params = useSearchParams()
  const action = params.get('action') ?? 'connect'
  const state = params.get('state') ?? ''
  const callback = params.get('callback') ?? ''
  const requestedAddress = params.get('address') ?? ''
  const encodedMessage = params.get('message') ?? ''

  const [status, setStatus] = useState<'idle' | 'working' | 'done' | 'error'>('idle')
  const [errorMessage, setErrorMessage] = useState<string | null>(null)

  const callbackValid = callback === ALLOWED_CALLBACK && state.length >= 16

  const decodedMessage = useMemo(() => {
    if (!encodedMessage) return null
    try {
      return decodeBase64Url(encodedMessage)
    } catch {
      return null
    }
  }, [encodedMessage])

  const redirectToApp = useCallback(
    (payload: Record<string, string>) => {
      const query = new URLSearchParams({ action, state, ...payload })
      window.location.href = `${ALLOWED_CALLBACK}?${query.toString()}`
    },
    [action, state],
  )

  const runWalletAction = useCallback(async () => {
    if (!callbackValid) {
      setErrorMessage('Invalid handoff request. Please restart wallet sign-in from the Argo Mac app.')
      setStatus('error')
      return
    }
    const ethereum = (window as unknown as { ethereum?: EthereumProvider }).ethereum
    if (!ethereum) {
      setErrorMessage('No Ethereum wallet extension was detected in this browser (e.g., MetaMask, Rabby, or Coinbase Wallet).')
      setStatus('error')
      return
    }

    setStatus('working')
    setErrorMessage(null)

    try {
      if (action === 'connect') {
        const accounts = (await ethereum.request({ method: 'eth_requestAccounts' })) as string[]
        const address = accounts?.[0]
        if (!address || !/^0x[0-9a-fA-F]{40}$/.test(address)) {
          throw new Error('No Ethereum account was returned by your wallet.')
        }
        setStatus('done')
        redirectToApp({ address })
      } else if (action === 'sign') {
        if (!decodedMessage) {
          throw new Error('Missing or malformed message to sign.')
        }
        const accounts = (await ethereum.request({ method: 'eth_requestAccounts' })) as string[]
        const signer = requestedAddress || accounts?.[0]
        if (!signer || !/^0x[0-9a-fA-F]{40}$/.test(signer)) {
          throw new Error('Could not determine the signing wallet address.')
        }
        const signature = (await ethereum.request({
          method: 'personal_sign',
          params: [utf8ToHex(decodedMessage), signer],
        })) as string
        if (!signature || !signature.startsWith('0x')) {
          throw new Error('Wallet did not return a valid signature.')
        }
        setStatus('done')
        redirectToApp({ signature })
      } else {
        throw new Error(`Unsupported wallet action: ${action}`)
      }
    } catch (err: unknown) {
      const code = (err as { code?: number })?.code
      if (code === 4001) {
        setStatus('error')
        setErrorMessage('Request declined in wallet.')
        redirectToApp({ error: 'rejected' })
        return
      }
      setStatus('error')
      setErrorMessage(err instanceof Error ? err.message : 'Wallet request failed.')
    }
  }, [action, callbackValid, decodedMessage, redirectToApp, requestedAddress])

  useEffect(() => {
    if (!callbackValid) {
      setErrorMessage('Invalid handoff parameters. Return to the Argo Mac app and try again.')
      setStatus('error')
    }
  }, [callbackValid])

  return (
    <main className="min-h-screen flex items-center justify-center bg-[#F4F0E9] text-[#1F1A14] p-6">
      <div className="w-full max-w-md rounded-lg border border-[#E2DACB] bg-white p-6 space-y-4">
        <div className="space-y-1">
          <p className="text-xs font-semibold uppercase tracking-widest text-[#7A6F60]">
            Argo for macOS
          </p>
          <h1 className="text-2xl font-serif font-semibold">
            {action === 'sign' ? 'Sign with your wallet' : 'Connect your Ethereum wallet'}
          </h1>
          <p className="text-sm text-[#5A5043]">
            {action === 'sign'
              ? 'Approve the signature request in your browser wallet to return to Argo.'
              : 'Connect an Ethereum wallet in this browser to sign in to Argo on your Mac.'}
          </p>
        </div>

        {decodedMessage && (
          <pre className="rounded-md bg-[#F4F0E9] border border-[#E2DACB] p-3 text-xs font-mono whitespace-pre-wrap break-words max-h-48 overflow-auto">
            {decodedMessage}
          </pre>
        )}

        {errorMessage && (
          <p className="text-sm text-[#B85A1A] bg-[#F6E3D3] rounded-md p-3">
            {errorMessage}
          </p>
        )}

        {status === 'done' ? (
          <p className="text-sm text-[#5A5043]">
            Returning to Argo… You may close this window if it does not close automatically.
          </p>
        ) : (
          <div className="flex gap-3">
            <button
              type="button"
              disabled={!callbackValid || status === 'working'}
              onClick={runWalletAction}
              className="flex-1 rounded-lg bg-[#B85A1A] text-white text-sm font-semibold py-2.5 px-4 disabled:opacity-50"
            >
              {status === 'working'
                ? 'Waiting for wallet…'
                : action === 'sign'
                  ? 'Sign Message'
                  : 'Connect Wallet'}
            </button>
            <button
              type="button"
              onClick={() => redirectToApp({ error: 'cancelled' })}
              className="rounded-lg border border-[#E2DACB] text-sm font-medium py-2.5 px-4 text-[#5A5043]"
            >
              Cancel
            </button>
          </div>
        )}
      </div>
    </main>
  )
}

export default function WalletHandoffPage() {
  return (
    <Suspense fallback={<main className="min-h-screen bg-[#F4F0E9]" />}>
      <WalletHandoffInner />
    </Suspense>
  )
}
