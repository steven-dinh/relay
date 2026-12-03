# Offline schema compatibility

Compare two trusted, Lune-authored Relay definition modules from the repository
root:

```sh
lune run scripts/schema-compatibility.luau path/to/before.luau path/to/after.luau
lune run scripts/schema-compatibility.luau path/to/before.luau path/to/after.luau --json
```

Each module returns the raw definition table accepted by `Relay.define` and may
use `Relay.schema` helpers. Paths are repository-relative `.luau` paths; spaces
and Windows backslashes are accepted. Absolute paths and paths escaping the
repository are rejected. Modules execute as trusted local Luau code under Lune
and must not print to stdout, so JSON output stays parseable.

The checker compiles both definitions with the current repository's
`Definition.define`, reads
the compiled descriptor with `Definition.get`, and uses `Definition.inspect` for
reported size bounds. Status is based only on exact descriptor equality:
`equal` exits 0; any descriptor difference exits 1 and sets
`requiresMatchedDeployment` to `true`; invalid or unsupported input exits 2.
It does not prove compatibility across releases, topology, or a complete
deployment. Studio `game` services are not emulated; the check uses the current
source compiler and inspector. Additions and widening changes still require
the same matched deployment.

## Use a release-frozen baseline

Keep the released schema module and its complete authored import tree in a
versioned snapshot. For example, if `Spec.luau` imports `./Bounds`, preserve
both `baselines/v0.3.1/Spec.luau` and `baselines/v0.3.1/Bounds.luau`. Point
the candidate at its live `Bounds.luau` and compare the entry modules with the
same pinned Relay Tools build:

```json
{
  "schemaVersion": 1,
  "id": "gameplay",
  "schema": "Spec.luau",
  "baseline": "baselines/v0.3.1/Spec.luau"
}
```

```powershell
lune run "C:/Dev/Relay Tools/scripts/relay-tools.luau" compat --project "C:/Games/My Game/relay-tools.json" --json
```

The fixture behind this workflow changes `Bounds.luau` from `u8` to `u16`. A
copied baseline entry that still imports the candidate's live helper reports
equal descriptors. The entry and helper frozen together report a descriptor
change. This makes the full import tree part of the release baseline, rather
than treating a copied entry file as sufficient.

For each release, keep the authored snapshot and record the Relay
tools/compiler revision used to capture or compare it. The standalone JSON
compatibility report includes the compiled descriptor when a trusted schema is
compared with itself, so release evidence can retain those exact bytes too.
Keep the accepted baseline separate from candidate output and do not regenerate
it on the branch under review. A changed descriptor asks for review and a
matched deployment decision. It does not by itself declare every deployment
unsafe. Schema modules execute as Luau code, so only load trusted release and
candidate sources in a privileged build job.

To compare compiler revisions, save one compatibility report from the release
tools with the released schema selected as both `schema` and `baseline`. Save a
second report from the candidate tools with the candidate schema and the frozen
release baseline. Compare `data.after.descriptor` from both reports as bytes.
The descriptor can be a UTF-8 JSON string or a `{ "encoding": "hex", "bytes":
... }` envelope, so compare decoded bytes rather than JSON text:

