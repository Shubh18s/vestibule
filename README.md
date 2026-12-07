# vestibule

Run coding agents on Windows without giving them your whole machine.

**A coding agent you install normally runs as _you_**: same user account, same
environment variables, same filesystem. It can read the `.env` in every project on your
machine, your `~/.aws` credentials, your SSH keys, your browser cookies. Not because it
is malicious, but because nothing separates its access from yours.

vestibule is a small launcher that runs the agent in a container instead. One project in
reach, nothing else. The agent logs in to Claude as itself rather than as you, so a bad
session cannot replay your identity anywhere.

Why this exists: [I Never Walked Away From My Agent. That Was the Problem.](https://medium.com/@singh18shubhdeep/i-never-walked-away-from-my-agent-that-was-the-problem-3ff2194a3960)

## Quick start

You need Windows 10 (2004+) or 11, [Docker Desktop](https://www.docker.com/products/docker-desktop/)
on its WSL2 backend, and a Claude subscription. Details, and how to check the backend:
[docs/maintenance.md](docs/maintenance.md).

**1. Install.** Adds `agent` to your PowerShell profile, builds the image, and checks it.

```powershell
git clone https://github.com/Shubh18s/vestibule.git
cd vestibule
.\install.ps1
```

**2. Run.** In a new shell, from any project:

```powershell
cd ~\repos\my-project
agent claude
# inside, once per project:  /login
```

That is all. Add `-Firewall` to limit where the session can connect; the first time, it
asks which domains to allow.

## What crosses the boundary

```mermaid
flowchart LR
    subgraph HOST["YOUR MACHINE"]
        direction TB
        P["~/repos/my-project"]
        C["~/.claude/CLAUDE.md"]
        X1["~/.aws and ~/.ssh"]
        X2["every other repository"]
        X3["browser cookies"]
        X4["~/.claude/projects"]
        X5["/var/run/docker.sock"]
    end

    subgraph BOX["CONTAINER"]
        direction TB
        W["/work"]
        H["/home/dev"]
    end

    V[("agent-home-project")]
    U[("uv-cache, shared")]

    P -- "bind, read-write" --> W
    C -- "bind, read-only" --> H
    V -- "volume" --> H
    U -- "volume" --> H

    classDef absent stroke-dasharray:4 3,color:#888,stroke:#999,fill:transparent
    class X1,X2,X3,X4,X5 absent
```

Four connectors, and they are the entire security policy. The dashed items have no
connector at all: nothing has to check them and refuse, because no path to them is ever
built. A **bind** is a window onto your disk, so the agent's edits land in your project
immediately. A **volume** is storage Docker keeps inside its Linux VM, invisible from
Windows. Every session prints its full mount list as it starts, so you can see exactly
what it was given.

## Limits

- **It does not protect the project you mount.** The agent has to edit it, so it can
  damage it. Commit first.
- **It does not stop data leaving.** Egress is open unless you pass `-Firewall`, and even
  then the allowlist filters by address, not by content.
- **A kernel exploit escapes** into Docker's WSL2 VM and reaches other containers, though
  not Windows. On native Linux you get materially less isolation.
- **Credentials you hand it are readable by it.** Anything passed with `-Env`, for one.

Early, and used daily on one machine. Verified on Windows 11, Docker Desktop 29.7.2 and
PowerShell 5.1. No third party has reviewed the security properties. The full threat
model and the reasoning behind each control: **[docs/design.md](docs/design.md)**.

## Everyday use

| Command | What you get |
|---|---|
| `agent` | bash, with this directory at `/work` and full internet |
| `agent claude` | straight into Claude Code |
| `agent -Firewall claude` | only the domains this project allows |
| `agent -Isolated` | an empty scratch volume instead of this directory, and nothing else from your machine |
| `agent -NoNetwork` | no network at all, so no Claude either; for running code |
| `agent -Build` | rebuild the image after updating vestibule, then check it |

Flags go before the command; everything after it goes to the agent, so
`agent claude --resume` works as you would expect. Every flag, the combinations, and
when `agent` refuses to start: **[docs/usage.md](docs/usage.md)**.

### Choosing what the firewall allows

The first `agent -Firewall` in a project asks:

```
No allowlist for my-project yet. Choose what this project may reach.

  [x]  1  Claude Code          api.anthropic.com statsig.anthropic.com
  [x]  2  GitHub               github.com api.github.com codeload.github.com
  [ ]  3  npm                  registry.npmjs.org
  [ ]  4  PyPI                 pypi.org files.pythonhosted.org
  [ ]  5  PyTorch CUDA wheels  download.pytorch.org

Numbers to toggle (e.g. "2 5"), or Enter to keep: 4
Other domains, separated by spaces (Enter for none): huggingface.co
```

The list is saved on your machine, never in the project, where the agent could edit it.
`Edit-AgentAllowlist` opens it; `Edit-AgentAllowlist -Choose` shows the menu again. A
blocked connection hangs rather than failing, so a command that never returns usually
means a domain is missing.

### Bringing your own settings

`-Settings <folder>` carries your `CLAUDE.md`, commands, skills and hooks into every
session, read-only so a session cannot rewrite them. Set `$env:VESTIBULE_SETTINGS` once
instead of passing it. Start from **[template/settings](template/settings/README.md)**.

### Other ways in

- **VS Code:** `New-AgentDevcontainer`, then *Reopen in Container*. Same isolation and
  login, but no firewall; see [template/README.md](template/README.md).
- **Several agents on one project:** tmux and a worktree each, in one container. See
  [docs/parallel-agents.md](docs/parallel-agents.md).
- **Another agent CLI:** `agent -Build -BuildArg "HARNESSES=@anthropic-ai/claude-code opencode-ai"`,
  then `agent opencode`.

## What gets recorded

Every session adds one line to `%LOCALAPPDATA%\vestibule\sessions.jsonl`, outside any
mount: project, command, duration, network posture, exit code, and how many files it
changed.

```
Get-AgentSessions
When        Project       Via          Cmd    Secs Net        Changed Exit
08-26 22:49 myrepo        agent        claude  361 allowlist        4    0
```

It does not record what the agent did inside the session.

## More

| | |
|---|---|
| [docs/usage.md](docs/usage.md) | Every flag, combinations, refusals, credentials, and practical notes |
| [docs/mounts.md](docs/mounts.md) | Every mount, its mode, and where a write ends up |
| [docs/design.md](docs/design.md) | Threat model, the four properties, known limits |
| [docs/maintenance.md](docs/maintenance.md) | Docker Desktop setup, memory, disk space |
| [template/settings](template/settings/README.md) | Your own agent settings, and the outbox |
| [SECURITY.md](SECURITY.md) | Reporting a control that does not do what it says |

## License

MIT
