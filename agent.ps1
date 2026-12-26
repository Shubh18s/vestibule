<#
  Contained agent sessions.

  Dot-source from your $PROFILE; install.ps1 does this for you.

  Commands:
      agent                    run a contained session in the current directory
      Get-AgentSessions        read the host-side session record
      New-AgentDevcontainer    add .devcontainer/ to a project, for Ctrl+Shift+P

  Scope comes from the working directory, so there is nothing to configure per
  project. The mount list is the security policy; see README.md.
#>

# Captured at dot-source time so the functions can find image/ and template/
# regardless of what directory they are later called from.
$Global:VestibuleRoot = $PSScriptRoot


# Machine-local state, stored outside this repository.
#
# The record is only evidence if a session cannot edit it. Inside the repository that
# depended on the working directory: running `agent` from the repository itself mounts
# it read-write, log included.
$Global:VestibuleLog = Join-Path $env:LOCALAPPDATA 'vestibule\sessions.jsonl'


function Invoke-Docker {
    <#
      Run docker with $ErrorActionPreference forced to Continue.

      Docker writes ordinary progress to stderr. Under 'Stop', PowerShell turns
      redirected native stderr into a terminating error, so `agent` fails as soon as a
      caller pipes or redirects its output, as a script or CI job does. Every call site
      checks the exit code, so nothing is lost by not throwing here.
    #>
    [CmdletBinding(PositionalBinding = $false)]
    param([Parameter(ValueFromRemainingArguments = $true)] [string[]] $Arguments)

    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { & docker @Arguments } finally { $ErrorActionPreference = $prev }
}


function Invoke-Git {
    <#
      Run git with $ErrorActionPreference forced to Continue, for the same reason as
      Invoke-Docker: `2>$null` does not stop 'Stop' from turning native stderr into a
      terminating error.

      Hit 2026-12-25: `agent` in a repository with no commits yet aborted before launch,
      because `git rev-parse HEAD` on an unborn branch writes "ambiguous argument 'HEAD'"
      to stderr. Callers here only read stdout and treat no output as unknown.

      Named parameters rather than remaining arguments: called directly, tokens such as
      -C and --verify would be offered to PowerShell's own parameter binder first.
    #>
    [CmdletBinding(PositionalBinding = $false)]
    param(
        [Parameter(Mandatory)] [string]   $Path,
        [Parameter(Mandatory)] [string[]] $Arguments
    )

    $prev = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    try { & git -C $Path @Arguments 2>$null } finally { $ErrorActionPreference = $prev }
}


function Write-AgentSessionRecord {
    <#
      Append one session record to the host-side log.

      Shared by both launchers so the path and shape are defined once. `agent` calls it
      after a session ends and can report an outcome. The devcontainer path calls it from
      initializeCommand, which runs on the host before the container starts, so it
      records the start and leaves the outcome fields null; there is no host-side hook
      for a devcontainer ending.
    #>
    [CmdletBinding(PositionalBinding = $false)]
    param(
        [hashtable] $Fields,
        [string]    $MountedPath   # warn if the log would sit inside it
    )

    $dir = Split-Path -Parent $Global:VestibuleLog
    if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }

    # Assert the invariant rather than assume it: a mount containing the log leaves the
    # record no longer independent of the session it describes.
    if ($MountedPath -and $Global:VestibuleLog.StartsWith($MountedPath, 'OrdinalIgnoreCase')) {
        Write-Warning "Session log is inside the mounted path. This session can edit its own record."
    }

    Add-Content -Path $Global:VestibuleLog `
                -Value (([pscustomobject]$Fields) | ConvertTo-Json -Compress) -Encoding utf8
}


function Get-GitWorkingState {
    <#
      Map of path -> two-letter git status code for a working tree.

      Sampled before and after a session so the record can report what that session
      changed. Reading `git status --short` only afterwards answers a different question,
      "what is dirty now", and attributes edits made before the container started to it.
    #>
    [CmdletBinding(PositionalBinding = $false)]
    param([string] $Path)

    $state = @{}
    if (-not $Path -or -not (Test-Path (Join-Path $Path '.git'))) { return $state }

    foreach ($line in @(Invoke-Git -Path $Path -Arguments 'status', '--short')) {
        # Format is XY<space>PATH. A rename reads "old -> new" and is kept as one entry.
        if ($line.Length -gt 3) { $state[$line.Substring(3)] = $line.Substring(0, 2) }
    }
    $state
}


function Get-AgentScopeRefusal {
    <#
      Return a reason a directory is too broad to mount, or $null when it is fine.

      Asked before the repo-parent heuristic below, and independently of it: the two
      questions differ. "Does this directory contain repositories" can be answered only
      by looking inside, and comes back clean for a home directory whose repositories sit
      one level deeper, or that holds none at all. "Is this path my home directory" is
      answerable from the path alone and never comes back clean by accident.

      A pure function of its arguments, so verify.ps1 can assert every refusal against
      synthetic paths without creating directories or changing the working directory.
    #>
    [CmdletBinding(PositionalBinding = $false)]
    param(
        [Parameter(Mandatory = $true)] [string] $Path,
        [string] $HomePath = $HOME
    )

    # GetFullPath resolves . and .. and normalises separators; the trim collapses
    # 'C:\Users\' and 'C:\Users' to one string. Comparisons are ordinal case-insensitive:
    # Windows paths ignore case, and culture-aware casing would let a Turkish locale
    # answer a security check differently.
    $p = [System.IO.Path]::GetFullPath($Path).TrimEnd('\')
    $h = if ($HomePath) { [System.IO.Path]::GetFullPath($HomePath).TrimEnd('\') } else { '' }

    $isAtOrUnder = {
        param($child, $parent)
        $child -ieq $parent -or
        $child.StartsWith($parent + '\', [System.StringComparison]::OrdinalIgnoreCase)
    }

    # A drive root, or the root of a UNC share. 'C:' is what the trim leaves of 'C:\'.
    if ($p -match '^[A-Za-z]:$' -or $p -match '^\\\\[^\\]+\\[^\\]+$') {
        return "$Path is a drive root. Mounting it would hand over the whole drive."
    }

    if ($h) {
        # Home itself, or anything above it: C:\Users\you, C:\Users, C:\. A containment
        # test rather than a list of names, so it holds whatever the profile directory is
        # called and wherever it has been relocated.
        if (& $isAtOrUnder $h $p) {
            return "$Path is your home directory, or above it. It holds .ssh, .aws and .claude."
        }

        # Credential and configuration stores: the directory itself and anything inside
        # it, since mounting .ssh\keys is no better than mounting .ssh.
        foreach ($name in '.ssh', '.aws', '.claude', '.gnupg', '.azure', '.kube', '.docker', '.config') {
            if (& $isAtOrUnder $p (Join-Path $h $name)) {
                return "$Path is inside $name, which holds credentials."
            }
        }

        # Broad personal-data roots, the root only. Keeping a repository in Documents is
        # ordinary, and Documents\my-project is as narrow as any path.
        foreach ($name in 'Documents', 'Desktop', 'Downloads', 'OneDrive') {
            if ($p -ieq (Join-Path $h $name)) {
                return "$Path is a personal data root rather than a project."
            }
        }
        # 'OneDrive - Contoso', as business tenants name the synced root.
        if ($p -imatch ('^' + [regex]::Escape($h) + '\\OneDrive - [^\\]+$')) {
            return "$Path is a personal data root rather than a project."
        }
    }

    return $null
}


function agent {
    # The entry point, and deliberately a plain function with no param block. An
    # advanced function hands every token that looks like a parameter name to the
    # binder, wherever it sits, and the binder matches it by prefix against every
    # parameter, the common ones included. Harness flags were read as the launcher's:
    # in `agent bash -c 'echo hi'` the -c matched -Cpus, -ContextDir and -Command and
    # failed as ambiguous, and -p is a unique prefix of the common -PipelineVariable,
    # so in `agent claude -p "a prompt"` the prompt went to that parameter rather than
    # to claude.
    #
    # A plain function receives its tokens untouched in $args. Split-AgentArgs takes
    # the launcher's flags from the front and leaves the rest as the command, and the
    # hashtable splat binds by exact name and never re-reads a value as a flag.
    $params = Split-AgentArgs -Arguments $args
    Start-AgentSession @params
}


function Split-AgentArgs {
    <#
      Split agent's arguments into the launcher's flags and the command, returned as a
      hashtable for Start-AgentSession to splat.

      The split is at the first token that is not a flag. Everything before it is the
      launcher's; everything from it on is the command, passed through untouched. A
      flag the launcher does not know is an error rather than the start of the command:
      otherwise `agent -NoNetworl` would run '-NoNetworl' as the command under the
      default posture, and a flag that selects a posture must not fail by silently
      applying a different one.

      Names match in full, case-insensitively. No prefix matching: guessing which flag
      was meant is the defect this replaces.

      Pure apart from reading Start-AgentSession's parameter list, so verify.ps1 runs a
      table through it without docker.
    #>
    [CmdletBinding(PositionalBinding = $false)]
    param([object[]] $Arguments = @())

    $known    = Get-AgentFlagTable
    $flagList = ($known.Keys | Sort-Object | ForEach-Object { "-$_" }) -join ' '

    $params = @{}
    $i = 0
    while ($i -lt $Arguments.Count) {
        $a = $Arguments[$i]
        if (-not ($a -is [string] -and $a.StartsWith('-'))) { break }

        # -Name:value is PowerShell's explicit form: the only way to switch a flag off,
        # and how a script sets one from a condition, as in -Isolated:$scratch. A plain
        # function may receive it as '-Name:' followed by the value, or as one string,
        # so both are read.
        $name   = $a.Substring(1)
        $colon  = $name.IndexOf(':')
        $inline = $null
        if ($colon -ge 0) {
            if ($colon -lt $name.Length - 1) { $inline = $name.Substring($colon + 1) }
            $name = $name.Substring(0, $colon)
        }

        $p = $known[$name]
        if (-not $p) {
            throw ("Unknown flag '$a'. Nothing was started.`n" +
                   "Flags for agent: $flagList`n" +
                   "Flags for the harness go after it: agent claude --resume")
        }
        $isSwitch = $p.ParameterType -eq [System.Management.Automation.SwitchParameter]
        if ($isSwitch -and $colon -lt 0) {
            $params[$p.Name] = $true
            $i++
            continue
        }

        if ($null -ne $inline) {
            $v = $inline
            $step = 1
        }
        else {
            if ($i + 1 -ge $Arguments.Count) { throw "$a needs a value. Nothing was started." }
            $v = $Arguments[$i + 1]
            $step = 2
            # A value that looks like a flag is refused unless the colon form said
            # plainly that it is a value: -Settings:-odd is accepted.
            if ($colon -lt 0 -and $v -is [string] -and $v.StartsWith('-')) {
                throw "$a needs a value, but the next argument is the flag '$v'. Nothing was started."
            }
        }

        if ($isSwitch) {
            if ($v -is [bool] -or $v -is [System.Management.Automation.SwitchParameter]) {
                $params[$p.Name] = [bool]$v
            }
            elseif ($v -is [string] -and $v -in @('true', 'false')) {
                $params[$p.Name] = $v -eq 'true'
            }
            else {
                throw "-$($p.Name): takes `$true or `$false, not '$v'. Nothing was started."
            }
            $i += $step
            continue
        }
        if ($p.ParameterType.IsArray) {
            # Repeatable, and a comma list counts as several: -Env A=1,B=2 -Env C=3
            if ($params.ContainsKey($p.Name)) { $params[$p.Name] = @($params[$p.Name]) + @($v) }
            else                              { $params[$p.Name] = @($v) }
        }
        elseif ($params.ContainsKey($p.Name)) {
            throw "$a was given twice. Nothing was started."
        }
        else {
            $params[$p.Name] = $v
        }
        $i += $step
    }

    $command = @()
    if ($i -lt $Arguments.Count) { $command = @($Arguments[$i..($Arguments.Count - 1)]) }

    # A launcher flag after the command used to bind to the launcher wherever it stood.
    # Passed through now, `agent claude -Isolated` would start a session that is not
    # isolated and leave the harness to object, or not. Refused for the three posture
    # flags only, so moving to the split cannot silently change anyone's posture. The
    # other launcher names pass through, since a harness argument may share one, as in
    # `agent git commit -m -build`, and misplaced they fail loudly in the harness.
    $posture = 'Isolated', 'NoNetwork', 'Firewall'
    foreach ($t in $command) {
        if ($t -is [string] -and $t -match '^-([A-Za-z]+)(:.*)?$' -and $Matches[1] -in $posture) {
            throw ("'$t' comes after the command, so it would go to $($command[0]) " +
                   "rather than to agent. Nothing was started.`n" +
                   "Put agent's flags first: agent $t $($command[0]) ...")
        }
    }

    if ($command.Count -gt 0) { $params['Command'] = [string[]]$command }
    $params
}


