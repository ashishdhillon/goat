package si.goat.mobile.features.reviewdecisions

import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.remember
import androidx.lifecycle.ViewModel
import androidx.lifecycle.ViewModelProvider
import androidx.lifecycle.viewmodel.compose.LocalViewModelStoreOwner
import androidx.lifecycle.viewmodel.compose.viewModel
import si.goat.mobile.core.GoatCoreClient
import si.goat.mobile.navigation.GoatDestinationRegistry
import si.goat.mobile.navigation.GoatRoute
import si.goat.mobile.navigation.GoatRouteName
import si.goat.mobile.navigation.LocalGoatNavigator

/**
 * Registers Wave 12G review and decision destinations on [GoatDestinationRegistry].
 *
 * - `SettingsDecisionInbox` -> [DecisionHistoryScreen]
 *   (RN: apps/mobile/src/features/settings/goat-settings-screens.ts:93,
 *   apps/mobile/src/features/settings/SettingsDecisionInboxRouteScreen.tsx:61-117).
 * - `Decisions` (apps/mobile/src/Stack.tsx:708) stays unregistered until step 2 adds its screen.
 */
internal fun GoatDestinationRegistry.registerReviewDecisionsDestinations(coreClient: GoatCoreClient) {
    register(GoatRouteName.SettingsDecisionInbox) {
        val navigator = LocalGoatNavigator.current
        val repository = remember(coreClient) { CoreReviewDecisionsRepository(coreClient) }
        val owner = LocalViewModelStoreOwner.current
        val viewModel: ReviewAndDecisionsViewModel = if (owner != null) {
            val factory = remember(repository) {
                object : ViewModelProvider.Factory {
                    @Suppress("UNCHECKED_CAST")
                    override fun <T : ViewModel> create(modelClass: Class<T>): T =
                        ReviewAndDecisionsViewModel(repository) as T
                }
            }
            viewModel(
                viewModelStoreOwner = owner,
                key = "wave12g_decision_history_${System.identityHashCode(coreClient)}",
                factory = factory,
            )
        } else {
            remember(repository) { ReviewAndDecisionsViewModel(repository) }
        }
        LaunchedEffect(viewModel, repository) {
            repository.loadEnvironments().onSuccess { environments ->
                viewModel.setHistoryEnvironments(environments)
            }
        }
        val pairRoute = GoatRoute.settingsPageRoute(GoatRouteName.SettingsEnvironmentNew)
        DecisionHistoryScreen(
            viewModel = viewModel,
            onBack = { navigator.goBack() },
            onPairMachine = {
                if (pairRoute != null && navigator.canOpen(GoatRouteName.SettingsEnvironmentNew)) {
                    navigator.navigate(pairRoute)
                }
            },
        )
    }
}
