# VectA release runner inventory

## Snapshot and scope

This inventory uses VectA main commit 34b7df32d296a207757b394648fa7e266336888e. The commit is the current VectA main head and includes vecta#9265. Its scripts/release/run-release.sh has 10,703 lines. Issue #3912 records 10,196 lines, so that count is stale for this snapshot.

The Contents API lists 68 files under `scripts/release/`, including four files in `mac-autopilot/`. All 68 fetched blobs matched their API SHA. The snapshot has 29 implementation files with 16,478 lines and 39 test files with 21,863 lines. The function tables cover 496 named functions and methods across the implementation files. They include named shell functions, JavaScript declarations, named arrow bindings, and named class or object methods. Test fixture helpers are excluded because they are not runner code.

Run `awk -F'|' '$2 ~ /:[0-9]+/ { n++ } END { print n }' docs/release-runner-inventory.md` to count the function and method rows.

At commit `34b7df32`, `run-release.sh` sources four scripts: `fruit-chain-restore.sh`, `release-candidate.sh`, `mypc-deploy-lock.sh`, and `release-reconcile.sh`. It calls `release-drift-carried.sh`, `release-drift-capture.sh`, `fruit-chain-unaccepted-drift.sh`, `fruit-runtime-coverage.sh`, and `retain-release-image-tags.sh`. It also calls `release-hotfix-snapshot.sh`, `timestamp-log-lines.sh`, `post-deploy-migrations.mjs`, `changed-images.mjs`, `verify-open-webui-wrapper.sh`, `open-webui-compose-limits.sh`, and `prod-e2e.mjs`. It reads `fruit-migrate.mjs` from the candidate SHA. S8 has file-level ownership rows for the five called command scripts without named functions. `release-fleet-actual.sh` remains an adjacent tool.

The current Zenoforge base is 521de4b3. Its engine/release/ directory has eight implementation files, seven test files, and 675 implementation lines. This is newer than the 281-line state recorded in #3912. The final table field names an equivalent implementation in engine/release/ where one exists; “partial” identifies a shared substep without claiming full equivalence, and “—” means no corresponding implementation is present.

All source paths in the function tables are relative to scripts/release/. Each source line points to the function or method declaration.

## Classification and configuration keys

| Code | Meaning |
| --- | --- |
| EG | Engine-generic behavior moves into engine/release/. |
| VF | VectA deployment fact moves into the named key in .zenoforge/release.json. |
| PH | VectA product behavior stays in VectA and runs through a named runner hook. |

In row classes, F(host) means .release.deployHost, F(images) means .release.images.*, F(images.contract) means .release.images.contract, F(compose) means .release.compose.*, F(health) means .release.health.*, F(e2e) means .release.e2e.* and .release.productionUrl, F(e2e.browser) means .release.e2e.browser, F(fleet) means .release.fleet.*, F(migration) means existing .migration.* keys and proposed .release.migrations.* keys, F(migration.path) means .migration.path, F(migration.schema) means .migration.schema, F(rollback) means .release.rollback.*, F(runtime) means .release.runtime.*, and F(repository) means .release.repository. EG+F means generic mechanism with config facts; PH+F means product hook with config facts.

Existing config keys at 34b7df32 are .release.runner, .release.deployHost, .release.imageRegistry, .release.infraWorkflowRepository, .release.infraBuildWorkflow, .release.infraWorkflowRunUrl, and .release.productionUrl. The same file has .migration.gate, .migration.path, .migration.schema, .migration.orderMessages, .migration.roleCheck, and .migration.renumber.

Use these proposed keys for facts that the runner currently embeds in shell logic. The current `engine/release/runner.sh:18` implementation reads non-empty strings, so object and array values need typed config loading before a slice uses them.

| Fact group | Key |
| --- | --- |
| Vecta repository and issue tracker | .release.repository |
| Compose files, projects, services, and overlays | .release.compose.files, .release.compose.projects, .release.compose.services, .release.compose.overlays |
| Image contract, service image names, and tag retention | .release.images.contract, .release.images.services, .release.images.retention |
| Runtime container filters and host paths | .release.runtime.containerFilters, .release.runtime.paths |
| Service health probes and deadlines | .release.health.checks, .release.health.timeouts |
| Migration phase markers and backup rules | .release.migrations.phases, .release.migrations.backups; keep existing .migration.* keys |
| Rollback scripts, known paths, labels, and main ref | .release.rollback.* |
| Fleet targets and roll request endpoint | .release.fleet.targets, .release.fleet.rollEndpoint |
| Acceptance features, demo cases, and thresholds | .release.acceptance.features, .release.acceptance.demoCases, .release.acceptance.thresholds |
| Browser checks and credentials profile | .release.e2e.checks, .release.e2e.credentialsProfile; keep .release.productionUrl |
| Product hook paths and arguments | .release.hooks.* |

## S1: Config, transport, and shared runner primitives

| Source and line | Function | Purpose | Class | Existing engine/release implementation |
| --- | --- | --- | --- | --- |
|`mypc-deploy-lock.sh:8`|`mypc_deploy_lock_source`|Builds the remote shell program that implements the deployment lock.|EG+F(host,compose)|—|
|`mypc-deploy-lock.sh:23`|`mypc_deploy_lock_session_helper`|Builds helper functions for acquiring and releasing one deployment-lock session.|EG+F(host,compose)|—|
|`mypc-deploy-lock.sh:35`|`mypc_deploy_lock_session_release_helper`|Builds the remote command that releases one deployment-lock session.|EG+F(host,compose)|—|
|`mypc-deploy-lock.sh:88`|`mypc_deploy_lock_close_session`|Closes the local file descriptor used for the deployment-lock session.|EG+F(host,compose)|—|
|`mypc-deploy-lock.sh:100`|`mypc_deploy_lock_report_holder_expiry`|Reports whether the current lock holder has expired.|EG+F(host,compose)|—|
|`mypc-deploy-lock.sh:126`|`mypc_deploy_lock_read_status`|Reads the remote deployment-lock owner and expiry state.|EG+F(host,compose)|—|
|`mypc-deploy-lock.sh:153`|`mypc_deploy_lock_check`|Checks whether another release owns the deployment lock.|EG+F(host,compose)|—|
|`mypc-deploy-lock.sh:180`|`mypc_deploy_lock_remote_check_env`|Checks that the remote host has the commands and environment needed for locking.|EG+F(host,compose)|—|
|`mypc-deploy-lock.sh:188`|`mypc_deploy_lock_acquire`|Acquires the deployment lock and records the current run as its holder.|EG+F(host,compose)|—|
|`mypc-deploy-lock.sh:317`|`mypc_deploy_lock_release`|Releases the deployment lock when the current run owns it.|EG+F(host,compose)|—|
|`mypc-deploy-lock.sh:387`|`mypc_deploy_lock_end_holder`|Removes holder metadata after a lock session ends.|EG+F(host,compose)|—|
|`mypc-deploy-lock.sh:405`|`mypc_deploy_lock_forget`|Removes the local record of a released deployment lock.|EG+F(host,compose)|—|
|`run-release.sh:505`|`remote`|Runs one SSH command on the configured deployment host.|EG+F(host)|`delivery.sh:4`|
|`run-release.sh:570`|`remote_up`|Retries one SSH transport loss and checks the teammate gate before each attempt.|EG+F(host)|`delivery.sh:6`|
|`run-release.sh:1200`|`release_config_value`|Reads one required non-empty string key from release.json.|EG|`runner.sh:18`|
|`run-release.sh:2130`|`release_acquire_mypc_lock`|Acquires the configured deployment-host lock for this release.|EG+F(host)|—|
|`run-release.sh:2137`|`release_owned_mypc_lock`|Checks whether this release run owns the deployment-host lock.|EG+F(host)|—|
|`run-release.sh:2142`|`release_early_exit_trap`|Finalizes release state and releases locks after an early shell exit.|EG|—|
|`run-release.sh:2154`|`release_phase_start`|Starts a named release phase and records its start time.|EG|—|
|`run-release.sh:2178`|`release_phase_finish`|Records the result and duration of the active release phase.|EG|—|
|`run-release.sh:2187`|`release_phase_run`|Runs one named release phase and records its result.|EG|—|
|`run-release.sh:2301`|`fruit_deferred_coverage_guard`|Blocks release when deferred Fruit coverage is incomplete.|PH+F(migration)|—|
|`run-release.sh:3653`|`release_execution_lock`|Releases the process lock held by the release runner.|EG+F(host)|—|
|`run-release.sh:3659`|`cleanup_release_logs`|Retains useful logs and removes temporary release logs.|EG|—|
|`run-release.sh:3707`|`release_exit_trap`|Finalizes release state and locks after any shell exit.|EG|—|
|`run-release.sh:4135`|`release_queue_event`|Adds a release event to the pending event queue.|EG|—|
|`run-release.sh:5293`|`gh_read_retry`|Retries a read-only GitHub request after a transient failure.|EG|—|
|`run-release.sh:6855`|`inspect_line`|Parses one Docker inspection row into service state fields.|EG|—|
|`run-release.sh:6882`|`verify_open_webui_wrapper`|Checks the Open WebUI wrapper before it is used by the release.|PH|—|
|`run-release.sh:7268`|`prepare_fruit_v4`|Prepares Fruit V4 roles and configuration before deployment.|PH+F(migration)|—|
|`run-release.sh:7503`|`release_recreates_fruit_path`|Checks whether this release recreates the Fruit service path.|PH+F(migration)|—|
|`run-release.sh:7981`|`start_matching_fruit_processes`|Starts the Fruit processes that must run during the release.|PH+F(migration)|—|
|`run-release.sh:8009`|`stop_fruit_revalidating_processes`|Stops Fruit processes that must not overlap schema revalidation.|PH+F(migration)|—|

## S2: Admission and preflight

