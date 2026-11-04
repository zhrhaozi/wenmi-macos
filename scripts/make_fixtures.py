"""Generate owned test documents. Never reads the user's document library."""
from pathlib import Path
from zipfile import ZipFile, ZIP_DEFLATED
import json, sys, hashlib
from docx import Document
from openpyxl import Workbook
from pptx import Presentation
from pptx.util import Inches
from reportlab.pdfgen import canvas
from reportlab.pdfbase import pdfmetrics
from reportlab.pdfbase.cidfonts import UnicodeCIDFont

root=Path(sys.argv[1]).resolve();root.mkdir(parents=True,exist_ok=True)
keyword='星河项目'
doc=Document();doc.add_heading('星河项目 · 本地检索样本',0)
doc.add_paragraph('中国移动服务质量评估，编号 ABC123456，测试中文短词与英文数字子串。')
doc.add_paragraph('第一段包含预算，第二段关键词可以跨段落匹配。')
doc.add_paragraph('关键词：资源配置。Cafe\u0301 与 ＡＢＣ１２３，表情 👩🏽‍💻。')
table=doc.add_table(rows=2,cols=2);table.cell(0,0).text='部门';table.cell(0,1).text='结果';table.cell(1,0).text='星河项目';table.cell(1,1).text='服务改善'
doc.sections[0].header.paragraphs[0].text='星河页眉验证'
doc.save(root/'星河项目.docx')
wb=Workbook();ws=wb.active;ws.title='业务明细';ws.append(['名称','金额','日期','公式结果'])
ws.append(['星河项目',0.25,45000,'=1+2']);ws['B2'].number_format='0%';ws['C2'].number_format='yyyy-mm-dd';ws['A3']='隐藏行关键字';ws.row_dimensions[3].hidden=True
ws['F2']='隐藏列关键字';ws.column_dimensions['F'].hidden=True
ws['A4']='跨格甲';ws['B4']='跨格乙';hidden=wb.create_sheet('隐藏工作表');hidden.sheet_state='hidden';hidden['C7']='星河隐藏记录'
wb.save(root/'星河预算.xlsx')
prs=Presentation();slide=prs.slides.add_slide(prs.slide_layouts[1]);slide.shapes.title.text='星河项目';slide.placeholders[1].text='中国移动资源配置\n编号 ABC123456';slide.notes_slide.notes_text_frame.text='星河备注专属词'
table=slide.shapes.add_table(2,2, Inches(1),Inches(4),Inches(5), Inches(1)).table;table.cell(0,0).text='表格专属词';table.cell(1,1).text='星河项目'
prs.save(root/'星河汇报.pptx')
for ext in ('txt','md','markdown'):
    (root/f'星河笔记.{ext}').write_text('# 星河项目\n\n中国移动的本地文档检索。预算与资源配置。\n\n```python\nservice_id = "ABC123456"\n```\n\nCafe\u0301 ＡＢＣ１２３ 👩🏽‍💻\n',encoding='utf-8')
(root/'星河表.csv').write_text('名称,备注\n星河项目,"中国,移动\n多行说明"\n',encoding='utf-8')
(root/'星河表.tsv').write_text('名称\t备注\n星河项目\t资源配置\n',encoding='utf-8')
(root/'星河富文本.rtf').write_text(r'{\rtf1\ansi\ansicpg1252\uc1 \u26143?\u27827?\u39033?\u30446? ABC123456}',encoding='ascii')
pdfmetrics.registerFont(UnicodeCIDFont('STSong-Light'));c=canvas.Canvas(str(root/'星河报告.pdf'));c.setFont('STSong-Light',16);c.drawString(60,770,'星河项目：中国移动服务评估 ABC123456');c.showPage();c.setFont('STSong-Light',14);c.drawString(60,770,'第二页：资源配置及预算');c.save()
with ZipFile(root/'星河思维导图.xmind','w',ZIP_DEFLATED) as z:
    z.writestr('content.json',json.dumps([{'title':'业务画布','rootTopic':{'title':'星河项目','labels':['重点项目'],'notes':{'plain':{'content':'备注专属验证'}},'children':{'attached':[{'title':'资源配置'},{'title':'中国移动'}],'detached':[{'title':'自由主题验证'}]}}}],ensure_ascii=False))
    z.writestr('metadata.json','{"creator":{"name":"Wenmi test fixture"}}');z.writestr('manifest.json','{}')
with ZipFile(root/'旧版导图.xmind','w',ZIP_DEFLATED) as z:
    z.writestr('content.xml','''<?xml version="1.0" encoding="UTF-8"?><xmap-content xmlns="urn:xmind:xmap:xmlns:content:2.0" version="2.0"><sheet id="s"><title>旧版画布</title><topic id="t"><title>星河项目</title><notes><plain>旧版备注</plain></notes><labels><label>旧版标签</label></labels><children><topics type="attached"><topic id="c"><title>子主题</title></topic></topics><topics type="detached"><topic id="d"><title>自由主题</title></topic></topics></children></topic></sheet></xmap-content>''')
    z.writestr('META-INF/manifest.xml','<manifest xmlns="urn:xmind:xmap:xmlns:manifest:1.0"><file-entry full-path="content.xml" media-type="text/xml"/></manifest>')

# These are actual OOXML variants: their declared package content type and template metadata differ.
variants={
 '星河项目.docx':{'docm':'application/vnd.ms-word.document.macroEnabled.main+xml','dotx':'application/vnd.openxmlformats-officedocument.wordprocessingml.template.main+xml','dotm':'application/vnd.ms-word.template.macroEnabledTemplate.main+xml'},
 '星河预算.xlsx':{'xlsm':'application/vnd.ms-excel.sheet.macroEnabled.main+xml','xltx':'application/vnd.openxmlformats-officedocument.spreadsheetml.template.main+xml','xltm':'application/vnd.ms-excel.template.macroEnabled.main+xml'},
 '星河汇报.pptx':{'pptm':'application/vnd.ms-powerpoint.presentation.macroEnabled.main+xml','ppsx':'application/vnd.openxmlformats-officedocument.presentationml.slideshow.main+xml','ppsm':'application/vnd.ms-powerpoint.slideshow.macroEnabled.main+xml','potx':'application/vnd.openxmlformats-officedocument.presentationml.template.main+xml','potm':'application/vnd.ms-powerpoint.template.macroEnabled.main+xml'}
}
import re
for source,types in variants.items():
    with ZipFile(root/source) as zin:
        content=zin.read('[Content_Types].xml').decode()
        for ext,mime in types.items():
            with ZipFile(root/(Path(source).stem+'.'+ext),'w',ZIP_DEFLATED) as zout:
                for n in zin.namelist():
                    data=zin.read(n)
                    if n=='[Content_Types].xml':
                        data=re.sub(r'(<Override[^>]+PartName="/(?:word/document|xl/workbook|ppt/presentation)\.xml"[^>]+ContentType=")[^"]+',lambda m:m[1]+mime,content).encode()
                    zout.writestr(n,data)

manifest={p.name:hashlib.sha256(p.read_bytes()).hexdigest() for p in root.iterdir() if p.is_file()}
(root.parent/'fixture-hashes-before.json').write_text(json.dumps(manifest,ensure_ascii=False,indent=2))
print(json.dumps({'directory':str(root),'count':len(manifest)},ensure_ascii=False))
