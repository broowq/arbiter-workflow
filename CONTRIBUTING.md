# Contributing to Arbiter Workflow

Use Swift 5.9 or later and run these checks from the package root.

```sh
swift build
swift test
bash Tests/CLI/smoke.sh "$(swift build --show-bin-path)/arbiter-workflow"
```

Include the smallest synthetic plan that shows the behavior. For scheduling changes, test reordered input and two scopes sharing local task names. For checkpoint changes, test the previous format, an interrupted attempt, a repeated receipt and a corrupt file. Explain any format migration in the architecture notes.

Keep the library independent of UI frameworks and application state. Neither CLI command may spawn a task process, access a service, write the input or search for credentials. Keep examples and fixtures free of real project names, paths and logs.

Identify code origins and any additional license requirements in your change description. Only contribute material you have permission to share. For a sensitive issue, follow [the security policy](SECURITY.md).
