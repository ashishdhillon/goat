package si.goat.mobile

import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.test.UnconfinedTestDispatcher
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import si.goat.mobile.core.CoreActionResult
import si.goat.mobile.core.CoreConnectionState
import si.goat.mobile.core.CoreValueResult
import si.goat.mobile.core.CutoverGatedGoatCoreClient
import si.goat.mobile.core.DiffScope
import si.goat.mobile.core.HostScopedThreadId
import si.goat.mobile.core.LiveGoatCoreClient
import si.goat.mobile.core.NativeChangeKind
import si.goat.mobile.core.NativeClientChange
import si.goat.mobile.core.NativeClientSurface
import si.goat.mobile.core.NativeShellCardRecord
import si.goat.mobile.core.PairingLinkParser
import si.goat.mobile.core.PairingParseResult
import si.goat.mobile.core.PairingState
import si.goat.mobile.core.ParsedPairingPayload
import si.goat.mobile.core.PenChannel
import si.goat.mobile.core.PenPairingHttpResponse
import si.goat.mobile.core.PrFilter
import si.goat.mobile.cutover.CatalogSchemaValidator
import si.goat.mobile.cutover.SecureSecretStore
import java.io.ByteArrayOutputStream
import java.nio.charset.StandardCharsets
import java.util.Base64

