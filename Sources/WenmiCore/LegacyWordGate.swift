import Foundation

/// Conservative MS-DOC fast-path gate. Documents with auxiliary stories or embedded data use LibreOffice.
/// Layout: MS-CFB directory/FAT and MS-DOC FibRgLw97 (Microsoft Open Specifications).
enum LegacyWordGate {
    static func mainStoryLength(_ url:URL) -> Int? {
        guard let data=try? Data(contentsOf:url,options:.mappedIfSafe),data.count>=512,data.count<=16*1024*1024 else {return nil}
        func u16(_ p:Int)->Int {guard p>=0,p+2<=data.count else{return -1};return Int(data[p]) | Int(data[p+1])<<8}
        func u32(_ p:Int)->Int {guard p>=0,p+4<=data.count else{return -1};return u16(p) | u16(p+2)<<16}
        guard data.starts(with:[0xd0,0xcf,0x11,0xe0,0xa1,0xb1,0x1a,0xe1]),u16(28)==0xfffe,[9,12].contains(u16(30)),u32(72)==0 else {return nil}
        let sector=1<<u16(30),fatCount=u32(44)
        guard fatCount>=0,fatCount<=109 else {return nil}
        var fat:[Int]=[]
        for i in 0..<fatCount {
            let id=u32(76+i*4),offset=(id+1)*sector
            guard id>=0,offset>=0,offset+sector<=data.count else {return nil}
            for p in stride(from:offset,to:offset+sector,by:4) {fat.append(u32(p))}
        }
        var directory=u32(48),visited=Set<Int>(),wordStart:Int?,wordSize=0
        let allowed:Set<String>=["WordDocument","0Table","1Table","\u{5}SummaryInformation","\u{5}DocumentSummaryInformation","\u{1}CompObj"]
        while directory != 0xfffffffe {
            guard directory>=0,directory<fat.count,visited.insert(directory).inserted,visited.count<=128 else {return nil}
            let start=(directory+1)*sector
            guard start+sector<=data.count else{return nil}
            for p in stride(from:start,to:start+sector,by:128) {
                let type=data[p+66],length=u16(p+64)
                if type==0 || type==5 {continue}
                guard type==2,length>=2,length<=64,let name=String(data:data.subdata(in:p..<p+length-2),encoding:.utf16LittleEndian),allowed.contains(name) else {return nil}
                if name=="WordDocument" {wordStart=u32(p+116);wordSize=u32(p+120)}
            }
            directory=fat[directory]
        }
        guard let wordStart,wordSize>=4096 else {return nil}
        let offset=(wordStart+1)*sector
        guard offset>=0,offset+min(sector,512)<=data.count else {return nil}
        let fib=data.subdata(in:offset..<offset+min(sector,512))
        return simpleFIB(fib)
    }
    static func simpleFIB(_ data:Data)->Int? {
        func u16(_ p:Int)->Int {guard p>=0,p+2<=data.count else{return -1};return Int(data[p]) | Int(data[p+1])<<8}
        func u32(_ p:Int)->Int {guard p>=0,p+4<=data.count else{return -1};return u16(p) | u16(p+2)<<16}
        guard u16(0)==0xa5ec,[0xc1,0xd9,0x101,0x10c,0x112].contains(u16(2)),u16(10)&0x8100==0,u16(32)==14 else {return nil}
        let countPosition=34+2*u16(32)
        guard u16(countPosition)==22 else {return nil}
        let words=countPosition+2,main=u32(words+12)
        guard main>0,main<2_000_000 else{return nil}
        for index in [4,5,7,8,9,10] where u32(words+index*4) != 0 {return nil}
        return main
    }
}
