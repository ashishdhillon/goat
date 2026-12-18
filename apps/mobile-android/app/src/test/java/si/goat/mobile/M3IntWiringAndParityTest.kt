package si.goat.mobile

import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.test.UnconfinedTestDispatcher
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import si.goat.mobile.core.AppThemeMode
import si.goat.mobile.core.CoreActionResult
import si.goat.mobile.core.CutoverGatedGoatCoreClient
import si.goat.mobile.core.FfiBoundaryMetricsSnapshot
import si.goat.mobile.core.HostScopedThreadId
import si.goat.mobile.core.InlineDecisionState
import si.goat.mobile.core.LiveGoatCoreClient
import si.goat.mobile.core.NativeClientBridge
import si.goat.mobile.core.NativeClientChange
import si.goat.mobile.core.NativeClientChangeBatch
import si.goat.mobile.core.NativeClientChangeKind
import si.goat.mobile.core.NativeClientLifecycleReport
import si.goat.mobile.core.NativeClientOutboundFrame
import si.goat.mobile.core.NativeClientQuiesceReport
import si.goat.mobile.core.NativeClientRpcSpec
import si.goat.mobile.core.NativeClientSurface
import si.goat.mobile.core.NotificationPrivacyMode
import si.goat.mobile.core.PenChannel
import si.goat.mobile.core.PreviewGoatCoreClient
import si.goat.mobile.cutover.BiometricApprovalAuthorizer
import si.goat.mobile.cutover.BiometricApprovalOutcome
import si.goat.mobile.cutover.CatalogSchemaValidator
import si.goat.mobile.features.diagnostics.LiveDiagnosticsService
import si.goat.mobile.features.diagnostics.PreviewDiagnosticsService
import si.goat.mobile.features.gitwrite.M4BParityClients
import si.goat.mobile.features.gitwrite.M4BRoute
import si.goat.mobile.features.gitwrite.UnconfiguredM4BException
import si.goat.mobile.features.gitwrite.unconfigured
import si.goat.mobile.features.settings.M4CResult
import si.goat.mobile.features.settings.M4CRoute
import si.goat.mobile.ui.features.inbox.InboxViewModel
import si.goat.mobile.ui.features.library.LibraryViewModel
import si.goat.mobile.ui.features.pairing.PairingParseResult
import si.goat.mobile.ui.features.pairing.PairingParser
import si.goat.mobile.ui.features.thread.ThreadViewModel
import si.goat.mobile.ui.workspace.GoatDeepLinkDestination
import si.goat.mobile.ui.workspace.GoatDeepLinkRouter
import si.goat.mobile.ui.workspace.M4ARoute
import si.goat.mobile.ui.workspace.M4ARouteRegistry

