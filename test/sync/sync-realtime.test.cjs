'use strict';
const test = require('node:test');
const assert = require('node:assert/strict');
const {subscribe} = require('../../src/core/sync/sync-realtime.cjs');
const userId='00000000-0000-4000-8000-000000000001';
test('本人の更新だけを通知し、停止後は古いソケットを無視する',async()=>{
  let ws;
  const calls=[];
  class Socket {
    constructor(url){ws=this;assert(!url.includes('private-token'))}
    send(body){this.last=JSON.parse(body)}
    close(){this.closed=true}
  }
  const stop=subscribe({url:'https://test.supabase.co',anonKey:'public',userId,
    Socket,wake:seq=>calls.push(seq),token:async()=>'private-token'});
  await Promise.resolve();ws.onopen();
  const {topic,payload}=ws.last;
  assert.equal(payload.config.postgres_changes[0].filter,'user_id=eq.'+userId);
  const send=(event,payload)=>ws.onmessage({data:JSON.stringify({event,topic,ref:'1',payload})});
  const emit=id=>send('postgres_changes',{data:{table:'sync_meta',record:{user_id:id,last_seq:4}}});
  send('phx_reply',{status:'ok'});emit('other');emit(userId);stop();emit(userId);
  assert.deepEqual(calls,[undefined,4]);assert(ws.closed);
});
test('接続待ち中の停止で接続を始めない',async()=>{
  let opens=0;
  const stop=subscribe({url:'https://test.supabase.co',anonKey:'public',userId,
    Socket:class{constructor(){opens++}},token:async()=>'token'});
  stop();await Promise.resolve();assert.equal(opens,0);
});
test('認証エラー時は無限再接続を停止してonAuthErrorを通知する',async()=>{
  let authErrors=0, opens=0;
  const authErr=Object.assign(new Error('expired'),{code:'auth'});
  const stop=subscribe({
    url:'https://test.supabase.co',anonKey:'public',userId,
    Socket:class{constructor(){opens++}},
    wake:()=>{},
    onAuthError:()=>{authErrors++},
    token:async()=>{throw authErr}
  });
  await new Promise(r=>setTimeout(r,20));
  stop();
  assert.equal(authErrors,1);
  assert.equal(opens,0);
});
test('不正JSONや別トピック・未参加時の更新メッセージは無視しphx_error時は再接続へ移る',async()=>{
  let ws;
  const calls=[];
  class Socket {
    constructor(){ws=this}
    send(body){this.last=JSON.parse(body)}
    close(){this.closed=true}
  }
  const stop=subscribe({url:'https://test.supabase.co',anonKey:'public',userId,
    Socket,wake:seq=>calls.push(seq),token:async()=>'t'});
  await Promise.resolve();ws.onopen();
  ws.onmessage({data:'{not-json'});
  ws.onmessage({data:JSON.stringify({event:'postgres_changes',topic:'realtime:library',payload:{data:{table:'sync_meta',record:{user_id:userId,last_seq:9}}}})});
  ws.onmessage({data:JSON.stringify({event:'postgres_changes',topic:'other',payload:{data:{table:'sync_meta',record:{user_id:userId,last_seq:9}}}})});
  assert.deepEqual(calls,[]);
  ws.onmessage({data:JSON.stringify({event:'phx_error',topic:'realtime:library',payload:{}})});
  assert.equal(ws.closed,true);
  stop();
});
