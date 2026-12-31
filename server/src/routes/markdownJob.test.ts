import express from 'express'
import type { AddressInfo } from 'node:net'
import { once } from 'node:events'
import { expect,it,vi } from 'vitest'
import { markdownJobRouter } from './markdownJob'

vi.mock('../config',()=>({config:{AWS_S3_BUCKET:'local'}}))
vi.mock('../middleware/firebaseAuth',()=>({
  firebaseAuth:(req:any,res:any,next:any)=>{
    if (!req.headers.authorization) return res.sendStatus(401)
    req.uid=req.headers.authorization
    next()
  }
}))
vi.mock('../db/journalDb',()=>({journalPool:()=>({})}))
vi.mock('../services/vault/catalogStore',()=>({
  SqlCatalogStore:class {
    async getAccount(){return {backend:'vault',storageKind:'argo_s3',storageGeneration:1,headRevision:10}}
  }
}))
vi.mock('../services/s3',()=>({s3:{send:async({input}:any)=>({
  Contents:input.Prefix.startsWith('users/demo/')?[{
    Key:input.Prefix+'a'.repeat(64)+'/documents/'+'b'.repeat(64)+'/'+'c'.repeat(64),
    Size:120,LastModified:new Date(1),
  }]:[]
})}}))
vi.mock('../services/vault/markdownJob',async importOriginal=>{
  const actual=await importOriginal<typeof import('../services/vault/markdownJob')>()
  return {...actual,copyWork:()=>async (_uid:string,_key:CryptoKey,v:any)=>{v.revision=10}}
})

it('requires authorization and a valid key, restricts old accounts and handles retries after disconnect',async()=>{
  const app=express()
  app.use('/job',markdownJobRouter)
  const server=app.listen(0,'127.0.0.1')
  await once(server,'listening')
  try {
    const url='http://127.0.0.1:'+(server.address() as AddressInfo).port+'/job'
    const call=(owner:string,body?:string)=>fetch(url,{method:body?'POST':'GET',body,
      headers:{authorization:owner,'content-type':'application/json'}})
    const request=JSON.stringify({dataKey:Buffer.alloc(32,4).toString('base64')})
    expect((await call('')).status).toBe(401)
    expect((await call('demo','{')).status).toBe(400)
    expect((await call('demo','{}')).status).toBe(400)
    expect((await call('other',request)).status).toBe(403)
    const response=await call('demo',request)
    expect(response.status).toBe(202)
    expect(response.headers.get('cache-control')).toBe('no-store')
    const {runId}=await response.json() as {runId:string}
    expect(runId).toBeTruthy()
    expect(await (await call('other')).json()).toEqual({state:'unavailable'})
    expect(await (await call('demo')).json()).toMatchObject({runId,state:'prepared'})
    expect(await (await call('demo',request)).json()).toMatchObject({runId,state:'prepared'})
  } finally {server.close()}
})
