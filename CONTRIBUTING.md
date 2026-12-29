# Contributing

Start with the [build instructions](README.md) and [workflow](docs/workflow.md). Use English and follow the [code of conduct](CODE_OF_CONDUCT.md).

Use GitHub issues for significant work. Include the outcome, boundaries, acceptance tests and relevant specification links. Group issues by release milestone. Use a short branch such as `fix/scroll-anchor` off main. Keep commits atomic and use imperative Conventional Commits with optional scope, e.g. `test: cover interrupted writes`.

Link the issue in a small PR. Include verification and compatibility impact. Resolve discussions and require passing CI before a maintainer squash-merges. Delete merged branches. Keep main linear with protected checks and no direct or forced pushes. A second human approval is optional for routine work.

Version independently with SemVer. During 0.x, announce breaking changes in minor releases with migration notes. Keep patches compatible. Record user-visible changes in the changelog. Require a reviewed tag, checksums, source, dependency inventory, provenance and human approval before publication.

The website is a repository of its own, [zatrix-web](https://github.com/akiidjk/zatrix-web), here as the submodule `website`. No build needs it. `git submodule update --init` fetches it. When a change makes something on the site wrong, fix it there and then move the submodule to that commit.