```powershell
if ($PSVersionTable.PSVersion -lt [version]'7.4') { throw 'PowerShell 7.4 or later is required' }

lune run "C:/Tools/Relay-v0.3.1/scripts/relay-tools.luau" compat --project "C:/Games/My Game/relay-tools-release.json" --json > .\release-report.json
$releaseExitCode = $LASTEXITCODE
if ($releaseExitCode -ne 0) { throw "Release descriptor capture failed (exit $releaseExitCode)" }

$candidateExitCode = & {
    $PSNativeCommandUseErrorActionPreference = $false
    lune run "C:/Tools/Relay-candidate/scripts/relay-tools.luau" compat --project "C:/Games/My Game/relay-tools-candidate.json" --json > .\candidate-report.json
    $LASTEXITCODE
}
if ($candidateExitCode -notin 0, 1) { throw "Candidate compatibility command failed (exit $candidateExitCode)" }

function Get-DescriptorBytes($descriptor) {
    if ($descriptor -is [string]) {
        if ([string]::IsNullOrEmpty($descriptor)) { throw 'Missing or invalid descriptor' }
        return ,([Text.Encoding]::UTF8.GetBytes($descriptor))
    }
    if ($descriptor -isnot [System.Collections.IDictionary] -or $descriptor.encoding -isnot [string] -or $descriptor.encoding -cne 'hex' -or $descriptor.bytes -isnot [string]) {
        throw 'Missing or invalid descriptor'
    }
    $hex = $descriptor.bytes
    if ([string]::IsNullOrEmpty($hex) -or ($hex.Length % 2) -ne 0 -or $hex -cnotmatch '^[0-9a-fA-F]+$') { throw 'Missing or invalid descriptor' }
    return ,([Convert]::FromHexString($hex))
}

$released = Get-Content -Raw -Encoding utf8 .\release-report.json | ConvertFrom-Json -AsHashtable
$candidate = Get-Content -Raw -Encoding utf8 .\candidate-report.json | ConvertFrom-Json -AsHashtable
if ($released.schemaVersion -ne 1 -or $released.data.status -cne 'equal' -or $null -eq $released.data.after.descriptor) { throw 'Release descriptor capture failed' }
if ($candidate.schemaVersion -ne 1 -or ($candidate.data.status -cne 'equal' -and $candidate.data.status -cne 'changed') -or $null -eq $candidate.data.after.descriptor) { throw 'Candidate descriptor is unavailable' }
if (($candidate.data.status -ceq 'equal' -and $candidateExitCode -ne 0) -or ($candidate.data.status -ceq 'changed' -and $candidateExitCode -ne 1)) { throw 'Candidate exit status does not match its compatibility result' }
$before = Get-DescriptorBytes $released.data.after.descriptor
$after = Get-DescriptorBytes $candidate.data.after.descriptor
$equal = $before.Length -eq $after.Length
for ($index = 0; $equal -and $index -lt $before.Length; $index++) {
    if ($before[$index] -ne $after[$index]) { $equal = $false }
}
if ($equal) { 'equal-to-released-descriptor' } else { 'requires-matched-deployment' }
```

Use PowerShell 7.4 or later for this workflow: native-command `>` redirection
preserves stdout bytes there. Do not pipe CLI output through `Set-Content`.
`ConvertFrom-Json -AsHashtable` keeps case-distinct JSON keys such as `Ping`
and `ping` distinct while decoding the UTF-8 reports.

This comparison detects a changed compiler output even when authored inputs are
unchanged. Keep both tool revisions with the reports. A missing or invalid
descriptor has no compatibility verdict.

## Read the result

JSON output has `schemaVersion: 1`, `status`, `before`, `after`, `changes`, and
`diagnostics`. Valid sides include their normalized `source`, `inspection`, and
compiled `descriptor`. A valid pair also includes `descriptorEqual` and
`requiresMatchedDeployment`. Changes are sorted and carry a `path`, `kind`
(`added`, `removed`, or `changed`), and the applicable `before`/`after` values.
Diagnostics are sorted and identify the side or arguments, code, and message.
Both `changes` and `diagnostics` are always JSON arrays, including when empty.
Both CLI entry points encode ordered `fields` lists as arrays, including `[]`
for a fieldless endpoint or struct. Older standalone reports may contain `{}` for
an empty field list. Endpoint maps remain JSON objects.
Inspector fields such as `robloxEncodedBytes: "Unknown"` remain unknown.
Descriptors and enum values containing invalid UTF-8 appear as objects with
`"encoding": "hex"` and a lowercase `bytes` string containing two hexadecimal
digits per original byte. Valid UTF-8 strings keep their usual representation.

The readable output gives endpoint additions and removals as short kind/name/ID
summaries, then lists changed metadata and endpoint paths with before/after
values. This tool is an offline view of the current compiler contract; the
runtime remains authoritative.
