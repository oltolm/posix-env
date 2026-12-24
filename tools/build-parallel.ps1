# Builds several recipes at the same time with one job pool for all of them.
#
#   build --parallel RECIPE RECIPE...
#   powershell -NoProfile -ExecutionPolicy Bypass -File tools\build-parallel.ps1 RECIPE RECIPE...
#     [-Jobs N] [-Builds N]
#
# Without a common pool every build would run one job per processor.  Here
# they all draw from one named semaphore, GNU make's jobserver on Windows,
# passed in MAKEFLAGS.  Our make (patch 011) and cargo use it.  The pool
# exists only during this run, so slots lost by a killed build do not last.
# Each running build also has the one job that every make may always run.
#
# A recipe that needs another one of the list waits for it and uses the new
# package.  Recipes that need each other start in the order given.
#
# Every build has its own output directory, output\parallel\RECIPE, because
# rattler-build does not lock the channel index.  Finished packages are moved
# into output\ one at a time.  After a failure the directory and
# output\parallel\RECIPE.log remain.
param(
  [Parameter(Mandatory = $true, Position = 0, ValueFromRemainingArguments = $true)]
  [string[]] $Recipe,

  # Slots in the pool.
  [ValidateRange(1, 1024)]
  [int] $Jobs = [Environment]::ProcessorCount,

  # Recipes built at the same time.  Much of a build is configure, which
  # runs one job.
  [ValidateRange(1, 64)]
  [int] $Builds = [Math]::Max(2, [int][Math]::Floor([Environment]::ProcessorCount / 2))
)

$ErrorActionPreference = 'Stop'
$root = Split-Path $PSScriptRoot
$output = Join-Path $root 'output'
$work = Join-Path $output 'parallel'
$utf8 = New-Object Text.UTF8Encoding $false

function Read-Recipe([string] $Name) {
  $path = Join-Path $root "recipes\$Name\recipe.yaml"
  if (-not (Test-Path -LiteralPath $path)) { throw "Unknown recipe: $Name" }
  $text = [IO.File]::ReadAllText($path)
  $package = [regex]::Match($text, '(?m)^package:\s*\r?\n\s+name:\s*(?<name>\S+)\s*\r?\n\s+version:\s*(?<version>[^\r\n]+)')
  if (-not $package.Success) { throw "${Name}: no package name and version in recipe.yaml" }
  $version = $package.Groups['version'].Value.Trim().Trim('"', "'")
  if ($version -match '^\$\{\{') {
    $version = [regex]::Match($text, '(?m)^  version:\s*["'']?(?<v>[^"''\s]+)').Groups['v'].Value
  }
  return [pscustomobject]@{
    Name = $Name
    Package = $package.Groups['name'].Value
    Version = $version
    Number = [regex]::Match($text, '(?m)^  number:\s*(?<n>\d+)').Groups['n'].Value
    # Every plain list item; only names of selected packages matter below.
    Items = @([regex]::Matches($text, '(?m)^\s+-\s+(?<item>[a-z0-9][a-z0-9_.-]*)(?=\s*$|\s+[<>=!~])') |
      ForEach-Object { $_.Groups['item'].Value } | Sort-Object -Unique)
    Needs = @()
    Process = $null
    Started = $null
  }
}

# Moves the packages of a finished build into output\ and adds their index
# entries.
function Move-Packages($Build) {
  $moved = @()
  foreach ($subdir in 'win-64', 'noarch') {
    $source = Join-Path $work "$($Build.Name)\$subdir"
    $files = @(Get-ChildItem -LiteralPath $source -Filter '*.conda' -File -ErrorAction SilentlyContinue)
    if (-not $files.Count) { continue }
    $new = [IO.File]::ReadAllText((Join-Path $source 'repodata.json')) | ConvertFrom-Json
    $target = Join-Path $output $subdir
    $index = Join-Path $target 'repodata.json'
    $data = [IO.File]::ReadAllText($index) | ConvertFrom-Json
    foreach ($file in $files) {
      $entry = $new.'packages.conda'.PSObject.Properties[$file.Name]
      if (-not $entry) { throw "$($file.Name) is not in its repodata.json" }
      $destination = Join-Path $target $file.Name
      if ((Test-Path -LiteralPath $destination) -or $data.'packages.conda'.PSObject.Properties[$file.Name]) {
        throw "$($file.Name) is already in output\$subdir. Raise the recipe build number."
      }
      Move-Item -LiteralPath $file.FullName -Destination $destination
      $data.'packages.conda' | Add-Member -MemberType NoteProperty -Name $file.Name -Value $entry.Value
      $moved += $file.Name
    }
    [IO.File]::WriteAllText("$index.new", ($data | ConvertTo-Json -Depth 100), $utf8)
    Move-Item -Force -LiteralPath "$index.new" -Destination $index
  }
  if (-not $moved.Count) { throw 'the build produced no packages' }
  return $moved
}