function Get-AgentFlagTable {
    # Start-AgentSession's own parameter list, keyed by name, case-insensitively, so a
    # flag added there is accepted by Split-AgentArgs with nothing else to update.
    #
    # No tab completion is registered for agent's flags. Verified live 2026-12-04:
    # Windows PowerShell 5.1 never consults a -Native argument completer for a function,
    # and a plain function has no parameters of its own to complete.
    $common = @([System.Management.Automation.PSCmdlet]::CommonParameters) +
              @([System.Management.Automation.PSCmdlet]::OptionalCommonParameters)
    $known = @{}
    foreach ($p in (Get-Command Start-AgentSession).Parameters.Values) {
        if ($p.Name -eq 'Command' -or $p.Name -in $common) { continue }
        $known[$p.Name] = $p
    }
    $known
}


function ConvertTo-ShellWord {
    <#
      Quote one word for a POSIX shell, as Python's shlex.quote does: bare when every
      character is safe, otherwise in single quotes.

      An embedded single quote is written '\'' rather than shlex's '"'"'. The result
      travels to docker.exe inside one argument, and Windows PowerShell 5.1 does not
      escape a double quote inside a native argument, so a double quote added here
      would break the argument it was meant to protect.
    #>
    param([string] $Word)
    # \z, not $: in .NET, $ also matches before a final newline, which would pass
    # "foo<LF>" through bare and end the bash -c command line early.
    if ($Word -cmatch '^[A-Za-z0-9_@%+=:,./-]+\z') { return $Word }
    "'" + $Word.Replace("'", "'\''") + "'"
}


function ConvertTo-AgentPorts {
    <#
      The ports -Publish names, as integers in the order given. Each value may be a
      comma list, and spaces around an entry are ignored.

      Refused: anything outside 1-65535, a leading zero, a host:container pair and a
      repeat. init-firewall.sh applies the same pattern and stops on a mismatch, so
      what is refused here could not have started anyway; refusing it here says why
      before a container exists.

      Pure, so verify.ps1 runs a table through it without docker. Callers wrap the
      result in @(), since a single port comes back as a scalar.
    #>
    param([string[]] $Value)
    $ports = @()
    foreach ($v in $Value) {
        foreach ($t in ("$v" -split ',')) {
            $s = $t.Trim()
            # Checked as text before the cast: [int] would accept '08765' and '+80'.
            if ($s -cnotmatch '^[1-9][0-9]{0,4}\z' -or [int]$s -gt 65535) {
                throw ("-Publish takes ports from 1 to 65535, the same on both sides. " +
                       "Got: '$t'. Nothing was started.")
            }
            $n = [int]$s
            if ($ports -contains $n) { throw "-Publish lists port $n twice. Nothing was started." }
            $ports += $n
        }
    }
    $ports
}


function Get-AgentAllowlistKey {
    <#
      The file name of a project's allowlist: the folder name, so a person can
      find it, and a hash of the full path, so two repositories both called `api` do not
      share one. The home volume keys on the folder name alone and does collide; this
      does not inherit that. Lowercased first, since Windows paths are not case-sensitive.

      Pure, so verify.ps1 checks it.
    #>
    param([Parameter(Mandatory = $true)] [string] $Path)
    $full = [System.IO.Path]::GetFullPath($Path).TrimEnd('\', '/').ToLowerInvariant()
    $sha  = [System.Security.Cryptography.SHA256]::Create()
    try   { $hash = $sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($full)) }
    finally { $sha.Dispose() }
    $hex  = -join ($hash[0..3] | ForEach-Object { $_.ToString('x2') })
    $leaf = (Split-Path -Leaf $full) -replace '[^a-zA-Z0-9_.-]', '-'
    "$leaf-$hex"
}


