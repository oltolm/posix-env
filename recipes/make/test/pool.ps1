# Patch 011: a top-level make draws from the job pool named in MAKEFLAGS.
# The pool has one slot, and every make may run one job without a slot.
$ErrorActionPreference = 'Stop'
$name = "make_test_pool_$PID"
$pool = New-Object Threading.Semaphore 1, 1, $name
$env:MAKEFLAGS = "-j1 --jobserver-auth=$name"

[IO.File]::WriteAllText("$PWD\pool.mk", @'
all: a b c d
a b c d: ; @echo start&& ping -n 2 127.0.0.1 > NUL && echo end
'@.Replace("`r", '') + "`n")

function Test-Jobs([string[]] $Options, [int] $Expected) {
  $now = 0
  $most = 0
  foreach ($line in & make -f pool.mk @Options) {
    if ($line -match '^start') { $now++ } elseif ($line -match '^end') { $now-- } else { throw "make $Options printed: $line" }
    $most = [Math]::Max($most, $now)
  }
  if ($LASTEXITCODE) { throw "make $Options failed" }
  if ($most -ne $Expected) { throw "make ${Options}: $most jobs at once, expected $Expected" }
}

Test-Jobs @('-j8') 2
Test-Jobs @() 1
Test-Jobs @('-j1') 1
# All slots were given back.
if (-not $pool.WaitOne(0)) { throw 'a slot was not returned' }
# A pool that no longer exists: -jN works as without one.
$env:MAKEFLAGS = '-j1 --jobserver-auth=no_such_pool'
Test-Jobs @('-j4') 4
'pool ok'
