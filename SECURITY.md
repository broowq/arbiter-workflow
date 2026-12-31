# Security and data handling

The CLI reads one explicit local regular file, up to 16 MiB. It accepts task identifiers and scheduling metadata. It has no command field, subprocess runner, network client or account integration. A dry run starts from an all-queued plan. It never advances an existing checkpoint.

Use local storage you control. Keep the parent directory private, avoid network mounts and give one writer exclusive ownership of each checkpoint. The library stores identifiers and attempt tokens in plain JSON. Never put secrets in identifiers. Checkpoints are trusted application data. Structural checks cannot authenticate their origin, detect a valid older copy or recover an external action that was never recorded.

Before an effect, save the running attempt. On restart, reconcile uncertain work with the system responsible for the effect. Do not retry until you have verified it did not occur. Treat cancellation as a scheduler decision. Stop any external process separately and verify its outcome.

## Reporting a problem

If private vulnerability reporting is enabled, use **Report a vulnerability** in the repository’s Security tab. Otherwise, ask the maintainer for a private channel without sharing sensitive details publicly.

Include the package version, platform, synthetic input, reproducible steps and the expected and observed behavior. Omit private paths, credentials, production checkpoints and personal data. This project has no published support window.
