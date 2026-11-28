# Website Linux image synchronization

GitHub pushes to main and Linux image release changes trigger this synchronization. The hourly run reconciles missed events, including releases published using GITHUB_TOKEN. An operator can also dispatch the workflow.

Expose the loopback service through the website's HTTPS reverse proxy at the exact path /api/v1/distribution/linux-image-sync. Forward only GET and POST on that path, preserve Authorization, and disable proxy caching. Run one service instance as the website's unprivileged distribution user. Bind the same dedicated random token as FLOE_WEBSITE_VM_SYNC_TOKEN in the service environment and GitHub Actions Secrets.

Run `python3 sync_service.py --port PORT --staging STAGING_DIR --importer IMPORTER` with absolute paths to a private staging directory and an executable adapter for the website's distribution store. The adapter receives two arguments, the verified asset JSON path followed by the archive path. The JSON uses the same asset fields as the public distribution index. The adapter must commit the archive and index entry through the website's distribution write path before reporting success. Re-importing the same asset must preserve existing entries. Temporary staging paths are removed when the adapter exits.

The service retrieves the public pins from the main branch, verifies release metadata and archive size, SHA-256 and SHA-512, and checks the public index before reporting success. Assets already confirmed in the index are skipped. The API accepts an empty POST to request synchronization and an authenticated GET for status.