@OptIn(ExperimentalCoroutinesApi::class)
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class M3IntAndroidRealHubTest {

    @Test
    fun path1_penQrV2DecodeAndRealHubPairingOpensManagedSocket() = runTest(UnconfinedTestDispatcher()) {
        val nowSec = 1_800_000_000L
        val qrLink = buildPenQrV2Link(
            relay = "wss://158-180-76-7.sslip.io",
            directIpv4 = byteArrayOf(100, 64, 1, 22),
            directPort = 47021,
            expiresAtSeconds = nowSec + 300L,
        )

        val parsed = PairingLinkParser.parse(qrLink, PenChannel.DEFAULT_RELEASE_RELAYS, nowSec)
        assertTrue(parsed is PairingParseResult.Valid)
        val qrPayload = (parsed as PairingParseResult.Valid).payload as ParsedPairingPayload.PenQr
        assertEquals(2, qrPayload.qr.version)
        assertEquals(listOf("100.64.1.22:47021"), qrPayload.qr.direct)

        // Scheme smuggling & credential smuggling must be refused fail-closed.
        assertTrue(PairingLinkParser.parse("goat2://pair?url=file:///etc/passwd") is PairingParseResult.Invalid)
        assertTrue(PairingLinkParser.parse("goat2://pair?url=javascript:alert(1)") is PairingParseResult.Invalid)
        assertTrue(PairingLinkParser.parse("https://user:pass@example.com#token=abc") is PairingParseResult.Invalid)
        assertTrue(PairingLinkParser.parse("http://8.8.8.8#token=abc") is PairingParseResult.Invalid)

        val bridge = FakeNativeClientBridge()
        bridge.pairPollResponses.addLast(PenPairingHttpResponse(202, "{}"))
        bridge.pairPollResponses.addLast(
            PenPairingHttpResponse(
                200,
                """{"deviceId":"dev-pixel","environmentId":"env-mbp-hub","label":"MacBook Pro Hub"}""",
            ),
        )
        val secretStore = InMemorySecretStore()
        val client = LiveGoatCoreClient(
            penChannel = PenChannel.RELEASE,
            bridge = bridge,
            secretStore = secretStore,
            ioDispatcher = UnconfinedTestDispatcher(testScheduler),
            clockMs = { nowSec * 1000L },
        )

        val result = client.submitPairingLink(qrLink)
        assertEquals(CoreActionResult.Accepted, result)
        assertTrue(client.pairingState.value is PairingState.Paired)
        assertEquals(1, bridge.openedManagedSockets.size)
        val (envId, opts) = bridge.openedManagedSockets.first()
        assertEquals("env-mbp-hub", envId)
        assertEquals("goat2", opts.service)
        assertEquals("/ws", opts.wsPath)
        assertEquals("", opts.localSignKeyB64)
        assertEquals(listOf("100.64.1.22:47021"), opts.direct)
        assertTrue(secretStore.contains("goat.native.paired-hosts.v1"))
    }

    @Test
    fun path2And3_hotShellThreadsLiveSubscriptionsAndStreamingFeedWorkEndToEnd() =
        runTest(UnconfinedTestDispatcher()) {
            val bridge = FakeNativeClientBridge()
            bridge.shellCards.add(
                NativeShellCardRecord(
                    environmentId = "env-mbp",
                    threadId = "thr-100",
                    title = "Real Hub E2E Thread",
                    subtitle = "Ready for input",
                    projectId = "goat",
                    status = "ready",
                    owned = true,
                    unreadCount = 2,
                    sortTsMs = 1_750_000_000_000L,
                ),
            )
            bridge.rpcResponder = { req ->
                when (req.method) {
                    "list_bots" -> true to """{"bots":[{"id":"bot-1","name":"Architect","status":"online"}]}"""
                    "read_page" -> true to """{"items":[{"id":"m1","role":"user","text":"Hello MacBook Pro"}]}"""
                    else -> true to "{}"
                }
            }

            val client = LiveGoatCoreClient(
                penChannel = PenChannel.RELEASE,
                bridge = bridge,
                ioDispatcher = UnconfinedTestDispatcher(testScheduler),
            )

            // Hot-shell paint succeeds immediately before socket connect.
            assertEquals(1, client.workspace.value.threads.size)
            assertEquals("env-mbp::thr-100", client.workspace.value.threads.first().id)

            // Socket connects -> canonical stream subscriptions & bot roster fire.
            bridge.emitChange(
                NativeClientChange(
                    kind = NativeChangeKind.SOCKET_STATE_CHANGED,
                    environmentId = "env-mbp",
                    socketId = "sock-1",
                    connected = true,
                    attachmentEpoch = 1L,
                    revision = 1L,
                ),
            )
            assertTrue(client.workspace.value.connectionState is CoreConnectionState.Connected)
            val topics = bridge.sentSubscriptions.map { it.topic }.toSet()
            assertTrue("subscribe_cards" in topics)
            assertTrue("subscribe_inbox" in topics)
            assertTrue("subscribe_fleet" in topics)
            assertTrue("subscribe_host_status" in topics)
            assertEquals(1, client.workspace.value.bots.size)

            // Path 3: observeThread -> setActiveSurface + subscribe_thread + read_page + live delta.
            val threadFlow = client.observeThread("env-mbp::thr-100")
            val deltaFlow = client.observeStreamingDelta("env-mbp::thr-100")
            assertTrue(bridge.activeSurfaces.any { it == NativeClientSurface.Thread("env-mbp", "thr-100") })
            assertTrue(bridge.sentSubscriptions.any { it.topic == "subscribe_thread" })
            assertEquals(1, threadFlow.value?.items?.size)

            bridge.emitChange(
                NativeClientChange(
                    kind = NativeChangeKind.VISIBLE_THREAD_DELTA,
                    environmentId = "env-mbp",
                    threadId = "thr-100",
                    itemId = "m2",
                    text = "Streaming ",
                    isFinal = false,
                    revision = 2L,
                ),
            )
            assertEquals("Streaming ", deltaFlow.value)

            bridge.activeMarkdown = "Streaming complete!"
            bridge.emitChange(
                NativeClientChange(
                    kind = NativeChangeKind.VISIBLE_THREAD_DELTA,
                    environmentId = "env-mbp",
                    threadId = "thr-100",
                    itemId = "m2",
                    text = "complete!",
                    isFinal = true,
                    revision = 3L,
                ),
            )
            assertEquals("", deltaFlow.value)
            assertEquals("Streaming complete!", threadFlow.value?.items?.lastOrNull()?.body)
        }

    @Test
    fun path4And5_sendFirstOutboxAndInboxApprovalsUseCanonicalWireTags() =
        runTest(UnconfinedTestDispatcher()) {
            val bridge = FakeNativeClientBridge()
            bridge.rpcResponder = { true to "{}" }
            val client = LiveGoatCoreClient(
                penChannel = PenChannel.RELEASE,
                bridge = bridge,
                ioDispatcher = UnconfinedTestDispatcher(testScheduler),
            )

            // Path 4 offline send queues in Rust outbox instead of failing or dropping.
            val queued = client.sendMessage("env-mbp::thr-100", "Ship native Android")
            assertTrue(queued is CoreActionResult.QueuedOffline)
            assertEquals(1, bridge.outbox.size)

            // Reconnect flushes outbox over canonical `send_input` with idempotent clientRequestId.
            bridge.emitChange(
                NativeClientChange(
                    kind = NativeChangeKind.SOCKET_STATE_CHANGED,
                    environmentId = "env-mbp",
                    socketId = "sock-2",
                    connected = true,
                    attachmentEpoch = 2L,
                    revision = 1L,
                ),
            )
            assertTrue(bridge.sentRpcs.any { it.method == "send_input" && !it.clientRequestId.isNullOrBlank() })
            assertTrue(bridge.outbox.isEmpty())

            // Path 5: approvals, questions, snooze, mark_read use exact goat2-contracts tags.
            assertEquals(CoreActionResult.Accepted, client.respondToInlineApproval("env-mbp::thr-100", "req-9", true))
            assertEquals(CoreActionResult.Accepted, client.answerInlineAsk("env-mbp::thr-100", "ask-2", "Yes"))
            assertEquals(CoreActionResult.Accepted, client.snoozeInboxItem("req-9", "1h"))
            assertEquals(CoreActionResult.Accepted, client.unsnoozeInboxItem("req-9"))
            assertEquals(CoreActionResult.Accepted, client.markInboxItemRead("req-9"))

            val methods = bridge.sentRpcs.map { it.method }.toSet()
            assertTrue("resolve_request" in methods)
            assertTrue("snooze_thread" in methods)
            assertTrue("unsnooze_thread" in methods)
            assertTrue("mark_read" in methods)

            // M4-A dev surfaces must use canonical snake_case tags (NEVER terminal.list/files.list/diff.snapshot/pr.list).
            assertTrue(client.loadDiffSnapshot("env-mbp::thr-100", DiffScope.WORKING_TREE) is CoreValueResult.Success)
            assertTrue(client.loadFilesSnapshot("env-mbp::thr-100", ".") is CoreValueResult.Success)
            assertTrue(client.loadTerminalSnapshot("env-mbp::thr-100") is CoreValueResult.Success)
            assertTrue(client.loadPullRequests(PrFilter()) is CoreValueResult.Success)

            val allMethods = bridge.sentRpcs.map { it.method }.toSet()
            assertTrue("vcs_diff" in allMethods)
            assertTrue("workspace_list_entries" in allMethods)
            assertTrue("terminal_list" in allMethods)
            assertTrue("pull_request_list" in allMethods)
            assertFalse("diff.snapshot" in allMethods)
            assertFalse("files.list" in allMethods)
            assertFalse("terminal.list" in allMethods)
            assertFalse("pr.list" in allMethods)

            // Strict host isolation: explicit offline environment must NOT fall back to env-mbp.
            val crossHost = client.loadDiffSnapshot("env-other::thr-9", DiffScope.WORKING_TREE)
            assertTrue(crossHost is CoreValueResult.Failure)

            // Dual-SQLite quiesce & resume wired cleanly.
            client.didEnterBackground()
            client.didBecomeActive()
            assertEquals(1, bridge.quiesceCount)
            assertEquals(1, bridge.resumeCount)
        }

    @Test
    fun cutoverGateAndCatalogSchemaValidatorFailClosed() = runTest(UnconfinedTestDispatcher()) {
        val cutoverFlow = MutableStateFlow<CutoverMigrationState>(CutoverMigrationState.Running)
        var providerInvocations = 0
        val dispatcher = UnconfinedTestDispatcher(testScheduler)
        val gated = CutoverGatedGoatCoreClient(
            penChannel = PenChannel.RELEASE,
            cutoverState = cutoverFlow,
            underlyingProvider = {
                providerInvocations += 1
                LiveGoatCoreClient(PenChannel.RELEASE, FakeNativeClientBridge(), ioDispatcher = dispatcher)
            },
            scope = backgroundScope,
            ioDispatcher = dispatcher,
        )

        // While cutover is Running, actions fail closed and underlyingProvider is NEVER invoked.
        assertTrue(gated.refreshWorkspace() is CoreActionResult.Unavailable)
        assertEquals(0, providerInvocations)

        // Once cutover settles cleanly, underlying client initializes lazily off-main.
        cutoverFlow.value = CutoverMigrationState.NoLegacyData
        assertEquals(1, providerInvocations)

        // CatalogSchemaValidator accepts real RN schemaVersion=1 and cloud meta v2, rejects corrupt payloads.
        assertTrue(
            CatalogSchemaValidator.validate(
                "goat.connection-catalog.v1",
                """{"schemaVersion":1,"targets":[],"profiles":[]}""",
            ) is CatalogSchemaValidator.ValidationResult.Valid,
        )
        assertTrue(
            CatalogSchemaValidator.validate(
                "goat.connection-catalog.v1",
                """{"schemaVersion":99}""",
            ) is CatalogSchemaValidator.ValidationResult.Invalid,
        )
        assertTrue(
            CatalogSchemaValidator.validate(
                "goat.mobile.cloud.meta.v1",
                """{"v":2,"slot":0,"parts":3}""",
            ) is CatalogSchemaValidator.ValidationResult.Valid,
        )
        assertEquals("env-a::thr-1", HostScopedThreadId.format("env-a", "thr-1"))
    }

    private fun buildPenQrV2Link(
        relay: String,
        directIpv4: ByteArray,
        directPort: Int,
        expiresAtSeconds: Long,
    ): String {
        val out = ByteArrayOutputStream()
        out.write(2) // version 2
        out.write(ByteArray(16) { (it + 1).toByte() }) // nodeId (16 bytes)
        out.write(ByteArray(32) { (it + 17).toByte() }) // non-zero serverNoisePub
        out.write(ByteArray(32) { (it + 49).toByte() }) // invite secret
        out.write(((expiresAtSeconds ushr 24) and 0xFF).toInt())
        out.write(((expiresAtSeconds ushr 16) and 0xFF).toInt())
        out.write(((expiresAtSeconds ushr 8) and 0xFF).toInt())
        out.write((expiresAtSeconds and 0xFF).toInt())
        out.write(1) // 1 relay
        val relayBytes = relay.toByteArray(StandardCharsets.US_ASCII)
        out.write(relayBytes.size)
        out.write(relayBytes)
        out.write(1) // 1 direct address
        out.write(4) // IPv4
        out.write(directIpv4)
        out.write((directPort ushr 8) and 0xFF)
        out.write(directPort and 0xFF)
        val encoded = Base64.getUrlEncoder().withoutPadding().encodeToString(out.toByteArray())
        return "goat2://pair?pen=$encoded"
    }

    private class InMemorySecretStore : SecureSecretStore {
        private val map = LinkedHashMap<String, String>()
        override fun contains(key: String): Boolean = map.containsKey(key)
        override fun getString(key: String): String? = map[key]
        override fun putString(key: String, value: String): Boolean {
            map[key] = value
            return true
        }
    }
}