@OptIn(ExperimentalCoroutinesApi::class)
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class M3IntWiringAndParityTest {

    @Test
    fun cutoverGatedClientBlocksRemoteUntilSettledAndAllowsLocalPreferences() = runTest(UnconfinedTestDispatcher()) {
        val cutoverFlow = MutableStateFlow<CutoverMigrationState>(
            CutoverMigrationState.Failed(errorCategory = "KeyStoreException"),
        )
        val underlying = PreviewGoatCoreClient()
        val gated = CutoverGatedGoatCoreClient(
            underlying = underlying,
            cutoverStateFlow = cutoverFlow,
        )

        assertTrue(gated.refreshWorkspace() is CoreActionResult.Unavailable)
        assertTrue(gated.submitPairingLink("goat2://pair?code=ABCD-1234") is CoreActionResult.Unavailable)

        // Local appearance preferences remain available even while cutover needs retry.
        assertEquals(CoreActionResult.Accepted, gated.updateAppTheme(AppThemeMode.DARK))
        assertEquals(AppThemeMode.DARK, gated.preferences.value.themeMode)

        // Once cutover completes, remote operations proceed normally.
        cutoverFlow.value = CutoverMigrationState.NoLegacyData
        assertEquals(CoreActionResult.Accepted, gated.refreshWorkspace())
    }

    @Test
    fun liveClientPullDrainEarlyRpcErrorPropagationHostIsolationQuiesceAndTelemetryWork() =
        runTest(UnconfinedTestDispatcher()) {
            val fakeBridge = FakeNativeClientBridge()
            val client = LiveGoatCoreClient(
                bridge = fakeBridge,
                penChannel = PenChannel.RELEASE,
                scope = backgroundScope,
            )

            // Early RPC response emitted inside sendRpcRequest before awaiting deferred is buffered cleanly.
            val sendResult = client.sendMessage("thread-1", "hello from android")
            assertEquals(CoreActionResult.Accepted, sendResult)
            assertEquals("thread_send", fakeBridge.lastMethod)

            // Explicit offline environment NEVER falls back to another connected host.
            val crossHost = client.switchActiveHost("offline-host")
            assertTrue(crossHost is CoreActionResult.Unavailable)

            // RPC error (ok == false) propagates as Unavailable, never fake Accepted.
            fakeBridge.nextRpcOk = false
            val failedSend = client.sendMessage("thread-1", "should fail")
            assertTrue(failedSend is CoreActionResult.Unavailable)
            fakeBridge.nextRpcOk = true

            // Lifecycle background quiesce closes both SQLite handles cleanly.
            client.didEnterBackground()
            assertEquals(1, fakeBridge.quiesceCount)
            assertEquals(true, client.lastQuiesceReport?.safeToSuspend)
            assertEquals(0, client.lastQuiesceReport?.totalOpenConnectionsAfter)

            client.willEnterForeground()
            assertTrue(fakeBridge.resumeCount >= 1)

            // LiveDiagnosticsService surfaces real FFI metrics without fake logs.
            val liveDiag = LiveDiagnosticsService(ffiMetricsProvider = client)
            val liveSnap = liveDiag.loadDiagnostics()
            assertTrue(liveSnap is M4CResult.Success)
            val loaded = (liveSnap as M4CResult.Success).value
            assertTrue(loaded.recentLogs.isEmpty())
            assertEquals(42L, loaded.ffiMetrics?.rustInternalEventsTotal)

            val diagService = PreviewDiagnosticsService(ffiMetricsProvider = client)
            val bundle = diagService.buildRedactedExport()
            assertTrue(bundle is M4CResult.Success)
            val payload = (bundle as M4CResult.Success).value.payload
            assertTrue(payload.contains("ffi_rust_internal_events: 42"))
            assertTrue(payload.contains("ffi_calls_total: 7"))
        }

    @Test
    fun inboxAndThreadBiometricAuthorizerFailsClosedAndRevalidatesConcurrentDenial() =
        runTest(UnconfinedTestDispatcher()) {
            val client = PreviewGoatCoreClient()

            // Default authorizer MUST fail closed on approve = true.
            val failClosedInbox = InboxViewModel(coreClient = client, scope = backgroundScope)
            failClosedInbox.respondApproval("appr-release-1", approve = true)
            assertNull(client.workspace.value.inboxItems.first { it.id == "appr-release-1" }.resolvedLabel)
            assertNotNull(failClosedInbox.uiState.value.feedbackMessage)

            // Concurrent denial while biometric prompt is open must NOT be overwritten on authorization.
            val bioGate = CompletableDeferred<BiometricApprovalOutcome>()
            val suspendingBio = object : BiometricApprovalAuthorizer {
                override suspend fun authorize(reason: String): BiometricApprovalOutcome = bioGate.await()
            }
            val threadVm = ThreadViewModel(
                threadId = "thread-m3b",
                coreClient = client,
                scope = backgroundScope,
                biometricAuthorizer = suspendingBio,
            )
            threadVm.respondToApproval("appr-release-1", approve = true)
            client.respondToInlineApproval("thread-m3b", "appr-release-1", approve = false)
            bioGate.complete(BiometricApprovalOutcome.Authorized)

            val finalDecision = client.observeThread("thread-m3b").value!!.items
                .first { it.approval?.approvalId == "appr-release-1" }.approval!!.decisionState
            assertEquals(InlineDecisionState.DENIED, finalDecision)
        }

    @Test
    fun pairingParserDeepLinksPenChannelHostScopedIdAndCatalogValidatorEnforceSecurity() =
        runTest(UnconfinedTestDispatcher()) {
            assertTrue(PairingParser.isIpLiteral("192.168.1.42"))
            assertFalse(PairingParser.isIpLiteral("999.168.1.42"))
            assertTrue(PairingParser.parsePairingInput("goat2://pair?code=ABCD-1234") is PairingParseResult.Valid)
            assertTrue(PairingParser.parsePairingInput("goat2-native://pair?pen=token_abc&route=tailscale") is PairingParseResult.Valid)
            assertTrue(PairingParser.parsePairingInput("https://host.example.com/pair#token=xyz") is PairingParseResult.Valid)
            assertTrue(PairingParser.parsePairingInput("http://192.168.1.10:3773/pair?code=1234") is PairingParseResult.Valid)

            // Reject public HTTP, embedded credentials, and nested scheme smuggling.
            assertTrue(PairingParser.parsePairingInput("http://public.example.com/pair") is PairingParseResult.Invalid)
            assertTrue(PairingParser.parsePairingInput("https://user:pass@host.example.com/pair") is PairingParseResult.Invalid)
            assertTrue(PairingParser.parsePairingInput("goat2://pair?url=file:///etc/passwd") is PairingParseResult.Invalid)
            assertTrue(PairingParser.parsePairingInput("goat2://host?url=javascript:alert(1)") is PairingParseResult.Invalid)

            // Deep link router covers pairing, host-scoped threads, and all M4-A/B/C registries,
            // while rejecting raw and percent-encoded path traversal.
            assertTrue(GoatDeepLinkRouter.resolve("t3code://pair?code=LEGACY") is GoatDeepLinkDestination.Pairing)
            assertEquals(
                GoatDeepLinkDestination.Thread(HostScopedThreadId("mac-studio", "thr-9")),
                GoatDeepLinkRouter.resolve("goat2://thread/mac-studio/thr-9"),
            )
            assertEquals(GoatDeepLinkDestination.M4A(M4ARoute.DIFF), GoatDeepLinkRouter.resolve("goat2://diff"))
            assertEquals(GoatDeepLinkDestination.M4A(M4ARoute.FILES), GoatDeepLinkRouter.resolve("goat2://files"))
            assertEquals(GoatDeepLinkDestination.M4A(M4ARoute.TERMINAL), GoatDeepLinkRouter.resolve("goat2://terminal"))
            assertEquals(GoatDeepLinkDestination.M4A(M4ARoute.PULL_REQUESTS), GoatDeepLinkRouter.resolve("goat2://prs"))
            assertEquals(GoatDeepLinkDestination.M4B(M4BRoute.GIT_WRITE), GoatDeepLinkRouter.resolve("goat2://git-write"))
            assertEquals(GoatDeepLinkDestination.M4B(M4BRoute.LIVE_VIEW), GoatDeepLinkRouter.resolve("goat2://live-view"))
            assertEquals(GoatDeepLinkDestination.M4C(M4CRoute.DIAGNOSTICS), GoatDeepLinkRouter.resolve("goat2://diagnostics"))
            assertNull(GoatDeepLinkRouter.resolve("goat2://thread/../../etc/passwd"))
            assertNull(GoatDeepLinkRouter.resolve("goat2://thread/%2e%2e/secret"))
            assertNull(M4ARouteRegistry.resolve("goat2://diff/extra?evil=1"))
            assertEquals(4, M4ARouteRegistry.allRoutes.size)

            // PenChannel resolution matches GoatPenChannelResolver 1:1.
            assertEquals(PenChannel.DEV, PenChannel.resolve("si.goat.goat2.native.dev"))
            assertEquals(PenChannel.RELEASE, PenChannel.resolve("si.goat.goat2.native"))
            assertEquals(PenChannel.DEV, PenChannel.resolve("si.goat.goat2.native", explicitChannel = "dev"))

            // CatalogSchemaValidator accepts real RN schemaVersion == 1 + cloud meta v2, rejects future versions.
            assertTrue(
                CatalogSchemaValidator.validate(
                    CatalogSchemaValidator.CONNECTION_CATALOG_V1_KEY,
                    """{"schemaVersion":1,"targets":[{"environmentId":"env-1"}],"profiles":[],"credentials":[],"remoteDpopTokens":[]}""",
                ) is CatalogSchemaValidator.ValidationResult.Valid,
            )
            assertTrue(
                CatalogSchemaValidator.validate(
                    CatalogSchemaValidator.CONNECTION_CATALOG_V1_KEY,
                    """{"schemaVersion":2,"targets":[],"profiles":[],"credentials":[],"remoteDpopTokens":[]}""",
                ) is CatalogSchemaValidator.ValidationResult.Invalid,
            )
            assertTrue(
                CatalogSchemaValidator.validate(
                    CatalogSchemaValidator.CLOUD_META_V1_KEY,
                    """{"v":2,"slot":0,"parts":3}""",
                ) is CatalogSchemaValidator.ValidationResult.Valid,
            )

            // Release unconfigured M4-B clients fail closed rather than returning fake fixtures.
            val unconfiguredM4B = M4BParityClients.unconfigured()
            var threw = false
            try {
                unconfiguredM4B.gitWrite.loadSnapshot()
            } catch (_: UnconfiguredM4BException) {
                threw = true
            }
            assertTrue(threw)
        }

    @Test
    fun libraryPrivacyPreferenceWritesAreSerializedByGeneration() = runTest(UnconfinedTestDispatcher()) {
        val client = PreviewGoatCoreClient()
        val vm = LibraryViewModel(
            coreClient = client,
            cutoverStateFlow = MutableStateFlow(CutoverMigrationState.NoLegacyData),
            onRetryCutover = {},
            scope = backgroundScope,
        )
        vm.setNotificationPrivacy(NotificationPrivacyMode.FULL_PREVIEW)
        vm.setNotificationPrivacy(NotificationPrivacyMode.SAFE_GENERIC)
        assertEquals(NotificationPrivacyMode.SAFE_GENERIC, client.preferences.value.notificationPrivacy)
    }

    private class FakeNativeClientBridge : NativeClientBridge {
        private var wakeCallback: (() -> Unit)? = null
        private val pending = ArrayDeque<NativeClientChange>()
        var lastMethod: String? = null
        var nextRpcOk: Boolean = true
        var quiesceCount: Int = 0
        var resumeCount: Int = 0

        override fun subscribeWake(onWake: () -> Unit): Long {
            wakeCallback = onWake
            return 1L
        }

        override fun unsubscribeWake(subscriptionId: Long): Boolean {
            wakeCallback = null
            return true
        }

        override fun drainChanges(byteBudget: Long): NativeClientChangeBatch {
            val out = mutableListOf<NativeClientChange>()
            while (pending.isNotEmpty()) out.add(pending.removeFirst())
            return NativeClientChangeBatch(changes = out, hasMore = false, approxBytes = out.size * 64L)
        }

        override fun setActiveSurface(surface: NativeClientSurface, nowMs: Long) = Unit

        override fun sendRpcRequest(
            spec: NativeClientRpcSpec,
            socketId: String,
            attachmentEpoch: Long,
            clientRequestId: String?,
            sendViaPen: Boolean,
            nowMs: Long,
        ): NativeClientOutboundFrame {
            lastMethod = spec.method
            val reqId = clientRequestId ?: "req-1"
            pending.addLast(
                NativeClientChange(
                    kind = NativeClientChangeKind.RPC_RESPONSE,
                    environmentId = spec.environmentId,
                    threadId = null,
                    requestId = reqId,
                    payloadJson = if (nextRpcOk) """{"ok":true}""" else "",
                    rpcOk = nextRpcOk,
                    rpcErrorCode = if (nextRpcOk) null else "ERR_TEST",
                ),
            )
            wakeCallback?.invoke()
            return NativeClientOutboundFrame(
                environmentId = spec.environmentId,
                socketId = socketId,
                attachmentEpoch = attachmentEpoch,
                requestId = reqId,
                clientRequestId = clientRequestId,
                subscriptionId = null,
                payloadJson = spec.paramsJson,
            )
        }

        override fun canonicalMethod(method: String): String = method.replace('.', '_')

        override fun willResignActive(nowMs: Long) = NativeClientLifecycleReport(1L, resumed = false)

        override fun quiesceAndClose(deadlineMs: Long, nowMs: Long): NativeClientQuiesceReport {
            quiesceCount++
            return NativeClientQuiesceReport(1L, safeToSuspend = true, totalOpenConnectionsAfter = 0)
        }

        override fun resumeWrites(nowMs: Long): NativeClientLifecycleReport {
            resumeCount++
            return NativeClientLifecycleReport(2L, resumed = true)
        }

        override fun trimMemory(keepActiveSurface: Boolean) = Unit

        override fun ffiMetrics(): FfiBoundaryMetricsSnapshot = FfiBoundaryMetricsSnapshot(
            rustInternalEventsTotal = 42L,
            ffiCallsTotal = 7L,
            ffiBytesOutTotal = 4096L,
            wakeSignalsTotal = 3L,
            coalescedBatchesTotal = 2L,
            offscreenSuppressedEventsTotal = 18L,
        )

        override fun shutdown(nowMs: Long) =
            NativeClientQuiesceReport(2L, safeToSuspend = true, totalOpenConnectionsAfter = 0)
    }
}