| Source and line | Function | Purpose | Class | Existing engine/release implementation |
| --- | --- | --- | --- | --- |
|`release-candidate.sh:4`|`release_candidate_invalidate`|Marks the retained candidate unusable after a release state change.|EG|—|
|`release-candidate.sh:15`|`release_candidate_bind`|Acquires the candidate lock and records the selected candidate SHA.|EG|—|
|`release-candidate.sh:29`|`release_candidate_requested_is_live`|Checks whether the requested candidate image is already running on a changed service.|EG+F(images,fleet)|—|
|`release-candidate.sh:60`|`release_candidate_images_present`|Checks that all candidate images needed for deployment are available.|EG|—|
|`release-candidate.sh:76`|`deploy_block_clear_command`|Builds the command that clears a deployment block after state is verified.|EG|—|
|`release-candidate.sh:80`|`release_candidate_bind_unlocked`|Binds the selected candidate after the caller has acquired the candidate lock.|EG|—|
|`release-candidate.sh:218`|`release_probe_carried_reject`|Rejects a candidate when carried deployment drift is not accepted.|EG|—|
|`release-candidate.sh:226`|`release_candidate_rejected_alert`|Reports candidate rejection and its cause.|EG|—|
|`release-candidate.sh:243`|`release_probe_dispatch`|Runs the configured candidate probe and records its result.|EG|—|
|`release-candidate.sh:286`|`release_candidate_selected`|Selects a candidate SHA from the release request and current repository state.|EG|—|
|`run-release.sh:245`|`release_fail_cause_set`|Stores the first failure cause selected for the release.|EG|—|
|`run-release.sh:261`|`release_fail_cause_missing_compose`|Checks whether a missing Compose file caused the deployment failure.|EG+F(compose)|—|
|`run-release.sh:266`|`release_deploy_fail_cause_set`|Classifies and records the cause reported by a deployment child process.|EG|—|
|`run-release.sh:287`|`release_fail_cause`|Reads the failure cause recorded for the release.|EG|—|
|`run-release.sh:1269`|`release_dependency_wait_preflight`|Waits for required issues and pull requests to land before release.|EG|—|
|`run-release.sh:1406`|`release_gateway_uploads_seed_remote`|Uploads seed images to the selected runtime hosts.|PH+F(host,fleet)|—|
|`run-release.sh:1512`|`release_drift_carried_live_preflight`|Checks carried drift against live services using the registry and remote probe.|EG|—|
|`run-release.sh:1528`|`release_drift_carried_live_preflight_from_host`|Runs the carried-drift preflight from the configured deployment host.|EG+F(host)|—|
|`run-release.sh:1681`|`write_deploy_block_record`|Writes the state record that blocks a release SHA.|EG+F(host)|—|
|`run-release.sh:1864`|`recheck_infrastructure_deploy_block`|Rechecks whether an infrastructure deployment block still applies.|EG+F(host)|—|
|`run-release.sh:2055`|`clear_deploy_block`|Clears a deployment block after the target state is verified.|EG+F(host)|—|
|`run-release.sh:2339`|`refuse_blocked_deploy`|Stops deployment when the selected SHA has an active block.|EG+F(host)|—|
|`run-release.sh:3075`|`run_gateway_operation_remote`|Runs one Gateway operation on the selected remote host and records its result.|PH+F(host,fleet)|—|
|`run-release.sh:3125`|`resolve_gateway_image_pin_target`|Resolves the candidate image reference used to pin the Gateway deployment.|PH+F(images,fleet)|—|
|`run-release.sh:3148`|`gateway_image_pin_compose_up`|Recreates the Gateway project with the selected image pin override.|PH+F(images,compose,fleet)|—|
|`run-release.sh:3194`|`sync_gateway_default_image_pin`|Updates the Gateway default image pin after the release image is selected.|PH+F(images,fleet)|—|
|`run-release.sh:5576`|`release_blocked_alert`|Reports a blocked deployment with its release state and cause.|EG+F(host)|—|
|`run-release.sh:5782`|`release_preflight_run`|Runs one named preflight check and records its result and duration.|EG|—|
|`run-release.sh:5803`|`release_preflight_fruit_refresh_settings`|Checks workbench refresh settings before Fruit deployment.|PH+F(migration)|—|
|`run-release.sh:5820`|`release_preflight_leftovers`|Checks that the checkout contains no unsupported release scripts.|EG|—|
|`run-release.sh:5849`|`release_preflight_probe`|Runs a remote preflight command and captures its output.|EG|—|
|`run-release.sh:5858`|`release_preflight_script`|Builds the shell script used by a remote preflight probe.|EG|—|
|`run-release.sh:5867`|`release_preflight_nexus_alpine`|Checks Alpine package-source availability from the deployment host.|EG|—|
|`run-release.sh:5889`|`release_preflight_nexus_npm`|Checks npm package-source availability from the deployment host.|EG|—|
|`run-release.sh:5906`|`release_preflight_bind_mounts`|Checks running containers for expected bind mounts.|EG|—|
|`run-release.sh:5929`|`release_preflight_image_dependencies`|Checks that required workspace packages are available to candidate images.|EG+F(images)|—|
|`run-release.sh:6028`|`resolvePackageManifest`|Finds a dependency package.json from the importing workspace package.|EG+F(images)|—|
|`run-release.sh:6039`|`isMissingRootEntry`|Distinguishes a missing package root entry from other package-resolution failures.|EG+F(images)|—|
|`run-release.sh:6112`|`release_collect_all_preflight`|Runs and collects the complete release preflight set.|EG|—|
|`run-release.sh:6147`|`release_deploy_preflight`|Applies release admission rules and runs the deployment preflight set.|EG|—|
|`run-release.sh:7518`|`fruit_up_before_gateway`|Starts Fruit services before bringing the Gateway back online.|PH+F(fleet,migration)|—|
|`run-release.sh:8508`|`release_drift_preflight`|Captures and filters live deployment drift before deploy or rollback.|EG|partial: `drift-filter.sh:1` filters drift rows; the runner owns capture and policy.|

## S3: Candidate, image, and drift planning

| Source and line | Function | Purpose | Class | Existing engine/release implementation |
| --- | --- | --- | --- | --- |
|`changed-images.mjs:33`|`pathMatchesPrefix`|Checks whether a changed path falls under an image-contract source prefix.|EG+F(images.contract)|—|
|`changed-images.mjs:38`|`constructor`|Builds an error that identifies a package missing from the image contract.|EG+F(images.contract)|—|
|`changed-images.mjs:52`|`buildPackageToImages`|Maps each package to the images that include it.|EG+F(images.contract)|—|
|`changed-images.mjs:54`|`add`|Adds one package-to-image mapping to the contract result.|EG+F(images.contract)|—|
|`changed-images.mjs:75`|`isNotDeployed`|Checks whether the contract explicitly excludes a package from production images.|EG+F(images.contract)|—|
|`changed-images.mjs:79`|`changedContractImages`|Finds image entries whose contract changed between two revisions.|EG+F(images.contract)|—|
|`changed-images.mjs:86`|`changedPackages`|Extracts package roots from changed repository paths.|EG+F(images.contract)|—|
|`changed-images.mjs:115`|`withPairedImages`|Adds contractually paired images whenever either member is selected.|EG+F(images.contract)|—|
|`changed-images.mjs:128`|`changedImages`|Selects images affected by changed packages, contract edits, or Dockerfiles.|EG+F(images.contract)|—|
|`changed-images.mjs:172`|`main`|Prints the image names selected by the old-to-new revision diff.|EG+F(images.contract)|—|
|`changed-images.mjs:191`|`show`|Reads one file from a selected Git revision.|EG+F(images.contract)|—|
|`changed-images.mjs:196`|`pathAt`|Checks whether a path exists at a selected Git revision.|EG+F(images.contract)|—|
|`changed-images.mjs:212`|`packageExists`|Checks whether a package directory exists at the target revision.|EG+F(images.contract)|—|
|`changed-images.mjs:218`|`dockerfileText`|Reads Dockerfile content from the target revision or current contract fallback.|EG+F(images.contract)|—|
|`release-drift-capture.sh:4`|`usage`|Prints the accepted commands for drift capture.|EG+F(images,runtime,repository)|—|
|`release-drift-capture.sh:120`|`cleanup`|Removes temporary files created during drift capture.|EG+F(images,runtime,repository)|—|
|`release-drift-capture.sh:131`|`is_runtime_state_path`|Checks whether a path contains runtime state that must be captured.|EG+F(images,runtime,repository)|—|
|`release-drift-capture.sh:159`|`is_shared_pool_roll_path`|Checks whether a path belongs to the shared-pool roll state.|EG+F(images,runtime,repository)|—|
|`release-drift-capture.sh:174`|`is_mount_path`|Checks whether a path is a container mount destination.|EG+F(images,runtime,repository)|—|
|`release-drift-capture.sh:183`|`new_mount_destination_for_path`|Maps a changed host path to its container mount destination.|EG+F(images,runtime,repository)|—|
|`release-drift-capture.sh:194`|`new_mount_probe_for_destination`|Builds a probe command for a newly added mount destination.|EG+F(images,runtime,repository)|—|
|`release-drift-capture.sh:206`|`print_container_diagnostics`|Prints container configuration and state for drift diagnosis.|EG+F(images,runtime,repository)|—|
|`release-drift-capture.sh:222`|`same_path`|Compares two paths after normalizing their separators.|EG+F(images,runtime,repository)|—|
|`release-drift-capture.sh:238`|`path_type`|Classifies a path as a file, directory, or missing entry.|EG+F(images,runtime,repository)|—|
|`release-drift-capture.sh:243`|`own_image_has_same`|Checks whether the selected image already contains the requested state.|EG+F(images,runtime,repository)|—|
|`release-drift-capture.sh:256`|`is_entrypoint_patch_path`|Checks whether a path is an entrypoint patch managed by the runner.|EG+F(images,runtime,repository)|—|
|`release-drift-carried.sh:16`|`registry_parse_row`|Parses one carried-drift registry row.|EG+F(images,runtime,repository)|—|
|`release-drift-carried.sh:142`|`pr_merge_commit`|Reads the merge commit for a pull request.|EG+F(images,runtime,repository)|—|
|`release-hotfix-snapshot.sh:9`|`path_in_scope`|Checks whether a file belongs in the hotfix snapshot.|EG+F(rollback)|—|
|`release-hotfix-snapshot.sh:24`|`snapshot_one`|Copies one scoped file into the hotfix snapshot.|EG+F(rollback)|—|
|`release-hotfix-snapshot.sh:70`|`restore_one`|Restores one file from the hotfix snapshot.|EG+F(rollback)|—|
|`run-release.sh:507`|`filter_obsolete_hotfix_overlays`|Filters obsolete hotfix overlays.|EG+F(compose)|—|
|`run-release.sh:1257`|`release_drift_carried_args`|Builds command-line arguments for drift carried .|EG|—|
|`run-release.sh:1369`|`release_drift_capture_remote`|Runs remote drift capture and returns its normalized state rows.|EG+F(host)|—|
|`run-release.sh:1540`|`release_drift_capture_fleet`|Captures the live image revisions for selected fleet targets.|PH+F(fleet)|—|
|`run-release.sh:1777`|`release_candidate_image_ref`|Builds the registry reference for one service image and candidate SHA.|EG+F(images)|—|
|`run-release.sh:2391`|`release_pin_remote`|Pins the remote host and release SHA for subsequent operations.|EG+F(host)|—|
|`run-release.sh:2395`|`release_resolve_target_image_refs`|Resolves registry image references for every selected deployment service.|EG+F(images)|—|
|`run-release.sh:2458`|`retain_release_image_tags`|Retains release image tags.|EG+F(images)|—|
|`run-release.sh:3087`|`release_audit_pin_remote`|Pins the remote host for production audit commands.|EG+F(host)|—|
|`run-release.sh:5220`|`release_candidate_matches_requested_source`|Checks whether the selected candidate matches the requested source SHA.|EG|—|
|`run-release.sh:5226`|`release_mypc_completed_build_candidate`|Reads a completed infrastructure build and resolves its release candidate.|EG|—|
|`run-release.sh:6797`|`run_hotfix_layer_snapshot`|Captures the active hotfix layer before deployment changes it.|EG|—|
|`run-release.sh:6862`|`running_image_revision`|Reads the source revision label from a running container image.|EG+F(images)|—|
|`run-release.sh:6868`|`image_inputs_changed_in_release`|Checks whether the release diff changes inputs for the selected image.|EG+F(images)|`images.sh:1`|
|`run-release.sh:6872`|`expected_image_id`|Reads the desired image ID or resolves it from the configured image tag.|EG+F(images)|`images.sh:5`|
|`run-release.sh:7119`|`write_overlay`|Writes the generated Compose override for the selected image set.|EG+F(compose)|—|
|`run-release.sh:7154`|`validate_overlay`|Runs Compose config validation against the generated deployment overlay.|EG+F(compose)|—|
|`run-release.sh:7252`|`fruit_v4_image_digest`|Reads and validates the digest for the candidate Fruit V4 image.|PH+F(images,migration)|—|
|`run-release.sh:7435`|`run_candidate_canary_role_provisioning`|Applies candidate canary-role grants during migration rehearsal.|PH|—|
|`run-release.sh:7444`|`run_candidate_v4_role_provisioning`|Applies candidate V4 role grants during migration rehearsal.|PH|—|
|`run-release.sh:7467`|`verify_fruit_v4_recreated_image`|Checks that the recreated Fruit V4 container runs the selected image.|PH+F(images,migration)|—|
|`run-release.sh:9190`|`run_pg_dump_snapshot`|Writes a database dump for the pre-deployment rollback snapshot.|EG|—|

