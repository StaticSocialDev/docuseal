# Isolated DocuSeal development

This Compose file is a draft for testing the fork with fictional data. It is not a production configuration or a backup and recovery solution. Do not run it on a server until the specific server action has been discussed and its capacity and existing services have been reviewed.

The file builds the Dockerfile from the repository, tags the resulting image with `DOCUSEAL_DEV_IMAGE`, connects to the development database, and stores application files in a separate directory. The application port is published only on the server's loopback address, so an SSH tunnel or another explicitly reviewed access method is needed to view it from another computer. Generated development links use `http://localhost:<DOCUSEAL_DEV_PORT>`; an SSH tunnel must use the same local port. These links are for the person using that tunnel, not for email recipients on other devices.

Keep a private Compose environment file and the data directory **outside the Git checkout and Docker build context**. Grant access only to the people who need it. Never commit that file, print a real connection URL, or include real investor information. Required Compose variables are:

| Variable | Purpose |
| --- | --- |
| `DOCUSEAL_DEV_IMAGE` | Versioned image name such as `docuseal-dev:commit-<commit-id>`. Use the tested commit identifier, not a floating `latest` tag. |
| `DOCUSEAL_DEV_DATABASE_URL` | Direct PostgreSQL URL for the dedicated Neon **development** database, with appropriate TLS settings. Verify the target before running: the app runs migrations automatically on production-mode startup. |
| `DOCUSEAL_DEV_SECRET_KEY_BASE` | Stable, randomly generated secret for this development installation. |
| `DOCUSEAL_DEV_ENCRYPTION_SECRET` | Separate, stable development encryption secret. |
| `DOCUSEAL_DEV_DATA_DIR` | Absolute path to a new, dedicated persistent development data directory outside the checkout. Check ownership and available disk space on the host. Compose is configured not to create a missing host directory automatically. On production-mode startup, the image may recursively change this directory's ownership to UID/GID 2000. Never point it at a shared directory, the home directory, or existing application data. |
| `DOCUSEAL_DEV_PORT` | Optional host port, default `13000`; verify it is unused before running. |

Use `docker compose --env-file /absolute/private/path -f deploy/compose.dev.yml config --quiet` to check syntax without displaying the resolved configuration. Compose commands without `--quiet` can expose secrets; avoid copying their output into logs or chat. A successful syntax check does not prove that the database connection, migrations, signing, email, or file recovery work.

This minimal draft does not configure HTTPS or Resend and is not suitable for real investor documents. Configure test email and links separately when the baseline is ready, then verify delivery only to designated test recipients. Production will need its own architecture, secrets, backup and recovery plan, and explicit deployment discussion.

## Isolated production-mode branching tests

The application image uses Rails production mode even when installed for development. Branching is guarded by default in that mode. A disposable, network-isolated staging environment using fictional data can enable the unfinished branching test path only by setting **both** `DOCUSEAL_BRANCHING_TEST_MODE=true` and `DOCUSEAL_BRANCHING_ISOLATED_PRODUCTION_TEST=true`. The switches do not themselves verify isolation, and neither is included in this Compose file. Do not set them on an installation containing real documents or recipients; the remaining release and recovery requirements are tracked in the workspace plan.

Fictional browser and API checks have exercised two questionnaire paths. A real email provider, independent-site recovery and production deployment remain unverified. This is not a production release procedure; see [page branching](../docs/page-branching.md) for the current test workflow.
