# agentq-json-lib.ps1 - read a directory's worth of small JSON files in one pass (2026-12-29).
#
# One `Get-Content | ConvertFrom-Json` per file costs ~3 ms of cmdlet overhead whatever the size of the file. Measured
# on this machine on 2026-12-29: the job registry's 2,401 rows took 7.0 s to read that way (`jobs list`: 10 s), and the
# 822 messages that Show-MessageNotices reads on EVERY acting verb took 1.5 s. Raw reads plus ONE ConvertFrom-Json over
# the joined texts took 0.5 s and 0.24 s; the parse itself was 52 ms for the 2,401 rows.
#
# Joining texts is safe only for texts that are each ONE complete JSON value: ConvertFrom-Json (Newtonsoft) accepts
# trailing commas, empty elements and comments, so one damaged file could shift every later row onto the wrong file.
# Each text is therefore checked first with System.Text.Json, which is strict; a text that fails the check is parsed on
# its own, exactly as before. ConvertFrom-Json stays the only parser, so a row has the same types as before
# (OrderedHashtable, and dates as [datetime] or as strings with -DateKindString), and a batch that still throws
# (duplicate keys) is halved until the file that throws stands alone.
#
# Dot-source it. Function names carry `Aq` so dot-sourcing never shadows a caller's own helpers.

# The text of one file, or $null when it is missing or cannot be read. Opened ReadWrite|Delete-shared, so a writer's
# atomic rename over a file being read is never refused; a transient failure (a rename in flight) is retried briefly.
function Read-AqJsonText([string]$Path) {
  for ($try = 0; $try -lt 3; $try++) {
    $fs = $null; $sr = $null
    try {
      $fs = [IO.FileStream]::new($Path, [IO.FileMode]::Open, [IO.FileAccess]::Read, ([IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete))
      $sr = [IO.StreamReader]::new($fs, [Text.UTF8Encoding]::new($false), $true)
      return $sr.ReadToEnd()
    } catch {
      $e = $_.Exception.GetBaseException()
      if ($e -is [IO.FileNotFoundException] -or $e -is [IO.DirectoryNotFoundException]) { return $null }
      if ($try -lt 2) { Start-Sleep -Milliseconds 30 }
    } finally {
      if ($sr) { $sr.Dispose() }
      if ($fs) { $fs.Dispose() }
    }
  }
  $null
}

# One text parsed on its own, as a per-file reader did: the value, or $null when it is not JSON.
function ConvertFrom-AqJsonOne([string]$Text, [bool]$DateKindString) {
  try {
    if ($DateKindString) { ConvertFrom-Json -InputObject $Text -AsHashtable -NoEnumerate -DateKind String -ErrorAction Stop }
    else { ConvertFrom-Json -InputObject $Text -AsHashtable -NoEnumerate -ErrorAction Stop }
  } catch { $null }
}

# One result per path, in the order given: the parsed value, or $null for a file that is missing, unreadable, blank or
# not JSON. A consumer still checks the shape it needs (a registry row is a dictionary).
function Read-AqJsonFiles([string[]]$Paths, [switch]$DateKindString) {
  $n = @($Paths).Count
  $out = [object[]]::new($n)
  $texts = [string[]]::new($n)
  $strict = [Collections.Generic.List[int]]::new()
  # The read is inline (a function call per file cost ~0.3 s of 2,409 files); a failure takes Read-AqJsonText's path.
  $fm = [IO.FileMode]::Open; $fa = [IO.FileAccess]::Read; $fsh = [IO.FileShare]::ReadWrite -bor [IO.FileShare]::Delete
  $enc = [Text.UTF8Encoding]::new($false)
  for ($i = 0; $i -lt $n; $i++) {
    $t = $null
    try {
      $fs = [IO.FileStream]::new($Paths[$i], $fm, $fa, $fsh)
      try { $t = [IO.StreamReader]::new($fs, $enc, $true).ReadToEnd() } finally { $fs.Dispose() }
    } catch { $t = Read-AqJsonText $Paths[$i] }
    if ([string]::IsNullOrWhiteSpace($t)) { continue }
    $texts[$i] = $t
    $isOne = $true
    try { [Text.Json.JsonDocument]::Parse($t).Dispose() } catch { $isOne = $false }
    if ($isOne) { $strict.Add($i) } else { $out[$i] = ConvertFrom-AqJsonOne $t $DateKindString.IsPresent }
  }
  $todo = [Collections.Generic.Stack[int[]]]::new()
  if ($strict.Count) { $todo.Push([int[]]@(0, $strict.Count)) }
  while ($todo.Count) {
    $r = $todo.Pop(); $s = $r[0]; $c = $r[1]
    if ($c -eq 1) { $i = $strict[$s]; $out[$i] = ConvertFrom-AqJsonOne $texts[$i] $DateKindString.IsPresent; continue }
    $parts = [string[]]::new($c)
    for ($k = 0; $k -lt $c; $k++) { $parts[$k] = $texts[$strict[$s + $k]] }
    $arr = $null
    try {
      $json = '[' + [string]::Join(',', $parts) + ']'
      $arr = if ($DateKindString) { ConvertFrom-Json -InputObject $json -AsHashtable -NoEnumerate -DateKind String -ErrorAction Stop }
      else { ConvertFrom-Json -InputObject $json -AsHashtable -NoEnumerate -ErrorAction Stop }
    } catch { $arr = $null }
    if ($null -ne $arr -and @($arr).Count -eq $c) {
      for ($k = 0; $k -lt $c; $k++) { $out[$strict[$s + $k]] = $arr[$k] }
    } else {
      $h = [int][math]::Floor($c / 2)
      $todo.Push([int[]]@(($s + $h), ($c - $h)))
      $todo.Push([int[]]@($s, $h))
    }
  }
  , $out
}
