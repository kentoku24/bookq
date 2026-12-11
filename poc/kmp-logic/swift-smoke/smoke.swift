import Foundation
import BookqCoreKit

// PoC smoke (#723 Track L): call the KMP-shared page-composition logic from
// Swift exactly as a SwiftUI app would. Two consumption shapes:
//  1. facade — JSON in/out (realistic for server-driven models)
//  2. typed — construct Kotlin objects directly (ergonomics evidence)

var failures = 0
func check(_ cond: Bool, _ label: String) {
    print("\(cond ? "PASS" : "FAIL"): \(label)")
    if !cond { failures += 1 }
}

// --- 1. facade: chapter assembly from a JSON tree payload ---
let treeJson = """
[{"name":"w","type":"folder","children":[
  {"name":"01","type":"folder","children":[
    {"name":"p1.png","type":"image"},{"name":"p2.png","type":"image"}]},
  {"name":"02","type":"folder","children":[
    {"name":"p1.png","type":"image"}]}]}]
"""
let chaptersJson = ReaderPocFacade.shared.assembleChaptersJson(treeJson: treeJson, folder: "w/01")
check(chaptersJson.contains("\"p1.png\""), "facade assembleChaptersJson returns pages: \(chaptersJson.prefix(120))")

// --- 2. typed API: spread construction ---
// Kotlin types surface as BookqCoreKit-prefixed ObjC classes; List -> NSArray.
let pages = (1...5).map { PageRef(name: "\($0).png", folder: "a", isSpacer: false) }
let work = ReaderWork(
    clickedPath: "",
    images: pages,
    chapters: [],
    boundaries: [0],
    globalToReal: [],
    realCount: 5,
    spreads: [],
    idxToSpread: [],
    chapterStartSpreads: [],
    pageMode: .spread,
    spreadOffset: 0
)
let built = work.rebuildSpreads(offset: 0)
check(built.spreads.count == 3, "typed rebuildSpreads: 5 images spread mode -> 3 spreads (got \(built.spreads.count))")

// zoneAction: 30/40/30 tap-zone rule — same rule object as Android/web.
let z = zoneAction(frac: 0.1, tapForwardLeft: true)
check(z is ZoneAction.Turn, "zoneAction(0.1) is Turn")

if failures > 0 {
    print("SMOKE FAILED (\(failures))")
    exit(1)
}
print("SMOKE OK")