function ConvertFrom-AgentAllowlist {
    <#
      The domains in an allowlist file's text: everything after '#' dropped, whitespace
      removed, blank lines skipped, as init-firewall.sh reads them. Lowercased and
      deduplicated.

      An entry that is not a plain domain name is an error naming its line. The mounted
      copy is written from this list, so what was checked here and what the firewall
      reads are the same strings. Without the check, whitespace .NET strips and bash
      keeps, such as a no-break space, could make them differ.

      Pure, so verify.ps1 checks it.
    #>
    param([AllowNull()] [AllowEmptyString()] [string] $Text)
    $label = '^[a-z0-9]([a-z0-9-]*[a-z0-9])?$'
    $n = 0
    # @() around the loop: with no domains it yields nothing, and @($null) would be a
    # one-element list holding $null, read later as a domain to accept.
    $domains = @(foreach ($line in ("$Text" -split "`r?`n")) {
        $n++
        $d = (($line -replace '#.*$', '') -replace '\s', '').ToLowerInvariant()
        if (-not $d) { continue }
        foreach ($part in $d.Split('.')) {
            if ($part -notmatch $label) { throw "Line ${n} is not a domain name: '$($line.Trim())'" }
        }
        $d
    })
    # Emitted one by one, so callers collect it with @(). A leading comma here would
    # emit the list as one object, and @() around that nests it.
    $domains | Sort-Object -Unique
}

function Resolve-AgentAllowlist {
    <#
      The allowlist a -Firewall session enforces. It lives on this machine only, under
      %LOCALAPPDATA%\vestibule\allowlists, one file per project path, and never in the
      project: everything in the project is writable by the agent the list constrains.
      An earlier design kept a copy in the project as a proposal and asked before
      adopting a change; that still left the agent writing the text a person was asked
      to approve. Nothing the agent writes reaches this file.

      Returns Source, the file a person edits (Edit-AgentAllowlist opens it), Enforced,
      the copy that is mounted, or $null when the list has no domains, and Count.
      The mounted copy is regenerated each launch from the parsed list, LF and no BOM,
      so an editor's CRLF or byte-order mark never reaches init-firewall.sh, and what was
      validated here is exactly what the firewall reads.

      A line that is not a domain name stops the launch and names its line.

      StoreDir is a parameter so verify.ps1 runs it against a throwaway directory.
    #>
    param(
        [Parameter(Mandatory = $true)] [string] $ProjectPath,
        [Parameter(Mandatory = $true)] [string] $StoreDir
    )
    $key      = Get-AgentAllowlistKey -Path $ProjectPath
    $source   = Join-Path $StoreDir "$key.txt"
    $enforced = Join-Path $StoreDir "enforced\$key.txt"

    $domains = @()
    if (Test-Path -LiteralPath $source -PathType Leaf) {
        try   { $domains = @(ConvertFrom-AgentAllowlist (Get-Content -LiteralPath $source -Raw)) }
        catch { throw "${source}: $($_.Exception.Message)`nNothing was started. Fix it with: Edit-AgentAllowlist" }
    }

    if ($domains.Count -gt 0) {
        New-Item -ItemType Directory -Force -Path (Split-Path $enforced) | Out-Null
        $body = "# Generated by agent from $source. Edit that file, not this one.`n" +
                (($domains -join "`n") + "`n")
        [System.IO.File]::WriteAllText($enforced, $body, (New-Object System.Text.UTF8Encoding($false)))
    }
    elseif (Test-Path -LiteralPath $enforced -PathType Leaf) {
        Remove-Item -LiteralPath $enforced -Force
    }

    [pscustomobject]@{
        Source   = $source
        Enforced = if ($domains.Count -gt 0) { $enforced } else { $null }
        Count    = $domains.Count
    }
}

function ConvertFrom-AgentAllowlistGroups {
    <#
      The groups the first-run menu offers, read from template\allowlist-groups.txt. A
      line '## <name> [on]' or '## <name> [off]' starts a group, and the domains under it
      belong to it until the next. [on] is ticked by default. A domain before any group
      is an error rather than a domain nobody is offered.

      Emits the groups one by one; collect them with @(). Pure, so verify.ps1 checks it.
    #>
    param([AllowNull()] [AllowEmptyString()] [string] $Text)
    $groups  = @()
    $current = $null
    $body    = @()
    $n = 0
    foreach ($line in ("$Text" -split "`r?`n")) {
        $n++
        if ($line -match '^##\s+(.+?)\s+\[(on|off)\]\s*$') {
            if ($current) { $groups += $current }
            $current = [pscustomobject]@{ Name = $Matches[1]; On = ($Matches[2] -eq 'on'); Lines = @() }
            continue
        }
        if (-not (($line -replace '#.*$', '') -replace '\s', '')) { continue }
        if (-not $current) { throw "Line ${n}: a domain before any '## <name> [on|off]' line" }
        $current.Lines += $line
    }
    if ($current) { $groups += $current }
    foreach ($g in $groups) {
        try   { $domains = @(ConvertFrom-AgentAllowlist ($g.Lines -join "`n")) }
        catch { throw "Group '$($g.Name)': $($_.Exception.Message)" }
        [pscustomobject]@{ Name = $g.Name; On = $g.On; Domains = $domains }
    }
}

function Get-AgentAllowlistChoice {
    <#
      Read a saved list back as menu choices, so choosing again starts from it: a group
      is ticked when every one of its domains is present, and any other domain is an
      extra. Pure, so verify.ps1 checks it.
    #>
    param([object[]] $Groups, [string[]] $Domains)
    $on      = @()
    $covered = @()
    foreach ($g in $Groups) {
        $missing = @($g.Domains | Where-Object { $Domains -notcontains $_ })
        if ($g.Domains.Count -gt 0 -and $missing.Count -eq 0) {
            $on      += $g.Name
            $covered += $g.Domains
        }
    }
    [pscustomobject]@{
        Groups = $on
        Extra  = @($Domains | Where-Object { $covered -notcontains $_ })
    }
}

function Select-AgentAllowlist {
    <#
      The menu: tick groups, add domains, and return the choice, as Groups (names) and
      Extra (domains typed). It asks through $Ask, which returns a person's answer to the
      question it is given, and prints through $Say; both are parameters so verify.ps1
      can drive it. A choice that reaches nothing goes back to the menu, and one without
      api.anthropic.com asks first, since Claude cannot run without it.
    #>
    param(
        [Parameter(Mandatory = $true)] [object[]] $Groups,
        [Parameter(Mandatory = $true)] [scriptblock] $Ask,
        [scriptblock] $Say = { param($m) Write-Host $m },
        [string] $Title = 'Choose what this project may reach.',
        [object] $Current
    )
    $on = @{}
    for ($i = 0; $i -lt $Groups.Count; $i++) {
        $on[$i] = if ($Current) { $Current.Groups -contains $Groups[$i].Name } else { [bool] $Groups[$i].On }
    }
    # Not `$keep = if (...) { @() }`: an empty array assigned from a statement arrives as
    # $null, and @($null) later is a one-element list.
    $keep = @()
    if ($Current) { $keep = @($Current.Extra) }
    $width = ($Groups | ForEach-Object { $_.Name.Length } | Measure-Object -Maximum).Maximum

    while ($true) {
        # Groups, until Enter.
        while ($true) {
            & $Say ''
            & $Say $Title
            & $Say ''
            for ($i = 0; $i -lt $Groups.Count; $i++) {
                $box = if ($on[$i]) { '[x]' } else { '[ ]' }
                & $Say ('  {0} {1,2}  {2}  {3}' -f $box, ($i + 1), $Groups[$i].Name.PadRight($width),
                                                   ($Groups[$i].Domains -join ' '))
            }
            & $Say ''
            $answer = "$(& $Ask 'Numbers to toggle (e.g. "2 5"), or Enter to keep')".Trim()
            if (-not $answer) { break }
            $tokens = @($answer -split '[\s,]+' | Where-Object { $_ })
            $bad = @($tokens | Where-Object {
                -not ($_ -match '^\d{1,3}$' -and [int] $_ -ge 1 -and [int] $_ -le $Groups.Count) })
            if ($bad.Count -gt 0) {
                & $Say "Not a number from the list: $($bad -join ' ')"
                continue
            }
            foreach ($t in $tokens) { $on[[int] $t - 1] = -not $on[[int] $t - 1] }
        }

        # Extra domains, until every one typed is a domain name.
        while ($true) {
            $q = if ($keep.Count -gt 0) {
                "Other domains, separated by spaces (Enter keeps: $($keep -join ' '); - for none)"
            } else { 'Other domains, separated by spaces (Enter for none)' }
            $line = "$(& $Ask $q)".Trim()
            if (-not $line) { $extra = $keep; break }
            if ($line -eq '-') { $extra = @(); break }
            $typed = @($line -split '[\s,]+' | Where-Object { $_ })
            $bad = @(foreach ($d in $typed) { try { ConvertFrom-AgentAllowlist $d | Out-Null } catch { $d } })
            if ($bad.Count -eq 0) { $extra = @(ConvertFrom-AgentAllowlist ($typed -join "`n")); break }
            & $Say "Not a domain name: $($bad -join ' ')"
        }
        $keep = $extra

        $chosen = @(for ($i = 0; $i -lt $Groups.Count; $i++) { if ($on[$i]) { $Groups[$i] } })
        $all    = @($chosen | ForEach-Object { $_.Domains }) + @($extra)
        if ($all.Count -eq 0) {
            & $Say 'Nothing chosen, so nothing would be reachable. Choose at least one.'
            continue
        }
        if ($all -notcontains 'api.anthropic.com') {
            $ok = "$(& $Ask 'api.anthropic.com is not included, so Claude cannot reach its API. Save anyway? [y/N]')".Trim()
            if ($ok -notmatch '^(y|yes)$') { continue }
        }
        return [pscustomobject]@{ Groups = @($chosen | ForEach-Object { $_.Name }); Extra = @($extra) }
    }
}

