import Foundation

/// Wire types for /ws/reader-sync protocol v1 (api/asyncapi.yaml); the web's
/// counterpart is viewer/pairModel.js.
/// PageRef {folder,name} is the shared addressing scheme: `folder` is the
/// library-relative path, `name` the entry name inside it.
@frozen public enum PairRole: String, Codable, Sendable {
    case leader, follower
}

@frozen public enum PairSide: String, Sendable {
    case right, left
}

@frozen public enum PairPhase: String, Sendable {
    case waiting, loading, reading, selecting, paused
}

public struct PairPageRef: Hashable, Sendable {
    public var folder: LibraryPath
    public var name: String

    public init(folder: LibraryPath, name: String) {
        self.folder = folder
        self.name = name
    }
}

public struct PairSpread: Equatable, Sendable {
    public var id: String            // "c<chapterIdx>:s<spreadIdx>"
    public var chapterFolder: LibraryPath
    public var right: PairPageRef
    public var left: PairPageRef?

    public init(id: String, chapterFolder: LibraryPath,
                right: PairPageRef, left: PairPageRef? = nil) {
        self.id = id
        self.chapterFolder = chapterFolder
        self.right = right
        self.left = left
    }
}

/// Committed work manifest (catalog.resolve_work). Only the spread table
/// is consumed — the remaining digest-covered keys are shape-checked on
/// parse (see CanonicalJSON.manifestDigest) but not stored.
public struct PairManifest: Equatable, Sendable {
    public var spreadTable: [PairSpread]

    public init(spreadTable: [PairSpread]) {
        self.spreadTable = spreadTable
    }

    public func spreadIndex(byId id: String) -> Int? {
        spreadTable.firstIndex { $0.id == id }
    }

    private static func ref(_ v: Any?) -> PairPageRef? {
        guard let d = v as? [String: Any],
              let f = d["folder"] as? String,
              let n = d["name"] as? String else { return nil }
        return PairPageRef(folder: LibraryPath(f), name: n)
    }

    /// Parse the digest-verified manifest object (JSONSerialization dict).
    public static func parse(_ obj: [String: Any]) -> PairManifest? {
        guard obj["folder"] is String,
              obj["offset"] is Int,
              obj["digest"] is String,
              obj["chapters"] is [[String: Any]],
              obj["pageRefs"] is [[String: Any]],
              let spreadDicts = obj["spreadTable"] as? [[String: Any]]
        else { return nil }

        var table: [PairSpread] = []
        for s in spreadDicts {
            guard let id = s["id"] as? String,
                  let cf = s["chapterFolder"] as? String,
                  let right = ref(s["right"]) else { return nil }
            table.append(PairSpread(id: id, chapterFolder: LibraryPath(cf),
                                    right: right, left: ref(s["left"])))
        }
        return PairManifest(spreadTable: table)
    }

    /// The manifest as it came over the wire, if it is the one with this
    /// digest. Takes a while for a long work.
    public static func verified(_ text: String, digest: String) -> PairManifest? {
        guard text.utf8.count <= 32 * 1024 * 1024,
              let obj = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              obj["digest"] as? String == digest,
              CanonicalJSON.manifestDigest(obj) == digest else { return nil }
        return parse(obj)
    }
}

/// What a device works out from the shared table. Where a turn leads is the
/// server's to say.
public enum PairModel {
    /// Contiguous `chapterFolder` run containing `index` — the chapter's
    /// spread bounds [lo, hi] inclusive. Chapters never share a spread,
    /// so the run is exact (web getChapterSpreadRange for the pair table).
    public static func chapterRange(in table: [PairSpread],
                             index: Int) -> (lo: Int, hi: Int)? {
        guard table.indices.contains(index) else { return nil }
        let chapter = table[index].chapterFolder
        var lo = index, hi = index
        while lo > 0 && table[lo - 1].chapterFolder == chapter { lo -= 1 }
        while hi + 1 < table.count && table[hi + 1].chapterFolder == chapter { hi += 1 }
        return (lo, hi)
    }

    /// Canonical projection (§3.2): leader renders leaderSide, follower the
    /// opposite. ref == nil → blank side.
    public static func project(spread: PairSpread, role: PairRole,
                        leaderSide: PairSide) -> (side: PairSide, ref: PairPageRef?) {
        let side: PairSide = (role == .leader)
            ? leaderSide
            : (leaderSide == .right ? .left : .right)
        return (side, side == .right ? spread.right : spread.left)
    }
}

/// When the shared book is on screen, and what closing it means (#216).
public enum PairReaderGate {
    /// `loading` and `paused` pass (SET_OFFSET and OPEN_WORK load the
    /// manifest anew, a member steps away); the book stays and says so.
    /// `waiting` belongs to the pair sheet. While the leader looks for another
    /// book, the follower waits here; the leader needs the shelf, also when
    /// the other one steps away before there is a book at all.
    public static func presents(_ phase: PairPhase?, to role: PairRole?, hasBook: Bool) -> Bool {
        switch phase {
        case .reading, .loading: true
        case .paused: hasBook || role == .follower
        case .selecting: role == .follower
        case .waiting, nil: false
        }
    }

