import Foundation

/// Worker-owned chunk file. A transaction consumes it before WorkerRunner removes the job directory.
final class SegmentOutput {
    private var chunks:[Segment]=[]; private var chunkBytes=0
    private var memory:[Segment]=[]; private var handle:FileHandle?; private var file:URL?
    private(set) var bytes=0; private(set) var count=0; private(set) var limit:String?
    init(directory:URL?) throws {
        if let directory {
            let url=directory.appendingPathComponent("segments-"+UUID().uuidString+".jsonl")
            FileManager.default.createFile(atPath:url.path,contents:nil)
            handle=try FileHandle(forWritingTo:url);file=url
        }
    }
    deinit {try? handle?.close()}
    @discardableResult func append(_ segment:Segment) throws -> Bool {
        guard limit==nil else {return false}
        let size=segment.text.utf8.count
        if bytes+size>Budget.textBytes {limit="正文文字字节预算（24 MiB）";return false}
        if count>=Budget.segments {limit="非空正文段数预算（200000 段）";return false}
        guard !segment.text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty else {return true}
        bytes+=size;count+=1
        if handle != nil {chunks.append(segment);chunkBytes+=size+segment.location.utf8.count;if chunkBytes>=64*1024 {try flush()}}
        else {memory.append(segment)}
        return true
    }
    private func flush() throws {
        guard !chunks.isEmpty,let handle else {return}
        var data=try JSONEncoder().encode(chunks);data.append(10);try handle.write(contentsOf:data)
        chunks.removeAll(keepingCapacity:true);chunkBytes=0
    }
    func document(parser:String,warnings:[String],partial:Bool) throws -> ParsedDocument {
        try flush();try handle?.close();handle=nil
        var doc=ParsedDocument(segments:memory,parser:parser,warnings:warnings,partial:partial || limit != nil)
        doc.segmentFile=file?.path;doc.bodyBytes=bytes;doc.segmentCount=count;doc.limitReason=limit
        if let limit {doc.warnings.append("达到"+limit+"；已保存已提取内容，后续内容尚未覆盖")}
        if bytes==0 {doc.partial=true;doc.warnings.append("未提取到正文；仅可按文件名检索")}
        return doc
    }
}
extension ParsedDocument {
    public func forEachChunk(_ body:([Segment]) throws -> Void) throws {
        if let segmentFile {
            let handle=try FileHandle(forReadingFrom:URL(fileURLWithPath:segmentFile));defer {try? handle.close()}
            var buffer=Data()
            while let data=try handle.read(upToCount:128*1024),!data.isEmpty {
                let hasNewline=data.firstIndex(of:10) != nil
                buffer.append(data)
                if hasNewline {
                    while let newline=buffer.firstIndex(of:10) {
                        let line=Data(buffer[..<newline]);buffer.removeSubrange(...newline)
                        try autoreleasepool {try body(JSONDecoder().decode([Segment].self,from:line))}
                    }
                }
                guard buffer.count<192*1024*1024 else {throw WMError.message("解析分块协议超过字节预算")}
            }
            guard buffer.isEmpty else {throw WMError.message("解析分块协议不完整")}
        } else {
            var group:[Segment]=[],bytes=0
            for part in segments {group.append(part);bytes+=part.text.utf8.count+part.location.utf8.count;if bytes>=64*1024 {try autoreleasepool {try body(group)};group.removeAll(keepingCapacity:true);bytes=0}}
            if !group.isEmpty {try autoreleasepool {try body(group)}}
        }
    }
    public mutating func spool(to directory:URL) throws {
        guard segmentFile==nil else {return}
        let url=directory.appendingPathComponent("segments-"+UUID().uuidString+".jsonl")
        FileManager.default.createFile(atPath:url.path,contents:nil)
        let handle=try FileHandle(forWritingTo:url);defer {try? handle.close()}
        var chunk:[Segment]=[],chunkBytes=0,totalBytes=0
        let count=segments.count
        func flush() throws {
            guard !chunk.isEmpty else {return}
            var data=try autoreleasepool {try JSONEncoder().encode(chunk)};data.append(10)
            try handle.write(contentsOf:data)
            chunk.removeAll(keepingCapacity:true);chunkBytes=0
        }
        for segment in segments {
            let size=segment.text.utf8.count
            totalBytes+=segment.text.trimmingCharacters(in:.whitespacesAndNewlines).utf8.count
            chunk.append(segment);chunkBytes+=size+segment.location.utf8.count
            if chunkBytes>=64*1024 {try flush()}
        }
        try flush()
        segmentFile=url.path
        bodyBytes=bodyBytes ?? totalBytes
        segmentCount=segmentCount ?? count
        segments=[]
    }
    public func materialized() throws -> ParsedDocument {
        guard segmentFile != nil else {return self}
        var result=self;result.segments=[]
        try forEachChunk {result.segments.append(contentsOf:$0)};result.segmentFile=nil
        return result
    }
}
