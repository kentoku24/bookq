import Foundation
import BookqCoreKit

// PoC smoke (#723 Track L): call the KMP-shared page-composition logic from
// Swift exactly as a SwiftUI app would. Two consumption shapes:
//  1. facade — JSON in/out (realistic for server-driven models)
//  2. typed — construct Kotlin objects directly (ergonomics evidence:
//     default args are NOT exported; boxed KotlinInt in collections)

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
check(chaptersJson.contains("\"p1.png\""), "facade assembleChaptersJson returns pages: \(chaptersJson.prefix(110))")

// facade spread construction — flat strings avoid per-element bridging
let spreadsJson = ReaderPocFacade.shared.rebuildSpreadsJson(
    flatImages: ["a/1.png", "a/2.png", "a/3.png", "a/4.png", "a/5.png"],
    boundaries: [0],
    spreadMode: true,
    offset: 0
)
check(spreadsJson.contains("[[0,1],[2,3],[4]]"), "facade rebuildSpreadsJson 5 imgs -> [[0,1],[2,3],[4]]: \(spreadsJson)")

// --- 2. typed API — friction points documented inline ---
// PageRef: scalar-only constructor — clean.
let pages = (1...5).map { PageRef(name: "\($0).png", folder: "a", isSpacer: false) }
// ReaderWork: all 12 params mandatory (no Kotlin default-arg export),
// Int collections are boxed as KotlinInt — noise a facade hides.
let work = ReaderWork(
    clickedPath: "",
    images: pages,
    chapters: [],
    boundaries: [KotlinInt(int: 0)],
    globalToReal: [],
    realCount: 5,
    spreads: [],
    idxToSpread: [],
    chapterStartSpreads: [],
    pageMode: ReaderPageMode.spread,
    spreadOffset: 0
)
let built = work.rebuildSpreads(offset: 0)
check(built.spreads.count == 3, "typed rebuildSpreads: 5 images spread -> 3 spreads (got \(built.spreads.count))")

// zoneAction: top-level Kotlin function surfaces on the file class ReaderWorkKt.
let z = ReaderWorkKt.zoneAction(frac: 0.1, tapForwardLeft: true)
if let turn = z as? ZoneActionTurn {
    check(turn.delta == 1, "zoneAction(0.1, forwardLeft) is Turn(+1)")
} else {
    check(false, "zoneAction(0.1) is Turn — got \(type(of: z))")
}

if failures > 0 {
    print("SMOKE FAILED (\(failures))")
    exit(1)
}
print("SMOKE OK")
