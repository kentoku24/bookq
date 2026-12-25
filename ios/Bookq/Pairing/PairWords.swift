import BookqCore

/// What the server means, in words.
enum PairWords {
    /// Why a pair is over, or did not come about.
    static func reason(_ code: String) -> String {
        switch code {
        case "bad_code": "コードが正しくありません"
        case "code_consumed": "このコードは既に使われています"
        case "code_expired", "expired_code": "コードの有効期限が切れました"
        case "resume_expired": "再接続の有効期限が切れました"
        case "session_lost", "bad_resume": "接続が切れました"
        case "resume_in_use", "already_bound": "この端末は別の画面で接続中です"
        case "no_session": "相手が見つかりません"
        case "rejected": "参加が拒否されました"
        case "left": "相手がペアを解除しました"
        case "kicked": "ペアから外されました"
        case "owner_disabled": "アカウントが無効になっています"
        case "shutdown": "サーバーが再起動しました"
        case "incompatible", "unsupported": "アプリとサーバーのバージョンが合いません"
        case "not_leader": "作品を選べるのは開始者だけです"
        case "forbidden": "この作品は開けません"
        case "not_found": "作品が見つかりません"
        case "empty_work": "作品にページがありません"
        case "broken_archive": "作品のファイルを読み込めません"
        case "page_not_found", "no_initial_page", "range": "ページが見つかりません"
        case "size": "作品が大きすぎて一緒に読めません"
        case "timeout": "読み込みに時間がかかりすぎました"
        case "manifest_error": "作品の情報を読み込めませんでした"
        case "offline": "つながりませんでした。Tailscale がオンになっているかを確かめてください"
        default: "うまくいきませんでした"
        }
    }

    static func role(_ role: PairRole) -> String { role == .leader ? "開始者" : "参加者" }

    static func trust(_ trust: String?) -> String? {
        switch trust {
        case "member": "メンバー"
        case "guest": "ゲスト"
        default: nil
        }
    }

    static func status(_ p: PairPresenceEntry) -> String {
        switch p.status {
        case "active": p.ready ? "準備完了" : "接続中"
        case "suspended": "離席中"
        case "offline": "オフライン"
        case "pending": "参加を待っています"
        default: "不明"
        }
    }

    static func phase(_ phase: PairPhase) -> String {
        switch phase {
        case .waiting: "参加者を待っています"
        case .selecting: "作品を選んでいます"
        case .loading: "読み込んでいます"
        case .reading: "ふたりで読んでいます"
        case .paused: "相手が離席しています"
        }
    }

    /// For the shelf, while a pair stands.
    @MainActor static func note(_ pair: PairStore) -> String? {
        guard let role = pair.role else { return nil }
        if pair.isReconnecting { return "ペア：つなぎ直しています" }
        switch pair.phase {
        case .waiting, nil: return role == .leader ? "ペア：参加者を待っています" : "ペア：開始者の応答を待っています"
        case .selecting:
            if pair.canReturn { return "ペア：次の作品を選ぶか、ここから戻る" }
            return role == .leader ? "ペア：ふたりで読む作品を選んでください" : "ペア：開始者が作品を選んでいます"
        case .loading: return "ペア：作品を読み込んでいます"
        case .paused: return "ペア：相手が離席しています"
        case .reading: return pair.projection.map { "ペアで読書中  \($0.spreadIndex + 1) / \($0.spreadTotal)" } ?? "ペアで読書中"
        }
    }
}
