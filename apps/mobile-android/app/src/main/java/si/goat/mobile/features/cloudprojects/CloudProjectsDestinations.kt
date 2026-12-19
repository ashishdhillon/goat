package si.goat.mobile.features.cloudprojects

import androidx.compose.runtime.remember
import androidx.lifecycle.ViewModel
import androidx.lifecycle.ViewModelProvider
import androidx.lifecycle.viewmodel.compose.LocalViewModelStoreOwner
import androidx.lifecycle.viewmodel.compose.viewModel
import si.goat.mobile.core.GoatCoreClient
import si.goat.mobile.navigation.GoatDestinationRegistry
import si.goat.mobile.navigation.GoatRouteName

/**
 * Registers Wave 12G cloud and project-management destinations on [GoatDestinationRegistry].
 *
 * - `SettingsProjectOverview` -> [ProjectsManagerScreen]
 *   (RN: apps/mobile/src/Stack.tsx:405,
 *   apps/mobile/src/features/settings/SettingsProjectOverviewRouteScreen.tsx:54-136).
 * - `AddProject*` routes (apps/mobile/src/Stack.tsx:840-866) stay unregistered until step 2
 *   adds their screens.
 */
internal fun GoatDestinationRegistry.registerCloudProjectsDestinations(
    coreClient: GoatCoreClient,
    draftCleaner: RemovedProjectDraftCleaner = RemovedProjectDraftCleaner.NoOp,
) {
    register(GoatRouteName.SettingsProjectOverview) {
        val repository = remember(coreClient) { CoreCloudProjectsRepository(coreClient) }
        val owner = LocalViewModelStoreOwner.current
        val viewModel: CloudAndProjectsViewModel = if (owner != null) {
            val factory = remember(repository, draftCleaner) {
                object : ViewModelProvider.Factory {
                    @Suppress("UNCHECKED_CAST")
                    override fun <T : ViewModel> create(modelClass: Class<T>): T =
                        CloudAndProjectsViewModel(repository, draftCleaner = draftCleaner) as T
                }
            }
            viewModel(
                viewModelStoreOwner = owner,
                key = "wave12g_projects_manager_${System.identityHashCode(coreClient)}",
                factory = factory,
            )
        } else {
            remember(repository, draftCleaner) { CloudAndProjectsViewModel(repository, draftCleaner = draftCleaner) }
        }
        ProjectsManagerScreen(viewModel = viewModel)
    }
}
