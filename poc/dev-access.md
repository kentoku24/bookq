# PoC の dev サーバ接続 (#728)

両 PoC の接続先は Cloudflare dev tunnel `https://bookq-dev.mats.dpdns.org`
(#728、`./dev.sh expose` した環境に届く)。Cloudflare Access が前段にあるため、
native client は service token header (`CF-Access-Client-Id` /
`CF-Access-Client-Secret`) を全リクエストに付ける必要がある。値は main
checkout の `.env` の `CLOUDFLARE_ACCESS_CLIENT_ID` / `CLOUDFLARE_ACCESS_CLIENT_SECRET`
と同値で、**commit しない**。

## Flutter (`poc/flutter-reader`)

compile-time の dart-define で注入:

```bash
set -a; . /path/to/main/.env; set +a   # または手動 export
flutter build ios --dart-define=CF_ACCESS_CLIENT_ID=$CLOUDFLARE_ACCESS_CLIENT_ID \
                  --dart-define=CF_ACCESS_CLIENT_SECRET=$CLOUDFLARE_ACCESS_CLIENT_SECRET
flutter run   --dart-define=CF_ACCESS_CLIENT_ID=$CLOUDFLARE_ACCESS_CLIENT_ID \
                  --dart-define=CF_ACCESS_CLIENT_SECRET=$CLOUDFLARE_ACCESS_CLIENT_SECRET
```

API リクエストと `Image.network` / `NetworkImage` の両方に header が付く。
未指定なら header 無しで起動する (Access の無い経路用)。

## CMP (`poc/cmp-reader`)

- Android: `local.properties` (gitignore 済み) の `cfAccessClientId` /
  `cfAccessClientSecret`、または同名の環境変数が BuildConfig に焼き込まれる。
  `am start` の extra `cfAccessClientId` / `cfAccessClientSecret` はそれより優先。
- iOS: `iosApp/iosApp/Info.plist` に `CFAccessClientId` / `CFAccessClientSecret`
  キーをローカルでだけ追加する (commit しない):

```bash
/usr/libexec/PlistBuddy -c "Add :CFAccessClientId string $CLOUDFLARE_ACCESS_CLIENT_ID" \
    iosApp/iosApp/Info.plist
/usr/libexec/PlistBuddy -c "Add :CFAccessClientSecret string $CLOUDFLARE_ACCESS_CLIENT_SECRET" \
    iosApp/iosApp/Info.plist
```

画像は coil3 — `SingletonImageLoader` に BookqApi と同じ Ktor client を
渡しているので header は自動で付く。

## 補足

- 計測ハーネス (`poc/ui-bench/run-android-bench.sh`) の最終計測は quick tunnel
  経路で完了済み。quick tunnel の URL は commit していない (一時的な認証なし
  公開のため)。再計測する場合は上記の header 注入を済ませて bookq-dev を使うこと。
