/** Marks an existing RevenueCat customer; does not delete their billing history. */
export async function markRevenueCatAccountDeleted(
  uid: string,
  projectID: string,
  secret: string,
  request: typeof fetch = fetch,
): Promise<'marked' | 'not_found'> {
  if (!uid || !projectID || !secret) throw new Error('RevenueCat deletion marking is not configured')
  const url = `https://api.revenuecat.com/v2/projects/${encodeURIComponent(projectID)}/customers/${encodeURIComponent(uid)}/attributes`
  const response = await request(url, {
    method: 'POST',
    headers: { Authorization: `Bearer ${secret}`, 'Content-Type': 'application/json' },
    body: JSON.stringify({ attributes: [{ name: 'argo_account_status', value: 'deleted' }] }),
  })
  if (response.status === 404) return 'not_found'
  if (!response.ok) throw new Error('RevenueCat customer marking failed')
  return 'marked'
}
