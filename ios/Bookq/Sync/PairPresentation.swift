import BookqCore
import Foundation

/// What the shared reader shows. Decided here, drawn by `PairedReaderView`.
struct PairScreen: Equatable {
    enum Content: Equatable {
        /// Black: nothing to see, nothing to touch.
        case nothing
        /// This device's side of the spread.
        case page(PairProjection)
        /// `message` alone.
        case message(isBusy: Bool)
        /// The leader is choosing.
        case selecting
    }

    enum Control: Equatable { case close, swapSides, offset, scrubber }

    var content: Content
    var message: String?
    /// Lies over the page.
    var note: String?
    var controls: [Control] = []

    var texts: [String] { [message, note].compactMap { $0 } }
}

/// The rows of the pair sheet, apart from its texts.
enum PairSheetItem: String, Equatable {
    case create = "コードを発行する"
    case match = "自動で接続"
    case join = "参加する"
    case scan = "QRコードで参加"
    case connecting = "接続中…"
    case reconnecting = "つなぎ直しています…"
    case code = "このコードを相手に入力"
    case approval = "開始者の承認待ち…"
    case cancel = "キャンセル"
    case session = "セッション"
    case kick = "相手を切断"
    case swapSides = "左右を入れ替える"
    case leave = "ペアを解除"
    case ended = "終了"
    case again = "もう一度"
}

enum PairWords {
    static func ended(_ reason: String) -> String {
        switch reason {
        case "left": return "ペアを解除しました"
        case "rejected": return "参加が拒否されました"
        case "code_expired": return "コードの有効期限が切れました"
        case "resume_expired": return "再接続の期限が切れました"
        case "session_lost": return "セッションが失われました"
        case "resume_in_use": return "別の端末が参加中です"
        case "kicked": return "ペアから削除されました"
        case "incompatible": return "プロトコルバージョンが非対応です"
        default: return "終了: \(reason)"
        }
    }
}

extension PairPageRef {
    /// By bytes: a page of the NFD sibling folder is another page.
    var key: String { "\(ServerPath.key(folder))|\(ServerPath.key(name))" }
}

/// Whether the shared work may show on this device.
enum PairWork {
    case shown
    /// Hidden here, or not on the server.
    case barred
    /// Nobody has said yet whether it is hidden.
    case unknown
}

extension AppModel {
    /// The judgment of the shared work, in the order of `openWork`.
    private var pairVerdict: VisibilityStore.GuardResult {
        guard let folder = pair.sharedFolder,
              !visibility.failOpen(isOnline: online.isOnline) else { return .allow }
        return visibility.guardPath(folder)
    }

    var pairWork: PairWork {
        switch pairVerdict {
        case .hidden: return .barred
        case .pending: return .unknown
        case .allow:
            let page = pair.projection?.ref?.key
            return page != nil && page == missingPairPage ? .barred : .shown
        }
    }

    /// The shared reader has the screen, unless a solo reader covers it.
    var showsPairedReader: Bool { pair.readerIsOpen }

    var pairScreen: PairScreen {
        if pair.isBlackedOut { return PairScreen(content: .nothing) }
        let note: String?
        if pair.isReconnecting {
            note = "つなぎ直しています…"
        } else {
            note = pair.phase == .paused ? "相手が離席中・再接続待ち" : nil
        }
        switch pair.phase {
        case .reading, .paused, .loading:
            switch pairWork {
            case .barred:
                return PairScreen(content: .message(isBusy: false),
                                  message: "この端末では開けない作品です",
                                  note: note, controls: [.close])
            case .unknown:
                return PairScreen(content: .message(isBusy: true), message: "読込中…",
                                  note: note, controls: [.close])
            case .shown:
                guard let projection = pair.projection else { break }
                return PairScreen(content: .page(projection), note: note,
                                  controls: [.close, .swapSides, .offset, .scrubber])
            }
        case .selecting:
            return PairScreen(content: .selecting,
                              message: pair.role == .leader
                                  ? "ブラウズから共有する作品を選んでください"
                                  : "開始者が作品を選ぶのを待っています",
                              note: note, controls: [.close])
        case .waiting, nil:
            break
        }
        return PairScreen(content: .message(isBusy: true), message: "同期中…",
                          note: note, controls: [.close])
    }

    /// The pair row above the shelf; nil without a pair.
    var pairBannerText: String? {
        if pair.isReconnecting {
            return pair.phase == .waiting ? nil : "ペア中: つなぎ直しています…"
        }
        guard pair.paired, var phase = pair.phase else { return nil }
        // Said to the server, but not answered yet.
        if pair.isBrowsing, phase == .reading { phase = .selecting }
        switch phase {
        case .reading:
            switch pairWork {
            case .barred: return "ペア中: この端末では開けない作品です"
            case .unknown: return "ペア中: 読み込み中…"
            case .shown:
                return pair.projection.map { "同期中: \($0.spreadIndex + 1)/\($0.spreadTotal)" }
                    ?? "同期中"
            }
        case .selecting:
            guard pair.role == .leader else { return "ペア中: 開始者が選択中" }
            guard pair.hasBook else { return "ペア中: 作品を選んでください" }
            switch pairVerdict {
            case .allow: return "ペア中: 次の作品を選ぶか、ここから戻る"
            case .pending: return "ペア中: 読み込み中…"
            case .hidden: return "ペア中: 作品を選んでください"
            }
        case .loading: return "ペア中: 読み込み中…"
        case .paused: return "ペア中: 相手が離席中"
        case .waiting: return nil
        }
    }

    /// Whether the pair row leads anywhere: not into the black, and for a
    /// leader who left the work not back to it when it may not show here.
    var canReenterPairedReader: Bool {
        guard pair.role == .leader else { return pair.isLive && pair.leaderIsHere }
        guard pair.isBrowsing, pair.hasBook else { return true }
        return pair.isLive && pairVerdict == .allow
    }

    /// spec §6: pairing starts only online; a pair can be left at any time.
    var canOpenPairSheet: Bool { online.isOnline || pair.member != nil }

    var pairSheetItems: [PairSheetItem] {
        if pair.isReconnecting { return [.reconnecting, .leave] }
        switch pair.status {
        case .idle: return [.create, .match, .join, .scan]
        case .connecting: return [.connecting]
        case .waiting: return [.code, .cancel]
        case .pending: return [.approval, .cancel]
        case .paired:
            let peer = pair.peer
            let mayKick = pair.role == .leader && peer?.role == .follower
                && peer?.status != "pending"
            return [.session] + (mayKick ? [.kick] : []) + [.swapSides, .leave]
        case .ended: return [.ended, .again]
        }
    }
}
