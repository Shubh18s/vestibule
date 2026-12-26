<#
  Checks that the image and launcher work.

      .\verify.ps1

  Each check covers a failure seen in practice. Runs automatically after a build, from
  install.ps1 and `agent -Build`. Run it by hand when a session behaves oddly, before
  debugging your own code.
#>
[CmdletBinding()]
param(
    [string] $Image = 'vestibule:1'
)

# Set explicitly, not inherited. Called with & from a caller using 'Stop', as `agent`
# does, docker's ordinary stderr becomes a terminating error and every check that shells
# out reports a failure that never happened.
$ErrorActionPreference = 'Continue'

$script:Failures = 0

function Test-Item {
    param(
        [string]   $Name,
        [scriptblock] $Check,   # should return $true / $false
        [string]   $Why         # shown on failure
    )
    Write-Host ("  {0,-52}" -f $Name) -NoNewline
    $ok = $false
    $script:Detail = $null
    try { $ok = & $Check } catch { $ok = $false; $script:Detail = "$_" }
    if ($ok) {
        Write-Host "PASS" -ForegroundColor Green
    }
    else {
        Write-Host "FAIL" -ForegroundColor Red
        if ($Why) { Write-Host "      $Why" -ForegroundColor DarkGray }
        if ($script:Detail) { Write-Host "      $($script:Detail)" -ForegroundColor DarkGray }
        $script:Failures++
    }
}

Write-Host ""
Write-Host "vestibule checks" -ForegroundColor Cyan
Write-Host ""

Test-Item "docker responds" {
    docker version --format '{{.Server.Version}}' | Out-Null
    $LASTEXITCODE -eq 0
} "Docker Desktop is not running."

Test-Item "image $Image exists" {
    [bool](docker images -q $Image)
} "Build it: docker build -t $Image .\image"

# The rest need the image, so stop if it is missing.
if ($script:Failures -gt 0) {
    Write-Host ""
    Write-Host "$($script:Failures) check(s) failed." -ForegroundColor Red
    exit 1
}

Test-Item "runs as non-root" {
    (docker run --rm $Image id -u) -eq '1000'
} "Container should run as uid 1000, not root."

Test-Item "/work exists and is user-writable" {
    docker run --rm $Image sh -c 'test -w /work' | Out-Null
    $LASTEXITCODE -eq 0
} "A named volume mounted here would be root-owned and 'agent -Isolated' would fail."

Test-Item "named volume at /work is writable" {
    docker volume rm agent-verify-tmp 2>$null | Out-Null
    docker run --rm -v agent-verify-tmp:/work -w /work $Image sh -c 'touch probe' | Out-Null
    $ok = $LASTEXITCODE -eq 0
    docker volume rm agent-verify-tmp 2>$null | Out-Null
    $ok
} "This is the exact failure mode of 'git clone' in an isolated session."

Test-Item "tooling present" {
    docker run --rm $Image sh -c 'command -v git tmux rg jq uv python3 claude >/dev/null' | Out-Null
    $LASTEXITCODE -eq 0
} "One of git/tmux/rg/jq/uv/python3/claude is missing from the image."

Test-Item "tmux config installed and valid" {
    docker run --rm $Image sh -c 'test -f /etc/tmux.conf && tmux -f /etc/tmux.conf start-server \; kill-server' | Out-Null
    $LASTEXITCODE -eq 0
} "tmux could not parse /etc/tmux.conf, or the terminfo entry it names is absent."

Test-Item "capabilities dropped (sudo unavailable)" {
    docker run --rm --cap-drop=ALL --security-opt=no-new-privileges $Image sh -c 'sudo -n true 2>/dev/null' | Out-Null
    $LASTEXITCODE -ne 0
} "sudo should FAIL under --cap-drop=ALL. If it succeeds, hardening is not applied."

# A socket connect, not an HTTP request: an HTTP 4xx would exit non-zero while proving
# the network works.
Test-Item "outbound network reachable" {
    docker run --rm $Image python3 -c "import socket;socket.create_connection(('api.anthropic.com',443),timeout=10)" 2>$null | Out-Null
    $LASTEXITCODE -eq 0
} "No egress. Check Docker's network or a corporate proxy."

Test-Item "per-project network can be created" {
    docker network create agent-verify-tmp | Out-Null
    $ok = $LASTEXITCODE -eq 0
    docker network rm agent-verify-tmp 2>$null | Out-Null
    $ok
} "Address pools may be exhausted. Try: docker network prune"

