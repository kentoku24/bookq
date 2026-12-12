import androidx.compose.ui.window.ComposeUIViewController
import dev.bookq.poccmp.App
import dev.bookq.poccmp.DEFAULT_SERVER_URL
import platform.Foundation.NSBundle
import platform.UIKit.UIViewController

// Cloudflare Access service token (#728) は Info.plist の CFAccessClientId /
// CFAccessClientSecret から読む。値は smoke 用にローカルでだけ埋め、
// commit はしない (.env の CLOUDFLARE_ACCESS_CLIENT_ID/SECRET と同値)。
private fun infoValue(key: String): String =
    (NSBundle.mainBundle.objectForInfoDictionaryKey(key) as? String).orEmpty()

fun MainViewController(): UIViewController = ComposeUIViewController {
    App(
        serverUrl = DEFAULT_SERVER_URL,
        startReader = false,
        cfAccessClientId = infoValue("CFAccessClientId"),
        cfAccessClientSecret = infoValue("CFAccessClientSecret"),
    )
}
