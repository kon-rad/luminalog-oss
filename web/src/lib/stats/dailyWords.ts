
import type { Stats } from '@/lib/firestore/models'

/** Fixed daily journaling goal (~"Morning Pages", 750 words). */
export const GOAL_WORDS = 750

const pad2 = (n: number): string => (n < 10 ? `0${n}` : `${n}`)

/**
 * The user-timezone-local calendar day of `date` as a `YYYY-MM-DD` key.
 * Uses `en-CA` which formats as `YYYY-MM-DD`. Two instants share a local day
 * iff their keys are equal — the JS equivalent of `Calendar.isDate(_,
 * inSameDayAs:)` in that timezone.
 */
export const localDayKey = (date: Date, timezone: string): string =>
  new Intl.DateTimeFormat('en-CA', {
    timeZone: timezone,
    year: 'numeric',
    month: '2-digit',
    day: '2-digit',
  }).format(date)

/**
 * The `YYYY-MM-DD` key of the local calendar day BEFORE `date`'s local day.
 * We take the entry's local Y/M/D and decrement it as an abstract calendar
 * date using a neutral UTC vehicle (UTC has no DST and correct month/year
 * rollover), so this matches iOS `calendar.date(byAdding:.day,value:-1,...)`
 * without any offset/DST edge cases.
 */
export const localYesterdayKey = (date: Date, timezone: string): string => {
  const key = localDayKey(date, timezone)
  const [y, m, d] = key.split('-').map(Number)
  const prev = new Date(Date.UTC(y, m - 1, d) - 86_400_000)
  return `${prev.getUTCFullYear()}-${pad2(prev.getUTCMonth() + 1)}-${pad2(prev.getUTCDate())}`
}

export const nextStats = (
  current: Stats,
  wordCountDelta: number,
  entryDate: Date,
  timezone: string,
): Stats => {
  const next: Stats = { ...current }
  next.totalWords = current.totalWords + wordCountDelta

  const entryKey = localDayKey(entryDate, timezone)

  // Accumulate the day's running word total.
  if (current.goalDayDate && localDayKey(current.goalDayDate, timezone) === entryKey) {
    next.goalDayWords = current.goalDayWords + wordCountDelta
  } else {
    next.goalDayDate = entryDate
    next.goalDayWords = wordCountDelta
  }

  return next
}
