import androidx.compose.ui.window.ComposeUIViewController
import dev.bookq.poccmp.App
import dev.bookq.poccmp.DEFAULT_SERVER_URL
import platform.UIKit.UIViewController

fun MainViewController(): UIViewController = ComposeUIViewController {
    App(serverUrl = DEFAULT_SERVER_URL, startReader = false)
}
