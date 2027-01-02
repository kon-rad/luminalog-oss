'use client'

import Image from 'next/image'
import Link from 'next/link'
import { usePathname } from 'next/navigation'
import { House, BookText, MessageCircle, Settings, Plus } from 'lucide-react'
import { useAuth } from '@/lib/auth-context'
import { useSession } from '@/lib/session/session-context'

const TABS = [
  { href: '/home', label: 'Home', Icon: House },
  { href: '/journal', label: 'Journal', Icon: BookText },
  { href: '/chats', label: 'Chats', Icon: MessageCircle },
  { href: '/settings', label: 'Settings', Icon: Settings },
] as const

export const SIDEBAR_WIDTH = 260

export default function Sidebar() {
  const pathname = usePathname() ?? ''
  const isActive = (href: string) => pathname === href || pathname.startsWith(`${href}/`)

  return (
    <aside
      className="fixed inset-y-0 left-0 z-40 hidden flex-col overflow-y-auto lg:flex"
      style={{
        width: SIDEBAR_WIDTH,
        background: 'var(--bgElev)',
        borderRight: '1px solid var(--hairline)',
      }}
    >
      {/* Wordmark */}
      <Link href="/home" className="flex items-center gap-2.5 px-6 pt-7">
        <span style={{ width: 30, height: 30, borderRadius: 9, overflow: 'hidden', display: 'block' }}>
          <Image unoptimized src="/logo.png" width={30} height={30} alt="Argo" />
        </span>
        <span className="serif text-lg font-semibold" style={{ color: 'var(--text)', letterSpacing: '-0.02em' }}>
          Argo
        </span>
      </Link>

      {/* Primary CTA */}
      <div className="px-4 pt-6">
        <Link
          href="/create"
          className="flex h-11 w-full items-center justify-center gap-2 rounded-btn font-sans text-sm font-semibold text-white transition-transform duration-150 hover:-translate-y-0.5"
          style={{
            background: 'var(--accent)', color: 'var(--onAccent)',

          }}
        >
          <Plus size={18} strokeWidth={2.25} />
          New entry
        </Link>
      </div>

      {/* Destinations */}
      <nav className="flex flex-col gap-1 px-3 pt-6">
        {TABS.map(({ href, label, Icon }) => {
          const active = isActive(href)
          return (
            <Link
              key={href}
              aria-current={active ? 'page' : undefined}
              href={href}
              className="flex items-center gap-3 rounded-btn px-3 min-h-11 py-2.5 font-sans text-base font-medium transition-colors duration-150"
              style={{
                background: active ? 'var(--accentTint)' : 'transparent',
                color: active ? 'var(--accentDeep)' : 'var(--text2)',
              }}
            >
              <Icon size={20} strokeWidth={1.9} color={active ? 'var(--accent)' : 'var(--text2)'} />
              {label}
            </Link>
          )
        })}
      </nav>

      <div className="flex-1" />


      <div className="flex flex-col gap-3 px-4 pb-6">

        <ProfileRow />
      </div>
    </aside>
  )
}

function ProfileRow() {
  const { user } = useAuth()
  const { profile } = useSession()

  const name = profile?.displayName?.trim() || user?.displayName || 'You'
  const initials =
    name === 'You'
      ? user?.email?.[0]?.toUpperCase() || 'Y'
      : name
          .split(/\s+/)
          .map((n) => n[0])
          .join('')
          .slice(0, 2)
          .toUpperCase()

  return (
    <Link href="/settings" className="flex items-center gap-3 border-t border-[var(--hairline)] px-1 pt-4">
      {user?.photoURL ? (
        <Image
          src={user.photoURL}
          width={36}
          height={36}
          alt={name}
          className="rounded-full"
          style={{ border: '1px solid var(--hairline2)' }}
        />
      ) : (
        <span
          className="flex h-9 w-9 shrink-0 items-center justify-center rounded-full font-sans text-xs font-bold text-white"
          style={{ background: 'var(--accent)', color: 'var(--onAccent)' }}
        >
          {initials}
        </span>
      )}
      <div className="min-w-0">
        <p className="truncate font-sans text-sm font-semibold" style={{ color: 'var(--text)' }}>
          {name}
        </p>
        <p className="font-sans text-xs" style={{ color: 'var(--text3)' }}>
          My account
        </p>
      </div>
    </Link>
  )
}
