from pathlib import Path
import json,subprocess,sys,time,hashlib,sqlite3
cli=Path(sys.argv[1]).resolve();root=Path(sys.argv[2]).resolve();dbdir=Path(sys.argv[3]).resolve();output=Path(sys.argv[4]).resolve()
rows=[]
for f in sorted(root.iterdir()):
    if not f.is_file() or f.name.startswith('暂停'):continue
    start=time.monotonic();p=subprocess.run([str(cli),'parse',str(f)],capture_output=True,text=True,timeout=140)
    if p.returncode:
        rows.append({'file':f.name,'extension':f.suffix,'passed':False,'error':p.stderr});continue
    doc=json.loads(p.stdout);body='\n'.join(s['text'] for s in doc['segments']);expected='Ab' if f.suffix=='.xlsb' else '星河'
    rows.append({'file':f.name,'extension':f.suffix,'passed':expected in body,'segments':len(doc['segments']),'textBytes':len(body.encode()),'seconds':round(time.monotonic()-start,3),'parser':doc['parser'],'partial':doc['partial'],'warnings':doc['warnings'],'sha256':hashlib.sha256(f.read_bytes()).hexdigest()})
queries=[]
for query,minimum,maximum in [('星河',36,36),('备注专属词',6,20),('隐藏列关键字',8,8),('跨格甲跨格乙',0,0),('跨格甲 跨格乙',8,8),('预算 资源配置',6,20),('C1234',6,30),('CAFÉ',6,20),('旧版备注',1,1),('自由主题验证',1,1),('Ab',1,40)]:
    start=time.monotonic();p=subprocess.run([str(cli),'search',query,'--data',str(dbdir)],capture_output=True,text=True,check=True);r=json.loads(p.stdout);n=len(r['results']);queries.append({'query':query,'files':n,'passed':minimum<=n<=maximum,'millisecondsIncludingCLIStartup':round((time.monotonic()-start)*1000,2)})
before=json.loads((root.parent/'fixture-hashes-before.json').read_text())
unchanged=all(hashlib.sha256((root/n).read_bytes()).hexdigest()==h for n,h in before.items())
with sqlite3.connect(dbdir/'index.sqlite') as db:
    integrity=db.execute('pragma integrity_check').fetchone()[0]
    chunks=db.execute('select sum(length(payload)),count(*) from chunks').fetchone()
report={'formatSamples':rows,'sampleCount':len(rows),'testedExtensions':sorted(set(r['extension'] for r in rows)),'formatFailures':[r for r in rows if not r['passed']],'queries':queries,'queryFailures':[r for r in queries if not r['passed']],'originalsUnchanged':unchanged,'integrity':integrity,'compressedPayloadBytes':chunks[0],'chunkCount':chunks[1],'databaseBytes':(dbdir/'index.sqlite').stat().st_size}
output.write_text(json.dumps(report,ensure_ascii=False,indent=2));print(json.dumps({k:v for k,v in report.items() if k not in ['formatSamples','queries']},ensure_ascii=False,indent=2))
if report['formatFailures'] or report['queryFailures'] or not unchanged:sys.exit(1)
