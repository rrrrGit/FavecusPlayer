'use strict';
const { test }=require('node:test'), assert=require('node:assert/strict');
const { Needs } = require('../support/env.cjs');
const fs=require('node:fs'),path=require('node:path'),os=require('node:os'),{spawnSync}=require('node:child_process');
const {SelectStreams,MediaURL,SignQuery,BilibiliDownloadSource}=require('../../src/core/bilibili/bilibili-download.cjs');
const {DownloadStream,Assemble}=require('../../src/core/downloads/download-transfer.cjs'),{OfflineLibrary,Key,SafeName}=require('../../src/core/downloads/offline-library.cjs');
const {ParseBilibili}=require('../../src/core/bilibili/urls.cjs'),{PlaylistBrowser}=require('../../src/ui/playlist-reader.js');
const signal=()=>new AbortController().signal;
function Temp(t){const root=fs.mkdtempSync(path.join(os.tmpdir(),'favecus-download-'));t.after(()=>fs.rmSync(root,{force:true,recursive:true}));return root;}
const stream=(id,height,codecs,bandwidth)=>({id,height,codecs,bandwidth,baseUrl:`https://a.bilivideo.com/${id}-${codecs}`,backupUrl:[`https://b.bilivideo.com/${id}`]});
const info={dash:{video:[stream(16,360,'avc1',100000),stream(64,720,'avc1',500000),stream(80,1080,'avc1',1000000),stream(64,720,'hev1',200000)],audio:[stream(1,0,'mp4a',64000),stream(2,0,'mp4a',128000),stream(3,0,'mp4a',320000)]}};
test('FFmpegで動画と単独音声の全パケットを照合し、異なる音声を残す', async t => {
 const {AudioHash}=require('../../src/core/downloads/duplicate-audio.cjs');
 if(spawnSync('ffmpeg',['-version']).error) return t.skip('ffmpeg がありません');
 const dir=Temp(t), audio=path.join(dir,'audio.m4a'), video=path.join(dir,'video.mp4'), other=path.join(dir,'other.m4a');
 const ff=(...args)=>assert.equal(spawnSync('ffmpeg',['-v','error',...args]).status,0);
 for(const [file,hz] of [[audio,440],[other,880]]) ff('-f','lavfi','-i','sine=frequency='+hz+':duration=1','-c:a','aac',file);
 ff('-f','lavfi','-i','color=s=160x90:d=1','-i',audio,'-c:v','mpeg4','-c:a','copy',video);
 const hash=await AudioHash('ffmpeg',audio,false);
 assert.ok(hash);
 assert.equal(await AudioHash('ffmpeg',video,true),hash);
 assert.notEqual(await AudioHash('ffmpeg',other,false),hash);
});
test('download selects compact compatible H264 and AAC streams, prefers <=720p and highest AAC bitrate and rejects protection flags',()=>{
 const p=SelectStreams(info,'video');assert.equal(p.height,720);assert.match(p.streams[0].urls[0],/64-avc1/);assert.match(p.streams[1].urls[0],/3-mp4a/);assert.equal(p.codec,undefined);
 assert.equal(SelectStreams(info,'video',360).height,360);assert.equal(SelectStreams(info,'audio').streams.length,1);
 // 480p選択：480pがあれば480p、なければ360pへフォールバック
 const with480={dash:{video:[...info.dash.video,stream(32,480,'avc1',250000),stream(32,480,'hev1',140000),stream(64,720,'hvc1',190000)],audio:info.dash.audio}};
 const p480=SelectStreams(with480,'video',480);assert.equal(p480.height,480);assert.match(p480.streams[0].urls[0],/32-avc1/);assert.equal(p480.codec,undefined);
 assert.equal(SelectStreams(info,'video',480).height,360,'480p未配信の動画は360pへフォールバック');
 // iPhone版向け preferHevc: true は同一解像度内で hvc1 > hev1 > avc1 を選び、HEVCなし時は avc1 へフォールバック
 const hevc720=SelectStreams(with480,'video',720,{preferHevc:true});assert.equal(hevc720.height,720);assert.equal(hevc720.codec,'hevc');assert.match(hevc720.streams[0].urls[0],/64-hvc1/);
 const hevc480=SelectStreams(with480,'video',480,{preferHevc:true});assert.equal(hevc480.height,480);assert.equal(hevc480.codec,'hevc');assert.match(hevc480.streams[0].urls[0],/32-hev1/);
 // 選んだ画質にHEVCがなければ480pのH.264にする（480p以下の指定・HEVC優先オフは、指定の画質のまま）
 {const v=(id,codecs,height)=>({id,...(height?{height}:{}),codecs,baseUrl:`https://upos.bilivideo.com/${id}-${codecs.slice(0,4)}.m4s`,bandwidth:id*1000});
  const pick=(videos,height,preferHevc=true,hevcFailed=false)=>{const r=SelectStreams({dash:{audio:with480.dash.audio,video:videos}},'video',height,{preferHevc,hevcFailed});return [r.streams[0].urls[0].match(/(\d+-\w{4})\.m4s/)[1],r.codec];};
  const avc=[v(16,'avc1.1',360),v(32,'avc1.1',480),v(64,'avc1.1',720),v(80,'avc1.1',1080)];
  for(const height of [720,1080,480])assert.deepEqual(pick(avc,height),['32-avc1',undefined]);
  assert.deepEqual(pick(avc,360),['16-avc1',undefined]);assert.deepEqual(pick(avc,720,false),['64-avc1',undefined]);
  assert.deepEqual(pick([...avc,v(64,'hvc1.1',720)],720),['64-hvc1','hevc']);
  assert.deepEqual(pick([avc[0],avc[2]],720),['16-avc1',undefined]);assert.deepEqual(pick([avc[2],avc[3]],1080),['64-avc1',undefined]);
  // サムネイル用の映像の画質も、保存する映像と同じ単位で返す（縦長の720p保存で、より低い480pを高画質と誤らない）
  {const range={segment_base:{initialization:'0-99',index_range:'100-199'}},tall=[[16,640],[32,852],[64,1280]].flatMap(([id,h])=>[{...v(id,'avc1.1',h),...range},{...v(id,'hvc1.1',h),...range}]);
   const thumb=o=>{const r=SelectStreams({dash:{audio:with480.dash.audio,video:tall}},'video',720,o);return [r.height,r.thumbnailVideo.height,r.thumbnailVideo.urls[0].match(/(\d+-\w{4})/)[1]];};
   assert.deepEqual(thumb({preferHevc:true}),[720,720,'64-avc1']);assert.deepEqual(thumb({hevcFailed:true}),[480,720,'64-avc1']);assert.deepEqual(thumb({}),[640,852,'32-avc1']);}
  // 縦長・正方形でも、配信の画質番号で選ぶ。結合に失敗した後の取り直し（hevcFailed）も同じ480pになる
  for(const h of [[360,480,720,1080],[640,852,1280,1920],[480,640,960,1440]]){const avcs=[16,32,64,80].map((id,i)=>v(id,'avc1.1',h[i])),all=[...avcs,v(64,'hvc1.1',h[2]),v(80,'hvc1.1',h[3])];
   for(const height of [720,1080]){assert.deepEqual(pick(avcs,height),['32-avc1',undefined]);assert.deepEqual(pick(all,height,false,true),['32-avc1',undefined]);assert.deepEqual(pick(all,height),[(height===720?64:80)+'-hvc1','hevc']);}
   assert.deepEqual(pick(all,360,false,true),['16-avc1',undefined]);
   assert.equal(SelectStreams({dash:{audio:with480.dash.audio,video:avcs}},'video',720,{preferHevc:true}).height,480);}
 }
 const hevc360=SelectStreams(with480,'video',360,{preferHevc:true});assert.equal(hevc360.height,360);assert.equal(hevc360.codec,undefined);assert.match(hevc360.streams[0].urls[0],/16-avc1/);
 assert.equal(SelectStreams(info,'audio').streams[0].bandwidth,320000);
 const protectedAudio={...info.dash.audio[2],drm:true};
 assert.equal(SelectStreams({dash:{audio:[protectedAudio,info.dash.audio[1]]}},'audio').streams[0].bandwidth,128000);
 for(const flag of ['is_preview','is_drm','drm_tech_type'])assert.throws(()=>SelectStreams({...info,[flag]:'1'},'video'),/保護/);
 for(const url of ['https://bilivideo.com.evil.test/a','https://a@a.bilivideo.com/a','http://localhost/a','file:///secret'])assert.throws(()=>MediaURL(url));
 assert.equal(MediaURL('http://a.bilivideo.com/a'),'https://a.bilivideo.com/a');assert.equal(SafeName('CON'),'_CON');
});
test('download metadata selects the exact part CID and stops instead of retrying authentication and rate errors',async()=>{
 const calls=[];const source=new BilibiliDownloadSource(async(url,options)=>{calls.push(url);assert.equal(options.credentials,'include');return new Response(JSON.stringify({code:0,data:url.includes('web-interface/view')?{pages:[{page:1,cid:10},{page:2,cid:20,duration:120}]}:info}));});
 const p=await source.Resolve(ParseBilibili('https://www.bilibili.com/video/av123/?p=2'),'video',signal(),{});assert.equal(new URL(calls[1]).searchParams.get('cid'),'20');assert.equal(p.duration,120);
 await source.Resolve(ParseBilibili('https://www.bilibili.com/video/av123/?p=1'),'video',signal(),{height:480});assert.equal(new URL(calls[3]).searchParams.get('qn'),'32');
 let count=0;const blocked=new BilibiliDownloadSource(async()=>{count++;return new Response('',{status:412});});await assert.rejects(blocked.Resolve(ParseBilibili('av123'),'video',signal()),e=>e.stopBatch===true);assert.equal(count,1);
 const signed=SignQuery({foo:"a!'b"},{img_url:'https://i0.hdslb.com/'+ 'a'.repeat(32)+'.png',sub_url:'https://i0.hdslb.com/'+'b'.repeat(32)+'.png'},1000);assert.match(signed,/foo=ab&wts=1&w_rid=[a-f0-9]{32}$/);
});
test('the stream for one thumbnail scene is the best up to 1080p, reuses known details, and is null when the video has none',async()=>{
 const base={segment_base:{initialization:'0-99',index_range:'100-199'}},rich={dash:{...info.dash,video:info.dash.video.map(v=>({...v,...base}))}},calls=[];let data=rich;
 const details={pages:[{page:1,cid:10}]},source=new BilibiliDownloadSource(async url=>{calls.push(new URL(url).pathname);return new Response(JSON.stringify(data.code?data:{code:0,data:url.includes('web-interface/view')?details:data}));});
 const found=await source.SceneStream('https://www.bilibili.com/video/av123/',signal(),details);assert.equal(found.height,1080);assert.deepEqual(calls,['/x/player/playurl']);
 await source.SceneStream('https://www.bilibili.com/video/av123/',signal());assert.deepEqual(calls.slice(1),['/x/web-interface/view','/x/player/playurl']);
 for(const none of [info,{...rich,is_drm:1},{dash:{audio:[],video:[]}}]){data=none;assert.equal(await source.SceneStream('https://www.bilibili.com/video/av123/',signal(),details),null);}
 data={code:-412,message:'refused'};await assert.rejects(source.SceneStream('https://www.bilibili.com/video/av123/',signal(),details),e=>e.stopBatch===true);
});
test('stream download retries a truncated backup, validates redirect hosts and never leaves incomplete files',async t=>{
 const root=Temp(t),file=path.join(root,'stream.bin');let calls=0;
 const fetch=async(url,options)=>{calls++;assert.equal(options.credentials,'omit');assert.equal(options.headers.Origin,'https://www.bilibili.com');assert.equal(options.headers.Range,'bytes=0-');return new Response(calls===1?'bad':'good',{headers:{'content-length':'4'}});};
 assert.equal(await DownloadStream(fetch,{urls:['https://a.bilivideo.com/a','https://b.bilivideo.com/a']},file,'https://www.bilibili.com/',signal(),()=>{}),4);assert.equal(fs.readFileSync(file,'utf8'),'good');assert.equal(calls,2);fs.rmSync(file);
 await assert.rejects(DownloadStream(async()=>new Response('',{status:302,headers:{location:'https://evil.test/secret'}}),{urls:['https://a.bilivideo.com/a']},file,'https://www.bilibili.com/',signal(),()=>{}),/配信先/);assert.equal(fs.existsSync(file),false);
 calls=0;await assert.rejects(DownloadStream(async()=>{calls++;return new Response('',{status:429});},{urls:['https://a.bilivideo.com/a','https://b.bilivideo.com/a']},file,'',signal(),()=>{}),e=>e.stopBatch===true);assert.equal(calls,1);
});
test('stream download accepts full 206 responses and rejects partial or mismatched 206 Content-Range',async t=>{
 const root=Temp(t),file=path.join(root,'range.bin');
 const full=await DownloadStream(async()=>new Response('good',{status:206,headers:{'content-length':'4','content-range':'bytes 0-3/4'}}),{urls:['https://a.bilivideo.com/a']},file,'https://www.bilibili.com/',signal(),()=>{});
 assert.equal(full,4);assert.equal(fs.readFileSync(file,'utf8'),'good');fs.rmSync(file);
 for(const headers of [{},{'content-length':'3','content-range':'bytes 1-3/4'},{'content-length':'2','content-range':'bytes 0-1/4'}]){
  await assert.rejects(DownloadStream(async()=>new Response('bad',{status:206,headers}),{urls:['https://a.bilivideo.com/a']},file,'https://www.bilibili.com/',signal(),()=>{}),e=>e.downloadCode==='FP-DOWNLOAD-INCOMPLETE');
  assert.equal(fs.existsSync(file),false);
 }
});
test('stream cancellation removes partial bytes promptly',async t=>{
 const root=Temp(t),file=path.join(root,'partial'),controller=new AbortController();
 await assert.rejects(DownloadStream(async()=>new Response(new ReadableStream({start(c){c.enqueue(new Uint8Array([1,2]));}})),{urls:['https://a.bilivideo.com/a']},file,'',controller.signal,()=>controller.abort(new Error('cancelled'))));assert.equal(fs.existsSync(file),false);
});
function Manager(t,overrides={}){
 const root=Temp(t),directory=path.join(root,'downloads'),settingsFile=path.join(root,'settings.json');let resolves=0;
 const options={directory,settingsFile,ffmpeg:process.execPath,fetch:()=>{},resolve:async(e,kind)=>{resolves++;return {kind,height:720,url:e.url,duration:1,layout:'dash',streams:[{urls:[]}]}},transfer:async(_fetch,_stream,file)=>{fs.writeFileSync(file,'raw');return 3},assemble:async(_exe,_plan,_files,dest)=>{fs.writeFileSync(dest,'saved media');return 1},...overrides};
 return{root,directory,options,library:new OfflineLibrary(options),resolves:()=>resolves};
}
test('batch storage deduplicates canonical URLs, preserves originals, skips completed matches after restart and uses saved video for audio',async t=>{
 const h=Manager(t),e={...ParseBilibili('av123'),title:'曲A'},entries=[e,{...e,url:e.url+'?tracking=x'},{type:'local'}];
 h.library.Start(entries,{kind:'video',playlistId:'p',playlistName:'親/子'});await h.library.done;assert.equal(h.library.job.completed,1);assert.equal(h.resolves(),1);const saved=h.library.Find(e);assert.equal(fs.readFileSync(saved.path,'utf8'),'saved media');assert.equal(entries[0].url,e.url);
 const restarted=new OfflineLibrary(h.options);restarted.Start([e],{kind:'video',playlistId:'p',playlistName:'親/子'});await restarted.done;assert.equal(restarted.job.skipped,1);assert.equal(h.resolves(),1);
 restarted.Start([e],{kind:'audio',playlistId:'p',playlistName:'親/子'});await restarted.done;assert.equal(restarted.Find(e,'audio').kind,'video');assert.equal(restarted.Find(e,'video').kind,'video');assert.equal(fs.readdirSync(path.join(h.directory,'.partial')).length,0);
});
test('cancelled saves clean staging files while committed tracks remain playable',async t=>{
 let reached,finish;const gate=new Promise(r=>reached=r),h=Manager(t,{resolve:async(e,kind,abort)=>{reached();await new Promise(r=>finish=r);abort.throwIfAborted();return{kind}}});
 h.library.Start([ParseBilibili('av123')],{kind:'video',playlistId:'p',playlistName:'p'});await gate;assert.throws(()=>h.library.SetDirectory(h.root));h.library.Cancel();finish();await h.library.done;assert.equal(h.library.job.status,'cancelled');assert.equal(h.library.Snapshot().available.length,0);
});
test('corrupt catalog and symlink paths cannot silently overwrite or escape the chosen root', { skip: Needs.symlink }, async t=>{
 const h=Manager(t),e=ParseBilibili('av123');h.library.Start([e],{kind:'video',playlistId:'p',playlistName:'p'});await h.library.done;
 const r=h.library.Find(e),index=path.join(h.directory,'index.json'),old=fs.readFileSync(index);fs.rmSync(r.path);fs.symlinkSync(process.execPath,r.path);assert.equal(h.library.File(r.token),null);
 fs.writeFileSync(index,'invalid');const bad=new OfflineLibrary(h.options);assert.throws(()=>bad.Start([e],{kind:'video'}),/保存一覧/);assert.equal(fs.readFileSync(index,'utf8'),'invalid');fs.writeFileSync(index,old);assert.ok(new OfflineLibrary(h.options).indexError);
});
test('real FFmpeg remux retains encoded audio and video packets without re-encoding', { skip: Needs.ffmpeg }, async t=>{
 const root=Temp(t),ffmpeg='/usr/bin/ffmpeg';assert.ok(fs.existsSync(ffmpeg),'FFmpeg is required for release validation');
 const v=path.join(root,'v.mp4'),a=path.join(root,'a.m4a'),mp4=path.join(root,'output.mp4'),m4a=path.join(root,'output.m4a');
 for(const args of [['-f','lavfi','-i','color=c=purple:s=160x90:r=25:d=1','-c:v','libx264',v],['-f','lavfi','-i','sine=frequency=440:duration=1','-c:a','aac','-b:a','128k',a]]){const r=spawnSync(ffmpeg,['-nostdin','-v','error',...args]);assert.equal(r.status,0,r.stderr?.toString());}
 await Assemble(ffmpeg,{kind:'video',layout:'dash',duration:1},[v,a],mp4,signal());await Assemble(ffmpeg,{kind:'audio',layout:'dash',duration:1},[a],m4a,signal());
 const hash=(file,select)=>{const r=spawnSync(ffmpeg,['-v','error','-i',file,'-map',select,'-c','copy','-f','streamhash','-hash','sha256','-']);assert.equal(r.status,0,r.stderr?.toString());return r.stdout.toString().split('SHA256=')[1].trim();};
 assert.equal(hash(v,'0:v:0'),hash(mp4,'0:v:0'));assert.equal(hash(a,'0:a:0'),hash(mp4,'0:a:0'));assert.equal(hash(a,'0:a:0'),hash(m4a,'0:a:0'));
});
test('import browser remembers edited names through selection and preserves the original if cleared',()=>{
 const b=new PlaylistBrowser({}),e={...ParseBilibili('av123'),title:'original'};b.selected.set(e.url,e.title);b.Rename(e,'名前を指定');assert.equal(b.selected.get(e.url),'名前を指定');b.Rename(e,'');assert.equal(b.selected.get(e.url),'original');b.Rename(e,'a'.repeat(300));assert.equal(b.Title(e).length,180);
});
test('download retries HTTP 403 from resolve up to 4 times with wait phase and succeeds on the 5th attempt', async t => {
 let resolveCalls = 0, transferCalls = 0; const phases = [];
 const h = Manager(t, {
  retryDelayMs: 5,
  changed: v => { for (const a of v.job?.active || []) phases.push(a.phase); },
  resolve: async (e, kind) => { resolveCalls++; return { kind, height: 720, url: e.url, duration: 1, layout: 'dash', streams: [{ urls: [`https://a.bilivideo.com/try-${resolveCalls}`] }] }; },
  transfer: async (_fetch, _stream, file) => {
   transferCalls++;
   if (transferCalls <= 4) throw Object.assign(new Error('動画データを取得できません（HTTP 403）。'), { httpStatus: 403 });
   fs.writeFileSync(file, 'raw'); return 3;
  }
 });
 h.library.Start([{ ...ParseBilibili('av501'), title: '曲403回復' }], { kind: 'video', playlistId: 'p', playlistName: 'p' });
 await h.library.done;
 assert.equal(h.library.job.status, 'completed');
 assert.equal(h.library.job.completed, 1); assert.equal(h.library.job.failed, 0);
 assert.equal(resolveCalls, 5); assert.equal(transferCalls, 5);
 assert.ok(phases.some(p => p.includes('再試行待機中（1/4回目）')));
 assert.ok(phases.some(p => p.includes('再試行待機中（4/4回目）')));
});
test('download fails a track after 4 HTTP 403 retries without stopping subsequent tracks in the batch', async t => {
 const counts = new Map();
 const h = Manager(t, {
  retryDelayMs: 5,
  resolve: async (e, kind) => {
   counts.set(e.url, (counts.get(e.url) || 0) + 1);
   if (e.videoId === 'av502') throw Object.assign(new Error('HTTP 403'), { httpStatus: 403 });
   return { kind, height: 720, url: e.url, duration: 1, layout: 'dash', streams: [{ urls: [] }] };
  }
 });
 const first = { ...ParseBilibili('av502'), title: '曲403上限' }, second = { ...ParseBilibili('av503'), title: '曲正常' };
 h.library.Start([first, second], { kind: 'video', playlistId: 'p', playlistName: 'p' });
 await h.library.done;
 assert.equal(counts.get(first.url), 5);
 assert.equal(counts.get(second.url), 1);
 assert.equal(h.library.job.status, 'partial');
 assert.equal(h.library.job.failed, 1); assert.equal(h.library.job.completed, 1);
 assert.equal(h.library.job.failures[0].code, 'FP-DOWNLOAD-HTTP');
 assert.ok(h.library.Find(second, 'video', true));
});
test('download stops immediately on 429/412/401 without retrying and cancels promptly during retry wait', async t => {
 let calls = 0;
 const h1 = Manager(t, {
  retryDelayMs: 5,
  resolve: async () => { calls++; throw Object.assign(new Error('limit'), { httpStatus: 429, stopBatch: true }); }
 });
 h1.library.Start([ParseBilibili('av504')], { kind: 'video', playlistId: 'p', playlistName: 'p' });
 await h1.library.done;
 assert.equal(calls, 1); assert.equal(h1.library.job.status, 'failed');

 let waiting; const reachedWait = new Promise(r => waiting = r);
 const h2 = Manager(t, {
  retryDelayMs: 60000,
  changed: v => { if (v.job?.active?.some(a => a.phase.includes('再試行待機中'))) waiting(); },
  transfer: async () => { throw Object.assign(new Error('HTTP 403'), { httpStatus: 403 }); }
 });
 h2.library.Start([ParseBilibili('av505')], { kind: 'video', playlistId: 'p', playlistName: 'p' });
 await reachedWait;
 h2.library.Cancel();
 await h2.library.done;
 assert.equal(h2.library.job.status, 'cancelled'); assert.equal(h2.library.job.failed, 0);
 assert.deepEqual(fs.readdirSync(path.join(h2.directory, '.partial')), []);
});
test('P0-9/P1-21/P1-22: DOMException TimeoutError classifies as retryable timeout, EROFS/EBUSY/cause stops batch, and auto-download attemptKey includes height', async t => {
 const { DownloadDiagnostic, IsStopBatchError } = require('../../src/core/downloads/download-errors.cjs');
 const { ShouldRetryDownload } = require('../../src/core/downloads/offline-library.cjs');
 const { AutoDownloadStore } = require('../../src/core/downloads/auto-downloads.cjs');
 const { FetchRange } = require('../../src/core/media/dash-frame.cjs');
 const { Store } = require('../../src/core/library/store.cjs');

 const domTimeout = new DOMException('timed out', 'TimeoutError');
 assert.equal(DownloadDiagnostic(domTimeout, 'metadata').code, 'FP-DOWNLOAD-TIMEOUT');
 assert.equal(ShouldRetryDownload(domTimeout, 'metadata'), true);

 const erofs = Object.assign(new Error('read only'), { code: 'EROFS' });
 assert.equal(IsStopBatchError(erofs, 'write'), true);
 assert.equal(ShouldRetryDownload(erofs, 'transfer'), false);
 const wrappedNoSpace = new Error('write failed', { cause: Object.assign(new Error('disk full'), { code: 'ENOSPC' }) });
 assert.equal(IsStopBatchError(wrappedNoSpace, 'transfer'), true);

 // FetchRange は HTTP 429 で2候補目を試さず stopBatch で即時停止、また不正 Content-Range を拒否する
 let rangeCalls = 0;
 await assert.rejects(
  FetchRange(async () => { rangeCalls++; return new Response('', { status: 429 }); }, ['https://a.bilivideo.com/v', 'https://b.bilivideo.com/v'], 0, 9, '', new AbortController().signal),
  e => e.stopBatch === true
 );
 assert.equal(rangeCalls, 1);
 await assert.rejects(
  FetchRange(async () => new Response('0123456789', { status: 206, headers: { 'content-range': 'bytes 5-14/100', 'content-length': '10' } }), ['https://a.bilivideo.com/v'], 0, 9, '', new AbortController().signal),
  /バイト範囲/
 );

 // AutoDownloadStore.NextPendingBatch は画質ごとの attemptKey を分離する
 const dir = Temp(t);
 const store = new Store(path.join(dir, 'lib'));
 const p1 = store.data.activePlaylistId;
 store.Apply({ type: 'add', playlistId: p1, urls: 'https://www.bilibili.com/video/BV1xx411c7mD/' });
 store.Apply({ type: 'create', name: '高画質リスト', select: false });
 const p2 = store.data.playlists.find(p => p.name === '高画質リスト').id;
 store.Apply({ type: 'add', playlistId: p2, urls: 'https://www.bilibili.com/video/BV1xx411c7mD/' });
 const auto = new AutoDownloadStore(path.join(dir, 'auto-downloads.json'));
 auto.Set(p1, { kind: 'video', height: 360, includeChildren: false });
 auto.Set(p2, { kind: 'video', height: 1080, includeChildren: false });
 const fakeOffline = { Find: () => null };
 const attempted = new Set();
 const b1 = auto.NextPendingBatch(store, fakeOffline, attempted);
 assert.equal(b1.height, 360);
 for (const k of b1.attemptKeys) attempted.add(k);
 const b2 = auto.NextPendingBatch(store, fakeOffline, attempted);
 assert.ok(b2, '360p試行後でも1080pルールが別attemptKeyとして抽出される');
 assert.equal(b2.height, 1080);
});