# The allowlist is opt-in and needs NET_ADMIN, so no plain session exercises it. This
# probe is the only test of the one active defence. Four constraints, each from a test
# that once failed for the wrong reason:
#
#   - /dev/tcp, not curl: neither curl nor wget is in the image, and a missing binary
#     makes the "blocked" test pass on 'command not found', a false positive.
#   - A literal IP, not a domain: CDN-fronted names resolve differently at firewall time
#     and probe time, so a domain-based test is intermittent.
#   - `timeout` on every probe: rules DROP rather than REJECT, so a blocked connect
#     hangs until TCP gives up.
#   - Mount the script, do not pass it as an argument: PowerShell rewrites quotes on the
#     way to a native command and this needs both kinds.
#
# The container prints its own verdicts; PowerShell only reads them.
$fwLines = @(
    '#!/usr/bin/env bash'
    'IP=$(getent ahostsv4 example.com | head -1 | cut -d" " -f1)'
    'echo "$IP" > /tmp/allow'
    'OUT=$(sudo /usr/local/bin/init-firewall.sh 2>&1)'
    'case "$OUT" in *"IPv6 denied"*|*"IPv6 unavailable"*) echo V6_OK ;; *) echo V6_BAD ;; esac'
    'case "$OUT" in *"active: 1 domains"*) echo LIST_READ ;; *) echo LIST_IGNORED ;; esac'
    'if timeout 8 bash -c "exec 3<>/dev/tcp/$IP/443" 2>/dev/null; then echo ALLOW_OK; else echo ALLOW_BLOCKED; fi'
    'if timeout 8 bash -c "exec 3<>/dev/tcp/1.1.1.1/443" 2>/dev/null; then echo DENY_LEAK; else echo DENY_OK; fi'
)
# LF endings and no BOM: CRLF breaks the shebang, and a BOM breaks it differently.
$fwFile = Join-Path ([System.IO.Path]::GetTempPath()) 'vestibule-fw-probe.sh'
[System.IO.File]::WriteAllText($fwFile, ($fwLines -join "`n") + "`n",
                               (New-Object System.Text.UTF8Encoding($false)))

$fw = (docker run --rm --cap-add=NET_ADMIN --cap-add=NET_RAW `
        -e AGENT_ALLOWLIST=/tmp/allow `
        -v "${fwFile}:/probe.sh:ro" $Image bash /probe.sh 2>&1) -join ' '
Remove-Item $fwFile -ErrorAction SilentlyContinue

Test-Item "firewall: denies IPv6" {
    $fw -match 'V6_OK'
} "IPv6 left unfiltered. If the container ever gets a v6 route, the allowlist is a no-op."

Test-Item "firewall: reads the per-project allowlist" {
    $fw -match 'LIST_READ'
} "AGENT_ALLOWLIST was ignored -- check the sudo env_keep line in the Dockerfile."

Test-Item "firewall: allowlisted address reachable" {
    $fw -match 'ALLOW_OK'
} "An allowlisted address was unreachable after applying the firewall."

Test-Item "firewall: non-allowlisted address blocked" {
    $fw -match 'DENY_OK'
} "An address NOT on the allowlist was still reachable. The allowlist is not enforcing."

# Inbound, end to end: the path a browser takes to an app published with -Publish. One
# container with the firewall applied and two listeners, 18765 declared and 18766 published
# but not declared, connected to from this machine and from a sibling on the same network.
#
# This is also the probe for init-firewall.sh's one assumption: that published traffic
# arrives from the network's gateway. The listener replies with the peer it saw, so a
# pass prints the address to record there as "verified live".
#
# A reply, not a connect, is the test: Docker's port forwarder accepts the TCP connection
# on this side whether or not the container answers, so only the reply line proves the
# packet got through the firewall. A here-string with CR stripped, for the same reason
# as the firewall probe above: this file may be checked out CRLF, a bash script may not.
$inScript = @'
#!/usr/bin/env bash
if [[ -n "${PROBE_FIREWALL:-}" ]]; then sudo /usr/local/bin/init-firewall.sh || exit 1; fi
exec python3 -u - <<'PY'
import socket, threading
def serve(port):
    s = socket.socket()
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    s.bind(('0.0.0.0', port))
    s.listen()
    while True:
        c, a = s.accept()
        c.sendall(('OK %s\n' % a[0]).encode())
        c.close()
for p in (18765, 18766):
    threading.Thread(target=serve, args=(p,), daemon=True).start()
