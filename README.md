<h1>
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/assets/logotype-dark.svg">
    <img src="docs/assets/logotype-light.svg" alt="Jit" width="160">
  </picture>
</h1>

A free, lightweight, native Git client for macOS. Visualize your Git history, review changes,
and manage branches in a familiar Mac interface.

**~11 MB · Open source · Git included · No account or telemetry**

**[Download Jit](https://github.com/ashkanRmk/jit/releases)** · **[Website](https://ashkanrmk.github.io/jit/)**

Requires **macOS 26 or later** and a Mac with **Apple silicon (M1 or newer)**.
Jit is currently available as an early test build.

## Quick Start

1. [Download the newest test build](https://github.com/ashkanRmk/jit/releases) — choose the `Jit-<version>.dmg` asset.
2. Open the DMG, drag Jit into Applications, and launch it.
3. Open or clone a repository and explore its visual commit graph.

Git is already included. If macOS blocks the first launch, see [installation instructions](#download-and-install).

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="site/assets/shots/graph-dark.webp">
  <img src="site/assets/shots/graph-light.webp" width="1000" alt="Jit showing the commit graph of a repository with feature branches merging into main, the branch sidebar on the left and the selected commit's details on the right.">
</picture>

| Working copy | Side-by-side diff |
|---|---|
| <picture><source media="(prefers-color-scheme: dark)" srcset="site/assets/shots/wip-dark.webp"><img src="site/assets/shots/wip-light.webp" alt="Uncommitted changes at the top of the graph, with unstaged and staged files and the commit summary and description fields."></picture> | <picture><source media="(prefers-color-scheme: dark)" srcset="site/assets/shots/diff-dark.webp"><img src="site/assets/shots/diff-light.webp" alt="A side-by-side diff of a Swift file with added and removed lines highlighted, next to the commit's author and changed files."></picture> |

## Why choose Jit?

- **Built for Mac.** A native app with familiar controls, light and dark themes, and an adjustable workspace.
- **Lightweight.** A download of about 11 MB, with Git included and no extra tools to install.
- **Free and open source.** No subscription, paid tier, or Jit account required.
- **Private.** No telemetry or analytics. Your repositories stay on your Mac and the Git services you use.

Jit focuses on working with Git: commits, branches, changes, and recovery. Pull-request reviews and
CI dashboards remain on your Git hosting service.

## Main features

- **Understand your history.** Explore a visual commit graph, search commits, view file history, and
  compare changes.
- **Review and commit changes.** Read side-by-side diffs and choose exactly which files or lines to
  include in a commit.
- **Manage branches and sync.** Clone repositories, fetch, pull, push, merge, rebase, stash changes,
  and clean up old branches.
- **Resolve conflicts and recover work.** Use a visual conflict resolver, find lost commits, and
  review resets before applying them.
- **Work on branches in separate folders.** Create and manage worktrees from the sidebar, open each
  checkout in a tab, and move, lock, or safely remove it. Missing registrations can be pruned. See the
  [worktree guide](docs/features/worktrees.md) and [0.1.9 release notes](docs/releases/v0.1.9.md).
- **Keep projects and accounts organized.** Open repositories in tabs, manage tags, and switch between
  work and personal profiles. Connect to GitHub and GitLab using SSH keys or personal access tokens.

## Download and install

1. Open [GitHub Releases](https://github.com/ashkanRmk/jit/releases) and choose the newest test build.
2. Under **Assets**, download the file named **Jit-&lt;version&gt;.dmg**.
3. Open the downloaded file and drag **Jit** into **Applications**.
4. Open **Jit** from Applications, then open an existing repository or clone one to get started.

**If macOS blocks the first launch:** Jit is not yet notarized by Apple. Click **Done** on the warning,
then go to **System Settings → Privacy & Security → Open Anyway** and confirm that you want to open Jit.

### Updating

**Upgrading from 0.1.7 or earlier?** Jit 0.1.9 introduces a new update signing key.
Download and verify the DMG from GitHub Releases, quit Jit, and replace it in Applications.
After this one-time manual upgrade, future signed updates can install in the app.
See the [key migration instructions](docs/releases/v0.1.9.md).

Open the bell icon in Jit to read **What's New**. The changelog refreshes when its cached notes are
missing or a day old. To check immediately, choose **Check for Updates**. When an update is available,
choose **Install and Restart**. You can enable automatic updates in **Settings → General**.

To upgrade from **0.1.2 or earlier**, install **0.1.3 or newer** from the release DMG.
Jit verifies the release signature and the disk image before installing future updates. See the
[release guide](docs/release.md#publishing-owner-approval-required) for verifying the manual download.

## License

Jit is free and open source under the [MIT License](LICENSE).
Bundled Git is licensed separately under the GNU GPL v2; see **Help → Acknowledgements** in the app.
