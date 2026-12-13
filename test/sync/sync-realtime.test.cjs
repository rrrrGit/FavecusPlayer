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