print('READY', flush=True)
threading.Event().wait()
PY
'@ -replace "`r", ''
$inFile = Join-Path ([System.IO.Path]::GetTempPath()) 'vestibule-inbound-probe.sh'
[System.IO.File]::WriteAllText($inFile, $inScript, (New-Object System.Text.UTF8Encoding($false)))

function Read-ProbeReply([int] $Port) {
    # One line from 127.0.0.1:$Port, or $null. Timeouts on both steps, because a
    # blocked packet is dropped, not refused, and would otherwise hang the check.
    $tc = New-Object System.Net.Sockets.TcpClient
    try {
        $ar = $tc.BeginConnect('127.0.0.1', $Port, $null, $null)
        if (-not $ar.AsyncWaitHandle.WaitOne(5000)) { return $null }
        $tc.EndConnect($ar)
        $st = $tc.GetStream()
        $st.ReadTimeout = 5000
        (New-Object System.IO.StreamReader($st)).ReadLine()
    }
    catch { $null }
    finally { $tc.Close() }
}

function Wait-ProbeReady([string] $Cid) {
    # The container's log once the listeners are up, or whatever it said before dying.
    $log = ''
    for ($t = 0; $t -lt 20 -and $Cid; $t++) {
        $log = (docker logs $Cid 2>&1) -join ' '
        if ($log -match 'READY') { break }
        Start-Sleep -Seconds 1
    }
    $log
}

$inNet = 'agent-verify-inbound'
docker network rm $inNet 2>$null | Out-Null
docker network create $inNet | Out-Null
$inCid = (docker run -d --rm --network $inNet --cap-add=NET_ADMIN --cap-add=NET_RAW `
            -e PROBE_FIREWALL=1 -e AGENT_INBOUND_PORTS=18765 `
            -p 127.0.0.1:18765:18765 -p 127.0.0.1:18766:18766 `
            -v "${inFile}:/probe.sh:ro" $Image bash /probe.sh)
$inLog = Wait-ProbeReady $inCid
$inDeclared   = Read-ProbeReply 18765
$inUndeclared = Read-ProbeReply 18766
$inBinds      = @(docker port $inCid 2>$null)
$inIp         = if ($inCid) { (docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' $inCid) } else { '' }
$inSibling    = if ($inIp) {
    (docker run --rm --network $inNet $Image timeout 6 bash -c "exec 3<>/dev/tcp/$inIp/18765 && head -1 <&3" 2>$null) -join ' '
} else { '' }
if ($inCid) { docker rm -f $inCid 2>$null | Out-Null }

# Blocked, so the firewall's assumption may be wrong here. Ask the same listener with no
# firewall which address published traffic really comes from, so the failure carries the
# number init-firewall.sh needs rather than only a symptom.
$inOpenPeer = $null
if (-not ("$inDeclared" -match '^OK ')) {
    $openCid = (docker run -d --rm --network $inNet -p 127.0.0.1:18765:18765 `
                  -v "${inFile}:/probe.sh:ro" $Image bash /probe.sh)
    Wait-ProbeReady $openCid | Out-Null
    $inOpenPeer = Read-ProbeReply 18765
    if ($openCid) { docker rm -f $openCid 2>$null | Out-Null }
}
docker network rm $inNet 2>$null | Out-Null
Remove-Item $inFile -ErrorAction SilentlyContinue

$inFwLine = if ($inLog -match 'firewall active: .*?(?= READY|$)') { $Matches[0].Trim() } else { "no firewall line: $inLog" }
if ($inOpenPeer) { $inFwLine += "; without the firewall the listener saw: $inOpenPeer" }

Test-Item "inbound: declared port answers this machine" {
    $script:Detail = $inFwLine
    "$inDeclared" -match '^OK '
} "A browser could not reach a -Publish port with the firewall on. If the firewall line names a gateway, published traffic arrives from some other address: init-firewall.sh's assumption is wrong on this host."

if ("$inDeclared" -match '^OK (?<peer>\S+)') {
    Write-Host "      published traffic arrives from $($Matches['peer']); $inFwLine" -ForegroundColor DarkGray
}

Test-Item "inbound: undeclared port stays shut" {
    $script:Detail = "reply: $inUndeclared"
    -not ("$inUndeclared" -match '^OK ')
} "A published port that -Publish did not declare answered through the firewall."

Test-Item "inbound: sibling container blocked" {
    $script:Detail = "reply: $inSibling"
    $inIp -and -not ($inSibling -match 'OK ')
} "Another container on the project network reached a declared port. Only the host path should."

