'use client'

import { ReactNode } from 'react'
import BottomNav from '@/components/app/BottomNav'
import Sidebar from '@/components/app/Sidebar'

export default function AppShell({ children }: { children: ReactNode }) {
  return (
    <div className="journal-shell min-h-screen" style={{ background: 'var(--bg)' }}>
      <Sidebar />
      <div className="lg:pl-[260px]">
        <div className="app-content mx-auto px-4 pb-28 pt-5 sm:px-7 lg:pb-14 lg:pt-9">
          {children}
        </div>
      </div>
      <BottomNav />
    </div>
  )
}