$waiting = New-Object Collections.ArrayList
$skipped = 0
foreach ($name in $Recipe | Select-Object -Unique) {
  $build = Read-Recipe $name
  # As build.cmd's --skip-existing local.
  $existing = @(Get-ChildItem -Path "$output\win-64", "$output\noarch" -File -ErrorAction SilentlyContinue `
    -Filter "$($build.Package)-$($build.Version)-*_$($build.Number).conda")
  if ($existing.Count) {
    Write-Host "Skipping build for ${name}: $($existing[0].Name) exists"
    $skipped++
    continue
  }
  [void] $waiting.Add($build)
}
foreach ($build in $waiting) {
  $build.Needs = @($waiting | Where-Object { $_ -ne $build -and $_.Package -in $build.Items } | ForEach-Object Name)
}
if (-not $waiting.Count) { exit 0 }
New-Item -ItemType Directory -Force -Path $work | Out-Null
# The builds use output\ as a channel, also when it is still empty.
foreach ($subdir in 'win-64', 'noarch') {
  $index = Join-Path $output "$subdir\repodata.json"
  if (Test-Path -LiteralPath $index) { continue }
  New-Item -ItemType Directory -Force -Path (Split-Path $index) | Out-Null
  [IO.File]::WriteAllText($index,
    "{`"info`":{`"subdir`":`"$subdir`"},`"packages`":{},`"packages.conda`":{},`"removed`":[],`"repodata_version`":2}", $utf8)
}

$poolName = "posix_env_jobs_$PID"
$pool = New-Object Threading.Semaphore $Jobs, $Jobs, $poolName
$savedFlags = $env:MAKEFLAGS
$savedOutput = $env:POSIX_ENV_OUTPUT
$running = New-Object Collections.ArrayList
$failed = @()
$total = [Diagnostics.Stopwatch]::StartNew()
try {
  # -j1: a make without -jN of its own, such as "make install", stays serial.
  $env:MAKEFLAGS = "-j1 --jobserver-auth=$poolName"
  while ($waiting.Count -or $running.Count) {
    foreach ($build in @($running | Where-Object { $_.Process.HasExited })) {
      $running.Remove($build)
      # HasExited can be true before the exit time is set.
      $build.Process.WaitForExit()
      $time = '{0:n0} s' -f ($build.Process.ExitTime - $build.Started).TotalSeconds
      $message = $null
      if ($build.Process.ExitCode -ne 0) {
        $message = "exit code $($build.Process.ExitCode)"
      } else {
        try {
          $moved = Move-Packages $build
          Write-Host "Built $($build.Name) in ${time}: $($moved -join ', ')"
          Remove-Item -Recurse -Force -LiteralPath (Join-Path $work $build.Name) -ErrorAction SilentlyContinue
        } catch {
          $message = $_.Exception.Message
        }
      }
      if ($message) {
        $failed += $build.Name
        Write-Host "FAILED $($build.Name) after ${time}: $message; see output\parallel\$($build.Name).log"
      }
    }

    # What needs a failed recipe cannot be built as asked.
    foreach ($build in @($waiting)) {
      $broken = @($build.Needs | Where-Object { $_ -in $failed })
      if ($broken.Count) {
        $waiting.Remove($build)
        $failed += $build.Name
        Write-Host "NOT BUILT $($build.Name): needs $($broken -join ', ')"
      }
    }

    while ($waiting.Count -and $running.Count -lt $Builds) {
      $pending = @(@($waiting) + @($running) | ForEach-Object Name)
      $next = $waiting | Where-Object { -not @($_.Needs | Where-Object { $_ -in $pending }).Count } | Select-Object -First 1
      if (-not $next) {
        if ($running.Count) { break }
        $next = $waiting[0]
      }
      $waiting.Remove($next)
      $directory = Join-Path $work $next.Name
      if (Test-Path -LiteralPath $directory) { Remove-Item -Recurse -Force -LiteralPath $directory }
      $env:POSIX_ENV_OUTPUT = $directory
      # conda-build isolation is the strict one plus a few variables, among
      # them MAKEFLAGS.
      $next.Process = Start-Process -FilePath $env:ComSpec -NoNewWindow -PassThru -ArgumentList (
        '/d /s /c ""{0}\build.cmd" {1} -- --env-isolation conda-build > "{2}.log" 2>&1 < NUL"' -f $root, $next.Name, $directory)
      # Keeps ExitCode available after the process has ended.
      $null = $next.Process.Handle
      $next.Started = $next.Process.StartTime
      [void] $running.Add($next)
      Write-Host "Building $($next.Name)"
    }
    if ($running.Count) { Start-Sleep -Milliseconds 300 }
  }
} finally {
  $env:MAKEFLAGS = $savedFlags
  $env:POSIX_ENV_OUTPUT = $savedOutput
  foreach ($build in $running) {
    if (-not $build.Process.HasExited) { & "$env:SystemRoot\System32\taskkill.exe" /T /F /PID $build.Process.Id | Out-Null }
  }
  $pool.Dispose()
}
Write-Host ('Finished in {0:n0} s' -f $total.Elapsed.TotalSeconds)
if ($failed.Count) {
  Write-Host "Failed: $($failed -join ', ')"
  exit 1
}
