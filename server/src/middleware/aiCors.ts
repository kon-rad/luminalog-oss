import type { RequestHandler } from 'express'

// Bearer authentication is required by the routes. No cookie credentials are
// exposed, so browser clients may use these API routes from any origin.
export const aiCors: RequestHandler = (req, res, next) => {
  res.setHeader('Access-Control-Allow-Origin', '*')
  res.setHeader('Access-Control-Allow-Methods', 'GET, POST, OPTIONS')
  res.setHeader('Access-Control-Allow-Headers', 'Authorization, Content-Type, X-Argo-AI-Provider, X-Argo-AI-Model, X-Argo-AI-Key, X-Argo-AI-Base-URL, X-Argo-AI-Consent, X-Argo-Capabilities, X-Argo-AI-Origin, X-Argo-Operation-Id')
  res.setHeader('Access-Control-Expose-Headers', 'X-Argo-AI-Scope')
  if (req.method === 'OPTIONS') { res.sendStatus(204); return }
  next()
}
