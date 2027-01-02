import {randomUUID} from 'node:crypto'
import {expect,it} from 'vitest'
import {checkCommit, checkWritable, newAccount, planMigration, type MigrationRun, type CommitInput} from './catalogStore'

const uid = 'fresh'
const runId = randomUUID()
const source = {entry:0, conversation:0, message:0, report:0, memory:0, profile:1, preferences:1, state:0}
const start = {...newAccount(uid), vaultId:randomUUID(), migrationState:'fenced' as const, writesPaused:true}
function switched(counts:Record<string,number>, kind:'argo_s3'|'user_s3'='argo_s3') {
  const run:MigrationRun={runId,state:'fenced',checkpoint:{},sourceCounts:counts,vaultCounts:counts,error:null}
  return planMigration(uid,runId,start,run,{action:'switch',storageKind:kind})
}

it('uses Markdown on first hosted enrollment with a verified empty journal',()=>{
  const {account,run} = switched(source)
  expect(account).toMatchObject({documentFormat:'argo-md/1',minFormatVersion:3,storageGeneration:1,backend:'vault'})
  expect(planMigration(uid,runId,account,run,{action:'switch',storageKind:'argo_s3'}).account).toEqual(account)
  expect(planMigration(uid,runId,account,run,{action:'rollback'}).account.documentFormat).toBeUndefined()
})
it('does not silently promote imports, unverified counts or external storage',()=>{
  for(const counts of [{},{...source,entry:1},{...source,conversation:1},{...source,message:1},{...source,memory:2}])
    expect(switched(counts).account.documentFormat).toBeUndefined()
  expect(switched(source,'user_s3').account.documentFormat).toBeUndefined()
})
it('fences old clients and refuses legacy entry or message deltas on Markdown accounts',()=>{
  const {account}=switched(source)
  for(const formatVersion of [1,2,4]) expect(()=>checkWritable(account,{storageGeneration:1,formatVersion})).toThrow()
  const commit = (itemType:string)=>checkCommit(account,{storageGeneration:1,formatVersion:3,
    expectedPredecessor:0,revision:1,delta:[{itemType}]} as CommitInput)
  for(const itemType of ['entry','conversation','messages','unknown']) expect(()=>commit(itemType)).toThrow()
  expect(commit('profile')).toEqual(account)
})
