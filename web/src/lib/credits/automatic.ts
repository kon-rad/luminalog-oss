export function automaticEnabled(uid: string) {
  try {
    return localStorage.getItem('argo.autoAI.' + uid) !== 'off'
  } catch {
    return true
  }
}

export function setAutomatic(uid: string, enabled: boolean) {
  localStorage.setItem('argo.autoAI.' + uid, enabled ? 'on' : 'off')
}
