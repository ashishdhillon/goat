package si.goat.mobile

import android.content.Intent
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.runtime.getValue
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.lifecycleScope
import kotlinx.coroutines.launch
import si.goat.mobile.core.AppThemeMode
import si.goat.mobile.core.GoatCoreClient
import si.goat.mobile.core.GoatCoreLog
import si.goat.mobile.core.PairingLinkParser
import si.goat.mobile.ui.theme.GoatNativeTheme
import si.goat.mobile.ui.workspace.GoatWorkspaceApp

class MainActivity : ComponentActivity() {
    /**
     * The core client this activity renders. Always the application's real client, except in
     * debug builds launched with the demo extra (see DemoLaunch in src/debug and src/release).
     */
    internal lateinit var activeCoreClient: GoatCoreClient
        private set

    private var isDemoSession: Boolean = false
    private var lastHandledPairingUri: String? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        enableEdgeToEdge()
        super.onCreate(savedInstanceState)
        lastHandledPairingUri = savedInstanceState?.getString(STATE_LAST_HANDLED_PAIRING_URI)

        val app = application as GoatNativeApplication
        val demoClient = DemoLaunch.clientFor(intent, app.coreClient.penChannel)
        isDemoSession = demoClient != null
        activeCoreClient = demoClient ?: app.coreClient
        if (demoClient != null) {
            GoatCoreLog.i("Active core client: PreviewGoatCoreClient (penChannel=${demoClient.penChannel.wireName}, reason=demo_intent_extra)")
        }
        val client = activeCoreClient
        handleIncomingPairingIntent(intent)

        setContent {
            val preferences by client.preferences.collectAsStateWithLifecycle()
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
                    coreClient = client,
                    cutoverStateFlow = app.cutoverMigrationState,
                    onRetryCutover = { app.retryLegacySecureStoreMigration() },
                    isPreviewDemoActive = demoClient != null,
                    // RN has no in-app demo switch, so the Library and Pairing toggle stays hidden.
                    onTogglePreviewDemo = null,
                )
            }
        }
    }

    override fun onSaveInstanceState(outState: Bundle) {
        super.onSaveInstanceState(outState)
        lastHandledPairingUri?.let { outState.putString(STATE_LAST_HANDLED_PAIRING_URI, it) }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        handleIncomingPairingIntent(intent)
    }

    private fun handleIncomingPairingIntent(incoming: Intent?) {
        if (isDemoSession) return
        if (incoming?.action != Intent.ACTION_VIEW) return
        if (incoming.getBooleanExtra(EXTRA_PAIRING_INTENT_CONSUMED, false)) return
        val rawUri = incoming.data?.toString()?.trim().orEmpty()
        if (rawUri.isEmpty()) return
        if (rawUri == lastHandledPairingUri) return
        val scheme = incoming.data?.scheme?.lowercase().orEmpty()
        if (scheme !in PairingLinkParser.ACCEPTED_APP_SCHEMES) return
        val host = incoming.data?.host?.lowercase().orEmpty()
        val path = incoming.data?.path.orEmpty().trim('/')
        if (host != "pair" && path != "pair") return

        lastHandledPairingUri = rawUri
        incoming.putExtra(EXTRA_PAIRING_INTENT_CONSUMED, true)
        lifecycleScope.launch {
            activeCoreClient.submitPairingLink(rawUri)
        }
    }

    companion object {
        private const val EXTRA_PAIRING_INTENT_CONSUMED = "si.goat.mobile.PAIRING_INTENT_CONSUMED"
        private const val STATE_LAST_HANDLED_PAIRING_URI = "si.goat.mobile.LAST_HANDLED_PAIRING_URI"
    }
}