## S4: Migration plan and product hooks

| Source and line | Function | Purpose | Class | Existing engine/release implementation |
| --- | --- | --- | --- | --- |
|`check-fruit-migration-order.mjs:19`|`fruitMigrationTag`|Parses a numbered migration tag from a migration path.|PH+F(migration.path)|—|
|`check-fruit-migration-order.mjs:24`|`tagNumber`|Reads the numeric sequence from a migration tag.|PH+F(migration.path)|—|
|`check-fruit-migration-order.mjs:28`|`journalWhenErrors`|Finds new migration journal entries that do not follow the current maximum timestamp.|PH+F(migration.path)|—|
|`check-fruit-migration-order.mjs:40`|`journalOrderErrors`|Finds migration journal entries whose timestamps are out of order.|PH+F(migration.path)|—|
|`check-fruit-migration-order.mjs:55`|`lowerOpenMigrationBlockers`|Finds open pull requests that contain lower-numbered migrations.|PH+F(migration.path)|—|
|`check-fruit-migration-order.mjs:56`|`added`|Lists numbered migration tags added by a pull request.|PH+F(migration.path)|—|
|`check-fruit-migration-order.mjs:72`|`ghJson`|Runs GitHub CLI and parses the requested JSON response.|PH+F(migration.path)|—|
|`check-fruit-migration-order.mjs:76`|`journalAt`|Reads the migration journal file at a Git revision.|PH+F(migration.path)|—|
|`check-fruit-migration-order.mjs:83`|`completePrFiles`|Loads the complete changed-file list for a pull request.|PH+F(migration.path)|—|
|`check-fruit-migration-order.mjs:92`|`mergeGate`|Applies migration-order checks before a pull request can merge.|PH+F(migration.path)|—|
|`check-fruit-migration-order.mjs:115`|`ciCheck`|Checks migration ordering for the current branch in CI.|PH+F(migration.path)|—|
|`check-fruit-migration-order.mjs:121`|`option`|Reads a named command-line option and returns its supplied value.|PH+F(migration.path)|—|
|`fruit-migrate.mjs:23`|`tagOf`|Returns a validated migration tag or a stable fallback index.|PH+F(migration.path,schema)|—|
|`fruit-migrate.mjs:36`|`note`|Tracks the migration stage associated with each SQL statement.|PH+F(migration.path,schema)|—|
|`fruit-migrate.mjs:43`|`query`|Records the migration stage associated with each database query.|PH+F(migration.path,schema)|—|
|`fruit-migrate.mjs:44`|`connect`|Wraps database connections so rehearsals can suppress transaction control and track query stages.|PH+F(migration.path,schema)|—|
|`post-deploy-migrations.mjs:22`|`stripComments`|Removes SQL comments before migration statements are classified.|EG+F(migration.path)|—|
|`post-deploy-migrations.mjs:55`|`isPersonalWorkEventSummaryKindExpansion`|Recognizes the approved additive personal-work summary migration.|PH+F(migration.schema)|—|
|`post-deploy-migrations.mjs:71`|`isOntologyReviewSubscriptionEventTypeExpansion`|Recognizes the approved additive ontology-review subscription migration.|PH+F(migration.schema)|—|
|`post-deploy-migrations.mjs:97`|`isEntityLinkReferenceExpansion`|Recognizes the approved additive entity-link reference migration.|PH+F(migration.schema)|—|
|`post-deploy-migrations.mjs:121`|`isNewSchemaAcl`|Checks whether a migration grants access to a newly created schema.|PH+F(migration.schema)|—|
|`post-deploy-migrations.mjs:140`|`canonicalDmlPrivileges`|Normalizes and validates the supported DML privilege list.|EG+F(migration.path)|—|
|`post-deploy-migrations.mjs:146`|`isAdditiveMigration`|Checks whether every SQL statement is permitted as an additive migration.|EG+F(migration.path)|—|
|`post-deploy-migrations.mjs:166`|`noteFleetRuntimeTableAccess`|Records table privileges required by the product runtime role.|PH+F(migration.schema)|—|
|`post-deploy-migrations.mjs:176`|`policyOnCreatedTable`|Checks the row-level security policy for each newly created table.|PH+F(migration.schema)|—|
|`post-deploy-migrations.mjs:232`|`postDeployMigrations`|Selects migration statements assigned to the requested deployment phase.|EG+F(migration.path)|—|
|`post-deploy-migrations.mjs:251`|`fold`|Normalizes unquoted SQL identifiers for statement analysis.|EG+F(migration.path)|—|
|`post-deploy-migrations.mjs:254`|`splitSqlStatements`|Splits SQL into statements while preserving quoted and dollar-quoted bodies.|EG+F(migration.path)|—|
|`post-deploy-migrations.mjs:290`|`isSafeAdditivePrerequisiteGuard`|Checks whether a destructive migration has a recognized safe prerequisite guard.|EG+F(migration.path)|—|
|`post-deploy-migrations.mjs:303`|`backupTargets`|Finds database tables that need a pre-migration backup.|EG+F(migration.path)|—|
|`post-deploy-migrations.mjs:320`|`literal`|Escapes a value as a SQL string literal.|EG+F(migration.path)|—|
|`post-deploy-migrations.mjs:322`|`postDeploySql`|Builds the transaction SQL for one migration phase.|EG+F(migration.path)|—|
|`post-deploy-migrations.mjs:345`|`withoutOuterTransactionWrapper`|Removes an outer transaction wrapper from migration SQL.|EG+F(migration.path)|—|
|`post-deploy-migrations.mjs:364`|`migrationsForRelease`|Reads migration files from the selected candidate revision.|EG+F(migration.path)|—|
|`post-deploy-migrations.mjs:365`|`git`|Runs Git in the configured source repository.|EG+F(migration.path)|—|
|`post-deploy-migrations.mjs:376`|`sqlForRelease`|Builds the phase SQL and backup plan for a candidate release.|EG+F(migration.path)|—|
|`run-release.sh:347`|`release_migration_confirmation_file`|Returns the path of the migration-approval record.|EG+F(migration)|—|
|`run-release.sh:350`|`release_migration_safety_classification`|Classifies candidate migration statements by destructive risk.|EG+F(migration)|—|
|`run-release.sh:354`|`release_migration_safety_result_valid`|Validates the structured result returned by migration analysis.|EG+F(migration)|—|
|`run-release.sh:365`|`release_migration_confirmation_record_valid`|Validates the stored migration-approval record.|EG+F(migration)|—|
|`run-release.sh:376`|`release_migration_confirmation_matches`|Checks whether recorded approval covers the candidate SHA and migration set.|EG+F(migration)|—|
|`run-release.sh:383`|`release_confirm_unsafe_migrations`|Requires matching approval before an unsafe migration can run.|EG+F(migration)|—|
|`run-release.sh:461`|`release_preflight_migration_safety`|Checks migration safety and required approval before deployment.|EG+F(migration)|—|
|`run-release.sh:651`|`release_mypc_fruit_runtime_change_possible`|Checks whether deploy host Fruit runtime change can change.|PH+F(migration,runtime)|—|
|`run-release.sh:671`|`release_mypc_fruit_hook_change_possible`|Checks whether deploy host Fruit hook change can change.|PH+F(migration)|—|
|`run-release.sh:920`|`fruit_hook_sync_tenant_profiles_for_release`|Synchronizes tenant profiles required by the Fruit release hook.|PH+F(migration)|—|
|`run-release.sh:1787`|`fruit_role_admin_env`|Builds the environment for role admin .|PH+F(migration)|—|
|`run-release.sh:1794`|`run_fruit_migration_for_sha`|Runs the Vecta Fruit migration program for a target SHA and mode.|PH+F(migration,repository)|—|
|`run-release.sh:1821`|`run_fruit_migrator_platform_grants_for_sha`|Applies product platform grants using the candidate migration SHA.|PH+F(migration,repository)|—|
|`run-release.sh:2222`|`fruit_chain_unaccepted_drift`|Finds Fruit-chain drift that has no accepted baseline.|PH+F(migration)|—|
|`run-release.sh:2227`|`fruit_hotfix_coverage`|Checks which Fruit hotfixes are covered by the candidate release.|PH+F(migration)|—|
|`run-release.sh:2233`|`fruit_coverage_is_refresh_pending`|Checks whether Fruit coverage awaits a workbench refresh.|PH+F(migration)|—|
|`run-release.sh:2254`|`verify_fruit_hotfix_chain_output`|Validates the hotfix-chain verification output before use.|PH+F(migration)|—|
|`run-release.sh:2316`|`fruit_chain_baseline_once`|Captures the Fruit-chain baseline once for the current release.|PH+F(migration)|—|
|`run-release.sh:2335`|`preflight_fruit_hotfix_chain`|Checks Fruit hotfix-chain coverage and baseline before deployment.|PH+F(migration)|—|
|`run-release.sh:2504`|`record_fruit_hook_refresh_range`|Records the migration range refreshed by Fruit product hooks.|PH+F(migration)|—|
|`run-release.sh:2544`|`verify_fruit_hook_profiles_for_shard`|Checks Fruit hook profiles for the selected shard.|PH+F(migration,repository)|—|
|`run-release.sh:2653`|`run_fruit_hook_shard_refresh`|Refreshes Fruit hook state for one shard.|PH+F(migration,repository)|—|
|`run-release.sh:2695`|`prepare_fruit_hook_refresh`|Prepares inputs and permissions for a Fruit hook refresh.|PH+F(migration)|—|
|`run-release.sh:3022`|`fruit_hook_refresh_for_release`|Refreshes Fruit hook data required by the candidate release.|PH+F(migration)|—|
|`run-release.sh:4857`|`query`|Tracks the current migration stage while executing database queries.|EG|—|
|`run-release.sh:4902`|`run_marked_migration_phase`|Runs the selected marked migration phase and records its outcome.|EG+F(migration)|partial: `post-deploy.sh:1` dispatches phase SQL and backup queries.|
|`run-release.sh:4985`|`run_post_deploy_migrations`|Applies the post-deployment migration phase and records its release result.|EG+F(migration)|partial: `post-deploy.sh:8,16` provide phase SQL and backup wrappers.|
|`run-release.sh:4989`|`run_pre_deploy_migrations`|Applies the pre-deployment migration phase before service replacement.|EG+F(migration)|partial: `post-deploy.sh:12,20` provide phase SQL and backup wrappers.|
|`run-release.sh:5747`|`fruit_migration_analyze_statements_predeploy`|Analyzes Fruit migration statements before service deployment.|PH+F(migration)|—|
|`run-release.sh:5816`|`release_preflight_migrations_changed`|Checks whether the release range changes Fruit migrations.|EG+F(migration)|—|
|`run-release.sh:5824`|`release_preflight_migration_analyze`|Runs the migration analyzer for changed Fruit migrations.|EG+F(migration)|—|
|`run-release.sh:5830`|`release_preflight_migration_order`|Checks whether new migration tags follow the journal order.|EG+F(migration)|—|
|`run-release.sh:7099`|`fruit_v4_ontology_ready`|Checks whether the Fruit V4 ontology is ready for service startup.|PH+F(migration)|—|
|`run-release.sh:7239`|`fruit_v4_role_env`|Builds the environment for V4 role .|PH+F(migration)|—|
|`run-release.sh:7242`|`fruit_importer_role_env`|Builds the environment for importer role .|PH+F(migration)|—|
|`run-release.sh:7325`|`roleUrl`|Builds a connection URL for a Fruit database role and password.|PH+F(migration.schema)|—|
|`run-release.sh:7348`|`release`|Provides a no-op connection release method during migration rehearsal.|PH+F(migration.schema)|—|
|`run-release.sh:7422`|`run_old_role_provisioning`|Restores the previous runtime-role grants before rollback.|PH|—|
|`run-release.sh:7430`|`run_old_canary_role_provisioning`|Restores the previous canary-role grants before rollback.|PH|—|
|`run-release.sh:7439`|`run_old_v4_role_provisioning`|Restores the previous V4 role grants before rollback.|PH|—|
|`run-release.sh:7494`|`fruit_v4_source_sha`|Reads the source SHA selected for Fruit V4 deployment.|PH+F(migration,repository)|—|
|`run-release.sh:7506`|`fruit_shard_reach_probe`|Checks whether the candidate Fruit shard is reachable.|PH+F(migration,repository)|—|
|`run-release.sh:7931`|`fruit_rehearsal_step`|Runs and records one Fruit migration-rehearsal step.|PH+F(migration)|—|
|`run-release.sh:7939`|`rehearse_old_fruit_role_provisioning`|Rehearses the previous Fruit role grants before a candidate change.|PH+F(migration)|—|
|`run-release.sh:7957`|`rehearse_candidate_fruit_role_provisioning`|Rehearses candidate Fruit role grants inside a rollback transaction.|PH+F(migration)|—|
|`run-release.sh:7971`|`rehearse_fruit_role_provisioning`|Runs both prior and candidate Fruit role-grant rehearsals.|PH+F(migration)|—|
|`run-release.sh:8105`|`sync_fruit_target_grants`|Synchronizes database grants for the selected Fruit target roles.|PH+F(migration)|—|
|`run-release.sh:8821`|`dbos_sql`|Runs a SQL statement against the DBOS database.|PH+F(migration)|—|
|`run-release.sh:8824`|`sql_literal`|Quotes a value as a SQL string literal.|EG+F(migration)|—|
|`run-release.sh:8910`|`run_fruit_migration_dry_run`|Rehearses Fruit migration SQL without applying it.|PH+F(migration)|—|
|`run-release.sh:8914`|`run_fruit_migration_ledger_check`|Checks the Fruit migration ledger before applying pending migrations.|PH+F(migration)|—|
|`run-release.sh:9193`|`run_canary_migrations_only`|Applies the migration subset required before canary services start.|PH+F(migration)|—|
|`run-release.sh:9198`|`run_fruit_v4_migrations_only`|Applies the migration subset required by Fruit V4 services.|PH+F(migration)|—|

