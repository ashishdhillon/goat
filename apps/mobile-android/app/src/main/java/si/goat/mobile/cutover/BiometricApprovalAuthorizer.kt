package si.goat.mobile.cutover

import android.content.Context
import androidx.biometric.BiometricManager
import androidx.biometric.BiometricPrompt
import androidx.core.content.ContextCompat
import androidx.fragment.app.FragmentActivity
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlin.coroutines.resume

sealed interface BiometricApprovalOutcome {
    data object Authorized : BiometricApprovalOutcome
    data class Denied(val reason: String) : BiometricApprovalOutcome
}

/**
 * Hardware-backed biometric gate for high-risk command approvals (1:1 mirror of iOS SSOT
 * `BiometricApprovalAuthorizer.swift`).
 *
 * Defaults fail-closed so tests, headless runs, or devices without enrolled strong biometrics
 * NEVER silently auto-approve destructive actions.
 */
interface BiometricApprovalAuthorizer {
    suspend fun authorize(reason: String): BiometricApprovalOutcome
}

class FailClosedBiometricApprovalAuthorizer(
    private val detail: String = "Biometric verification is required before approving actions.",
) : BiometricApprovalAuthorizer {
    override suspend fun authorize(reason: String): BiometricApprovalOutcome =
        BiometricApprovalOutcome.Denied(detail)
}

/**
 * AndroidX `BiometricPrompt` + `GoatApprovalSigningCore`-compatible strong biometric authorizer.
 * Uses `BIOMETRIC_STRONG` (matching `GoatApprovalSigningCore` KeyStore AES-GCM key parameters)
 * and fails closed whenever no `FragmentActivity` host or enrolled strong biometric is present.
 */
class AndroidBiometricApprovalAuthorizer(
    private val context: Context,
    private val activityProvider: () -> FragmentActivity? = { context as? FragmentActivity },
) : BiometricApprovalAuthorizer {

    override suspend fun authorize(reason: String): BiometricApprovalOutcome {
        val manager = BiometricManager.from(context)
        val availability = manager.canAuthenticate(BiometricManager.Authenticators.BIOMETRIC_STRONG)
        if (availability != BiometricManager.BIOMETRIC_SUCCESS) {
            return BiometricApprovalOutcome.Denied(
                "Strong biometric authentication is unavailable on this device (code $availability).",
            )
        }
        val activity = activityProvider()
            ?: return BiometricApprovalOutcome.Denied(
                "Biometric prompt requires an active FragmentActivity host.",
            )

        return suspendCancellableCoroutine { continuation ->
            val executor = ContextCompat.getMainExecutor(activity)
            val callback = object : BiometricPrompt.AuthenticationCallback() {
                override fun onAuthenticationSucceeded(result: BiometricPrompt.AuthenticationResult) {
                    if (continuation.isActive) {
                        continuation.resume(BiometricApprovalOutcome.Authorized)
                    }
                }

                override fun onAuthenticationError(errorCode: Int, errString: CharSequence) {
                    if (continuation.isActive) {
                        val message = errString.toString().ifBlank { "Biometric verification cancelled." }
                        continuation.resume(BiometricApprovalOutcome.Denied(message))
                    }
                }
            }
            val promptInfo = BiometricPrompt.PromptInfo.Builder()
                .setTitle("Confirm GOAT 2 Approval")
                .setSubtitle(reason.ifBlank { "Verify your identity to approve this request." })
                .setAllowedAuthenticators(BiometricManager.Authenticators.BIOMETRIC_STRONG)
                .setNegativeButtonText("Cancel")
                .build()

            var activePrompt: BiometricPrompt? = null
            continuation.invokeOnCancellation {
                executor.execute {
                    runCatching { activePrompt?.cancelAuthentication() }
                }
            }

            executor.execute {
                if (!continuation.isActive) return@execute
                try {
                    val prompt = BiometricPrompt(activity, executor, callback)
                    activePrompt = prompt
                    prompt.authenticate(promptInfo)
                } catch (error: Throwable) {
                    if (continuation.isActive) {
                        val category = error::class.simpleName ?: "BiometricPromptError"
                        continuation.resume(
                            BiometricApprovalOutcome.Denied("Biometric prompt failed ($category)."),
                        )
                    }
                }
            }
        }
    }
}