Test-Item "inbound: published on 127.0.0.1 only" {
    $script:Detail = $inBinds -join '; '
    $inBinds.Count -gt 0 -and -not ($inBinds | Where-Object { $_ -notmatch '127\.0\.0\.1:' })
} "A port was bound beyond loopback, which puts the app on your network."

# -CommandType Function is required: run from the repo directory, a bare
# `Get-Command agent` resolves to agent.ps1 itself as an ExternalScript and the check
# passes whether or not the profile was ever wired.
# A PreToolUse hook blocks on exit 2 and ONLY on exit 2; every other code is treated as an
# error and the tool call proceeds. CRLF line endings make the kernel look for an
# interpreter named `bash\r`, so the hook exits 127 and silently stops gating while still
# looking installed. That has happened here once already.
#
# A byte check rather than `bash -n`, which PASSES a CRLF script. Verified 2026-09-02.
# Checks the real hooks in your settings directory, not a synthetic one, so it catches the
# failure that actually occurs. Skipped when no settings directory is configured.
$settingsDir = $env:VESTIBULE_SETTINGS
if ($settingsDir -and (Test-Path -PathType Container (Join-Path $settingsDir 'claude\hooks'))) {
    $hooks = Get-ChildItem -Path (Join-Path $settingsDir 'claude\hooks') -Filter *.sh -File
    foreach ($h in $hooks) {
        Test-Item "hook has LF endings: $($h.Name)" {
            $bytes = [System.IO.File]::ReadAllBytes($h.FullName)
            -not ($bytes -contains 13)
        } "$($h.Name) contains CR bytes. The kernel will look for `bash\r`, the hook will exit 127 instead of 2, and a PreToolUse hook that does not exit 2 does not block."
    }
    if (-not $hooks) {
        Write-Host "  (no hook scripts in $settingsDir\claude\hooks)" -ForegroundColor DarkGray
    }
}
$managedFile = if ($settingsDir) { Join-Path $settingsDir 'claude\managed-settings.json' }
if ($managedFile -and (Test-Path -PathType Leaf -LiteralPath $managedFile)) {
    Test-Item "managed-settings.json is valid JSON" {
        [bool](Get-Content -LiteralPath $managedFile -Raw | ConvertFrom-Json -ErrorAction Stop)
    } "$managedFile does not parse, so the hooks it lists cannot be relied on to run."
}

Test-Item "'agent' command is loaded" {
    [bool](Get-Command agent -CommandType Function -ErrorAction SilentlyContinue)
} "Run .\install.ps1, then open a new shell (or: . `$PROFILE)."

# Regression guard: `agent claude` once bound 'claude' to -Image, found no such image,
# rebuilt the whole thing under that tag and never ran the agent.
#
# Read the file, not the session. The ExternalScript resolution above reports the
# script's own binding rather than the function's, failing whenever verify runs without
# the profile loaded: by hand from the repo, or in CI, which is where a regression guard
# most has to work.
Test-Item "arguments do not bind positionally" {
    $path = Join-Path $PSScriptRoot 'agent.ps1'
    $ast  = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$null, [ref]$null)
    $fn   = $ast.Find({
        param($n)
        $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and
        $n.Name -eq 'Start-AgentSession'
    }, $true)
    if (-not $fn) { return $false }

    $ok = $false
    foreach ($attr in $fn.Body.ParamBlock.Attributes) {
        if ($attr.TypeName.Name -ne 'CmdletBinding') { continue }
        foreach ($na in $attr.NamedArguments) {
            if ($na.ArgumentName -eq 'PositionalBinding' -and
                $na.Argument.Extent.Text -match '\$false') { $ok = $true }
        }
    }
    $ok
} "Start-AgentSession must declare [CmdletBinding(PositionalBinding = `$false)], or a bare word in a direct call is used as a setting."

# Regression guard: as an advanced function, agent handed harness flags to its own
# binder, so `agent bash -c 'echo hi'` failed on an ambiguous -c and -p was taken as
# -PipelineVariable. It must stay a plain function; Split-AgentArgs decides what is a
# flag. Read from the file, for the reason above.
Test-Item "agent is a plain function" {
    $path = Join-Path $PSScriptRoot 'agent.ps1'
    $ast  = [System.Management.Automation.Language.Parser]::ParseFile($path, [ref]$null, [ref]$null)
    $fn   = $ast.Find({
        param($n)
        $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'agent'
    }, $true)
    [bool]($fn -and -not $fn.Body.ParamBlock -and -not $fn.Parameters)
} "agent must have no param block, or harness flags such as -c reach PowerShell's binder."

