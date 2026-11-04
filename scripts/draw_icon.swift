import AppKit
import Foundation
let directory=URL(fileURLWithPath:CommandLine.arguments[1]);try FileManager.default.createDirectory(at:directory,withIntermediateDirectories:true)
for size in [16,32,64,128,256,512,1024] {
    let image=NSImage(size:NSSize(width:size,height:size));image.lockFocus()
    let scale=CGFloat(size)/1024;let t=NSAffineTransform();t.scale(by:scale);t.concat()
    NSColor(calibratedRed:0.09,green:0.35,blue:0.35,alpha:1).setFill();NSBezierPath(roundedRect:NSRect(x:50,y:50,width:924,height:924),xRadius:210,yRadius:210).fill()
    NSColor(calibratedRed:0.95,green:0.95,blue:0.87,alpha:1).setFill();NSBezierPath(roundedRect:NSRect(x:250,y:230,width:450,height:585),xRadius:45,yRadius:45).fill()
    NSColor(calibratedRed:0.3,green:0.52,blue:0.49,alpha:1).setStroke()
    for y in [670,580,490] {let line=NSBezierPath();line.move(to:NSPoint(x:325,y:y));line.line(to:NSPoint(x:590,y:y));line.lineWidth=27;line.lineCapStyle = .round;line.stroke()}
    NSColor(calibratedRed:0.95,green:0.72,blue:0.34,alpha:1).setFill();NSBezierPath(ovalIn:NSRect(x:510,y:225,width:250,height:250)).fill()
    NSColor(calibratedRed:0.09,green:0.35,blue:0.35,alpha:1).setStroke();let glass=NSBezierPath(ovalIn:NSRect(x:535,y:250,width:200,height:200));glass.lineWidth=34;glass.stroke()
    let handle=NSBezierPath();handle.move(to:NSPoint(x:715,y:270));handle.line(to:NSPoint(x:810,y:170));handle.lineWidth=48;handle.lineCapStyle = .round;handle.stroke()
    image.unlockFocus()
    let rep=NSBitmapImageRep(data:image.tiffRepresentation!)!,data=rep.representation(using:.png,properties:[:])!
    if size<=512 {try data.write(to:directory.appendingPathComponent("icon_\(size)x\(size).png"))}
    if size>=32 {let half=size/2;try data.write(to:directory.appendingPathComponent("icon_\(half)x\(half)@2x.png"))}
}
