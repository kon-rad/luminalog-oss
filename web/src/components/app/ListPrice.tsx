'use client'

import { useEffect, useState } from 'react'

// Public prices are examples in USD. Only signed-in checkout has a storefront.
export default function ListPrice({ amount }: { amount: number }) {
  const [locale, setLocale] = useState('en-US')
  useEffect(() => setLocale(navigator.language), [])
  return (
    <>
      {new Intl.NumberFormat(locale, {
        style: 'currency',
        currency: 'USD',
        currencyDisplay: 'code',
      }).format(amount)}
    </>
  )
}
