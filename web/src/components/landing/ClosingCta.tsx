import Image from 'next/image'
import AppStoreButton from '@/components/AppStoreButton'
import styles from './Hero.module.css'

export default function ClosingCta() {
  return (
    <section id="download" className={styles.download}>
      <div className="wrap">
        <div>
          <h2>What would you like to remember about today?</h2>
          <p>Free to download for iPhone with iOS 17 or later.</p>
        </div>
        <AppStoreButton variant="white" />
        <Image unoptimized src="/landing/argo-app-store.png" alt="Scan to download Argo" width={104} height={104} />
      </div>
    </section>
  )
}
