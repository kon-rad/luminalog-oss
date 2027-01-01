import express, { Router } from 'express'
import { firebaseAuth } from '../middleware/firebaseAuth'
import { requireAiConsent } from '../middleware/requireAiConsent'
import { imageHandler } from '../services/turnImage'

// Authenticate before parsing photo bytes. Never forward parser diagnostics
// (which can include a substring of the body) to the default Express handler.
export const chatImageRouter = Router()
const parse = express.json({limit:'3mb',inflate:false})
chatImageRouter.post('/',firebaseAuth,requireAiConsent,(req,res,next)=>{
  res.set('Cache-Control','no-store')
  if (req.get('X-Argo-AI-Consent')!=='granted') return void res.sendStatus(403)
  parse(req,res,err=>{ if (err) res.sendStatus(400); else next() })
},imageHandler)