## S5: Apply, rollout, and readback

| Source and line | Function | Purpose | Class | Existing engine/release implementation |
| --- | --- | --- | --- | --- |
|`open-webui-compose-limits.sh:18`|`service_value`|Reads a value from one service definition in the Compose file.|EG+F(compose)|—|
|`open-webui-compose-limits.sh:31`|`to_bytes`|Parses a Compose memory limit and converts it to bytes.|EG+F(compose)|—|
|`run-release.sh:278`|`record_deploy_child_failure`|Records the exit status and failure details from a deployment child process.|EG|—|
|`run-release.sh:581`|`fruit_v4_workbench_resolve_tsx_cli`|Finds the TSX executable used by the Fruit V4 workbench.|PH+F(migration)|—|
|`run-release.sh:591`|`fruit_v4_workbench_run_tsx`|Runs a TSX script from the Fruit V4 workbench.|PH+F(migration)|—|
|`run-release.sh:596`|`fruit_v4_workbench_record_pending`|Records that a Fruit V4 workbench refresh is pending.|PH+F(migration)|—|
|`run-release.sh:616`|`fruit_v4_workbench_schedule_retry`|Schedules a retry for a failed Fruit V4 workbench refresh.|PH+F(migration)|—|
|`run-release.sh:694`|`fruit_v4_workbench_token_remote_command`|Builds the remote command that retrieves a Fruit V4 workbench token.|PH+F(host,migration)|—|
|`run-release.sh:700`|`fruit_v4_workbench_publish_for_release`|Publishes the refreshed Fruit V4 workbench for the release.|PH+F(migration)|—|
|`run-release.sh:907`|`fruit_v4_workbench_refresh_missing_settings`|Checks for missing settings required by a Fruit V4 workbench refresh.|PH+F(migration)|—|
|`run-release.sh:962`|`fruit_v4_workbench_refresh_for_release`|Refreshes the Fruit V4 workbench for the candidate release.|PH+F(migration)|—|
|`run-release.sh:1152`|`fruit_v4_workbench_settle_pending_record`|Clears the pending refresh record after the workbench settles.|PH+F(migration)|—|
|`run-release.sh:1668`|`prepare_deploy_revert`|Captures the deployment state required to revert a failed apply.|EG|—|
|`run-release.sh:1722`|`container_for`|Resolves the configured container name for a Compose service.|EG+F(compose)|—|
|`run-release.sh:1728`|`compose_identity`|Builds the Compose project identity used for release state and commands.|PH+F(compose)|—|
|`run-release.sh:1745`|`runtime_shard_net_flag`|Builds the Docker network option for a runtime shard.|EG+F(runtime,repository)|—|
|`run-release.sh:1760`|`fruit_setup_network`|Ensures the Docker network required by Fruit services exists.|PH+F(migration)|—|
|`run-release.sh:1770`|`fruit_setup_cmd`|Builds the container command used to prepare Fruit migrations.|PH+F(migration)|—|
|`run-release.sh:2204`|`run_hotpatch_after_compose`|Applies the hotpatch after the Compose service update.|EG+F(compose)|—|
|`run-release.sh:2368`|`fleet_roll_fail`|Records why a fleet image roll failed.|PH+F(fleet)|—|
|`run-release.sh:2377`|`fleet_roll_defer`|Defers a fleet image roll when its target is not ready.|PH+F(fleet)|—|
|`run-release.sh:3067`|`record_container_operation_result_remote`|Writes a container-operation result on the deployment host.|EG+F(host,compose)|—|
|`run-release.sh:3095`|`employee_runtime_image_provenance`|Checks image provenance for the employee runtime service.|PH+F(images,runtime)|—|
|`run-release.sh:3119`|`employee_runtime_roll_pending`|Checks whether an employee runtime image roll is pending.|PH+F(runtime)|—|
|`run-release.sh:3273`|`clear_superseded_fleet_rolls`|Clears fleet-roll requests superseded by the selected image.|PH+F(fleet)|—|
|`run-release.sh:3292`|`sync_pending_employee_runtime_image_pin`|Updates the pending employee runtime image pin before its fleet roll.|PH+F(images,runtime)|—|
|`run-release.sh:3307`|`resume_fleet_image_roll`|Resumes a previously deferred fleet image roll.|PH+F(images,fleet)|—|
|`run-release.sh:3401`|`fleet_roll_request`|Creates a request to roll the selected fleet image.|PH+F(fleet)|—|
|`run-release.sh:3640`|`retain_smoke_log`|Keeps smoke-test output for release diagnosis.|EG+F(health)|—|
|`run-release.sh:4849`|`post_deploy_backup_command`|Builds the command that retrieves post-deployment backup entries.|EG|—|
|`run-release.sh:4998`|`pending_post_deploy_tags`|Reads migration tags assigned to the post-deployment phase.|EG+F(images)|—|
|`run-release.sh:5363`|`record_production_deployment`|Records the SHA and images successfully deployed to production.|PH|—|
|`run-release.sh:5496`|`invalidate_rolled_back_candidate`|Invalidates a candidate whose deployment was rolled back.|EG|—|
|`run-release.sh:5519`|`record_compose_deployed`|Records the Compose projects and services deployed by this release.|EG+F(compose)|—|
|`run-release.sh:5540`|`release_cadence_clear`|Clears the recorded release cadence after completion.|EG|—|
|`run-release.sh:5571`|`release_production_touch`|Records that a release changed production state.|PH|—|
|`run-release.sh:5572`|`release_window_settle`|Waits for the production release window to settle before continuing.|EG|—|
|`run-release.sh:6781`|`audit_remote`|Runs a production audit command on the configured host.|EG+F(host)|—|
|`run-release.sh:6788`|`audit_project_containers`|Inspects containers belonging to each selected Compose project.|EG+F(compose)|—|
|`run-release.sh:6807`|`snapshot_compose_service`|Captures the current image and configuration for one Compose service.|EG+F(compose)|—|
|`run-release.sh:6858`|`inspect_container_line`|Parses one Docker inspect output line into container state.|EG+F(compose)|—|
|`run-release.sh:6963`|`readback_image_id`|Reads the live image ID after service replacement.|EG+F(images)|—|
|`run-release.sh:7000`|`healthcheck_wait_seconds`|Calculates the bounded wait time from a service health check.|EG+F(health)|—|
|`run-release.sh:7031`|`container_exit_note`|Formats the container exit code and signal for diagnostics.|EG+F(compose)|—|
|`run-release.sh:7055`|`health_timeout_verdict`|Classifies a health-check timeout and selects the release response.|EG+F(health)|—|
|`run-release.sh:7060`|`wait_container_ready_failed`|Reports why a container failed its readiness check.|EG+F(compose)|—|
|`run-release.sh:7067`|`wait_container_ready`|Waits until a container passes its readiness check or reaches the deadline.|EG+F(compose)|—|
|`run-release.sh:7123`|`stage_open_webui_runtime_bundle`|Stages the Open WebUI runtime files required by the candidate image.|PH+F(images,runtime)|—|
|`run-release.sh:7201`|`resolve_fruit_v4_compose`|Resolves the Compose project and service used by Fruit V4.|PH+F(compose,migration)|—|
|`run-release.sh:7285`|`validate_fruit_v4_compose_image`|Checks that the Fruit V4 Compose service uses the selected image.|PH+F(images,compose,migration)|—|
|`run-release.sh:7455`|`deploy_fruit_v4`|Deploys the candidate Fruit V4 service and verifies its image.|PH+F(migration)|—|
|`run-release.sh:7532`|`fruit_first_projects`|Orders Fruit Compose projects that must start before the Gateway.|PH+F(compose,migration)|—|
|`run-release.sh:7541`|`deploy_up`|Recreates the selected Compose services with their candidate images.|EG|—|
|`run-release.sh:7594`|`wait_deploy_projects`|Waits for all requested Compose projects to finish starting.|EG+F(compose)|—|
|`run-release.sh:7607`|`reap_finished_deploy_projects`|Collects exit status and output from completed deployment projects.|EG+F(compose)|—|
|`run-release.sh:7626`|`wait_next_deploy_project`|Waits for the next queued Compose project to complete deployment.|EG+F(compose)|—|
|`run-release.sh:8162`|`refresh_webui_proxy`|Reloads the Web UI proxy after production services change.|PH|—|
|`run-release.sh:8182`|`drill_force_smoke_fail_armed`|Checks whether the rollback drill has armed forced smoke failure.|EG+F(health)|—|
|`run-release.sh:8188`|`run_server_smoke`|Runs the production server smoke checks for the selected services.|EG+F(health)|—|
|`run-release.sh:8203`|`run_post_deploy_server_smoke`|Runs server smoke checks after post-deployment migrations.|EG+F(health)|—|
|`run-release.sh:8219`|`run_open_webui_compose_limit_check`|Runs Open Web UI compose limit check.|PH+F(compose)|—|
|`run-release.sh:8230`|`run_smoke`|Runs the configured release smoke checks.|EG+F(health)|—|
|`run-release.sh:8353`|`record_project_up_chain`|Records the ordered Compose project startup chain.|EG+F(compose)|—|
|`run-release.sh:8500`|`fruit_deployed_this_release`|Checks whether the current release deployed Fruit services.|PH+F(migration)|—|
|`run-release.sh:8825`|`capture_dbos_predeploy`|Captures DBOS queue and schedule state before deployment.|PH|—|
|`run-release.sh:9014`|`release_boot_smoke_module_failure`|Classifies module-loading errors from the boot smoke check.|EG+F(health)|—|
|`run-release.sh:9021`|`release_boot_smoke_config_validation_failure`|Classifies configuration-validation errors from the boot smoke check.|EG+F(health)|—|
|`run-release.sh:9026`|`release_offline_boot_smoke`|Checks boot behavior for services that start without network access.|EG+F(health)|—|