function Format-AgentAllowlist {
    # The saved file: a header, then each chosen group under its name, then the extras.
    # Plain list syntax, so it can be edited by hand afterwards.
    param([object[]] $Groups, [object] $Selection, [string] $ProjectPath)
    $lines = @(
        "# Allowlist for $ProjectPath"
        '# The whole -Firewall policy for this project: nothing else is reachable.'
        '# Edit it by hand, or choose again with: Edit-AgentAllowlist -Choose'
        ''
    )
    foreach ($g in $Groups) {
        if ($Selection.Groups -contains $g.Name) { $lines += @("## $($g.Name)") + $g.Domains + @('') }
    }
    if (@($Selection.Extra).Count -gt 0) { $lines += @('## Added') + @($Selection.Extra) + @('') }
    ($lines -join "`n")
}

function Initialize-AgentAllowlist {
    <#
      Show the menu and save the choice as the project's allowlist; returns its path.
      Used by the first agent -Firewall in a project and by Edit-AgentAllowlist -Choose,
      which starts from what the file already holds. Only ever runs on the host, at a
      terminal, so what a person chooses from is never text the agent wrote. With no
      terminal ($Ask is $null) it refuses.
    #>
    param(
        [Parameter(Mandatory = $true)] [string] $ProjectPath,
        [Parameter(Mandatory = $true)] [string] $StoreDir,
        [scriptblock] $Ask,
        [scriptblock] $Say = { param($m) Write-Host $m },
        [string] $GroupsFile = (Join-Path $Global:VestibuleRoot 'template\allowlist-groups.txt')
    )
    $source = Join-Path $StoreDir "$(Get-AgentAllowlistKey -Path $ProjectPath).txt"
    if (-not $Ask) {
        throw ("This project has no allowlist yet, and there is no terminal to choose one at. " +
               "Nothing was started.`nRun agent -Firewall, or Edit-AgentAllowlist, from a terminal.")
    }
    $groups = @(ConvertFrom-AgentAllowlistGroups (Get-Content -LiteralPath $GroupsFile -Raw))
    $name   = Split-Path -Leaf $ProjectPath
    $current = $null
    $title   = "No allowlist for $name yet. Choose what this project may reach."
    if (Test-Path -LiteralPath $source -PathType Leaf) {
        $saved   = @(ConvertFrom-AgentAllowlist (Get-Content -LiteralPath $source -Raw))
        $current = Get-AgentAllowlistChoice -Groups $groups -Domains $saved
        $title   = "Allowlist for $name. Saving replaces the file, comments included."
    }
    $selection = Select-AgentAllowlist -Groups $groups -Ask $Ask -Say $Say -Title $title -Current $current

    $text = Format-AgentAllowlist -Groups $groups -Selection $selection -ProjectPath $ProjectPath
    New-Item -ItemType Directory -Force -Path $StoreDir | Out-Null
    [System.IO.File]::WriteAllText($source, $text, (New-Object System.Text.UTF8Encoding($false)))
    $count = @(ConvertFrom-AgentAllowlist $text).Count
    & $Say "Saved $count domains to $source"
    & $Say 'Change it any time with Edit-AgentAllowlist, or Edit-AgentAllowlist -Choose.'
    $source
}

