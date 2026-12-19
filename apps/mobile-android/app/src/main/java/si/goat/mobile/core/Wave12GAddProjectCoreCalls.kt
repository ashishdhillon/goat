package si.goat.mobile.core

/**
 * Paired environment metadata needed by the Add Project flow.
 * RN truth: apps/mobile/src/features/projects/AddProjectScreen.tsx:129-166,
 * apps/mobile/src/features/projects/use-create-project.ts:39-52.
 */
data class AddProjectEnvironmentOption(
    val environmentId: String,
    val label: String,
    val platform: String,
    val machineKind: String = "desktop",
    val baseDirectory: String? = null,
    val newProjectsRoot: String? = null,
    val connectionPhase: NewTaskConnectionPhase = NewTaskConnectionPhase.CONNECTED,
    val connectionError: String? = null,
    val supportsCloneTracking: Boolean = false,
    val ghqCloneLayout: Boolean = false,
    val canCreateProject: Boolean = true,
    val canCloneProject: Boolean = true,
    val canReadFiles: Boolean = true,
    val canWriteFiles: Boolean = true,
)

/**
 * Remote repository source readiness for an environment (Git URL, GitHub, GitLab, etc.).
 * RN truth: apps/mobile/src/features/projects/AddProjectScreen.tsx:289-297,395-418,701-712.
 */
data class AddProjectRemoteSourceStatus(
    val source: String,
    val label: String,
    val ready: Boolean,
    val hint: String? = null,
    val owner: String? = null,
    val canPublishPrivate: Boolean = false,
)

/**
 * Resolved remote repository lookup result.
 * RN truth: apps/mobile/src/features/projects/AddProjectScreen.tsx:484-511.
 */
data class AddProjectRepositoryInfo(
    val nameWithOwner: String,
    val defaultCloneUrl: String,
    val directoryName: String,
)

/**
 * One directory entry returned by host folder browsing or folder creation.
 * RN truth: apps/mobile/src/features/projects/AddProjectScreen.tsx:572-588,
 * apps/mobile/src/features/projects/use-browse-new-folder.tsx:57-66.
 */
data class AddProjectBrowseEntry(
    val name: String,
    val fullPath: String,
)

/**
 * Directory listing returned by `filesystemEnvironment.browse`.
 * RN truth: apps/mobile/src/features/projects/AddProjectScreen.tsx:558-598.
 */
data class AddProjectBrowseListing(
    val directoryPath: String,
    val parentPath: String?,
    val entries: List<AddProjectBrowseEntry>,
)

/**
 * Request to create a new project directory + Git repository and optionally publish it privately.
 * RN truth: apps/mobile/src/features/projects/AddProjectScreen.tsx:762-801.
 */
data class CreateNewProjectRequest(
    val environmentId: String,
    val name: String,
    val publishProvider: String? = null,
    val publishRepository: String? = null,
)

/**
 * Request to clone a remote repository into a host destination folder.
 * RN truth: apps/mobile/src/features/projects/AddProjectScreen.tsx:1100-1163.
 */
data class CloneProjectRequest(
    val environmentId: String,
    val remoteUrl: String,
    val destinationPath: String,
    val title: String? = null,
    val tracked: Boolean = false,
)

/**
 * Project created or cloned on a paired environment.
 * RN truth: apps/mobile/src/features/projects/AddProjectScreen.tsx:778-826,1115-1162,
 * apps/mobile/src/features/projects/use-create-project.ts:222-252.
 */
data class AddProjectCreated(
    val environmentId: String,
    val projectId: String,
    val title: String,
    val workspaceRoot: String,
    val commitError: String? = null,
    val cloning: Boolean = false,
)

/**
 * Wave 12G Add Project host calls (`AddProject`, `AddProjectRepository`, `AddProjectDestination`,
 * `AddProjectLocal`, `AddProjectNew`). Defaults fail closed as not attached until the live client
 * (`M3-INT`) overrides them.
 */
interface Wave12GAddProjectCoreCalls {
    /** RN: apps/mobile/src/features/projects/AddProjectScreen.tsx:129-166. */
    suspend fun loadAddProjectEnvironments(): CoreValueResult<List<AddProjectEnvironmentOption>> =
        addProjectNotAttached()

    /** RN: apps/mobile/src/features/projects/AddProjectScreen.tsx:289-297,701-712. */
    suspend fun loadAddProjectRemoteSources(
        environmentId: String,
    ): CoreValueResult<List<AddProjectRemoteSourceStatus>> = addProjectNotAttached()

    /** RN: apps/mobile/src/features/projects/AddProjectScreen.tsx:484-511. */
    suspend fun lookupAddProjectRepository(
        environmentId: String,
        provider: String,
        repository: String,
    ): CoreValueResult<AddProjectRepositoryInfo> = addProjectNotAttached()

    /** RN: apps/mobile/src/features/projects/AddProjectScreen.tsx:572-588 (`filesystemEnvironment.browse`). */
    suspend fun browseAddProjectFolder(
        environmentId: String,
        partialPath: String,
    ): CoreValueResult<AddProjectBrowseListing> = addProjectNotAttached()

    /** RN: apps/mobile/src/features/projects/use-browse-new-folder.tsx:58 (`create_directory`). */
    suspend fun createAddProjectFolder(
        environmentId: String,
        parentPath: String,
        name: String,
    ): CoreValueResult<AddProjectBrowseEntry> = addProjectNotAttached()

    /** RN: apps/mobile/src/features/projects/use-create-project.ts:222-230 (`projectEnvironment.create`). */
    suspend fun addLocalProject(
        environmentId: String,
        workspaceRoot: String,
    ): CoreValueResult<AddProjectCreated> = addProjectNotAttached()

    /** RN: apps/mobile/src/features/projects/AddProjectScreen.tsx:768-801 (`projectEnvironment.createNew`). */
    suspend fun createNewProject(
        request: CreateNewProjectRequest,
    ): CoreValueResult<AddProjectCreated> = addProjectNotAttached()

    /** RN: apps/mobile/src/features/projects/AddProjectScreen.tsx:1100-1163 (`startProjectClone` / `cloneRepository`). */
    suspend fun cloneProjectRepository(
        request: CloneProjectRequest,
    ): CoreValueResult<AddProjectCreated> = addProjectNotAttached()
}

private fun addProjectNotAttached(): CoreValueResult<Nothing> =
    CoreValueResult.Failure(UnboundGoatCoreClient.DEFAULT_UNBOUND_REASON, isUnavailable = true)
