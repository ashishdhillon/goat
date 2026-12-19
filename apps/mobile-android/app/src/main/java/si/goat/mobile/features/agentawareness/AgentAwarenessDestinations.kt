package si.goat.mobile.features.agentawareness

import si.goat.mobile.core.GoatCoreClient
import si.goat.mobile.navigation.GoatDestinationRegistry

/**
 * Registers Wave 12G agent-awareness destinations on [GoatDestinationRegistry].
 *
 * `ThreadAgents` (apps/mobile/src/Stack.tsx:1003) and `ThreadBackgroundWork`
 * (apps/mobile/src/Stack.tsx:994) do not have native sheet screens yet; step 2 registers them
 * here once implemented so `navigator.canOpen` stays false until then.
 */
internal fun GoatDestinationRegistry.registerAgentAwarenessDestinations(
    @Suppress("UNUSED_PARAMETER") coreClient: GoatCoreClient,
) {
    // ThreadAgents and ThreadBackgroundWork are registered in step 2 once their sheets exist.
}
