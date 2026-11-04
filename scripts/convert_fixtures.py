from pathlib import Path
import subprocess,sys,json,time
root=Path(sys.argv[1]).resolve()
tasks=[
 ('星河项目.docx','dot:MS Word 97 Vorlage'),('星河项目.docx','odt:writer8'),('星河项目.docx','ott:writer8_template'),
 ('星河预算.xlsx','xls:MS Excel 97'),('星河预算.xlsx','xlt:MS Excel 97 Vorlage/Template'),('星河预算.xlsx','ods:calc8'),('星河预算.xlsx','ots:calc8_template'),
 ('星河汇报.pptx','ppt:MS PowerPoint 97'),('星河汇报.pptx','pps:MS PowerPoint 97 AutoPlay'),('星河汇报.pptx','pot:MS PowerPoint 97 Vorlage'),('星河汇报.pptx','odp:impress8'),('星河汇报.pptx','otp:impress8_template')]
evidence=[]
for name,filter in tasks:
    t=time.monotonic();p=subprocess.run(['/Applications/LibreOffice.app/Contents/MacOS/soffice','-env:UserInstallation=file:///tmp/wenmi-fixture-converter-20261103','--headless','--nologo','--norestore','--convert-to',filter,'--outdir',str(root),str(root/name)],capture_output=True,text=True,timeout=90)
    target=root/(Path(name).stem+'.'+filter.split(':')[0]);row={'source':name,'filter':filter,'created':target.exists(),'seconds':round(time.monotonic()-t,2),'returncode':p.returncode,'log':p.stdout+p.stderr};evidence.append(row);print(json.dumps(row,ensure_ascii=False),flush=True)
(root.parent/'conversion-evidence.json').write_text(json.dumps(evidence,ensure_ascii=False,indent=2))
