package si.goat.mobile.features.cloudprojects.addproject

import si.goat.mobile.core.GoatCoreClient
import si.goat.mobile.navigation.GoatDestinationRegistry
import si.goat.mobile.navigation.GoatRoute
import si.goat.mobile.navigation.GoatRouteName

/**
 * Registers all five RN Add Project routes on [GoatDestinationRegistry] (row U7-25):
 * - `AddProject` -> [AddProjectSourceScreen] (`apps/mobile/src/Stack.tsx:840-848`)
 * - `AddProjectRepository` -> [AddProjectRepositoryScreen] (`apps/mobile/src/Stack.tsx:849-853`)
 * - `AddProjectDestination` -> [AddProjectDestinationScreen] (`apps/mobile/src/Stack.tsx:854-858`)
 * - `AddProjectLocal` -> [AddProjectLocalFolderScreen] (`apps/mobile/src/Stack.tsx:859-863`)
 * - `AddProjectNew` -> [AddProjectNewScreen] (`apps/mobile/src/Stack.tsx:864-868`)
 *
 * The integration lead mounts this with one line in `ui/workspace/WorkspaceDestinations.kt`:
 * `registerAddProjectDestinations(coreClient)`
 */
internal fun GoatDestinationRegistry.registerAddProjectDestinations(coreClient: GoatCoreClient) {
    register(GoatRouteName.AddProject) {
        AddProjectSourceScreen(coreClient = coreClient)
    }
    register(GoatRouteName.AddProjectRepository) { route ->
        AddProjectRepositoryScreen(
            coreClient = coreClient,
            params = (route as GoatRoute.AddProjectRepository).params,
        )
    }
    register(GoatRouteName.AddProjectDestination) { route ->
        AddProjectDestinationScreen(
            coreClient = coreClient,
            params = (route as GoatRoute.AddProjectDestination).params,
        )
    }
    register(GoatRouteName.AddProjectLocal) { route ->
        AddProjectLocalFolderScreen(
            coreClient = coreClient,
            params = (route as GoatRoute.AddProjectLocal).params,
        )
    }
    register(GoatRouteName.AddProjectNew) { route ->
        AddProjectNewScreen(
            coreClient = coreClient,
            params = (route as GoatRoute.AddProjectNew).params,
        )
    }
}
