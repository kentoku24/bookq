import BookqCore
import SwiftUI

/// In-reader settings (spec 2026-12-15 §6.5), presented by `ReaderScreen`
/// as a sheet. Opens at half height so the page stays visible and every
/// change can be judged on the page itself.
struct ReaderSettingsSheet: View {
    let session: ReaderSession

    init(session: ReaderSession) {
        self.session = session
    }

    var body: some View {
        NavigationStack {
            Form {
                ReaderPreferencesSections(session: session)
            }
            .navigationTitle("読書設定")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    WakingButton("完了") { session.settingsPresented = false }
                        .accessibilityIdentifier("readerSettingsDone")
                }
            }
        }
        .tint(Theme.accent)
        // The cover follows the canvas (light on 白) for the status bar;
        // this system-styled sheet stays on the app's dark palette, which
        // the amber accent is tuned for.
        .preferredColorScheme(.dark)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("readerSettings")
        // VoiceOver's escape. Left to the system, the sheet is on its way out
        // before the session hears of it.
        .accessibilityAction(.escape) {
            if !session.spentOnWaking() { session.settingsPresented = false }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }
}

/// Reader settings as `Form` sections, shared by the in-reader sheet and
/// the app's settings screen (which embeds `ReaderPreferencesSections()`
/// inside its own `Form`, hence sections and not a `Form`).
///
/// With a session, settings that change the layout go through the
/// session's setters so the open book re-lays out around the current page.
/// Without one (app settings, no book open) they write straight to
/// `ReaderPreferences.shared`, which the next book reads.
struct ReaderPreferencesSections: View {
    let session: ReaderSession?

    init(session: ReaderSession? = nil) {
        self.session = session
    }

    @Environment(Vigil.self) private var vigil: Vigil?

    private var prefs: ReaderPreferences {
        session?.prefs ?? ReaderPreferences.shared
    }

    var body: some View {
        Section {
            Picker("読む方向", selection: directionBinding) {
                Text("右から左").tag(ReadingDirection.rightToLeft)
                Text("左から右").tag(ReadingDirection.leftToRight)
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("readerPrefDirection")
        } header: {
            Text("読む方向")
        } footer: {
            Text("漫画は「右から左」。切り替えるとタップの向きも合わせて変わります。")
        }

        Section {
            Toggle("左タップで次へ", isOn: binding(\.tapForwardLeft))
                .accessibilityIdentifier("readerPrefTapForwardLeft")
        } header: {
            Text("タップ操作")
        } footer: {
            Text("画面の左右の端をタップするとページをめくります。中央のタップでメニューを表示・非表示にします。")
        }

        Section {
            Toggle("見開き表示", isOn: landscapeSpreadBinding)
                .accessibilityIdentifier("readerPrefLandscapeSpread")
            Toggle("単ページで前後のページを見せる", isOn: landscapePeekBinding)
                .disabled(prefs.landscapeSpread)
                .accessibilityIdentifier("readerPrefLandscapePeek")
        } header: {
            Text("横向き")
        } footer: {
            Text("見開き表示がオフのとき、前後のページを左右の余白に少し見せます。")
        }

        Section {
            Toggle("ページめくりのアニメーション", isOn: binding(\.pageTurnAnimation))
                .accessibilityIdentifier("readerPrefPageTurnAnimation")
            Toggle("紙のようにめくる", isOn: binding(\.paperPageTurn))
                .accessibilityIdentifier("readerPrefPaperPageTurn")
            Toggle("触覚フィードバック", isOn: binding(\.haptics))
                .accessibilityIdentifier("readerPrefHaptics")
        } header: {
            Text("操作")
        } footer: {
            Text("「紙のようにめくる」は試験中の機能です。オンにすると、ページが紙のように曲がって指に付いてきます。「視差効果を減らす」がオンのときと、横向きで前後のページを見せているとき、縦に長いページの前後では、紙のめくりになりません。")
        }

        Section {
            Toggle("余白を詰める", isOn: trimsMarginsBinding)
                .accessibilityIdentifier("readerPrefTrimsMargins")
            Picker("背景色", selection: backgroundBinding) {
                ForEach(ReaderBackground.allCases, id: \.self) { bg in
                    Text(bg.label).tag(bg)
                }
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("readerPrefBackground")
        } header: {
            Text("表示")
        }
    }

    // MARK: - Bindings

    /// Plain stored settings: nothing needs a relayout, the engine reads
    /// them at the moment of use.
    private func binding(_ keyPath: ReferenceWritableKeyPath<ReaderPreferences, Bool>) -> Binding<Bool> {
        let prefs = prefs
        return Binding(get: { prefs[keyPath: keyPath] },
                       set: { prefs[keyPath: keyPath] = $0 }).wakingFirst(vigil)
    }

    private var directionBinding: Binding<ReadingDirection> {
        let prefs = prefs
        let session = session
        return Binding(get: { prefs.direction },
                       set: { d in
                           if let session { session.setDirection(d) } else { prefs.applyDirection(d) }
                       }).wakingFirst(vigil)
    }

    private var landscapeSpreadBinding: Binding<Bool> {
        let prefs = prefs
        let session = session
        return Binding(get: { prefs.landscapeSpread },
                       set: { on in
                           if let session { session.setLandscapeSpread(on) } else { prefs.landscapeSpread = on }
                       }).wakingFirst(vigil)
    }

    private var landscapePeekBinding: Binding<Bool> {
        let prefs = prefs
        let session = session
        return Binding(get: { prefs.landscapePeek },
                       set: { on in
                           if let session { session.setLandscapePeek(on) } else { prefs.landscapePeek = on }
                       }).wakingFirst(vigil)
    }

    private var trimsMarginsBinding: Binding<Bool> {
        let prefs = prefs
        let session = session
        return Binding(get: { prefs.trimsMargins },
                       set: { on in
                           if let session { session.setTrimsMargins(on) } else { prefs.trimsMargins = on }
                       }).wakingFirst(vigil)
    }

    private var backgroundBinding: Binding<ReaderBackground> {
        let prefs = prefs
        let session = session
        return Binding(get: { prefs.background },
                       set: { bg in
                           if let session { session.setBackground(bg) } else { prefs.background = bg }
                       }).wakingFirst(vigil)
    }
}