## S6: Acceptance, evidence, and issue close

| Source and line | Function | Purpose | Class | Existing engine/release implementation |
| --- | --- | --- | --- | --- |
|`prod-e2e.mjs:71`|`main`|Starts Chrome, creates a DevTools page, runs the production checks, and closes the browser session.|PH+F(e2e)|—|
|`prod-e2e.mjs:91`|`runChecks`|Runs the production login, chat redirect, console, and network checks.|PH+F(e2e)|—|
|`prod-e2e.mjs:97`|`getUserDataRoot`|Selects the Chrome profile root from environment settings.|EG+F(e2e.browser)|—|
|`prod-e2e.mjs:101`|`runStage`|Runs one named E2E stage and records its pass or failure result.|PH+F(e2e)|—|
|`prod-e2e.mjs:113`|`redactError`|Removes URLs and credential-like values from browser error output.|EG+F(e2e.browser)|—|
|`prod-e2e.mjs:130`|`pollState`|Polls a page expression until its ready condition or deadline.|EG+F(e2e.browser)|—|
|`prod-e2e.mjs:141`|`checkLoginPage`|Checks that the production login page renders the expected form.|PH+F(e2e)|—|
|`prod-e2e.mjs:164`|`checkChatRedirectsUnauthenticated`|Checks that unauthenticated chat requests redirect to login.|PH+F(e2e)|—|
|`prod-e2e.mjs:184`|`checkConsoleAndNetwork`|Checks browser console errors and failed network requests.|PH+F(e2e)|—|
|`prod-e2e.mjs:210`|`proxyTunnelOnlyFailure`|Identifies failures caused only by the configured proxy tunnel.|PH+F(e2e)|—|
|`prod-e2e.mjs:217`|`record`|Records one production E2E check result.|PH+F(e2e)|—|
|`prod-e2e.mjs:223`|`run`|Runs the browser-based production acceptance checks.|PH+F(e2e)|—|
|`prod-e2e.mjs:251`|`cleanup`|Closes browser resources and removes the temporary profile.|EG+F(e2e.browser)|—|
|`prod-e2e.mjs:274`|`constructor`|Creates a DevTools page session and tracks console and network events.|EG+F(e2e.browser)|—|
|`prod-e2e.mjs:313`|`finish`|Resolves a pending DevTools request and clears its timer.|EG+F(e2e.browser)|—|
|`prod-e2e.mjs:321`|`init`|Enables the DevTools domains needed for page, runtime, network, and log events.|EG+F(e2e.browser)|—|
|`prod-e2e.mjs:328`|`send`|Sends a DevTools command and waits for its response.|EG+F(e2e.browser)|—|
|`prod-e2e.mjs:332`|`goto`|Navigates to a URL and waits for page loading to settle.|EG+F(e2e.browser)|—|
|`prod-e2e.mjs:343`|`evaluate`|Evaluates a JavaScript expression in the selected browser target.|EG+F(e2e.browser)|—|
|`prod-e2e.mjs:351`|`constructor`|Creates a DevTools page session and tracks console and network events.|EG+F(e2e.browser)|—|
|`prod-e2e.mjs:359`|`connect`|Opens the Chrome DevTools WebSocket and returns a protocol client.|EG+F(e2e.browser)|—|
|`prod-e2e.mjs:368`|`on`|Registers a listener for one DevTools event.|EG+F(e2e.browser)|—|
|`prod-e2e.mjs:374`|`send`|Sends a DevTools command and waits for its response.|EG+F(e2e.browser)|—|
|`prod-e2e.mjs:385`|`handleMessage`|Dispatches DevTools responses and events to their pending listeners.|EG+F(e2e.browser)|—|
|`prod-e2e.mjs:398`|`close`|Clears pending request timers and closes the DevTools WebSocket.|EG+F(e2e.browser)|—|
|`prod-e2e.mjs:405`|`createPage`|Creates a page client for the selected DevTools target.|EG+F(e2e.browser)|—|
|`prod-e2e.mjs:411`|`launchChrome`|Starts Chrome with the selected profile and remote-debugging port.|EG+F(e2e.browser)|—|
|`prod-e2e.mjs:460`|`stopChrome`|Stops Chrome and waits for its process to exit.|EG+F(e2e.browser)|—|
|`prod-e2e.mjs:465`|`finish`|Resolves a pending DevTools request and clears its timer.|EG+F(e2e.browser)|—|
|`prod-e2e.mjs:482`|`signalChrome`|Sends a shutdown signal to Chrome.|EG+F(e2e.browser)|—|
|`prod-e2e.mjs:491`|`chromeLaunchError`|Formats Chrome startup output as a diagnostic error.|EG+F(e2e.browser)|—|
|`prod-e2e.mjs:497`|`findChromePath`|Finds a Chrome executable in the supported locations.|EG+F(e2e.browser)|—|
|`prod-e2e.mjs:505`|`chromeStartupPreflight`|Checks that Chrome can start before production E2E begins.|EG+F(e2e.browser)|—|
|`prod-e2e.mjs:518`|`removeUserDataDir`|Removes a temporary Chrome profile directory.|EG+F(e2e.browser)|—|
|`prod-e2e.mjs:529`|`remaining`|Returns the time remaining before the browser-check deadline.|EG+F(e2e.browser)|—|
|`prod-e2e.mjs:533`|`trimTrailingSlash`|Removes trailing slashes from a URL.|EG+F(e2e.browser)|—|
|`prod-e2e.mjs:537`|`numberEnv`|Reads a numeric environment setting or its explicit fallback.|EG+F(e2e.browser)|—|
|`prod-e2e.mjs:544`|`numberArg`|Parses a numeric command-line argument or its explicit fallback.|EG+F(e2e.browser)|—|
|`prod-e2e.mjs:550`|`sleep`|Waits for the requested number of milliseconds.|EG+F(e2e.browser)|—|
|`run-release.sh:5`|`release_close_classify_issue`|Classifies an issue for automatic closure after deployment evidence is checked.|EG+F(repository)|—|
|`run-release.sh:99`|`release_close_replay_merge_rows`|Replays merged pull-request records to reconstruct issue closure state.|EG|—|
|`run-release.sh:148`|`release_close_replay_main`|Rebuilds issue closure state from the main branch history.|EG|—|
|`run-release.sh:1621`|`release_outcome_note_after_step`|Records a release outcome after a named deployment step.|EG|—|
|`run-release.sh:1630`|`release_acceptance_zero_pass_hold`|Holds release when acceptance has no passing checks.|PH+F(e2e)|—|
|`run-release.sh:1635`|`release_outcome_write_summary`|Writes the final release outcome summary.|EG|—|
|`run-release.sh:3049`|`production_audit_actor`|Selects the actor recorded in production audit events.|PH|—|
|`run-release.sh:3777`|`authenticated_e2e_evidence`|Loads evidence from authenticated production E2E checks.|PH+F(e2e)|—|
|`run-release.sh:3819`|`first_e2e_failure`|Selects the first failing assertion from the E2E report.|PH+F(e2e)|—|
|`run-release.sh:3838`|`e2e_failure_assertions_json`|Builds the assertion report for a failed E2E check.|PH+F(e2e)|—|
|`run-release.sh:3846`|`timing_only_e2e_failure`|Checks whether an E2E failure contains timing regressions only.|PH+F(e2e)|—|
|`run-release.sh:3857`|`baseline_relative_timing_failure`|Checks whether acceptance timing exceeds the configured baseline threshold.|EG|—|
|`run-release.sh:3867`|`baseline_timing_comparison`|Compares acceptance timing with the recorded baseline.|EG|—|
|`run-release.sh:3887`|`record_preexisting_timing_miss`|Records a timing miss that was already present before this release.|EG|—|
|`run-release.sh:3940`|`record_preexisting_e2e_failure`|Records an E2E failure that was present before the current release.|PH+F(e2e)|—|
|`run-release.sh:3952`|`retain_e2e_report`|Builds a report for retain E2E .|PH+F(e2e,repository)|—|
|`run-release.sh:3969`|`record_e2e_failure`|Records a production E2E failure and its evidence.|PH+F(e2e)|—|
|`run-release.sh:3978`|`acceptance_hold_cause`|Reads the reason a production acceptance check requested a hold.|PH+F(e2e)|—|
|`run-release.sh:4000`|`note_repeated_release_acceptance_hold`|Records repeated acceptance holds for the same release batch.|PH+F(e2e)|—|
|`run-release.sh:4014`|`release_acceptance_hold`|Records the acceptance hold reason and preserves the deployed state.|PH+F(e2e)|—|
|`run-release.sh:4035`|`record_e2e_env_fault`|Records an environment fault that prevented E2E checks from running.|PH+F(e2e)|—|
|`run-release.sh:4056`|`release_fix_forward_enabled`|Checks whether acceptance failure should retain the deployed release for fix-forward.|EG|—|
|`run-release.sh:4058`|`acceptance_regression_signature`|Builds a stable key for an acceptance regression report.|PH+F(e2e)|—|
|`run-release.sh:4081`|`record_fix_forward_acceptance_regression`|Records an acceptance regression while retaining the deployed release.|PH+F(e2e)|—|
|`run-release.sh:4156`|`release_event_queue_fallback`|Writes a release event through the fallback queue when the primary queue fails.|EG|—|
|`run-release.sh:4167`|`release_append_event`|Appends a release event to the durable event log.|EG|—|
|`run-release.sh:4189`|`release_recorded_merged_pr`|Reads the merged pull request recorded for a release issue.|EG|—|
|`run-release.sh:4205`|`release_merged_pr_rows`|Lists merged pull requests included in the release batch.|EG|—|
|`run-release.sh:4243`|`release_close_proof_keep_reason`|Determines why a merged issue must remain open after deployment.|EG|—|
|`run-release.sh:4247`|`release_close_proof_note_keep`|Writes the evidence explaining why an issue remains open.|EG|—|
|`run-release.sh:4284`|`release_close_deployment_proven`|Checks whether deployment evidence proves the issue is live.|EG|—|
|`run-release.sh:4485`|`release_close_candidates`|Selects deployed issues eligible for automatic closure.|EG|—|
|`run-release.sh:4506`|`record_release_close_deferral`|Records why automatic issue closure was deferred.|EG|—|
|`run-release.sh:4523`|`defer_deploy_close_e2e_environment`|Defers issue closure until the deployed E2E environment is ready.|PH+F(e2e)|—|
|`run-release.sh:4546`|`release_batch_write_outcome_event`|Writes the outcome event for a release batch.|EG|—|
|`run-release.sh:4562`|`release_fix_forward_retain_regression`|Retains a deployed regression for the configured fix-forward path.|EG|—|
|`run-release.sh:4576`|`revert_acceptance_culprit`|Finds and reverts the change blamed for an acceptance regression.|PH+F(e2e)|—|
|`run-release.sh:4608`|`release_feature_ids`|Selects acceptance feature IDs for the release batch.|EG|—|
|`run-release.sh:4621`|`release_batch_feature_map`|Maps each release issue to the acceptance features it exercises.|EG|—|
|`run-release.sh:4638`|`release_batch_feature_union`|Combines the acceptance features selected for a release batch.|EG|—|
|`run-release.sh:4643`|`release_acceptance`|Runs product acceptance checks and records their evidence.|PH+F(e2e)|—|
|`run-release.sh:4733`|`release_demo_set_enabled`|Checks whether the configured acceptance demo set is enabled.|EG|—|
|`run-release.sh:4743`|`release_demo_set_case_ids`|Returns case IDs included in the configured demo set.|EG|—|
|`run-release.sh:4772`|`release_demo_set`|Loads and validates the configured acceptance demo set.|EG|—|
|`run-release.sh:5018`|`e2e_failure_comment_details`|Builds issue-comment details from a failed E2E report.|PH+F(e2e)|—|
|`run-release.sh:5028`|`run_authenticated_production_e2e`|Runs authenticated production E2E checks and stores their evidence.|PH+F(e2e)|—|
|`run-release.sh:5306`|`load_deploy_close_batch`|Loads issues that were deployed in the current batch and may close.|EG|—|
|`run-release.sh:5340`|`collect_deploy_close_fleet_pending`|Collects fleet deployment results still needed before issue closure.|PH+F(fleet)|—|
|`run-release.sh:5503`|`defer_deploy_close_batch`|Defers closure of issues in the current release batch.|EG|—|
|`run-release.sh:6896`|`capture_readback_evidence`|Captures container image and health evidence after deployment.|EG|—|
|`run-release.sh:7012`|`redact_release_log`|Removes credentials and sensitive values before a release log is stored.|EG|—|
|`run-release.sh:7018`|`retain_readback_evidence`|Keeps readback evidence needed to diagnose or roll back the release.|EG|—|
|`run-release.sh:7038`|`readback_evidence_note`|Formats the readback evidence summary for release state.|EG|—|
|`run-release.sh:8302`|`run_unauthenticated_production_e2e`|Runs unauthenticated production E2E checks and records their results.|PH+F(e2e)|—|