    /// Whether the leader who closes the book in this phase wants to pick
    /// another one (SET_ACTIVITY selecting). Only while `reading`.
    public static func closeSignalsSelecting(_ phase: PairPhase?) -> Bool {
        phase == .reading
    }
}

/// STATE.presence entry.
public struct PairPresenceEntry: Equatable, Sendable {
    public var role: PairRole
    public var status: String        // active | suspended | offline | pending
    public var name: String
    public var ready: Bool
    public var trust: String?        // member | guest (additive wire field)
    public var features: [String]

    public init(role: PairRole, status: String, name: String, ready: Bool,
                trust: String? = nil, features: [String] = []) {
        self.role = role
        self.status = status
        self.name = name
        self.ready = ready
        self.trust = trust
        self.features = features
    }

    init(wire d: [String: Any]) {
        self.init(role: PairRole(rawValue: d["role"] as? String ?? "") ?? .follower,
                  status: d["status"] as? String ?? "",
                  name: d["name"] as? String ?? "",
                  ready: d["ready"] as? Bool ?? false,
                  trust: d["trust"] as? String,
                  features: d["features"] as? [String] ?? [])
    }
}

/// Authoritative invitation object distributed in CREATE/MATCH/RESUME
/// ACKs and INVITE rotations. `open` is the only state carrying live
/// code/grant secrets; every other state must carry explicit nulls.
public struct PairInvitation: Equatable, Sendable {
    public var inviteEpoch: Int
    public var inviteVersion: Int
    public var state: String
    public var code: String?
    public var expiresInSec: Int
    public var guestToken: String?

    public init(inviteEpoch: Int, inviteVersion: Int, state: String,
                code: String?, expiresInSec: Int, guestToken: String?) {
        self.inviteEpoch = inviteEpoch
        self.inviteVersion = inviteVersion
        self.state = state
        self.code = code
        self.expiresInSec = expiresInSec
        self.guestToken = guestToken
    }

    public init?(wire v: [String: Any]) {
        guard let epoch = v["inviteEpoch"] as? Int, epoch >= 1,
              let version = v["inviteVersion"] as? Int, version >= 1,
              let expires = v["expiresInSec"] as? Int,
              let state = v["state"] as? String else { return nil }
        let code = v["code"] as? String, token = v["guestToken"] as? String
        switch state {
        case "open":
            guard code?.isEmpty == false, token?.isEmpty == false else { return nil }
        case "pending", "closed", "none":
            guard v["code"] is NSNull, v["guestToken"] is NSNull else { return nil }
        default: return nil
        }
        self.init(inviteEpoch: epoch, inviteVersion: version, state: state,
                  code: code, expiresInSec: expires, guestToken: token)
    }
}

/// One QR/deep-link payload serves both member and guest readers:
/// members scan or type the embedded six-digit code, while an
/// unauthenticated browser redeems the additive `gt` bearer first.
public enum PairInviteLink {
    public static func payload(origin: String, code: String,
                               guestToken: String?) -> String {
        var base = origin
        while base.hasSuffix("/") { base.removeLast() }
        base += "/#/join/" + code
        if let guestToken, !guestToken.isEmpty {
            return base + "?gt=" + guestToken
        }
        return base
    }
}

/// Committed snapshot — STATE frame minus the envelope, also embedded in
/// REJECT (`reject + latest snapshot`, §3.4).
public struct PairSnapshot: Equatable, Sendable {
    public var revision: Int
    public var workEpoch: Int
    public var manifestVersion: Int
    public var phase: PairPhase
    public var spreadId: String?
    public var offset: Int
    public var leaderSide: PairSide
    /// By member id.
    public var presence: [String: PairPresenceEntry]
    public var memberEpoch: Int?

    public init?(wire f: [String: Any]) {
        guard let revision = f["revision"] as? Int,
              let workEpoch = f["workEpoch"] as? Int else { return nil }
        self.revision = revision
        self.workEpoch = workEpoch
        manifestVersion = f["manifestVersion"] as? Int ?? 0
        phase = PairPhase(rawValue: f["phase"] as? String ?? "") ?? .waiting
        spreadId = f["spreadId"] as? String
        offset = f["offset"] as? Int ?? 0
        leaderSide = PairSide(rawValue: f["leaderSide"] as? String ?? "") ?? .left
        presence = (f["presence"] as? [String: Any] ?? [:])
            .compactMapValues { ($0 as? [String: Any]).map(PairPresenceEntry.init(wire:)) }
        memberEpoch = f["memberEpoch"] as? Int
    }

    /// A later one than `other`. Frames may come twice or out of order.
    public func isNewer(than other: PairSnapshot?) -> Bool {
        guard let other else { return true }
        return (workEpoch, revision) > (other.workEpoch, other.revision)
    }
}

/// This device's current projection into the shared spread table —
/// pairedView.js apply() equivalent.
public struct PairProjection: Equatable, Sendable {
    public var spreadIndex: Int
    public var spreadTotal: Int
    public var ref: PairPageRef?      // nil → blank side
    public var chapterFolder: LibraryPath

    public init(spreadIndex: Int, spreadTotal: Int, ref: PairPageRef?,
                chapterFolder: LibraryPath) {
        self.spreadIndex = spreadIndex
        self.spreadTotal = spreadTotal
        self.ref = ref
        self.chapterFolder = chapterFolder
    }
}
