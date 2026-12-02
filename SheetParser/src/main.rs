use calamine::{open_workbook_auto, Reader, Data, SheetVisible};
use serde::Serialize;

const MAX_BYTES: usize = 24 * 1024 * 1024;
const MAX_SEGMENTS: usize = 200_000;

#[derive(Serialize)]
struct Segment { location: String, text: String }
#[derive(Serialize)]
struct Document {
    segments: Vec<Segment>,
    parser: String,
    warnings: Vec<String>,
    partial: bool,
    #[serde(rename = "limitReason", skip_serializing_if = "Option::is_none")]
    limit_reason: Option<String>,
}
fn column(mut n: usize) -> String {let mut s=String::new(); n+=1; while n>0 {n-=1;s.insert(0,(65+n%26) as u8 as char);n/=26;}s}
fn run()->Result<Document,Box<dyn std::error::Error>> {
    let args:Vec<String>=std::env::args().collect();
    let mut book=open_workbook_auto(args.get(1).ok_or("Missing input file")?)?;
    let formulas=args.get(2).map(|s|s=="formulas").unwrap_or(false);
    let metadata=book.sheets_metadata().to_vec();
    let mut segments=Vec::new();let mut bytes=0usize;let mut limit_reason:Option<String>=None;
    'sheets: for sheet in metadata {
        let hidden=sheet.visible!=SheetVisible::Visible;
        let range=book.worksheet_range(&sheet.name)?;
        let (start_row,start_col)=range.start().unwrap_or((0,0));
        for (row,col,value) in range.used_cells() {
            let text=match value {
                Data::Empty=>continue,
                Data::DateTime(dt)=>dt.as_datetime().map(|d|d.to_string()).unwrap_or_else(||value.to_string()),
                _=>value.to_string()
            };
            if text.is_empty() {continue;}
            if bytes+text.len()>MAX_BYTES {
                limit_reason=Some("正文文字字节预算（24 MiB）".to_string());
                break 'sheets;
            }
            if segments.len()>=MAX_SEGMENTS {
                limit_reason=Some("非空正文段数预算（200000 段）".to_string());
                break 'sheets;
            }
            bytes+=text.len();
            segments.push(Segment{location:format!("{}!{}{}{}",sheet.name,column(col+start_col as usize),row+start_row as usize+1,if hidden {" · 隐藏工作表"} else {""}),text});
        }
        if formulas {
            let range=book.worksheet_formula(&sheet.name)?;
            let (sr,sc)=range.start().unwrap_or((0,0));
            for (row,col,value) in range.used_cells() {
                if value.is_empty() {continue;}
                if bytes+value.len()>MAX_BYTES {
                    limit_reason=Some("正文文字字节预算（24 MiB）".to_string());
                    break 'sheets;
                }
                if segments.len()>=MAX_SEGMENTS {
                    limit_reason=Some("非空正文段数预算（200000 段）".to_string());
                    break 'sheets;
                }
                bytes+=value.len();
                segments.push(Segment{location:format!("{}!{}{} · 公式",sheet.name,column(col+sc as usize),row+sr as usize+1),text:value.clone()});
            }
        }
    }
    let mut warnings=vec![
        "仅读取保存值，不重算公式；可能存在过期或缺失的缓存结果".into(),
        "旧版表格的隐藏行列标记、复杂数字格式和缺失公式缓存尚未完整验证".into(),
    ];
    if let Some(ref reason)=limit_reason {
        if segments.is_empty() {
            warnings.push(format!("达到{}；单个单元格超出预算，未保存正文",reason));
        } else {
            warnings.push(format!("达到{}；已保存已提取内容，后续内容尚未覆盖",reason));
        }
    }
    let partial=segments.is_empty() && limit_reason.is_none();
    Ok(Document{segments,parser:"Calamine 0.31.0 (ARM64)".to_string(),warnings,partial,limit_reason})
}
fn main() {match run() {Ok(doc)=>{if serde_json::to_writer(std::io::stdout(),&doc).is_err(){std::process::exit(2)}},Err(e)=>{eprintln!("{}",e);std::process::exit(1)}}}