## S7: Rollback and reconciliation

| Source and line | Function | Purpose | Class | Existing engine/release implementation |
| --- | --- | --- | --- | --- |
|`fruit-chain-restore.sh:1`|`fruit_chain_target_sha`|Resolves the target SHA for restoring the Fruit hotfix chain.|PH+F(migration,rollback)|—|
|`fruit-chain-restore.sh:7`|`fruit_chain_main_hashes`|Builds the set of Fruit hotfix-chain file hashes recorded on main.|PH+F(migration,rollback)|—|
|`fruit-chain-restore.sh:26`|`prepare_fruit_chain_restore`|Prepares the remote files and expected hashes for Fruit-chain restoration.|PH+F(migration,rollback)|—|
|`fruit-chain-restore.sh:51`|`run_fruit_chain_restore`|Runs the Fruit-chain restore check or applies the restore.|PH+F(migration,rollback)|—|
|`release-reconcile.sh:22`|`release_recorded_image_id`|Reads the image ID recorded for a service in release state.|EG+F(images,compose,fleet,rollback)|—|
|`release-reconcile.sh:36`|`release_recorded_image_tag`|Reads the image tag recorded for a service in release state.|EG+F(images,compose,fleet,rollback)|—|
|`release-reconcile.sh:44`|`release_compose_only_service`|Checks whether a service is present only in the Compose definition.|EG+F(images,compose,fleet,rollback)|—|
|`release-reconcile.sh:52`|`release_image_registry_status`|Reads image availability and registry status for the target release.|EG+F(images,compose,fleet,rollback)|—|
|`release-reconcile.sh:66`|`release_live_image_is_pipeline_main`|Checks whether the live image revision matches pipeline main.|EG+F(images,compose,fleet,rollback)|—|
|`release-reconcile.sh:77`|`release_image_drift_allowed`|Checks whether the observed live image drift has an accepted record.|EG+F(images,compose,fleet,rollback)|—|
|`release-reconcile.sh:103`|`release_report_image_drift`|Reports live image differences that are not covered by release state.|EG+F(images,compose,fleet,rollback)|—|
|`release-reconcile.sh:124`|`release_carried_services_of_marker`|Reads carried services from a drift marker.|EG+F(images,compose,fleet,rollback)|—|
|`release-reconcile.sh:133`|`release_carried_services_of_state_dir`|Reads carried services from persisted release state.|EG+F(images,compose,fleet,rollback)|—|
|`release-reconcile.sh:147`|`release_reconcile_markers`|Reconciles drift markers with the current release state.|EG+F(images,compose,fleet,rollback)|—|
|`release-reconcile.sh:175`|`release_recorded_services`|Lists services recorded in the active release state.|EG+F(images,compose,fleet,rollback)|—|
|`release-reconcile.sh:196`|`release_reconcile_fleet_scope`|Selects fleet services included in reconciliation.|EG+F(images,compose,fleet,rollback)|—|
|`release-reconcile.sh:213`|`release_reconcile_recorded_image_tag`|Resolves the image tag recorded for reconciliation.|EG+F(images,compose,fleet,rollback)|—|
|`release-reconcile.sh:252`|`release_compose_restore_sources`|Restores saved Compose sources needed for reconciliation.|EG+F(images,compose,fleet,rollback)|—|
|`release-reconcile.sh:263`|`release_compose_stage_sources`|Stages Compose files required by the current release.|EG+F(images,compose,fleet,rollback)|—|
|`release-reconcile.sh:286`|`release_compose_changed_services`|Finds Compose services changed since the recorded release.|EG+F(images,compose,fleet,rollback)|—|
|`release-reconcile.sh:334`|`release_reconcile_compose`|Reconciles live Compose state with the recorded release.|EG+F(images,compose,fleet,rollback)|—|
|`release-reconcile.sh:402`|`release_complete_matching_fleet`|Marks a fleet roll complete when all targets match the requested image.|EG+F(images,compose,fleet,rollback)|—|
|`release-reconcile.sh:419`|`release_fleet_actual_matches`|Checks whether observed fleet image state matches the expected state.|EG+F(images,compose,fleet,rollback)|—|
|`run-release.sh:1107`|`fruit_v4_workbench_restore_install_advances`|Restores Fruit V4 workbench installation progress after a failed refresh.|PH+F(migration,rollback)|—|
|`run-release.sh:1160`|`fruit_v4_workbench_restore_and_refresh`|Restores the prior workbench state and reruns its refresh.|PH+F(migration,rollback)|—|
|`run-release.sh:2345`|`restore_fruit_hotfix_chain`|Restores the prior Fruit hotfix-chain files after release rollback.|PH+F(migration,rollback)|—|
|`run-release.sh:3160`|`gateway_image_pin_hotfix_snapshot`|Snapshots the Gateway hotfix image pin before changing it.|PH+F(images,fleet)|—|
|`run-release.sh:3173`|`restore_gateway_default_image_pin`|Restores the saved Gateway image pin after rollback.|PH+F(images,fleet,rollback)|—|
|`run-release.sh:5413`|`mark_deployments_inactive_for_sha`|Marks production deployment records inactive after their SHA is rolled back.|EG+F(repository)|—|
|`run-release.sh:5432`|`record_restored_production_deployment`|Records the image and SHA restored by rollback.|PH+F(rollback)|—|
|`run-release.sh:6819`|`capture_release_hotfix_snapshot`|Captures configured hotfix files before a release changes them.|EG|—|
|`run-release.sh:6840`|`restore_release_hotfix_snapshot`|Restores the saved hotfix files after a failed release.|EG+F(rollback)|—|
|`run-release.sh:7050`|`note_rollback_reason`|Stores the reason and affected services for a rollback.|EG+F(rollback)|—|
|`run-release.sh:7448`|`restore_fruit_v4_env_without_restart`|Restores the prior Fruit V4 environment without starting its service.|PH+F(migration,rollback)|—|
|`run-release.sh:7477`|`rollback_fruit_v4`|Restores the previous Fruit V4 image and environment.|PH+F(migration,rollback)|—|
|`run-release.sh:7711`|`rollback_up`|Recreates affected Compose services with their captured pre-deploy images.|EG+F(rollback)|—|
|`run-release.sh:7775`|`rollback_failed_readback_services`|Rolls back services whose post-deploy image or health readback failed.|EG+F(compose,rollback)|—|
|`run-release.sh:7917`|`rollback_fruit_before_gateway`|Restores Fruit services before the Gateway starts during rollback.|PH+F(fleet,migration,rollback)|—|
|`run-release.sh:8024`|`check_rollback_fleet_gateway`|Checks Gateway health on every affected fleet target after rollback.|PH+F(fleet,rollback)|—|
|`run-release.sh:8057`|`rollback_gateway_alert`|Alerts when Gateway rollback leaves production stopped or unhealthy.|PH+F(fleet,rollback)|—|
|`run-release.sh:8069`|`rollback_gateway_state_note`|Summarizes service state left by a Gateway rollback attempt.|PH+F(fleet,rollback)|—|
|`run-release.sh:8077`|`restore_old_fruit_roles_and_services`|Restores previous Fruit roles before restarting the old services.|PH+F(compose,migration,rollback)|—|
|`run-release.sh:8688`|`write_rollback_project_overlay`|Writes the Compose override that pins each service to its prior image.|EG+F(compose,rollback)|—|
|`run-release.sh:8761`|`verify_rollback_predeploy_images`|Verifies rollback restored each captured pre-deployment image.|EG+F(images,rollback)|—|
|`run-release.sh:8852`|`dbos_rollback_failed`|Records the failed DBOS rollback step and its error.|PH+F(rollback)|—|
|`run-release.sh:8858`|`rollback_dbos_restore_report`|Builds a report for rollback DBOS restore .|PH+F(rollback,repository)|—|
|`run-release.sh:8865`|`rollback_dbos_restore`|Restores DBOS queue state captured before deployment.|PH+F(rollback)|—|

