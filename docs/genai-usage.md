# GenAI usage declaration

Generative AI was used in this project. This page says where, for what, and how
its output was checked. Each member is responsible for their own entry.

## Tools

| Tool | Used for |
|---|---|
| Claude Code (Anthropic) | implementation, review and documentation + research help, described below |
| GitHub Copilot pull request reviewer | automated review comments on pull requests #1, #2, #3, #4 and #6 | enabled on the repository, comments only |

## How Claude Code was used

- **Review of some Pull request:** read the code and the CI logs, check if the code doesn't include any security problem, give an honest feedback
- **Features:** writing the code of the features, mostly the first versions, and then to fix code with the help of the author
- **Documentation:** writing most of the schemas and summary all the research documents that the team wrote.

**What was done by the human:** choosing the scope and the architecture, running
and reading the results on their own machine deciding what to keep, opening the
pull requests and commits, reading the code and fix some parts when needed, do research about how it should be implemented.

**How the output was checked:** nothing was accepted on trust. Alert rules are
covered by `promtool` unit tests that run in CI, the monitoring stack and the
dashboard queries were run against a live cluster, the incident figures come
from the logs and metrics and not from the model, and the build was replayed
from a clean clone. Wrong assumptions found this way (a misleading comment on an
alert, a wrong container name in a runbook query) were fixed and are
recorded in the commit history. Nothing in the repository contains a secret
generated or pasted by a model; secrets are created at deploy time.