function Edit-AgentAllowlist {
    <#
      A project's allowlist. With no list yet, or with -Choose, shows the menu and saves
      the choice. Otherwise opens the file in an editor. The file is named by a hash of
      the project's path, so this is the way to find it. Changes apply at the next
      `agent -Firewall`.
    #>
    [CmdletBinding()]
    param(
        [string] $Path   = $PWD.ProviderPath,
        [switch] $Choose,
        [string] $Editor = 'notepad.exe'
    )
    $ErrorActionPreference = 'Stop'
    $full  = (Resolve-Path -LiteralPath $Path).ProviderPath
    $store = Join-Path $env:LOCALAPPDATA 'vestibule\allowlists'
    $file  = Join-Path $store "$(Get-AgentAllowlistKey -Path $full).txt"
    if ($Choose -or -not (Test-Path -LiteralPath $file -PathType Leaf)) {
        $ask = if ([Console]::IsInputRedirected) { $null } else { { param($q) Read-Host $q } }
        Initialize-AgentAllowlist -ProjectPath $full -StoreDir $store -Ask $ask | Out-Null
        return
    }
    Write-Host "Allowlist for ${full}: $file"
    Start-Process -FilePath $Editor -ArgumentList "`"$file`""
}

function Get-AgentUnwiredHooks {
    <#
      Names the scripts in <settings>\claude\hooks that managed-settings.json beside them
      does not run. A missing or unreadable file wires nothing, so every script is named.
    #>
    param([Parameter(Mandatory)][string] $SettingsRoot)

    $hookDir = Join-Path $SettingsRoot 'claude\hooks'
    if (-not (Test-Path -LiteralPath $hookDir -PathType Container)) { return }
    $scripts = @(Get-ChildItem -LiteralPath $hookDir -File | Where-Object { $_.Extension -ne '.md' })

    $commands = @()
    $managed  = Join-Path $SettingsRoot 'claude\managed-settings.json'
    if (Test-Path -LiteralPath $managed -PathType Leaf) {
        try {
            $json = Get-Content -LiteralPath $managed -Raw -ErrorAction Stop |
                    ConvertFrom-Json -ErrorAction Stop
            if ($json.hooks) {
                $commands = @(foreach ($event in $json.hooks.PSObject.Properties) {
                    foreach ($group in $event.Value) {
                        foreach ($hook in $group.hooks) { $hook.command }
                    }
                })
            }
        }
        catch { $commands = @() }
    }

    foreach ($s in $scripts) {
        # The whole file name after a slash, so gate.sh is not found inside commit-gate.sh.
        $pattern = '/' + [regex]::Escape($s.Name) + '(?![\w.-])'
        if (-not ($commands | Where-Object { $_ -cmatch $pattern })) { $s.Name }
    }
}

function Start-AgentSession {
    # The session itself, reached through `agent`, which decides what is a flag and
    # passes the command as -Command. Called directly, the command goes in -Command too:
    # `Start-AgentSession -Command bash,'-c','echo hi'`. Nothing here takes the leftover
    # arguments, so PowerShell's binder never reads a harness flag as its own.
    #
    # PositionalBinding = $false is required: with it enabled, a bare word such as
    # 'claude' would bind to the first parameter that takes a value and be used as a
    # setting instead of a command. Disabled, a bare word is an error.
    [CmdletBinding(PositionalBinding = $false)]
    param(
        # Mount a scratch volume at /work in place of the current directory, and
        # nothing else from this machine. See the mount list below.
        [switch] $Isolated,
        [switch] $NoNetwork,  # no egress at all; a cloud agent cannot reach its API
        [switch] $Build,
        [switch] $Force,       # override the contains-repositories guard below
        [switch] $SkipVerify,  # skip the post-build check; see the build step below

        # Apply the egress allowlist. Without it the postures are unrestricted egress
        # or none at all, and none at all stops a hosted agent reaching its API.
        #
        # Costs four capabilities, during startup only: NET_ADMIN and NET_RAW for
        # iptables, SETUID and SETGID for the handover to `dev`. no-new-privileges is
        # retained, so the session cannot climb back afterwards. Running the script
        # under sudo instead would mean dropping no-new-privileges for the whole
        # session, a permanent escalation path.
        #
        # The intended replacement is a forward proxy the container has no route
        # around, which needs no capabilities. See BACKLOG.md, item 9.
        [switch] $Firewall,

        # Publish a container port to this machine, so a browser on the host can reach an
        # app served from the session. Repeatable, or a comma list:
        #   agent -Firewall -Publish 8765 claude
        #
        # Always bound to 127.0.0.1, never to your network, and that is not configurable:
        # a LAN bind is a different decision and does not belong behind a flag. Same port
        # on both sides, so the readout, `docker ps` and the firewall rule show one number.
        #
        # Under -Firewall the port is opened for new connections from the host path only,
        # and siblings on the project network stay blocked. Without it the container has
        # no inbound policy, so siblings can reach the port too; the readout says which.
        [string[]] $Publish,

        # docker --build-arg. Mainly HARNESSES, which agent CLIs the image contains:
        #   agent -Build -BuildArg "HARNESSES=@anthropic-ai/claude-code opencode-ai"
        [string[]] $BuildArg,

        # Session environment, NAME=VALUE. Session-scoped by design: env dies with the
        # container, unlike anything written into the home volume.
        #
        # A credential passed here is readable by the agent for the life of the session.
        # Use short-lived, narrowly scoped values; never a general-purpose key.
        #   $c = aws configure export-credentials --profile bedrock-agent | ConvertFrom-Json
        #   agent -Env "AWS_ACCESS_KEY_ID=$($c.AccessKeyId)",
        #              "AWS_SESSION_TOKEN=$($c.SessionToken)" opencode
        [string[]] $Env,

        [int]    $MemoryGb   = 8,
        [int]    $Cpus       = 4,
        [string] $Image      = 'vestibule:1',
        [string] $ContextDir = (Join-Path $Global:VestibuleRoot 'image'),

        # Agent configuration carried into the session read-only; the layout and the
        # harness-namespace rule are in template\settings\README.md. Defaults to
        # $env:VESTIBULE_SETTINGS.
        #
        # The mapping lives in the table below rather than in a manifest inside the
        # settings directory: that directory is mounted into the session, so a manifest
        # there would let an agent extend its own mount list.
        [string] $Settings,

        # Command to run instead of bash, flags included. Named only: agent fills it
        # from everything after its own flags, as in `agent claude --resume`.
        [string[]] $Command
    )

    $ErrorActionPreference = 'Stop'

    if ($Firewall -and $NoNetwork) {
        throw "-Firewall and -NoNetwork are contradictory. Pick one."
    }

    # The allowlist belongs to a project, and an isolated session is not one. With no
    # list there is nothing to allow, not even the agent's own API, so the session
    # could do nothing -Isolated -NoNetwork does not do more plainly.
    if ($Firewall -and $Isolated) {
        throw ("-Firewall -Isolated has no allowlist to apply: lists belong to a project, " +
               "and an isolated session is not one. Use -Isolated, or -Isolated -NoNetwork.")
    }

    foreach ($e in $Env) {
        if ($e -notmatch '^[A-Za-z_][A-Za-z0-9_]*=') {
            throw "-Env entries must be NAME=VALUE. Got: $e"
        }
    }

    # With no network there is no path in, so a published port would be listed in the
    # readout while unreachable.
    $ports = @()
    if ($Publish) {
        if ($NoNetwork) {
            throw "-Publish and -NoNetwork are contradictory: with no network there is no path in. Pick one."
        }
        $ports = @(ConvertTo-AgentPorts -Value $Publish)
    }

    # Docker volume names allow [a-zA-Z0-9_.-] only; fold anything else.
    $project = (Split-Path -Leaf $PWD.Path) -replace '[^a-zA-Z0-9_.-]', '-'
    $homeVol = "agent-home-$project"

    # Refuse a directory that is too broad to hand over at all. Asked before the .git
    # test below rather than inside it: a stray `git init` in a home directory must not
    # make it mountable. Isolated sessions are exempt; they mount nothing from this
    # machine.
    #
    # No -Force override. -Isolated and cd into a single project both remain, so nothing
    # legitimate is blocked, and README.md claims the dangerous mount cannot be
    # constructed rather than that it is discouraged.
    if (-not $Isolated) {
        $refusal = Get-AgentScopeRefusal -Path $PWD.Path
        if ($refusal) {
            throw ("$refusal`n" +
                   "Nothing was started. cd into one project, or -Isolated for a scratch volume.")
        }
    }

    # Checked here rather than at the mount, so a wrong path stops the launch: Docker
    # creates an empty directory for a missing bind source, which looks like success.
    # The scope refusal applies too -- this lands in the home directory the agent reads.
    $settingsRoot = $null
    if (-not $Isolated) {
        $s = if ($Settings) { $Settings } else { $env:VESTIBULE_SETTINGS }
        if ($s) {
            if (-not (Test-Path -PathType Container $s)) {
                throw "Settings directory not found: $s`nNothing was started."
            }
            $settingsRoot = (Resolve-Path -LiteralPath $s).Path
            $sRefusal = Get-AgentScopeRefusal -Path $settingsRoot
            if ($sRefusal) {
                throw ("Settings: $sRefusal`n" +
                       "Nothing was started. Point it at a settings repository.")
            }
        }
    }

    # Refuse a directory that contains repositories rather than being one: running from
    # ~/repos would mount every project it holds. Isolated sessions are exempt.
    # Test-Path on .git catches a normal repo (directory) and a worktree (file) alike.
    if (-not $Isolated -and -not $Force) {
        if (-not (Test-Path (Join-Path $PWD.Path '.git'))) {
            $inner = @(Get-ChildItem -Directory -Force -ErrorAction SilentlyContinue |
                       Where-Object { Test-Path (Join-Path $_.FullName '.git') })
            if ($inner.Count -gt 0) {
                $names = ($inner | Select-Object -First 3 -ExpandProperty Name) -join ', '
                if ($inner.Count -gt 3) { $names += ', ...' }
                throw ("$($PWD.Path) is not a repository, but contains $($inner.Count): $names`n" +
                       "Mounting it would give the agent every project inside.`n" +
                       "cd into one repository, or -Isolated for a scratch volume, or -Force to override.")
            }
        }
    }

    # After every guard, so a refused directory never gets an allowlist, and before the
    # build, so a bad entry does not cost one.
    #
    # Nothing is built in: the list is the whole policy. A project with none gets the
    # menu, and an empty one is refused, since it would start a session that cannot
    # reach even the agent's own API, and hangs rather than fails.
    #
    # ProviderPath, not Path: from a PowerShell drive such as repos:\api, Path is not a
    # filesystem path, and the key is computed from it.
    $allowlist = $null
    $allowInfo = $null
    if ($Firewall) {
        $store  = Join-Path $env:LOCALAPPDATA 'vestibule\allowlists'
        $source = Join-Path $store "$(Get-AgentAllowlistKey -Path $PWD.ProviderPath).txt"
        if (-not (Test-Path -LiteralPath $source -PathType Leaf)) {
            # First -Firewall in this project: choose its list now, at this terminal.
            $ask = if ([Console]::IsInputRedirected) { $null } else { { param($q) Read-Host $q } }
            Initialize-AgentAllowlist -ProjectPath $PWD.ProviderPath -StoreDir $store -Ask $ask | Out-Null
        }
        $allowInfo = Resolve-AgentAllowlist -ProjectPath $PWD.ProviderPath -StoreDir $store
        $allowlist = $allowInfo.Enforced
        if (-not $allowlist) {
            throw ("This project's allowlist lists no domains, and -Firewall allows nothing else, " +
                   "not even the agent's own API. Nothing was started.`n" +
                   "Choose again with: Edit-AgentAllowlist -Choose")
        }
    }

    if ($Build -or $BuildArg -or -not (docker images -q $Image)) {
        Write-Host "Building $Image ..." -ForegroundColor Cyan
        $buildArgs = @('build', '-t', $Image)
        foreach ($a in $BuildArg) { $buildArgs += @('--build-arg', $a) }
        $buildArgs += $ContextDir
        Invoke-Docker @buildArgs
        if ($LASTEXITCODE -ne 0) { throw "Image build failed; not starting a container." }

        # The posture is assembled from strings, so nothing validates it before it is
        # sent; verify.ps1 inspects the resulting container instead, which is what
        # separates a documented control from one that silently does nothing. Run after
        # a build, where the subject of the checks has changed, not before every
        # session. Roughly 19 seconds.
        if (-not $SkipVerify) {
            & (Join-Path $Global:VestibuleRoot 'verify.ps1') -Image $Image
            if ($LASTEXITCODE -ne 0) {
                throw "Image built but failed verification. Fix it, or re-run with -SkipVerify."
            }
        }
    }

    # docker refuses -t when stdin is not a terminal, so scripts and CI need -i alone.
    # Its error names the symptom rather than the cause, which makes it hard to place.
    $tty = if ([Console]::IsInputRedirected) { '-i' } else { '-it' }

    # No mounts in this array. Every -v is assembled in one block below, so the mount
    # list reads in one place. Mounts declared here apply to every posture, including
    # ones they were never reviewed against: -Isolated previously received a home volume,
    # a shared cache and a host bind by this route.
    $dockerArgs = @(
        'run', $tty, '--rm',
        '--name', "agent-$project",
        '--cap-drop=ALL',
        '--security-opt=no-new-privileges',
        "--memory=${MemoryGb}g", "--memory-swap=${MemoryGb}g",
        "--cpus=$Cpus",
        '--pids-limit=512'
    )

    if ($Firewall) {
        # Start as root so the script can write iptables rules without sudo, which
        # no-new-privileges would refuse. setpriv hands the session to `dev` before
        # anything else runs; see the command assembly below.
        $dockerArgs += @('--user', 'root',
                         '--cap-add=NET_ADMIN', '--cap-add=NET_RAW',
                         '--cap-add=SETUID',    '--cap-add=SETGID')
        # Outside /work, where only the read-only mount below can put a file. Set for
        # -Isolated too, where nothing is mounted there, so a file the agent left on the
        # scratch volume is never read either.
        $dockerArgs += @('-e', 'AGENT_ALLOWLIST=/etc/vestibule/allowed-domains.txt')
        # setpriv changes the uid but not the environment. Without this, HOME stays
        # /root from the startup step and tools look for config where `dev` cannot
        # read, surfacing as a permission error on a path nobody configured.
        # init-firewall.sh ignores all three, so setting them early is harmless.
        $dockerArgs += @('-e', 'HOME=/home/dev', '-e', 'USER=dev', '-e', 'LOGNAME=dev')
    }

    # Session environment; validated at the top. Names are echoed so the session's inputs
    # are visible; values are not, since the common case is a credential.
    foreach ($e in $Env) { $dockerArgs += @('-e', $e) }

    # Per-project network. On Docker's default bridge every container can reach every
    # other by IP: there is no name resolution, but an address is enough to scan a
    # sibling and defeat per-project isolation. A user-defined network removes that path
    # and leaves outbound access unchanged. Reaching a service elsewhere is then
    # deliberate:  docker network connect agent-net-<project> ollama
    if ($NoNetwork) {
        $dockerArgs += '--network=none'
    }
    else {
        $net = "agent-net-$project"
        # --filter name= is a substring match, so anchor it or `foo` matches `foo-bar`.
        if (-not (docker network ls --filter "name=^${net}$" --format '{{.Name}}')) {
            docker network create $net | Out-Null
            if ($LASTEXITCODE -ne 0) { throw "Could not create network $net." }
        }
        $dockerArgs += @('--network', $net)
    }

    # ---- inbound ------------------------------------------------------------------
    # A published port is a connector like a mount, pointing the other way: from this
    # machine into the session. Declared here and nowhere else, so the readout below
    # can derive it from the arguments as it does the mounts.
    #
    # 127.0.0.1 always. Docker's bare -p 8765:8765 listens on every interface, which puts
    # an agent-written app on your network.
    foreach ($p in $ports) { $dockerArgs += @('-p', "127.0.0.1:${p}:${p}") }
    # init-firewall.sh opens exactly these, and only from the host path. Without
    # -Firewall nothing reads it, so it is not passed.
    if ($Firewall -and $ports.Count -gt 0) {
        $dockerArgs += @('-e', "AGENT_INBOUND_PORTS=$($ports -join ',')")
    }

    # ---- the mount list ---------------------------------------------------------
    # -Isolated mounts nothing from this machine: no project directory, and equally no
    # login, transcripts or preferences. The cost is a login per isolated session; the
    # gain is a container holding no credential to exfiltrate.
    $dockerArgs += @('-w', '/work')

    if ($Isolated) {
        $dockerArgs += @('-v', "agent-scratch-${project}:/work")
    }
    else {
        # $PWD.Path, never the literal string: `-v "pwd:/work"` is read as a volume
        # name, silently creating an empty volume called `pwd` and mounting that.
        $dockerArgs += @('-v', "$($PWD.Path):/work")
        # Login and transcripts. Per project, so sessions cannot read each other's.
        $dockerArgs += @('-v', "${homeVol}:/home/dev")
        # Shared wheel cache, holding public artifacts only. It crosses project
        # boundaries, which is why isolated sessions do not receive it.
        $dockerArgs += @('-v', 'uv-cache:/home/dev/.cache/uv')

        # Individual paths, never the whole ~/.claude, which holds the host credential
        # and every past project's transcripts.
        if ($settingsRoot) {
            $carried = 0
            # managed-settings.json is what wires the hooks. It goes to /etc rather than
            # ~/.claude/settings.json, which is on the home volume and holds per-project
            # choices such as the model. Managed settings also outrank that file, so a
            # session cannot unwire its own gate by editing it.
            # Verified live 2026-12-26 on 2.1.358: mounted read-only from a Windows bind,
            # with no hooks in the home settings, it blocked a dry-run commit.
            foreach ($m in @(
                @('claude\CLAUDE.md', '/home/dev/.claude/CLAUDE.md'),
                @('claude\commands',  '/home/dev/.claude/commands'),
                @('claude\skills',    '/home/dev/.claude/skills'),
                @('claude\hooks',     '/home/dev/.claude/hooks'),
                @('claude\managed-settings.json', '/etc/claude-code/managed-settings.json'),
                @('tmux.conf',        '/home/dev/.tmux.conf')
            )) {
                $src = Join-Path $settingsRoot $m[0]
                if (Test-Path -LiteralPath $src) {
                    $dockerArgs += @('-v', "${src}:$($m[1]):ro")
                    $carried++
                }
            }
            if ($carried -eq 0) {
                Write-Warning ("$settingsRoot holds none of the paths agent looks for, so " +
                               "nothing was carried in. Expected claude\CLAUDE.md, " +
                               "claude\commands, claude\skills, claude\hooks, " +
                               "claude\managed-settings.json or tmux.conf.")
            }
        }
        else {
            # No settings directory: fall back to the host's own global CLAUDE.md.
            # Preferences, not secrets. $HOME rather than USERPROFILE is portable.
            $globalMd = Join-Path $HOME '.claude\CLAUDE.md'
            if (Test-Path -PathType Leaf $globalMd) {
                $dockerArgs += @('-v', "${globalMd}:/home/dev/.claude/CLAUDE.md:ro")
            }
        }

        # The allowlist, read-only. A file rather than its directory, so a session sees
        # its own project's list and no other.
        if ($allowlist) {
            $dockerArgs += @('-v', "${allowlist}:/etc/vestibule/allowed-domains.txt:ro")
        }

        # Mounting settings read-only is this launcher's choice, so somewhere a session
        # can still write about them is its obligation. Under ~/.vestibule rather than
        # ~/.claude: the need comes from this launcher, not from any harness, so it stays
        # put whichever harness is running. Host-side beside sessions.jsonl, for the same
        # reason that file is there. Gated on -Settings so the default mount list is
        # unchanged for anyone not using one.
        if ($settingsRoot) {
            $outbox = Join-Path $env:LOCALAPPDATA 'vestibule\outbox'
            if (-not (Test-Path -PathType Container $outbox)) {
                New-Item -ItemType Directory -Path $outbox -Force | Out-Null
            }
            $dockerArgs += @('-v', "${outbox}:/home/dev/.vestibule/outbox")
        }
    }

    # The mount list is the security policy, so report all of it, derived from the
    # arguments actually passed. A readout restated by each branch drifts from the
    # command it describes: the -Isolated line once reported nothing mounted while a bind
    # declared elsewhere still applied.
    #
    # A spec is source:dest[:mode]. Splitting on ':' is wrong on Windows, where the
    # source carries a drive letter, so anchor the destination as an absolute Unix path.
    $mounts = for ($i = 0; $i -lt $dockerArgs.Count - 1; $i++) {
        if ($dockerArgs[$i] -ne '-v') { continue }
        if ($dockerArgs[$i + 1] -match '^(?<src>.+?):(?<dst>/[^:]+)(?::(?<mode>[a-z,]+))?$') {
            [pscustomobject]@{
                Dest   = $Matches['dst']
                Source = $Matches['src']
                Mode   = if ($Matches['mode']) { $Matches['mode'] } else { 'rw' }
                # A bind reaches the host filesystem; a volume is stored inside the
                # Linux VM. Distinguished because only the first crosses the boundary.
                Kind   = if ($Matches['src'] -match '^[A-Za-z]:|[\\/]') { 'bind' } else { 'vol' }
            }
        }
    }

    # ---- the readout -----------------------------------------------------------
    # One table: what is in reach and how, then the network posture and its policy.
    # Paths are shortened to ~ and %LOCALAPPDATA% for reading only; the mount rows are
    # still derived from the arguments above.
    $short = {
        param([string] $p)
        foreach ($root in @(@($env:LOCALAPPDATA, '%LOCALAPPDATA%'), @($HOME, '~'))) {
            if ($root[0] -and $p.StartsWith($root[0], [System.StringComparison]::OrdinalIgnoreCase)) {
                return $root[1] + $p.Substring($root[0].Length)
            }
        }
        $p
    }
    $shown = 'bash'
    if ($Command) { $shown = $Command -join ' ' }
    if ($shown.Length -gt 60) { $shown = $shown.Substring(0, 57) + '...' }

    Write-Host ''
    Write-Host "vestibule  $project  ->  $shown" -ForegroundColor Cyan
    Write-Host ''
    if ($Isolated) { Write-Host '  scope    scratch volume only, nothing from this machine' -ForegroundColor Green }
    else           { Write-Host '  scope    this project, live and writable' -ForegroundColor Yellow }
    Write-Host ''

    $rows = foreach ($m in $mounts) {
        if ($m.Kind -eq 'vol') {
            # A volume not named for this project is shared across projects.
            $tag  = if ($m.Source -like "*$project*") { '' } else { ' (shared)' }
            $from = "volume $($m.Source)$tag"
        }
        elseif ($allowlist -and $m.Source -eq $allowlist) { $from = 'generated from the policy below' }
        else { $from = & $short $m.Source }
        $access = if ($m.Mode -match '(^|,)ro(,|$)') { 'read-only' } else { 'read-write' }
        # Yellow for what reaches this machine's disk writable, the one kind of row that
        # lets the session change something outside itself.
        if ($m.Kind -ne 'bind')            { $colour = 'DarkGray' }
        elseif ($access -eq 'read-write') { $colour = 'Yellow' }
        else                              { $colour = 'Gray' }
        [pscustomobject]@{ Dest = $m.Dest; From = $from; Access = $access; Colour = $colour }
    }
    $dw = [Math]::Max(10, ($rows | ForEach-Object { $_.Dest.Length } | Measure-Object -Maximum).Maximum)
    $fw = [Math]::Max(4,  ($rows | ForEach-Object { $_.From.Length } | Measure-Object -Maximum).Maximum)
    Write-Host ('  mounts   {0}  {1}  {2}' -f 'IN SANDBOX'.PadRight($dw), 'FROM'.PadRight($fw), 'ACCESS') -ForegroundColor DarkGray
    foreach ($r in $rows) {
        Write-Host ('           {0}  {1}  {2}' -f $r.Dest.PadRight($dw), $r.From.PadRight($fw), $r.Access) `
                   -ForegroundColor $r.Colour
    }
    Write-Host ''

    if ($NoNetwork) {
        Write-Host '  network  none' -ForegroundColor DarkGray
        Write-Host '  egress   none: nothing leaves the container, the agent API included' -ForegroundColor Green
    }
    else {
        Write-Host "  network  $net" -ForegroundColor DarkGray
        if ($Firewall) {
            Write-Host '  egress   allowlist only, everything else blocked (hangs, not fails)' -ForegroundColor Yellow
            Write-Host '           NET_ADMIN, NET_RAW, SETUID and SETGID during startup only' -ForegroundColor DarkGray
            # The file a person edits, not the generated copy mounted above: its name
            # carries a hash, so this line is how it is found. The count is the whole
            # policy, the same number the firewall line below reports.
            $n = $allowInfo.Count
            $note = if ($n -eq 1) { '1 domain' } else { "$n domains" }
            Write-Host "  policy   $(& $short $allowInfo.Source)" -ForegroundColor Yellow
            Write-Host "           $note. Change with Edit-AgentAllowlist" -ForegroundColor Yellow
        }
        else {
            Write-Host '  egress   open: the full internet' -ForegroundColor Yellow
        }

        # Derived from the -p arguments actually passed, like the mount rows, so this
        # cannot report a binding the command does not make.
        $published = for ($i = 0; $i -lt $dockerArgs.Count - 1; $i++) {
            if ($dockerArgs[$i] -ne '-p') { continue }
            if ($dockerArgs[$i + 1] -match '^(?<addr>[^:]+):(?<host>\d+):(?<port>\d+)$') {
                [pscustomobject]@{ Address = $Matches['addr']; HostPort = $Matches['host']; Port = $Matches['port'] }
            }
        }
        $label = '  inbound  '
        foreach ($pp in $published) {
            # Red for anything but loopback: the launcher never builds one, so seeing it
            # means the assembly above is wrong.
            if ($pp.Address -eq '127.0.0.1') { $where = 'this machine only'; $colour = 'Yellow' }
            else                             { $where = 'REACHABLE FROM YOUR NETWORK'; $colour = 'Red' }
            Write-Host "$label$($pp.Address):$($pp.HostPort) -> $($pp.Port), $where" -ForegroundColor $colour
            $label = '           '
        }
        if ($published) {
            if ($Firewall) {
                Write-Host '           firewall: new connections from the host path only' -ForegroundColor DarkGray
            }
            else {
                Write-Host "           no firewall: other containers on $net can reach it too" -ForegroundColor Yellow
            }
        }
    }
    # Mounting hooks does not run them: a hook fires only when a settings file declares it.
    # managed-settings.json is that file. One wired by hand in ~/.claude/settings.json is
    # out of sight on the home volume, so this may name a hook that does run. The
    # alternative is a hook that is present, executable and never invoked.
    if ($settingsRoot -and -not $Isolated) {
        $unwired = @(Get-AgentUnwiredHooks -SettingsRoot $settingsRoot)
        if ($unwired.Count -gt 0) {
            # A row in the table rather than a warning, which would break it in two.
            $example = & $short (Join-Path $Global:VestibuleRoot 'template\settings\claude\managed-settings.json.example')
            Write-Host "  hooks    mounted but not wired: $($unwired -join ', ')" -ForegroundColor Yellow
            Write-Host '           List them in claude\managed-settings.json in your settings. Example:' -ForegroundColor Yellow
            Write-Host "           $example" -ForegroundColor Yellow
        }
    }
    if ($Env) {
        $names = ($Env | ForEach-Object { ($_ -split '=', 2)[0] }) -join ', '
        Write-Host "  env      $names (readable by the session)" -ForegroundColor Yellow
    }

    $dockerArgs += $Image

    if ($Firewall) {
        # Rules must exist before anything else runs, and iptables does not survive a
        # restart, so this belongs here rather than in the image. setpriv then drops to
        # `dev` and execs the real command: root exists only for the setup step, and
        # --inh-caps=-all leaves the session none of the four capabilities.
        #
        # Each word is shell-quoted before the join. Joined bare, an argument holding a
        # space reached bash as two words, so the command bash ran was not the one typed.
        $inner = if ($Command) { @($Command | ForEach-Object { ConvertTo-ShellWord $_ }) -join ' ' } else { 'bash' }
        $drop  = 'setpriv --reuid=dev --regid=dev --clear-groups --inh-caps=-all'
        $dockerArgs += @('bash', '-c', "/usr/local/bin/init-firewall.sh && exec $drop $inner")
    }
    elseif ($Command) { $dockerArgs += $Command }
    else              { $dockerArgs += 'bash' }

    # ---- session record -------------------------------------------------------
    # Written on the host: anything logged from inside a container is only as
    # trustworthy as that container. No session mounts this path, so the record survives
    # a compromised one intact.
    #
    # It captures configuration and outcome, not behaviour. Recording what the agent ran
    # would require process auditing, which requires capabilities this design drops.
    $imageId = (docker images -q --no-trunc $Image | Select-Object -First 1)
    $started = Get-Date
    $mountedPath = if ($Isolated) { $null } else { $PWD.Path }

    $gitBefore = $null
    if ($mountedPath -and (Test-Path (Join-Path $mountedPath '.git'))) {
        $gitBefore = (Invoke-Git -Path $mountedPath -Arguments 'rev-parse', '--verify', '--quiet', 'HEAD')
    }
    $stateBefore = Get-GitWorkingState -Path $mountedPath

    Invoke-Docker @dockerArgs
    $exit = $LASTEXITCODE

    # Docker exits 125 when the daemon declined to create the container: a name
    # collision with a running session, an unusable flag, a missing image. Nothing ran,
    # so there is no outcome to describe. The row is still written, a failed launch being
    # worth recording, but fields that would describe a session that never existed are
    # left null rather than zero: unknown, not clean.
    $launched = ($exit -ne 125)

    # ---- what this session changed in the working tree -------------------------
    # The mount is live, so edits are already on disk when the session ends and git on
    # the host can see them. Git cannot distinguish them from work that was already
    # uncommitted, so compare the two samples rather than reporting the later one alone.
    # A file counts if its status changed: newly dirty, newly clean, or dirty in a
    # different way.
    $changed  = @()
    $gitAfter = $null
    if ($launched) {
        if ($mountedPath -and (Test-Path (Join-Path $mountedPath '.git'))) {
            $gitAfter = (Invoke-Git -Path $mountedPath -Arguments 'rev-parse', '--verify', '--quiet', 'HEAD')
        }
        $stateAfter = Get-GitWorkingState -Path $mountedPath

        $paths = @($stateBefore.Keys) + @($stateAfter.Keys) | Sort-Object -Unique
        foreach ($p in $paths) {
            if ($stateBefore[$p] -eq $stateAfter[$p]) { continue }
            # '--' marks a path that was dirty before and is clean now, which a status
            # listing cannot express because the file no longer appears in it.
            $code = if ($stateAfter.ContainsKey($p)) { $stateAfter[$p] } else { '--' }
            $changed += "$code $p"
        }
    }

    Write-AgentSessionRecord -MountedPath $mountedPath -Fields @{
        started    = $started.ToString('o')
        launcher   = 'agent'
        seconds    = [int]((Get-Date) - $started).TotalSeconds
        project    = $project
        mounted    = $mountedPath
        image      = $imageId
        network    = if ($NoNetwork) { 'none' } else { $net }
        firewall   = [bool]$Firewall
        published  = @($ports)
        settings   = $settingsRoot
        # Where-Object first: piping an empty $Env into ForEach-Object still iterates
        # once in PowerShell 5.1, which recorded [""] rather than [].
        envNames   = @($Env | Where-Object { $_ } | ForEach-Object { ($_ -split '=', 2)[0] })
        command    = if ($Command) { $Command -join ' ' } else { 'bash' }
        exitCode   = $exit
        headBefore = $gitBefore
        headAfter  = $gitAfter
        dirtyFiles = if ($launched) { $changed.Count } else { $null }
    }

    if (-not $launched) {
        Write-Host ""
        Write-Host "container did not start, so nothing about this session was recorded" -ForegroundColor DarkGray
    }
    elseif ($changed.Count -gt 0) {
        Write-Host ""
        Write-Host "$($changed.Count) file(s) changed by this session in $mountedPath" -ForegroundColor Yellow
        $changed | Select-Object -First 10 | ForEach-Object { Write-Host "  $_" -ForegroundColor DarkGray }
        if ($changed.Count -gt 10) { Write-Host "  ... and $($changed.Count - 10) more" -ForegroundColor DarkGray }
        # Both are null in a repo with no commits yet, so guard before substringing.
        if ($gitBefore -and $gitAfter -and $gitBefore -ne $gitAfter) {
            Write-Host "  HEAD moved: $($gitBefore.Substring(0,7)) -> $($gitAfter.Substring(0,7))" -ForegroundColor DarkGray
        }
    }
    elseif ($mountedPath) {
        Write-Host ""
        Write-Host "no working-tree changes from this session in $mountedPath" -ForegroundColor DarkGray
    }
}


function Get-AgentSessions {
    <#
      Read the host-side session record written by `agent`.

          Get-AgentSessions              last 20, this machine
          Get-AgentSessions -Project x   one project
          Get-AgentSessions -Last 100

      Shows how each session was configured and how it ended, not what the agent did
      inside; that would require process auditing, which requires capabilities this
      design deliberately drops.
    #>
    [CmdletBinding(PositionalBinding = $false)]
    param(
        [string] $Project,
        [int]    $Last = 20
    )

    if (-not (Test-Path $Global:VestibuleLog)) {
        Write-Host "No sessions recorded yet." -ForegroundColor DarkGray
        return
    }

    $rows = Get-Content $Global:VestibuleLog | Where-Object { $_ } | ForEach-Object { $_ | ConvertFrom-Json }
    if ($Project) { $rows = $rows | Where-Object { $_.project -eq $Project } }

    $rows | Select-Object -Last $Last | ForEach-Object {
        [pscustomobject]@{
            When     = ([datetime]$_.started).ToString('MM-dd HH:mm')
            Project  = $_.project
            Via      = $_.launcher
            Cmd      = $_.command
            Secs     = $_.seconds
            Net      = if ($_.firewall) { 'allowlist' } else { $_.network }
            Env      = if ($_.envNames) { $_.envNames -join ',' } else { '' }
            Changed  = $_.dirtyFiles
            Exit     = $_.exitCode
        }
    } | Format-Table -AutoSize
}


function New-AgentDevcontainer {
    <#
      Write .devcontainer/ into a project so VS Code's "Reopen in Container" works.
      Required only for the editor path; `agent` works without it.
    #>
    [CmdletBinding()]
    param(
        [string] $Path = $PWD.Path,
        [switch] $Force
    )

    $ErrorActionPreference = 'Stop'

    $project  = (Split-Path -Leaf (Resolve-Path $Path)) -replace '[^a-zA-Z0-9_.-]', '-'
    $target   = Join-Path $Path '.devcontainer'
    $template = Join-Path $Global:VestibuleRoot 'template'

    if ((Test-Path $target) -and -not $Force) {
        throw "$target already exists. Re-run with -Force to overwrite."
    }

    New-Item -ItemType Directory -Force -Path $target | Out-Null

    # __PROJECT__ becomes the folder name, so the home volume matches the one `agent`
    # derives and both launchers share a single login and history. __VESTIBULE__ becomes
    # this repository's path, which initializeCommand requires to locate the recorder.
    # JSON has no variables, so both are substituted at generation time.
    (Get-Content (Join-Path $template 'devcontainer.json') -Raw) `
        -replace '__PROJECT__', $project `
        -replace '__VESTIBULE__', $Global:VestibuleRoot.Replace('\', '\\') |
        Set-Content (Join-Path $target 'devcontainer.json') -Encoding utf8

    Write-Host "Wrote $target for project '$project'." -ForegroundColor Green
    Write-Host "VS Code: Ctrl+Shift+P -> Dev Containers: Reopen in Container" -ForegroundColor DarkGray
}