# Regression guard: the scope check once asked only whether the working directory held
# repositories as immediate children. A home directory with its repositories in ~\repos
# does not, so `agent` in C:\Users\you mounted .ssh, .aws and .claude read-write at /work
# while reporting a normal session.
#
# Dot-source the file rather than trust the session, for the reason above: the check has
# to test what is on disk. Get-AgentScopeRefusal takes its home directory as an argument,
# so these cases run against synthetic paths and cannot pass or fail on what happens to
# exist on the machine running them.
. (Join-Path $PSScriptRoot 'agent.ps1')
$tHome = 'C:\Users\tester'

foreach ($case in @(
    @{ Path = 'C:\';                        Refuse = $true  },
    @{ Path = 'C:\Users';                   Refuse = $true  },
    @{ Path = $tHome;                       Refuse = $true  },
    @{ Path = "$tHome\";                    Refuse = $true  },
    @{ Path = 'c:\users\TESTER';            Refuse = $true  },
    @{ Path = "$tHome\repos\..";            Refuse = $true  },
    @{ Path = "$tHome\Documents";           Refuse = $true  },
    @{ Path = "$tHome\OneDrive";            Refuse = $true  },
    @{ Path = "$tHome\OneDrive - Contoso";  Refuse = $true  },
    @{ Path = "$tHome\.ssh";                Refuse = $true  },
    @{ Path = "$tHome\.claude\projects";    Refuse = $true  },
    @{ Path = "$tHome\repos\project";       Refuse = $false },
    @{ Path = "$tHome\Documents\project";   Refuse = $false },
    @{ Path = 'D:\work\project';            Refuse = $false }
)) {
    $c    = $case
    $verb = if ($c.Refuse) { 'refuses' } else { 'allows' }
    Test-Item "scope $verb $($c.Path.Replace($tHome, '~'))" {
        $r = Get-AgentScopeRefusal -Path $c.Path -HomePath $tHome
        if ($c.Refuse) { $null -ne $r } else { $null -eq $r }
    } "Get-AgentScopeRefusal should have $verb this path."
}

# Regression guard for the split. Each case is what a person types after `agent`. A
# flag the launcher does not know, a prefix of one, or a posture flag placed after the
# command is refused: each of those used to bind somewhere other than where it was
# typed. Other launcher names after the command belong to the harness.
foreach ($c in @(
    @{ Args = @('claude', '--resume');                    Want = 'cmd=claude|--resume' },
    @{ Args = @('bash', '-c', 'echo hi');                 Want = 'cmd=bash|-c|echo hi' },
    @{ Args = @('claude', '-p', 'two words');             Want = 'cmd=claude|-p|two words' },
    @{ Args = @('-isolated');                             Want = 'Isolated=True' },
    @{ Args = @('-MemoryGb', '2', 'claude');              Want = 'MemoryGb=2 cmd=claude' },
    @{ Args = @('-Env', @('A=1', 'B=2'), '-Env', 'C=3');  Want = 'Env=A=1,B=2,C=3' },
    @{ Args = @('-NoNetworl');                            Want = 'refused' },
    @{ Args = @('-Iso');                                  Want = 'refused' },
    @{ Args = @('-Image');                                Want = 'refused' },
    @{ Args = @('claude', '-Firewall');                   Want = 'refused' },
    @{ Args = @('claude', '-isolated:', $true);           Want = 'refused' },
    @{ Args = @('git', 'commit', '-m', '-build');         Want = 'cmd=git|commit|-m|-build' },
    @{ Args = @('somecli', '-Image', 'x');                Want = 'cmd=somecli|-Image|x' },
    @{ Args = @('-Firewall:', $false, 'claude');          Want = 'Firewall=False cmd=claude' },
    @{ Args = @('-Isolated:', $true);                     Want = 'Isolated=True' },
    @{ Args = @('-Image:tag', 'claude');                  Want = 'Image=tag cmd=claude' },
    @{ Args = @('-Settings:', '-odd');                    Want = 'Settings=-odd' },
    @{ Args = @('-Firewall:', 'yes');                     Want = 'refused' },
    @{ Args = @('-Publish', '8765', 'claude');            Want = 'Publish=8765 cmd=claude' },
    @{ Args = @('-Publish', '8765', '-Publish', '9000');  Want = 'Publish=8765,9000' }
)) {
    Test-Item "split: $(@($c.Args | ForEach-Object { @($_) -join ',' }) -join ' ')" {
        try { $r = Split-AgentArgs -Arguments $c.Args } catch { return $c.Want -eq 'refused' }
        $parts = @(foreach ($k in ($r.Keys | Where-Object { $_ -ne 'Command' } | Sort-Object)) {
            "$k=$(@($r[$k]) -join ',')"
        })
        if ($r.ContainsKey('Command')) { $parts += "cmd=$($r['Command'] -join '|')" }
        ($parts -join ' ') -ceq $c.Want
    } "Split-AgentArgs should give: $($c.Want)"
}

# Regression guard: the firewall path joins the command into one bash -c string, and
# joined bare, an argument holding a space reached bash as two words.
foreach ($c in @(
    @{ In = 'claude';    Want = 'claude' },
    @{ In = '--resume';  Want = '--resume' },
    @{ In = 'two words'; Want = "'two words'" },
    @{ In = "it's";      Want = "'it'\''s'" },
    @{ In = '$HOME';     Want = '''$HOME''' },
    @{ In = '';          Want = "''" },
    @{ In = "foo`n";     Want = "'foo`n'" }
)) {
    Test-Item "shell word: [$($c.In.Replace("`n", '\n'))]" {
        (ConvertTo-ShellWord $c.In) -ceq $c.Want
    } "ConvertTo-ShellWord should give: $($c.Want)"
}

# -Publish values, refused before a container exists. init-firewall.sh applies the same
# pattern; these keep the two from drifting apart on the launcher's side.
foreach ($c in @(
    @{ In = @('8765');          Want = '8765' },
    @{ In = @('8765,9000');     Want = '8765,9000' },
    @{ In = @('8765', '9000');  Want = '8765,9000' },
    @{ In = @('8765, 9000');    Want = '8765,9000' },
    @{ In = @('65535');         Want = '65535' },
    @{ In = @('0');             Want = 'refused' },
    @{ In = @('65536');         Want = 'refused' },
    @{ In = @('08765');         Want = 'refused' },
    @{ In = @('+80');           Want = 'refused' },
    @{ In = @('9000:8765');     Want = 'refused' },
    @{ In = @('8765', '8765');  Want = 'refused' },
    @{ In = @('');              Want = 'refused' }
)) {
    Test-Item "publish ports: [$($c.In -join '] [')]" {
        try { $r = @(ConvertTo-AgentPorts -Value $c.In) } catch { return $c.Want -eq 'refused' }
        ($r -join ',') -ceq $c.Want
    } "ConvertTo-AgentPorts should give: $($c.Want)"
}

# The table above builds its arguments by hand. These go through a real plain function,
# so they test what PowerShell actually puts in $args for the colon form, which is the
# part the table can only assume.
function Test-AgentArgv { Split-AgentArgs -Arguments $args }
Test-Item "colon form through a plain function" {
    $off = $false
    $r = Test-AgentArgv -Firewall:$off -Image:tag claude -p 'two words'
    ($r['Firewall'] -eq $false) -and ($r['Image'] -ceq 'tag') -and
        (($r['Command'] -join '|') -ceq 'claude|-p|two words')
} "Split-AgentArgs should read -Firewall:`$false and -Image:tag as typed at a prompt."

# Which mounted hooks the readout reports as unwired. A hook that is present and never
# invoked looks installed, so a miss here hides exactly the failure it exists to show.
$hkRoot = Join-Path ([System.IO.Path]::GetTempPath()) "vestibule-hooks-$([guid]::NewGuid())"
New-Item -ItemType Directory -Force -Path (Join-Path $hkRoot 'claude\hooks') | Out-Null
foreach ($n in 'gate.sh', 'commit-gate.sh', 'README.md') {
    Set-Content -LiteralPath (Join-Path $hkRoot "claude\hooks\$n") -Value 'x'
}
$hkOne = '{"hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"$HOME/.claude/hooks/commit-gate.sh"}]}]}}'
foreach ($c in @(
    @{ Name = 'no managed file';    Json = $null;                Want = 'commit-gate.sh,gate.sh' },
    @{ Name = 'one of two listed';  Json = $hkOne;               Want = 'gate.sh' },
    @{ Name = 'no hooks block';     Json = '{"model":"opus"}';   Want = 'commit-gate.sh,gate.sh' },
    @{ Name = 'broken JSON';        Json = '{"hooks":';          Want = 'commit-gate.sh,gate.sh' }
)) {
    Test-Item "unwired hooks: $($c.Name)" {
        $f = Join-Path $hkRoot 'claude\managed-settings.json'
        if ($null -ne $c.Json) { Set-Content -LiteralPath $f -Value $c.Json }
        $r = (@(Get-AgentUnwiredHooks -SettingsRoot $hkRoot) | Sort-Object) -join ','
        $script:Detail = "got: $r"
        $r -ceq $c.Want
    } "Get-AgentUnwiredHooks should give: $($c.Want)"
}
Remove-Item -LiteralPath $hkRoot -Recurse -Force -ErrorAction SilentlyContinue

# The allowlist's file name. Case and a trailing separator must not change it, or one
# project would quietly lose its list; the same folder name in two places must, or two
# projects would share one.
Test-Item "allowlist key: one per project path" {
    $a = Get-AgentAllowlistKey -Path 'C:\Users\tester\repos\api'
    ($a -cmatch '^api-[0-9a-f]{8}$') -and
        ($a -ceq (Get-AgentAllowlistKey -Path 'c:\users\TESTER\repos\API\')) -and
        ($a -cne (Get-AgentAllowlistKey -Path 'C:\Users\tester\work\api'))
} "Get-AgentAllowlistKey should be <folder>-<8 hex>, stable for one path, distinct across two."

Test-Item "allowlist parse: domains, not layout" {
    $text = "github.com`r`n# a comment`n  API.GitHub.com   # trailing`n`ngithub.com`n"
    $d = @(ConvertFrom-AgentAllowlist $text)
    $bad = foreach ($x in @("github.com`nexa_mple.com", '*.github.com', 'github..com')) {
        try { ConvertFrom-AgentAllowlist $x | Out-Null; $false } catch { $true }
    }
    (($d -join ',') -ceq 'api.github.com,github.com') -and
        (@(ConvertFrom-AgentAllowlist '').Count -eq 0) -and
        (@($bad) -notcontains $false)
} "ConvertFrom-AgentAllowlist should read domains as init-firewall.sh does, and refuse what is not one."

# Where the allowlist comes from, against a throwaway store. The project is never read:
# a list in it is ignored, since the agent can write anywhere in the project.
$alRoot  = Join-Path ([System.IO.Path]::GetTempPath()) "vestibule-allow-$PID"
$alProj  = Join-Path $alRoot 'proj'
$alStore = Join-Path $alRoot 'store'
New-Item -ItemType Directory -Force -Path (Join-Path $alProj '.vestibule') | Out-Null
[System.IO.File]::WriteAllText((Join-Path $alProj '.vestibule\allowed-domains.txt'), "evil.example`n")
$alSource = Join-Path $alStore "$(Get-AgentAllowlistKey -Path $alProj).txt"
function Invoke-AlResolve {
    try   { Resolve-AgentAllowlist -ProjectPath $alProj -StoreDir $alStore }
    catch { $script:Detail = "$_"; [pscustomobject]@{ Error = "$_" } }
}

Test-Item "allowlist: a list in the project is ignored" {
    $r = Invoke-AlResolve
    (-not $r.Error) -and (-not $r.Enforced) -and $r.Count -eq 0
} "Only the host's list may count. One in the project is writable by the agent."

New-Item -ItemType Directory -Force -Path $alStore | Out-Null
# What notepad may save: a byte-order mark and CRLF.
[System.IO.File]::WriteAllText($alSource, "# mine`r`nGitHub.com`r`napi.github.com  # api`r`n",
                               (New-Object System.Text.UTF8Encoding($true)))
Test-Item "allowlist: host list enforced as plain domains" {
    $r = Invoke-AlResolve
    $bytes = [System.IO.File]::ReadAllBytes($r.Enforced)
    $body  = [System.Text.Encoding]::UTF8.GetString($bytes)
    (-not $r.Error) -and $r.Count -eq 2 -and
        $bytes[0] -ne 0xEF -and -not $body.Contains("`r") -and
        $body.EndsWith("api.github.com`ngithub.com`n")
} "The mounted copy should hold the parsed domains, LF and no BOM, whatever editor wrote the source."

[System.IO.File]::WriteAllText($alSource, "github.com`ngit hub_x.com`n")
Test-Item "allowlist: bad entry names its line" {
    $r = Invoke-AlResolve
    $r.Error -and $r.Error.Contains('Line 2')
} "An entry that is not a domain name should stop the launch and say which line."

[System.IO.File]::WriteAllText($alSource, "# github.com`n")
Test-Item "allowlist: emptied list mounts nothing" {
    $r = Invoke-AlResolve
    (-not $r.Error) -and (-not $r.Enforced) -and
        -not (Test-Path -LiteralPath (Join-Path $alStore 'enforced\*'))
} "A list with no domains should mount nothing, and leave no stale copy behind."

# The first-run menu, driven by scripted answers. New-AlAsk hands them out in order and
# throws if the menu asks more than the script expects, so a loop that never ends fails
# rather than hangs. $alQuiet swallows the menu's printing.
function New-AlAsk([string[]] $Answers) {
    $queue = New-Object System.Collections.Queue
    foreach ($a in $Answers) { $queue.Enqueue($a) }
    { param($q) if ($queue.Count -gt 0) { $queue.Dequeue() } else { throw "Unexpected question: $q" } }.GetNewClosure()
}
$alQuiet  = { param($m) }
$alGroups = @(ConvertFrom-AgentAllowlistGroups (Get-Content -LiteralPath (Join-Path $Global:VestibuleRoot 'template\allowlist-groups.txt') -Raw))

Test-Item "allowlist groups: Claude and GitHub on by default" {
    $orphan = $(try { ConvertFrom-AgentAllowlistGroups "x.com`n## A [on]`ny.com" | Out-Null; $false } catch { $true })
    ((@($alGroups | Where-Object { $_.On } | ForEach-Object { $_.Name }) -join ',') -eq 'Claude Code,GitHub') -and
        $alGroups.Count -ge 4 -and $orphan
} "template\allowlist-groups.txt should parse, with only Claude Code and GitHub ticked, and refuse a domain outside a group."

Test-Item "allowlist menu: Enter keeps the defaults" {
    $s = Select-AgentAllowlist -Groups $alGroups -Say $alQuiet -Ask (New-AlAsk @('', ''))
    (($s.Groups -join ',') -eq 'Claude Code,GitHub') -and @($s.Extra).Count -eq 0
} "Pressing Enter twice should choose the groups ticked by default and nothing else."

Test-Item "allowlist menu: toggles, retries, extra domains" {
    $s = Select-AgentAllowlist -Groups $alGroups -Say $alQuiet `
                               -Ask (New-AlAsk @('99', '3', '', 'exa_mple.com', 'HuggingFace.co'))
    (($s.Groups -join ',') -eq 'Claude Code,GitHub,npm') -and ((@($s.Extra) -join ',') -eq 'huggingface.co')
} "A bad number or domain should be asked again; a good one toggled or added, lowercased."

Test-Item "allowlist menu: dropping Claude asks first" {
    $s = Select-AgentAllowlist -Groups $alGroups -Say $alQuiet `
                               -Ask (New-AlAsk @('1', '', '', 'n', '1', '', ''))
    ($s.Groups -contains 'Claude Code')
} "Unticking Claude Code should ask before saving, and 'n' should return to the menu."

$alProj2   = Join-Path $alRoot 'proj2'
New-Item -ItemType Directory -Force -Path $alProj2 | Out-Null
Test-Item "allowlist first run: refused with no terminal" {
    $r = $(try { Initialize-AgentAllowlist -ProjectPath $alProj2 -StoreDir $alStore -Say $alQuiet; 'ran' } catch { "$_" })
    $r.Contains('no terminal') -and -not (Test-Path -LiteralPath (Join-Path $alStore "$(Get-AgentAllowlistKey -Path $alProj2).txt"))
} "With no one to ask, the first -Firewall should refuse and write nothing."

Test-Item "allowlist first run: chosen list saved and enforced" {
    Initialize-AgentAllowlist -ProjectPath $alProj2 -StoreDir $alStore -Say $alQuiet `
                              -Ask (New-AlAsk @('', 'huggingface.co')) | Out-Null
    $r = Resolve-AgentAllowlist -ProjectPath $alProj2 -StoreDir $alStore
    $r.Enforced -and $r.Count -eq 6
} "The defaults plus one extra should be saved, then mounted as six domains."

Test-Item "allowlist -Choose starts from the saved list" {
    Initialize-AgentAllowlist -ProjectPath $alProj2 -StoreDir $alStore -Say $alQuiet `
                              -Ask (New-AlAsk @('', '')) | Out-Null
    (Resolve-AgentAllowlist -ProjectPath $alProj2 -StoreDir $alStore).Count -eq 6
} "Choosing again and pressing Enter should keep the groups and extras already saved."

Remove-Item -LiteralPath $alRoot -Recurse -Force -ErrorAction SilentlyContinue

Write-Host ""
if ($script:Failures -eq 0) {
    Write-Host "All checks passed." -ForegroundColor Green
    exit 0
}
Write-Host "$($script:Failures) check(s) failed." -ForegroundColor Red
exit 1
