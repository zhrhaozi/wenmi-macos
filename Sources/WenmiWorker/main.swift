import Foundation
import Darwin
import CPlatform
import WenmiCore

_ = setsid()
wm_worker_limits()
guard CommandLine.arguments.count>=3 else {exit(2)}
let output=URL(fileURLWithPath:CommandLine.arguments[2])
let response:WorkerResponse
do {
    let document=try DocumentParser.parse(URL(fileURLWithPath:CommandLine.arguments[1]),formulas:CommandLine.arguments.contains("--formulas"),spoolDirectory:output.deletingLastPathComponent())
    response=WorkerResponse(document:document,error:nil)
} catch {response=WorkerResponse(document:nil,error:error.localizedDescription)}
do {try JSONEncoder().encode(response).write(to:output,options:.atomic)} catch {exit(3)}
