package si.goat.mobile

import android.content.Intent
import android.os.Bundle
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.fragment.app.FragmentActivity
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import kotlinx.coroutines.flow.MutableStateFlow
import si.goat.mobile.core.AppThemeMode
import si.goat.mobile.core.GoatCoreClient
import si.goat.mobile.core.PreviewGoatCoreClient
import si.goat.mobile.cutover.AndroidBiometricApprovalAuthorizer
import si.goat.mobile.ui.theme.GoatNativeTheme
import si.goat.mobile.ui.workspace.GoatWorkspaceApp

class MainActivity : FragmentActivity() {
    private val pendingDeepLinkFlow = MutableStateFlow<String?>(null)

    override fun onCreate(savedInstanceState: Bundle?) {
        enableEdgeToEdge()
        super.onCreate(savedInstanceState)

        captureDeepLink(intent)
        val app = application as GoatNativeApplication
        val biometricAuthorizer = AndroidBiometricApprovalAuthorizer(
            context = this,
            activityProvider = { this },
        )

        setContent {
            // [P0-3] PreviewGoatCoreClient and the demo toggle are strictly gated behind
            // BuildConfig.DEBUG (matching iOS #if DEBUG). Release builds NEVER instantiate
            // preview fixtures or expose a demo switch.
            var usePreviewDemo by remember { mutableStateOf(false) }
            var previewClient by remember { mutableStateOf<GoatCoreClient?>(null) }

            val activeClient: GoatCoreClient = if (BuildConfig.DEBUG && usePreviewDemo) {
                previewClient ?: PreviewGoatCoreClient(penChannel = app.coreClient.penChannel).also {
                    previewClient = it
                }
            } else {
                app.coreClient
            }

            val preferences by activeClient.preferences.collectAsStateWithLifecycle()
            val pendingDeepLink by pendingDeepLinkFlow.collectAsStateWithLifecycle()
            val darkTheme = when (preferences.themeMode) {
                AppThemeMode.SYSTEM -> isSystemInDarkTheme()
                AppThemeMode.LIGHT -> false
                AppThemeMode.DARK -> true
            }

            GoatNativeTheme(
                darkTheme = darkTheme,
                dynamicColor = preferences.dynamicColorEnabled,
            ) {
                GoatWorkspaceApp(
                    coreClient = activeClient,
                    cutoverStateFlow = app.cutoverMigrationState,
                    onRetryCutover = { app.retryLegacySecureStoreMigration() },
                    isPreviewDemoActive = BuildConfig.DEBUG && usePreviewDemo,
                    onTogglePreviewDemo = if (BuildConfig.DEBUG) {
                        {
                            val next = !usePreviewDemo
                            if (next && previewClient == null) {
                                previewClient = PreviewGoatCoreClient(penChannel = app.coreClient.penChannel)
                            }
                            usePreviewDemo = next
                        }
                    } else {
                        null
                    },
                    biometricAuthorizer = biometricAuthorizer,
                    ffiMetricsProvider = app.ffiMetricsProvider,
                    pendingDeepLinkUrl = pendingDeepLink,
                    onConsumeDeepLink = { pendingDeepLinkFlow.value = null },
                )
            }
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        captureDeepLink(intent)
    }

    private fun captureDeepLink(intent: Intent?) {
        val raw = intent?.dataString?.takeIf { it.isNotBlank() } ?: return
        pendingDeepLinkFlow.value = raw
    }
}
