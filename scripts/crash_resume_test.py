from pathlib import Path
import subprocess,sqlite3,time,sys,json
cli=Path(sys.argv[1]).resolve();root=Path(sys.argv[2]).resolve();data=Path(sys.argv[3]).resolve();data.mkdir(parents=True,exist_ok=True)
args=[str(cli),'index',str(root),'--data',str(data)]
p=subprocess.Popen(args,stdout=subprocess.PIPE,stderr=subprocess.PIPE,text=True);completed={};start=time.monotonic()
while time.monotonic()-start<30:
 try:
  with sqlite3.connect(data/'index.sqlite') as db:
   completed=dict(db.execute("select path,indexed_at from files where status='ready'"));pending=db.execute("select count(*) from files where status in ('queued','parsing')").fetchone()[0]
  if len(completed)>=10 and pending>0:break
 except sqlite3.Error:pass
 time.sleep(.1)
assert p.poll() is None and completed and pending>0
p.kill();p.wait(timeout=10)
resumed=subprocess.run(args,capture_output=True,text=True,timeout=120);assert resumed.returncode==0,resumed.stderr
with sqlite3.connect(data/'index.sqlite') as db:
 after=dict(db.execute("select path,indexed_at from files where status='ready'"));integrity=db.execute('pragma integrity_check').fetchone()[0]
r={'completedBeforeForcedExit':len(completed),'pendingBeforeForcedExit':pending,'readyAfterResume':len(after),'previousCompletedVersionsReused':all(after.get(k)==v for k,v in completed.items()),'integrity':integrity,'resumedRun':json.loads(resumed.stdout)}
(data.parent/'crash-resume.json').write_text(json.dumps(r,ensure_ascii=False,indent=2));print(json.dumps(r,ensure_ascii=False,indent=2));assert r['previousCompletedVersionsReused'] and len(after)==1000 and integrity=='ok'
