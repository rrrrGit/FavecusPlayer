'use strict';
// 通知は同期のきっかけに限る。ライブラリは既存の認証済み同期でのみ更新する。
function subscribe({url,anonKey,userId,token,wake,Socket=globalThis.WebSocket}) {
  if (!Socket || !/^https:\/\/[a-z0-9-]+\.supabase\.co$/.test(url) || !/^[0-9a-f-]{36}$/i.test(userId)) return ()=>{};
  let socket, timer, stopped=false, delay=2000;
  const topic='realtime:library';
  const later=(fn,ms)=>{clearTimeout(timer);timer=setTimeout(fn,ms);timer.unref?.()};
  function retry(){
    if(stopped)return;
    const old=socket;socket=null;
    try{old?.close()}catch{}
    later(connect,delay);delay=Math.min(60000,delay*2);
  }
  async function connect(){
    try{
      const jwt=await token();
      if(stopped||!jwt)return;
      const ws=socket=new Socket(url.replace('https:','wss:')+'/realtime/v1/websocket?vsn=1.0.0&apikey='+encodeURIComponent(anonKey));
      let seq=0,pending,joined=false;
      const send=(event,payload,channel=topic)=>{
        const ref=String(++seq);
        ws.send(JSON.stringify({topic:channel,event,payload,ref}));
        return ref;
      };
      later(retry,15000);
      function pulse(){
        if(socket!==ws)return;
        if(pending)return retry();
        try{pending=send('heartbeat',{},'phoenix');later(pulse,22000)}catch{retry()}
      }
      ws.onopen=()=>{
        if(ws!==socket)return;
        try{send('phx_join',{access_token:jwt,config:{
          broadcast:{ack:false,self:false},presence:{enabled:false},
          postgres_changes:[{event:'*',schema:'public',table:'sync_meta',filter:'user_id=eq.'+userId}]
        }})}catch{retry()}
      };
      ws.onmessage=({data})=>{
        if(ws!==socket)return;
        let msg;try{msg=JSON.parse(data)}catch{return}
        if(!msg)return;
        const {event,payload,ref}=msg;
        if(event==='phx_reply'&&pending&&ref===pending){pending=null;return}
        if(msg.topic!==topic)return;
        if(event==='phx_error'||event==='phx_close'||payload?.status==='error')return retry();
        if(!joined&&event==='phx_reply'&&ref==='1'&&payload?.status==='ok'){
          joined=true;delay=2000;later(pulse,22000);wake();return;
        }
        const d=payload?.data;
        if(joined&&event==='postgres_changes'&&d?.table==='sync_meta'&&d.record?.user_id===userId)wake(d.record.last_seq);
      };
      ws.onerror=ws.onclose=()=>{if(socket===ws)retry()};
    }catch{retry()}
  }
  connect();
  return ()=>{stopped=true;clearTimeout(timer);const old=socket;socket=null;try{old?.close()}catch{}};
}
module.exports={subscribe};
