"""Integration test against an already-running fixture-only Wenmi app."""
from pathlib import Path
import sqlite3,time,os,sys,json
root=Path(sys.argv[1]).resolve();dbpath=Path(sys.argv[2]).resolve();events=[]
def state(path):
    with sqlite3.connect(dbpath) as db:return db.execute('select status,stamp,indexed_stamp from files where path=?',(str(path),)).fetchone()
def wait(label,path,exists=True):
    start=time.monotonic()
    while time.monotonic()-start<40:
        row=state(path)
        if (not exists and row is None) or (exists and row and row[0]=='ready' and row[1]==row[2]):
            events.append({'check':label,'seconds':round(time.monotonic()-start,3),'passed':True});return row
        time.sleep(.25)
    raise RuntimeError(label+' timed out: '+repr(state(path)))
f=root/'实时更新验证.txt';f.write_text('实时新增 tokenFirst',encoding='utf8');first=wait('FSEvents 新增',f)
t=root/'atomic-save.tmp';t.write_text('原子替换 tokenSecond',encoding='utf8');os.replace(t,f)
start=time.monotonic()
while time.monotonic()-start<40:
    row=state(f)
    if row and row[0]=='ready' and row[1]==row[2] and row[1]!=first[1]:break
    time.sleep(.25)
else:raise RuntimeError('atomic replacement timed out')
events.append({'check':'FSEvents 原子保存','passed':True,'seconds':round(time.monotonic()-start,3)})
renamed=root/'改名后的验证.txt';f.rename(renamed);wait('FSEvents 改名后新路径',renamed);wait('FSEvents 清理旧路径',f,False)
renamed.unlink();wait('FSEvents 删除',renamed,False)
print(json.dumps(events,ensure_ascii=False,indent=2))
