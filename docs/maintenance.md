# Setup and maintenance

## Requirements

| | Notes |
|---|---|
| **Windows 10 (2004+) or Windows 11** | Needed for the WSL2 backend |
| **Docker Desktop, WSL2 backend enabled** | Settings -> General -> "Use the WSL 2 based engine". Default on recent installs, but confirm it, below. Developed against 29.7.2 |
| **PowerShell 5.1** | Ships with Windows. PowerShell 7 should work but is untested |
| **A Claude subscription** | Authenticated inside the container, not on the host |
| **~1 GB free disk** | The image is 250 MB; the rest is caches. Project dependencies are extra |
| **Git** | Only to clone this repository; the container has its own |

**Not** required: a WSL2 Linux distribution of your own (Docker Desktop provides one),
Kubernetes, nested virtualisation, or administrator rights once Docker Desktop is
installed.

## Confirm the backend

Docker Desktop can run on WSL2 or on Hyper-V, and it matters beyond preference: the
memory tuning and disk reclamation below are WSL2-only commands that do nothing on
Hyper-V.

```powershell
wsl -l -v      # a "docker-desktop" distro listed = WSL2 backend in use
```

Both backends put containers in a VM, so the isolation argument holds either way. It is
the maintenance advice that assumes WSL2.

## Memory

Sessions default to an 8 GB cap, applied per container rather than as a total. The WSL2
VM takes roughly half your RAM unless `.wslconfig` says otherwise, and all containers
share it. Running several sessions alongside an application stack will exhaust it; use
`agent -MemoryGb 4 -Cpus 2` for parallel work, or raise the VM's allocation.

## Disk space

```powershell
docker system df                  # what is reclaimable
docker image prune                # leftover layers from old rebuilds; keeps vestibule:1
docker builder prune              # build cache; the next rebuild is slower
docker volume ls                  # one home volume per project adds up
wsl --manage <distro> --set-sparse $true   # actually return space to Windows
```

`docker system prune -a` goes further: it also removes `vestibule:1` and every other image
not in use by a running container, so the next `agent` rebuilds it. It keeps volumes.

**Volumes are where your data is.** Each project's home volume holds its login, Claude
history, git identity and Python environment; an `-Isolated` scratch volume holds
whatever you worked on there. `docker volume rm`, `docker volume prune` and
`docker system prune --volumes` delete them. Remove a project's volume only when you are
done with that project.

The WSL2 virtual disk grows and never shrinks on its own. Pruning inside Linux does not
give the space back to the host without that last command.

## Updating

Pull this repository, then rebuild:

```powershell
git pull
agent -Build
```

`agent.ps1` changes apply in a new PowerShell window, or after
`. $PROFILE.CurrentUserAllHosts`, the profile `install.ps1` writes to. A plain
`. $PROFILE` loads a different file. Changes under `image/` need the rebuild.

## What is in this repository

| Path | What |
|---|---|
| `agent.ps1` | Defines `agent`, `Edit-AgentAllowlist`, `Get-AgentSessions` and `New-AgentDevcontainer`; dot-sourced from your profile |
| `install.ps1` | One-time build and profile wiring |
| `verify.ps1` | Checks the built container against what is claimed. Runs after every build |
| `record-session.ps1` | Host-side session recorder, called by the devcontainer path |
| `image/Dockerfile` | The one image. Python, Node, uv, git, ripgrep, tmux, agent CLIs |
| `image/init-firewall.sh` | The egress firewall, applied only under `-Firewall` |
| `image/tmux.conf` | Installed to `/etc/tmux.conf`. Minimal on purpose; layer yours via `~/.tmux.conf` |
| `template/` | Copied into a project as `.devcontainer/` |
| `template/allowlist-groups.txt` | The groups the firewall's first-run menu offers |
| `template/settings/` | Skeleton for `-Settings`: layout, a stub `CLAUDE.md`, `.gitattributes`, and an example `managed-settings.json` that wires hooks |
| `docs/` | Usage reference, mounts, design, this page |
