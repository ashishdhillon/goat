package si.goat.mobile.core

import java.util.concurrent.atomic.AtomicInteger

/**
 * Preview/Demo implementation of [Wave12GAddProjectCoreCalls].
 * Uses deterministic in-memory sample environments and folders. Never used in live production builds.
 */
internal class PreviewWave12GAddProject : Wave12GAddProjectCoreCalls {
    private val sequence = AtomicInteger(1)

    private val environments = listOf(
        AddProjectEnvironmentOption(
            environmentId = "env-mbp",
            label = "MacBook Pro",
            platform = "MacIntel",
            machineKind = "laptop",
            baseDirectory = "/src",
            newProjectsRoot = "/src",
            connectionPhase = NewTaskConnectionPhase.CONNECTED,
            supportsCloneTracking = true,
            ghqCloneLayout = false,
        ),
        AddProjectEnvironmentOption(
            environmentId = "env-mini",
            label = "Mac mini",
            platform = "MacIntel",
            machineKind = "desktop",
            baseDirectory = "/src",
            newProjectsRoot = "/src",
            connectionPhase = NewTaskConnectionPhase.CONNECTED,
            supportsCloneTracking = false,
            ghqCloneLayout = false,
        ),
    )

    private val directories = LinkedHashMap<String, MutableList<AddProjectBrowseEntry>>().apply {
        put(
            "/src",
            mutableListOf(
                AddProjectBrowseEntry(name = "goat", fullPath = "/src/goat"),
                AddProjectBrowseEntry(name = "docs", fullPath = "/src/docs"),
            ),
        )
        put("/src/goat", mutableListOf())
        put("/src/docs", mutableListOf())
    }

    override suspend fun loadAddProjectEnvironments(): CoreValueResult<List<AddProjectEnvironmentOption>> =
        CoreValueResult.Success(environments)

    override suspend fun loadAddProjectRemoteSources(
        environmentId: String,
    ): CoreValueResult<List<AddProjectRemoteSourceStatus>> {
        if (environments.none { it.environmentId == environmentId }) {
            return CoreValueResult.Failure("Environment unavailable.")
        }
        return CoreValueResult.Success(
            listOf(
                AddProjectRemoteSourceStatus(
                    source = "url",
                    label = "Git URL",
                    ready = true,
                    hint = "https://example.com/org/repo.git",
                ),
                AddProjectRemoteSourceStatus(
                    source = "github",
                    label = "GitHub",
                    ready = true,
                    hint = "owner/repo",
                    owner = "goat-si",
                    canPublishPrivate = true,
                ),
            ),
        )
    }

    override suspend fun lookupAddProjectRepository(
        environmentId: String,
        provider: String,
        repository: String,
    ): CoreValueResult<AddProjectRepositoryInfo> {
        val trimmed = repository.trim().trim('/')
        if (trimmed.isEmpty()) return CoreValueResult.Failure("Enter a repository name.")
        val normalized = if ('/' in trimmed) trimmed else "goat-si/$trimmed"
        val dirName = normalized.substringAfterLast('/')
        val host = if (provider.equals("gitlab", ignoreCase = true)) "gitlab.com" else "github.com"
        return CoreValueResult.Success(
            AddProjectRepositoryInfo(
                nameWithOwner = normalized,
                defaultCloneUrl = "https://$host/$normalized.git",
                directoryName = dirName,
            ),
        )
    }

    override suspend fun browseAddProjectFolder(
        environmentId: String,
        partialPath: String,
    ): CoreValueResult<AddProjectBrowseListing> {
        val normalized = partialPath.trim().trimEnd('/').ifEmpty { "/" }
        val entries = directories[normalized]
            ?: return CoreValueResult.Failure("Folder not found: $normalized")
        val parent = normalized.substringBeforeLast('/', missingDelimiterValue = "").ifEmpty {
            if (normalized == "/") null else "/"
        }
        return CoreValueResult.Success(
            AddProjectBrowseListing(
                directoryPath = normalized,
                parentPath = parent,
                entries = entries.toList(),
            ),
        )
    }

    override suspend fun createAddProjectFolder(
        environmentId: String,
        parentPath: String,
        name: String,
    ): CoreValueResult<AddProjectBrowseEntry> {
        val trimmed = name.trim()
        if (trimmed.isEmpty() || '/' in trimmed) {
            return CoreValueResult.Failure("Enter a valid folder name.")
        }
        val parent = parentPath.trim().trimEnd('/').ifEmpty { "/" }
        val fullPath = if (parent == "/") "/$trimmed" else "$parent/$trimmed"
        val entry = AddProjectBrowseEntry(name = trimmed, fullPath = fullPath)
        val siblings = directories.getOrPut(parent) { mutableListOf() }
        if (siblings.none { it.name == trimmed }) {
            siblings += entry
        }
        directories.putIfAbsent(fullPath, mutableListOf())
        return CoreValueResult.Success(entry)
    }

    override suspend fun addLocalProject(
        environmentId: String,
        workspaceRoot: String,
    ): CoreValueResult<AddProjectCreated> {
        val normalized = workspaceRoot.trim().trimEnd('/')
        if (normalized.isEmpty()) return CoreValueResult.Failure("Enter a folder path.")
        val title = normalized.substringAfterLast('/').ifEmpty { normalized }
        return CoreValueResult.Success(
            AddProjectCreated(
                environmentId = environmentId,
                projectId = "proj-local-${sequence.getAndIncrement()}",
                title = title,
                workspaceRoot = normalized,
            ),
        )
    }

    override suspend fun createNewProject(
        request: CreateNewProjectRequest,
    ): CoreValueResult<AddProjectCreated> {
        val trimmed = request.name.trim()
        if (trimmed.isEmpty()) return CoreValueResult.Failure("Enter a project name.")
        val env = environments.firstOrNull { it.environmentId == request.environmentId }
            ?: return CoreValueResult.Failure("Environment unavailable.")
        val root = (env.newProjectsRoot ?: "/src").trimEnd('/')
        val fullPath = "$root/$trimmed"
        createAddProjectFolder(request.environmentId, root, trimmed)
        return CoreValueResult.Success(
            AddProjectCreated(
                environmentId = request.environmentId,
                projectId = "proj-new-${sequence.getAndIncrement()}",
                title = trimmed,
                workspaceRoot = fullPath,
            ),
        )
    }

    override suspend fun cloneProjectRepository(
        request: CloneProjectRequest,
    ): CoreValueResult<AddProjectCreated> {
        val destination = request.destinationPath.trim().trimEnd('/')
        if (destination.isEmpty() || request.remoteUrl.isBlank()) {
            return CoreValueResult.Failure("Enter a repository URL and destination path.")
        }
        val title = request.title?.trim()?.takeIf { it.isNotEmpty() }
            ?: destination.substringAfterLast('/').ifEmpty { destination }
        return CoreValueResult.Success(
            AddProjectCreated(
                environmentId = request.environmentId,
                projectId = "proj-clone-${sequence.getAndIncrement()}",
                title = title,
                workspaceRoot = destination,
                cloning = request.tracked,
            ),
        )
    }
}
