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
  if (response.status === 404) {
    // A missing project and missing customer can both return 404. A successful
    // project-scoped list proves the configured project is reachable before we
    // accept that this user has no customer record to mark.
    const project = await request(`https://api.revenuecat.com/v2/projects/${encodeURIComponent(projectID)}/customers?limit=1&search=${encodeURIComponent(uid)}`, {
      method: 'GET', headers: { Authorization: `Bearer ${secret}` },
    })
    if (!project.ok) throw new Error('RevenueCat project could not be verified')
    const list = await project.json() as { items?: unknown }
    if (!Array.isArray(list.items) || list.items.length > 0) throw new Error('RevenueCat customer identity could not be resolved')
    return 'not_found'
  }
  if (!response.ok) throw new Error('RevenueCat customer marking failed')
  return 'marked'
}