## S8: Adjacent tools, runner dependencies, and hook boundaries

| Source and line | Function | Purpose | Class | Existing engine/release implementation |
| --- | --- | --- | --- | --- |
|`benny-repro.mjs:15`|`reproductionSafeFeatureIds`|Provides the reproductionSafeFeatureIds used by the release workflow.|PH|—|
|`benny-repro.mjs:22`|`selectReproductionFeatures`|Provides the selectReproductionFeatures used by the release workflow.|PH|—|
|`benny-repro.mjs:45`|`featureRun`|Provides the featureRun used by the release workflow.|PH|—|
|`benny-repro.mjs:53`|`reproductionSummary`|Provides the reproductionSummary used by the release workflow.|PH|—|
|`benny-repro.mjs:67`|`renderReproductionComment`|Provides the renderReproductionComment used by the release workflow.|PH|—|
|`benny-repro.mjs:69`|`result`|Provides the result used by the release workflow.|PH|—|
|`benny-repro.mjs:70`|`evidence`|Provides the evidence used by the release workflow.|PH|—|
|`benny-repro.mjs:85`|`runReproduction`|Provides the runReproduction used by the release workflow.|PH|—|
|`benny-repro.mjs:96`|`skip`|Skips .|PH|—|
|`benny-repro.mjs:135`|`parseArgs`|Provides the parseArgs used by the release workflow.|PH|—|
|`benny-repro.mjs:152`|`verifyFeatures`|Provides the verifyFeatures used by the release workflow.|PH|—|
|`benny-repro.mjs:167`|`postIssueComment`|Provides the postIssueComment used by the release workflow.|PH|—|
|`benny-repro.mjs:182`|`main`|Selects safe reproduction cases, runs checks, and reports results to the issue.|PH|—|
|`hotfix-loss-probe.sh:52`|`release_pin_remote`|Runs a bounded SSH command on the configured deployment host.|EG+F(host,rollback)|—|
|`lib-migration-gate.sh:17`|`run_fruit_migration_renumber`|Runs the migration-tag renumbering command for the package.|PH+F(migration.path)|—|
|`lib-migration-gate.sh:27`|`migration_pr_view_cache_file`|Returns the path to the cached pull-request migration view.|PH+F(migration.path)|—|
|`lib-migration-gate.sh:41`|`migration_pr_view_cache_read`|Reads a cached pull-request migration view when it is still valid.|PH+F(migration.path)|—|
|`lib-migration-gate.sh:58`|`migration_pr_view_cache_store`|Stores a pull-request migration view for later checks.|PH+F(migration.path)|—|
|`lib-migration-gate.sh:77`|`check_agent_pr_migration_numbers`|Checks that migration tags in an agent pull request follow the journal.|PH+F(migration.path)|—|
|`lib-migration-gate.sh:128`|`merge_agent_pr_migration_gate`|Applies migration-order rules before merging an agent pull request.|PH+F(migration.path)|—|
|`lib-migration-gate.sh:170`|`pack_rebase_hook`|Builds the Git hook that rebases package migrations before merge.|PH+F(migration.path)|—|
|`lib-migration-gate.sh:189`|`fruit_migration_order_gate`|Runs the package migration-order gate for a pull request.|PH+F(migration.path)|—|
|`mac-autopilot/release-events-sync.sh:23`|`fail`|Prints an error message and exits with failure.|EG|—|
|`mac-autopilot/release-events-sync.sh:31`|`remote_pending_list`|Lists release events that have not been delivered.|EG|—|
|`mac-autopilot/release-events-sync.sh:42`|`remote_delete`|Removes a delivered event from the pending queue.|EG|—|
|`mac-autopilot/release-events-sync.sh:47`|`retry_due`|Checks whether the scheduled retry time has arrived.|EG|—|
|`mac-autopilot/release-events-sync.sh:59`|`clear_retry`|Removes retry state after successful delivery.|EG|—|
|`mac-autopilot/release-events-sync.sh:64`|`schedule_retry`|Records the next retry time and reason for a failed event.|EG|—|
|`mac-autopilot/release-events-sync.sh:109`|`deliver`|Sends one queued release event to its destination.|EG|—|
|`mac-autopilot/release-events-sync.sh:120`|`process_event`|Validates and delivers one event, then updates its retry state.|EG|—|
|`mac-autopilot/release-events-sync.sh:146`|`main`|Processes pending release events from the command-line entry point.|EG|—|
|`mac-autopilot/release_train.sh:19`|`log`|Writes one timestamped release-train log entry.|EG|—|
|`mac-autopilot/release_train.sh:20`|`alert`|Writes a timestamped release-train alert to the alert log.|EG|—|
|`mac-autopilot/release_train.sh:21`|`state_set`|Stores the release-train state for one issue.|EG|—|
|`mac-autopilot/release_train.sh:27`|`state_set_waiting`|Marks an issue as waiting for release.|EG|—|
|`mac-autopilot/release_train.sh:31`|`state_set_pending_issues`|Stores the issue IDs selected for the next release pass.|EG|—|
|`mac-autopilot/release_train.sh:40`|`selector_pending_issue_ids`|Selects issue IDs that are eligible for release.|EG|—|
|`mac-autopilot/release_train.sh:44`|`remote`|Runs one SSH command on the configured deployment host.|EG|—|
|`mac-autopilot/release_train.sh:46`|`rerun_flaky_postsubmit`|Retries the latest failed post-submit run when no newer run is queued.|EG|—|
|`mac-autopilot/release_train.sh:59`|`delegate_release`|Delegates release selection and execution to the issue pipeline.|EG|—|
|`mac-autopilot/release_train.sh:67`|`record_hotpatch_blockers`|Records issues that prevent the hotpatch release from proceeding.|EG|—|
|`mac-autopilot/release_train.sh:80`|`main`|Runs the release-train command-line entry point.|EG|—|
|`mypc-release.sh:7`|`flush_timestamp_log_writer`|Flushes buffered timestamped log lines before process exit.|EG+F(host,compose)|—|
|`mypc-release.sh:17`|`usage`|Provides the usage used by the release workflow.|EG+F(host,compose)|—|
|`mypc-release.sh:102`|`resolve_anchor`|Resolves the release anchor used to determine candidate changes.|EG+F(host,compose)|—|
|`mypc-release.sh:151`|`ensure_source_issue_label`|Ensures the source issue has the label required by the release queue.|EG+F(host,compose)|—|
|`mypc-release.sh:175`|`production_deployed_sha`|Reads the SHA recorded for the latest production deployment.|EG+F(host,compose)|—|
|`mypc-release.sh:257`|`export_run_release_env`|Exports configuration and state required by the release runner.|EG+F(host,compose)|—|
|`mypc-release.sh:290`|`supersede_anchor_state`|Marks an older release anchor as superseded.|EG+F(host,compose)|—|
|`mypc-release.sh:303`|`ensure_anchor_state`|Creates or validates the current release-anchor record.|EG+F(host,compose)|—|
|`mypc-release.sh:408`|`release_mypc_lock_on_exit`|Releases the deployment lock when the wrapper exits.|EG+F(host,compose)|—|
|`pipeline-system-deliver.mjs:19`|`git`|Provides the git used by the release workflow.|PH|—|
|`pipeline-system-deliver.mjs:28`|`changedPaths`|Provides the changedPaths used by the release workflow.|PH|—|
|`pipeline-system-deliver.mjs:35`|`applyPathGroup`|Provides the applyPathGroup used by the release workflow.|PH|—|
|`pipeline-system-deliver.mjs:51`|`isAncestor`|Provides the isAncestor used by the release workflow.|PH|—|
|`pipeline-system-deliver.mjs:55`|`sourceAlreadyOnMain`|Provides the sourceAlreadyOnMain used by the release workflow.|PH|—|
|`pipeline-system-deliver.mjs:64`|`lessonDeliveryPaths`|Provides the lessonDeliveryPaths used by the release workflow.|PH|—|
|`pipeline-system-deliver.mjs:72`|`validatePipelineSystemSource`|Provides the validatePipelineSystemSource used by the release workflow.|PH|—|
|`pipeline-system-deliver.mjs:95`|`checkPipelineSystemSource`|Provides the checkPipelineSystemSource used by the release workflow.|PH|—|
|`pipeline-system-deliver.mjs:102`|`rebaseOntoLatest`|Provides the rebaseOntoLatest used by the release workflow.|PH|—|
|`pipeline-system-deliver.mjs:117`|`preflightAndPush`|Provides the preflightAndPush used by the release workflow.|PH|—|
|`pipeline-system-deliver.mjs:143`|`deliverPipelineSystemIssue`|Provides the deliverPipelineSystemIssue used by the release workflow.|PH|—|
|`post-deploy-dryrun.sh:20`|`pg`|Runs a PostgreSQL command in the configured database container.|EG+F(host,compose)|—|
|`restore-during-release.sh:14`|`md`|Computes an MD5 digest from one file.|PH+F(migration,rollback)|—|
|`restore-during-release.sh:15`|`md_skill`|Computes an MD5 digest from normalized skill text.|PH+F(migration,rollback)|—|
|`restore-during-release.sh:17`|`read_md`|Reads the stored file digest list.|PH+F(migration,rollback)|—|
|`restore-during-release.sh:21`|`save`|Writes the new rollback-state record after validation.|PH+F(migration,rollback)|—|
|`restore-during-release.sh:27`|`write_checked`|Writes a temporary file, verifies its contents, then renames it into place.|PH+F(migration,rollback)|—|
|`restore-during-release.sh:32`|`hash`|Computes a normalized or raw content digest.|PH+F(migration,rollback)|—|
|`restore-during-release.sh:42`|`known_version`|Checks whether a file digest matches a known version.|PH+F(migration,rollback)|—|
|`restore-during-release.sh:52`|`add_container`|Adds a container to the drift check when its file state is unknown.|PH+F(migration,rollback)|—|

