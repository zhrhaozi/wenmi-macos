from pathlib import Path
import subprocess,time,json,sys,sqlite3,threading
cli=Path(sys.argv[1]).resolve();out=Path(sys.argv[2]).resolve();root=out/'files';root.mkdir(parents=True,exist_ok=True)
count=int(sys.argv[3]) if len(sys.argv)>3 else 100
for i in range(count):
 (root/f'文档-{i:04d}.txt').write_text(f'基准样本 {i} 星河项目 BenchmarkABC123456\n'+('中国移动资源配置与服务质量评估。Mixed content for local search.\n'*20),encoding='utf8')
data=out/'index';data.mkdir(exist_ok=True);samples=[];start=time.monotonic();during=None
mode=sys.argv[4] if len(sys.argv)>4 else 'fast'
p=subprocess.Popen([str(cli),'index',str(root),'--data',str(data)]+(['--fast'] if mode=='fast' else []),stdout=subprocess.PIPE,stderr=subprocess.PIPE,text=True)
while p.poll() is None:
 s=subprocess.run(['/bin/ps','-axo','pid=,ppid=,rss=,pcpu=,comm='],capture_output=True,text=True)
 processes=[x.split(None,4) for x in s.stdout.splitlines()];ids={p.pid}
 for _ in range(8):ids.update(int(x[0]) for x in processes if int(x[1]) in ids)
 owned=[x for x in processes if int(x[0]) in ids]
 samples.append({'seconds':round(time.monotonic()-start,2),'rssKB':sum(int(x[2]) for x in owned),'cpuPercent':sum(float(x[3]) for x in owned)})
 if during is None and (data/'index.sqlite').exists():
  try:
   with sqlite3.connect('file:'+str(data/'index.sqlite')+'?mode=ro',uri=True) as db:n=db.execute("select count(*) from files where status='ready'").fetchone()[0]
   if 0<n<count:
    t=time.monotonic();q=subprocess.run([str(cli),'search','星河','--data',str(data)],capture_output=True,text=True,check=True);j=json.loads(q.stdout);during={'indexedBeforeQuery':n,'returned':len(j['results']),'millisecondsIncludingStartup':round((time.monotonic()-t)*1000,2),'indexingStillRunning':p.poll() is None}
  except (sqlite3.Error,subprocess.CalledProcessError):pass
 time.sleep(.5)
stdout,stderr=p.communicate();assert p.returncode==0,(stdout,stderr)
queries=[]
for term in ['星河','1234','国','资源配置 ABC1']:
 t=time.monotonic();q=subprocess.run([str(cli),'search',term,'--data',str(data)],capture_output=True,text=True,check=True);j=json.loads(q.stdout)
 queries.append({'term':term,'secondsIncludingStartup':round(time.monotonic()-t,3),'returned':len(j['results']),'hasMore':j['hasMore']})
r={'files':count,'mode':mode,'sourceBytes':sum(x.stat().st_size for x in root.iterdir()),'index':json.loads(stdout),'databaseBytes':(data/'index.sqlite').stat().st_size,'peakObservedProcessTreeRSSKB':max(x['rssKB'] for x in samples),'peakSampledCPUPercent':max(x['cpuPercent'] for x in samples),'resourceSamplingIntervalSeconds':.5,'searchDuringIndexing':during,'queries':queries,'resourceSamples':samples}
(out/'benchmark.json').write_text(json.dumps(r,ensure_ascii=False,indent=2));print(json.dumps({k:v for k,v in r.items() if k!='resourceSamples'},ensure_ascii=False,indent=2))
