import XCTest
import Darwin
@testable import WenmiCore

final class OptimizationTests:XCTestCase {
    var temp:URL!
    override func setUpWithError() throws {temp=FileManager.default.temporaryDirectory.appendingPathComponent("wenmi-tests-"+UUID().uuidString);try FileManager.default.createDirectory(at:temp,withIntermediateDirectories:true)}
    override func tearDownWithError() throws {try? FileManager.default.removeItem(at:temp)}
    func zip(_ parts:[String:String],name:String) throws -> URL {
        let dir=temp.appendingPathComponent(UUID().uuidString);try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
        for (name,text) in parts {let path=dir.appendingPathComponent(name);try FileManager.default.createDirectory(at:path.deletingLastPathComponent(),withIntermediateDirectories:true);try text.write(to:path,atomically:true,encoding:.utf8)}
        let out=temp.appendingPathComponent(name),p=Process();p.executableURL=URL(fileURLWithPath:"/usr/bin/zip");p.currentDirectoryURL=dir;p.arguments=["-q","-r",out.path,"."];try p.run();p.waitUntilExit();XCTAssertEqual(p.terminationStatus,0);return out
    }
    func sheet(_ contents:String,extra:[String:String]=[:]) throws -> URL {
        var parts=["xl/workbook.xml":"<x:workbook xmlns:x='http://schemas.openxmlformats.org/spreadsheetml/2006/main' xmlns:rel='http://schemas.openxmlformats.org/officeDocument/2006/relationships'><x:sheets><x:sheet name='业务' rel:id='r1'/></x:sheets></x:workbook>","xl/_rels/workbook.xml.rels":"<Relationships><Relationship Id='r1' Target='worksheets/sheet1.xml'/></Relationships>","xl/worksheets/sheet1.xml":contents]
        for (key,value) in extra {parts[key]=value};return try zip(parts,name:UUID().uuidString+".xlsx")
    }
    func write(_ path:URL,_ text:String) throws {try FileManager.default.createDirectory(at:path.deletingLastPathComponent(),withIntermediateDirectories:true);try text.write(to:path,atomically:true,encoding:.utf8);try FileManager.default.setAttributes([.modificationDate:Date().addingTimeInterval(-10)],ofItemAtPath:path.path)}
    func wait(_ condition:()->Bool,seconds:Double=8,file:StaticString=#filePath,line:UInt=#line) {let deadline=Date().addingTimeInterval(seconds);while !condition() && Date()<deadline {Thread.sleep(forTimeInterval:0.02)};XCTAssertTrue(condition(),file:file,line:line)}
    func database() throws -> Database {try Database(url:temp.appendingPathComponent("data/index.sqlite"))}
    func testPresentationSectionsAndAlternateNamespacePrefixes() throws {
        let url=try zip([
            "ppt/presentation.xml":"<m:presentation xmlns:m='http://schemas.openxmlformats.org/presentationml/2006/main' xmlns:rel='http://schemas.openxmlformats.org/officeDocument/2006/relationships' xmlns:s='http://schemas.microsoft.com/office/powerpoint/2010/main'><m:sldIdLst><m:sldId id='256' rel:id='main'/></m:sldIdLst><m:extLst><s:sectionLst><s:section><s:sldIdLst><s:sldId id='256'/></s:sldIdLst></s:section></s:sectionLst></m:extLst></m:presentation>",
            "ppt/_rels/presentation.xml.rels":"<Relationships><Relationship Id='main' Target='slides/slide1.xml'/></Relationships>",
            "ppt/slides/slide1.xml":"<slide><p><t>主幻灯片正文</t></p></slide>"],name:"section.pptx")
        let result=try DocumentParser.parse(url);XCTAssertEqual(result.segments.map(\.text),["主幻灯片正文"]);XCTAssertTrue(result.segments[0].location.contains("第 1 页"))
    }
    func testStreamingIgnoresHundredsOfThousandsOfEmptyFormattedCells() throws {
        let cells=(1...270000).map{"<c r='A\($0)' s='1'/>"}.joined()
        let url=try sheet("<worksheet><sheetData><row>"+cells+"<c r='B270001' t='inlineStr'><is><t>末尾业务值</t></is></c></row></sheetData></worksheet>")
        let result=try DocumentParser.parse(url,spoolDirectory:temp);XCTAssertNotNil(result.segmentFile)
        let loaded=try result.materialized();XCTAssertEqual(loaded.segments.count,1);XCTAssertEqual(loaded.segments[0].text,"末尾业务值");XCTAssertFalse(result.partial)
    }
    func testStreamingSharedRichStringsHiddenCellsAndFormulaCache() throws {
        let url=try sheet("<worksheet><cols><col min='1' max='1' hidden='1'/></cols><sheetData><row r='1'><c r='A1' t='s'><v>0</v></c><c r='B1'><f>SUM(A1:A3)</f></c><c r='C1' t='b'><v>1</v></c></row></sheetData></worksheet>",extra:["xl/sharedStrings.xml":"<sst><si><r><t>中国</t></r><r><t>移动</t></r><rPh><t>拼音不得混入</t></rPh></si></sst>"])
        let result=try DocumentParser.parse(url,formulas:true);XCTAssertEqual(result.segments[0].text,"中国移动");XCTAssertTrue(result.segments[0].location.contains("隐藏"));XCTAssertTrue(result.partial);XCTAssertTrue(result.warnings.contains{$0.contains("1 个公式缺少")});XCTAssertTrue(result.segments.contains{$0.location.contains("公式") && $0.text=="SUM(A1:A3)"})
    }
    func testSegmentBudgetKeepsBoundedSearchableContentAndReportsLimit() throws {
        let rows=(1...200002).map{"<c r='A\($0)'><v>\($0)</v></c>"}.joined()
        let url=try sheet("<worksheet><sheetData><row>"+rows+"</row></sheetData></worksheet>")
        let result=try DocumentParser.parse(url,spoolDirectory:temp);XCTAssertEqual(result.segmentCount,200000);XCTAssertNotNil(result.limitReason);XCTAssertTrue(result.partial)
        let db=try database();try db.addRoot(temp.path);let root=try XCTUnwrap(db.roots().first);try db.discover(rootID:root.id,path:url.path,stamp:FileStamp.read(url.path));let file=try XCTUnwrap(db.queued());try db.commit(file,document:result)
        XCTAssertEqual(try db.record(file.id)?.status,"limited");XCTAssertEqual(db.coverage().body,1)
        var q=SearchOptions();q.query="199999";XCTAssertEqual(try db.search(q).results.count,1)
    }
    func testCoverageFairRotationExclusionAndAtomicCancellation() throws {
        let db=try database();let a=temp.appendingPathComponent("a"),b=temp.appendingPathComponent("b");try db.addRoot(a.path);try db.addRoot(b.path)
        let roots=try db.roots()
        for (i,root) in roots.enumerated() {for j in 1...2 {let path=URL(fileURLWithPath:root.path).appendingPathComponent("\(j).txt");try write(path,String(repeating:"x",count:i==0 ? 1 : 500));try db.discover(rootID:root.id,path:path.path,stamp:FileStamp.read(path.path))}}
        let first=try XCTUnwrap(db.queued()),second=try XCTUnwrap(db.queued(afterRoot:first.rootID));XCTAssertNotEqual(first.rootID,second.rootID)
        try db.commit(first,document:ParsedDocument(segments:[Segment("正文","旧版本保留")],parser:"test"));try db.commit(second,document:ParsedDocument(segments:[],parser:"test"))
        XCTAssertEqual(db.coverage().body,1);XCTAssertEqual(db.coverage().empty,1);XCTAssertEqual(db.coverage().processed,2)
        let token=Cancellation();let large=ParsedDocument(segments:(0..<3000).map{Segment("\($0)",String(repeating:"新版本",count:100))},parser:"test")
        DispatchQueue.global().asyncAfter(deadline:.now()+0.01){token.cancel()}
        XCTAssertThrowsError(try db.commit(first,document:large,cancel:token))
        var q=SearchOptions();q.query="旧版本保留";XCTAssertEqual(try db.search(q).results.count,1)
        try db.setExcluded(first.id,true);XCTAssertEqual(try db.search(q).results.count,0);q.onlyExcluded=true;XCTAssertEqual(try db.search(q).results.count,1);XCTAssertEqual(db.coverage().excluded,1)
        XCTAssertEqual(try db.integrity(),"ok")
    }
    func testSelectedRefreshAndConsistentEventExclusionsRetainOldCache() throws {
        let db=try database();try db.setSetting("mode","快速");try db.setSetting("reconcileSeconds","0")
        let a=temp.appendingPathComponent("a"),b=temp.appendingPathComponent("b")
        try write(a.appendingPathComponent("one.txt"),"目录甲");try write(b.appendingPathComponent("one.txt"),"目录乙");try db.addRoot(a.path);try db.addRoot(b.path)
        let index=Indexer(database:db,worker:URL(fileURLWithPath:"/unused"));index.start(watching:false);defer{index.shutdown()}
        wait{db.coverage().body==2 && index.snapshot().phase=="索引已就绪"}
        let roots=try db.roots();try write(a.appendingPathComponent("cache/old.txt"),"缓存保留");try write(b.appendingPathComponent("two.txt"),"仅刷新乙才发现")
        index.requestScan(rootID:roots[0].id);wait{db.coverage().body==3 && !index.snapshot().scanning};XCTAssertNil(try db.record(path:b.appendingPathComponent("two.txt").path))
        try db.setSetting("exclusions","cache");index.requestScan(rootID:roots[0].id);wait{db.coverage().excluded==1}
        try write(a.appendingPathComponent("cache/new.txt"),"不得索引");try write(a.appendingPathComponent(".~锁文件.docx"),"不得解析")
        index.requestScan(paths:[a.appendingPathComponent("cache/new.txt").path,a.appendingPathComponent(".~锁文件.docx").path],eventID:1)
        Thread.sleep(forTimeInterval:0.1);XCTAssertNil(try db.record(path:a.appendingPathComponent("cache/new.txt").path));XCTAssertNotNil(try db.record(path:a.appendingPathComponent("cache/old.txt").path))
        index.requestScan(rootID:roots[1].id);wait{db.coverage().body==3};XCTAssertEqual(try db.integrity(),"ok")
    }
    func testPromptPauseKillsOwnedWorkKeepsCacheAndResumes() throws {
        let db=try database();try db.setSetting("mode","快速");try db.setSetting("reconcileSeconds","0")
        let root=temp.appendingPathComponent("root"),file=root.appendingPathComponent("heavy.txt"),script=temp.appendingPathComponent("slow-worker")
        try write(file,String(repeating:"x",count:600000));try db.addRoot(root.path);let rootID=try XCTUnwrap(db.roots().first?.id)
        try db.discover(rootID:rootID,path:file.path,stamp:FileStamp.read(file.path));let record=try XCTUnwrap(db.queued());try db.commit(record,document:ParsedDocument(segments:[Segment("正文","暂停前缓存")],parser:"test"));try db.rebuild()
        func worker(delay:Double) throws {
            let source="#!/usr/bin/python3\nimport os,time,sys,json\ntry: os.setsid()\nexcept PermissionError: pass\ntime.sleep(\(delay))\njson.dump({'document':{'segments':[{'location':'正文','text':'恢复完成'}],'parser':'test','warnings':[],'partial':False}},open(sys.argv[2],'w'))\n"
            try source.write(to:script,atomically:true,encoding:.utf8);try FileManager.default.setAttributes([.posixPermissions:0o700],ofItemAtPath:script.path)
        }
        try worker(delay:60);let index=Indexer(database:db,worker:script);index.start(watching:false);defer{index.shutdown()}
        wait{db.stats()["parsing"]==1};Thread.sleep(forTimeInterval:0.2)
        let start=Date();index.pause(true);wait{index.snapshot().paused && !index.snapshot().pausing};XCTAssertLessThan(Date().timeIntervalSince(start),2);XCTAssertEqual(db.setting("paused"),"1");XCTAssertEqual(db.stats()["queued"],1)
        var q=SearchOptions();q.query="暂停前缓存";XCTAssertEqual(try db.search(q).results.count,1)
        let other=Indexer(database:db,worker:script);XCTAssertTrue(other.snapshot().paused)
        try worker(delay:0.05);index.pause(false);wait{db.stats()["ready"]==1};q.query="恢复完成";XCTAssertEqual(try db.search(q).results.count,1)
    }
    func testPausedRefreshReportsPendingScanWithoutProcessingUntilExplicitResume() throws {
        let db=try database(),root=temp.appendingPathComponent("paused-library"),file=root.appendingPathComponent("new.txt")
        try write(file,"只有明确恢复后才能发现和索引")
        try db.addRoot(root.path);try db.setSetting("paused","1");try db.setSetting("mode","快速");try db.setSetting("reconcileSeconds","0")
        let index=Indexer(database:db,worker:URL(fileURLWithPath:"/unused"));defer{index.shutdown()}
        XCTAssertTrue(index.snapshot().maintenancePending)
        index.start(watching:false)
        index.requestScan(rootID:try XCTUnwrap(db.roots().first?.id))
        Thread.sleep(forTimeInterval:0.1)
        let paused=index.snapshot()
        XCTAssertTrue(paused.paused);XCTAssertTrue(paused.scanPending);XCTAssertFalse(paused.working);XCTAssertFalse(paused.scanning)
        XCTAssertEqual(db.setting("paused"),"1");XCTAssertEqual(db.coverage().total,0);XCTAssertNil(try db.record(path:file.path))
        index.pause(false)
        wait{db.coverage().body==1 && !index.snapshot().working}
        let idle=index.snapshot();XCTAssertFalse(idle.scanPending);XCTAssertFalse(idle.maintenancePending);XCTAssertFalse(idle.paused)
        index.pause(true);index.requestScan();Thread.sleep(forTimeInterval:0.1)
        XCTAssertEqual(db.coverage().body,1);XCTAssertEqual(db.coverage().pending,0);XCTAssertTrue(index.snapshot().scanPending);XCTAssertEqual(db.setting("paused"),"1")
    }
    func testExclusionsMatchAbsoluteRelativeNamesPackagesAndOfficeTemps() throws {
        let policy=ExclusionPolicy("work\nrelative/cache\n/tmp/library/exact")
        for path in ["/tmp/library/work/a.txt","/tmp/library/x/work/a.txt","/tmp/library/relative/cache/a.txt","/tmp/library/exact/a.txt","/tmp/library/.~a.xlsx","/tmp/library/~$b.docx"] {XCTAssertTrue(policy.excludes(path,root:"/tmp/library"),path)}
        XCTAssertFalse(policy.excludes("/tmp/library/workbook.xlsx",root:"/tmp/library"));XCTAssertFalse(policy.excludes("/tmp/library/x/relative/cache/a.txt",root:"/tmp/library"))
    }
    func testLegacyWordGateRefusesAuxiliaryStoriesAndEncryption() {
        var fib=Data(count:512)
        func set(_ p:Int,_ v:Int,_ count:Int=2) {for i in 0..<count {fib[p+i]=UInt8((v>>(8*i))&255)}}
        set(0,0xa5ec);set(2,0xc1);set(32,14);set(62,22);set(76,100,4)
        XCTAssertEqual(LegacyWordGate.simpleFIB(fib),100);set(84,20,4);XCTAssertNil(LegacyWordGate.simpleFIB(fib));set(84,0,4);set(10,0x100);XCTAssertNil(LegacyWordGate.simpleFIB(fib))
    }
    func testStreamingRejectsEntitiesAndMalformedXML() throws {
        let url=try sheet("<!DOCTYPE worksheet [<!ENTITY steal SYSTEM 'file:///etc/passwd'>]><worksheet><sheetData><row><c r='A1' t='inlineStr'><is><t>&steal;</t></is></c></row></sheetData></worksheet>")
        XCTAssertThrowsError(try DocumentParser.parse(url))
        let broken=try sheet("<worksheet><sheetData>");XCTAssertThrowsError(try DocumentParser.parse(broken))
    }
    func testPreviewPaginationPreservesAllRangesAndFindsHits() {
        let segments=[Segment("大段落",String(repeating:"中",count:100000)),Segment("尾段","👩🏽‍💻 end")]
        let pages=PreviewWindow.pages(segments)
        XCTAssertEqual(pages.count,4)
        XCTAssertEqual(pages.flatMap(\.spans).reduce(0){$0+$1.range.length},segments.reduce(0){$0+$1.text.utf16.count})
        let hit=MatchHit(segment:0,range:NSRange(location:90000,length:3));XCTAssertEqual(pages.firstIndex(where:{$0.contains(hit)}),2)
    }
    func testParserUpgradeIsTargetedIdempotentAndRetainsOldCache() throws {
        let db=try database(),file=temp.appendingPathComponent("book.xlsx");try write(file,"placeholder");try db.addRoot(temp.path)
        try db.discover(rootID:try XCTUnwrap(db.roots().first?.id),path:file.path,stamp:FileStamp.read(file.path))
        let record=try XCTUnwrap(db.queued());try db.commit(record,document:ParsedDocument(segments:[Segment("A1","升级前缓存")],parser:"old"));try db.setStatus(record.id,"limited","旧预算")
        try db.queueParserUpgrade();XCTAssertEqual(try db.record(record.id)?.status,"queued")
        var q=SearchOptions();q.query="升级前缓存";XCTAssertEqual(try db.search(q).results.count,1)
        try db.setStatus(record.id,"limited","新预算");try db.queueParserUpgrade();XCTAssertEqual(try db.record(record.id)?.status,"limited")
    }

    func testDestinationOnlyRenameEventRemovesOldNameAndKeepsUnrelatedSubfolders() throws {
        let db=try database(),root=temp.appendingPathComponent("library")
        let old=root.appendingPathComponent("old.txt"),new=root.appendingPathComponent("new.txt"),nested=root.appendingPathComponent("nested/keep.txt")
        try write(old,"rename marker");try write(nested,"nested stays");try db.addRoot(root.path);try db.setSetting("mode","快速");try db.setSetting("reconcileSeconds","0")
        let index=Indexer(database:db,worker:URL(fileURLWithPath:"/unused"));index.start(watching:false);defer{index.shutdown()}
        wait{db.coverage().body==2 && index.snapshot().phase=="索引已就绪"}
        try FileManager.default.moveItem(at:old,to:new)
        index.requestScan(paths:[new.path],eventID:1)
        wait{(try? db.record(path:old.path))==nil && (try? db.record(path:new.path))?.status=="ready"}
        XCTAssertNotNil(try db.record(path:nested.path));XCTAssertEqual(db.coverage().body,2)
    }

    func testDeletedAliasPathIsReconciledLikeExistingPath() throws {
        let db=try database(),root=temp.appendingPathComponent("root"),file=root.appendingPathComponent("removed.txt")
        try write(file,"to be removed");try db.addRoot(root.path);try db.setSetting("mode","快速");try db.setSetting("reconcileSeconds","0")
        let canonical=Paths.canonical(file.path),alias="/private"+canonical
        XCTAssertEqual(Paths.canonical(alias),canonical)
        let index=Indexer(database:db,worker:URL(fileURLWithPath:"/unused"));index.start(watching:false);defer{index.shutdown()}
        wait{db.coverage().body==1 && index.snapshot().phase=="索引已就绪"}
        try FileManager.default.removeItem(at:file);XCTAssertEqual(Paths.canonical(alias),canonical)
        index.requestScan(paths:[alias],eventID:2)
        wait{db.coverage().total==0}
    }

    func testCombinedRenameEventsDoNotDeleteReusedRowID() throws {
        let db=try database(),root=temp.appendingPathComponent("root"),old=root.appendingPathComponent("a.txt"),new=root.appendingPathComponent("long-new-name.txt")
        try write(old,"rename body");try db.addRoot(root.path);try db.setSetting("mode","快速");try db.setSetting("reconcileSeconds","0")
        let index=Indexer(database:db,worker:URL(fileURLWithPath:"/unused"));index.start(watching:false);defer{index.shutdown()}
        wait{db.coverage().body==1 && index.snapshot().phase=="索引已就绪"}
        try FileManager.default.moveItem(at:old,to:new)
        index.requestScan(paths:["/private"+Paths.canonical(old.path),new.path],eventID:3)
        wait{(try? db.record(path:old.path))==nil && (try? db.record(path:new.path))?.status=="ready"}
        XCTAssertEqual(db.coverage().total,1)
    }

}