### Runner-called command scripts

| File | `run-release.sh` call sites | Purpose | Class | Slice | Migration proof |
| --- | --- | --- | --- | --- | --- |
|`fruit-chain-unaccepted-drift.sh`|`2225`|Filters Fruit hook and skill drift against accepted baselines and live image revisions.|PH+F(migration,runtime,repository)|S8|Feed matching drift rows, Git history, and fake SSH image revisions. Compare retained rows and exit status.|
|`fruit-runtime-coverage.sh`|`2229`|Checks mapped Fruit employee containers for the hook and runtime skill at their active home.|PH+F(fleet,migration,runtime)|S8|Feed identical employee targets and Docker or SSH results. Compare coverage rows and exit status.|
|`retain-release-image-tags.sh`|`2496, 2497`|Removes old local release tags while retaining requested, recent, and container-used tags.|EG+F(images)|S3|Feed the same image inventory, container image IDs, and retained refs. Compare kept refs and removal calls.|
|`timestamp-log-lines.sh`|`3648, 3963, 4959, 7026`|Prefixes each input line with a UTC timestamp.|EG|S1|Feed identical lines, normalize timestamp prefixes, and compare the prefixed payload lines.|
|`verify-open-webui-wrapper.sh`|`6886`|Confirms the container wrapper matches the candidate file and bind mount source.|PH|S8|Use the same candidate file and fake Docker responses. Compare the match or refusal result, exit code, and diagnostics.|

## Current engine/release implementation map

| File | Lines | Function names or responsibility | Vecta match |
| --- | ---: | --- | --- |
| runner.sh | 37 | release_config_value and release_runner_load_config read configured string fields. | release_config_value |
| delivery.sh | 18 | remote and remote_up run SSH and retry one transport drop. | remote and remote_up |
| drift-filter.sh | 69 | release_filter_drift accepts known hook and skill drift rows. | Partial: release_drift_preflight filters live drift; this module owns the reusable row filter. |
| images.sh | 11 | image_inputs_changed_in_release and expected_image_id read image selection inputs. | Exact matches. |
| loss-probe.sh | 65 | release_loss_probe_deployments and release_run_loss_probe check live deployment drift. | Partial overlap with release_drift_preflight; Vecta keeps its release-specific probe sequence. |
| post-deploy.sh | 22 | Migration SQL and backup wrappers call the engine migration module. | Partial phase wrappers; see S4 rows. |
| rollback.sh | 88 | Rollback hash, remote, check, and restore helpers. | No equivalent; Vecta rolls back Compose services and product state. |
| channel.sh | 365 | Release-channel storage, resolution, promotion, and guarded rollback. | No corresponding Vecta runner capability. |

The channel functions are engine-owned functionality with no corresponding Vecta runner function. The function rows name full and partial counterparts by file and line; other engine helpers are independent capabilities.

## Slice plan

Each function is assigned to one slice in the tables above. This makes each slice function list complete without repeating names below. Prove each moved slice by running both runners with the same synthetic release.json, fake GitHub responses, fake SSH and Docker responses, and a fixed clock. Normalize timestamps and log wording, then compare the ordered dry-run plan: selected SHA, image refs, Compose files, service order, hook calls, migration SQL, rollback actions, and state updates.

| Slice | Function set | Equivalence proof | Estimated moved lines |
| --- | --- | --- | ---: |
| 1. Config and transport | S1 function table (33 functions). | Compare loaded config, SSH command sequence, retry outcome, image lookup, and normalized plan header. | 300–500 |
| 2. Admission | S2 function table (42 functions). | Use fixtures for missing dependencies, unsafe migrations, failed preflight, and candidate rejection; compare decision and refusal reason. | 800–1,200 |
| 3. Candidate and drift planning | S3 function table (53 functions). | Give both runners the same image contract, prior image state, carried-drift registry, and Compose diff; compare chosen images and staged files. | 1,000–1,500 |
| 4. Migration plan and product hooks | S4 function table (89 functions). | Use the same migration journal and synthetic hook responses; compare migration SQL, phase order, and hook arguments. | 1,000–1,500 |
| 5. Apply and readback | S5 function table (68 functions). | Fake SSH and Docker responses for each Compose project; compare ordered up, health, readback, and cleanup actions. | 1,500–2,000 |
| 6. Acceptance and close | S6 function table (93 functions). | Supply identical acceptance reports and issue states; compare evidence records, hold decisions, comments, labels, and close candidates. | 1,300–1,800 |
| 7. Rollback and reconciliation | S7 function table (47 functions). | Use identical saved Compose sources and prior image IDs; compare rollback commands, refusal cases, and resulting state. | 900–1,300 |
| 8. Adjacent tools | S8 function table (71 functions). | Run each declared Vecta hook and each unchanged standalone tool with synthetic input. Compare output and exit status. | 0 runner lines; hooks stay in Vecta |
| 9. Runner switch | No function rows; change .release.runner only after S1–S8 comparisons pass. | Run a complete synthetic dry-run through the engine entrypoint and prove the station no longer invokes the Vecta monolith. | 50–100 |

The estimates count code moved into engine/release/, not the current Vecta source ranges. Hook bodies that stay in Vecta are excluded. The runner switch is the completion condition. Disable the old entrypoint and add the Vecta no-pipeline guard in the final slice.

## Prior art

[Martin Fowler, Strangler Fig](https://martinfowler.com/bliki/StranglerFigApplication.html) describes replacing a legacy system in small working parts. This plan compares each part through a dry-run plan and keeps the runner pointer as the final switch.

## Procedural release files without named functions

The five runner-called command scripts have file-level ownership rows in S8. The remaining adjacent command script has no named functions:
- `release-fleet-actual.sh`
